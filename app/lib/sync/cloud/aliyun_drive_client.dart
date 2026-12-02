import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import 'cloud_drive_models.dart';
import 'cloud_drive_provider.dart';

/// 阿里云盘官方 OpenAPI 扫码登录会话。
class AliyunQrLoginSession {
  const AliyunQrLoginSession({required this.sid, required this.qrCodeUrl});

  final String sid;
  final String qrCodeUrl;
}

/// 阿里云盘扫码轮询结果。
class AliyunQrPollResult {
  const AliyunQrPollResult({required this.status, this.authCode = ''});

  /// `WaitLogin` | `ScanSuccess` | `LoginSuccess` | `QRCodeExpired`
  final String status;
  final String authCode;
}

/// 阿里云盘官方 OpenAPI 客户端（`https://openapi.alipan.com`）：
/// - 支持 OAuth 2.0 网页授权、官方 App 扫码授权、Refresh Token 刷新（兼容自定义令牌刷新地址）与 Access Token 直连；
/// - 自动获取 `resource_drive_id`（资源库）或 `backup_drive_id`（备份盘），自动建立 `pureread` 目录；
/// - 采用官方 `openFile/create` + SHA-1 秒传 + 10MB 分片 PUT + `openFile/complete`，
///   并在覆盖更新时使用「先传临时名 → 成功后旧文件移入回收站 → 改回正式名」原子策略防止云端文件损坏；
/// - 下载通过 `openFile/getDownloadUrl` 获取临时直链并流式原子写盘。
class AliyunDriveClient implements CloudDriveClient {
  AliyunDriveClient({
    required this.credentials,
    this.onCredentialsUpdated,
    this.apiBaseUrl = defaultApiBaseUrl,
    this.allowOversizeUpload = false,
    HttpClient Function()? httpClientFactory,
  }) : _httpClientFactory = httpClientFactory ?? (() => HttpClient());

  static const String defaultApiBaseUrl = 'https://openapi.alipan.com';
  static const String defaultAuthorizeEndpoint =
      'https://openapi.alipan.com/oauth/authorize';
  static const String defaultTokenEndpoint =
      'https://openapi.alipan.com/oauth/access_token';
  static const String defaultScope = 'user:base,file:all:read,file:all:write';
  static const int _partSizeBytes = 10 * 1024 * 1024; // 10 MB

  CloudDriveCredentials credentials;
  final CredentialsUpdatedCallback? onCredentialsUpdated;
  final String apiBaseUrl;
  final bool allowOversizeUpload;
  final HttpClient Function() _httpClientFactory;
  HttpClient? _client;
  String _resolvedDriveId = '';

  @override
  CloudDriveProvider get provider => CloudDriveProvider.aliyunDrive;

  @override
  String get rootParentId => 'root';

  CloudDriveCredentials get _credentials => credentials;
  set _credentials(CloudDriveCredentials value) => credentials = value;

  HttpClient get _http {
    _client ??= _httpClientFactory()
      ..connectionTimeout = const Duration(seconds: 20);
    return _client!;
  }

  /// 生成阿里云盘官方 OAuth 2.0 网页授权链接。
  static Uri buildAuthorizeUrl({
    required String clientId,
    required String redirectUri,
    required String state,
    String scope = defaultScope,
  }) {
    return Uri.parse(defaultAuthorizeEndpoint).replace(
      queryParameters: {
        'client_id': clientId.trim(),
        'redirect_uri': redirectUri,
        'scope': scope,
        'response_type': 'code',
        'state': state,
      },
    );
  }

  /// 请求生成阿里云盘 App 扫码登录二维码。
  static Future<AliyunQrLoginSession> createQrCodeLogin({
    required String clientId,
    required String clientSecret,
    String apiBaseUrl = defaultApiBaseUrl,
    HttpClient Function()? httpClientFactory,
  }) async {
    final client = (httpClientFactory ?? (() => HttpClient()))()
      ..connectionTimeout = const Duration(seconds: 20);
    try {
      final uri = Uri.parse('$apiBaseUrl/oauth/authorize/qrcode');
      final body = utf8.encode(
        jsonEncode({
          'client_id': clientId.trim(),
          'client_secret': clientSecret.trim(),
          'scopes': ['user:base', 'file:all:read', 'file:all:write'],
          'width': 320,
          'height': 320,
        }),
      );
      final req = await client.postUrl(uri);
      req.headers.set(
        HttpHeaders.contentTypeHeader,
        'application/json; charset=UTF-8',
      );
      req.headers.contentLength = body.length;
      req.add(body);
      final resp = await req.close().timeout(const Duration(seconds: 25));
      final text = await CloudHttpUtils.readResponseText(resp);
      final map = _tryDecodeJsonMap(text);
      if (resp.statusCode != HttpStatus.ok || map == null) {
        throw CloudSyncException(
          '获取阿里云盘扫码二维码失败 (HTTP ${resp.statusCode})：${map?['message'] ?? text}',
          isAuthError: true,
          statusCode: resp.statusCode,
        );
      }
      final sid = '${map['sid'] ?? ''}'.trim();
      final qrUrl = '${map['qrCodeUrl'] ?? ''}'.trim();
      if (sid.isEmpty || qrUrl.isEmpty) {
        throw const CloudSyncException('阿里云盘未返回有效的扫码会话信息。', isAuthError: true);
      }
      return AliyunQrLoginSession(sid: sid, qrCodeUrl: qrUrl);
    } finally {
      client.close(force: true);
    }
  }

  /// 轮询阿里云盘扫码授权状态。
  static Future<AliyunQrPollResult> pollQrCodeStatus({
    required String sid,
    String apiBaseUrl = defaultApiBaseUrl,
    HttpClient Function()? httpClientFactory,
  }) async {
    final client = (httpClientFactory ?? (() => HttpClient()))()
      ..connectionTimeout = const Duration(seconds: 15);
    try {
      final uri = Uri.parse(
        '$apiBaseUrl/oauth/qrcode/${Uri.encodeComponent(sid)}/status',
      );
      final req = await client.getUrl(uri);
      final resp = await req.close().timeout(const Duration(seconds: 15));
      final text = await CloudHttpUtils.readResponseText(resp);
      final map = _tryDecodeJsonMap(text);
      if (resp.statusCode != HttpStatus.ok || map == null) {
        throw CloudSyncException(
          '查询扫码状态失败 (HTTP ${resp.statusCode})',
          statusCode: resp.statusCode,
        );
      }
      return AliyunQrPollResult(
        status: '${map['status'] ?? 'WaitLogin'}',
        authCode: '${map['authCode'] ?? ''}'.trim(),
      );
    } finally {
      client.close(force: true);
    }
  }

  /// 使用 OAuth authorization code 兑换阿里云盘 Access Token + Refresh Token。
  static Future<CloudDriveCredentials> exchangeAuthorizationCode({
    required String clientId,
    required String clientSecret,
    required String code,
    AliyunDriveScope scope = AliyunDriveScope.resource,
    String oauthTokenUrl = '',
    HttpClient Function()? httpClientFactory,
  }) async {
    final endpoint = oauthTokenUrl.trim().isNotEmpty
        ? oauthTokenUrl.trim()
        : defaultTokenEndpoint;
    final client = (httpClientFactory ?? (() => HttpClient()))()
      ..connectionTimeout = const Duration(seconds: 20);
    try {
      final body = utf8.encode(
        jsonEncode({
          'client_id': clientId.trim(),
          'client_secret': clientSecret.trim(),
          'grant_type': 'authorization_code',
          'code': code.trim(),
        }),
      );
      final req = await client.postUrl(Uri.parse(endpoint));
      req.headers.set(
        HttpHeaders.contentTypeHeader,
        'application/json; charset=UTF-8',
      );
      req.headers.contentLength = body.length;
      req.add(body);
      final resp = await req.close().timeout(const Duration(seconds: 25));
      final text = await CloudHttpUtils.readResponseText(resp);
      final map = _tryDecodeJsonMap(text);
      if (resp.statusCode != HttpStatus.ok || map == null) {
        throw CloudSyncException(
          '阿里云盘授权兑换令牌失败 (HTTP ${resp.statusCode})：${map?['message'] ?? text}',
          isAuthError: true,
          statusCode: resp.statusCode,
        );
      }
      final accessToken = '${map['access_token'] ?? ''}'.trim();
      final refreshToken = '${map['refresh_token'] ?? ''}'.trim();
      final expiresIn = (map['expires_in'] as num?)?.toInt() ?? 7200;
      if (accessToken.isEmpty) {
        throw const CloudSyncException('阿里云盘未返回有效的 Access Token。', isAuthError: true);
      }
      return CloudDriveCredentials(
        provider: CloudDriveProvider.aliyunDrive,
        clientId: clientId.trim(),
        clientSecret: clientSecret.trim(),
        refreshToken: refreshToken,
        accessToken: accessToken,
        accessTokenExpiresAt: DateTime.now().toUtc().add(
          Duration(seconds: expiresIn),
        ),
        aliyunScope: scope,
        oauthTokenUrl: oauthTokenUrl.trim(),
      );
    } finally {
      client.close(force: true);
    }
  }

  Future<String> _ensureAccessToken({bool forceRefresh = false}) async {
    if (!forceRefresh && _credentials.isAccessTokenFresh) {
      return _credentials.accessToken.trim();
    }
    if (_credentials.refreshToken.trim().isEmpty) {
      if (!forceRefresh && _credentials.accessToken.trim().isNotEmpty) {
        return _credentials.accessToken.trim();
      }
      throw const CloudSyncException(
        '阿里云盘尚未授权或令牌已过期，请重新授权或填写 Refresh Token。',
        isAuthError: true,
      );
    }
    final customUrl = _credentials.oauthTokenUrl.trim();
    final endpoint = customUrl.isNotEmpty
        ? customUrl
        : '$apiBaseUrl/oauth/access_token';
    if (customUrl.isEmpty &&
        (_credentials.clientId.trim().isEmpty ||
            _credentials.clientSecret.trim().isEmpty)) {
      throw const CloudSyncException(
        '刷新阿里云盘令牌需要填写 Client ID 与 Client Secret，或配置自定义 OAuth 令牌接口。',
        isAuthError: true,
      );
    }

    final payload = <String, dynamic>{
      'grant_type': 'refresh_token',
      'refresh_token': _credentials.refreshToken.trim(),
      if (_credentials.clientId.trim().isNotEmpty)
        'client_id': _credentials.clientId.trim(),
      if (_credentials.clientSecret.trim().isNotEmpty)
        'client_secret': _credentials.clientSecret.trim(),
    };
    final body = utf8.encode(jsonEncode(payload));
    final req = await _http.postUrl(Uri.parse(endpoint));
    req.headers.set(
      HttpHeaders.contentTypeHeader,
      'application/json; charset=UTF-8',
    );
    req.headers.contentLength = body.length;
    req.add(body);
    final resp = await req.close().timeout(const Duration(seconds: 25));
    final text = await CloudHttpUtils.readResponseText(resp);
    final map = _tryDecodeJsonMap(text);
    if (resp.statusCode != HttpStatus.ok || map == null) {
      throw CloudSyncException(
        '阿里云盘令牌刷新失败 (HTTP ${resp.statusCode})：${map?['message'] ?? map?['error'] ?? text}',
        isAuthError: true,
        statusCode: resp.statusCode,
      );
    }
    final nextAccess = '${map['access_token'] ?? ''}'.trim();
    final nextRefresh = '${map['refresh_token'] ?? ''}'.trim();
    final expiresIn = (map['expires_in'] as num?)?.toInt() ?? 7200;
    if (nextAccess.isEmpty) {
      throw const CloudSyncException('阿里云盘未返回有效的 Access Token。', isAuthError: true);
    }
    _credentials = _credentials.copyWith(
      accessToken: nextAccess,
      refreshToken: nextRefresh.isNotEmpty
          ? nextRefresh
          : _credentials.refreshToken,
      accessTokenExpiresAt: DateTime.now().toUtc().add(
        Duration(seconds: expiresIn),
      ),
    );
    await onCredentialsUpdated?.call(_credentials);
    return nextAccess;
  }

  Future<Map<String, dynamic>> _postJson(
    String path,
    Map<String, dynamic> payload, {
    Duration timeout = const Duration(seconds: 30),
  }) async {
    Future<({int statusCode, String text})> sendOnce(String token) async {
      final body = utf8.encode(jsonEncode(payload));
      final req = await _http.postUrl(Uri.parse('$apiBaseUrl$path'));
      req.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
      req.headers.set(
        HttpHeaders.contentTypeHeader,
        'application/json; charset=UTF-8',
      );
      req.headers.contentLength = body.length;
      req.add(body);
      final resp = await req.close().timeout(timeout);
      final text = await CloudHttpUtils.readResponseText(resp);
      return (statusCode: resp.statusCode, text: text);
    }

    var token = await _ensureAccessToken();
    var res = await sendOnce(token);
    if (res.statusCode == HttpStatus.unauthorized &&
        _credentials.refreshToken.trim().isNotEmpty) {
      token = await _ensureAccessToken(forceRefresh: true);
      res = await sendOnce(token);
    }
    final map = _tryDecodeJsonMap(res.text);
    if (res.statusCode != HttpStatus.ok && res.statusCode != HttpStatus.created) {
      final code = '${map?['code'] ?? ''}';
      final msg = '${map?['message'] ?? res.text}';
      final clean = CloudHttpUtils.sanitizeError(
        msg,
        secrets: _credentials.sensitiveValues(),
      );
      throw CloudSyncException(
        '阿里云盘接口异常 (HTTP ${res.statusCode}${code.isNotEmpty ? ' $code' : ''})：$clean',
        isAuthError:
            res.statusCode == HttpStatus.unauthorized ||
            code == 'AccessTokenInvalid' ||
            code == 'AccessTokenExpired',
        statusCode: res.statusCode,
      );
    }
    return map ?? <String, dynamic>{};
  }

  Future<String> _ensureDriveId() async {
    if (_resolvedDriveId.isNotEmpty) return _resolvedDriveId;
    if (_credentials.driveId.trim().isNotEmpty) {
      _resolvedDriveId = _credentials.driveId.trim();
      return _resolvedDriveId;
    }
    final info = await verifyAccount();
    return info.driveId;
  }

  @override
  Future<CloudDriveAccountInfo> verifyAccount() async {
    final driveMap = await _postJson('/adrive/v1.0/user/getDriveInfo', const {});
    final resourceId = '${driveMap['resource_drive_id'] ?? ''}'.trim();
    final backupId = '${driveMap['backup_drive_id'] ?? ''}'.trim();
    final defaultId = '${driveMap['default_drive_id'] ?? ''}'.trim();

    final selectedDriveId = switch (_credentials.aliyunScope) {
      AliyunDriveScope.resource =>
        resourceId.isNotEmpty
            ? resourceId
            : (defaultId.isNotEmpty ? defaultId : backupId),
      AliyunDriveScope.backup =>
        backupId.isNotEmpty
            ? backupId
            : (defaultId.isNotEmpty ? defaultId : resourceId),
    };
    if (selectedDriveId.isEmpty) {
      throw const CloudSyncException('无法从阿里云盘获取有效的网盘空间 ID（drive_id）。');
    }
    _resolvedDriveId = selectedDriveId;

    var usedBytes = 0;
    var totalBytes = 0;
    try {
      final spaceMap = await _postJson('/adrive/v1.0/user/getSpaceInfo', const {});
      final info = spaceMap['personal_space_info'] is Map
          ? Map<String, dynamic>.from(spaceMap['personal_space_info'] as Map)
          : spaceMap;
      usedBytes = (info['used_size'] as num?)?.toInt() ?? 0;
      totalBytes = (info['total_size'] as num?)?.toInt() ?? 0;
    } catch (_) {
      // 空间查询为增强信息，失败不阻断连接
    }

    final displayName =
        '${driveMap['name'] ?? driveMap['nick_name'] ?? driveMap['user_name'] ?? '阿里云盘'}'
            .trim();
    final userId = '${driveMap['user_id'] ?? ''}'.trim();
    if (_credentials.driveId != selectedDriveId ||
        (displayName.isNotEmpty && _credentials.accountName != displayName)) {
      _credentials = _credentials.copyWith(
        driveId: selectedDriveId,
        accountName: displayName.isNotEmpty
            ? displayName
            : _credentials.accountName,
      );
      await onCredentialsUpdated?.call(_credentials);
    }

    return CloudDriveAccountInfo(
      provider: provider,
      displayName: displayName.isEmpty ? '阿里云盘' : displayName,
      accountId: userId,
      usedBytes: usedBytes,
      totalBytes: totalBytes,
      driveId: selectedDriveId,
    );
  }

  @override
  Future<List<CloudDriveRemoteEntry>> listFolder(String folderId) async {
    final driveId = await _ensureDriveId();
    final entries = <CloudDriveRemoteEntry>[];
    var marker = '';

    do {
      final map = await _postJson('/adrive/v1.0/openFile/list', {
        'drive_id': driveId,
        'parent_file_id': folderId,
        'limit': 100,
        if (marker.isNotEmpty) 'marker': marker,
        'order_by': 'updated_at',
        'order_direction': 'DESC',
      });
      final items = (map['items'] as List?) ?? const [];
      for (final raw in items.whereType<Map>()) {
        final item = Map<String, dynamic>.from(raw);
        entries.add(
          CloudDriveRemoteEntry(
            id: '${item['file_id'] ?? ''}',
            name: '${item['name'] ?? ''}',
            isFolder: '${item['type'] ?? ''}' == 'folder',
            size: (item['size'] as num?)?.toInt() ?? 0,
            modifiedAt: DateTime.tryParse('${item['updated_at'] ?? ''}'),
            md5: '${item['content_hash'] ?? ''}',
            parentId: folderId,
          ),
        );
      }
      marker = '${map['next_marker'] ?? ''}'.trim();
    } while (marker.isNotEmpty);

    return entries;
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
      throw const CloudSyncException('阿里云盘目标文件夹名称不能为空。');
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
    final driveId = await _ensureDriveId();
    final created = await _postJson('/adrive/v1.0/openFile/create', {
      'drive_id': driveId,
      'parent_file_id': parentId,
      'name': folderName,
      'type': 'folder',
      'check_name_mode': 'refuse',
    });
    return CloudDriveRemoteEntry(
      id: '${created['file_id'] ?? ''}',
      name: '${created['file_name'] ?? created['name'] ?? folderName}',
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
    final hashHex = sha1.convert(bytes).toString().toUpperCase();
    return _uploadCore(
      parentId: parentId,
      fileName: fileName,
      totalBytes: bytes.length,
      sha1Hex: hashHex,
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
    final hashHex = (await sha1.bind(file.openRead()).first)
        .toString()
        .toUpperCase();
    final raf = await file.open(mode: FileMode.read);
    try {
      return await _uploadCore(
        parentId: parentId,
        fileName: fileName,
        totalBytes: totalBytes,
        sha1Hex: hashHex,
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
    required String sha1Hex,
    required Future<Uint8List> Function(int start, int endExclusive) chunkReader,
    String? existingFileId,
    void Function(int sent, int total)? onProgress,
  }) async {
    final driveId = await _ensureDriveId();
    final hasOld = existingFileId != null && existingFileId.trim().isNotEmpty;
    final uploadName = hasOld
        ? '.pureread_tmp_${DateTime.now().millisecondsSinceEpoch}_$fileName'
        : fileName;

    final partCount = totalBytes == 0
        ? 1
        : ((totalBytes + _partSizeBytes - 1) ~/ _partSizeBytes);
    final partInfoList = [
      for (var i = 1; i <= partCount; i++) {'part_number': i},
    ];

    final createResp = await _postJson('/adrive/v1.0/openFile/create', {
      'drive_id': driveId,
      'parent_file_id': parentId,
      'name': uploadName,
      'type': 'file',
      'check_name_mode': 'auto_rename',
      'size': totalBytes,
      'part_info_list': partInfoList,
      if (sha1Hex.isNotEmpty && totalBytes > 0) 'content_hash': sha1Hex,
      if (sha1Hex.isNotEmpty && totalBytes > 0) 'content_hash_name': 'sha1',
    });

    final fileId = '${createResp['file_id'] ?? ''}'.trim();
    final uploadId = '${createResp['upload_id'] ?? ''}'.trim();
    final rapidUpload = createResp['rapid_upload'] == true;
    if (fileId.isEmpty) {
      throw CloudSyncException('阿里云盘创建上传任务《$fileName》失败：缺少 file_id。');
    }

    if (!rapidUpload) {
      final serverParts = (createResp['part_info_list'] as List?) ?? const [];
      var sent = 0;
      for (var i = 0; i < partCount; i++) {
        final start = i * _partSizeBytes;
        final endExclusive = (start + _partSizeBytes) < totalBytes
            ? (start + _partSizeBytes)
            : totalBytes;
        final partUrl = (i < serverParts.length && serverParts[i] is Map)
            ? '${(serverParts[i] as Map)['upload_url'] ?? ''}'.trim()
            : '';
        if (partUrl.isEmpty) {
          throw CloudSyncException('阿里云盘未返回第 ${i + 1} 分片的上传地址。');
        }
        final chunk = totalBytes == 0
            ? Uint8List(0)
            : await chunkReader(start, endExclusive);
        final putReq = await _http.putUrl(Uri.parse(partUrl));
        putReq.headers.contentLength = chunk.length;
        putReq.add(chunk);
        final putResp = await putReq.close().timeout(
          const Duration(seconds: 120),
        );
        if (putResp.statusCode != HttpStatus.ok &&
            putResp.statusCode != HttpStatus.created) {
          final errText = await CloudHttpUtils.readResponseText(putResp);
          throw CloudSyncException(
            '上传《$fileName》分片 ${i + 1}/$partCount 失败 (HTTP ${putResp.statusCode})：$errText',
            statusCode: putResp.statusCode,
          );
        }
        await putResp.drain<void>();
        sent = endExclusive;
        onProgress?.call(sent, totalBytes);
      }

      await _postJson('/adrive/v1.0/openFile/complete', {
        'drive_id': driveId,
        'file_id': fileId,
        'upload_id': uploadId,
      });
    } else {
      onProgress?.call(totalBytes, totalBytes);
    }

    // 原子覆盖：新文件完整落盘后，将旧文件安全移入回收站，再将临时名改为正式文件名
    if (hasOld) {
      try {
        await deleteEntry(existingFileId.trim());
      } catch (_) {}
      await _postJson('/adrive/v1.0/openFile/update', {
        'drive_id': driveId,
        'file_id': fileId,
        'name': fileName,
        'check_name_mode': 'auto_rename',
      });
    }

    return CloudDriveRemoteEntry(
      id: fileId,
      name: fileName,
      isFolder: false,
      size: totalBytes,
      modifiedAt: DateTime.now().toUtc(),
      parentId: parentId,
    );
  }

  Future<String> _getDownloadUrl(String fileId) async {
    final driveId = await _ensureDriveId();
    final map = await _postJson('/adrive/v1.0/openFile/getDownloadUrl', {
      'drive_id': driveId,
      'file_id': fileId,
      'expire_sec': 3600,
    });
    final url = '${map['url'] ?? ''}'.trim();
    if (url.isEmpty) {
      throw const CloudSyncException('阿里云盘未返回有效的下载直链。');
    }
    return url;
  }

  @override
  Future<Uint8List> downloadBytes(String fileId) async {
    final url = await _getDownloadUrl(fileId);
    final req = await _http.getUrl(Uri.parse(url));
    final resp = await req.close().timeout(const Duration(seconds: 60));
    if (resp.statusCode != HttpStatus.ok) {
      final text = await CloudHttpUtils.readResponseText(resp);
      throw CloudSyncException(
        '从阿里云盘下载数据失败 (HTTP ${resp.statusCode})：$text',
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
    final resp = await req.close().timeout(const Duration(seconds: 120));
    if (resp.statusCode != HttpStatus.ok) {
      final text = await CloudHttpUtils.readResponseText(resp);
      throw CloudSyncException(
        '从阿里云盘下载文件失败 (HTTP ${resp.statusCode})：$text',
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
    final driveId = await _ensureDriveId();
    await _postJson('/adrive/v1.0/openFile/recyclebin/trash', {
      'drive_id': driveId,
      'file_id': fileId,
    });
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
