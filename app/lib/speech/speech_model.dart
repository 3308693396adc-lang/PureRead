import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

/// 离线语音模型下载状态枚举。
enum SpeechModelStatus {
  notDownloaded,
  downloading,
  paused,
  verifying,
  ready,
  error,
}

/// 离线语音模型下载进度与状态快照。
@immutable
class SpeechModelDownloadState {
  const SpeechModelDownloadState({
    this.status = SpeechModelStatus.notDownloaded,
    this.downloadedBytes = 0,
    this.totalBytes = SpeechModel.totalBytes,
    this.bytesPerSecond = 0,
    this.errorMessage = '',
  });

  final SpeechModelStatus status;
  final int downloadedBytes;
  final int totalBytes;
  final double bytesPerSecond;
  final String errorMessage;

  bool get hasKnownTotalBytes => totalBytes > 0;
  bool get hasPartialData => downloadedBytes > 0;

  bool get isReady => status == SpeechModelStatus.ready;
  bool get isDownloading => status == SpeechModelStatus.downloading;
  bool get isPaused => status == SpeechModelStatus.paused;
  bool get isVerifying => status == SpeechModelStatus.verifying;
  bool get isError => status == SpeechModelStatus.error;

  /// 归一化下载进度（0.0 ~ 1.0）。
  double get progress {
    if (isReady || isVerifying) return 1.0;
    if (!hasKnownTotalBytes) return 0.0;
    return (downloadedBytes / totalBytes).clamp(0.0, 1.0);
  }

  /// 精确下载百分比（0.0 ~ 100.0）。
  double get progressPercent {
    if (isReady || isVerifying) return 100.0;
    if (!hasKnownTotalBytes) return 0.0;
    return (progress * 100.0).clamp(0.0, 100.0);
  }

  /// 面向界面的百分比文本（0% / 42.5% / 99.9% / 100%）。
  String get progressPercentLabel {
    if (isReady || isVerifying) return '100%';
    if (!hasKnownTotalBytes) return '';
    if (downloadedBytes <= 0) return '0%';
    final raw = (downloadedBytes / totalBytes) * 100.0;
    final clamped = raw.clamp(0.0, 99.9);
    return '${clamped.toStringAsFixed(1)}%';
  }

  /// 已下载 / 总大小文本；总大小未知时仅展示已下载大小。
  String get progressBytesLabel {
    final downloadedLabel = formatBytes(downloadedBytes);
    if (hasKnownTotalBytes) {
      return '$downloadedLabel / ${formatBytes(totalBytes)}';
    }
    return '已下载 $downloadedLabel';
  }

  /// 完整进度摘要，例如：`42.5% · 97.1 MB / 228.5 MB` 或 `已下载 12.4 MB`。
  String get progressSummaryLabel {
    if (isVerifying) return '正在校验完整性 · 100%';
    if (hasKnownTotalBytes) {
      return '$progressPercentLabel · $progressBytesLabel';
    }
    return progressBytesLabel;
  }

  String get speedLabel => formatSpeed(bytesPerSecond);

  SpeechModelDownloadState copyWith({
    SpeechModelStatus? status,
    int? downloadedBytes,
    int? totalBytes,
    double? bytesPerSecond,
    String? errorMessage,
  }) => SpeechModelDownloadState(
    status: status ?? this.status,
    downloadedBytes: downloadedBytes ?? this.downloadedBytes,
    totalBytes: totalBytes ?? this.totalBytes,
    bytesPerSecond: bytesPerSecond ?? this.bytesPerSecond,
    errorMessage: errorMessage ?? this.errorMessage,
  );

  static String formatBytes(int bytes) {
    if (bytes <= 0) return '0 B';
    const kb = 1024;
    const mb = 1024 * 1024;
    const gb = 1024 * 1024 * 1024;
    if (bytes >= gb) {
      return '${(bytes / gb).toStringAsFixed(2)} GB';
    }
    if (bytes >= mb) {
      return '${(bytes / mb).toStringAsFixed(1)} MB';
    }
    if (bytes >= kb) {
      return '${(bytes / kb).toStringAsFixed(1)} KB';
    }
    return '$bytes B';
  }

  static String formatSpeed(double bytesPerSecond) {
    if (bytesPerSecond <= 0 || !bytesPerSecond.isFinite) return '';
    return '${formatBytes(bytesPerSecond.round())}/s';
  }
}

class _SpeechDownloadAbortedException implements Exception {
  const _SpeechDownloadAbortedException();
}

class _SpeechDownloadControl {
  bool paused = false;
  bool cancelled = false;
  HttpClientRequest? currentRequest;
  HttpClient? httpClient;
  StreamSubscription<List<int>>? activeSubscription;
  final Completer<void> _abortSignal = Completer<void>();
  final Completer<void> done = Completer<void>();

  bool get isStopped => paused || cancelled;
  Future<void> get onAbort => _abortSignal.future;

  /// 立即中止底层请求、流订阅与 HttpClient，确保毫秒级响应暂停或取消。
  void abortTransport() {
    if (!_abortSignal.isCompleted) {
      _abortSignal.complete();
    }
    final sub = activeSubscription;
    activeSubscription = null;
    if (sub != null) {
      unawaited(sub.cancel().catchError((_) {}));
    }
    try {
      currentRequest?.abort();
    } catch (_) {}
    try {
      httpClient?.close(force: true);
    } catch (_) {}
  }

  void markDone() {
    if (!done.isCompleted) {
      done.complete();
    }
  }
}

/// 离线语音识别模型（SenseVoice INT8）存储与下载管理器。
/// 支持实时百分比进度、HTTP Range 断点续传、即时暂停与彻底取消清理。
class SpeechModel extends ChangeNotifier {
  SpeechModel(
    this.directory, {
    this.httpClientFactory,
    List<String>? originsOverride,
    Map<String, String>? filesOverride,
    Map<String, int>? fileSizesOverride,
    this.verifySha256 = true,
  }) : _origins = originsOverride ?? const [origin, ...fallbackOrigins],
       _files = filesOverride ?? files,
       _fileSizes = fileSizesOverride ?? defaultFileSizes {
    _state = SpeechModelDownloadState(totalBytes: expectedTotalBytes);
  }

  final Directory directory;
  final HttpClient Function()? httpClientFactory;
  final List<String> _origins;
  final Map<String, String> _files;
  final Map<String, int> _fileSizes;
  final bool verifySha256;

  static const files = {
    'model.int8.onnx':
        'c71f0ce00bec95b07744e116345e33d8cbbe08cef896382cf907bf4b51a2cd51',
    'tokens.txt':
        'f449eb28dc567533d7fa59be34e2abca8784f771850c78a47fb731a31429a1dc',
  };

  static const defaultFileSizes = {
    'model.int8.onnx': 239233841,
    'tokens.txt': 315894,
  };

  static const totalBytes = 239549735;

  static const origin =
      'https://huggingface.co/csukuangfj/sherpa-onnx-sense-voice-zh-en-ja-ko-yue-2024-07-17/resolve/main';

  static const fallbackOrigins = [
    'https://hf-mirror.com/csukuangfj/sherpa-onnx-sense-voice-zh-en-ja-ko-yue-2024-07-17/resolve/main',
  ];

  late SpeechModelDownloadState _state;
  _SpeechDownloadControl? _activeControl;
  Object? _lastError;

  SpeechModelDownloadState get state => _state;

  /// 当前配置的预期总字节数（所有模型文件预期字节之和；未知时为 0）。
  int get expectedTotalBytes {
    var sum = 0;
    for (final name in _files.keys) {
      final size = _fileSizes[name] ?? 0;
      if (size <= 0) return 0;
      sum += size;
    }
    return sum;
  }

  static Future<SpeechModel> local() async => SpeechModel(
    Directory(
      p.join(
        (await getApplicationSupportDirectory()).path,
        'speech-models',
        'sensevoice-int8-v1',
      ),
    ),
  );

  Future<bool> ready() async {
    for (final name in _files.keys) {
      final f = File(p.join(directory.path, name));
      if (!await f.exists()) return false;
      final size = await f.length();
      final expected = _fileSizes[name] ?? 0;
      if (expected > 0 && size != expected) return false;
      if (expected <= 0 && size <= 0) return false;
    }
    return true;
  }

  /// 扫描磁盘状态，恢复已就绪或已暂停的断点进度。
  Future<void> refresh() async {
    if (_activeControl != null) return;
    if (await ready()) {
      var actualTotal = 0;
      for (final name in _files.keys) {
        final f = File(p.join(directory.path, name));
        if (await f.exists()) actualTotal += await f.length();
      }
      _setState(
        SpeechModelDownloadState(
          status: SpeechModelStatus.ready,
          downloadedBytes: actualTotal,
          totalBytes: actualTotal > 0 ? actualTotal : expectedTotalBytes,
        ),
      );
      return;
    }

    var partialBytes = 0;
    for (final name in _files.keys) {
      final target = File(p.join(directory.path, name));
      final temp = File('${target.path}.download');
      if (await target.exists()) {
        partialBytes += await target.length();
      } else if (await temp.exists()) {
        partialBytes += await temp.length();
      }
    }

    if (partialBytes > 0) {
      _setState(
        SpeechModelDownloadState(
          status: SpeechModelStatus.paused,
          downloadedBytes: partialBytes,
          totalBytes: expectedTotalBytes,
        ),
      );
    } else {
      _setState(
        SpeechModelDownloadState(
          status: SpeechModelStatus.notDownloaded,
          downloadedBytes: 0,
          totalBytes: expectedTotalBytes,
        ),
      );
    }
  }

  Future<void> verify() async {
    for (final entry in _files.entries) {
      final file = File(p.join(directory.path, entry.key));
      if (!await file.exists()) {
        throw const FormatException('离线模型不完整或校验失败，请重新下载或导入');
      }
      if (verifySha256 && entry.value.isNotEmpty) {
        final digest = await _computeFileSha256(file.path);
        if (digest != entry.value) {
          throw const FormatException('离线模型不完整或校验失败，请重新下载或导入');
        }
      }
    }
  }

  /// 兼容旧同步调用：触发立即取消并清理临时文件。
  void cancel() {
    unawaited(cancelDownload());
  }

  /// 立即暂停下载并保留 `.download` 断点分片。
  Future<void> pauseDownload() async {
    final control = _activeControl;
    if (control == null) return;
    control.paused = true;
    control.abortTransport();
    await control.done.future;
  }

  /// 彻底取消下载：立即断开底层连接、清理所有 `.download` 临时文件与未正式就绪的产物，
  /// 并将状态干净重置为 `notDownloaded`。
  Future<void> cancelDownload() async {
    final control = _activeControl;
    var cancelledActiveDownload = false;
    if (control != null) {
      cancelledActiveDownload = true;
      control.cancelled = true;
      control.abortTransport();
      await control.done.future;
    }

    final forceDeleteTargets = cancelledActiveDownload && !_state.isReady;
    await _cleanupIncompleteFiles(forceDeleteTargets: forceDeleteTargets);

    if (!_state.isReady) {
      _setState(
        SpeechModelDownloadState(
          status: SpeechModelStatus.notDownloaded,
          downloadedBytes: 0,
          totalBytes: expectedTotalBytes,
        ),
      );
    }
  }

  /// 兼容旧回调签名：启动或继续下载；若发生网络/校验错误则抛出异常，
  /// 用户主动取消或暂停时正常返回。
  Future<void> download(void Function(double) progress) async {
    await startOrResumeDownload(onProgress: progress);
    if (_state.isError && _lastError != null) {
      throw _lastError!;
    }
  }

  /// 启动或恢复离线语音模型下载，支持 HTTP Range 断点续传、实时百分比与即时中断。
  Future<void> startOrResumeDownload({
    void Function(double)? onProgress,
  }) async {
    final existing = _activeControl;
    if (existing != null) {
      if (!existing.isStopped) return;
      await existing.done.future;
      if (_activeControl != null) return;
    }

    if (await ready()) {
      await refresh();
      onProgress?.call(1.0);
      return;
    }

    final control = _SpeechDownloadControl();
    _activeControl = control;
    _lastError = null;

    // 统计已存在的断点字节用于立刻反馈 UI。
    var initialBytes = 0;
    for (final name in _files.keys) {
      final target = File(p.join(directory.path, name));
      final temp = File('${target.path}.download');
      if (await target.exists()) {
        initialBytes += await target.length();
      } else if (await temp.exists()) {
        initialBytes += await temp.length();
      }
    }

    final knownTotals = <String, int>{
      for (final name in _files.keys) name: _fileSizes[name] ?? 0,
    };

    int computeTotalBytes() {
      var sum = 0;
      for (final name in _files.keys) {
        final sz = knownTotals[name] ?? 0;
        if (sz <= 0) return 0;
        sum += sz;
      }
      return sum;
    }

    _setState(
      SpeechModelDownloadState(
        status: SpeechModelStatus.downloading,
        downloadedBytes: initialBytes,
        totalBytes: computeTotalBytes(),
      ),
    );

    try {
      await directory.create(recursive: true);
      var completedBytes = 0;

      for (final entry in _files.entries) {
        if (control.isStopped) break;
        final fileName = entry.key;
        final expectedHash = entry.value;
        final target = File(p.join(directory.path, fileName));
        final temp = File('${target.path}.download');

        if (await target.exists()) {
          final targetLen = await target.length();
          final expectedLen = _fileSizes[fileName] ?? 0;
          final sizeOk = expectedLen <= 0 || targetLen == expectedLen;
          final hashOk =
              !verifySha256 ||
              expectedHash.isEmpty ||
              (await _computeFileSha256(target.path)) == expectedHash;
          if (control.isStopped) break;
          if (sizeOk && hashOk) {
            knownTotals[fileName] = targetLen;
            completedBytes += targetLen;
            final total = computeTotalBytes();
            _setState(
              _state.copyWith(
                status: SpeechModelStatus.downloading,
                downloadedBytes: completedBytes,
                totalBytes: total,
                errorMessage: '',
              ),
            );
            if (total > 0) {
              onProgress?.call((completedBytes / total).clamp(0.0, 1.0));
            }
            continue;
          } else {
            await _safeDeleteFile(target);
          }
        }

        // 依次尝试所有可用源（主源失败自动回退备源）。
        Object? fileError;
        var fileDownloaded = false;
        for (final baseUrl in _origins) {
          if (control.isStopped) break;
          final cleanBase = baseUrl.endsWith('/')
              ? baseUrl.substring(0, baseUrl.length - 1)
              : baseUrl;
          final url = '$cleanBase/$fileName?download=true';
          try {
            final actualFileBytes = await _downloadSingleFile(
              url: url,
              tempFile: temp,
              fileName: fileName,
              expectedFileSize: _fileSizes[fileName] ?? 0,
              completedBeforeFile: completedBytes,
              knownTotals: knownTotals,
              computeTotalBytes: computeTotalBytes,
              control: control,
              onProgress: onProgress,
            );
            if (control.isStopped) break;
            knownTotals[fileName] = actualFileBytes;
            fileDownloaded = true;
            break;
          } on _SpeechDownloadAbortedException {
            break;
          } catch (error) {
            if (control.isStopped) break;
            fileError = error;
          }
        }

        if (control.isStopped) break;

        if (!fileDownloaded) {
          throw fileError ?? const HttpException('离线语音模型下载未成功');
        }

        // 单文件校验后再原子移动到正式路径。
        final tempLen = await temp.exists() ? await temp.length() : 0;
        final expectedLen = _fileSizes[fileName] ?? 0;
        if (expectedLen > 0 && tempLen != expectedLen) {
          await _safeDeleteFile(temp);
          throw const FormatException('离线语音模型文件大小校验失败，请重试');
        }

        if (verifySha256 && expectedHash.isNotEmpty) {
          _setState(
            _state.copyWith(
              status: SpeechModelStatus.verifying,
              downloadedBytes: completedBytes + tempLen,
              bytesPerSecond: 0,
            ),
          );
          final actualHash = await _computeFileSha256(temp.path);
          if (control.isStopped) break;
          if (actualHash != expectedHash) {
            await _safeDeleteFile(temp);
            throw const FormatException('模型下载不完整，请重试或导入模型文件');
          }
        }

        if (control.isStopped) break;

        if (await target.exists()) {
          await _safeDeleteFile(target);
        }
        await temp.rename(target.path);
        completedBytes += tempLen;
      }

      if (control.cancelled) {
        await _cleanupIncompleteFiles(forceDeleteTargets: true);
        _setState(
          SpeechModelDownloadState(
            status: SpeechModelStatus.notDownloaded,
            downloadedBytes: 0,
            totalBytes: expectedTotalBytes,
          ),
        );
        return;
      }

      if (control.paused) {
        var partialBytes = 0;
        for (final name in _files.keys) {
          final target = File(p.join(directory.path, name));
          final temp = File('${target.path}.download');
          if (await target.exists()) {
            partialBytes += await target.length();
          } else if (await temp.exists()) {
            partialBytes += await temp.length();
          }
        }
        if (partialBytes <= 0) {
          await _cleanupIncompleteFiles();
        }
        _setState(
          _state.copyWith(
            status: partialBytes > 0
                ? SpeechModelStatus.paused
                : SpeechModelStatus.notDownloaded,
            downloadedBytes: partialBytes,
            totalBytes: computeTotalBytes(),
            bytesPerSecond: 0,
            errorMessage: '',
          ),
        );
        return;
      }

      _setState(
        _state.copyWith(
          status: SpeechModelStatus.verifying,
          downloadedBytes: completedBytes,
          totalBytes: completedBytes > 0 ? completedBytes : computeTotalBytes(),
          bytesPerSecond: 0,
        ),
      );
      await verify();

      if (control.cancelled) {
        await _cleanupIncompleteFiles(forceDeleteTargets: true);
        _setState(
          SpeechModelDownloadState(
            status: SpeechModelStatus.notDownloaded,
            downloadedBytes: 0,
            totalBytes: expectedTotalBytes,
          ),
        );
        return;
      }

      _setState(
        SpeechModelDownloadState(
          status: SpeechModelStatus.ready,
          downloadedBytes: completedBytes,
          totalBytes: completedBytes > 0 ? completedBytes : expectedTotalBytes,
          bytesPerSecond: 0,
        ),
      );
      onProgress?.call(1.0);
    } catch (error) {
      if (control.cancelled) {
        await _cleanupIncompleteFiles(forceDeleteTargets: true);
        _setState(
          SpeechModelDownloadState(
            status: SpeechModelStatus.notDownloaded,
            downloadedBytes: 0,
            totalBytes: expectedTotalBytes,
          ),
        );
        return;
      }
      if (control.paused) {
        var partialBytes = 0;
        for (final name in _files.keys) {
          final target = File(p.join(directory.path, name));
          final temp = File('${target.path}.download');
          if (await target.exists()) {
            partialBytes += await target.length();
          } else if (await temp.exists()) {
            partialBytes += await temp.length();
          }
        }
        _setState(
          _state.copyWith(
            status: partialBytes > 0
                ? SpeechModelStatus.paused
                : SpeechModelStatus.notDownloaded,
            downloadedBytes: partialBytes,
            bytesPerSecond: 0,
            errorMessage: '',
          ),
        );
        return;
      }
      _lastError = error;
      var partialBytes = 0;
      for (final name in _files.keys) {
        final target = File(p.join(directory.path, name));
        final temp = File('${target.path}.download');
        if (await target.exists()) {
          partialBytes += await target.length();
        } else if (await temp.exists()) {
          partialBytes += await temp.length();
        }
      }
      _setState(
        _state.copyWith(
          status: SpeechModelStatus.error,
          downloadedBytes: partialBytes,
          bytesPerSecond: 0,
          errorMessage: _friendlyError(error),
        ),
      );
    } finally {
      if (identical(_activeControl, control)) {
        _activeControl = null;
      }
      control.markDone();
    }
  }

  Future<int> _downloadSingleFile({
    required String url,
    required File tempFile,
    required String fileName,
    required int expectedFileSize,
    required int completedBeforeFile,
    required Map<String, int> knownTotals,
    required int Function() computeTotalBytes,
    required _SpeechDownloadControl control,
    void Function(double)? onProgress,
  }) async {
    var existingBytes = await tempFile.exists() ? await tempFile.length() : 0;
    if (expectedFileSize > 0 && existingBytes == expectedFileSize) {
      return existingBytes;
    }
    if (expectedFileSize > 0 && existingBytes > expectedFileSize) {
      await _safeDeleteFile(tempFile);
      existingBytes = 0;
    }

    final client = (httpClientFactory?.call() ?? HttpClient())
      ..connectionTimeout = const Duration(seconds: 25);
    control.httpClient = client;

    IOSink? sink;
    var sinkClosed = false;
    StreamSubscription<List<int>>? subscription;
    Timer? trailingEmitTimer;
    try {
      final response = await _openWithRedirects(
        client: client,
        initialUri: Uri.parse(url),
        rangeStart: existingBytes,
        control: control,
      );

      if (control.isStopped) throw const _SpeechDownloadAbortedException();

      if (response.statusCode == HttpStatus.requestedRangeNotSatisfiable &&
          existingBytes > 0 &&
          (expectedFileSize <= 0 || existingBytes == expectedFileSize)) {
        return existingBytes;
      }

      final isPartial = response.statusCode == HttpStatus.partialContent;
      final isOk = response.statusCode == HttpStatus.ok;
      if (!isPartial && !isOk) {
        throw HttpException('模型下载未成功（HTTP ${response.statusCode}）');
      }

      var received = isPartial ? existingBytes : 0;
      var fileTotal = expectedFileSize;
      if (isPartial) {
        final parsed = _parseContentRangeTotal(
          response.headers.value(HttpHeaders.contentRangeHeader),
        );
        if (parsed != null && parsed > 0) {
          fileTotal = parsed;
        } else if (response.contentLength > 0) {
          fileTotal = existingBytes + response.contentLength;
        }
      } else if (response.contentLength > 0) {
        fileTotal = response.contentLength;
      }
      if (fileTotal > 0) {
        knownTotals[fileName] = fileTotal;
      }

      sink = tempFile.openWrite(
        mode: isPartial ? FileMode.append : FileMode.writeOnly,
      );

      final initialTotal = computeTotalBytes();
      final initialDownloaded = completedBeforeFile + received;
      _setState(
        _state.copyWith(
          status: SpeechModelStatus.downloading,
          downloadedBytes: initialDownloaded,
          totalBytes: initialTotal,
          errorMessage: '',
        ),
      );
      if (initialTotal > 0) {
        onProgress?.call((initialDownloaded / initialTotal).clamp(0.0, 1.0));
      }

      final clock = Stopwatch()..start();
      var lastEmitMs = -200;
      var windowBytes = 0;
      var windowStartMs = 0;
      var currentSpeed = 0.0;

      void emitProgressNow() {
        if (control.isStopped || sinkClosed) return;
        final nowMs = clock.elapsedMilliseconds;
        final elapsedSec = (nowMs - windowStartMs) / 1000.0;
        if (elapsedSec > 0.05) {
          currentSpeed = windowBytes / elapsedSec;
        }
        if (nowMs - windowStartMs >= 1500) {
          windowBytes = 0;
          windowStartMs = nowMs;
        }
        lastEmitMs = nowMs;
        final total = computeTotalBytes();
        final downloadedNow = completedBeforeFile + received;
        _setState(
          _state.copyWith(
            status: SpeechModelStatus.downloading,
            downloadedBytes: downloadedNow,
            totalBytes: total,
            bytesPerSecond: currentSpeed,
          ),
        );
        if (total > 0) {
          onProgress?.call((downloadedNow / total).clamp(0.0, 1.0));
        }
      }

      final streamDone = Completer<void>();
      subscription = response.timeout(const Duration(seconds: 45)).listen(
        (data) {
          if (control.isStopped || sinkClosed) {
            if (!streamDone.isCompleted) streamDone.complete();
            return;
          }
          received += data.length;
          if (expectedFileSize > 0 && received > expectedFileSize * 2) {
            if (!streamDone.isCompleted) {
              streamDone.completeError(const FormatException('模型文件大小异常'));
            }
            return;
          }
          sink!.add(data);
          windowBytes += data.length;

          final nowMs = clock.elapsedMilliseconds;
          if (nowMs - lastEmitMs >= 150) {
            trailingEmitTimer?.cancel();
            trailingEmitTimer = null;
            emitProgressNow();
          } else {
            trailingEmitTimer ??= Timer(
              const Duration(milliseconds: 150),
              () {
                trailingEmitTimer = null;
                emitProgressNow();
              },
            );
          }
        },
        onDone: () {
          if (!streamDone.isCompleted) streamDone.complete();
        },
        onError: (Object error, StackTrace stackTrace) {
          if (control.isStopped) {
            if (!streamDone.isCompleted) streamDone.complete();
          } else if (!streamDone.isCompleted) {
            streamDone.completeError(error, stackTrace);
          }
        },
        cancelOnError: true,
      );
      control.activeSubscription = subscription;

      unawaited(
        control.onAbort.then((_) {
          trailingEmitTimer?.cancel();
          trailingEmitTimer = null;
          if (!streamDone.isCompleted) {
            streamDone.complete();
          }
        }),
      );

      await streamDone.future;
      trailingEmitTimer?.cancel();
      trailingEmitTimer = null;
      control.activeSubscription = null;

      if (control.isStopped) {
        unawaited(subscription.cancel().catchError((_) {}));
      } else {
        try {
          await subscription.cancel().timeout(const Duration(milliseconds: 200));
        } catch (_) {}
      }
      subscription = null;

      sinkClosed = true;
      if (!control.cancelled) {
        await sink.flush();
      }
      await sink.close();
      sink = null;

      if (!control.isStopped) {
        final total = computeTotalBytes();
        final downloadedNow = completedBeforeFile + received;
        _setState(
          _state.copyWith(
            downloadedBytes: downloadedNow,
            totalBytes: total > 0 ? total : downloadedNow,
            bytesPerSecond: 0,
          ),
        );
        if (total > 0) {
          onProgress?.call((downloadedNow / total).clamp(0.0, 1.0));
        }
      }

      return received;
    } finally {
      sinkClosed = true;
      trailingEmitTimer?.cancel();
      trailingEmitTimer = null;
      if (subscription != null) {
        unawaited(subscription.cancel().catchError((_) {}));
      }
      control.activeSubscription = null;
      if (sink != null) {
        try {
          if (!control.cancelled) {
            await sink.flush();
          }
          await sink.close();
        } catch (_) {}
      }
      control.currentRequest = null;
      control.httpClient = null;
      client.close(force: true);
    }
  }

  Future<HttpClientResponse> _openWithRedirects({
    required HttpClient client,
    required Uri initialUri,
    required int rangeStart,
    required _SpeechDownloadControl control,
  }) async {
    var uri = initialUri;
    for (var hop = 0; hop < 8; hop++) {
      if (control.isStopped) throw const _SpeechDownloadAbortedException();
      final request = await _raceWithAbort(client.getUrl(uri), control);
      if (control.isStopped) {
        try {
          request.abort();
        } catch (_) {}
        throw const _SpeechDownloadAbortedException();
      }
      control.currentRequest = request;
      request.followRedirects = false;
      request.headers.set(HttpHeaders.userAgentHeader, 'PureRead/1.0');
      request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
      if (rangeStart > 0) {
        request.headers.set(HttpHeaders.rangeHeader, 'bytes=$rangeStart-');
      }
      final response = await _raceWithAbort(
        request.close().timeout(const Duration(seconds: 40)),
        control,
      );
      if (control.isStopped) throw const _SpeechDownloadAbortedException();
      if (response.isRedirect ||
          response.statusCode == 301 ||
          response.statusCode == 302 ||
          response.statusCode == 303 ||
          response.statusCode == 307 ||
          response.statusCode == 308) {
        final location = response.headers.value(HttpHeaders.locationHeader);
        await _raceWithAbort(response.drain<void>(), control);
        if (location == null || location.isEmpty) {
          throw const HttpException('Redirect response missing Location header');
        }
        uri = uri.resolve(location);
        continue;
      }
      return response;
    }
    throw const HttpException('Too many redirects while downloading speech model');
  }

  static Future<T> _raceWithAbort<T>(
    Future<T> future,
    _SpeechDownloadControl control,
  ) {
    if (control.isStopped) {
      future.then((_) {}, onError: (_) {});
      return Future<T>.error(const _SpeechDownloadAbortedException());
    }
    final completer = Completer<T>();
    unawaited(
      control.onAbort.then((_) {
        if (!completer.isCompleted) {
          completer.completeError(const _SpeechDownloadAbortedException());
        }
      }),
    );
    future.then(
      (value) {
        if (!completer.isCompleted) {
          completer.complete(value);
        }
      },
      onError: (Object error, StackTrace stackTrace) {
        if (!completer.isCompleted) {
          completer.completeError(error, stackTrace);
        }
      },
    );
    return completer.future;
  }

  /// 清理所有未完成的 `.download` 临时文件；
  /// 当 [forceDeleteTargets] 为 true（例如下载或校验阶段被用户取消）或模型尚未成套就绪时，
  /// 一并删除目标文件，确保磁盘与 `notDownloaded` 状态严格一致。
  Future<void> _cleanupIncompleteFiles({bool forceDeleteTargets = false}) async {
    if (!await directory.exists()) return;
    final alreadyReady = forceDeleteTargets ? false : await ready();
    for (final name in _files.keys) {
      final target = File(p.join(directory.path, name));
      final temp = File('${target.path}.download');
      await _safeDeleteFile(temp);
      if (forceDeleteTargets || !alreadyReady) {
        await _safeDeleteFile(target);
      }
    }
  }

  static Future<void> _safeDeleteFile(File file) async {
    for (var attempt = 0; attempt < 5; attempt++) {
      if (!await file.exists()) return;
      try {
        await file.delete();
        return;
      } catch (_) {
        if (attempt == 4) return;
        await Future<void>.delayed(const Duration(milliseconds: 30));
      }
    }
  }

  static int? _parseContentRangeTotal(String? header) {
    if (header == null) return null;
    final slash = header.lastIndexOf('/');
    if (slash < 0 || slash + 1 >= header.length) return null;
    return int.tryParse(header.substring(slash + 1).trim());
  }

  static String _friendlyError(Object error) {
    if (error is TimeoutException) return '下载超时，已保留断点，点击继续即可续传。';
    if (error is SocketException) return '网络连接中断，已保留断点，点击继续即可续传。';
    if (error is FormatException) return error.message;
    return '下载失败（已保留断点）：$error';
  }

  static Future<String> _computeFileSha256(String filePath) {
    return Isolate.run(() async {
      final digest = await sha256.bind(File(filePath).openRead()).first;
      return digest.toString();
    });
  }

  void _setState(SpeechModelDownloadState next) {
    _state = next;
    notifyListeners();
  }

  Future<void> importFiles(Map<String, File> source) async {
    // 校验所有必需文件后再替换，绝不将未校验模型加载到 FFI。
    for (final entry in _files.entries) {
      final f = source[entry.key];
      if (f == null ||
          (verifySha256 &&
              entry.value.isNotEmpty &&
              (await _computeFileSha256(f.path)) != entry.value)) {
        throw const FormatException(
          '请选择配套的 model.int8.onnx 与 tokens.txt，文件校验必须一致',
        );
      }
    }
    await directory.create(recursive: true);
    for (final name in _files.keys) {
      final staging = await source[name]!.copy(
        p.join(directory.path, '$name.import'),
      );
      await staging.rename(p.join(directory.path, name));
    }
    await refresh();
  }
}
