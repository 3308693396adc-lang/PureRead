import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'llm_model_registry.dart';

enum LocalModelStatus {
  notDownloaded,
  downloading,
  paused,
  verifying,
  ready,
  error,
}

@immutable
class LocalModelState {
  const LocalModelState({
    required this.spec,
    this.status = LocalModelStatus.notDownloaded,
    this.downloadedBytes = 0,
    this.totalBytes = 0,
    this.bytesPerSecond = 0,
    this.activeSourceLabel = '',
    this.errorMessage = '',
    this.filePath = '',
  });

  final LlmModelSpec spec;
  final LocalModelStatus status;
  final int downloadedBytes;
  final int totalBytes;
  final double bytesPerSecond;
  final String activeSourceLabel;
  final String errorMessage;
  final String filePath;

  /// 有效总字节数：优先使用服务端返回的总大小，其次回退到模型预设大小。
  int get effectiveTotalBytes =>
      totalBytes > 0 ? totalBytes : spec.expectedBytes;

  /// 是否拥有可用的总字节数（用于计算精确百分比）。
  bool get hasKnownTotalBytes => effectiveTotalBytes > 0;

  /// 是否存在未完成的已下载字节（断点分片）。
  bool get hasPartialData => downloadedBytes > 0;

  /// 归一化下载进度（0.0 ~ 1.0）。
  double get progress {
    if (status == LocalModelStatus.ready ||
        status == LocalModelStatus.verifying) {
      return 1.0;
    }
    final total = effectiveTotalBytes;
    if (total <= 0) return 0.0;
    return (downloadedBytes / total).clamp(0.0, 1.0);
  }

  /// 精确下载百分比（0.0 ~ 100.0）。
  double get progressPercent {
    if (status == LocalModelStatus.ready ||
        status == LocalModelStatus.verifying) {
      return 100.0;
    }
    if (!hasKnownTotalBytes) return 0.0;
    return (progress * 100.0).clamp(0.0, 100.0);
  }

  /// 面向界面的百分比文本（0% / 42.5% / 99.9% / 100%）。
  /// 未知总大小且未就绪时返回空字符串，避免误导为 0%。
  String get progressPercentLabel {
    if (status == LocalModelStatus.ready ||
        status == LocalModelStatus.verifying) {
      return '100%';
    }
    if (!hasKnownTotalBytes) return '';
    if (downloadedBytes <= 0) return '0%';
    final raw = (downloadedBytes / effectiveTotalBytes) * 100.0;
    final clamped = raw.clamp(0.0, 99.9);
    return '${clamped.toStringAsFixed(1)}%';
  }

  /// 已下载 / 总大小文本；总大小未知时仅展示已下载大小。
  String get progressBytesLabel {
    final downloadedLabel = formatBytes(downloadedBytes);
    if (hasKnownTotalBytes) {
      return '$downloadedLabel / ${formatBytes(effectiveTotalBytes)}';
    }
    return '已下载 $downloadedLabel';
  }

  /// 完整进度摘要，例如：`42.5% · 1.00 GB / 2.33 GB` 或 `已下载 12.4 MB`。
  String get progressSummaryLabel {
    if (status == LocalModelStatus.verifying) {
      return '正在校验完整性 · 100%';
    }
    if (hasKnownTotalBytes) {
      return '$progressPercentLabel · $progressBytesLabel';
    }
    return progressBytesLabel;
  }

  /// 当前下载速率文本，例如：`6.8 MB/s`。
  String get speedLabel => formatSpeed(bytesPerSecond);

  bool get isReady => status == LocalModelStatus.ready && filePath.isNotEmpty;
  bool get isDownloading => status == LocalModelStatus.downloading;
  bool get isPaused => status == LocalModelStatus.paused;
  bool get isVerifying => status == LocalModelStatus.verifying;
  bool get isError => status == LocalModelStatus.error;

  LocalModelState copyWith({
    LocalModelStatus? status,
    int? downloadedBytes,
    int? totalBytes,
    double? bytesPerSecond,
    String? activeSourceLabel,
    String? errorMessage,
    String? filePath,
  }) => LocalModelState(
    spec: spec,
    status: status ?? this.status,
    downloadedBytes: downloadedBytes ?? this.downloadedBytes,
    totalBytes: totalBytes ?? this.totalBytes,
    bytesPerSecond: bytesPerSecond ?? this.bytesPerSecond,
    activeSourceLabel: activeSourceLabel ?? this.activeSourceLabel,
    errorMessage: errorMessage ?? this.errorMessage,
    filePath: filePath ?? this.filePath,
  );

  /// 将字节数格式化为人类可读文本（B / KB / MB / GB）。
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

  /// 将每秒字节速率格式化为可读文本。
  static String formatSpeed(double bytesPerSecond) {
    if (bytesPerSecond <= 0 || !bytesPerSecond.isFinite) return '';
    return '${formatBytes(bytesPerSecond.round())}/s';
  }
}

class _DownloadAbortedException implements Exception {
  const _DownloadAbortedException();
}

class _ActiveDownloadControl {
  bool paused = false;
  bool cancelled = false;
  HttpClientRequest? currentRequest;
  HttpClient? httpClient;
  StreamSubscription<List<int>>? activeSubscription;
  final Completer<void> _abortSignal = Completer<void>();
  final Completer<void> done = Completer<void>();

  bool get isStopped => paused || cancelled;
  Future<void> get onAbort => _abortSignal.future;

  /// 立即触发中断信号并强制关闭底层请求、响应流与 HttpClient，避免等待超时。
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

/// 管理本地 GGUF 离线模型的存储、HTTP Range 断点续传（主源 + 备源回退）、
/// 实时进度百分比上报、即时暂停/彻底取消、完整性校验与原子落盘。
class LocalModelManager extends ChangeNotifier {
  LocalModelManager({
    this.modelsDirectoryProvider,
    this.httpClientFactory,
    this.verifySha256 = true,
    this.onBeforeDeleteModel,
    List<LlmModelSpec>? catalogOverride,
  }) : _catalog = catalogOverride ?? LlmModelRegistry.localModels {
    for (final spec in _catalog) {
      _states[spec.id] = LocalModelState(
        spec: spec,
        totalBytes: spec.expectedBytes,
      );
    }
  }

  static final LocalModelManager instance = LocalModelManager();

  final Future<Directory> Function()? modelsDirectoryProvider;
  final HttpClient Function()? httpClientFactory;
  final List<LlmModelSpec> _catalog;

  LlmModelSpec? _specById(String modelId) {
    for (final spec in _catalog) {
      if (spec.id == modelId) return spec;
    }
    return LlmModelRegistry.byId(modelId);
  }

  /// 下载完成后在后台 Isolate 执行 SHA-256 校验；测试可用合成数据关闭。
  final bool verifySha256;

  /// 删除已就绪模型前触发，用于先从内存卸载（Windows 下防止 mmap 占用文件句柄）。
  Future<void> Function(String modelId)? onBeforeDeleteModel;

  final Map<String, LocalModelState> _states = {};
  final Map<String, _ActiveDownloadControl> _controls = {};
  Directory? _cachedModelsDir;
  bool _initialized = false;

  bool get initialized => _initialized;

  LocalModelState stateOf(String modelId) {
    final existing = _states[modelId];
    if (existing != null) return existing;
    final spec = _specById(modelId);
    if (spec == null) {
      throw ArgumentError('Unknown local model id: $modelId');
    }
    return LocalModelState(spec: spec, totalBytes: spec.expectedBytes);
  }

  List<LocalModelState> get allStates => [
    for (final spec in _catalog) stateOf(spec.id),
  ];

  Set<String> get downloadedModelIds => {
    for (final entry in _states.entries)
      if (entry.value.isReady) entry.key,
  };

  bool isDownloaded(String modelId) => _states[modelId]?.isReady ?? false;

  String? resolvedFilePath(String modelId) {
    final state = _states[modelId];
    if (state != null && state.isReady) return state.filePath;
    return null;
  }

  /// 解析应用私有的 `models/` 目录；未下载时不主动创建空目录或空文件。
  Future<Directory> modelsDirectory({bool create = false}) async {
    if (_cachedModelsDir != null) {
      if (create && !await _cachedModelsDir!.exists()) {
        await _cachedModelsDir!.create(recursive: true);
      }
      return _cachedModelsDir!;
    }
    Directory dir;
    if (modelsDirectoryProvider != null) {
      dir = await modelsDirectoryProvider!();
    } else if (Platform.isAndroid) {
      final external = await getExternalStorageDirectory();
      final base = external ?? await getApplicationSupportDirectory();
      dir = Directory(p.join(base.path, 'models'));
    } else {
      final support = await getApplicationSupportDirectory();
      dir = Directory(p.join(support.path, 'models'));
    }
    if (create && !await dir.exists()) {
      await dir.create(recursive: true);
    }
    _cachedModelsDir = dir;
    return dir;
  }

  /// 扫描磁盘上的 `.gguf` 与可续传 `.gguf.part` 文件以恢复状态。
  Future<void> refresh() async {
    final dir = await modelsDirectory(create: false);
    final dirExists = await dir.exists();
    for (final spec in _catalog) {
      if (_controls.containsKey(spec.id)) continue;
      final finalFile = File(p.join(dir.path, spec.fileName));
      final partFile = File(p.join(dir.path, '${spec.fileName}.part'));

      if (dirExists && await finalFile.exists()) {
        final len = await finalFile.length();
        if (spec.expectedBytes <= 0 || len == spec.expectedBytes) {
          _states[spec.id] = LocalModelState(
            spec: spec,
            status: LocalModelStatus.ready,
            downloadedBytes: len,
            totalBytes: len,
            filePath: finalFile.path,
          );
          continue;
        }
      }

      if (dirExists && await partFile.exists()) {
        final partialLen = await partFile.length();
        if (partialLen > 0) {
          _states[spec.id] = LocalModelState(
            spec: spec,
            status: LocalModelStatus.paused,
            downloadedBytes: partialLen,
            totalBytes: spec.expectedBytes,
          );
          continue;
        }
      }

      _states[spec.id] = LocalModelState(
        spec: spec,
        status: LocalModelStatus.notDownloaded,
        downloadedBytes: 0,
        totalBytes: spec.expectedBytes,
      );
    }
    _initialized = true;
    notifyListeners();
  }

  /// 启动或继续下载 [modelId]，支持 HTTP Range (`206 Partial Content`) 续传与多源回退。
  Future<void> startOrResumeDownload(String modelId) async {
    final spec = _specById(modelId);
    if (spec == null || !spec.isLocal) {
      throw ArgumentError('Not a downloadable local model: $modelId');
    }

    final existingControl = _controls[modelId];
    if (existingControl != null) {
      if (!existingControl.isStopped) return;
      // 若上一次下载正在暂停或取消收尾，等待其关闭文件句柄后再重新开始。
      await existingControl.done.future;
      if (_controls.containsKey(modelId)) return;
    }

    final dir = await modelsDirectory(create: true);
    final finalFile = File(p.join(dir.path, spec.fileName));
    if (await finalFile.exists()) {
      final len = await finalFile.length();
      if (spec.expectedBytes <= 0 || len == spec.expectedBytes) {
        _setState(
          modelId,
          LocalModelState(
            spec: spec,
            status: LocalModelStatus.ready,
            downloadedBytes: len,
            totalBytes: len,
            filePath: finalFile.path,
          ),
        );
        return;
      }
    }

    final partFile = File(p.join(dir.path, '${spec.fileName}.part'));
    final control = _ActiveDownloadControl();
    _controls[modelId] = control;

    final existingPart = await partFile.exists() ? await partFile.length() : 0;
    final previousTotal = stateOf(modelId).totalBytes;
    final initialTotal = previousTotal > 0 ? previousTotal : spec.expectedBytes;

    _setState(
      modelId,
      LocalModelState(
        spec: spec,
        status: LocalModelStatus.downloading,
        downloadedBytes: existingPart,
        totalBytes: initialTotal,
        activeSourceLabel: _sourceLabelOf(spec.primaryUrl),
      ),
    );

    try {
      final urls = spec.allDownloadUrls;
      if (urls.isEmpty) {
        throw StateError('未配置有效的模型下载地址');
      }
      Object? lastError;
      var downloaded = false;

      for (var i = 0; i < urls.length; i++) {
        if (control.isStopped) break;
        final url = urls[i];
        final sourceLabel = _sourceLabelOf(url);
        final currentBytes =
            await partFile.exists() ? await partFile.length() : 0;
        _setState(
          modelId,
          stateOf(modelId).copyWith(
            status: LocalModelStatus.downloading,
            downloadedBytes: currentBytes,
            activeSourceLabel: sourceLabel,
            errorMessage: '',
          ),
        );
        try {
          await _downloadFromUrl(
            spec: spec,
            url: url,
            sourceLabel: sourceLabel,
            partFile: partFile,
            control: control,
          );
          if (control.isStopped) break;
          downloaded = true;
          break;
        } on _DownloadAbortedException {
          break;
        } catch (error) {
          if (control.isStopped) break;
          lastError = error;
          // 自动回退到下一个镜像源。
        }
      }

      // 优先处理取消：彻底删除未完成分片并重置为未下载状态。
      if (control.cancelled) {
        await _safeDeleteFile(partFile);
        _setState(
          modelId,
          LocalModelState(
            spec: spec,
            status: LocalModelStatus.notDownloaded,
            downloadedBytes: 0,
            totalBytes: spec.expectedBytes,
          ),
        );
        return;
      }

      if (control.paused) {
        final partialLen = await partFile.exists() ? await partFile.length() : 0;
        if (partialLen <= 0) {
          await _safeDeleteFile(partFile);
        }
        _setState(
          modelId,
          stateOf(modelId).copyWith(
            status: partialLen > 0
                ? LocalModelStatus.paused
                : LocalModelStatus.notDownloaded,
            downloadedBytes: partialLen,
            bytesPerSecond: 0,
            errorMessage: '',
          ),
        );
        return;
      }

      if (!downloaded) {
        final partialLen = await partFile.exists() ? await partFile.length() : 0;
        _setState(
          modelId,
          stateOf(modelId).copyWith(
            status: LocalModelStatus.error,
            downloadedBytes: partialLen,
            bytesPerSecond: 0,
            errorMessage: _friendlyDownloadError(lastError),
          ),
        );
        return;
      }

      // 完整性校验：精确字节长度 + 后台 Isolate SHA-256。
      final finalLength = await partFile.exists() ? await partFile.length() : 0;
      _setState(
        modelId,
        stateOf(modelId).copyWith(
          status: LocalModelStatus.verifying,
          downloadedBytes: finalLength,
          totalBytes: finalLength > 0 ? finalLength : stateOf(modelId).totalBytes,
          bytesPerSecond: 0,
        ),
      );

      if (spec.expectedBytes > 0 && finalLength != spec.expectedBytes) {
        await _safeDeleteFile(partFile);
        _setState(
          modelId,
          LocalModelState(
            spec: spec,
            status: LocalModelStatus.error,
            downloadedBytes: 0,
            totalBytes: spec.expectedBytes,
            errorMessage:
                '文件大小校验失败（期望 ${spec.expectedBytes} 字节，实际 $finalLength 字节），已清理损坏分片，请重试。',
          ),
        );
        return;
      }

      if (verifySha256 && spec.expectedSha256.trim().isNotEmpty) {
        final actualHash = await _computeFileSha256(partFile.path);
        if (control.cancelled) {
          await _safeDeleteFile(partFile);
          _setState(
            modelId,
            LocalModelState(
              spec: spec,
              status: LocalModelStatus.notDownloaded,
              downloadedBytes: 0,
              totalBytes: spec.expectedBytes,
            ),
          );
          return;
        }
        if (actualHash.toLowerCase() != spec.expectedSha256.toLowerCase()) {
          await _safeDeleteFile(partFile);
          _setState(
            modelId,
            LocalModelState(
              spec: spec,
              status: LocalModelStatus.error,
              downloadedBytes: 0,
              totalBytes: spec.expectedBytes,
              errorMessage: '模型文件 SHA256 完整性校验未通过，已清理损坏文件，请重新下载。',
            ),
          );
          return;
        }
      }

      if (control.cancelled) {
        await _safeDeleteFile(partFile);
        _setState(
          modelId,
          LocalModelState(
            spec: spec,
            status: LocalModelStatus.notDownloaded,
            downloadedBytes: 0,
            totalBytes: spec.expectedBytes,
          ),
        );
        return;
      }

      // 原子替换 `.gguf.part` -> `.gguf`。
      if (await finalFile.exists()) {
        await _safeDeleteFile(finalFile);
      }
      await partFile.rename(finalFile.path);

      _setState(
        modelId,
        LocalModelState(
          spec: spec,
          status: LocalModelStatus.ready,
          downloadedBytes: finalLength,
          totalBytes: finalLength,
          filePath: finalFile.path,
        ),
      );
    } finally {
      if (identical(_controls[modelId], control)) {
        _controls.remove(modelId);
      }
      control.markDone();
    }
  }

  /// 立即暂停进行中的下载，强制断开底层 HTTP 连接并保留 `.gguf.part` 分片用于续传。
  Future<void> pauseDownload(String modelId) async {
    final control = _controls[modelId];
    if (control == null) return;
    control.paused = true;
    control.abortTransport();
    await control.done.future;
  }

  /// 彻底取消进行中、暂停态或失败态的下载：立即中止底层连接、等待句柄释放、
  /// 删除未完成的 `.gguf.part` 临时文件并将状态干净重置为 `notDownloaded`。
  Future<void> cancelDownload(String modelId) async {
    final control = _controls[modelId];
    if (control != null) {
      control.cancelled = true;
      control.abortTransport();
      await control.done.future;
    }

    final spec = _specById(modelId);
    if (spec == null || !spec.isLocal) return;

    final dir = await modelsDirectory(create: false);
    final partFile = File(p.join(dir.path, '${spec.fileName}.part'));
    await _safeDeleteFile(partFile);

    // 仅在尚未处于完整就绪状态（或已非 ready）时重置为 notDownloaded。
    if (!_states.containsKey(modelId) || !_states[modelId]!.isReady) {
      _setState(
        modelId,
        LocalModelState(
          spec: spec,
          status: LocalModelStatus.notDownloaded,
          downloadedBytes: 0,
          totalBytes: spec.expectedBytes,
        ),
      );
    }
  }

  /// 删除已下载的 `.gguf` 模型文件（及任何残留 `.part` 文件），删除前先卸载内存占用。
  Future<void> deleteModel(String modelId) async {
    final spec = _specById(modelId);
    if (spec == null || !spec.isLocal) return;

    final control = _controls[modelId];
    if (control != null) {
      control.cancelled = true;
      control.abortTransport();
      await control.done.future;
    }

    if (onBeforeDeleteModel != null) {
      await onBeforeDeleteModel!(modelId);
    }

    final dir = await modelsDirectory(create: false);
    final finalFile = File(p.join(dir.path, spec.fileName));
    final partFile = File(p.join(dir.path, '${spec.fileName}.part'));

    await _safeDeleteFile(partFile);
    await _safeDeleteFile(finalFile);

    _setState(
      modelId,
      LocalModelState(
        spec: spec,
        status: LocalModelStatus.notDownloaded,
        downloadedBytes: 0,
        totalBytes: spec.expectedBytes,
      ),
    );
  }

  Future<void> _downloadFromUrl({
    required LlmModelSpec spec,
    required String url,
    required String sourceLabel,
    required File partFile,
    required _ActiveDownloadControl control,
  }) async {
    var existingBytes = await partFile.exists() ? await partFile.length() : 0;
    if (spec.expectedBytes > 0 && existingBytes == spec.expectedBytes) {
      return;
    }
    if (spec.expectedBytes > 0 && existingBytes > spec.expectedBytes) {
      await _safeDeleteFile(partFile);
      existingBytes = 0;
    }

    final client = httpClientFactory?.call() ?? HttpClient();
    client.connectionTimeout = const Duration(seconds: 20);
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

      if (control.isStopped) throw const _DownloadAbortedException();

      if (response.statusCode == HttpStatus.requestedRangeNotSatisfiable &&
          existingBytes > 0 &&
          (spec.expectedBytes <= 0 || existingBytes == spec.expectedBytes)) {
        return;
      }

      final isPartial = response.statusCode == HttpStatus.partialContent;
      final isOk = response.statusCode == HttpStatus.ok;
      if (!isPartial && !isOk) {
        throw HttpException(
          'HTTP ${response.statusCode} while downloading ${spec.displayName}',
        );
      }

      var written = isPartial ? existingBytes : 0;
      var totalBytes = spec.expectedBytes;
      if (isPartial) {
        final parsedTotal = _parseContentRangeTotal(
          response.headers.value(HttpHeaders.contentRangeHeader),
        );
        if (parsedTotal != null && parsedTotal > 0) {
          totalBytes = parsedTotal;
        } else if (response.contentLength > 0) {
          totalBytes = existingBytes + response.contentLength;
        }
      } else if (response.contentLength > 0) {
        totalBytes = response.contentLength;
      }

      sink = partFile.openWrite(
        mode: isPartial ? FileMode.append : FileMode.writeOnly,
      );

      // 拿到响应头后立即同步一次最新 totalBytes 与起始 written（例如 200 重下归零）。
      _setState(
        spec.id,
        stateOf(spec.id).copyWith(
          status: LocalModelStatus.downloading,
          downloadedBytes: written,
          totalBytes: totalBytes,
          activeSourceLabel: sourceLabel,
          errorMessage: '',
        ),
      );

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
        _setState(
          spec.id,
          stateOf(spec.id).copyWith(
            status: LocalModelStatus.downloading,
            downloadedBytes: written,
            totalBytes: totalBytes,
            bytesPerSecond: currentSpeed,
            activeSourceLabel: sourceLabel,
          ),
        );
      }

      final streamDone = Completer<void>();
      subscription = response.timeout(const Duration(seconds: 45)).listen(
        (chunk) {
          if (control.isStopped || sinkClosed) {
            if (!streamDone.isCompleted) streamDone.complete();
            return;
          }
          sink!.add(chunk);
          written += chunk.length;
          windowBytes += chunk.length;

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

      // 当暂停/取消触发时立即结束流等待，不阻塞等待服务端下一次发包或 read 超时。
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

      // 暂停时必须 flush 保证断点数据完整落盘；取消时直接 close 释放句柄。
      sinkClosed = true;
      if (!control.cancelled) {
        await sink.flush();
      }
      await sink.close();
      sink = null;

      if (!control.isStopped) {
        _setState(
          spec.id,
          stateOf(spec.id).copyWith(
            downloadedBytes: written,
            totalBytes: totalBytes > 0 ? totalBytes : written,
            bytesPerSecond: 0,
          ),
        );
      }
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

  /// 手动跟随最多 8 跳 HTTP 重定向，确保跨 CDN 跳转时保留 Range 与 User-Agent 头，
  /// 并全程监听取消/暂停中断信号。
  Future<HttpClientResponse> _openWithRedirects({
    required HttpClient client,
    required Uri initialUri,
    required int rangeStart,
    required _ActiveDownloadControl control,
  }) async {
    var uri = initialUri;
    for (var hop = 0; hop < 8; hop++) {
      if (control.isStopped) throw const _DownloadAbortedException();
      final request = await _raceWithAbort(client.getUrl(uri), control);
      if (control.isStopped) {
        try {
          request.abort();
        } catch (_) {}
        throw const _DownloadAbortedException();
      }
      control.currentRequest = request;
      request.followRedirects = false;
      request.headers.set(HttpHeaders.userAgentHeader, 'RecordingApp/2.5');
      request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
      if (rangeStart > 0) {
        request.headers.set(HttpHeaders.rangeHeader, 'bytes=$rangeStart-');
      }
      final response = await _raceWithAbort(
        request.close().timeout(const Duration(seconds: 30)),
        control,
      );
      if (control.isStopped) throw const _DownloadAbortedException();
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
    throw const HttpException('Too many redirects while downloading model');
  }

  /// 将异步网络操作与中断信号竞态：一旦暂停/取消，毫秒级立即退出且吞掉后续残余异步错误。
  static Future<T> _raceWithAbort<T>(
    Future<T> future,
    _ActiveDownloadControl control,
  ) {
    if (control.isStopped) {
      future.then((_) {}, onError: (_) {});
      return Future<T>.error(const _DownloadAbortedException());
    }
    final completer = Completer<T>();
    unawaited(
      control.onAbort.then((_) {
        if (!completer.isCompleted) {
          completer.completeError(const _DownloadAbortedException());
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

  static String _sourceLabelOf(String url) {
    final lower = url.toLowerCase();
    if (lower.contains('modelscope.cn')) return '魔搭社区 CDN';
    if (lower.contains('hf-mirror.com')) return '国内镜像备源';
    return '直连源';
  }

  static String _friendlyDownloadError(Object? error) {
    if (error == null) return '下载未完成，请检查网络后重试。';
    if (error is TimeoutException) return '下载超时，已保留断点，点击继续即可续传。';
    if (error is SocketException) return '网络连接中断，已保留断点，点击继续即可续传。';
    return '下载失败（已保留断点）：$error';
  }

  void _setState(String modelId, LocalModelState next) {
    _states[modelId] = next;
    notifyListeners();
  }

  static Future<String> _computeFileSha256(String filePath) {
    return Isolate.run(() async {
      final digest = await sha256.bind(File(filePath).openRead()).first;
      return digest.toString();
    });
  }
}
