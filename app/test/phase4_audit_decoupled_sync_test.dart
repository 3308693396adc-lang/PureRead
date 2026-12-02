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
import 'package:pureread/sync/cloud/pure_cloud_drive_client.dart';
import 'package:pureread/theme/pureread_theme.dart';
import 'package:pureread/ui/library_page.dart';
import 'package:pureread/ui/pureread_shell.dart';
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

class _Phase4BridgeServer {
  _Phase4BridgeServer({required this.expectedToken});

  final String expectedToken;
  late final HttpServer server;

  int revision = 1;
  bool quarkAuthExpired = false;
  Duration pdfTransferDelay = Duration.zero;
  bool failManifestDownload = false;

  final List<Completer<int>> _watchers = [];
  final Set<String> directories = {'/gdrive', '/quark', '/aliyun'};
  final Map<String, ({Uint8List bytes, DateTime modifiedAt})> files = {};
  final List<String> fileGetQueries = [];

  String get baseUrl => 'http://127.0.0.1:${server.port}';

  Future<void> start() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen(_handle);
  }

  Future<void> close() async {
    for (final w in _watchers) {
      if (!w.isCompleted) w.complete(revision);
    }
    _watchers.clear();
    await server.close(force: true);
  }

  void setRevisionAndWake(int nextRev) {
    revision = nextRev;
    final list = List<Completer<int>>.from(_watchers);
    _watchers.clear();
    for (final w in list) {
      if (!w.isCompleted) w.complete(revision);
    }
  }

  String _norm(String raw) {
    var clean = raw.replaceAll('\\', '/').trim();
    if (!clean.startsWith('/')) clean = '/$clean';
    while (clean.contains('//')) {
      clean = clean.replaceAll('//', '/');
    }
    if (clean.length > 1 && clean.endsWith('/')) {
      clean = clean.substring(0, clean.length - 1);
    }
    return clean;
  }

  void _ensureDirsFor(String fullPath) {
    final parts = fullPath.split('/').where((s) => s.isNotEmpty).toList();
    var cur = '';
    for (var i = 0; i < parts.length - 1; i++) {
      cur = '$cur/${parts[i]}';
      directories.add(cur);
    }
  }

  Future<void> _replyJson(
    HttpRequest req,
    int status,
    Map<String, Object?> body,
  ) async {
    req.response.statusCode = status;
    req.response.headers.contentType = ContentType.json;
    req.response.write(jsonEncode(body));
    await req.response.close();
  }

  Future<void> _handle(HttpRequest req) async {
    final auth = req.headers.value(HttpHeaders.authorizationHeader) ?? '';
    final bridgeTok = req.headers.value('x-purecloud-token') ?? '';
    if (auth != 'Bearer $expectedToken' && bridgeTok != expectedToken) {
      await _replyJson(req, HttpStatus.unauthorized, {
        'ok': false,
        'error': 'unauthorized',
      });
      return;
    }

    final path = req.uri.path;
    if (path == '/v1/health' && req.method == 'GET') {
      await _replyJson(req, HttpStatus.ok, {
        'ok': true,
        'service': 'PureCloud Sync Hub',
        'engine_state': 'running',
        'google_drive_reachable': true,
        'revisions': {'pureread': revision},
        'drives': [
          {
            'id': 1,
            'mount_path': '/gdrive',
            'driver': 'GoogleDrive',
            'kind': 'gdrive',
            'remark': 'Google 网盘',
            'status': 'work',
            'disabled': false,
            'auth_expired': false,
            'status_message': '已连接',
          },
          {
            'id': 2,
            'mount_path': '/quark',
            'driver': 'Quark',
            'kind': 'quark',
            'remark': '夸克网盘',
            'status': quarkAuthExpired ? '401 Cookie __puus 已过期' : 'work',
            'disabled': false,
            'auth_expired': quarkAuthExpired,
            'status_message': quarkAuthExpired
                ? '登录凭证已失效或过期，请重新扫码或更新令牌（401 Cookie __puus 已过期）'
                : '已连接',
          },
          {
            'id': 3,
            'mount_path': '/aliyun',
            'driver': 'AliyundriveOpen',
            'kind': 'aliyun',
            'remark': '阿里云盘',
            'status': 'work',
            'disabled': false,
            'auth_expired': false,
            'status_message': '已连接',
          },
        ],
        'auth_warnings': [
          if (quarkAuthExpired)
            {
              'mount_path': '/quark',
              'kind': 'quark',
              'auth_expired': true,
              'message':
                  '登录凭证已失效或过期，请重新扫码或更新令牌（401 Cookie __puus 已过期）',
            },
        ],
      });
      return;
    }

    if (path == '/v1/fs/mkdir' && req.method == 'POST') {
      final raw = await utf8.decoder.bind(req).join();
      final map = jsonDecode(raw) as Map<String, dynamic>;
      final target = _norm('${map['path'] ?? '/'}');
      final segs = target.split('/').where((s) => s.isNotEmpty).toList();
      var cur = '';
      for (final s in segs) {
        cur = '$cur/$s';
        directories.add(cur);
      }
      await _replyJson(req, HttpStatus.ok, {'ok': true, 'path': target});
      return;
    }

    if (path == '/v1/fs/list' && req.method == 'GET') {
      final dir = _norm(req.uri.queryParameters['path'] ?? '/');
      if (!directories.contains(dir)) {
        await _replyJson(req, HttpStatus.notFound, {
          'ok': false,
          'error': 'Object not found',
        });
        return;
      }
      final prefix = dir == '/' ? '/' : '$dir/';
      final items = <Map<String, Object?>>[];
      for (final d in directories) {
        if (d == dir || !d.startsWith(prefix)) continue;
        final rest = d.substring(prefix.length);
        if (rest.isEmpty || rest.contains('/')) continue;
        items.add({
          'name': rest,
          'full_path': d,
          'is_dir': true,
          'size': 0,
        });
      }
      for (final entry in files.entries) {
        if (!entry.key.startsWith(prefix)) continue;
        final rest = entry.key.substring(prefix.length);
        if (rest.isEmpty || rest.contains('/')) continue;
        items.add({
          'name': rest,
          'full_path': entry.key,
          'is_dir': false,
          'size': entry.value.bytes.length,
          'modified_ms': entry.value.modifiedAt.millisecondsSinceEpoch,
        });
      }
      await _replyJson(req, HttpStatus.ok, {'ok': true, 'items': items});
      return;
    }

    if (path == '/v1/fs/file' && req.method == 'PUT') {
      final filePath = _norm(req.uri.queryParameters['path'] ?? '/');
      final chunks = <int>[];
      await for (final c in req) {
        chunks.addAll(c);
      }
      if (filePath.endsWith('/book.pdf') && pdfTransferDelay > Duration.zero) {
        await Future<void>.delayed(pdfTransferDelay);
      }
      _ensureDirsFor(filePath);
      final data = Uint8List.fromList(chunks);
      files[filePath] = (bytes: data, modifiedAt: DateTime.now().toUtc());
      setRevisionAndWake(revision + 1);
      await _replyJson(req, HttpStatus.ok, {
        'ok': true,
        'full_path': filePath,
        'size': data.length,
      });
      return;
    }

    if (path == '/v1/fs/file' && req.method == 'GET') {
      fileGetQueries.add(req.uri.query);
      final filePath = _norm(req.uri.queryParameters['path'] ?? '/');
      if (failManifestDownload && filePath.endsWith('/manifest.json')) {
        await _replyJson(req, HttpStatus.badGateway, {
          'ok': false,
          'error': 'upstream gateway timeout',
        });
        return;
      }
      final hit = files[filePath];
      if (hit == null) {
        await _replyJson(req, HttpStatus.notFound, {
          'ok': false,
          'error': 'not found',
        });
        return;
      }
      if (filePath.endsWith('/book.pdf') && pdfTransferDelay > Duration.zero) {
        await Future<void>.delayed(pdfTransferDelay);
      }
      req.response.statusCode = HttpStatus.ok;
      req.response.contentLength = hit.bytes.length;
      req.response.add(hit.bytes);
      await req.response.close();
      return;
    }

    if (path == '/v1/fs/file' && req.method == 'DELETE') {
      final target = _norm(req.uri.queryParameters['path'] ?? '/');
      files.remove(target);
      final prefix = '$target/';
      files.removeWhere((k, _) => k.startsWith(prefix));
      directories.removeWhere((d) => d == target || d.startsWith(prefix));
      setRevisionAndWake(revision + 1);
      await _replyJson(req, HttpStatus.ok, {'ok': true});
      return;
    }

    if (path == '/v1/sync/notify' && req.method == 'POST') {
      await utf8.decoder.bind(req).join();
      setRevisionAndWake(revision + 1);
      await _replyJson(req, HttpStatus.ok, {
        'ok': true,
        'revision': revision,
      });
      return;
    }

    if (path == '/v1/sync/watch' && req.method == 'GET') {
      final since = int.tryParse(req.uri.queryParameters['since_rev'] ?? '0') ?? 0;
      final timeoutMs =
          int.tryParse(req.uri.queryParameters['timeout_ms'] ?? '2000') ?? 2000;
      if (revision != since) {
        await _replyJson(req, HttpStatus.ok, {
          'ok': true,
          'changed': true,
          'revision': revision,
        });
        return;
      }
      final completer = Completer<int>();
      _watchers.add(completer);
      final timer = Timer(Duration(milliseconds: timeoutMs), () {
        if (!completer.isCompleted) completer.complete(revision);
      });
      final latest = await completer.future;
      timer.cancel();
      _watchers.remove(completer);
      await _replyJson(req, HttpStatus.ok, {
        'ok': true,
        'changed': latest != since,
        'revision': latest,
      });
      return;
    }

    await _replyJson(req, HttpStatus.notFound, {'ok': false});
  }
}

/// 支持模拟同目录下存在多个同名文件的内存直连网盘客户端（用于验证同名 manifest.json 选新去重）。
class _DuplicateCapableCloudClient implements CloudDriveClient {
  _DuplicateCapableCloudClient();

  @override
  CloudDriveProvider get provider => CloudDriveProvider.quarkDrive;

  @override
  String get rootParentId => '0';

  int _seq = 100;
  final Map<String, ({String name, String parentId, bool isFolder, Uint8List bytes, DateTime modifiedAt})>
  entries = {};

  String addRawEntry({
    required String parentId,
    required String name,
    required bool isFolder,
    List<int> bytes = const [],
    DateTime? modifiedAt,
  }) {
    final id = 'node_${++_seq}';
    entries[id] = (
      name: name,
      parentId: parentId,
      isFolder: isFolder,
      bytes: Uint8List.fromList(bytes),
      modifiedAt: (modifiedAt ?? DateTime.now()).toUtc(),
    );
    return id;
  }

  @override
  Future<CloudDriveAccountInfo> verifyAccount() async =>
      CloudDriveAccountInfo(provider: provider, displayName: '夸克测试账号');

  @override
  Future<List<CloudDriveRemoteEntry>> listFolder(String folderId) async {
    return [
      for (final e in entries.entries)
        if (e.value.parentId == folderId)
          CloudDriveRemoteEntry(
            id: e.key,
            name: e.value.name,
            isFolder: e.value.isFolder,
            size: e.value.bytes.length,
            modifiedAt: e.value.modifiedAt,
            parentId: folderId,
          ),
    ];
  }

  @override
  Future<CloudDriveRemoteEntry> ensureFolder(String parentId, String name) async {
    for (final e in entries.entries) {
      if (e.value.parentId == parentId &&
          e.value.isFolder &&
          e.value.name == name) {
        return CloudDriveRemoteEntry(
          id: e.key,
          name: name,
          isFolder: true,
          parentId: parentId,
        );
      }
    }
    final id = addRawEntry(parentId: parentId, name: name, isFolder: true);
    return CloudDriveRemoteEntry(
      id: id,
      name: name,
      isFolder: true,
      parentId: parentId,
    );
  }

  @override
  Future<CloudDriveRemoteEntry> uploadBytes({
    required String parentId,
    required String fileName,
    required List<int> bytes,
    required String mimeType,
    String? existingFileId,
    void Function(int sent, int total)? onProgress,
  }) async {
    final id = (existingFileId != null && entries.containsKey(existingFileId))
        ? existingFileId
        : addRawEntry(parentId: parentId, name: fileName, isFolder: false);
    final now = DateTime.now().toUtc();
    entries[id] = (
      name: fileName,
      parentId: parentId,
      isFolder: false,
      bytes: Uint8List.fromList(bytes),
      modifiedAt: now,
    );
    return CloudDriveRemoteEntry(
      id: id,
      name: fileName,
      isFolder: false,
      size: bytes.length,
      modifiedAt: now,
      parentId: parentId,
    );
  }

  @override
  Future<CloudDriveRemoteEntry> uploadFile({
    required String parentId,
    required String fileName,
    required File file,
    required String mimeType,
    String? existingFileId,
    void Function(int sent, int total)? onProgress,
  }) async {
    final bytes = await file.readAsBytes();
    return uploadBytes(
      parentId: parentId,
      fileName: fileName,
      bytes: bytes,
      mimeType: mimeType,
      existingFileId: existingFileId,
      onProgress: onProgress,
    );
  }

  @override
  Future<Uint8List> downloadBytes(String fileId) async {
    final hit = entries[fileId];
    if (hit == null) throw const CloudSyncException('file missing');
    return hit.bytes;
  }

  @override
  Future<void> downloadToFile(
    String fileId,
    File destination, {
    void Function(int received, int total)? onProgress,
  }) async {
    final bytes = await downloadBytes(fileId);
    await destination.parent.create(recursive: true);
    await destination.writeAsBytes(bytes, flush: true);
  }

  @override
  Future<void> deleteEntry(String fileId) async {
    entries.remove(fileId);
    final children = entries.entries
        .where((e) => e.value.parentId == fileId)
        .map((e) => e.key)
        .toList();
    for (final c in children) {
      await deleteEntry(c);
    }
  }

  @override
  void close() {}
}

PureBook _seedBook({
  required PureReadDb db,
  required Directory booksDir,
  required String bookId,
  required String title,
  int pdfSizeBytes = 8192,
}) {
  booksDir.createSync(recursive: true);
  final pdfFile = File(p.join(booksDir.path, '$bookId.pdf'));
  final bytes = Uint8List(pdfSizeBytes);
  for (var i = 0; i < bytes.length; i++) {
    bytes[i] = (i * 31 + bookId.hashCode) & 0xFF;
  }
  pdfFile.writeAsBytesSync(bytes, flush: true);
  final digest = sha256.convert(bytes).toString();
  final indexer = BookIndexer(db: db, booksStorageDir: booksDir);
  return indexer.indexExtractedPages(
    bookId: bookId,
    categoryId: 'cat_default',
    title: title,
    discipline: '临床医学',
    pdfPath: pdfFile.path,
    pdfSha256: digest,
    pdfBytes: bytes.length,
    manualPageOffset: 0,
    outline: const [
      RawOutlineItem(title: '第一章 绪论', pageNumber: 1),
      RawOutlineItem(title: '第二章 病理与临床', pageNumber: 15),
    ],
    pages: [
      for (var pg = 1; pg <= 40; pg++)
        ExtractedPageData(
          physicalPage: pg,
          fullText: '$title 第 $pg 页核心正文段落。',
          paragraphs: [
            (
              text: '$title 第 $pg 页核心正文段落。',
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

  group('Phase 4 深度审计回归测试（冷启动追平、快慢双车道解耦、三方防复活、异常显式上报与静默 UI）', () {
    test('1) 冷启动追平：电脑端已有历史 lastSyncAt 时重启打开，无需手动点同步即自动拉取手机离线期间上传的新书与进度', () async {
      final tmp = await Directory.systemTemp.createTemp('pureread_p4_cold_');
      addTearDown(() => tmp.delete(recursive: true));

      final bridge = _Phase4BridgeServer(expectedToken: 'tok_cold');
      await bridge.start();
      addTearDown(bridge.close);

      final pcRoot = Directory(p.join(tmp.path, 'pc'))..createSync();
      final phoneRoot = Directory(p.join(tmp.path, 'phone'))..createSync();
      final pcSecrets = _MemSecretStore();
      final phoneSecrets = _MemSecretStore();

      final pairingUri =
          'cgbridge://connect?endpoint=${Uri.encodeComponent(bridge.baseUrl)}'
          '&local_endpoint=${Uri.encodeComponent(bridge.baseUrl)}'
          '&token=tok_cold&pureread_root=/gdrive/Pure Series/PureRead';

      // 第一阶段：电脑端已配对并完成过一次同步（lastSyncAt != null），随后关闭电脑端
      final pcSession1 = await PureReadController.bootstrap(
        rootDirOverride: pcRoot,
        secretsOverride: pcSecrets,
      );
      _seedBook(
        db: pcSession1.db,
        booksDir: pcSession1.booksDir,
        bookId: 'bk_initial',
        title: '内科学基础',
      );
      await pcSession1.cloudSync.importTransferCode(pairingUri);
      await pcSession1.cloudSync.syncNow();
      expect(pcSession1.cloudSync.config.lastSyncAt, isNotNull);
      await pcSession1.cloudSync.waitForIdle();
      pcSession1.dispose();

      // 电脑关机期间：手机端配对、拉取并新上传一本《外科学手术图解》，翻到第 28 页并写批注
      final phoneCtrl = await PureReadController.bootstrap(
        rootDirOverride: phoneRoot,
        secretsOverride: phoneSecrets,
      );
      addTearDown(() async {
        await phoneCtrl.cloudSync.waitForIdle();
        phoneCtrl.dispose();
      });
      await phoneCtrl.cloudSync.importTransferCode(pairingUri);
      await phoneCtrl.cloudSync.syncNow();

      final phoneNewBook = _seedBook(
        db: phoneCtrl.db,
        booksDir: phoneCtrl.booksDir,
        bookId: 'bk_phone_offline_upload',
        title: '外科学手术图解',
      );
      final readTs = DateTime.utc(2026, 12, 2, 2, 0, 0);
      phoneCtrl.db.updateBookReadingProgress(
        bookId: phoneNewBook.id,
        physicalPage: 28,
        readAt: readTs,
      );
      phoneCtrl.db.upsertAnnotation(
        BookAnnotation(
          id: 'ann_phone_1',
          bookId: phoneNewBook.id,
          chapterId: '',
          physicalPage: 28,
          logicalPage: 28,
          quote: '无菌术原则',
          note: '手机端离线期间添加的重点批注',
          createdAt: readTs,
          updatedAt: readTs,
        ),
      );
      await phoneCtrl.cloudSync.syncNow();

      // 第二阶段：重新启动电脑端 Session 2（已有 lastSyncAt，完全不调用手动 syncNow！）
      final pcSession2 = await PureReadController.bootstrap(
        rootDirOverride: pcRoot,
        secretsOverride: pcSecrets,
      );
      addTearDown(() async {
        await pcSession2.cloudSync.waitForIdle();
        pcSession2.dispose();
      });

      final deadline = DateTime.now().add(const Duration(seconds: 5));
      while (DateTime.now().isBefore(deadline)) {
        final syncedBook = pcSession2.db.getBook('bk_phone_offline_upload');
        if (syncedBook != null &&
            syncedBook.pdfPath.isNotEmpty &&
            syncedBook.lastReadPage == 28 &&
            pcSession2.db.listAnnotations('bk_phone_offline_upload').length == 1) {
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 30));
      }

      final pulledBook = pcSession2.db.getBook('bk_phone_offline_upload');
      expect(pulledBook, isNotNull);
      expect(pulledBook!.title, '外科学手术图解');
      expect(pulledBook.lastReadPage, 28);
      expect(pulledBook.pdfPath, isNotEmpty);
      expect(File(pulledBook.pdfPath).existsSync(), isTrue);
      expect(
        pcSession2.db.listAnnotations('bk_phone_offline_upload').single.note,
        '手机端离线期间添加的重点批注',
      );
      // 确认读取 manifest.json / meta.json 时附带了 refresh=1 缓存穿透参数
      expect(
        bridge.fileGetQueries.any((q) => q.contains('manifest.json') && q.contains('refresh=1')),
        isTrue,
      );
    });

    test('2) 元数据秒级快车道与大文件 PDF 慢车道解耦：慢速 PDF 上传期间书架目录与翻页进度先行亚秒级同步，随后后台静默补齐原书 PDF', () async {
      final tmp = await Directory.systemTemp.createTemp('pureread_p4_fastlane_');
      addTearDown(() => tmp.delete(recursive: true));

      final bridge = _Phase4BridgeServer(expectedToken: 'tok_fastlane')
        ..pdfTransferDelay = const Duration(milliseconds: 650);
      await bridge.start();
      addTearDown(bridge.close);

      final pcRoot = Directory(p.join(tmp.path, 'pc'))..createSync();
      final phoneRoot = Directory(p.join(tmp.path, 'phone'))..createSync();

      final pairingUri =
          'cgbridge://connect?endpoint=${Uri.encodeComponent(bridge.baseUrl)}'
          '&local_endpoint=${Uri.encodeComponent(bridge.baseUrl)}'
          '&token=tok_fastlane&pureread_root=/gdrive/Pure Series/PureRead';

      final pcCtrl = await PureReadController.bootstrap(
        rootDirOverride: pcRoot,
        secretsOverride: _MemSecretStore(),
      );
      final phoneCtrl = await PureReadController.bootstrap(
        rootDirOverride: phoneRoot,
        secretsOverride: _MemSecretStore(),
      );
      addTearDown(() async {
        await pcCtrl.cloudSync.waitForIdle();
        await phoneCtrl.cloudSync.waitForIdle();
        pcCtrl.dispose();
        phoneCtrl.dispose();
      });

      await pcCtrl.cloudSync.importTransferCode(pairingUri);
      await pcCtrl.cloudSync.syncNow();
      await phoneCtrl.cloudSync.importTransferCode(pairingUri);
      await phoneCtrl.cloudSync.syncNow();

      // 手机端导入一本慢速大 PDF 书籍并触发后台静默自动同步（100ms 防抖）
      final slowBook = _seedBook(
        db: phoneCtrl.db,
        booksDir: phoneCtrl.booksDir,
        bookId: 'bk_slow_pdf',
        title: '药理学大部头教材',
        pdfSizeBytes: 64 * 1024,
      );
      final sw = Stopwatch()..start();
      phoneCtrl.cloudSync.scheduleAutoSyncIfEnabled(
        debounce: const Duration(milliseconds: 40),
      );

      // 断言 1：在原书 PDF 650ms 上传尚未完成之前，电脑端书架已经秒级热刷新出现新书与章节目录！
      while (sw.elapsedMilliseconds < 580) {
        if (pcCtrl.db.getBook(slowBook.id) != null) break;
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(
        pcCtrl.db.getBook(slowBook.id),
        isNotNull,
        reason: '元数据快车道必须在慢速 PDF 上传完成前就让电脑端书架刷出新书',
      );
      expect(pcCtrl.db.listTocNodes(slowBook.id), isNotEmpty);

      // 断言 2：在原书 PDF 仍在后台传输途中，手机端翻页到第 19 页，快车道不被阻塞，迅速同步至电脑端！
      phoneCtrl.db.updateBookReadingProgress(
        bookId: slowBook.id,
        physicalPage: 19,
        readAt: DateTime.utc(2026, 12, 2, 3, 0, 0),
      );
      phoneCtrl.cloudSync.scheduleAutoSyncIfEnabled(
        debounce: const Duration(milliseconds: 40),
      );

      // 等待后台慢车道完成上传 + 电脑端自动接收完原书 PDF
      final fullDeadline = DateTime.now().add(const Duration(seconds: 6));
      while (DateTime.now().isBefore(fullDeadline)) {
        final b = pcCtrl.db.getBook(slowBook.id);
        if (b != null &&
            b.lastReadPage == 19 &&
            b.pdfPath.isNotEmpty &&
            File(b.pdfPath).existsSync()) {
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 40));
      }

      final finalPcBook = pcCtrl.db.getBook(slowBook.id)!;
      expect(finalPcBook.lastReadPage, 19);
      expect(finalPcBook.pdfPath, isNotEmpty);
      expect(File(finalPcBook.pdfPath).existsSync(), isTrue);
    });

    test('3) 三方合并基线防删后复活、同名 manifest.json 选新去重、以及网络故障严禁空清单覆盖远端', () async {
      final tmp = await Directory.systemTemp.createTemp('pureread_p4_3way_');
      addTearDown(() => tmp.delete(recursive: true));

      final dupCloud = _DuplicateCapableCloudClient();
      final dbA = await PureReadDb.open(p.join(tmp.path, 'a.sqlite'));
      final dbB = await PureReadDb.open(p.join(tmp.path, 'b.sqlite'));
      addTearDown(() {
        dbA.close();
        dbB.close();
      });
      final dirA = Directory(p.join(tmp.path, 'books_a'))..createSync();
      final dirB = Directory(p.join(tmp.path, 'books_b'))..createSync();

      final engA = CloudSyncEngine(db: dbA, booksStorageDir: dirA, deviceName: 'Dev-A');
      final engB = CloudSyncEngine(db: dbB, booksStorageDir: dirB, deviceName: 'Dev-B');

      _seedBook(db: dbA, booksDir: dirA, bookId: 'bk_keep', title: '保留教材');
      _seedBook(db: dbA, booksDir: dirA, bookId: 'bk_vanish', title: '即将从远端移除的书');

      await engA.sync(client: dupCloud);
      await engB.sync(client: dupCloud);
      expect(dbB.listBooks().map((b) => b.id).toSet(), {'bk_keep', 'bk_vanish'});

      // 构造网盘同名冲突与远端隐式删除：
      // 在 Pure Series/PureRead 下写入一份较旧的陈旧重复 manifest.json（仍含两本书），
      // 并写入一份较新的权威 manifest.json（已移除 bk_vanish，且不含 deletedBooks 墓碑）！
      final rootChildren = await dupCloud.listFolder('0');
      final psFolder = rootChildren.firstWhere((e) => e.name == 'Pure Series');
      final prFolder = (await dupCloud.listFolder(psFolder.id))
          .firstWhere((e) => e.name == 'PureRead');
      final existingRootFiles = await dupCloud.listFolder(prFolder.id);
      final origManifest = existingRootFiles.firstWhere(
        (e) => e.name == 'manifest.json',
      );
      final origJson = jsonDecode(
        utf8.decode(await dupCloud.downloadBytes(origManifest.id)),
      ) as Map<String, dynamic>;

      // 放入一份时间戳更旧的重复 manifest.json
      dupCloud.addRawEntry(
        parentId: prFolder.id,
        name: 'manifest.json',
        isFolder: false,
        bytes: utf8.encode(jsonEncode(origJson)),
        modifiedAt: DateTime.utc(2020, 1, 1),
      );

      // 更新较新的权威 manifest.json：移除 bk_vanish 且清空 deletedBooks
      final newerBooks = Map<String, dynamic>.from(origJson['books'] as Map)
        ..remove('bk_vanish');
      final newerJson = Map<String, dynamic>.from(origJson)
        ..['books'] = newerBooks
        ..['deletedBooks'] = <String, String>{}
        ..['updatedAt'] = DateTime.now().toUtc().add(const Duration(minutes: 2)).toIso8601String();
      await dupCloud.uploadBytes(
        parentId: prFolder.id,
        fileName: 'manifest.json',
        bytes: utf8.encode(jsonEncode(newerJson)),
        mimeType: 'application/json',
        existingFileId: origManifest.id,
      );

      // Dev-B 未修改 bk_vanish，执行双向同步：
      // 1) 必须命中最新的 manifest.json 并自动删除陈旧同名副本；
      // 2) 三方基线识别出 bk_vanish 从远端消失且本地未改动 -> 本地自动删除，绝不重传复活！
      final reportB = await engB.sync(client: dupCloud);
      expect(reportB.deletedLocalBooks, 1);
      expect(dbB.getBook('bk_vanish'), isNull);
      expect(dbB.getBook('bk_keep'), isNotNull);

      final afterRootFiles = (await dupCloud.listFolder(prFolder.id))
          .where((e) => !e.isFolder && e.name == 'manifest.json')
          .toList();
      expect(afterRootFiles, hasLength(1), reason: '重复的陈旧同名 manifest.json 必须被自动清理');

      // 验证网络异常读取 manifest.json 时严禁吞错覆盖远端
      final bridge = _Phase4BridgeServer(expectedToken: 'tok_net_err');
      await bridge.start();
      addTearDown(bridge.close);
      final pcClient = PureCloudDriveClient(
        credentials: CloudDriveCredentials(
          provider: CloudDriveProvider.pureCloud,
          endpoint: bridge.baseUrl,
          bridgeToken: 'tok_net_err',
          syncFolder: '/gdrive/Pure Series/PureRead',
        ),
        isWindowsOverride: true,
      );
      addTearDown(pcClient.close);
      await engB.sync(client: pcClient, rootFolderName: '/gdrive/Pure Series/PureRead');

      bridge.failManifestDownload = true;
      await expectLater(
        () => engB.sync(client: pcClient, rootFolderName: '/gdrive/Pure Series/PureRead'),
        throwsA(isA<CloudSyncException>()),
      );
    });

    test('4) PureCloud 重启导致 revision 回退至较小值时，watch 循环立即自愈对齐并拉取新变更', () async {
      final tmp = await Directory.systemTemp.createTemp('pureread_p4_rev_reset_');
      addTearDown(() => tmp.delete(recursive: true));

      final bridge = _Phase4BridgeServer(expectedToken: 'tok_rev')..revision = 25;
      await bridge.start();
      addTearDown(bridge.close);

      final pcRoot = Directory(p.join(tmp.path, 'pc'))..createSync();
      final phoneRoot = Directory(p.join(tmp.path, 'phone'))..createSync();
      final pairingUri =
          'cgbridge://connect?endpoint=${Uri.encodeComponent(bridge.baseUrl)}'
          '&local_endpoint=${Uri.encodeComponent(bridge.baseUrl)}'
          '&token=tok_rev&pureread_root=/gdrive/Pure Series/PureRead';

      final pcCtrl = await PureReadController.bootstrap(
        rootDirOverride: pcRoot,
        secretsOverride: _MemSecretStore(),
      );
      final phoneCtrl = await PureReadController.bootstrap(
        rootDirOverride: phoneRoot,
        secretsOverride: _MemSecretStore(),
      );
      addTearDown(() async {
        await pcCtrl.cloudSync.waitForIdle();
        await phoneCtrl.cloudSync.waitForIdle();
        pcCtrl.dispose();
        phoneCtrl.dispose();
      });

      await pcCtrl.cloudSync.importTransferCode(pairingUri);
      await pcCtrl.cloudSync.syncNow();
      expect(pcCtrl.cloudSync.lastWatchedRevision, greaterThanOrEqualTo(25));

      // 模拟 PureCloud 重启后 revision 回退为 2，且手机端上传了一本新书（revision 变为 3 < 25）
      bridge.revision = 1;
      await phoneCtrl.cloudSync.importTransferCode(pairingUri);
      _seedBook(
        db: phoneCtrl.db,
        booksDir: phoneCtrl.booksDir,
        bookId: 'bk_after_restart',
        title: '重启后新传教材',
      );
      await phoneCtrl.cloudSync.syncNow();
      expect(bridge.revision, lessThan(20));

      // 唤醒当前挂起的 watch 连接，验证电脑端自动对齐较低的 revision 并拉下新书
      bridge.setRevisionAndWake(bridge.revision);

      final deadline = DateTime.now().add(const Duration(seconds: 5));
      while (DateTime.now().isBefore(deadline)) {
        if (pcCtrl.db.getBook('bk_after_restart') != null) break;
        await Future<void>.delayed(const Duration(milliseconds: 30));
      }
      expect(pcCtrl.db.getBook('bk_after_restart')?.title, '重启后新传教材');
    });

    testWidgets('5) 交互静默化与挂载网盘失效显式告警：主页与文库零同步闪烁，设置页顶层直接暴露夸克 Cookie 过期原因与重试入口', (
      tester,
    ) async {
      final tmp = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('pureread_p4_silent_ui_'),
      ))!;
      late _Phase4BridgeServer bridge;
      late PureReadController controller;

      await tester.runAsync(() async {
        bridge = _Phase4BridgeServer(expectedToken: 'tok_quark_exp')
          ..quarkAuthExpired = true;
        await bridge.start();

        controller = await PureReadController.bootstrap(
          rootDirOverride: tmp,
          secretsOverride: _MemSecretStore(),
          cloudDriveClientFactory: (creds, onUpdated) => PureCloudDriveClient(
            credentials: creds,
            onCredentialsUpdated: onUpdated,
            isWindowsOverride: true,
          ),
        );
        final uri =
            'cgbridge://connect?endpoint=${Uri.encodeComponent(bridge.baseUrl)}'
            '&local_endpoint=${Uri.encodeComponent(bridge.baseUrl)}'
            '&token=tok_quark_exp&pureread_root=/quark/Pure Series/PureRead';
        await controller.cloudSync.importTransferCode(uri);
        try {
          await controller.cloudSync.testConnection();
        } catch (_) {}
      });
      addTearDown(() async {
        await tester.runAsync(() async {
          await controller.cloudSync.waitForIdle();
          controller.dispose();
          await bridge.close();
          await tmp.delete(recursive: true);
        });
      });

      await tester.binding.setSurfaceSize(const Size(430, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      // 1) 主页 (PureReadShell -> SearchWorkbenchPage) 完全没有任何同步胶囊或错误条打扰
      await tester.pumpWidget(
        MaterialApp(
          theme: buildPureReadTheme(Brightness.light),
          home: PureReadShell(controller: controller),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('btn-library-cloud-sync')), findsNothing);
      expect(find.byKey(const ValueKey('pureread-sync-error-banner')), findsNothing);

      // 2) 文库页同样 100% 干净无同步图标
      await tester.pumpWidget(
        MaterialApp(
          theme: buildPureReadTheme(Brightness.light),
          home: Scaffold(body: LibraryPage(controller: controller)),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('btn-library-cloud-sync')), findsNothing);

      // 3) 进入设置页：无需展开折叠菜单，第一眼即可看到挂载夸克 Cookie 过期的明确告警与重试按钮
      await tester.pumpWidget(
        MaterialApp(
          theme: buildPureReadTheme(Brightness.light),
          home: SettingsSyncPage(controller: controller),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('pureread-sync-meta')), findsOneWidget);
      expect(find.byKey(const ValueKey('pureread-sync-error-banner')), findsOneWidget);
      expect(find.textContaining('夸克网盘'), findsWidgets);
      expect(find.textContaining('已过期'), findsWidgets);
      expect(find.byKey(const ValueKey('btn-pureread-sync-retry')), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    test(
      '8. 真实 PureCloud /v1/health 字段契约对齐：精准识别 status/kind/remark/disabled/status_message 与对象型 auth_warnings，且隔离无关挂载盘',
      () async {
        Map<String, Object?> healthPayload = {};
        final srv = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => srv.close(force: true));
        srv.listen((req) async {
          req.response.statusCode = HttpStatus.ok;
          req.response.headers.contentType = ContentType.json;
          req.response.write(jsonEncode(healthPayload));
          await req.response.close();
        });
        final baseUrl = 'http://127.0.0.1:${srv.port}';

        PureCloudDriveClient buildClient(String syncFolder) =>
            PureCloudDriveClient(
              credentials: CloudDriveCredentials(
                provider: CloudDriveProvider.pureCloud,
                endpoint: baseUrl,
                localEndpoint: baseUrl,
                bridgeToken: 'cgb_contract_tok',
                syncFolder: syncFolder,
              ),
              isWindowsOverride: true,
            );

        // 场景 A：/quark 在线 (status == "work")，即使 google_drive_reachable == false 且 /aliyun 鉴权过期，/quark 仍正常通过
        healthPayload = {
          'ok': true,
          'service': 'PureCloud Sync Hub',
          'google_drive_reachable': false,
          'revisions': {'pureread': 7},
          'drives': [
            {
              'id': 1,
              'mount_path': '/quark',
              'driver': 'Quark',
              'kind': 'quark',
              'remark': '主力夸克盘',
              'status': 'work',
              'disabled': false,
              'auth_expired': false,
              'status_message': '已连接',
            },
            {
              'id': 2,
              'mount_path': '/aliyun',
              'driver': 'AliyundriveOpen',
              'kind': 'aliyun',
              'remark': '备用阿里盘',
              'status': 'failed to refresh_token: invalid_grant',
              'disabled': false,
              'auth_expired': true,
              'status_message':
                  '登录凭证已失效或过期，请重新扫码或更新令牌（failed to refresh_token: invalid_grant）',
            },
          ],
          'auth_warnings': [
            {
              'mount_path': '/aliyun',
              'kind': 'aliyun',
              'auth_expired': true,
              'message':
                  '登录凭证已失效或过期，请重新扫码或更新令牌（failed to refresh_token: invalid_grant）',
            },
          ],
        };

        final okClient = buildClient('/quark/Pure Series/PureRead');
        addTearDown(okClient.close);
        final info = await okClient.verifyAccount();
        expect(info.driveId, '/quark');
        expect(okClient.lastKnownRevision, 7);

        // 场景 B：目标盘 /aliyun 命中 auth_expired == true，准确上报 remark 与 status_message 且标记 isAuthError
        final aliClient = buildClient('/aliyun/Pure Series/PureRead');
        addTearDown(aliClient.close);
        await expectLater(
          aliClient.verifyAccount(),
          throwsA(
            isA<CloudSyncException>()
                .having((e) => e.isAuthError, 'isAuthError', isTrue)
                .having(
                  (e) => e.message,
                  'message',
                  allOf(contains('备用阿里盘'), contains('invalid_grant')),
                ),
          ),
        );

        // 场景 C：目标盘 /quark 非鉴权离线（status != "work", auth_expired: false），准确上报 status_message 绝不静默吞错
        healthPayload = {
          'ok': true,
          'google_drive_reachable': true,
          'drives': [
            {
              'id': 1,
              'mount_path': '/quark',
              'driver': 'Quark',
              'kind': 'quark',
              'remark': '主力夸克盘',
              'status': 'dial tcp i/o timeout',
              'disabled': false,
              'auth_expired': false,
              'status_message': '挂载异常：dial tcp i/o timeout',
            },
          ],
          'auth_warnings': [
            {
              'mount_path': '/quark',
              'kind': 'quark',
              'auth_expired': false,
              'message': '挂载异常：dial tcp i/o timeout',
            },
          ],
        };
        final offlineClient = buildClient('/quark/Pure Series/PureRead');
        addTearDown(offlineClient.close);
        await expectLater(
          offlineClient.verifyAccount(),
          throwsA(
            isA<CloudSyncException>()
                .having((e) => e.isAuthError, 'isAuthError', isFalse)
                .having(
                  (e) => e.message,
                  'message',
                  allOf(contains('主力夸克盘'), contains('dial tcp i/o timeout')),
                ),
          ),
        );

        // 场景 D：目标盘 /webdav 被暂停 (disabled: true)
        healthPayload = {
          'ok': true,
          'google_drive_reachable': true,
          'drives': [
            {
              'id': 3,
              'mount_path': '/webdav',
              'driver': 'WebDav',
              'kind': 'webdav',
              'remark': '家庭 NAS',
              'status': 'work',
              'disabled': true,
              'auth_expired': false,
              'status_message': '已暂停',
            },
          ],
        };
        final pausedClient = buildClient('/webdav/Pure Series/PureRead');
        addTearDown(pausedClient.close);
        await expectLater(
          pausedClient.verifyAccount(),
          throwsA(
            isA<CloudSyncException>().having(
              (e) => e.message,
              'message',
              allOf(contains('家庭 NAS'), contains('已暂停')),
            ),
          ),
        );

        // 场景 E：不再读取虚构旧字段（online/provider/last_error/name），且隔离同类型不同挂载前缀（/quark vs /quark_old）
        healthPayload = {
          'ok': true,
          'engine_state': 'running',
          'google_drive_reachable': true,
          'drives': [
            {
              'id': 1,
              'mount_path': '/quark',
              'driver': 'Quark',
              'kind': 'quark',
              'remark': '当前正常夸克盘',
              'status': 'work',
              'disabled': false,
              'auth_expired': false,
              'status_message': '已连接',
              // 故意混入已废弃虚构字段，验证客户端严格忽略不读
              'online': false,
              'last_error': '不应被读取的旧字段错误',
              'name': '不应被读取的旧名称',
            },
            {
              'id': 2,
              'mount_path': '/quark_old',
              'driver': 'Quark',
              'kind': 'quark',
              'remark': '旧夸克盘',
              'status': '401 expired',
              'disabled': false,
              'auth_expired': true,
              'status_message': '登录凭证已失效或过期',
            },
          ],
          'auth_warnings': [
            {
              'mount_path': '/quark_old',
              'kind': 'quark',
              'auth_expired': true,
              'message': '登录凭证已失效或过期',
            },
          ],
        };
        final strictClient = buildClient('/quark/Pure Series/PureRead');
        addTearDown(strictClient.close);
        final strictInfo = await strictClient.verifyAccount();
        expect(strictInfo.driveId, '/quark');

        // 场景 F：PureCloud 存储引擎未运行（engine_state == "stopped"）时显式报错不吞错
        healthPayload = {
          'ok': true,
          'engine_state': 'stopped',
          'google_drive_reachable': true,
          'drives': const [],
        };
        final stoppedClient = buildClient('/quark/Pure Series/PureRead');
        addTearDown(stoppedClient.close);
        await expectLater(
          stoppedClient.verifyAccount(),
          throwsA(
            isA<CloudSyncException>().having(
              (e) => e.message,
              'message',
              contains('stopped'),
            ),
          ),
        );
      },
    );
  });
}
