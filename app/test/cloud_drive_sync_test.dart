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
import 'package:pureread/sync/cloud/aliyun_drive_client.dart';
import 'package:pureread/sync/cloud/cloud_drive_models.dart';
import 'package:pureread/sync/cloud/cloud_drive_provider.dart';
import 'package:pureread/sync/cloud/cloud_sync_engine.dart';
import 'package:pureread/sync/cloud/google_drive_client.dart';
import 'package:pureread/sync/cloud/oauth_loopback_helper.dart';
import 'package:pureread/sync/cloud/quark_drive_client.dart';
import 'package:pureread/theme/pureread_theme.dart';
import 'package:pureread/ui/library_page.dart';
import 'package:pureread/ui/settings_sync_page.dart';

class _TestSecretStore extends SecretStore {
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

/// 内存虚拟网盘存储（模拟远端 Google/夸克/阿里云盘的文件树与读写计数，支持双向端到端校验）。
class _InMemoryCloudStore {
  int _seq = 1;
  final Map<String, _MemNode> nodes = {};
  int pdfUploadCount = 0;
  int pdfDownloadCount = 0;

  _MemNode createFolder(String parentId, String name) {
    for (final n in nodes.values) {
      if (n.parentId == parentId && n.name == name && n.isFolder) return n;
    }
    final id = 'fld_${_seq++}';
    final node = _MemNode(id: id, parentId: parentId, name: name, isFolder: true);
    nodes[id] = node;
    return node;
  }

  _MemNode putFile(String parentId, String name, List<int> bytes, {String? existingId}) {
    if (name == 'book.pdf') pdfUploadCount++;
    if (existingId != null && nodes.containsKey(existingId)) {
      final n = nodes[existingId]!;
      n.bytes = Uint8List.fromList(bytes);
      n.modifiedAt = DateTime.now().toUtc();
      return n;
    }
    for (final n in nodes.values) {
      if (n.parentId == parentId && n.name == name && !n.isFolder) {
        n.bytes = Uint8List.fromList(bytes);
        n.modifiedAt = DateTime.now().toUtc();
        return n;
      }
    }
    final id = 'fil_${_seq++}';
    final node = _MemNode(
      id: id,
      parentId: parentId,
      name: name,
      isFolder: false,
      bytes: Uint8List.fromList(bytes),
    );
    nodes[id] = node;
    return node;
  }

  void deleteRecursive(String id) {
    final children = nodes.values.where((n) => n.parentId == id).map((n) => n.id).toList();
    for (final cid in children) {
      deleteRecursive(cid);
    }
    nodes.remove(id);
  }

  _MemNode? findByPath(String rootParentId, List<String> segments) {
    var curId = rootParentId;
    _MemNode? cur;
    for (final seg in segments) {
      cur = nodes.values
          .where((n) => n.parentId == curId && n.name == seg)
          .firstOrNull;
      if (cur == null) return null;
      curId = cur.id;
    }
    return cur;
  }
}

class _MemNode {
  _MemNode({
    required this.id,
    required this.parentId,
    required this.name,
    required this.isFolder,
    Uint8List? bytes,
  }) : bytes = bytes ?? Uint8List(0),
       modifiedAt = DateTime.now().toUtc();

  final String id;
  final String parentId;
  String name;
  final bool isFolder;
  Uint8List bytes;
  DateTime modifiedAt;

  CloudDriveRemoteEntry toEntry() => CloudDriveRemoteEntry(
    id: id,
    name: name,
    isFolder: isFolder,
    size: bytes.length,
    modifiedAt: modifiedAt,
    parentId: parentId,
  );
}

class _InMemoryCloudDriveClient implements CloudDriveClient {
  _InMemoryCloudDriveClient({
    required this.provider,
    required this.store,
    this.accountName = '测试网盘账号',
  });

  @override
  final CloudDriveProvider provider;
  final _InMemoryCloudStore store;
  final String accountName;

  @override
  String get rootParentId => provider == CloudDriveProvider.quarkDrive ? '0' : 'root';

  @override
  Future<CloudDriveAccountInfo> verifyAccount() async => CloudDriveAccountInfo(
    provider: provider,
    displayName: accountName,
    usedBytes: 512 * 1024 * 1024,
    totalBytes: 100 * 1024 * 1024 * 1024,
  );

  @override
  Future<List<CloudDriveRemoteEntry>> listFolder(String folderId) async {
    return store.nodes.values
        .where((n) => n.parentId == folderId)
        .map((n) => n.toEntry())
        .toList(growable: false);
  }

  @override
  Future<CloudDriveRemoteEntry> ensureFolder(
    String parentId,
    String folderName,
  ) async {
    final segs = folderName
        .replaceAll('\\', '/')
        .split('/')
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .toList();
    var curParent = parentId;
    late _MemNode curNode;
    for (final seg in segs) {
      curNode = store.createFolder(curParent, seg);
      curParent = curNode.id;
    }
    return curNode.toEntry();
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
    onProgress?.call(bytes.length, bytes.length);
    return store.putFile(parentId, fileName, bytes, existingId: existingFileId).toEntry();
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
    final len = await file.length();
    if (len > kMaxAutoUploadPdfBytes) {
      throw CloudOversizeFileSkippedException(
        fileName: fileName,
        fileBytes: len,
      );
    }
    final data = await file.readAsBytes();
    onProgress?.call(data.length, data.length);
    return store.putFile(parentId, fileName, data, existingId: existingFileId).toEntry();
  }

  @override
  Future<Uint8List> downloadBytes(String fileId) async {
    final node = store.nodes[fileId];
    if (node == null) throw const CloudSyncException('文件不存在', statusCode: 404);
    return Uint8List.fromList(node.bytes);
  }

  @override
  Future<void> downloadToFile(
    String fileId,
    File destination, {
    void Function(int received, int total)? onProgress,
  }) async {
    final node = store.nodes[fileId];
    if (node == null) throw const CloudSyncException('文件不存在', statusCode: 404);
    if (node.name == 'book.pdf') store.pdfDownloadCount++;
    await destination.parent.create(recursive: true);
    await destination.writeAsBytes(node.bytes, flush: true);
    onProgress?.call(node.bytes.length, node.bytes.length);
  }

  @override
  Future<void> deleteEntry(String fileId) async {
    store.deleteRecursive(fileId);
  }

  @override
  void close() {}
}

PureBook _seedBook({
  required PureReadDb db,
  required Directory booksDir,
  required String bookId,
  required String title,
  required String categoryId,
  List<int>? pdfBytes,
}) {
  final bytes = pdfBytes ?? List<int>.generate(4096, (i) => (i * 17 + 3) & 0xFF);
  booksDir.createSync(recursive: true);
  final pdfFile = File(p.join(booksDir.path, '$bookId.pdf'));
  pdfFile.writeAsBytesSync(bytes, flush: true);
  final sha = sha256.convert(bytes).toString();

  final indexer = BookIndexer(db: db, booksStorageDir: booksDir);
  return indexer.indexExtractedPages(
    bookId: bookId,
    categoryId: categoryId,
    title: title,
    discipline: '临床医学',
    pdfPath: pdfFile.path,
    pdfSha256: sha,
    pdfBytes: bytes.length,
    manualPageOffset: 0,
    outline: const [
      RawOutlineItem(title: '第一章 呼吸衰竭', pageNumber: 1),
      RawOutlineItem(title: '第二章 急性冠脉综合征', pageNumber: 2),
      RawOutlineItem(title: '第三章 心力衰竭', pageNumber: 3),
    ],
    pages: const [
      ExtractedPageData(
        physicalPage: 1,
        fullText: '第一章 呼吸衰竭\nⅡ型呼吸衰竭 PaO2 < 60mmHg 且 PaCO2 > 50mmHg，需低浓度吸氧。',
        paragraphs: [
          (
            text: 'Ⅱ型呼吸衰竭 PaO2 < 60mmHg 且 PaCO2 > 50mmHg，需低浓度吸氧。',
            bboxes: [NormalizedBBox(left: 0.1, top: 0.1, right: 0.9, bottom: 0.2)],
          ),
        ],
      ),
      ExtractedPageData(
        physicalPage: 2,
        fullText: '第二章 急性冠脉综合征\n发病 12 小时内首选急诊 PCI 再灌注治疗。',
        paragraphs: [
          (
            text: '发病 12 小时内首选急诊 PCI 再灌注治疗。',
            bboxes: [NormalizedBBox(left: 0.1, top: 0.1, right: 0.9, bottom: 0.2)],
          ),
        ],
      ),
      ExtractedPageData(
        physicalPage: 3,
        fullText: '第三章 心力衰竭\n左心衰竭以肺循环淤血为特征，劳力性呼吸困难是最早症状。',
        paragraphs: [
          (
            text: '左心衰竭以肺循环淤血为特征，劳力性呼吸困难是最早症状。',
            bboxes: [NormalizedBBox(left: 0.1, top: 0.1, right: 0.9, bottom: 0.2)],
          ),
        ],
      ),
    ],
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  group('1) 三大网盘真实 HTTP 协议客户端端到端测试', () {
    test('Google Drive v3：PKCE OAuth 刷新、自动建 pureread 目录、Resumable 308 分片上传与 PATCH 更新/下载', () async {
      final store = _InMemoryCloudStore();
      var currentToken = 'expired-access-token';
      var refreshCalls = 0;
      final uploadSessions = <String, ({String parentId, String name, String? existingId, BytesBuilder buf, int total})>{};

      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);
      final base = 'http://127.0.0.1:${server.port}';

      server.listen((req) async {
        final path = req.uri.path;
        final bodyBytes = await CloudHttpUtils.readResponseBytes(req);
        final bodyText = utf8.decode(bodyBytes, allowMalformed: true);

        if (path == '/oauth/token') {
          final form = Uri.splitQueryString(bodyText);
          if (form['grant_type'] == 'authorization_code') {
            req.response.statusCode = 200;
            req.response.write(jsonEncode({
              'access_token': 'fresh-access-1',
              'refresh_token': 'refresh-tok-1',
              'expires_in': 3600,
            }));
          } else {
            refreshCalls++;
            currentToken = 'refreshed-access-$refreshCalls';
            req.response.statusCode = 200;
            req.response.write(jsonEncode({
              'access_token': currentToken,
              'expires_in': 3600,
            }));
          }
          await req.response.close();
          return;
        }

        // Upload session PUT endpoint (no bearer needed on presigned Location)
        if (path.startsWith('/upload_session/')) {
          final sid = path.substring('/upload_session/'.length);
          final sess = uploadSessions[sid]!;
          sess.buf.add(bodyBytes);
          final range = req.headers.value(HttpHeaders.contentRangeHeader) ?? '';
          final match = RegExp(r'bytes (\d+)-(\d+)/(\d+)').firstMatch(range);
          final endByte = match != null ? int.parse(match.group(2)!) : sess.total - 1;
          if (endByte + 1 < sess.total) {
            req.response.statusCode = 308;
            await req.response.close();
            return;
          }
          final node = store.putFile(
            sess.parentId,
            sess.name,
            sess.buf.takeBytes(),
            existingId: sess.existingId,
          );
          req.response.statusCode = 200;
          req.response.write(jsonEncode({
            'id': node.id,
            'name': node.name,
            'size': '${node.bytes.length}',
            'modifiedTime': node.modifiedAt.toIso8601String(),
          }));
          await req.response.close();
          return;
        }

        // Require fresh Bearer token
        final auth = req.headers.value(HttpHeaders.authorizationHeader) ?? '';
        if (auth != 'Bearer $currentToken') {
          req.response.statusCode = 401;
          req.response.write(jsonEncode({'error': {'message': 'Invalid Credentials'}}));
          await req.response.close();
          return;
        }

        if (path == '/drive/v3/about') {
          req.response.statusCode = 200;
          req.response.write(jsonEncode({
            'user': {'displayName': 'Alice Google', 'emailAddress': 'alice@gmail.com'},
            'storageQuota': {'usage': '1048576', 'limit': '16106127360'},
          }));
          await req.response.close();
          return;
        }

        if (path == '/drive/v3/files' && req.method == 'GET') {
          final q = req.uri.queryParameters['q'] ?? '';
          final parentMatch = RegExp(r"'([^']+)' in parents").firstMatch(q);
          final parentId = parentMatch?.group(1) ?? 'root';
          final nameMatch = RegExp(r"name = '([^']+)'").firstMatch(q);
          final wantFolder = q.contains('application/vnd.google-apps.folder');
          final matched = store.nodes.values.where((n) {
            if (n.parentId != parentId) return false;
            if (nameMatch != null && n.name != nameMatch.group(1)) return false;
            if (wantFolder && !n.isFolder) return false;
            return true;
          }).map((n) => {
            'id': n.id,
            'name': n.name,
            'mimeType': n.isFolder ? 'application/vnd.google-apps.folder' : 'application/octet-stream',
            'size': '${n.bytes.length}',
            'modifiedTime': n.modifiedAt.toIso8601String(),
          }).toList();
          req.response.statusCode = 200;
          req.response.write(jsonEncode({'files': matched}));
          await req.response.close();
          return;
        }

        if (path == '/drive/v3/files' && req.method == 'POST') {
          final map = jsonDecode(bodyText) as Map;
          final parentId = ((map['parents'] as List?)?.first ?? 'root').toString();
          final node = store.createFolder(parentId, '${map['name']}');
          req.response.statusCode = 200;
          req.response.write(jsonEncode({
            'id': node.id,
            'name': node.name,
            'mimeType': 'application/vnd.google-apps.folder',
            'modifiedTime': node.modifiedAt.toIso8601String(),
          }));
          await req.response.close();
          return;
        }

        if (path.startsWith('/upload/drive/v3/files')) {
          final map = jsonDecode(bodyText) as Map;
          final isPatch = req.method == 'PATCH';
          final existingId = isPatch ? path.split('/').last : null;
          final parentId = isPatch
              ? (store.nodes[existingId]?.parentId ?? 'root')
              : ((map['parents'] as List?)?.first ?? 'root').toString();
          final totalLen = int.tryParse(req.headers.value('X-Upload-Content-Length') ?? '0') ?? 0;
          final sid = 'sess_${uploadSessions.length + 1}';
          uploadSessions[sid] = (
            parentId: parentId,
            name: '${map['name']}',
            existingId: existingId,
            buf: BytesBuilder(),
            total: totalLen,
          );
          req.response.statusCode = 200;
          req.response.headers.set(HttpHeaders.locationHeader, '$base/upload_session/$sid');
          await req.response.close();
          return;
        }

        if (path.startsWith('/drive/v3/files/') && req.method == 'GET') {
          final fid = path.split('/').last;
          final node = store.nodes[fid];
          if (node == null) {
            req.response.statusCode = 404;
          } else {
            req.response.statusCode = 200;
            req.response.add(node.bytes);
          }
          await req.response.close();
          return;
        }

        if (path.startsWith('/drive/v3/files/') && req.method == 'DELETE') {
          final fid = path.split('/').last;
          store.deleteRecursive(fid);
          req.response.statusCode = 204;
          await req.response.close();
          return;
        }

        req.response.statusCode = 404;
        await req.response.close();
      });

      // Verify code exchange + loopback manual parser
      final exchanged = await GoogleDriveClient.exchangeAuthorizationCode(
        clientId: 'cid-google',
        clientSecret: 'csec-google',
        code: OAuthLoopbackSession.extractCodeFromManualInput(
          'http://127.0.0.1:9999/callback?code=auth_code_123&state=xyz',
        ),
        redirectUri: 'http://127.0.0.1:9999/callback',
        codeVerifier: 'verifier',
        tokenEndpoint: '$base/oauth/token',
      );
      expect(exchanged.refreshToken, 'refresh-tok-1');

      CloudDriveCredentials? updatedCreds;
      final client = GoogleDriveClient(
        credentials: const CloudDriveCredentials(
          provider: CloudDriveProvider.googleDrive,
          clientId: 'cid-google',
          clientSecret: 'csec-google',
          refreshToken: 'refresh-tok-1',
          accessToken: 'stale-token-causes-401',
        ),
        onCredentialsUpdated: (c) async => updatedCreds = c,
        apiBaseUrl: '$base/drive/v3',
        uploadBaseUrl: '$base/upload/drive/v3',
        tokenEndpoint: '$base/oauth/token',
      );
      addTearDown(client.close);

      final info = await client.verifyAccount();
      expect(info.displayName, 'Alice Google');
      expect(refreshCalls, 1);
      expect(updatedCreds?.accessToken, 'refreshed-access-1');

      final root = await client.ensureFolder('root', 'Pure Series/PureRead');
      expect(root.name, 'PureRead');
      expect(store.findByPath('root', ['Pure Series', 'PureRead'])?.id, root.id);

      final uploaded = await client.uploadBytes(
        parentId: root.id,
        fileName: 'manifest.json',
        bytes: utf8.encode('{"v":1}'),
        mimeType: 'application/json',
      );
      final updated = await client.uploadBytes(
        parentId: root.id,
        fileName: 'manifest.json',
        bytes: utf8.encode('{"v":2}'),
        mimeType: 'application/json',
        existingFileId: uploaded.id,
      );
      expect(updated.id, uploaded.id);
      expect(utf8.decode(await client.downloadBytes(updated.id)), '{"v":2}');
    });

    test('阿里云盘 OpenAPI：扫码授权、getDriveInfo 资源库路由、分片上传原子覆盖与直链下载', () async {
      final store = _InMemoryCloudStore();
      final pendingParts = <String, ({String fileId, String parentId, String name, BytesBuilder buf})>{};
      var aliSeq = 0;
      var trashedIds = <String>[];

      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);
      final base = 'http://127.0.0.1:${server.port}';

      server.listen((req) async {
        final path = req.uri.path;
        final bodyBytes = await CloudHttpUtils.readResponseBytes(req);
        final bodyText = utf8.decode(bodyBytes, allowMalformed: true);

        if (path == '/oauth/authorize/qrcode') {
          req.response.statusCode = 200;
          req.response.write(jsonEncode({'sid': 'qr_sid_1', 'qrCodeUrl': '$base/qr.png'}));
          await req.response.close();
          return;
        }
        if (path == '/oauth/qrcode/qr_sid_1/status') {
          req.response.statusCode = 200;
          req.response.write(jsonEncode({'status': 'LoginSuccess', 'authCode': 'ali_code_88'}));
          await req.response.close();
          return;
        }
        if (path == '/oauth/access_token') {
          req.response.statusCode = 200;
          req.response.write(jsonEncode({
            'access_token': 'ali-access-ok',
            'refresh_token': 'ali-refresh-ok',
            'expires_in': 7200,
          }));
          await req.response.close();
          return;
        }
        if (path.startsWith('/oss_part/')) {
          final uid = path.split('/').last;
          pendingParts[uid]!.buf.add(bodyBytes);
          req.response.statusCode = 200;
          await req.response.close();
          return;
        }
        if (path.startsWith('/download/')) {
          final fid = path.split('/').last;
          req.response.statusCode = 200;
          req.response.add(store.nodes[fid]!.bytes);
          await req.response.close();
          return;
        }

        final json = bodyText.trim().isEmpty ? <String, dynamic>{} : Map<String, dynamic>.from(jsonDecode(bodyText) as Map);
        if (path == '/adrive/v1.0/user/getDriveInfo') {
          req.response.statusCode = 200;
          req.response.write(jsonEncode({
            'user_id': 'u_ali_1',
            'name': '阿里测试用户',
            'default_drive_id': 'drv_backup',
            'backup_drive_id': 'drv_backup',
            'resource_drive_id': 'drv_resource',
          }));
          await req.response.close();
          return;
        }
        if (path == '/adrive/v1.0/user/getSpaceInfo') {
          req.response.statusCode = 200;
          req.response.write(jsonEncode({
            'personal_space_info': {'used_size': 2048, 'total_size': 1099511627776},
          }));
          await req.response.close();
          return;
        }
        if (path == '/adrive/v1.0/openFile/list') {
          final pid = '${json['parent_file_id']}';
          final items = store.nodes.values
              .where((n) => n.parentId == pid)
              .map((n) => {
                'file_id': n.id,
                'name': n.name,
                'type': n.isFolder ? 'folder' : 'file',
                'size': n.bytes.length,
                'updated_at': n.modifiedAt.toIso8601String(),
              })
              .toList();
          req.response.statusCode = 200;
          req.response.write(jsonEncode({'items': items, 'next_marker': ''}));
          await req.response.close();
          return;
        }
        if (path == '/adrive/v1.0/openFile/create') {
          final pid = '${json['parent_file_id']}';
          final name = '${json['name']}';
          if (json['type'] == 'folder') {
            final node = store.createFolder(pid, name);
            req.response.statusCode = 200;
            req.response.write(jsonEncode({'file_id': node.id, 'file_name': node.name}));
          } else {
            aliSeq++;
            final uid = 'up_$aliSeq';
            final fid = 'ali_file_$aliSeq';
            pendingParts[uid] = (fileId: fid, parentId: pid, name: name, buf: BytesBuilder());
            req.response.statusCode = 200;
            req.response.write(jsonEncode({
              'file_id': fid,
              'upload_id': uid,
              'rapid_upload': false,
              'part_info_list': [
                {'part_number': 1, 'upload_url': '$base/oss_part/$uid'},
              ],
            }));
          }
          await req.response.close();
          return;
        }
        if (path == '/adrive/v1.0/openFile/complete') {
          final uid = '${json['upload_id']}';
          final pInfo = pendingParts.remove(uid)!;
          final node = _MemNode(
            id: pInfo.fileId,
            parentId: pInfo.parentId,
            name: pInfo.name,
            isFolder: false,
            bytes: pInfo.buf.takeBytes(),
          );
          store.nodes[node.id] = node;
          req.response.statusCode = 200;
          req.response.write(jsonEncode({'file_id': node.id, 'name': node.name}));
          await req.response.close();
          return;
        }
        if (path == '/adrive/v1.0/openFile/recyclebin/trash') {
          final fid = '${json['file_id']}';
          trashedIds.add(fid);
          store.deleteRecursive(fid);
          req.response.statusCode = 200;
          req.response.write(jsonEncode({'file_id': fid}));
          await req.response.close();
          return;
        }
        if (path == '/adrive/v1.0/openFile/update') {
          final fid = '${json['file_id']}';
          store.nodes[fid]!.name = '${json['name']}';
          req.response.statusCode = 200;
          req.response.write(jsonEncode({'file_id': fid, 'name': json['name']}));
          await req.response.close();
          return;
        }
        if (path == '/adrive/v1.0/openFile/getDownloadUrl') {
          final fid = '${json['file_id']}';
          req.response.statusCode = 200;
          req.response.write(jsonEncode({'url': '$base/download/$fid'}));
          await req.response.close();
          return;
        }
        req.response.statusCode = 404;
        await req.response.close();
      });

      final qr = await AliyunDriveClient.createQrCodeLogin(
        clientId: 'ali_cid',
        clientSecret: 'ali_sec',
        apiBaseUrl: base,
      );
      expect(qr.sid, 'qr_sid_1');
      final polled = await AliyunDriveClient.pollQrCodeStatus(sid: qr.sid, apiBaseUrl: base);
      expect(polled.status, 'LoginSuccess');
      final creds = await AliyunDriveClient.exchangeAuthorizationCode(
        clientId: 'ali_cid',
        clientSecret: 'ali_sec',
        code: polled.authCode,
        oauthTokenUrl: '$base/oauth/access_token',
      );
      expect(creds.accessToken, 'ali-access-ok');

      final client = AliyunDriveClient(credentials: creds, apiBaseUrl: base);
      addTearDown(client.close);

      final info = await client.verifyAccount();
      expect(info.displayName, '阿里测试用户');
      expect(info.driveId, 'drv_resource');

      final root = await client.ensureFolder('root', 'Pure Series/PureRead');
      expect(store.findByPath('root', ['Pure Series', 'PureRead'])?.id, root.id);
      final v1 = await client.uploadBytes(
        parentId: root.id,
        fileName: 'meta.json',
        bytes: utf8.encode('version-1'),
        mimeType: 'application/json',
      );
      final v2 = await client.uploadBytes(
        parentId: root.id,
        fileName: 'meta.json',
        bytes: utf8.encode('version-2'),
        mimeType: 'application/json',
        existingFileId: v1.id,
      );
      expect(trashedIds, contains(v1.id));
      expect(utf8.decode(await client.downloadBytes(v2.id)), 'version-2');
      final listed = await client.listFolder(root.id);
      expect(listed.where((e) => e.name == 'meta.json'), hasLength(1));
    });

    test('夸克网盘 PC/OSS：Cookie 自动续期 __puus、5 步 OSS 签名上传与合并提交、直链下载', () async {
      final store = _InMemoryCloudStore();
      final tasks = <String, ({String fid, String parentId, String name, BytesBuilder buf, bool committed})>{};
      var sawOssCallback = false;

      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);
      final base = 'http://127.0.0.1:${server.port}';

      server.listen((req) async {
        final path = req.uri.path;
        final bodyBytes = await CloudHttpUtils.readResponseBytes(req);
        final bodyText = utf8.decode(bodyBytes, allowMalformed: true);

        if (path == '/account/info') {
          req.response.headers.add(HttpHeaders.setCookieHeader, '__puus=new_puus_999; Path=/');
          req.response.statusCode = 200;
          req.response.write(jsonEncode({'data': {'nickname': '夸克测试号'}}));
          await req.response.close();
          return;
        }
        if (path.startsWith('/oss/')) {
          final objKey = path.substring('/oss/'.length);
          final task = tasks[objKey]!;
          if (req.method == 'PUT') {
            task.buf.add(bodyBytes);
            req.response.headers.set(HttpHeaders.etagHeader, '"etag_part_1"');
            req.response.statusCode = 200;
          } else if (req.method == 'POST') {
            sawOssCallback = (req.headers.value('x-oss-callback') ?? '').isNotEmpty;
            tasks[objKey] = (
              fid: task.fid,
              parentId: task.parentId,
              name: task.name,
              buf: task.buf,
              committed: true,
            );
            req.response.statusCode = 200;
          }
          await req.response.close();
          return;
        }
        if (path.startsWith('/qk_dl/')) {
          final fid = path.split('/').last;
          req.response.statusCode = 200;
          req.response.add(store.nodes[fid]!.bytes);
          await req.response.close();
          return;
        }

        final json = bodyText.trim().isEmpty ? <String, dynamic>{} : Map<String, dynamic>.from(jsonDecode(bodyText) as Map);
        if (path == '/1/clouddrive/member') {
          req.response.statusCode = 200;
          req.response.write(jsonEncode({
            'status': 200,
            'code': 0,
            'data': {'total_capacity': 6597069766656, 'use_capacity': 104857600},
          }));
          await req.response.close();
          return;
        }
        if (path == '/1/clouddrive/file/sort') {
          final pid = req.uri.queryParameters['pdir_fid'] ?? '0';
          final list = store.nodes.values
              .where((n) => n.parentId == pid)
              .map((n) => {
                'fid': n.id,
                'file_name': n.name,
                'dir': n.isFolder,
                'file': !n.isFolder,
                'size': n.bytes.length,
                'updated_at': n.modifiedAt.millisecondsSinceEpoch,
              })
              .toList();
          req.response.statusCode = 200;
          req.response.write(jsonEncode({
            'status': 200,
            'code': 0,
            'data': {'list': list},
            'metadata': {'_total': list.length},
          }));
          await req.response.close();
          return;
        }
        if (path == '/1/clouddrive/file' && req.method == 'POST') {
          final node = store.createFolder('${json['pdir_fid']}', '${json['file_name']}');
          req.response.statusCode = 200;
          req.response.write(jsonEncode({'status': 200, 'code': 0, 'data': {'fid': node.id}}));
          await req.response.close();
          return;
        }
        if (path == '/1/clouddrive/file/upload/pre') {
          final objKey = 'obj_${tasks.length + 1}';
          final fid = 'qk_file_${tasks.length + 1}';
          tasks[objKey] = (
            fid: fid,
            parentId: '${json['pdir_fid']}',
            name: '${json['file_name']}',
            buf: BytesBuilder(),
            committed: false,
          );
          req.response.statusCode = 200;
          req.response.write(jsonEncode({
            'status': 200,
            'code': 0,
            'data': {
              'fid': fid,
              'task_id': 'task_$objKey',
              'obj_key': objKey,
              'upload_id': 'uid_$objKey',
              'auth_info': 'auth_info_1',
              'bucket': 'pds-test',
              'upload_url': 'oss-cn-hangzhou.aliyuncs.com',
              'callback': {'callbackUrl': 'https://cb.example/ok'},
              'finish': false,
            },
            'metadata': {'part_size': 1024 * 1024},
          }));
          await req.response.close();
          return;
        }
        if (path == '/1/clouddrive/file/update/hash') {
          req.response.statusCode = 200;
          req.response.write(jsonEncode({'status': 200, 'code': 0, 'data': {'finish': false}}));
          await req.response.close();
          return;
        }
        if (path == '/1/clouddrive/file/upload/auth') {
          req.response.statusCode = 200;
          req.response.write(jsonEncode({'status': 200, 'code': 0, 'data': {'auth_key': 'OSS key:sig'}}));
          await req.response.close();
          return;
        }
        if (path == '/1/clouddrive/file/upload/finish') {
          final objKey = '${json['obj_key']}';
          final t = tasks.remove(objKey)!;
          expect(t.committed, isTrue);
          final node = _MemNode(
            id: t.fid,
            parentId: t.parentId,
            name: t.name,
            isFolder: false,
            bytes: t.buf.takeBytes(),
          );
          store.nodes[node.id] = node;
          req.response.statusCode = 200;
          req.response.write(jsonEncode({'status': 200, 'code': 0, 'data': {'fid': node.id}}));
          await req.response.close();
          return;
        }
        if (path == '/1/clouddrive/file/download') {
          final fids = (json['fids'] as List).map((e) => '$e').toList();
          req.response.statusCode = 200;
          req.response.write(jsonEncode({
            'status': 200,
            'code': 0,
            'data': [
              {'fid': fids.first, 'download_url': '$base/qk_dl/${fids.first}'},
            ],
          }));
          await req.response.close();
          return;
        }
        if (path == '/1/clouddrive/file/delete') {
          for (final fid in (json['filelist'] as List)) {
            store.deleteRecursive('$fid');
          }
          req.response.statusCode = 200;
          req.response.write(jsonEncode({'status': 200, 'code': 0}));
          await req.response.close();
          return;
        }
        if (path == '/1/clouddrive/file/rename') {
          store.nodes['${json['fid']}']!.name = '${json['file_name']}';
          req.response.statusCode = 200;
          req.response.write(jsonEncode({'status': 200, 'code': 0}));
          await req.response.close();
          return;
        }
        req.response.statusCode = 404;
        await req.response.close();
      });

      CloudDriveCredentials? refreshedCreds;
      final client = QuarkDriveClient(
        credentials: const CloudDriveCredentials(
          provider: CloudDriveProvider.quarkDrive,
          cookie: '__puus=old_puus_111; b-user-id=u1',
        ),
        onCredentialsUpdated: (c) async => refreshedCreds = c,
        driveBaseUrl: '$base/1/clouddrive',
        accountBaseUrl: base,
        ossUrlRewriter: (orig) => Uri.parse('$base/oss${orig.path}').replace(
          queryParameters: orig.queryParameters,
        ),
      );
      addTearDown(client.close);

      final info = await client.verifyAccount();
      expect(info.displayName, '夸克测试号');
      expect(refreshedCreds?.cookie, contains('__puus=new_puus_999'));

      final root = await client.ensureFolder('0', 'Pure Series/PureRead');
      expect(store.findByPath('0', ['Pure Series', 'PureRead'])?.id, root.id);
      final uploaded = await client.uploadBytes(
        parentId: root.id,
        fileName: 'knowledge.md',
        bytes: utf8.encode('# 呼吸衰竭知识点'),
        mimeType: 'text/markdown',
      );
      expect(sawOssCallback, isTrue);
      expect(utf8.decode(await client.downloadBytes(uploaded.id)), '# 呼吸衰竭知识点');
    });
  });

  group('2) 手机 ↔ 电脑 pureread 文件夹双向智能合并、知识点导出、增量去重与墓碑删除', () {
    test('电脑与手机两端并发提炼不同章节知识点无损合并、自动生成可读 Markdown、PDF 去重与跨端删除同步', () async {
      final tmp = await Directory.systemTemp.createTemp('pureread_cloud_e2e_');
      addTearDown(() => tmp.delete(recursive: true));

      final pcDir = Directory(p.join(tmp.path, 'pc'))..createSync();
      final phoneDir = Directory(p.join(tmp.path, 'phone'))..createSync();

      final pcDb = await PureReadDb.open(p.join(pcDir.path, 'pc.sqlite'));
      final phoneDb = await PureReadDb.open(p.join(phoneDir.path, 'phone.sqlite'));
      addTearDown(() {
        pcDb.close();
        phoneDb.close();
      });

      final pcBooksDir = Directory(p.join(pcDir.path, 'books'));
      final phoneBooksDir = Directory(p.join(phoneDir.path, 'books'));
      final cloudStore = _InMemoryCloudStore();

      final pcEngine = CloudSyncEngine(
        db: pcDb,
        booksStorageDir: pcBooksDir,
        deviceName: 'Windows-PC',
      );
      final phoneEngine = CloudSyncEngine(
        db: phoneDb,
        booksStorageDir: phoneBooksDir,
        deviceName: 'Android-Phone',
      );
      final pcClient = _InMemoryCloudDriveClient(
        provider: CloudDriveProvider.googleDrive,
        store: cloudStore,
      );
      final phoneClient = _InMemoryCloudDriveClient(
        provider: CloudDriveProvider.googleDrive,
        store: cloudStore,
      );

      // Step 1: 电脑端创建专业分类、导入原书、提炼第一章知识点并添加批注和自测记录
      pcDb.upsertCategory(
        LibraryCategory(
          id: 'cat_med',
          name: '临床医学教材',
          discipline: '内科学',
          sortOrder: 1,
          createdAt: DateTime.now().toUtc(),
        ),
      );
      final book1 = _seedBook(
        db: pcDb,
        booksDir: pcBooksDir,
        bookId: 'bk_med_sync',
        title: '内科学第九版',
        categoryId: 'cat_med',
      );
      final pcTocs = pcDb.listTocNodes(book1.id, substantiveOnly: true);
      pcDb.updateChapterSummary(
        chapterId: pcTocs[0].id,
        keyPoints: const [
          ChapterKeyPoint(
            title: 'Ⅱ型呼吸衰竭血气标准',
            summary: 'PaO2 < 60mmHg 同时伴 PaCO2 > 50mmHg，需低浓度持续吸氧。',
            page: 1,
            quote: 'Ⅱ型呼吸衰竭 PaO2 < 60mmHg 且 PaCO2 > 50mmHg',
            tags: ['血气分析', '氧疗'],
          ),
        ],
        modelId: 'deepseek_flash',
        modelLabel: 'DeepSeek Flash',
      );
      pcDb.upsertAnnotation(
        BookAnnotation(
          id: 'ann_pc_1',
          bookId: book1.id,
          chapterId: pcTocs[0].id,
          physicalPage: 1,
          logicalPage: 1,
          quote: '需低浓度吸氧',
          note: '高浓度吸氧会抑制呼吸中枢',
          createdAt: DateTime.now().toUtc(),
          updatedAt: DateTime.now().toUtc(),
        ),
      );
      pcDb.upsertCheckRecord(
        CheckRecord(
          id: 'chk_pc_1',
          bookId: book1.id,
          chapterId: pcTocs[0].id,
          kind: 'quiz',
          payloadJson: '[]',
          wrongItemsJson: '[]',
          scoreCorrect: 4,
          scoreTotal: 5,
          createdAt: DateTime.now().toUtc(),
        ),
      );

      // 电脑同步到网盘（即使传入旧版 'pureread' 也自动平滑升级并建齐 Pure Series/{PureView, PureRead, PureNote}）
      final r1 = await pcEngine.sync(client: pcClient, rootFolderName: 'pureread');
      expect(r1.uploadedBooks, 1);
      expect(r1.syncedKnowledgePoints, 1);
      expect(cloudStore.pdfUploadCount, 1);

      // 验证网盘自动建齐 Pure Series/{PureView, PureRead, PureNote} 三大子文件夹及完整同步树
      expect(cloudStore.findByPath('root', ['Pure Series', 'PureView']), isNotNull);
      expect(cloudStore.findByPath('root', ['Pure Series', 'PureRead']), isNotNull);
      expect(cloudStore.findByPath('root', ['Pure Series', 'PureNote']), isNotNull);
      expect(cloudStore.findByPath('root', ['Pure Series', 'PureRead', 'manifest.json']), isNotNull);
      expect(cloudStore.findByPath('root', ['Pure Series', 'PureRead', 'README.txt']), isNotNull);
      expect(cloudStore.findByPath('root', ['Pure Series', 'PureRead', 'books', 'bk_med_sync', 'book.pdf']), isNotNull);
      expect(cloudStore.findByPath('root', ['Pure Series', 'PureRead', 'books', 'bk_med_sync', 'meta.json']), isNotNull);
      final knowledgeFolder = cloudStore.findByPath('root', ['Pure Series', 'PureRead', '知识点'])!;
      final mdNodes = cloudStore.nodes.values
          .where((n) => n.parentId == knowledgeFolder.id && n.name.endsWith('.md'))
          .toList();
      expect(mdNodes, hasLength(1));
      expect(mdNodes.first.name, contains('内科学第九版'));
      final mdContent = utf8.decode(mdNodes.first.bytes);
      expect(mdContent, contains('第一章 呼吸衰竭'));
      expect(mdContent, contains('Ⅱ型呼吸衰竭血气标准'));
      expect(mdContent, contains('高浓度吸氧会抑制呼吸中枢'));

      // Step 2: 手机端从空库同步 -> 完整拉取分类、原书 PDF、章节、知识点、批注、自测记录及 FTS5 索引
      final r2 = await phoneEngine.sync(client: phoneClient, rootFolderName: 'pureread');
      expect(r2.downloadedBooks, 1);
      expect(cloudStore.pdfDownloadCount, 1);

      final phoneBook = phoneDb.getBook(book1.id);
      expect(phoneBook, isNotNull);
      expect(phoneBook!.title, '内科学第九版');
      expect(phoneBook.categoryId, 'cat_med');
      expect(await File(phoneBook.pdfPath).exists(), isTrue);
      expect(phoneDb.searchParagraphs('急诊 PCI').hits, hasLength(1));
      expect(phoneDb.listTocNodes(book1.id)[0].keyPoints, hasLength(1));
      expect(phoneDb.listAnnotations(book1.id), hasLength(1));
      expect(phoneDb.listAllCheckRecordsForBook(book1.id), hasLength(1));

      // Step 3: 无变更再次同步 -> 零流量完全跳过，不重传不重下 PDF
      final rNoop = await phoneEngine.sync(client: phoneClient, rootFolderName: 'pureread');
      expect(rNoop.hasChanges, isFalse);
      expect(rNoop.skippedBooks, 1);
      expect(cloudStore.pdfUploadCount, 1);
      expect(cloudStore.pdfDownloadCount, 1);

      // Step 4: 并发编辑！电脑提炼第 2 章，手机提炼第 3 章并加批注 -> 双向无损合并
      pcDb.updateChapterSummary(
        chapterId: pcTocs[1].id,
        keyPoints: const [
          ChapterKeyPoint(
            title: '急诊 PCI 时间窗',
            summary: '急性冠脉综合征发病 12 小时内首选急诊 PCI。',
            page: 2,
          ),
        ],
        modelId: 'deepseek_flash',
        modelLabel: 'DeepSeek Flash',
      );
      final phoneTocs = phoneDb.listTocNodes(book1.id, substantiveOnly: true);
      phoneDb.updateChapterSummary(
        chapterId: phoneTocs[2].id,
        keyPoints: const [
          ChapterKeyPoint(
            title: '左心衰典型症状',
            summary: '劳力性呼吸困难为最早表现。',
            page: 3,
          ),
        ],
        modelId: 'deepseek_v4_pro',
        modelLabel: 'DeepSeek V4 Pro',
      );
      phoneDb.upsertAnnotation(
        BookAnnotation(
          id: 'ann_phone_2',
          bookId: book1.id,
          chapterId: phoneTocs[2].id,
          physicalPage: 3,
          logicalPage: 3,
          note: '手机端补充复习笔记',
          createdAt: DateTime.now().toUtc(),
          updatedAt: DateTime.now().toUtc(),
        ),
      );

      // 电脑先同步 -> 手机再同步 -> 电脑再同步
      await pcEngine.sync(client: pcClient, rootFolderName: 'pureread');
      final rPhoneMerge = await phoneEngine.sync(client: phoneClient, rootFolderName: 'pureread');
      expect(rPhoneMerge.mergedBooks, 1);
      await pcEngine.sync(client: pcClient, rootFolderName: 'pureread');

      // 两端均无损保留第 1、2、3 章全部知识点与两条批注，且 PDF 全程只传过 1 次！
      for (final db in [pcDb, phoneDb]) {
        final nodes = db.listTocNodes(book1.id, substantiveOnly: true);
        expect(nodes[0].keyPoints.first.title, 'Ⅱ型呼吸衰竭血气标准');
        expect(nodes[1].keyPoints.first.title, '急诊 PCI 时间窗');
        expect(nodes[2].keyPoints.first.title, '左心衰典型症状');
        expect(db.listAnnotations(book1.id), hasLength(2));
      }
      expect(cloudStore.pdfUploadCount, 1);
      expect(cloudStore.pdfDownloadCount, 1);

      // Step 5: 跨端删除同步（电脑删除书籍后，手机同步自动清理）
      pcDb.deleteBook(book1.id);
      pcDb.recordDeletedBook(
        book1.id,
        deletedAt: DateTime.now().toUtc().add(const Duration(seconds: 5)),
      );
      final rDelPc = await pcEngine.sync(client: pcClient, rootFolderName: 'pureread');
      expect(rDelPc.deletedRemoteBooks, 1);

      final rDelPhone = await phoneEngine.sync(client: phoneClient, rootFolderName: 'pureread');
      expect(rDelPhone.deletedLocalBooks, 1);
      expect(phoneDb.getBook(book1.id), isNull);
    });

    test('跨设备配置码编解码与 settings.json 零明文凭证安全检查', () async {
      final tmp = await Directory.systemTemp.createTemp('pureread_cloud_sec_');
      addTearDown(() => tmp.delete(recursive: true));

      final secrets = _TestSecretStore();
      final controller = await PureReadController.bootstrap(
        rootDirOverride: tmp,
        secretsOverride: secrets,
      );
      addTearDown(controller.dispose);

      await controller.cloudSync.selectProvider(CloudDriveProvider.quarkDrive);
      await controller.cloudSync.saveCredentials(
        const CloudDriveCredentials(
          provider: CloudDriveProvider.quarkDrive,
          cookie: '__puus=SUPER_SECRET_COOKIE_XYZ_999',
          accountName: '夸克个人号',
        ),
      );
      await controller.cloudSync.updateSettings(
        rootFolderName: 'pureread',
        autoSyncEnabled: true,
      );

      // settings.json 绝对不得包含明文 Cookie 或任何敏感凭据，且旧 pureread 自动平滑迁移为 Pure Series/PureRead
      final settingsText = await controller.settingsFile.readAsString();
      expect(settingsText, isNot(contains('SUPER_SECRET_COOKIE_XYZ_999')));
      expect(settingsText, contains('"activeProvider":"quark_drive"'));
      expect(settingsText, contains('"rootFolderName":"Pure Series/PureRead"'));

      // 导出配置码并在另一台新设备控制器中一键导入
      final transferCode = controller.cloudSync.exportActiveTransferCode();
      expect(transferCode, startsWith(CloudConfigTransferCodec.prefix));

      final phoneTmp = await Directory.systemTemp.createTemp('pureread_cloud_phone_');
      addTearDown(() => phoneTmp.delete(recursive: true));
      final phoneCtrl = await PureReadController.bootstrap(
        rootDirOverride: phoneTmp,
        secretsOverride: _TestSecretStore(),
      );
      addTearDown(phoneCtrl.dispose);

      final importedProvider = await phoneCtrl.cloudSync.importTransferCode(transferCode);
      expect(importedProvider, CloudDriveProvider.quarkDrive);
      expect(phoneCtrl.cloudSync.activeProvider, CloudDriveProvider.quarkDrive);
      expect(phoneCtrl.cloudSync.config.normalizedFolderName, 'Pure Series/PureRead');
      expect(
        phoneCtrl.cloudSync.activeCredentials.cookie,
        '__puus=SUPER_SECRET_COOKIE_XYZ_999',
      );
    });
  });

  group('3) 设置页三大网盘同步面板与文库快捷同步 UI 交互测试', () {
    Future<void> pumpUntilFound(
      WidgetTester tester,
      Finder finder, {
      int maxTries = 80,
    }) async {
      for (var i = 0; i < maxTries; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 15)),
        );
        await tester.pump(const Duration(milliseconds: 16));
        if (finder.evaluate().isNotEmpty) return;
      }
    }

    testWidgets('设置页可切换三大网盘、保存加密凭证、验证连接并执行双向同步，且零泄露敏感词与明文', (tester) async {
      final tmp = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('pureread_cloud_ui_'),
      ))!;
      final cloudStore = _InMemoryCloudStore();
      late PureReadController controller;

      await tester.runAsync(() async {
        controller = await PureReadController.bootstrap(
          rootDirOverride: tmp,
          secretsOverride: _TestSecretStore(),
          cloudDriveClientFactory: (creds, _) => _InMemoryCloudDriveClient(
            provider: creds.provider,
            store: cloudStore,
            accountName: '${creds.provider.shortLabel}已验证账号',
          ),
        );
        _seedBook(
          db: controller.db,
          booksDir: controller.booksDir,
          bookId: 'bk_ui_sync',
          title: '外科学精要',
          categoryId: 'cat_default',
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

      // 先展开「更多同步设置」再验证多通道网盘与 PureCloud 配置表单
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

      // 默认展示统一 Pure Series/PureRead 目录提示与四大同步通道切换胶囊
      expect(find.byKey(const ValueKey('cloud-folder-label')), findsOneWidget);
      expect(find.textContaining('Pure Series/PureRead'), findsWidgets);
      expect(find.byKey(const ValueKey('cloud-provider-pure_cloud')), findsOneWidget);
      expect(find.byKey(const ValueKey('cloud-provider-google_drive')), findsOneWidget);
      expect(find.byKey(const ValueKey('cloud-provider-quark_drive')), findsOneWidget);
      expect(find.byKey(const ValueKey('cloud-provider-aliyun_drive')), findsOneWidget);

      // 切换到夸克网盘 -> 包含扫码按钮与输入 Cookie 保存 -> 立即同步
      await tester.tap(find.byKey(const ValueKey('cloud-provider-quark_drive')));
      await pumpUntilFound(tester, find.byKey(const ValueKey('input-quark-cookie')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('btn-quark-qr-login')), findsOneWidget);

      await tester.scrollUntilVisible(
        find.byKey(const ValueKey('input-quark-cookie')),
        120,
        scrollable: listScrollable,
      );
      await tester.enterText(
        find.byKey(const ValueKey('input-quark-cookie')),
        '__puus=my_test_quark_cookie_888',
      );
      await tester.pump();
      await tester.scrollUntilVisible(
        find.byKey(const ValueKey('btn-cloud-save-credentials')),
        120,
        scrollable: listScrollable,
      );
      await tester.tap(find.byKey(const ValueKey('btn-cloud-save-credentials')));
      await pumpUntilFound(
        tester,
        find.byKey(const ValueKey('cloud-sync-status-banner')),
      );
      await tester.pumpAndSettle();

      // 绝不在页面上回显明文 Cookie
      expect(find.textContaining('my_test_quark_cookie_888'), findsNothing);
      expect(controller.cloudSync.isActiveProviderConfigured, isTrue);

      await tester.ensureVisible(
        find.byKey(const ValueKey('btn-cloud-sync-now')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('btn-cloud-sync-now')));
      for (var i = 0; i < 100; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 15)),
        );
        await tester.pump(const Duration(milliseconds: 16));
        if (!controller.cloudSync.isSyncing &&
            find.textContaining('上传 1 本').evaluate().isNotEmpty) {
          break;
        }
      }
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('cloud-sync-status-banner')), findsOneWidget);
      expect(find.textContaining('上传 1 本'), findsWidgets);
      expect(cloudStore.findByPath('0', ['Pure Series', 'PureView']), isNotNull);
      expect(cloudStore.findByPath('0', ['Pure Series', 'PureRead', 'manifest.json']), isNotNull);
      expect(cloudStore.findByPath('0', ['Pure Series', 'PureNote']), isNotNull);

      // 切换到阿里云盘确认空间切换胶囊存在，且整页不含禁止露出的底层 jargon
      await tester.ensureVisible(
        find.byKey(const ValueKey('cloud-provider-aliyun_drive')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('cloud-provider-aliyun_drive')));
      await pumpUntilFound(tester, find.byKey(const ValueKey('aliyun-scope-resource')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('aliyun-scope-resource')), findsOneWidget);
      expect(find.byKey(const ValueKey('aliyun-scope-backup')), findsOneWidget);

      expect(find.textContaining('tsnet'), findsNothing);
      expect(find.textContaining('VPN'), findsNothing);
      expect(find.textContaining('循证'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('文库顶栏保持静默无同步胶囊，设置页一键同步至阿里云盘并展示安静状态反馈', (tester) async {
      final tmp = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('pureread_lib_cloud_'),
      ))!;
      final cloudStore = _InMemoryCloudStore();
      late PureReadController controller;

      await tester.runAsync(() async {
        controller = await PureReadController.bootstrap(
          rootDirOverride: tmp,
          secretsOverride: _TestSecretStore(),
          cloudDriveClientFactory: (creds, _) => _InMemoryCloudDriveClient(
            provider: creds.provider,
            store: cloudStore,
          ),
        );
        await controller.cloudSync.selectProvider(CloudDriveProvider.aliyunDrive);
        await controller.cloudSync.saveCredentials(
          const CloudDriveCredentials(
            provider: CloudDriveProvider.aliyunDrive,
            accessToken: 'ali-ui-token',
          ),
        );
        _seedBook(
          db: controller.db,
          booksDir: controller.booksDir,
          bookId: 'bk_lib_sync',
          title: '病理学核心笔记',
          categoryId: 'cat_default',
        );
      });
      addTearDown(() async {
        await tester.runAsync(() async => controller.dispose());
        await tester.runAsync(() => tmp.delete(recursive: true));
      });

      await tester.binding.setSurfaceSize(const Size(390, 844));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      // 1) 文库页面严格静默：不显示任何常驻云同步按钮或转圈提示
      await tester.pumpWidget(
        MaterialApp(
          theme: buildPureReadTheme(Brightness.light),
          home: Scaffold(body: LibraryPage(controller: controller)),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('btn-library-cloud-sync')), findsNothing);

      // 2) 进入设置页：顶部直接安静呈现同步通道摘要，点击立即同步完成阿里云盘落盘
      await tester.pumpWidget(
        MaterialApp(
          theme: buildPureReadTheme(Brightness.light),
          home: SettingsSyncPage(controller: controller),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('pureread-sync-meta')), findsOneWidget);
      final quickSyncBtn = find.byKey(
        const ValueKey('btn-settings-quick-cloud-sync'),
      );
      expect(quickSyncBtn, findsOneWidget);
      await tester.tap(quickSyncBtn);
      await pumpUntilFound(
        tester,
        find.textContaining('同步完成：上传 1 本'),
      );
      await tester.pumpAndSettle();

      expect(find.textContaining('最近同步：'), findsOneWidget);
      expect(cloudStore.findByPath('root', ['Pure Series', 'PureView']), isNotNull);
      expect(cloudStore.findByPath('root', ['Pure Series', 'PureNote']), isNotNull);
      expect(
        cloudStore.findByPath('root', [
          'Pure Series',
          'PureRead',
          'books',
          'bk_lib_sync',
          'meta.json',
        ]),
        isNotNull,
      );
      expect(tester.takeException(), isNull);
    });
  });
}
