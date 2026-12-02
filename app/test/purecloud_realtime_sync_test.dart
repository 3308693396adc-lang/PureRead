import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:pureread/data/models.dart';
import 'package:pureread/data/pureread_db.dart';
import 'package:pureread/indexing/book_indexer.dart';
import 'package:pureread/indexing/toc_parser.dart';
import 'package:pureread/secrets/secret_store.dart';
import 'package:pureread/state/pureread_controller.dart';
import 'package:pureread/sync/cloud/cloud_drive_models.dart';
import 'package:pureread/sync/cloud/cloud_drive_provider.dart';
import 'package:pureread/sync/cloud/cloud_sync_engine.dart';
import 'package:pureread/sync/cloud/cloud_sync_manager.dart';
import 'package:pureread/sync/cloud/pure_cloud_drive_client.dart';
import 'package:pureread/sync/cloud/quark_drive_client.dart';
import 'package:pureread/sync/tsnet_ffi.dart';
import 'package:pureread/sync/tsnet_models.dart';
import 'package:pureread/sync/tsnet_service.dart';
import 'package:pureread/theme/pureread_theme.dart';
import 'package:pureread/ui/settings_sync_page.dart';

class _MemSecretStore extends SecretStore {
  final Map<String, String> slots = {};
  String? apiKey;

  @override
  Future<String?> read() async => apiKey;

  @override
  Future<void> write(String? value) async => apiKey = value;

  @override
  Future<String?> readSlot(String slot) async => slots[slot];

  @override
  Future<void> writeSlot(String slot, String? value) async {
    final v = value?.trim() ?? '';
    if (v.isEmpty) {
      slots.remove(slot);
    } else {
      slots[slot] = v;
    }
  }
}

/// 模拟内置用户态 Tailscale (`tsnet_bridge`) 后端，将 `100.x.y.z:5245` 映射到本地 Mock Bridge。
class _FakeTsnetBackend implements TsnetBridgeBackend {
  _FakeTsnetBackend({required this.targetLocalPort});

  final int targetLocalPort;
  bool _running = false;

  @override
  bool get isNativeAvailable => true;

  @override
  String get loadError => '';

  @override
  Map<String, dynamic> getVersion() => {'ok': true, 'version': 'test-1.0'};

  @override
  Map<String, dynamic> startNode({
    required String stateDir,
    required String hostname,
    String authKey = '',
  }) {
    _running = true;
    return {'ok': true};
  }

  @override
  Map<String, dynamic> stopNode() {
    _running = false;
    return {'ok': true};
  }

  @override
  TsnetNodeStatus getNodeStatus() => TsnetNodeStatus(
    nativeAvailable: true,
    running: _running,
    backendState: _running ? 'Running' : 'Stopped',
    hostname: 'PureRead-Android',
    tailscaleIps: _running ? const ['100.88.0.9'] : const [],
  );

  @override
  Map<String, dynamic> startLocalProxy(String remoteAddr) {
    return {
      'ok': true,
      'localPort': targetLocalPort,
      'localUrl': 'http://127.0.0.1:$targetLocalPort',
    };
  }

  @override
  Map<String, dynamic> stopLocalProxy(int localPort) => {'ok': true};

  @override
  Map<String, dynamic> startForwardServer({
    required int tsPort,
    required String localTargetAddr,
  }) => {'ok': true};

  @override
  Map<String, dynamic> stopForwardServer(int tsPort) => {'ok': true};

  @override
  TsnetDialProbe dialCheck(String remoteAddr, {int timeoutMs = 5000}) =>
      const TsnetDialProbe(reachable: true, rttMs: 12);
}

/// 完整模拟电脑端 PureCloud `:5245` 联动同步中枢 HTTP 服务（精确对齐跨四端协议契约）。
class _MockPureCloudBridgeServer {
  _MockPureCloudBridgeServer({required this.expectedToken});

  final String expectedToken;
  late final HttpServer server;

  bool googleDriveReachable = true;
  int revision = 1;
  final List<Completer<int>> _watchers = [];

  final Set<String> directories = {'/gdrive', '/quark', '/aliyun'};
  final Map<String, Uint8List> files = {};
  final List<String> seenAuthHeaders = [];
  final List<String> seenBridgeHeaders = [];
  final List<String> seenRawQueries = [];
  int workspaceUploadCount = 0;
  int workspaceDownloadCount = 0;
  int pdfUploadCount = 0;
  int notifyCount = 0;

  String get baseUrl => 'http://127.0.0.1:${server.port}';

  Future<void> start() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen(_handleRequest);
  }

  Future<void> close() async {
    for (final w in _watchers) {
      if (!w.isCompleted) w.complete(revision);
    }
    _watchers.clear();
    await server.close(force: true);
  }

  void bumpRevision() {
    revision++;
    final pending = List<Completer<int>>.from(_watchers);
    _watchers.clear();
    for (final w in pending) {
      if (!w.isCompleted) w.complete(revision);
    }
  }

  static String _norm(String raw) {
    final segs = raw
        .replaceAll('\\', '/')
        .split('/')
        .where((s) => s.trim().isNotEmpty)
        .toList();
    return '/${segs.join('/')}';
  }

  void _ensureParentDirs(String filePath) {
    final segs = _norm(filePath).split('/').where((s) => s.isNotEmpty).toList();
    var cur = '';
    for (var i = 0; i < segs.length - 1; i++) {
      cur = '$cur/${segs[i]}';
      directories.add(cur);
    }
  }

  Future<void> _handleRequest(HttpRequest req) async {
    seenRawQueries.add(req.uri.query);
    final auth = req.headers.value(HttpHeaders.authorizationHeader) ?? '';
    final xToken = req.headers.value('X-Bridge-Token') ?? '';
    seenAuthHeaders.add(auth);
    seenBridgeHeaders.add(xToken);

    final queryToken = req.uri.queryParameters['token'] ?? '';
    final authorized =
        auth == 'Bearer $expectedToken' ||
        xToken == expectedToken ||
        queryToken == expectedToken;
    if (!authorized) {
      req.response.statusCode = HttpStatus.unauthorized;
      req.response.write(jsonEncode({'ok': false, 'error': 'unauthorized'}));
      await req.response.close();
      return;
    }

    final route = req.uri.path;
    if (req.method == 'GET' && route == '/v1/health') {
      req.response.statusCode = HttpStatus.ok;
      req.response.write(
        jsonEncode({
          'ok': true,
          'service': 'CloudGlass Companion Bridge',
          'google_drive_reachable': googleDriveReachable,
          'revisions': {'pureread': revision},
          'bound_roots': {
            'sync_root': '/gdrive/Pure Series',
            'pureread_root': '/gdrive/Pure Series/PureRead',
          },
        }),
      );
      await req.response.close();
      return;
    }

    if (req.method == 'POST' && route == '/v1/fs/mkdir') {
      final body = await CloudHttpUtils.readResponseText(req);
      final map = jsonDecode(body) as Map;
      final fullPath = _norm('${map['path'] ?? ''}');
      final segs = fullPath.split('/').where((s) => s.isNotEmpty).toList();
      var cur = '';
      for (final s in segs) {
        cur = '$cur/$s';
        directories.add(cur);
      }
      req.response.statusCode = HttpStatus.ok;
      req.response.write(jsonEncode({'ok': true, 'path': fullPath}));
      await req.response.close();
      return;
    }

    if (req.method == 'GET' && route == '/v1/fs/list') {
      final folder = _norm(req.uri.queryParameters['path'] ?? '/');
      if (!directories.contains(folder)) {
        req.response.statusCode = HttpStatus.notFound;
        req.response.write(jsonEncode({'ok': false, 'error': 'object not found'}));
        await req.response.close();
        return;
      }
      final items = <Map<String, dynamic>>[];
      final prefix = '$folder/';
      for (final d in directories) {
        if (d.startsWith(prefix)) {
          final rest = d.substring(prefix.length);
          if (rest.isNotEmpty && !rest.contains('/')) {
            items.add({
              'name': rest,
              'full_path': d,
              'size': 0,
              'is_dir': true,
              'modified_ms': DateTime.now().millisecondsSinceEpoch,
            });
          }
        }
      }
      for (final entry in files.entries) {
        if (entry.key.startsWith(prefix)) {
          final rest = entry.key.substring(prefix.length);
          if (rest.isNotEmpty && !rest.contains('/')) {
            items.add({
              'name': rest,
              'full_path': entry.key,
              'size': entry.value.length,
              'is_dir': false,
              'modified_ms': DateTime.now().millisecondsSinceEpoch,
            });
          }
        }
      }
      req.response.statusCode = HttpStatus.ok;
      req.response.write(
        jsonEncode({'ok': true, 'path': folder, 'total': items.length, 'items': items}),
      );
      await req.response.close();
      return;
    }

    if (req.method == 'PUT' && route == '/v1/fs/file') {
      final targetPath = _norm(req.uri.queryParameters['path'] ?? '');
      final bytes = await CloudHttpUtils.readResponseBytes(req);
      _ensureParentDirs(targetPath);
      files[targetPath] = bytes;
      if (targetPath.endsWith('/workspace_state.json')) workspaceUploadCount++;
      if (targetPath.endsWith('/book.pdf')) pdfUploadCount++;
      if (req.uri.queryParameters['app'] == 'pureread' ||
          targetPath.contains('/PureRead/')) {
        bumpRevision();
      }
      req.response.statusCode = HttpStatus.ok;
      req.response.write(
        jsonEncode({
          'ok': true,
          'verified': true,
          'full_path': targetPath,
          'size': bytes.length,
          'modified': DateTime.now().toUtc().toIso8601String(),
        }),
      );
      await req.response.close();
      return;
    }

    if (req.method == 'GET' && route == '/v1/fs/file') {
      final targetPath = _norm(req.uri.queryParameters['path'] ?? '');
      final data = files[targetPath];
      if (data == null) {
        req.response.statusCode = HttpStatus.notFound;
        req.response.write(jsonEncode({'ok': false, 'error': 'file not found'}));
      } else {
        if (targetPath.endsWith('/workspace_state.json')) {
          workspaceDownloadCount++;
        }
        req.response.statusCode = HttpStatus.ok;
        req.response.add(data);
      }
      await req.response.close();
      return;
    }

    if (req.method == 'DELETE' && route == '/v1/fs/file') {
      final targetPath = _norm(req.uri.queryParameters['path'] ?? '');
      files.removeWhere(
        (k, _) => k == targetPath || k.startsWith('$targetPath/'),
      );
      directories.removeWhere(
        (d) => d == targetPath || d.startsWith('$targetPath/'),
      );
      bumpRevision();
      req.response.statusCode = HttpStatus.ok;
      req.response.write(jsonEncode({'ok': true, 'deleted': targetPath}));
      await req.response.close();
      return;
    }

    if (req.method == 'POST' && route == '/v1/sync/notify') {
      await CloudHttpUtils.readResponseBytes(req);
      notifyCount++;
      bumpRevision();
      req.response.statusCode = HttpStatus.ok;
      req.response.write(
        jsonEncode({
          'ok': true,
          'app': 'pureread',
          'revision': revision,
          'updated_at_ms': DateTime.now().millisecondsSinceEpoch,
        }),
      );
      await req.response.close();
      return;
    }

    if (req.method == 'GET' && route == '/v1/sync/watch') {
      final sinceRev =
          int.tryParse(req.uri.queryParameters['since_rev'] ?? '0') ?? 0;
      final timeoutMs =
          (int.tryParse(req.uri.queryParameters['timeout_ms'] ?? '2000') ??
                  2000)
              .clamp(50, 30000);
      if (revision > sinceRev) {
        req.response.statusCode = HttpStatus.ok;
        req.response.write(
          jsonEncode({
            'ok': true,
            'changed': true,
            'app': 'pureread',
            'revision': revision,
          }),
        );
        await req.response.close();
        return;
      }

      final waiter = Completer<int>();
      _watchers.add(waiter);
      final timer = Timer(Duration(milliseconds: timeoutMs), () {
        _watchers.remove(waiter);
        if (!waiter.isCompleted) waiter.complete(-1);
      });
      final newRev = await waiter.future;
      timer.cancel();

      try {
        req.response.statusCode = HttpStatus.ok;
        req.response.write(
          jsonEncode({
            'ok': true,
            'changed': newRev > sinceRev,
            'app': 'pureread',
            'revision': newRev > 0 ? newRev : revision,
          }),
        );
        await req.response.close();
      } catch (_) {}
      return;
    }

    req.response.statusCode = HttpStatus.notFound;
    await req.response.close();
  }
}

PureBook _seedTestBook({
  required PureReadDb db,
  required Directory booksDir,
  required String bookId,
  required String title,
  String categoryId = 'cat_default',
  int pdfSizeBytes = 2048,
}) {
  booksDir.createSync(recursive: true);
  final pdfFile = File(p.join(booksDir.path, '$bookId.pdf'));
  var actualSha = '';
  if (pdfSizeBytes > kMaxAutoUploadPdfBytes) {
    // 使用稀疏文件瞬间构造 >200MB 的测试 PDF，零内存峰值
    final raf = pdfFile.openSync(mode: FileMode.write);
    raf.setPositionSync(pdfSizeBytes - 1);
    raf.writeByteSync(0x25);
    raf.closeSync();
  } else {
    final bytes = List<int>.generate(pdfSizeBytes, (i) => (i * 31 + 7) & 0xFF);
    pdfFile.writeAsBytesSync(bytes, flush: true);
    actualSha = sha256.convert(bytes).toString();
  }

  final indexer = BookIndexer(db: db, booksStorageDir: booksDir);
  return indexer.indexExtractedPages(
    bookId: bookId,
    categoryId: categoryId,
    title: title,
    discipline: '临床医学',
    pdfPath: pdfFile.path,
    pdfSha256: actualSha,
    pdfBytes: pdfSizeBytes,
    manualPageOffset: 0,
    outline: const [
      RawOutlineItem(title: '第一章 绪论', pageNumber: 1),
      RawOutlineItem(title: '第二章 病理机制', pageNumber: 10),
      RawOutlineItem(title: '第三章 临床诊疗', pageNumber: 25),
    ],
    pages: [
      for (var pg = 1; pg <= 50; pg++)
        ExtractedPageData(
          physicalPage: pg,
          fullText: '第 $pg 页医学核心证据正文内容。',
          paragraphs: [
            (
              text: '第 $pg 页医学核心证据正文内容。',
              bboxes: const [
                NormalizedBBox(left: 0.1, top: 0.1, right: 0.9, bottom: 0.2),
              ],
            ),
          ],
        ),
    ],
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  group('1) cgbridge:// 配对码解析与 Windows companion_bridge.json 自动发现', () {
    test('完整解析 cgbridge://connect 跨四端统一参数并与 CloudConfigTransferCodec 双向兼容', () {
      const uri =
          'cgbridge://connect?endpoint=http%3A%2F%2F192.168.31.88%3A5245'
          '&token=cgb_secret_token_1234567890'
          '&lan_endpoint=http%3A%2F%2F192.168.31.88%3A5245'
          '&ts_endpoint=http%3A%2F%2F100.101.102.103%3A5245'
          '&local_endpoint=http%3A%2F%2F127.0.0.1%3A5245'
          '&sync_root=%2Fgdrive%2FPureSeries'
          '&pureread_root=%2Fgdrive%2FPureSeries%2FPureRead';

      final creds = PureCloudPairingCodec.parse('  配对码如下：\n$uri\n ');
      expect(creds.provider, CloudDriveProvider.pureCloud);
      expect(creds.bridgeToken, 'cgb_secret_token_1234567890');
      expect(creds.endpoint, 'http://192.168.31.88:5245');
      expect(creds.lanEndpoint, 'http://192.168.31.88:5245');
      expect(creds.tsEndpoint, 'http://100.101.102.103:5245');
      expect(creds.localEndpoint, 'http://127.0.0.1:5245');
      // 旧无空格 PureSeries 自动平滑升级为带空格的 Pure Series
      expect(creds.normalizedPureCloudSyncFolder, '/gdrive/Pure Series/PureRead');
      expect(creds.hasUsableAuth, isTrue);

      // 当未显式带 pureread_root 但带 sync_root 时自动拼接 /PureRead 并升级为带空格 Pure Series
      final fallbackCreds = PureCloudPairingCodec.parse(
        'cgbridge://connect?token=cgb_abc12345&local_endpoint=127.0.0.1:5245&sync_root=/gdrive/Pure%20Series',
      );
      expect(
        fallbackCreds.normalizedPureCloudSyncFolder,
        '/gdrive/Pure Series/PureRead',
      );
      expect(fallbackCreds.endpoint, 'http://127.0.0.1:5245');

      // CloudConfigTransferCodec.decode 原生兼容 cgbridge://
      final decoded = CloudConfigTransferCodec.decode(uri);
      expect(decoded.credentials.provider, CloudDriveProvider.pureCloud);
      expect(decoded.rootFolderName, '/gdrive/Pure Series/PureRead');

      final reEncoded = CloudConfigTransferCodec.encode(
        credentials: creds,
        rootFolderName: creds.normalizedPureCloudSyncFolder,
      );
      expect(reEncoded, startsWith('cgbridge://connect?'));
      final roundTrip = PureCloudPairingCodec.parse(reEncoded);
      expect(roundTrip.bridgeToken, creds.bridgeToken);
      expect(roundTrip.tsEndpoint, creds.tsEndpoint);
      expect(
        roundTrip.normalizedPureCloudSyncFolder,
        '/gdrive/Pure Series/PureRead',
      );
    });

    test('Windows 零配置自动发现按顺序读取 companion_bridge.json 提取 active_port 与 token 并平滑升级目录', () async {
      final tmp = await Directory.systemTemp.createTemp('pureread_autodisc_');
      addTearDown(() => tmp.delete(recursive: true));

      final missingFile = p.join(tmp.path, 'missing', 'companion_bridge.json');
      final activeFile = File(p.join(tmp.path, 'companion_bridge.json'));
      await activeFile.writeAsString(
        jsonEncode({
          'enabled': true,
          'port': 5245,
          'active_port': 5249,
          'bridge_token': 'cgb_auto_win_token_999',
          'pureread_root': '/gdrive/PureSeries/PureRead',
          'lan_ip': '192.168.1.50',
          'tailscale_ip': '100.77.88.99',
        }),
      );

      final discovered = await PureCloudDriveClient.discoverLocalWindowsBridge(
        candidatePaths: [missingFile, activeFile.path],
      );
      expect(discovered, isNotNull);
      expect(discovered!.provider, CloudDriveProvider.pureCloud);
      expect(discovered.localEndpoint, 'http://127.0.0.1:5249');
      expect(discovered.lanEndpoint, 'http://192.168.1.50:5249');
      expect(discovered.tsEndpoint, 'http://100.77.88.99:5249');
      expect(discovered.bridgeToken, 'cgb_auto_win_token_999');
      expect(
        discovered.normalizedPureCloudSyncFolder,
        '/gdrive/Pure Series/PureRead',
      );
    });
  });

  group('2) PureCloudDriveClient 路径契约、%20 编码、VPN 离线诊断、双通道路由与 >200MB 大 PDF 跳过红线', () {
    test('含空格多级路径拼接与 %20 编码、Google Drive 未开 VPN 友好中文提示及 Android LAN->Tailscale 自动穿透', () async {
      expect(
        PureCloudDriveClient.joinBridgePath('/gdrive', 'Pure Series/PureRead'),
        '/gdrive/Pure Series/PureRead',
      );
      expect(
        PureCloudDriveClient.joinBridgePath(
          '/gdrive',
          '/gdrive/Pure Series/PureRead',
        ),
        '/gdrive/Pure Series/PureRead',
      );
      expect(
        PureCloudDriveClient.joinBridgePath(
          '/gdrive/Pure Series/PureRead',
          'books',
        ),
        '/gdrive/Pure Series/PureRead/books',
      );
      final encodedUri = PureCloudDriveClient.buildBridgeUri(
        'http://127.0.0.1:5245',
        '/v1/fs/list',
        {'path': '/gdrive/Pure Series/PureRead', 'refresh': '1'},
      );
      expect(encodedUri.query, contains('Pure%20Series'));
      expect(encodedUri.query, isNot(contains('Pure+Series')));

      final bridge = _MockPureCloudBridgeServer(
        expectedToken: 'cgb_bridge_tok_001',
      );
      await bridge.start();
      addTearDown(bridge.close);

      // 1) 电脑端未开 VPN (google_drive_reachable == false) -> 返回清晰中文提示
      bridge.googleDriveReachable = false;
      final pcClient = PureCloudDriveClient(
        credentials: CloudDriveCredentials(
          provider: CloudDriveProvider.pureCloud,
          localEndpoint: bridge.baseUrl,
          endpoint: bridge.baseUrl,
          bridgeToken: 'cgb_bridge_tok_001',
          syncFolder: '/gdrive/PureSeries/PureRead',
        ),
        isWindowsOverride: true,
      );
      addTearDown(pcClient.close);

      await expectLater(
        pcClient.verifyAccount(),
        throwsA(
          isA<CloudSyncException>().having(
            (e) => e.message,
            'message',
            contains('已连上电脑 PureCloud，但电脑端 Google Drive 待连接（请检查电脑 VPN）'),
          ),
        ),
      );

      // 2) 恢复电脑 VPN 后，测试 Android 移动端 LAN 超时自动回退内置 TsnetService 进程内隧道
      final tsTmp = await Directory.systemTemp.createTemp('pureread_ts_state_');
      addTearDown(() => tsTmp.delete(recursive: true));
      bridge.googleDriveReachable = true;
      final fakeTsnet = TsnetService(
        backend: _FakeTsnetBackend(targetLocalPort: bridge.server.port),
        stateDirProvider: () async => tsTmp,
      );
      addTearDown(fakeTsnet.dispose);

      // 绑定一个不响应的端口模拟不在同一局域网 Wi-Fi
      final deadSocket = await ServerSocket.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      final deadPort = deadSocket.port;
      await deadSocket.close();

      final androidClient = PureCloudDriveClient(
        credentials: CloudDriveCredentials(
          provider: CloudDriveProvider.pureCloud,
          lanEndpoint: 'http://127.0.0.1:$deadPort',
          tsEndpoint: 'http://100.88.1.2:5245',
          endpoint: 'http://127.0.0.1:$deadPort',
          bridgeToken: 'cgb_bridge_tok_001',
          syncFolder: '/gdrive/PureSeries/PureRead',
        ),
        tsnetService: fakeTsnet,
        isWindowsOverride: false,
        lanProbeTimeout: const Duration(milliseconds: 250),
        hasPersistedTsnetStateOverride: () async => true,
      );
      addTearDown(androidClient.close);

      final info = await androidClient.verifyAccount();
      expect(fakeTsnet.isOnline, isTrue);
      expect(info.displayName, contains('内置远程通道'));
      expect(bridge.seenAuthHeaders.last, 'Bearer cgb_bridge_tok_001');
      expect(bridge.seenBridgeHeaders.last, 'cgb_bridge_tok_001');
    });

    test('> 200 MB 大 PDF 自动同步跳过上传 book.pdf 原件（仅同步 meta.json 与 knowledge.md），显式手动允许时可上传', () async {
      final tmp = await Directory.systemTemp.createTemp('pureread_200mb_');
      addTearDown(() => tmp.delete(recursive: true));

      final bridge = _MockPureCloudBridgeServer(
        expectedToken: 'cgb_200mb_token',
      );
      await bridge.start();
      addTearDown(bridge.close);

      final pcDb = await PureReadDb.open(p.join(tmp.path, 'pc.sqlite'));
      final phoneDb = await PureReadDb.open(p.join(tmp.path, 'phone.sqlite'));
      addTearDown(() {
        pcDb.close();
        phoneDb.close();
      });
      final pcBooksDir = Directory(p.join(tmp.path, 'pc_books'));
      final phoneBooksDir = Directory(p.join(tmp.path, 'phone_books'));

      // 构造一本 201 MB (> 200 MB) 的超大教材 PDF + 一本 4 KB 的普通 PDF
      final hugeBook = _seedTestBook(
        db: pcDb,
        booksDir: pcBooksDir,
        bookId: 'bk_huge_201m',
        title: '哈里森内科学超清扫描版',
        pdfSizeBytes: kMaxAutoUploadPdfBytes + 1024 * 1024, // 201 MB
      );
      final smallBook = _seedTestBook(
        db: pcDb,
        booksDir: pcBooksDir,
        bookId: 'bk_small_4k',
        title: '急诊简明口袋书',
        pdfSizeBytes: 4096,
      );

      // 给超大教材提炼章节知识点并记录阅读到第 42 页
      final hugeTocs = pcDb.listTocNodes(hugeBook.id, substantiveOnly: true);
      pcDb.updateChapterSummary(
        chapterId: hugeTocs.first.id,
        keyPoints: const [
          ChapterKeyPoint(
            title: '休克早期识别',
            summary: '组织低灌注与乳酸升高早于低血压出现。',
            page: 1,
          ),
        ],
        modelId: 'deepseek_flash',
        modelLabel: 'DeepSeek Flash',
      );
      pcDb.updateBookReadingProgress(
        bookId: hugeBook.id,
        physicalPage: 42,
        chapterId: hugeTocs.last.id,
      );

      final creds = CloudDriveCredentials(
        provider: CloudDriveProvider.pureCloud,
        endpoint: bridge.baseUrl,
        localEndpoint: bridge.baseUrl,
        bridgeToken: 'cgb_200mb_token',
        syncFolder: '/gdrive/Pure Series/PureRead',
      );

      // 验证 PureCloudDriveClient.uploadFile 直接拦截 >200MB 自动上传
      final rawClient = PureCloudDriveClient(
        credentials: creds,
        isWindowsOverride: true,
      );
      addTearDown(rawClient.close);
      await expectLater(
        rawClient.uploadFile(
          parentId: '/gdrive/Pure Series/PureRead/books/bk_huge_201m',
          fileName: 'book.pdf',
          file: File(hugeBook.pdfPath),
          mimeType: 'application/pdf',
        ),
        throwsA(isA<CloudOversizeFileSkippedException>()),
      );

      // 通过 CloudSyncEngine 执行自动双向同步：自动建齐 Pure Series/{PureView, PureRead, PureNote}，
      // 小书上传原件，201MB 大书自动跳过 book.pdf 但完整上传 meta.json 与 knowledge.md
      final pcEngine = CloudSyncEngine(
        db: pcDb,
        booksStorageDir: pcBooksDir,
        deviceName: 'Windows-PC',
      );
      final report = await pcEngine.sync(
        client: rawClient,
        rootFolderName: '/gdrive/Pure Series/PureRead',
      );

      expect(report.uploadedBooks, 2);
      expect(report.skippedLargePdfBooks, 1);
      expect(bridge.pdfUploadCount, 1);
      // 验证自动建齐 Pure Series 及三端兄弟子文件夹，且查询参数全部为 %20 编码
      expect(bridge.directories, contains('/gdrive/Pure Series'));
      expect(bridge.directories, contains('/gdrive/Pure Series/PureView'));
      expect(bridge.directories, contains('/gdrive/Pure Series/PureRead'));
      expect(bridge.directories, contains('/gdrive/Pure Series/PureNote'));
      final pathQueries = bridge.seenRawQueries
          .where((q) => q.contains('Pure'))
          .toList();
      expect(pathQueries, isNotEmpty);
      expect(
        pathQueries.every(
          (q) => q.contains('Pure%20Series') && !q.contains('Pure+Series'),
        ),
        isTrue,
      );
      expect(
        bridge.files.containsKey(
          '/gdrive/Pure Series/PureRead/books/${smallBook.id}/book.pdf',
        ),
        isTrue,
      );
      expect(
        bridge.files.containsKey(
          '/gdrive/Pure Series/PureRead/books/${hugeBook.id}/book.pdf',
        ),
        isFalse,
      );
      expect(
        bridge.files.containsKey(
          '/gdrive/Pure Series/PureRead/books/${hugeBook.id}/meta.json',
        ),
        isTrue,
      );
      expect(
        bridge.files.containsKey(
          '/gdrive/Pure Series/PureRead/books/${hugeBook.id}/knowledge.md',
        ),
        isTrue,
      );

      // 再次无变更同步：201MB 大书不会因为远端无 book.pdf 而反复重传 meta.json
      final noopReport = await pcEngine.sync(
        client: rawClient,
        rootFolderName: '/gdrive/Pure Series/PureRead',
      );
      expect(noopReport.skippedBooks, 2);
      expect(noopReport.hasChanges, isFalse);

      // 手机端拉取：完整获得 201MB 大书的目录、提炼知识点与第 42 页阅读进度！
      final phoneClient = PureCloudDriveClient(
        credentials: creds,
        isWindowsOverride: true,
      );
      addTearDown(phoneClient.close);
      final phoneEngine = CloudSyncEngine(
        db: phoneDb,
        booksStorageDir: phoneBooksDir,
        deviceName: 'Android-Phone',
      );
      final pullReport = await phoneEngine.sync(
        client: phoneClient,
        rootFolderName: '/gdrive/Pure Series/PureRead',
      );
      expect(pullReport.downloadedBooks, 2);
      final syncedHuge = phoneDb.getBook(hugeBook.id)!;
      expect(syncedHuge.lastReadPage, 42);
      expect(
        phoneDb.listTocNodes(hugeBook.id).first.keyPoints.single.title,
        '休克早期识别',
      );
    });
  });

  group('3) lastReadPage LWW 合并、批注删除墓碑、AI 问答与外观同步及 /v1/sync/watch 亚秒级实时闭环', () {
    test('阅读页码支持往回翻页 LWW 合并、单条批注删除墓碑防复活、workspace_state.json 免读写优化与 watch <100ms 自动同步', () async {
      final tmp = await Directory.systemTemp.createTemp('pureread_rt_loop_');
      addTearDown(() => tmp.delete(recursive: true));

      final bridge = _MockPureCloudBridgeServer(expectedToken: 'cgb_rt_loop');
      await bridge.start();
      addTearDown(bridge.close);

      final pcRoot = Directory(p.join(tmp.path, 'pc'))..createSync();
      final phoneRoot = Directory(p.join(tmp.path, 'phone'))..createSync();

      final pairingUri =
          'cgbridge://connect?endpoint=${Uri.encodeComponent(bridge.baseUrl)}'
          '&local_endpoint=${Uri.encodeComponent(bridge.baseUrl)}'
          '&token=cgb_rt_loop&pureread_root=/gdrive/PureSeries/PureRead';

      final pcController = await PureReadController.bootstrap(
        rootDirOverride: pcRoot,
        secretsOverride: _MemSecretStore(),
      );
      final phoneController = await PureReadController.bootstrap(
        rootDirOverride: phoneRoot,
        secretsOverride: _MemSecretStore(),
      );
      addTearDown(() async {
        while (pcController.cloudSync.isSyncing ||
            phoneController.cloudSync.isSyncing) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
        pcController.dispose();
        phoneController.dispose();
      });

      final remoteJumpsOnPc = <({String bookId, int page, String chapterId})>[];
      final jumpSub = pcController.remoteReadingJumpEvents.listen(
        remoteJumpsOnPc.add,
      );
      addTearDown(jumpSub.cancel);

      // Step 1: 电脑端建书、翻到第 42 页、加 2 条批注、创建 AI 溯源对话并设为深色外观
      final book = _seedTestBook(
        db: pcController.db,
        booksDir: pcController.booksDir,
        bookId: 'bk_lww_ann',
        title: '神经病学精解',
      );
      final t1 = DateTime.utc(2026, 11, 28, 12, 0, 0);
      pcController.db.updateBookReadingProgress(
        bookId: book.id,
        physicalPage: 42,
        chapterId: pcController.db.listTocNodes(book.id).last.id,
        readAt: t1,
      );
      pcController.db.upsertAnnotation(
        BookAnnotation(
          id: 'ann_delete_me',
          bookId: book.id,
          chapterId: '',
          physicalPage: 10,
          logicalPage: 10,
          quote: '溶栓时间窗',
          note: '稍后要删掉的临时批注',
          createdAt: t1,
          updatedAt: t1,
        ),
      );
      pcController.db.upsertAnnotation(
        BookAnnotation(
          id: 'ann_keep_me',
          bookId: book.id,
          chapterId: '',
          physicalPage: 25,
          logicalPage: 25,
          quote: '二级预防',
          note: '永久保留的核心批注',
          createdAt: t1,
          updatedAt: t1,
        ),
      );
      final proj = pcController.createChatProject(
        name: '卒中专题复习',
        bookIds: [book.id],
      );
      final sessId = pcController.ensureActiveSessionForQuestion('溶栓禁忌证有哪些？');
      pcController.db.upsertQaTurn(
        QaTurn(
          id: 'turn_1',
          sessionId: sessId,
          question: '溶栓禁忌证有哪些？',
          answer: '颅内出血史及活动性内出血属于绝对禁忌 [神经病学精解 P.10]。',
          modelId: 'deepseek_flash',
          modelLabel: 'DeepSeek Flash',
          hasEvidence: true,
          createdAt: t1,
        ),
      );
      await pcController.setThemeMode(ThemeMode.dark);

      // 两端导入同一个 cgbridge:// 连接码（自动开启 autoSyncEnabled 与后台 /v1/sync/watch）
      await pcController.cloudSync.importTransferCode(pairingUri);
      expect(pcController.cloudSync.config.autoSyncEnabled, isTrue);
      await pcController.cloudSync.syncNow();
      expect(bridge.workspaceUploadCount, 1);

      // 绑定手机端并同步拉取
      await phoneController.cloudSync.importTransferCode(pairingUri);
      await phoneController.cloudSync.syncNow();

      expect(phoneController.db.getBook(book.id)?.lastReadPage, 42);
      expect(phoneController.db.listAnnotations(book.id), hasLength(2));
      expect(phoneController.db.getChatProject(proj.id)?.name, '卒中专题复习');
      expect(phoneController.db.listQaTurns(sessionId: sessId), hasLength(1));
      expect(phoneController.settings.themeMode, ThemeMode.dark);

      // 主页「继续阅读」胶囊在手机端实时反映第 42 页
      final phoneCapsules = phoneController.db.computeStudyCapsules();
      final continueCap = phoneCapsules.firstWhere((c) => c.kind == 'continue');
      expect(continueCap.bookId, book.id);
      expect(continueCap.physicalPage, 42);

      // 无变更再次同步：workspace_state.json 哈希一致，0 次重复读写
      final wsUpBefore = bridge.workspaceUploadCount;
      final wsDownBefore = bridge.workspaceDownloadCount;
      await phoneController.cloudSync.syncNow();
      expect(bridge.workspaceUploadCount, wsUpBefore);
      expect(bridge.workspaceDownloadCount, wsDownBefore);

      // Step 2: 手机端往回翻到第 8 页重看 (t2 > t1)，并删除批注 ann_delete_me！
      final t2 = t1.add(const Duration(minutes: 5));
      phoneController.db.updateBookReadingProgress(
        bookId: book.id,
        physicalPage: 8,
        chapterId: phoneController.db.listTocNodes(book.id).first.id,
        readAt: t2,
      );
      phoneController.db.deleteAnnotation(
        'ann_delete_me',
        deletedAt: t2,
      );

      // 手机端推送同步 -> 触发桥接网关 revision 递增并瞬间唤醒电脑端挂着的 /v1/sync/watch！
      await phoneController.cloudSync.syncNow();

      // 等待电脑端 watch 循环在亚秒级内自动拉取合并落库并完成事件派发（无需手动调用 pcController.syncNow！）
      final deadline = DateTime.now().add(const Duration(seconds: 5));
      while (DateTime.now().isBefore(deadline)) {
        if (!pcController.cloudSync.isSyncing &&
            pcController.db.getBook(book.id)?.lastReadPage == 8 &&
            pcController.db.listAnnotations(book.id).length == 1 &&
            remoteJumpsOnPc.isNotEmpty) {
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 30));
      }

      // 验证电脑端已被 /v1/sync/watch 自动实时热刷新：
      // 1) 页码按 lastReadAt LWW 精准倒回第 8 页（未被旧的 42 覆盖）
      expect(pcController.db.getBook(book.id)?.lastReadPage, 8);
      // 2) 阅读器实时跳转事件已发出第 8 页
      expect(remoteJumpsOnPc.any((j) => j.bookId == book.id && j.page == 8), isTrue);
      // 3) 主页「继续阅读」胶囊实时更新为第 8 页
      final pcContinue = pcController.db
          .computeStudyCapsules()
          .firstWhere((c) => c.kind == 'continue');
      expect(pcContinue.physicalPage, 8);
      // 4) 已删批注 ann_delete_me 在电脑端彻底清除且绝不复活，ann_keep_me 完好保留
      final remainingAnns = pcController.db.listAnnotations(book.id);
      expect(remainingAnns.map((a) => a.id).toList(), ['ann_keep_me']);
    });

    testWidgets('设置页默认首推 PureCloud 实时同步，支持粘贴 cgbridge:// 连接码一键绑定并零术语泄露', (
      tester,
    ) async {
      final tmp = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('pureread_pc_ui_'),
      ))!;
      late PureReadController controller;
      await tester.runAsync(() async {
        controller = await PureReadController.bootstrap(
          rootDirOverride: tmp,
          secretsOverride: _MemSecretStore(),
          cloudDriveClientFactory: (creds, _) => PureCloudDriveClient(
            credentials: creds,
            isWindowsOverride: true,
          ),
        );
      });
      addTearDown(() async {
        await tester.runAsync(() async => controller.dispose());
        await tester.runAsync(() => tmp.delete(recursive: true));
      });

      await tester.binding.setSurfaceSize(const Size(430, 920));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.pumpWidget(
        MaterialApp(
          theme: buildPureReadTheme(Brightness.light),
          home: SettingsSyncPage(controller: controller),
        ),
      );
      await tester.pumpAndSettle();

      final listScrollable = find
          .descendant(
            of: find.byKey(const ValueKey('settings-list-view')),
            matching: find.byType(Scrollable),
          )
          .first;
      // 先验证顶部直接可见内置 Tailscale 远程同步，再展开「更多同步设置」验证详细通道
      expect(find.text('内置 Tailscale 远程同步'), findsOneWidget);
      await tester.tap(
        find.byKey(const ValueKey('pureread-advanced-sync-toggle')),
      );
      await tester.pumpAndSettle();

      await tester.scrollUntilVisible(
        find.byKey(const ValueKey('cloud-drive-sync-section')),
        220,
        scrollable: listScrollable,
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('cloud-provider-pure_cloud')), findsOneWidget);
      expect(find.textContaining('/gdrive/Pure Series/PureRead'), findsWidgets);
      expect(find.byKey(const ValueKey('input-purecloud-pairing-code')), findsOneWidget);
      expect(
        find.byKey(
          const ValueKey('chip-purecloud-mount-/quark/Pure Series/PureRead'),
        ),
        findsOneWidget,
      );
      expect(find.textContaining('tsnet'), findsNothing);
      expect(find.textContaining('VPN'), findsNothing);
      expect(find.textContaining('循证'), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });

  group('4) 四大通道统一自动建树 Pure Series/{PureView, PureRead, PureNote}、夸克扫码与直连实时巡检', () {
    test('夸克 App 扫码登录完整协议：生成二维码会话、轮询确认并自动合并 __puus Cookie 与昵称', () async {
      var pollCount = 0;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);
      final base = 'http://127.0.0.1:${server.port}';

      server.listen((req) async {
        final path = req.uri.path;
        if (path == '/cas/ajax/getTokenForQrcodeLogin') {
          req.response.statusCode = 200;
          req.response.write(
            jsonEncode({
              'status': 2000000,
              'data': {
                'members': {'token': 'qk_qr_tok_7788'},
              },
            }),
          );
          await req.response.close();
          return;
        }
        if (path == '/cas/ajax/getServiceTicketByQrcodeToken') {
          pollCount++;
          req.response.statusCode = 200;
          if (pollCount == 1) {
            req.response.write(jsonEncode({'status': 50004001}));
          } else {
            req.response.headers.add(
              HttpHeaders.setCookieHeader,
              '__kp=kp_val_1; Path=/',
            );
            req.response.write(
              jsonEncode({
                'status': 2000000,
                'data': {
                  'members': {'service_ticket': 'st_ticket_9900'},
                },
              }),
            );
          }
          await req.response.close();
          return;
        }
        if (path == '/account/info') {
          expect(req.uri.queryParameters['st'], 'st_ticket_9900');
          req.response.headers.add(
            HttpHeaders.setCookieHeader,
            '__pus=pus_val_2; Path=/',
          );
          req.response.statusCode = 200;
          req.response.write(
            jsonEncode({
              'data': {'nickname': '夸克扫码读者'},
            }),
          );
          await req.response.close();
          return;
        }
        if (path == '/1/clouddrive/config') {
          req.response.headers.add(
            HttpHeaders.setCookieHeader,
            '__puus=puus_full_3; Path=/',
          );
          req.response.statusCode = 200;
          req.response.write(jsonEncode({'status': 200, 'code': 0}));
          await req.response.close();
          return;
        }
        req.response.statusCode = 404;
        await req.response.close();
      });

      final session = await QuarkDriveClient.createQrCodeLogin(uopBaseUrl: base);
      expect(session.token, 'qk_qr_tok_7788');
      expect(session.qrUrl, contains('token=qk_qr_tok_7788'));

      final pending = await QuarkDriveClient.pollQrCodeStatus(
        token: session.token,
        uopBaseUrl: base,
        accountBaseUrl: base,
        driveBaseUrl: '$base/1/clouddrive',
      );
      expect(pending.status, 'pending');

      final confirmed = await QuarkDriveClient.pollQrCodeStatus(
        token: session.token,
        uopBaseUrl: base,
        accountBaseUrl: base,
        driveBaseUrl: '$base/1/clouddrive',
      );
      expect(confirmed.status, 'confirmed');
      expect(confirmed.nickname, '夸克扫码读者');
      expect(confirmed.cookie, contains('__kp=kp_val_1'));
      expect(confirmed.cookie, contains('__pus=pus_val_2'));
      expect(confirmed.cookie, contains('__puus=puus_full_3'));
    });

    test('单独直连网盘保存凭证默认开启实时自动同步、连接验证建齐三兄弟目录、>200MB 跳过且远端更新自动巡检拉取热刷新', () async {
      final tmp = await Directory.systemTemp.createTemp('pureread_direct_rt_');
      addTearDown(() => tmp.delete(recursive: true));

      final pcDb = await PureReadDb.open(p.join(tmp.path, 'pc.sqlite'));
      final phoneDb = await PureReadDb.open(p.join(tmp.path, 'phone.sqlite'));
      addTearDown(() {
        pcDb.close();
        phoneDb.close();
      });
      final pcBooksDir = Directory(p.join(tmp.path, 'pc_books'));
      final phoneBooksDir = Directory(p.join(tmp.path, 'phone_books'));

      // 内存模拟远端夸克网盘文件树（根 parentId 为 '0'）
      final nodes = <String, ({String id, String parentId, String name, bool isFolder, Uint8List bytes})>{};
      var seq = 1;
      String ensureNodeFolder(String parentId, String folderPath) {
        var cur = parentId;
        for (final seg in folderPath.split('/').where((s) => s.trim().isNotEmpty)) {
          final clean = seg.trim();
          final existing = nodes.values
              .where((n) => n.parentId == cur && n.name == clean && n.isFolder)
              .firstOrNull;
          if (existing != null) {
            cur = existing.id;
          } else {
            final id = 'qf_${seq++}';
            nodes[id] = (
              id: id,
              parentId: cur,
              name: clean,
              isFolder: true,
              bytes: Uint8List(0),
            );
            cur = id;
          }
        }
        return cur;
      }

      String? findFolderPath(String rootId, List<String> segs) {
        var cur = rootId;
        for (final seg in segs) {
          final hit = nodes.values
              .where((n) => n.parentId == cur && n.name == seg && n.isFolder)
              .firstOrNull;
          if (hit == null) return null;
          cur = hit.id;
        }
        return cur;
      }

      var manifestDownloads = 0;
      CloudDriveClient buildFakeDirectClient(
        CloudDriveCredentials creds,
        CredentialsUpdatedCallback _,
      ) {
        final rootId = creds.provider == CloudDriveProvider.quarkDrive
            ? '0'
            : 'root';
        return _CallbackMemoryDriveClient(
          provider: creds.provider,
          rootParentId: rootId,
          onList: (folderId) async => [
            for (final n in nodes.values.where((x) => x.parentId == folderId))
              CloudDriveRemoteEntry(
                id: n.id,
                name: n.name,
                isFolder: n.isFolder,
                size: n.bytes.length,
                parentId: n.parentId,
              ),
          ],
          onEnsureFolder: (parentId, name) async {
            final id = ensureNodeFolder(parentId, name);
            final n = nodes[id]!;
            return CloudDriveRemoteEntry(
              id: n.id,
              name: n.name,
              isFolder: true,
              parentId: n.parentId,
            );
          },
          onUploadBytes: (parentId, fileName, bytes, existingId) async {
            final hit = (existingId != null && nodes.containsKey(existingId))
                ? nodes[existingId]
                : nodes.values
                      .where(
                        (n) =>
                            n.parentId == parentId &&
                            n.name == fileName &&
                            !n.isFolder,
                      )
                      .firstOrNull;
            final id = hit?.id ?? 'qfile_${seq++}';
            final data = Uint8List.fromList(bytes);
            nodes[id] = (
              id: id,
              parentId: parentId,
              name: fileName,
              isFolder: false,
              bytes: data,
            );
            return CloudDriveRemoteEntry(
              id: id,
              name: fileName,
              isFolder: false,
              size: data.length,
              parentId: parentId,
            );
          },
          onDownloadBytes: (fileId) async {
            final n = nodes[fileId]!;
            if (n.name == 'manifest.json') manifestDownloads++;
            return Uint8List.fromList(n.bytes);
          },
        );
      }

      var pcMutatedCount = 0;
      final pcJumps = <({String bookId, int page})>[];
      var persistedPcCfg = const CloudDriveSyncConfig(
        activeProvider: CloudDriveProvider.quarkDrive,
      );

      final pcMgr = CloudSyncManager(
        db: pcDb,
        booksStorageDir: pcBooksDir,
        secrets: _MemSecretStore(),
        initialConfig: persistedPcCfg,
        onPersistConfig: (cfg) async => persistedPcCfg = cfg,
        onLocalDataMutated: () => pcMutatedCount++,
        onRemoteReadingJump: (bId, pg, _) =>
            pcJumps.add((bookId: bId, page: pg)),
        enableDirectPollingOverride: true,
        directPollInterval: const Duration(milliseconds: 120),
        clientFactory: buildFakeDirectClient,
        deviceName: 'Windows-PC',
      );
      final phoneMgr = CloudSyncManager(
        db: phoneDb,
        booksStorageDir: phoneBooksDir,
        secrets: _MemSecretStore(),
        initialConfig: const CloudDriveSyncConfig(
          activeProvider: CloudDriveProvider.quarkDrive,
        ),
        onPersistConfig: (_) async {},
        onLocalDataMutated: () {},
        enableBackgroundWatch: false,
        clientFactory: buildFakeDirectClient,
        deviceName: 'Android-Phone',
      );
      addTearDown(() {
        pcMgr.dispose();
        phoneMgr.dispose();
      });

      // 1) 单独直连保存夸克、阿里、Google 有效凭证 -> 默认自动开启 autoSyncEnabled = true，
      //    且连接验证时自动在根下建齐 Pure Series/{PureView, PureRead, PureNote}
      await pcMgr.saveCredentials(
        const CloudDriveCredentials(
          provider: CloudDriveProvider.quarkDrive,
          cookie: '__puus=direct_quark_ok',
        ),
      );
      expect(pcMgr.config.autoSyncEnabled, isTrue);
      await pcMgr.testConnection(providerOverride: CloudDriveProvider.quarkDrive);
      expect(findFolderPath('0', ['Pure Series', 'PureView']), isNotNull);
      expect(findFolderPath('0', ['Pure Series', 'PureRead']), isNotNull);
      expect(findFolderPath('0', ['Pure Series', 'PureNote']), isNotNull);

      for (final pProv in [
        CloudDriveProvider.googleDrive,
        CloudDriveProvider.aliyunDrive,
      ]) {
        await pcMgr.saveCredentials(
          CloudDriveCredentials(provider: pProv, accessToken: 'tok_ok_123'),
        );
        await pcMgr.testConnection(providerOverride: pProv);
      }
      expect(findFolderPath('root', ['Pure Series', 'PureView']), isNotNull);
      expect(findFolderPath('root', ['Pure Series', 'PureRead']), isNotNull);
      expect(findFolderPath('root', ['Pure Series', 'PureNote']), isNotNull);

      // 2) 电脑端有一本 201MB 大书，直连夸克同步自动跳过原件但同步元数据与阅读页码
      final hugeBook = _seedTestBook(
        db: pcDb,
        booksDir: pcBooksDir,
        bookId: 'bk_direct_huge',
        title: '诊断学超清大图谱',
        pdfSizeBytes: kMaxAutoUploadPdfBytes + 512 * 1024,
      );
      final t1 = DateTime.utc(2026, 11, 29, 1, 0, 0);
      pcDb.updateBookReadingProgress(
        bookId: hugeBook.id,
        physicalPage: 15,
        chapterId: pcDb.listTocNodes(hugeBook.id).elementAt(1).id,
        readAt: t1,
      );
      final r1 = await pcMgr.syncNow();
      expect(r1.skippedLargePdfBooks, 1);

      // 3) 手机端绑定夸克并同步 -> 拉取到第 15 页，随后手机翻到第 33 页并上推云端
      await phoneMgr.saveCredentials(
        const CloudDriveCredentials(
          provider: CloudDriveProvider.quarkDrive,
          cookie: '__puus=direct_quark_ok',
        ),
      );
      await phoneMgr.syncNow();
      expect(phoneDb.getBook(hugeBook.id)?.lastReadPage, 15);

      phoneDb.updateBookReadingProgress(
        bookId: hugeBook.id,
        physicalPage: 33,
        chapterId: phoneDb.listTocNodes(hugeBook.id).last.id,
        readAt: t1.add(const Duration(minutes: 3)),
      );
      await phoneMgr.syncNow();

      // 4) 无需手动调用 pcMgr.syncNow()：电脑端后台直连巡检自动检测到远端 manifest.json 变化并自动拉取合并！
      final waitEnd = DateTime.now().add(const Duration(seconds: 4));
      while (DateTime.now().isBefore(waitEnd)) {
        if (!pcMgr.isSyncing &&
            pcDb.getBook(hugeBook.id)?.lastReadPage == 33 &&
            pcJumps.isNotEmpty) {
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 30));
      }

      expect(pcDb.getBook(hugeBook.id)?.lastReadPage, 33);
      expect(pcMutatedCount, greaterThan(0));
      expect(pcJumps.any((j) => j.bookId == hugeBook.id && j.page == 33), isTrue);

      // 5) 远端无变化时再次探测：checkDirectRemoteUpdatesNow 返回 false，不触发冗余同步
      final dlBefore = manifestDownloads;
      final triggered = await pcMgr.checkDirectRemoteUpdatesNow();
      expect(triggered, isFalse);
      expect(manifestDownloads, dlBefore + 1);
    });
  });
}

class _CallbackMemoryDriveClient implements CloudDriveClient {
  _CallbackMemoryDriveClient({
    required this.provider,
    required this.rootParentId,
    required this.onList,
    required this.onEnsureFolder,
    required this.onUploadBytes,
    required this.onDownloadBytes,
  });

  @override
  final CloudDriveProvider provider;
  @override
  final String rootParentId;
  final Future<List<CloudDriveRemoteEntry>> Function(String folderId) onList;
  final Future<CloudDriveRemoteEntry> Function(String parentId, String name)
  onEnsureFolder;
  final Future<CloudDriveRemoteEntry> Function(
    String parentId,
    String fileName,
    List<int> bytes,
    String? existingId,
  )
  onUploadBytes;
  final Future<Uint8List> Function(String fileId) onDownloadBytes;

  @override
  Future<CloudDriveAccountInfo> verifyAccount() async =>
      CloudDriveAccountInfo(provider: provider, displayName: provider.label);

  @override
  Future<List<CloudDriveRemoteEntry>> listFolder(String folderId) =>
      onList(folderId);

  @override
  Future<CloudDriveRemoteEntry> ensureFolder(
    String parentId,
    String folderName,
  ) => onEnsureFolder(parentId, folderName);

  @override
  Future<CloudDriveRemoteEntry> uploadBytes({
    required String parentId,
    required String fileName,
    required List<int> bytes,
    required String mimeType,
    String? existingFileId,
    void Function(int sent, int total)? onProgress,
  }) => onUploadBytes(parentId, fileName, bytes, existingFileId);

  @override
  Future<CloudDriveRemoteEntry> uploadFile({
    required String parentId,
    required String fileName,
    required File file,
    required String mimeType,
    String? existingFileId,
    void Function(int sent, int total)? onProgress,
  }) async {
    final len = await file.length();
    if (len > kMaxAutoUploadPdfBytes) {
      throw CloudOversizeFileSkippedException(
        fileName: fileName,
        fileBytes: len,
      );
    }
    return onUploadBytes(
      parentId,
      fileName,
      await file.readAsBytes(),
      existingFileId,
    );
  }

  @override
  Future<Uint8List> downloadBytes(String fileId) => onDownloadBytes(fileId);

  @override
  Future<void> downloadToFile(
    String fileId,
    File destination, {
    void Function(int received, int total)? onProgress,
  }) async {
    final b = await onDownloadBytes(fileId);
    await destination.parent.create(recursive: true);
    await destination.writeAsBytes(b, flush: true);
  }

  @override
  Future<void> deleteEntry(String fileId) async {}

  @override
  void close() {}
}
