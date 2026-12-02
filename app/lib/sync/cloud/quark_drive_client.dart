import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import 'cloud_drive_models.dart';
import 'cloud_drive_provider.dart';

/// 夸克网盘手机 App 扫码登录会话。
class QuarkQrLoginSession {
  const QuarkQrLoginSession({required this.token, required this.qrUrl});

  final String token;
  final String qrUrl;
}

/// 夸克网盘扫码状态轮询结果。
class QuarkQrPollResult {
  const QuarkQrPollResult({
    required this.status,
    this.cookie = '',
    this.nickname = '',
    this.message = '',
  });

  /// `pending` | `confirmed` | `expired`
  final String status;
  final String cookie;
  final String nickname;
  final String message;
}

/// 夸克网盘 PC/Web 协议客户端（`https://drive-pc.quark.cn`）：
/// - 支持手机夸克 App 扫码登录自动提取 Cookie（含 `__puus`），并兼容网页端 Cookie 直连；
/// - 基于 Cookie 鉴权，自动捕获服务端响应头 `Set-Cookie` 中的 `__puus` 实现无感续期持久化；
/// - 完整支持目录查询/分页 (`file/sort`)、自动多级建目录 (`file`)、文件直链下载 (`file/download`)、删除 (`file/delete`)、改名 (`file/rename`)；
/// - 完整支持夸克 5 步 OSS 分片上传与 MD5/SHA-1 秒传（`upload/pre` -> `update/hash` -> `upload/auth` + OSS PUT -> `CompleteMultipartUpload` + `x-oss-callback` -> `upload/finish`），
///   覆盖同名文件时同样采用先传临时名、成功后删旧改名的原子策略。
class QuarkDriveClient implements CloudDriveClient {
  QuarkDriveClient({
    required this.credentials,
    this.onCredentialsUpdated,
    this.driveBaseUrl = defaultDriveBaseUrl,
    this.accountBaseUrl = defaultAccountBaseUrl,
    this.ossUrlRewriter,
    this.allowOversizeUpload = false,
    HttpClient Function()? httpClientFactory,
  }) : _httpClientFactory = httpClientFactory ?? (() => HttpClient());

  static const String defaultDriveBaseUrl =
      'https://drive-pc.quark.cn/1/clouddrive';
  static const String defaultAccountBaseUrl = 'https://pan.quark.cn';
  static const String defaultUopBaseUrl = 'https://uop.quark.cn';
  static const String defaultReferer = 'https://pan.quark.cn/';
  static const String defaultOrigin = 'https://pan.quark.cn';
  static const String defaultUserAgent =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
      '(KHTML, like Gecko) quark-cloud-drive/2.5.20 Chrome/100.0.4896.160 '
      'Electron/18.3.5.4-b478491100 Safari/537.36 Channel/pckk_other_ch';
  static const String _qrBrowserUa =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/125.0.0.0 Safari/537.36';
  static const String _ossSdkUserAgent =
      'aliyun-sdk-js/6.6.1 Chrome 98.0.4758.80 on Windows 10 64-bit';

  CloudDriveCredentials credentials;
  final CredentialsUpdatedCallback? onCredentialsUpdated;
  final String driveBaseUrl;
  final String accountBaseUrl;

  /// 测试钩子：允许将上传返回的 OSS 地址重写到本地测试端口，生产环境为 null。
  final Uri Function(Uri original)? ossUrlRewriter;
  final bool allowOversizeUpload;
  final HttpClient Function() _httpClientFactory;
  HttpClient? _client;

  @override
  CloudDriveProvider get provider => CloudDriveProvider.quarkDrive;

  @override
  String get rootParentId => '0';

  CloudDriveCredentials get _credentials => credentials;
  set _credentials(CloudDriveCredentials value) => credentials = value;

  HttpClient get _http {
    _client ??= _httpClientFactory()
      ..connectionTimeout = const Duration(seconds: 20);
    return _client!;
  }

  String _requireCookie() {
    final c = _credentials.cookie.trim();
    if (c.isEmpty) {
      throw const CloudSyncException(
        '夸克网盘尚未填写 Cookie，请登录网页版夸克网盘后复制 Cookie 保存。',
        isAuthError: true,
      );
    }
    return c;
  }

  void _applyQuarkHeaders(HttpClientRequest req, {bool includeJsonType = false}) {
    req.headers.set(HttpHeaders.cookieHeader, _requireCookie());
    req.headers.set(HttpHeaders.userAgentHeader, defaultUserAgent);
    req.headers.set(HttpHeaders.refererHeader, defaultReferer);
    req.headers.set('Origin', defaultOrigin);
    if (includeJsonType) {
      req.headers.set(
        HttpHeaders.contentTypeHeader,
        'application/json; charset=UTF-8',
      );
    }
  }

  /// 自动吸收夸克服务端通过 Set-Cookie 刷新的 __puus 等会话字段，防止长时间同步后掉线。
  Future<void> _absorbSetCookies(HttpClientResponse resp) async {
    final setCookies = resp.headers[HttpHeaders.setCookieHeader];
    if (setCookies == null || setCookies.isEmpty) return;

    final map = <String, String>{};
    for (final part in _credentials.cookie.split(';')) {
      final idx = part.indexOf('=');
      if (idx > 0) {
        final k = part.substring(0, idx).trim();
        final v = part.substring(idx + 1).trim();
        if (k.isNotEmpty) map[k] = v;
      }
    }
    var changed = false;
    for (final raw in setCookies) {
      final firstSeg = raw.split(';').first.trim();
      final idx = firstSeg.indexOf('=');
      if (idx <= 0) continue;
      final k = firstSeg.substring(0, idx).trim();
      final v = firstSeg.substring(idx + 1).trim();
      if (k.isEmpty || v.isEmpty) continue;
      if (map[k] != v) {
        map[k] = v;
        changed = true;
      }
    }
    if (changed) {
      final merged = map.entries.map((e) => '${e.key}=${e.value}').join('; ');
      _credentials = _credentials.copyWith(cookie: merged);
      await onCredentialsUpdated?.call(_credentials);
    }
  }

  Uri _buildDriveUri(String path, [Map<String, String>? extraQuery]) {
    final base = Uri.parse('$driveBaseUrl$path');
    final params = <String, String>{
      'pr': 'ucpro',
      'fr': 'pc',
      'uc_param_str': '',
      ...?extraQuery,
    };
    return base.replace(queryParameters: params);
  }

  Future<Map<String, dynamic>> _requestDriveJson({
    required String method,
    required String path,
    Map<String, String>? query,
    Map<String, dynamic>? body,
    Duration timeout = const Duration(seconds: 30),
  }) async {
    final uri = _buildDriveUri(path, query);
    final HttpClientRequest req;
    if (method == 'POST') {
      req = await _http.postUrl(uri);
      _applyQuarkHeaders(req, includeJsonType: true);
      final encoded = utf8.encode(jsonEncode(body ?? const {}));
      req.headers.contentLength = encoded.length;
      req.add(encoded);
    } else {
      req = await _http.getUrl(uri);
      _applyQuarkHeaders(req);
    }

    final resp = await req.close().timeout(timeout);
    await _absorbSetCookies(resp);
    final text = await CloudHttpUtils.readResponseText(resp);
    final map = _tryDecodeJsonMap(text);

    if (resp.statusCode == HttpStatus.unauthorized ||
        resp.statusCode == HttpStatus.forbidden) {
      throw CloudSyncException(
        '夸克网盘 Cookie 已失效或无权限 (HTTP ${resp.statusCode})，请重新复制最新 Cookie。',
        isAuthError: true,
        statusCode: resp.statusCode,
      );
    }
    if (map == null) {
      throw CloudSyncException(
        '夸克网盘返回非预期响应 (HTTP ${resp.statusCode})',
        statusCode: resp.statusCode,
      );
    }
    final status = (map['status'] as num?)?.toInt() ?? resp.statusCode;
    final code = (map['code'] as num?)?.toInt() ?? 0;
    if (status >= 400 || (code != 0 && code != 200)) {
      final msg = '${map['message'] ?? map['msg'] ?? '请求失败'}';
      final isAuth =
          status == 401 ||
          code == 31001 ||
          msg.contains('登录') ||
          msg.contains('login');
      throw CloudSyncException(
        '夸克网盘接口报错 ($code)：${CloudHttpUtils.sanitizeError(msg, secrets: _credentials.sensitiveValues())}',
        isAuthError: isAuth,
        statusCode: status,
      );
    }
    return map;
  }

  @override
  Future<CloudDriveAccountInfo> verifyAccount() async {
    var displayName = '';
    try {
      final accUri = Uri.parse('$accountBaseUrl/account/info').replace(
        queryParameters: {'fr': 'pc', 'platform': 'pc'},
      );
      final req = await _http.getUrl(accUri);
      _applyQuarkHeaders(req);
      final resp = await req.close().timeout(const Duration(seconds: 20));
      await _absorbSetCookies(resp);
      final text = await CloudHttpUtils.readResponseText(resp);
      final map = _tryDecodeJsonMap(text);
      if (resp.statusCode == HttpStatus.ok && map != null) {
        final data = map['data'];
        if (data is Map) {
          displayName = '${data['nickname'] ?? ''}'.trim();
        }
      }
    } catch (_) {}

    final memberMap = await _requestDriveJson(
      method: 'GET',
      path: '/member',
      query: {
        'fetch_subscribe': 'true',
        '_ch': 'home',
        'fetch_identity': 'true',
      },
    );
    final data = memberMap['data'] is Map
        ? Map<String, dynamic>.from(memberMap['data'] as Map)
        : const <String, dynamic>{};
    final totalCap = (data['total_capacity'] as num?)?.toInt() ?? 0;
    final usedCap = (data['use_capacity'] as num?)?.toInt() ?? 0;
    if (displayName.isEmpty) {
      displayName = '${data['nickname'] ?? '夸克网盘'}'.trim();
    }
    if (displayName.isNotEmpty && displayName != _credentials.accountName) {
      _credentials = _credentials.copyWith(accountName: displayName);
      await onCredentialsUpdated?.call(_credentials);
    }

    return CloudDriveAccountInfo(
      provider: provider,
      displayName: displayName.isEmpty ? '夸克网盘' : displayName,
      usedBytes: usedCap,
      totalBytes: totalCap,
    );
  }

  @override
  Future<List<CloudDriveRemoteEntry>> listFolder(String folderId) async {
    final entries = <CloudDriveRemoteEntry>[];
    var page = 1;
    const pageSize = 100;

    while (true) {
      final res = await _requestDriveJson(
        method: 'GET',
        path: '/file/sort',
        query: {
          'pdir_fid': folderId,
          '_page': '$page',
          '_size': '$pageSize',
          '_fetch_total': '1',
          '_fetch_sub_dirs': '0',
          '_sort': 'file_type:asc,updated_at:desc',
        },
      );
      final data = res['data'] is Map
          ? Map<String, dynamic>.from(res['data'] as Map)
          : const <String, dynamic>{};
      final list = (data['list'] as List?) ?? const [];
      for (final raw in list.whereType<Map>()) {
        final item = Map<String, dynamic>.from(raw);
        final isDir = item['dir'] == true || item['file'] == false;
        final updatedMs = (item['updated_at'] as num?)?.toInt();
        entries.add(
          CloudDriveRemoteEntry(
            id: '${item['fid'] ?? ''}',
            name: '${item['file_name'] ?? ''}',
            isFolder: isDir,
            size: (item['size'] as num?)?.toInt() ?? 0,
            modifiedAt: updatedMs != null && updatedMs > 0
                ? DateTime.fromMillisecondsSinceEpoch(updatedMs, isUtc: true)
                : null,
            md5: '${item['md5'] ?? ''}',
            parentId: folderId,
          ),
        );
      }

      final metadata = res['metadata'] is Map
          ? Map<String, dynamic>.from(res['metadata'] as Map)
          : const <String, dynamic>{};
      final total = (metadata['_total'] as num?)?.toInt() ?? entries.length;
      if (list.length < pageSize || entries.length >= total) {
        break;
      }
      page++;
    }

    return entries;
  }

  static String _mergeSetCookieHeaders(
    String baseCookie,
    List<String>? setCookies,
  ) {
    final map = <String, String>{};
    for (final part in baseCookie.split(';')) {
      final idx = part.indexOf('=');
      if (idx > 0) {
        final k = part.substring(0, idx).trim();
        final v = part.substring(idx + 1).trim();
        if (k.isNotEmpty && v.isNotEmpty) map[k] = v;
      }
    }
    if (setCookies != null) {
      for (final raw in setCookies) {
        final firstSeg = raw.split(';').first.trim();
        final idx = firstSeg.indexOf('=');
        if (idx <= 0) continue;
        final k = firstSeg.substring(0, idx).trim();
        final v = firstSeg.substring(idx + 1).trim();
        if (k.isEmpty || v.isEmpty) continue;
        map[k] = v;
      }
    }
    return map.entries.map((e) => '${e.key}=${e.value}').join('; ');
  }

  /// 发起夸克官方 App 扫码登录，获取二维码链接与轮询 token。
  static Future<QuarkQrLoginSession> createQrCodeLogin({
    String uopBaseUrl = defaultUopBaseUrl,
    HttpClient Function()? httpClientFactory,
  }) async {
    final client = (httpClientFactory ?? (() => HttpClient()))()
      ..connectionTimeout = const Duration(seconds: 20);
    try {
      final cleanUop = uopBaseUrl.trim().replaceAll(RegExp(r'/+$'), '');
      final uri = Uri.parse(
        '$cleanUop/cas/ajax/getTokenForQrcodeLogin?client_id=532&v=1.2',
      );
      final req = await client.getUrl(uri);
      req.headers.set(HttpHeaders.userAgentHeader, _qrBrowserUa);
      req.headers.set(HttpHeaders.refererHeader, defaultReferer);
      final resp = await req.close().timeout(const Duration(seconds: 20));
      final text = await CloudHttpUtils.readResponseText(resp);
      final map = _tryDecodeJsonMap(text);
      if (resp.statusCode != HttpStatus.ok || map == null) {
        throw CloudSyncException(
          '获取夸克扫码二维码失败 (HTTP ${resp.statusCode})',
          isAuthError: true,
          statusCode: resp.statusCode,
        );
      }
      final data = map['data'] is Map
          ? Map<String, dynamic>.from(map['data'] as Map)
          : const <String, dynamic>{};
      final members = data['members'] is Map
          ? Map<String, dynamic>.from(data['members'] as Map)
          : const <String, dynamic>{};
      final token = '${members['token'] ?? ''}'.trim();
      if (token.isEmpty) {
        throw const CloudSyncException(
          '夸克网盘未返回有效的扫码登录 token。',
          isAuthError: true,
        );
      }
      final qrUrl =
          'https://su.quark.cn/4_eMHBJ?token=${Uri.encodeComponent(token)}'
          '&client_id=532&ssb=weblogin&uc_param_str='
          '&uc_biz_str=S%3Acustom%7CC%3Atitlebar_hover_2%7COPT%3AIMMERSIVE%401%7COPT%3ABACK_BTN_STYLE%400';
      return QuarkQrLoginSession(token: token, qrUrl: qrUrl);
    } finally {
      client.close(force: true);
    }
  }

  /// 轮询夸克扫码状态；确认登录后自动激活会话并提取完整 Cookie（含 `__puus`）。
  static Future<QuarkQrPollResult> pollQrCodeStatus({
    required String token,
    String uopBaseUrl = defaultUopBaseUrl,
    String accountBaseUrl = defaultAccountBaseUrl,
    String driveBaseUrl = defaultDriveBaseUrl,
    HttpClient Function()? httpClientFactory,
  }) async {
    final client = (httpClientFactory ?? (() => HttpClient()))()
      ..connectionTimeout = const Duration(seconds: 15);
    try {
      final cleanUop = uopBaseUrl.trim().replaceAll(RegExp(r'/+$'), '');
      final cleanAcc = accountBaseUrl.trim().replaceAll(RegExp(r'/+$'), '');
      final cleanDrive = driveBaseUrl.trim().replaceAll(RegExp(r'/+$'), '');

      final pollUri = Uri.parse(
        '$cleanUop/cas/ajax/getServiceTicketByQrcodeToken?client_id=532&v=1.2&token=${Uri.encodeComponent(token)}',
      );
      final pollReq = await client.getUrl(pollUri);
      pollReq.headers.set(HttpHeaders.userAgentHeader, _qrBrowserUa);
      pollReq.headers.set(HttpHeaders.refererHeader, defaultReferer);
      final pollResp = await pollReq.close().timeout(
        const Duration(seconds: 15),
      );
      final pollText = await CloudHttpUtils.readResponseText(pollResp);
      final pollMap = _tryDecodeJsonMap(pollText);
      if (pollMap == null) {
        return const QuarkQrPollResult(
          status: 'pending',
          message: '请使用手机「夸克 App」扫码并确认登录',
        );
      }
      final status = (pollMap['status'] as num?)?.toInt() ?? 0;
      if (status == 50004002) {
        return const QuarkQrPollResult(
          status: 'expired',
          message: '二维码已过期，请点击刷新重新生成。',
        );
      }
      if (status != 2000000) {
        return const QuarkQrPollResult(
          status: 'pending',
          message: '请使用手机「夸克 App」扫码并确认登录',
        );
      }

      final data = pollMap['data'] is Map
          ? Map<String, dynamic>.from(pollMap['data'] as Map)
          : const <String, dynamic>{};
      final members = data['members'] is Map
          ? Map<String, dynamic>.from(data['members'] as Map)
          : const <String, dynamic>{};
      final st = '${members['service_ticket'] ?? ''}'.trim();
      if (st.isEmpty) {
        throw const CloudSyncException(
          '夸克扫码已确认，但未返回 service_ticket。',
          isAuthError: true,
        );
      }

      var collectedCookie = _mergeSetCookieHeaders(
        '',
        pollResp.headers[HttpHeaders.setCookieHeader],
      );

      // 1) 激活 pan.quark.cn 会话并读取昵称
      final infoUri = Uri.parse(
        '$cleanAcc/account/info?st=${Uri.encodeComponent(st)}&lw=scan',
      );
      final infoReq = await client.getUrl(infoUri);
      infoReq.headers.set(HttpHeaders.userAgentHeader, _qrBrowserUa);
      infoReq.headers.set(HttpHeaders.refererHeader, defaultReferer);
      if (collectedCookie.isNotEmpty) {
        infoReq.headers.set(HttpHeaders.cookieHeader, collectedCookie);
      }
      final infoResp = await infoReq.close().timeout(
        const Duration(seconds: 15),
      );
      collectedCookie = _mergeSetCookieHeaders(
        collectedCookie,
        infoResp.headers[HttpHeaders.setCookieHeader],
      );
      final infoText = await CloudHttpUtils.readResponseText(infoResp);
      final infoMap = _tryDecodeJsonMap(infoText);
      var nickname = '';
      if (infoMap != null && infoMap['data'] is Map) {
        nickname = '${(infoMap['data'] as Map)['nickname'] ?? ''}'.trim();
      }

      // 2) 触发 drive-pc 业务域下发 __puus 等完整业务 Cookie
      final cfgUri = Uri.parse('$cleanDrive/config?pr=ucpro&fr=pc');
      final cfgReq = await client.getUrl(cfgUri);
      cfgReq.headers.set(HttpHeaders.userAgentHeader, defaultUserAgent);
      cfgReq.headers.set(HttpHeaders.refererHeader, defaultReferer);
      if (collectedCookie.isNotEmpty) {
        cfgReq.headers.set(HttpHeaders.cookieHeader, collectedCookie);
      }
      final cfgResp = await cfgReq.close().timeout(const Duration(seconds: 15));
      collectedCookie = _mergeSetCookieHeaders(
        collectedCookie,
        cfgResp.headers[HttpHeaders.setCookieHeader],
      );
      await CloudHttpUtils.readResponseText(cfgResp);

      if (collectedCookie.isEmpty) {
        throw const CloudSyncException(
          '已扫码但未能提取到夸克会话 Cookie，请重试或手动粘贴 Cookie。',
          isAuthError: true,
        );
      }
      return QuarkQrPollResult(
        status: 'confirmed',
        cookie: collectedCookie,
        nickname: nickname,
        message: nickname.isNotEmpty
            ? '扫码登录成功（$nickname）'
            : '夸克网盘扫码登录成功',
      );
    } finally {
      client.close(force: true);
    }
  }

  @override
  Future<CloudDriveRemoteEntry> ensureFolder(
    String parentId,
    String folderName,
  ) async {
    final segments = normalizeCloudFolderPath(
      folderName,
      fallback: '',
      preserveLeadingSlash: false,
    ).split('/').where((s) => s.isNotEmpty).toList();
    if (segments.isEmpty) {
      throw const CloudSyncException('夸克网盘目标文件夹名称不能为空。');
    }
    var curParentId = parentId;
    late CloudDriveRemoteEntry curEntry;
    for (final seg in segments) {
      curEntry = await _ensureSingleFolder(curParentId, seg);
      curParentId = curEntry.id;
    }
    return curEntry;
  }

  Future<CloudDriveRemoteEntry> _ensureSingleFolder(
    String parentId,
    String folderName,
  ) async {
    final existing = await listFolder(parentId);
    for (final e in existing) {
      if (e.isFolder && e.name == folderName) {
        return e;
      }
    }
    final res = await _requestDriveJson(
      method: 'POST',
      path: '/file',
      body: {
        'pdir_fid': parentId,
        'file_name': folderName,
        'dir_path': '',
        'dir_init_lock': false,
      },
    );
    final data = res['data'] is Map
        ? Map<String, dynamic>.from(res['data'] as Map)
        : const <String, dynamic>{};
    final fid = '${data['fid'] ?? ''}'.trim();
    if (fid.isEmpty) {
      throw CloudSyncException('夸克网盘创建目录「$folderName」失败：未返回 fid。');
    }
    return CloudDriveRemoteEntry(
      id: fid,
      name: folderName,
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
    final md5Hex = md5.convert(bytes).toString();
    final sha1Hex = sha1.convert(bytes).toString();
    return _uploadCore(
      parentId: parentId,
      fileName: fileName,
      totalBytes: bytes.length,
      mimeType: mimeType,
      md5Hex: md5Hex,
      sha1Hex: sha1Hex,
      existingFileId: existingFileId,
      chunkReader: (start, endExclusive) async =>
          Uint8List.fromList(bytes.sublist(start, endExclusive)),
      onProgress: onProgress,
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
    final totalBytes = await file.length();
    if (!allowOversizeUpload && totalBytes > kMaxAutoUploadPdfBytes) {
      throw CloudOversizeFileSkippedException(
        fileName: fileName,
        fileBytes: totalBytes,
      );
    }
    final md5Hex = (await md5.bind(file.openRead()).first).toString();
    final sha1Hex = (await sha1.bind(file.openRead()).first).toString();
    final raf = await file.open(mode: FileMode.read);
    try {
      return await _uploadCore(
        parentId: parentId,
        fileName: fileName,
        totalBytes: totalBytes,
        mimeType: mimeType,
        md5Hex: md5Hex,
        sha1Hex: sha1Hex,
        existingFileId: existingFileId,
        chunkReader: (start, endExclusive) async {
          await raf.setPosition(start);
          return raf.read(endExclusive - start);
        },
        onProgress: onProgress,
      );
    } finally {
      await raf.close();
    }
  }

  Future<CloudDriveRemoteEntry> _uploadCore({
    required String parentId,
    required String fileName,
    required int totalBytes,
    required String mimeType,
    required String md5Hex,
    required String sha1Hex,
    required Future<Uint8List> Function(int start, int endExclusive) chunkReader,
    String? existingFileId,
    void Function(int sent, int total)? onProgress,
  }) async {
    final hasOld = existingFileId != null && existingFileId.trim().isNotEmpty;
    final uploadName = hasOld
        ? '.pureread_tmp_${DateTime.now().millisecondsSinceEpoch}_$fileName'
        : fileName;
    final effectiveMime = mimeType.trim().isEmpty
        ? 'application/octet-stream'
        : mimeType.trim();
    final nowMs = DateTime.now().millisecondsSinceEpoch;

    // Step 1: 预上传 /file/upload/pre
    final preRes = await _requestDriveJson(
      method: 'POST',
      path: '/file/upload/pre',
      body: {
        'ccp_hash_update': true,
        'dir_name': '',
        'file_name': uploadName,
        'format_type': effectiveMime,
        'l_created_at': nowMs,
        'l_updated_at': nowMs,
        'pdir_fid': parentId,
        'size': totalBytes,
      },
    );
    final preData = preRes['data'] is Map
        ? Map<String, dynamic>.from(preRes['data'] as Map)
        : const <String, dynamic>{};
    final preMeta = preRes['metadata'] is Map
        ? Map<String, dynamic>.from(preRes['metadata'] as Map)
        : const <String, dynamic>{};

    var fid = '${preData['fid'] ?? ''}'.trim();
    final taskId = '${preData['task_id'] ?? ''}'.trim();
    final objKey = '${preData['obj_key'] ?? ''}'.trim();
    final uploadId = '${preData['upload_id'] ?? ''}'.trim();
    final authInfo = '${preData['auth_info'] ?? ''}'.trim();
    final bucket = '${preData['bucket'] ?? ''}'.trim();
    final rawUploadUrl = '${preData['upload_url'] ?? ''}'.trim();
    final callbackObj = preData['callback'];
    var finished = preData['finish'] == true;

    // Step 2: 秒传校验 /file/update/hash
    if (!finished && taskId.isNotEmpty) {
      final hashRes = await _requestDriveJson(
        method: 'POST',
        path: '/file/update/hash',
        body: {
          'md5': md5Hex,
          'sha1': sha1Hex,
          'task_id': taskId,
        },
      );
      final hashData = hashRes['data'] is Map
          ? Map<String, dynamic>.from(hashRes['data'] as Map)
          : const <String, dynamic>{};
      if (hashData['finish'] == true) {
        finished = true;
        final hFid = '${hashData['fid'] ?? ''}'.trim();
        if (hFid.isNotEmpty) fid = hFid;
      }
    }

    // Step 3..5: 未命中秒传 -> 分片上传至 OSS + CompleteMultipartUpload + finish
    if (!finished) {
      final partSize = ((preMeta['part_size'] as num?)?.toInt() ?? 4 * 1024 * 1024)
          .clamp(256 * 1024, 20 * 1024 * 1024);
      final cleanHost = rawUploadUrl
          .replaceFirst(RegExp(r'^https?://'), '')
          .replaceAll(RegExp(r'/$'), '');
      final ossBase = Uri.parse('https://$bucket.$cleanHost/$objKey');

      final etags = <String>[];
      final partCount = totalBytes == 0
          ? 1
          : ((totalBytes + partSize - 1) ~/ partSize);
      for (var partNo = 1; partNo <= partCount; partNo++) {
        final start = (partNo - 1) * partSize;
        final endExclusive = (start + partSize) < totalBytes
            ? (start + partSize)
            : totalBytes;
        final chunk = totalBytes == 0
            ? Uint8List(0)
            : await chunkReader(start, endExclusive);

        final gmt = CloudHttpUtils.formatHttpGmtDate(DateTime.now().toUtc());
        final authMeta =
            'PUT\n\n$effectiveMime\n$gmt\n'
            'x-oss-date:$gmt\n'
            'x-oss-user-agent:$_ossSdkUserAgent\n'
            '/$bucket/$objKey?partNumber=$partNo&uploadId=$uploadId';
        final authKey = await _fetchOssAuthKey(
          authInfo: authInfo,
          authMeta: authMeta,
          taskId: taskId,
        );

        final partUri = _rewriteOssUri(
          ossBase.replace(
            queryParameters: {'partNumber': '$partNo', 'uploadId': uploadId},
          ),
        );
        final putReq = await _http.putUrl(partUri);
        putReq.headers.set(HttpHeaders.authorizationHeader, authKey);
        putReq.headers.set(HttpHeaders.contentTypeHeader, effectiveMime);
        putReq.headers.set(HttpHeaders.refererHeader, defaultReferer);
        putReq.headers.set('x-oss-date', gmt);
        putReq.headers.set('x-oss-user-agent', _ossSdkUserAgent);
        putReq.headers.contentLength = chunk.length;
        putReq.add(chunk);
        final putResp = await putReq.close().timeout(
          const Duration(seconds: 120),
        );
        if (putResp.statusCode != HttpStatus.ok &&
            putResp.statusCode != HttpStatus.created) {
          final errText = await CloudHttpUtils.readResponseText(putResp);
          throw CloudSyncException(
            '上传《$fileName》到夸克存储分片 $partNo/$partCount 失败 (HTTP ${putResp.statusCode})：$errText',
            statusCode: putResp.statusCode,
          );
        }
        final etag = (putResp.headers.value(HttpHeaders.etagHeader) ?? '').trim();
        await putResp.drain<void>();
        etags.add(etag.isEmpty ? '"$partNo"' : etag);
        onProgress?.call(endExclusive, totalBytes);
      }

      // Step 4: OSS CompleteMultipartUpload + x-oss-callback
      final xmlParts = StringBuffer();
      for (var i = 0; i < etags.length; i++) {
        xmlParts.write(
          '<Part><PartNumber>${i + 1}</PartNumber><ETag>${etags[i]}</ETag></Part>',
        );
      }
      final xmlBody =
          '<?xml version="1.0" encoding="UTF-8"?>\n'
          '<CompleteMultipartUpload>$xmlParts</CompleteMultipartUpload>';
      final xmlBytes = utf8.encode(xmlBody);
      final contentMd5 = base64Encode(md5.convert(xmlBytes).bytes);
      final callbackB64 = base64Encode(
        utf8.encode(jsonEncode(callbackObj ?? const {})),
      );
      final commitGmt = CloudHttpUtils.formatHttpGmtDate(DateTime.now().toUtc());
      final commitAuthMeta =
          'POST\n$contentMd5\napplication/xml\n$commitGmt\n'
          'x-oss-callback:$callbackB64\n'
          'x-oss-date:$commitGmt\n'
          'x-oss-user-agent:$_ossSdkUserAgent\n'
          '/$bucket/$objKey?uploadId=$uploadId';
      final commitAuthKey = await _fetchOssAuthKey(
        authInfo: authInfo,
        authMeta: commitAuthMeta,
        taskId: taskId,
      );

      final commitUri = _rewriteOssUri(
        ossBase.replace(queryParameters: {'uploadId': uploadId}),
      );
      final commitReq = await _http.postUrl(commitUri);
      commitReq.headers.set(HttpHeaders.authorizationHeader, commitAuthKey);
      commitReq.headers.set('Content-MD5', contentMd5);
      commitReq.headers.set(HttpHeaders.contentTypeHeader, 'application/xml');
      commitReq.headers.set(HttpHeaders.refererHeader, defaultReferer);
      commitReq.headers.set('x-oss-callback', callbackB64);
      commitReq.headers.set('x-oss-date', commitGmt);
      commitReq.headers.set('x-oss-user-agent', _ossSdkUserAgent);
      commitReq.headers.contentLength = xmlBytes.length;
      commitReq.add(xmlBytes);
      final commitResp = await commitReq.close().timeout(
        const Duration(seconds: 60),
      );
      if (commitResp.statusCode != HttpStatus.ok &&
          commitResp.statusCode != HttpStatus.created) {
        final errText = await CloudHttpUtils.readResponseText(commitResp);
        throw CloudSyncException(
          '提交夸克网盘合并分片失败 (HTTP ${commitResp.statusCode})：$errText',
          statusCode: commitResp.statusCode,
        );
      }
      await commitResp.drain<void>();

      // Step 5: /file/upload/finish
      final finRes = await _requestDriveJson(
        method: 'POST',
        path: '/file/upload/finish',
        body: {
          'obj_key': objKey,
          'task_id': taskId,
        },
      );
      final finData = finRes['data'] is Map
          ? Map<String, dynamic>.from(finRes['data'] as Map)
          : const <String, dynamic>{};
      final finFid = '${finData['fid'] ?? ''}'.trim();
      if (finFid.isNotEmpty) fid = finFid;
    } else {
      onProgress?.call(totalBytes, totalBytes);
    }

    // 原子替换旧同名文件
    if (hasOld) {
      try {
        await deleteEntry(existingFileId.trim());
      } catch (_) {}
      if (fid.isNotEmpty) {
        await _requestDriveJson(
          method: 'POST',
          path: '/file/rename',
          body: {'fid': fid, 'file_name': fileName},
        );
      }
    }

    return CloudDriveRemoteEntry(
      id: fid,
      name: fileName,
      isFolder: false,
      size: totalBytes,
      modifiedAt: DateTime.now().toUtc(),
      md5: md5Hex,
      parentId: parentId,
    );
  }

  Future<String> _fetchOssAuthKey({
    required String authInfo,
    required String authMeta,
    required String taskId,
  }) async {
    final res = await _requestDriveJson(
      method: 'POST',
      path: '/file/upload/auth',
      body: {
        'auth_info': authInfo,
        'auth_meta': authMeta,
        'task_id': taskId,
      },
    );
    final data = res['data'] is Map
        ? Map<String, dynamic>.from(res['data'] as Map)
        : const <String, dynamic>{};
    final authKey = '${data['auth_key'] ?? ''}'.trim();
    if (authKey.isEmpty) {
      throw const CloudSyncException('夸克网盘未返回有效的 OSS 上传授权签名。');
    }
    return authKey;
  }

  Uri _rewriteOssUri(Uri original) =>
      ossUrlRewriter != null ? ossUrlRewriter!(original) : original;

  Future<String> _getDownloadUrl(String fileId) async {
    final res = await _requestDriveJson(
      method: 'POST',
      path: '/file/download',
      body: {
        'fids': [fileId],
      },
    );
    final data = res['data'];
    if (data is List && data.isNotEmpty && data.first is Map) {
      final url = '${(data.first as Map)['download_url'] ?? ''}'.trim();
      if (url.isNotEmpty) return url;
    }
    throw const CloudSyncException('夸克网盘未返回有效的下载链接。');
  }

  @override
  Future<Uint8List> downloadBytes(String fileId) async {
    final url = await _getDownloadUrl(fileId);
    final req = await _http.getUrl(Uri.parse(url));
    _applyQuarkHeaders(req);
    final resp = await req.close().timeout(const Duration(seconds: 60));
    if (resp.statusCode != HttpStatus.ok) {
      final text = await CloudHttpUtils.readResponseText(resp);
      throw CloudSyncException(
        '从夸克网盘下载数据失败 (HTTP ${resp.statusCode})：$text',
        statusCode: resp.statusCode,
      );
    }
    return CloudHttpUtils.readResponseBytes(resp);
  }

  @override
  Future<void> downloadToFile(
    String fileId,
    File destination, {
    void Function(int received, int total)? onProgress,
  }) async {
    final url = await _getDownloadUrl(fileId);
    final req = await _http.getUrl(Uri.parse(url));
    _applyQuarkHeaders(req);
    final resp = await req.close().timeout(const Duration(seconds: 120));
    if (resp.statusCode != HttpStatus.ok) {
      final text = await CloudHttpUtils.readResponseText(resp);
      throw CloudSyncException(
        '从夸克网盘下载文件失败 (HTTP ${resp.statusCode})：$text',
        statusCode: resp.statusCode,
      );
    }
    await CloudHttpUtils.streamResponseToFile(
      resp,
      destination,
      onProgress: onProgress,
    );
  }

  @override
  Future<void> deleteEntry(String fileId) async {
    await _requestDriveJson(
      method: 'POST',
      path: '/file/delete',
      body: {
        'action_type': 2,
        'filelist': [fileId],
        'exclude_fids': const <String>[],
      },
    );
  }

  static Map<String, dynamic>? _tryDecodeJsonMap(String text) {
    try {
      final d = jsonDecode(text);
      return d is Map ? Map<String, dynamic>.from(d) : null;
    } catch (_) {
      return null;
    }
  }

  @override
  void close() {
    _client?.close(force: true);
    _client = null;
  }
}
