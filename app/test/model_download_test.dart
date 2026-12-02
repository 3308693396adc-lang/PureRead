import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:pureread/ai/local_llm/llm_model_registry.dart';
import 'package:pureread/ai/local_llm/local_model_manager.dart';
import 'package:pureread/data/pureread_db.dart';
import 'package:pureread/secrets/secret_store.dart';
import 'package:pureread/speech/speech_model.dart';
import 'package:pureread/state/pureread_controller.dart';
import 'package:pureread/theme/pureread_theme.dart';
import 'package:pureread/ui/settings_sync_page.dart';

class _MemSecretStore extends SecretStore {
  String? _value;

  @override
  Future<String?> read() async => _value;

  @override
  Future<void> write(String? value) async => _value = value;
}

/// 等待直到异步条件成立，避免依赖脆弱的固定延时。
Future<void> _waitUntil(
  bool Function() predicate, {
  Duration timeout = const Duration(seconds: 5),
  Duration step = const Duration(milliseconds: 15),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!predicate()) {
    if (DateTime.now().isAfter(deadline)) {
      throw TimeoutException('等待条件超时（$timeout）');
    }
    await Future<void>.delayed(step);
  }
}

/// 在 testWidgets 环境下交替推进真实 I/O 事件循环与 FakeAsync 帧渲染。
Future<void> _pumpUntil(
  WidgetTester tester,
  bool Function() predicate, {
  Duration timeout = const Duration(seconds: 5),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!predicate()) {
    if (DateTime.now().isAfter(deadline)) {
      throw TimeoutException('Widget 等待条件超时（$timeout）');
    }
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 25)),
    );
    await tester.pump(const Duration(milliseconds: 25));
  }
  await tester.pump();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  group('1) 进度百分比与字节数格式化', () {
    test('LocalModelState 精确计算百分比、封顶 99.9% 及无 Content-Length 回退', () {
      const specWithSize = LlmModelSpec(
        id: 'test_qwen',
        displayName: 'Qwen3 4B',
        shortBadge: '主力',
        providerKind: LlmProviderKind.localLlamaCpp,
        description: '测试模型',
        fileName: 'qwen.gguf',
        expectedBytes: 2497281120, // ~2.33 GB
      );

      const zero = LocalModelState(
        spec: specWithSize,
        status: LocalModelStatus.downloading,
        downloadedBytes: 0,
        totalBytes: 2497281120,
      );
      expect(zero.progressPercent, 0.0);
      expect(zero.progressPercentLabel, '0%');
      expect(zero.progressSummaryLabel, '0% · 0 B / 2.33 GB');

      final mid = zero.copyWith(
        downloadedBytes: 1073741824, // 1.00 GB
        bytesPerSecond: 6.5 * 1024 * 1024,
      );
      expect(mid.progressPercent, closeTo(43.0, 0.1));
      expect(mid.progressPercentLabel, '43.0%');
      expect(mid.progressSummaryLabel, '43.0% · 1.00 GB / 2.33 GB');
      expect(mid.speedLabel, '6.5 MB/s');

      // 尚未进入校验/完成态时，接近 100% 封顶 99.9%
      final almostDone = zero.copyWith(downloadedBytes: 2497281119);
      expect(almostDone.progressPercentLabel, '99.9%');

      final verifying = zero.copyWith(
        status: LocalModelStatus.verifying,
        downloadedBytes: 2497281120,
      );
      expect(verifying.progressPercentLabel, '100%');
      expect(verifying.progressSummaryLabel, contains('100%'));

      final ready = zero.copyWith(
        status: LocalModelStatus.ready,
        downloadedBytes: 2497281120,
        filePath: '/tmp/qwen.gguf',
      );
      expect(ready.progress, 1.0);
      expect(ready.progressPercentLabel, '100%');

      // 服务器未返回 Content-Length（totalBytes == 0），但模型有预估大小
      const noHeaderWithSpec = LocalModelState(
        spec: specWithSize,
        status: LocalModelStatus.downloading,
        downloadedBytes: 1248640560, // 50%
        totalBytes: 0,
      );
      expect(noHeaderWithSpec.hasKnownTotalBytes, isTrue);
      expect(noHeaderWithSpec.progressPercentLabel, '50.0%');
      expect(noHeaderWithSpec.progressSummaryLabel, contains('50.0%'));

      // 既无 Content-Length 也无预估大小时，仍清晰展示已下载字节数
      const unknownSpec = LlmModelSpec(
        id: 'unknown_size',
        displayName: '未知大小模型',
        shortBadge: '测试',
        providerKind: LlmProviderKind.localLlamaCpp,
        description: '',
        fileName: 'unknown.gguf',
        expectedBytes: 0,
      );
      const unknownState = LocalModelState(
        spec: unknownSpec,
        status: LocalModelStatus.downloading,
        downloadedBytes: 12 * 1024 * 1024,
        totalBytes: 0,
      );
      expect(unknownState.hasKnownTotalBytes, isFalse);
      expect(unknownState.progressPercentLabel, isEmpty);
      expect(unknownState.progressSummaryLabel, '已下载 12.0 MB');
    });

    test('SpeechModelDownloadState 格式化百分比与未知总大小回退', () {
      const st = SpeechModelDownloadState(
        status: SpeechModelStatus.downloading,
        downloadedBytes: 119774867,
        totalBytes: SpeechModel.totalBytes,
        bytesPerSecond: 3.2 * 1024 * 1024,
      );
      expect(st.progressPercent, closeTo(50.0, 0.05));
      expect(st.progressPercentLabel, '50.0%');
      expect(st.progressSummaryLabel, '50.0% · 114.2 MB / 228.5 MB');
      expect(st.speedLabel, '3.2 MB/s');

      const unknown = SpeechModelDownloadState(
        status: SpeechModelStatus.downloading,
        downloadedBytes: 512 * 1024,
        totalBytes: 0,
      );
      expect(unknown.hasKnownTotalBytes, isFalse);
      expect(unknown.progressSummaryLabel, '已下载 512.0 KB');
    });
  });

  group('2) LocalModelManager 即时暂停、续传、彻底取消与重下', () {
    test('流挂起时 pauseDownload 立即中断且保留断点，恢复后 Range 206 续传完成', () async {
      final tmp = await Directory.systemTemp.createTemp('pureread_llm_pause_');
      addTearDown(() => tmp.delete(recursive: true));

      final payload = List<int>.generate(100 * 1024, (i) => (i * 17 + 3) & 0xFF);
      final payloadHash = sha256.convert(payload).toString();
      const firstChunkSize = 40 * 1024;
      final sawRanges = <String?>[];
      final stallCompleters = <Completer<void>>[];

      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() async {
        for (final c in stallCompleters) {
          if (!c.isCompleted) c.complete();
        }
        await server.close(force: true);
      });

      var requestCount = 0;
      server.listen((req) async {
        requestCount++;
        final rangeHeader = req.headers.value(HttpHeaders.rangeHeader);
        sawRanges.add(rangeHeader);

        if (requestCount == 1) {
          // 第一次请求：发送 40 KB 后刻意挂起连接，验证暂停能立刻中断而不等待超时
          req.response.statusCode = HttpStatus.ok;
          req.response.headers.set(HttpHeaders.contentLengthHeader, payload.length);
          req.response.add(payload.sublist(0, firstChunkSize));
          await req.response.flush();
          final stall = Completer<void>();
          stallCompleters.add(stall);
          await stall.future.timeout(
            const Duration(seconds: 10),
            onTimeout: () {},
          );
          try {
            await req.response.close();
          } catch (_) {}
          return;
        }

        // 第二次请求：支持 HTTP Range 206 续传
        var start = 0;
        if (rangeHeader != null && rangeHeader.startsWith('bytes=')) {
          final part = rangeHeader.substring(6).split('-').first;
          start = int.tryParse(part) ?? 0;
        }
        req.response.statusCode = HttpStatus.partialContent;
        req.response.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes $start-${payload.length - 1}/${payload.length}',
        );
        req.response.headers.set(
          HttpHeaders.contentLengthHeader,
          payload.length - start,
        );
        req.response.add(payload.sublist(start));
        await req.response.close();
      });

      final spec = LlmModelSpec(
        id: 'test_pause_model',
        displayName: 'Test Model',
        shortBadge: '测试',
        providerKind: LlmProviderKind.localLlamaCpp,
        description: '暂停续传测试',
        fileName: 'test_pause.gguf',
        expectedBytes: payload.length,
        expectedSha256: payloadHash,
        primaryUrl: 'http://127.0.0.1:${server.port}/model.gguf',
      );

      final manager = LocalModelManager(
        modelsDirectoryProvider: () async => Directory(p.join(tmp.path, 'models')),
        verifySha256: true,
        catalogOverride: [spec],
      );

      final downloadFuture = manager.startOrResumeDownload(spec.id);
      await _waitUntil(
        () => manager.stateOf(spec.id).downloadedBytes >= firstChunkSize,
      );

      final sw = Stopwatch()..start();
      await manager.pauseDownload(spec.id);
      await downloadFuture;
      sw.stop();

      // 必须在毫秒/百毫秒级立即中断，绝不等待 45 秒超时
      expect(sw.elapsedMilliseconds, lessThan(1500));

      final pausedState = manager.stateOf(spec.id);
      expect(pausedState.status, LocalModelStatus.paused);
      expect(pausedState.downloadedBytes, firstChunkSize);
      expect(pausedState.progressPercentLabel, '40.0%');

      final partFile = File(p.join(tmp.path, 'models', '${spec.fileName}.part'));
      expect(await partFile.exists(), isTrue);
      expect(await partFile.length(), firstChunkSize);

      // 恢复下载，验证 Range 续传成功
      await manager.startOrResumeDownload(spec.id);
      expect(sawRanges.length, 2);
      expect(sawRanges[1], 'bytes=$firstChunkSize-');

      final readyState = manager.stateOf(spec.id);
      expect(readyState.status, LocalModelStatus.ready);
      expect(readyState.progressPercentLabel, '100%');
      expect(await partFile.exists(), isFalse);
      expect(await File(readyState.filePath).readAsBytes(), equals(payload));
    });

    test('下载中彻底 cancelDownload 立即中断、清理 .part 并允许重新下载成功', () async {
      final tmp = await Directory.systemTemp.createTemp('pureread_llm_cancel_');
      addTearDown(() => tmp.delete(recursive: true));

      final payload = List<int>.generate(80 * 1024, (i) => (i * 29 + 5) & 0xFF);
      final payloadHash = sha256.convert(payload).toString();
      const firstChunkSize = 30 * 1024;
      final sawRanges = <String?>[];
      final stallCompleters = <Completer<void>>[];

      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() async {
        for (final c in stallCompleters) {
          if (!c.isCompleted) c.complete();
        }
        await server.close(force: true);
      });

      var attempt = 0;
      server.listen((req) async {
        attempt++;
        sawRanges.add(req.headers.value(HttpHeaders.rangeHeader));

        if (attempt == 1) {
          req.response.statusCode = HttpStatus.ok;
          req.response.headers.set(HttpHeaders.contentLengthHeader, payload.length);
          req.response.add(payload.sublist(0, firstChunkSize));
          await req.response.flush();
          final stall = Completer<void>();
          stallCompleters.add(stall);
          await stall.future.timeout(
            const Duration(seconds: 10),
            onTimeout: () {},
          );
          try {
            await req.response.close();
          } catch (_) {}
          return;
        }

        // 取消后的重新下载应从 0 开始完整下发
        req.response.statusCode = HttpStatus.ok;
        req.response.headers.set(HttpHeaders.contentLengthHeader, payload.length);
        req.response.add(payload);
        await req.response.close();
      });

      final spec = LlmModelSpec(
        id: 'test_cancel_model',
        displayName: 'Cancel Model',
        shortBadge: '测试',
        providerKind: LlmProviderKind.localLlamaCpp,
        description: '取消清理测试',
        fileName: 'test_cancel.gguf',
        expectedBytes: payload.length,
        expectedSha256: payloadHash,
        primaryUrl: 'http://127.0.0.1:${server.port}/cancel.gguf',
      );

      final manager = LocalModelManager(
        modelsDirectoryProvider: () async => Directory(p.join(tmp.path, 'models')),
        verifySha256: true,
        catalogOverride: [spec],
      );

      final firstRun = manager.startOrResumeDownload(spec.id);
      await _waitUntil(
        () => manager.stateOf(spec.id).downloadedBytes >= firstChunkSize,
      );

      final sw = Stopwatch()..start();
      await manager.cancelDownload(spec.id);
      await firstRun;
      sw.stop();

      expect(sw.elapsedMilliseconds, lessThan(1500));

      final resetState = manager.stateOf(spec.id);
      expect(resetState.status, LocalModelStatus.notDownloaded);
      expect(resetState.downloadedBytes, 0);
      expect(resetState.progress, 0.0);

      final partFile = File(p.join(tmp.path, 'models', '${spec.fileName}.part'));
      final finalFile = File(p.join(tmp.path, 'models', spec.fileName));
      expect(await partFile.exists(), isFalse);
      expect(await finalFile.exists(), isFalse);

      // 取消后重新点击下载应从头完整成功
      await manager.startOrResumeDownload(spec.id);
      expect(sawRanges.length, 2);
      expect(sawRanges[1], isNull);
      expect(manager.stateOf(spec.id).status, LocalModelStatus.ready);
      expect(await finalFile.readAsBytes(), equals(payload));
    });

    test('等待响应头阶段挂起时 cancelDownload 也能毫秒级中断', () async {
      final tmp = await Directory.systemTemp.createTemp('pureread_llm_hdr_');
      addTearDown(() => tmp.delete(recursive: true));

      final headerStall = Completer<void>();
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() async {
        if (!headerStall.isCompleted) headerStall.complete();
        await server.close(force: true);
      });

      final gotRequest = Completer<void>();
      server.listen((req) async {
        if (!gotRequest.isCompleted) gotRequest.complete();
        // 故意不返回任何响应头
        await headerStall.future.timeout(
          const Duration(seconds: 10),
          onTimeout: () {},
        );
        try {
          await req.response.close();
        } catch (_) {}
      });

      final spec = LlmModelSpec(
        id: 'test_hdr_stall',
        displayName: 'Header Stall Model',
        shortBadge: '测试',
        providerKind: LlmProviderKind.localLlamaCpp,
        description: '',
        fileName: 'hdr_stall.gguf',
        expectedBytes: 1024,
        primaryUrl: 'http://127.0.0.1:${server.port}/stall',
      );

      final manager = LocalModelManager(
        modelsDirectoryProvider: () async => Directory(p.join(tmp.path, 'models')),
        verifySha256: false,
        catalogOverride: [spec],
      );

      final run = manager.startOrResumeDownload(spec.id);
      await gotRequest.future;

      final sw = Stopwatch()..start();
      await manager.cancelDownload(spec.id);
      await run;
      sw.stop();

      expect(sw.elapsedMilliseconds, lessThan(1500));
      expect(manager.stateOf(spec.id).status, LocalModelStatus.notDownloaded);
    });

    test('服务端未返回 Content-Length 时以预估大小正常上报百分比并完成下载', () async {
      final tmp = await Directory.systemTemp.createTemp('pureread_llm_nocl_');
      addTearDown(() => tmp.delete(recursive: true));

      final payload = List<int>.generate(60 * 1024, (i) => i & 0xFF);
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      server.listen((req) async {
        req.response.statusCode = HttpStatus.ok;
        // 显式走 chunked 传输，不返回 Content-Length
        req.response.headers.chunkedTransferEncoding = true;
        req.response.add(payload.sublist(0, 30 * 1024));
        await req.response.flush();
        await Future<void>.delayed(const Duration(milliseconds: 60));
        req.response.add(payload.sublist(30 * 1024));
        await req.response.close();
      });

      final spec = LlmModelSpec(
        id: 'test_no_cl',
        displayName: 'Chunked Model',
        shortBadge: '测试',
        providerKind: LlmProviderKind.localLlamaCpp,
        description: '',
        fileName: 'chunked.gguf',
        expectedBytes: payload.length,
        primaryUrl: 'http://127.0.0.1:${server.port}/chunked',
      );

      final manager = LocalModelManager(
        modelsDirectoryProvider: () async => Directory(p.join(tmp.path, 'models')),
        verifySha256: false,
        catalogOverride: [spec],
      );

      final seenSummaries = <String>[];
      manager.addListener(() {
        final st = manager.stateOf(spec.id);
        if (st.isDownloading && st.downloadedBytes > 0) {
          seenSummaries.add(st.progressSummaryLabel);
        }
      });

      await manager.startOrResumeDownload(spec.id);
      expect(seenSummaries.any((s) => s.contains('%') && s.contains('/')), isTrue);
      expect(manager.stateOf(spec.id).status, LocalModelStatus.ready);
      expect(manager.stateOf(spec.id).progressPercentLabel, '100%');
    });

    test('暂停态调用 cancelDownload 会清理断点分片并重置为未下载', () async {
      final tmp = await Directory.systemTemp.createTemp('pureread_llm_p2c_');
      addTearDown(() => tmp.delete(recursive: true));

      final modelsDir = Directory(p.join(tmp.path, 'models'))..createSync();
      final partFile = File(p.join(modelsDir.path, 'p2c.gguf.part'));
      await partFile.writeAsBytes(List<int>.filled(25 * 1024, 1));

      const spec = LlmModelSpec(
        id: 'test_p2c',
        displayName: 'Pause To Cancel',
        shortBadge: '测试',
        providerKind: LlmProviderKind.localLlamaCpp,
        description: '',
        fileName: 'p2c.gguf',
        expectedBytes: 100 * 1024,
      );

      final manager = LocalModelManager(
        modelsDirectoryProvider: () async => modelsDir,
        verifySha256: false,
        catalogOverride: [spec],
      );
      await manager.refresh();
      expect(manager.stateOf(spec.id).status, LocalModelStatus.paused);
      expect(manager.stateOf(spec.id).progressPercentLabel, '25.0%');

      await manager.cancelDownload(spec.id);
      expect(manager.stateOf(spec.id).status, LocalModelStatus.notDownloaded);
      expect(manager.stateOf(spec.id).downloadedBytes, 0);
      expect(await partFile.exists(), isFalse);
    });
  });

  group('3) SpeechModel 离线语音模型进度、暂停续传与彻底取消', () {
    test('跨文件下载中取消可立即中断并清理 .download 与半成品文件，随后重下成功', () async {
      final tmp = await Directory.systemTemp.createTemp('pureread_speech_');
      addTearDown(() => tmp.delete(recursive: true));

      final onnxBytes = List<int>.generate(40 * 1024, (i) => (i * 11 + 1) & 0xFF);
      final tokensBytes = List<int>.generate(20 * 1024, (i) => (i * 7 + 2) & 0xFF);
      final onnxHash = sha256.convert(onnxBytes).toString();
      final tokensHash = sha256.convert(tokensBytes).toString();

      final stallCompleters = <Completer<void>>[];
      var tokensAttempt = 0;

      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() async {
        for (final c in stallCompleters) {
          if (!c.isCompleted) c.complete();
        }
        await server.close(force: true);
      });

      server.listen((req) async {
        final path = req.uri.path;
        if (path.endsWith('/model.int8.onnx')) {
          req.response.statusCode = HttpStatus.ok;
          req.response.headers.set(HttpHeaders.contentLengthHeader, onnxBytes.length);
          req.response.add(onnxBytes);
          await req.response.close();
          return;
        }
        if (path.endsWith('/tokens.txt')) {
          tokensAttempt++;
          if (tokensAttempt == 1) {
            // 第二个文件发一半后挂起，验证取消会连带清理临时文件与已下完的半成品 onnx
            req.response.statusCode = HttpStatus.ok;
            req.response.headers.set(HttpHeaders.contentLengthHeader, tokensBytes.length);
            req.response.add(tokensBytes.sublist(0, 10 * 1024));
            await req.response.flush();
            final stall = Completer<void>();
            stallCompleters.add(stall);
            await stall.future.timeout(
              const Duration(seconds: 10),
              onTimeout: () {},
            );
            try {
              await req.response.close();
            } catch (_) {}
            return;
          }
          req.response.statusCode = HttpStatus.ok;
          req.response.headers.set(HttpHeaders.contentLengthHeader, tokensBytes.length);
          req.response.add(tokensBytes);
          await req.response.close();
          return;
        }
        req.response.statusCode = HttpStatus.notFound;
        await req.response.close();
      });

      final speechDir = Directory(p.join(tmp.path, 'speech'));
      final speech = SpeechModel(
        speechDir,
        originsOverride: ['http://127.0.0.1:${server.port}'],
        filesOverride: {
          'model.int8.onnx': onnxHash,
          'tokens.txt': tokensHash,
        },
        fileSizesOverride: {
          'model.int8.onnx': onnxBytes.length,
          'tokens.txt': tokensBytes.length,
        },
        verifySha256: true,
      );

      final firstRun = speech.startOrResumeDownload();
      await _waitUntil(
        () => speech.state.downloadedBytes >= onnxBytes.length + 10 * 1024,
      );

      // 此时进度应为 (40+10)/60 = 83.3%
      expect(speech.state.progressPercentLabel, '83.3%');
      expect(speech.state.progressSummaryLabel, contains('83.3%'));

      final sw = Stopwatch()..start();
      await speech.cancelDownload();
      await firstRun;
      sw.stop();

      expect(sw.elapsedMilliseconds, lessThan(1500));
      expect(speech.state.status, SpeechModelStatus.notDownloaded);
      expect(speech.state.downloadedBytes, 0);
      expect(await speech.ready(), isFalse);
      expect(await File(p.join(speechDir.path, 'tokens.txt.download')).exists(), isFalse);
      expect(await File(p.join(speechDir.path, 'model.int8.onnx')).exists(), isFalse);

      // 取消后再次下载应完整就绪
      await speech.startOrResumeDownload();
      expect(speech.state.status, SpeechModelStatus.ready);
      expect(speech.state.progressPercentLabel, '100%');
      expect(await speech.ready(), isTrue);
    });

    test('语音模型暂停保留分片并支持 HTTP Range 206 续传完成', () async {
      final tmp = await Directory.systemTemp.createTemp('pureread_speech_pause_');
      addTearDown(() => tmp.delete(recursive: true));

      final onnxBytes = List<int>.generate(60 * 1024, (i) => (i * 13 + 9) & 0xFF);
      final onnxHash = sha256.convert(onnxBytes).toString();
      const firstPart = 24 * 1024;
      final sawRanges = <String?>[];
      final stallCompleters = <Completer<void>>[];
      var count = 0;

      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() async {
        for (final c in stallCompleters) {
          if (!c.isCompleted) c.complete();
        }
        await server.close(force: true);
      });

      server.listen((req) async {
        count++;
        final range = req.headers.value(HttpHeaders.rangeHeader);
        sawRanges.add(range);
        if (count == 1) {
          req.response.statusCode = HttpStatus.ok;
          req.response.headers.set(HttpHeaders.contentLengthHeader, onnxBytes.length);
          req.response.add(onnxBytes.sublist(0, firstPart));
          await req.response.flush();
          final stall = Completer<void>();
          stallCompleters.add(stall);
          await stall.future.timeout(
            const Duration(seconds: 10),
            onTimeout: () {},
          );
          try {
            await req.response.close();
          } catch (_) {}
          return;
        }
        var start = 0;
        if (range != null && range.startsWith('bytes=')) {
          start = int.tryParse(range.substring(6).split('-').first) ?? 0;
        }
        req.response.statusCode = HttpStatus.partialContent;
        req.response.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes $start-${onnxBytes.length - 1}/${onnxBytes.length}',
        );
        req.response.headers.set(HttpHeaders.contentLengthHeader, onnxBytes.length - start);
        req.response.add(onnxBytes.sublist(start));
        await req.response.close();
      });

      final speechDir = Directory(p.join(tmp.path, 'speech'));
      final speech = SpeechModel(
        speechDir,
        originsOverride: ['http://127.0.0.1:${server.port}'],
        filesOverride: {'model.int8.onnx': onnxHash},
        fileSizesOverride: {'model.int8.onnx': onnxBytes.length},
        verifySha256: true,
      );

      final firstRun = speech.startOrResumeDownload();
      await _waitUntil(() => speech.state.downloadedBytes >= firstPart);

      await speech.pauseDownload();
      await firstRun;

      expect(speech.state.status, SpeechModelStatus.paused);
      expect(speech.state.progressPercentLabel, '40.0%');
      expect(await File(p.join(speechDir.path, 'model.int8.onnx.download')).exists(), isTrue);

      await speech.startOrResumeDownload();
      expect(sawRanges, [null, 'bytes=$firstPart-']);
      expect(speech.state.status, SpeechModelStatus.ready);
      expect(await speech.ready(), isTrue);
    });

    test('校验阶段（全部文件已落盘、进入 verifying）点击取消会彻底清理目标文件且 refresh 不复活', () async {
      final tmp = await Directory.systemTemp.createTemp('pureread_speech_ver_');
      addTearDown(() => tmp.delete(recursive: true));

      final onnxBytes = List<int>.generate(64 * 1024, (i) => (i * 19 + 5) & 0xFF);
      final tokensBytes = List<int>.generate(16 * 1024, (i) => (i * 3 + 11) & 0xFF);
      final onnxHash = sha256.convert(onnxBytes).toString();
      final tokensHash = sha256.convert(tokensBytes).toString();

      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      server.listen((req) async {
        if (req.uri.path.endsWith('/model.int8.onnx')) {
          req.response.statusCode = HttpStatus.ok;
          req.response.headers.set(HttpHeaders.contentLengthHeader, onnxBytes.length);
          req.response.add(onnxBytes);
          await req.response.close();
          return;
        }
        if (req.uri.path.endsWith('/tokens.txt')) {
          req.response.statusCode = HttpStatus.ok;
          req.response.headers.set(HttpHeaders.contentLengthHeader, tokensBytes.length);
          req.response.add(tokensBytes);
          await req.response.close();
          return;
        }
        req.response.statusCode = HttpStatus.notFound;
        await req.response.close();
      });

      final speechDir = Directory(p.join(tmp.path, 'speech'));
      final speech = SpeechModel(
        speechDir,
        originsOverride: ['http://127.0.0.1:${server.port}'],
        filesOverride: {
          'model.int8.onnx': onnxHash,
          'tokens.txt': tokensHash,
        },
        fileSizesOverride: {
          'model.int8.onnx': onnxBytes.length,
          'tokens.txt': tokensBytes.length,
        },
        verifySha256: true,
      );

      // 当两个文件均已 rename 到正式路径（磁盘已满足 ready() 条件）并进入最终全量 verifying 阶段时触发取消
      Future<void>? cancelFuture;
      var targetsExistedBeforeCancel = false;
      void onStateChanged() {
        final bothTargetsOnDisk =
            File(p.join(speechDir.path, 'model.int8.onnx')).existsSync() &&
            File(p.join(speechDir.path, 'tokens.txt')).existsSync();
        if (cancelFuture == null &&
            speech.state.isVerifying &&
            bothTargetsOnDisk) {
          targetsExistedBeforeCancel = true;
          cancelFuture = speech.cancelDownload();
        }
      }

      speech.addListener(onStateChanged);
      await speech.startOrResumeDownload();
      speech.removeListener(onStateChanged);
      expect(targetsExistedBeforeCancel, isTrue);
      expect(cancelFuture, isNotNull);
      await cancelFuture;

      // 确认状态为 notDownloaded 且磁盘目标文件与临时文件均已彻底清除
      expect(speech.state.status, SpeechModelStatus.notDownloaded);
      expect(speech.state.downloadedBytes, 0);
      expect(await speech.ready(), isFalse);
      expect(await File(p.join(speechDir.path, 'model.int8.onnx')).exists(), isFalse);
      expect(await File(p.join(speechDir.path, 'tokens.txt')).exists(), isFalse);
      expect(await File(p.join(speechDir.path, 'model.int8.onnx.download')).exists(), isFalse);
      expect(await File(p.join(speechDir.path, 'tokens.txt.download')).exists(), isFalse);

      // refresh() 后绝不能从残留磁盘文件“复活”为 ready
      await speech.refresh();
      expect(speech.state.status, SpeechModelStatus.notDownloaded);
      expect(await speech.ready(), isFalse);

      // 再次下载可正常完成并就绪
      await speech.startOrResumeDownload();
      expect(speech.state.status, SpeechModelStatus.ready);
      expect(await speech.ready(), isTrue);
    });
  });

  group('4) SettingsSyncPage 手机窄屏下载进度百分比与暂停/取消交互', () {
    testWidgets('离线 LLM 与语音模型在 390x844 下完整展示百分比、暂停/继续与取消且无溢出', (tester) async {
      final tmp = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('pureread_settings_dl_'),
      ))!;
      addTearDown(() => tester.runAsync(() => tmp.delete(recursive: true)));

      final llmPayload = List<int>.generate(100 * 1024, (i) => (i * 5 + 1) & 0xFF);
      final speechPayload = List<int>.generate(50 * 1024, (i) => (i * 3 + 7) & 0xFF);
      final stallCompleters = <Completer<void>>[];

      late HttpServer server;
      var llmAttempt = 0;
      var speechAttempt = 0;

      await tester.runAsync(() async {
        server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        server.listen((req) async {
          if (req.uri.path == '/llm.gguf') {
            llmAttempt++;
            if (llmAttempt == 1) {
              req.response.statusCode = HttpStatus.ok;
              req.response.headers.set(HttpHeaders.contentLengthHeader, llmPayload.length);
              req.response.add(llmPayload.sublist(0, 42 * 1024));
              await req.response.flush();
              final stall = Completer<void>();
              stallCompleters.add(stall);
              await stall.future.timeout(
                const Duration(seconds: 10),
                onTimeout: () {},
              );
              try {
                await req.response.close();
              } catch (_) {}
              return;
            }
            req.response.statusCode = HttpStatus.ok;
            req.response.headers.set(HttpHeaders.contentLengthHeader, llmPayload.length);
            req.response.add(llmPayload);
            await req.response.close();
            return;
          }

          if (req.uri.path.endsWith('/model.int8.onnx')) {
            speechAttempt++;
            if (speechAttempt == 1) {
              req.response.statusCode = HttpStatus.ok;
              req.response.headers.set(HttpHeaders.contentLengthHeader, speechPayload.length);
              req.response.add(speechPayload.sublist(0, 20 * 1024));
              await req.response.flush();
              final stall = Completer<void>();
              stallCompleters.add(stall);
              await stall.future.timeout(
                const Duration(seconds: 10),
                onTimeout: () {},
              );
              try {
                await req.response.close();
              } catch (_) {}
              return;
            }
            req.response.statusCode = HttpStatus.ok;
            req.response.headers.set(HttpHeaders.contentLengthHeader, speechPayload.length);
            req.response.add(speechPayload);
            await req.response.close();
            return;
          }

          req.response.statusCode = HttpStatus.notFound;
          await req.response.close();
        });
      });
      addTearDown(() async {
        await tester.runAsync(() async {
          for (final c in stallCompleters) {
            if (!c.isCompleted) c.complete();
          }
          await server.close(force: true);
        });
      });

      late PureReadController controller;
      late LlmModelSpec llmSpec;
      await tester.runAsync(() async {
        llmSpec = LlmModelSpec(
          id: 'ui_qwen_4b',
          displayName: 'Qwen3 4B',
          shortBadge: '主力',
          providerKind: LlmProviderKind.localLlamaCpp,
          description: '主力离线，质量更高（建议 12G+ 内存）',
          fileName: 'ui_qwen_4b.gguf',
          expectedBytes: llmPayload.length,
          primaryUrl: 'http://127.0.0.1:${server.port}/llm.gguf',
        );

        final db = await PureReadDb.open(p.join(tmp.path, 'ui.sqlite'));
        final booksDir = Directory(p.join(tmp.path, 'books'))..createSync();
        final modelManager = LocalModelManager(
          modelsDirectoryProvider: () async => Directory(p.join(tmp.path, 'models')),
          verifySha256: false,
          catalogOverride: [llmSpec],
        );
        final speechModel = SpeechModel(
          Directory(p.join(tmp.path, 'speech')),
          originsOverride: ['http://127.0.0.1:${server.port}'],
          filesOverride: {'model.int8.onnx': ''},
          fileSizesOverride: {'model.int8.onnx': speechPayload.length},
          verifySha256: false,
        );
        controller = PureReadController(
          db: db,
          booksDir: booksDir,
          settingsFile: File(p.join(tmp.path, 'settings.json')),
          settings: PureReadSettings(),
          secrets: _MemSecretStore(),
          modelManager: modelManager,
          speechModel: speechModel,
        );
        await controller.refreshEnvironment();
      });
      addTearDown(() => tester.runAsync(() async {
        controller.dispose();
        controller.db.close();
      }));

      await tester.binding.setSurfaceSize(const Size(390, 844));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.pumpWidget(
        MaterialApp(
          theme: buildPureReadTheme(Brightness.light),
          home: SettingsSyncPage(controller: controller),
        ),
      );
      await tester.pumpAndSettle();

      // 1) 点击离线 LLM 下载 -> 展示百分比 42.0% + 暂停/取消按钮
      await tester.tap(find.byKey(const ValueKey('btn-download-model-ui_qwen_4b')));
      await tester.pump();
      await _pumpUntil(
        tester,
        () =>
            controller.modelManager.stateOf('ui_qwen_4b').downloadedBytes >=
            42 * 1024,
      );

      expect(find.byKey(const ValueKey('local-model-progress-ui_qwen_4b')), findsOneWidget);
      expect(find.textContaining('42.0%'), findsOneWidget);
      expect(find.byKey(const ValueKey('btn-pause-model-ui_qwen_4b')), findsOneWidget);
      expect(find.byKey(const ValueKey('btn-cancel-model-ui_qwen_4b')), findsOneWidget);

      // 2) 点击暂停 -> 展示已暂停百分比 + 继续/取消按钮
      await tester.tap(find.byKey(const ValueKey('btn-pause-model-ui_qwen_4b')));
      await tester.pump();
      await _pumpUntil(
        tester,
        () => controller.modelManager.stateOf('ui_qwen_4b').isPaused,
      );

      expect(find.text('已暂停'), findsOneWidget);
      expect(find.textContaining('42.0%'), findsOneWidget);
      expect(find.byKey(const ValueKey('btn-resume-model-ui_qwen_4b')), findsOneWidget);
      expect(find.byKey(const ValueKey('btn-cancel-model-ui_qwen_4b')), findsOneWidget);

      // 3) 点击取消 -> 清理临时分片并恢复“下载”按钮
      await tester.tap(find.byKey(const ValueKey('btn-cancel-model-ui_qwen_4b')));
      await tester.pump();
      await _pumpUntil(
        tester,
        () =>
            controller.modelManager.stateOf('ui_qwen_4b').status ==
            LocalModelStatus.notDownloaded,
      );

      expect(find.byKey(const ValueKey('btn-download-model-ui_qwen_4b')), findsOneWidget);
      expect(find.byKey(const ValueKey('local-model-progress-ui_qwen_4b')), findsNothing);

      // 4) 再次点击下载 -> 正常完成并展示“移除”按钮
      await tester.tap(find.byKey(const ValueKey('btn-download-model-ui_qwen_4b')));
      await tester.pump();
      await _pumpUntil(
        tester,
        () => controller.modelManager.stateOf('ui_qwen_4b').isReady,
      );
      expect(find.byKey(const ValueKey('btn-delete-model-ui_qwen_4b')), findsOneWidget);

      // 5) 滚动到语音输入卡片 -> 测试离线语音模型百分比与取消中断
      final listScrollable = find
          .descendant(
            of: find.byKey(const ValueKey('settings-list-view')),
            matching: find.byType(Scrollable),
          )
          .first;
      await tester.scrollUntilVisible(
        find.byKey(const ValueKey('btn-download-speech-model')),
        200,
        scrollable: listScrollable,
      );
      await tester.pump();

      await tester.tap(find.byKey(const ValueKey('btn-download-speech-model')));
      await tester.pump();
      await _pumpUntil(
        tester,
        () => controller.speechModel!.state.downloadedBytes >= 20 * 1024,
      );

      await tester.scrollUntilVisible(
        find.byKey(const ValueKey('btn-cancel-speech-model')),
        120,
        scrollable: listScrollable,
      );
      await tester.pump();

      expect(find.byKey(const ValueKey('speech-model-progress')), findsOneWidget);
      expect(find.textContaining('40.0%'), findsOneWidget);
      expect(find.byKey(const ValueKey('btn-pause-speech-model')), findsOneWidget);
      expect(find.byKey(const ValueKey('btn-cancel-speech-model')), findsOneWidget);

      // 点击取消语音模型下载 -> 清理恢复为“下载”
      await tester.tap(find.byKey(const ValueKey('btn-cancel-speech-model')));
      await tester.pump();
      await _pumpUntil(
        tester,
        () =>
            controller.speechModel!.state.status ==
            SpeechModelStatus.notDownloaded,
      );

      expect(find.byKey(const ValueKey('btn-download-speech-model')), findsOneWidget);
      expect(find.byKey(const ValueKey('speech-model-progress')), findsNothing);

      // 确认全程无 RenderFlex overflow 或任何异常
      final err = tester.takeException();
      expect(err, isNull, reason: err is FlutterError ? err.toStringDeep() : '$err');

      await tester.pumpWidget(const SizedBox.shrink());
    });
  });
}
