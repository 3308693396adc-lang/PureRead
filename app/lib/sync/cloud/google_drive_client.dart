import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'cloud_drive_models.dart';
import 'cloud_drive_provider.dart';

/// Google Drive REST API v3 官方协议客户端：
/// - 支持 OAuth 2.0 PKCE 授权码兑换与 Refresh Token 自动续期；
/// - 自动在根目录下定位或创建 `pureread` 同步文件夹与子目录；
/// - 采用官方 Resumable Upload 分片上传（`POST` 新建 / `PATCH` 原地更新，支持大 PDF 与 308 续传）；
/// - 支持 `alt=media` 流式下载与安全删除。
class GoogleDriveClient implements CloudDriveClient {
  GoogleDriveClient({
    required this.credentials,
    this.onCredentialsUpdated,
    this.apiBaseUrl = defaultApiBaseUrl,
    this.uploadBaseUrl = defaultUploadBaseUrl,
    this.tokenEndpoint = defaultTokenEndpoint,
    this.allowOversizeUpload = false,
    HttpClient Function()? httpClientFactory,
  }) : _httpClientFactory = httpClientFactory ?? (() => HttpClient());

  static const String defaultApiBaseUrl = 'https://www.googleapis.com/drive/v3';
  static const String defaultUploadBaseUrl =
      'https://www.googleapis.com/upload/drive/v3';
  static const String defaultTokenEndpoint =
      'https://oauth2.googleapis.com/token';
  static const String defaultAuthEndpoint =
      'https://accounts.google.com/o/oauth2/v2/auth';
  static const String defaultScope = 'https://www.googleapis.com/auth/drive';
  static const int _uploadChunkBytes = 4 * 1024 * 1024; // 4 MB (256KB 整数倍)

  CloudDriveCredentials credentials;
  final CredentialsUpdatedCallback? onCredentialsUpdated;
  final String apiBaseUrl;
  final String uploadBaseUrl;
  final String tokenEndpoint;
  final bool allowOversizeUpload;
  final HttpClient Function() _httpClientFactory;
  HttpClient? _client;

  @override
  CloudDriveProvider get provider => CloudDriveProvider.googleDrive;

  @override
  String get rootParentId => 'root';

  CloudDriveCredentials get _credentials => credentials;
  set _credentials(CloudDriveCredentials value) => credentials = value;

  HttpClient get _http {
    _client ??= _httpClientFactory()
      ..connectionTimeout = const Duration(seconds: 20);
    return _client!;
  }

  /// 生成 Google OAuth 2.0 PKCE 浏览器授权 URL。
  static Uri buildAuthorizeUrl({
    required String clientId,
    required String redirectUri,
    required String codeChallenge,
    required String state,
    String scope = defaultScope,
  }) {
    return Uri.parse(defaultAuthEndpoint).replace(
      queryParameters: {
        'client_id': clientId.trim(),
        'redirect_uri': redirectUri,
        'response_type': 'code',
        'scope': scope,
        'access_type': 'offline',
        'prompt': 'consent',
        'code_challenge': codeChallenge,
        'code_challenge_method': 'S256',
        'state': state,
      },
    );
  }

  /// 使用浏览器回调拿到的 authorization code 换取 access_token + refresh_token。
  static Future<CloudDriveCredentials> exchangeAuthorizationCode({
    required String clientId,
    String clientSecret = '',
    required String code,
    required String redirectUri,
    required String codeVerifier,
    String tokenEndpoint = defaultTokenEndpoint,
    HttpClient Function()? httpClientFactory,
  }) async {
    final client = (httpClientFactory ?? (() => HttpClient()))()
      ..connectionTimeout = const Duration(seconds: 20);
    try {
      final form = <String, String>{
        'client_id': clientId.trim(),
        'code': code.trim(),
        'code_verifier': codeVerifier,
        'redirect_uri': redirectUri,
        'grant_type': 'authorization_code',
        if (clientSecret.trim().isNotEmpty) 'client_secret': clientSecret.trim(),
      };
      final body = Uri(queryParameters: form).query;
      final req = await client.postUrl(Uri.parse(tokenEndpoint));
      req.headers.set(
        HttpHeaders.contentTypeHeader,
        'application/x-www-form-urlencoded',
      );
      req.write(body);
      final resp = await req.close().timeout(const Duration(seconds: 25));
      final text = await CloudHttpUtils.readResponseText(resp);
      final decoded = _tryDecodeJsonMap(text);
      if (resp.statusCode != HttpStatus.ok || decoded == null) {
        final desc =
            '${decoded?['error_description'] ?? decoded?['error'] ?? text}';
        throw CloudSyncException(
          'Google 授权换取令牌失败 (HTTP ${resp.statusCode})：$desc',
          isAuthError: true,
          statusCode: resp.statusCode,
        );
      }
      final accessToken = '${decoded['access_token'] ?? ''}'.trim();
      final refreshToken = '${decoded['refresh_token'] ?? ''}'.trim();
      final expiresIn = (decoded['expires_in'] as num?)?.toInt() ?? 3600;
      if (accessToken.isEmpty) {
        throw const CloudSyncException(
          'Google 未返回有效的访问令牌。',
          isAuthError: true,
        );
      }
      return CloudDriveCredentials(
        provider: CloudDriveProvider.googleDrive,
        clientId: clientId.trim(),
        clientSecret: clientSecret.trim(),
        refreshToken: refreshToken,
        accessToken: accessToken,
        accessTokenExpiresAt: DateTime.now().toUtc().add(
          Duration(seconds: expiresIn),
        ),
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
        'Google 网盘尚未授权或访问令牌已过期，请重新授权或填写 Refresh Token。',
        isAuthError: true,
      );
    }
    if (_credentials.clientId.trim().isEmpty) {
      throw const CloudSyncException(
        '刷新 Google 网盘令牌需要填写 Client ID。',
        isAuthError: true,
      );
    }

    final form = <String, String>{
      'client_id': _credentials.clientId.trim(),
      'refresh_token': _credentials.refreshToken.trim(),
      'grant_type': 'refresh_token',
      if (_credentials.clientSecret.trim().isNotEmpty)
        'client_secret': _credentials.clientSecret.trim(),
    };
    final req = await _http.postUrl(Uri.parse(tokenEndpoint));
    req.headers.set(
      HttpHeaders.contentTypeHeader,
      'application/x-www-form-urlencoded',
    );
    req.write(Uri(queryParameters: form).query);
    final resp = await req.close().timeout(const Duration(seconds: 25));
    final text = await CloudHttpUtils.readResponseText(resp);
    final decoded = _tryDecodeJsonMap(text);
    if (resp.statusCode != HttpStatus.ok || decoded == null) {
      final errMsg =
          '${decoded?['error_description'] ?? decoded?['error'] ?? text}';
      throw CloudSyncException(
        'Google 网盘令牌刷新失败 (HTTP ${resp.statusCode})：$errMsg',
        isAuthError: true,
        statusCode: resp.statusCode,
      );
    }
    final nextAccess = '${decoded['access_token'] ?? ''}'.trim();
    final nextRefresh = '${decoded['refresh_token'] ?? ''}'.trim();
    final expiresIn = (decoded['expires_in'] as num?)?.toInt() ?? 3600;
    if (nextAccess.isEmpty) {
      throw const CloudSyncException('Google 网盘未返回新的访问令牌。', isAuthError: true);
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

  Future<HttpClientResponse> _sendAuthorized(
    Future<HttpClientRequest> Function(String accessToken) builder, {
    Duration timeout = const Duration(seconds: 30),
  }) async {
    var token = await _ensureAccessToken();
    var req = await builder(token);
    var resp = await req.close().timeout(timeout);
    if (resp.statusCode == HttpStatus.unauthorized &&
        _credentials.refreshToken.trim().isNotEmpty) {
      await resp.drain<void>();
      token = await _ensureAccessToken(forceRefresh: true);
      req = await builder(token);
      resp = await req.close().timeout(timeout);
    }
    return resp;
  }

  @override
  Future<CloudDriveAccountInfo> verifyAccount() async {
    final uri = Uri.parse(
      '$apiBaseUrl/about',
    ).replace(queryParameters: {'fields': 'user(displayName,emailAddress),storageQuota(limit,usage)'});
    final resp = await _sendAuthorized((token) async {
      final req = await _http.getUrl(uri);
      req.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
      return req;
    });
    final text = await CloudHttpUtils.readResponseText(resp);
    final map = _tryDecodeJsonMap(text);
    if (resp.statusCode != HttpStatus.ok || map == null) {
      throw _buildApiError('验证 Google 网盘账号失败', resp.statusCode, map, text);
    }
    final user = map['user'] is Map
        ? Map<String, dynamic>.from(map['user'] as Map)
        : const <String, dynamic>{};
    final quota = map['storageQuota'] is Map
        ? Map<String, dynamic>.from(map['storageQuota'] as Map)
        : const <String, dynamic>{};
    final displayName = '${user['displayName'] ?? user['emailAddress'] ?? 'Google 网盘'}'.trim();
    final email = '${user['emailAddress'] ?? ''}'.trim();
    final used = int.tryParse('${quota['usage'] ?? '0'}') ?? 0;
    final total = int.tryParse('${quota['limit'] ?? '0'}') ?? 0;
    if (displayName.isNotEmpty && displayName != _credentials.accountName) {
      _credentials = _credentials.copyWith(accountName: displayName);
      await onCredentialsUpdated?.call(_credentials);
    }
    return CloudDriveAccountInfo(
      provider: provider,
      displayName: displayName.isEmpty ? 'Google 网盘' : displayName,
      accountId: email,
      usedBytes: used,
      totalBytes: total,
    );
  }

  @override
  Future<List<CloudDriveRemoteEntry>> listFolder(String folderId) async {
    final safeParent = _escapeQuery(folderId);
    final entries = <CloudDriveRemoteEntry>[];
    String? pageToken;

    do {
      final uri = Uri.parse('$apiBaseUrl/files').replace(
        queryParameters: {
          'q': "'$safeParent' in parents and trashed = false",
          'pageSize': '200',
          'spaces': 'drive',
          'fields':
              'nextPageToken,files(id,name,mimeType,size,modifiedTime,md5Checksum,parents)',
          if (pageToken != null && pageToken.isNotEmpty) 'pageToken': pageToken,
        },
      );
      final resp = await _sendAuthorized((token) async {
        final req = await _http.getUrl(uri);
        req.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
        return req;
      });
      final text = await CloudHttpUtils.readResponseText(resp);
      final map = _tryDecodeJsonMap(text);
      if (resp.statusCode != HttpStatus.ok || map == null) {
        throw _buildApiError('读取 Google 网盘目录失败', resp.statusCode, map, text);
      }
      final files = (map['files'] as List?) ?? const [];
      for (final raw in files.whereType<Map>()) {
        final f = Map<String, dynamic>.from(raw);
        final mime = '${f['mimeType'] ?? ''}';
        entries.add(
          CloudDriveRemoteEntry(
            id: '${f['id'] ?? ''}',
            name: '${f['name'] ?? ''}',
            isFolder: mime == 'application/vnd.google-apps.folder',
            size: int.tryParse('${f['size'] ?? '0'}') ?? 0,
            modifiedAt: DateTime.tryParse('${f['modifiedTime'] ?? ''}'),
            md5: '${f['md5Checksum'] ?? ''}',
            parentId: folderId,
          ),
        );
      }
      pageToken = '${map['nextPageToken'] ?? ''}'.trim();
    } while (pageToken.isNotEmpty);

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
      throw const CloudSyncException('Google 网盘目标文件夹名称不能为空。');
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
    final safeParent = _escapeQuery(parentId);
    final safeName = _escapeQuery(folderName);
    final queryUri = Uri.parse('$apiBaseUrl/files').replace(
      queryParameters: {
        'q':
            "'$safeParent' in parents and name = '$safeName' and mimeType = 'application/vnd.google-apps.folder' and trashed = false",
        'pageSize': '1',
        'fields': 'files(id,name,mimeType,modifiedTime)',
      },
    );
    final qResp = await _sendAuthorized((token) async {
      final req = await _http.getUrl(queryUri);
      req.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
      return req;
    });
    final qText = await CloudHttpUtils.readResponseText(qResp);
    final qMap = _tryDecodeJsonMap(qText);
    if (qResp.statusCode == HttpStatus.ok && qMap != null) {
      final files = (qMap['files'] as List?) ?? const [];
      if (files.isNotEmpty && files.first is Map) {
        final f = Map<String, dynamic>.from(files.first as Map);
        return CloudDriveRemoteEntry(
          id: '${f['id'] ?? ''}',
          name: '${f['name'] ?? folderName}',
          isFolder: true,
          modifiedAt: DateTime.tryParse('${f['modifiedTime'] ?? ''}'),
          parentId: parentId,
        );
      }
    } else if (qResp.statusCode != HttpStatus.ok) {
      throw _buildApiError('查询 Google 网盘文件夹失败', qResp.statusCode, qMap, qText);
    }

    final createUri = Uri.parse('$apiBaseUrl/files').replace(
      queryParameters: {'fields': 'id,name,mimeType,modifiedTime'},
    );
    final bodyBytes = utf8.encode(
      jsonEncode({
        'name': folderName,
        'mimeType': 'application/vnd.google-apps.folder',
        'parents': [parentId],
      }),
    );
    final cResp = await _sendAuthorized((token) async {
      final req = await _http.postUrl(createUri);
      req.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
      req.headers.set(
        HttpHeaders.contentTypeHeader,
        'application/json; charset=UTF-8',
      );
      req.headers.contentLength = bodyBytes.length;
      req.add(bodyBytes);
      return req;
    });
    final cText = await CloudHttpUtils.readResponseText(cResp);
    final cMap = _tryDecodeJsonMap(cText);
    if ((cResp.statusCode != HttpStatus.ok &&
            cResp.statusCode != HttpStatus.created) ||
        cMap == null) {
      throw _buildApiError('创建 Google 网盘文件夹失败', cResp.statusCode, cMap, cText);
    }
    return CloudDriveRemoteEntry(
      id: '${cMap['id'] ?? ''}',
      name: '${cMap['name'] ?? folderName}',
      isFolder: true,
      modifiedAt: DateTime.tryParse('${cMap['modifiedTime'] ?? ''}'),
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
    return _resumableUpload(
      parentId: parentId,
      fileName: fileName,
      totalBytes: bytes.length,
      mimeType: mimeType,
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
    final raf = await file.open(mode: FileMode.read);
    try {
      return await _resumableUpload(
        parentId: parentId,
        fileName: fileName,
        totalBytes: totalBytes,
        mimeType: mimeType,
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

  Future<CloudDriveRemoteEntry> _resumableUpload({
    required String parentId,
    required String fileName,
    required int totalBytes,
    required String mimeType,
    required Future<Uint8List> Function(int start, int endExclusive) chunkReader,
    String? existingFileId,
    void Function(int sent, int total)? onProgress,
  }) async {
    final isUpdate = existingFileId != null && existingFileId.trim().isNotEmpty;
    final initUri = isUpdate
        ? Uri.parse(
            '$uploadBaseUrl/files/${Uri.encodeComponent(existingFileId.trim())}',
          ).replace(
            queryParameters: {
              'uploadType': 'resumable',
              'fields': 'id,name,size,modifiedTime,md5Checksum',
            },
          )
        : Uri.parse('$uploadBaseUrl/files').replace(
            queryParameters: {
              'uploadType': 'resumable',
              'fields': 'id,name,size,modifiedTime,md5Checksum',
            },
          );
    final metaBytes = utf8.encode(
      jsonEncode(
        isUpdate
            ? {'name': fileName}
            : {
                'name': fileName,
                'parents': [parentId],
              },
      ),
    );

    final initResp = await _sendAuthorized((token) async {
      final req = isUpdate
          ? await _http.patchUrl(initUri)
          : await _http.postUrl(initUri);
      req.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
      req.headers.set(
        HttpHeaders.contentTypeHeader,
        'application/json; charset=UTF-8',
      );
      req.headers.set('X-Upload-Content-Type', mimeType);
      req.headers.set('X-Upload-Content-Length', '$totalBytes');
      req.headers.contentLength = metaBytes.length;
      req.add(metaBytes);
      return req;
    });
    final initText = await CloudHttpUtils.readResponseText(initResp);
    if (initResp.statusCode != HttpStatus.ok &&
        initResp.statusCode != HttpStatus.created) {
      throw _buildApiError(
        '初始化 Google 网盘上传失败',
        initResp.statusCode,
        _tryDecodeJsonMap(initText),
        initText,
      );
    }

    final uploadSessionUrl = initResp.headers.value(HttpHeaders.locationHeader);
    if (uploadSessionUrl == null || uploadSessionUrl.trim().isEmpty) {
      throw const CloudSyncException('Google 网盘未返回分片上传地址（Location）。');
    }

    final uploadUri = Uri.parse(uploadSessionUrl);
    if (totalBytes == 0) {
      final putReq = await _http.putUrl(uploadUri);
      putReq.headers.set(HttpHeaders.contentTypeHeader, mimeType);
      putReq.headers.contentLength = 0;
      final putResp = await putReq.close().timeout(const Duration(seconds: 60));
      final putText = await CloudHttpUtils.readResponseText(putResp);
      final putMap = _tryDecodeJsonMap(putText);
      if ((putResp.statusCode != HttpStatus.ok &&
              putResp.statusCode != HttpStatus.created) ||
          putMap == null) {
        throw _buildApiError('上传空文件到 Google 网盘失败', putResp.statusCode, putMap, putText);
      }
      onProgress?.call(0, 0);
      return _entryFromMap(putMap, parentId, fileName);
    }

    var offset = 0;
    Map<String, dynamic>? finalMap;
    while (offset < totalBytes) {
      final endExclusive = (offset + _uploadChunkBytes) < totalBytes
          ? (offset + _uploadChunkBytes)
          : totalBytes;
      final chunk = await chunkReader(offset, endExclusive);
      final putReq = await _http.putUrl(uploadUri);
      putReq.headers.set(HttpHeaders.contentTypeHeader, mimeType);
      putReq.headers.contentLength = chunk.length;
      putReq.headers.set(
        HttpHeaders.contentRangeHeader,
        'bytes $offset-${endExclusive - 1}/$totalBytes',
      );
      putReq.add(chunk);
      final putResp = await putReq.close().timeout(const Duration(seconds: 120));
      final putText = await CloudHttpUtils.readResponseText(putResp);

      if (putResp.statusCode == 308) {
        offset = endExclusive;
        onProgress?.call(offset, totalBytes);
        continue;
      }
      if (putResp.statusCode == HttpStatus.ok ||
          putResp.statusCode == HttpStatus.created) {
        finalMap = _tryDecodeJsonMap(putText);
        offset = totalBytes;
        onProgress?.call(totalBytes, totalBytes);
        break;
      }
      throw _buildApiError(
        '上传文件《$fileName》到 Google 网盘失败',
        putResp.statusCode,
        _tryDecodeJsonMap(putText),
        putText,
      );
    }

    if (finalMap == null) {
      throw CloudSyncException('Google 网盘上传《$fileName》未返回文件元数据。');
    }
    return _entryFromMap(finalMap, parentId, fileName);
  }

  @override
  Future<Uint8List> downloadBytes(String fileId) async {
    final uri = Uri.parse(
      '$apiBaseUrl/files/${Uri.encodeComponent(fileId)}',
    ).replace(queryParameters: {'alt': 'media'});
    final resp = await _sendAuthorized((token) async {
      final req = await _http.getUrl(uri);
      req.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
      return req;
    }, timeout: const Duration(seconds: 60));
    if (resp.statusCode != HttpStatus.ok) {
      final text = await CloudHttpUtils.readResponseText(resp);
      throw _buildApiError(
        '从 Google 网盘下载数据失败',
        resp.statusCode,
        _tryDecodeJsonMap(text),
        text,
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
    final uri = Uri.parse(
      '$apiBaseUrl/files/${Uri.encodeComponent(fileId)}',
    ).replace(queryParameters: {'alt': 'media'});
    final resp = await _sendAuthorized((token) async {
      final req = await _http.getUrl(uri);
      req.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
      return req;
    }, timeout: const Duration(seconds: 120));
    if (resp.statusCode != HttpStatus.ok) {
      final text = await CloudHttpUtils.readResponseText(resp);
      throw _buildApiError(
        '从 Google 网盘下载文件失败',
        resp.statusCode,
        _tryDecodeJsonMap(text),
        text,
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
    final uri = Uri.parse('$apiBaseUrl/files/${Uri.encodeComponent(fileId)}');
    final resp = await _sendAuthorized((token) async {
      final req = await _http.deleteUrl(uri);
      req.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
      return req;
    });
    if (resp.statusCode != HttpStatus.noContent &&
        resp.statusCode != HttpStatus.ok &&
        resp.statusCode != HttpStatus.notFound) {
      final text = await CloudHttpUtils.readResponseText(resp);
      throw _buildApiError(
        '删除 Google 网盘文件失败',
        resp.statusCode,
        _tryDecodeJsonMap(text),
        text,
      );
    }
    await resp.drain<void>();
  }

  CloudDriveRemoteEntry _entryFromMap(
    Map<String, dynamic> map,
    String parentId,
    String fallbackName,
  ) {
    return CloudDriveRemoteEntry(
      id: '${map['id'] ?? ''}',
      name: '${map['name'] ?? fallbackName}',
      isFolder: '${map['mimeType'] ?? ''}' == 'application/vnd.google-apps.folder',
      size: int.tryParse('${map['size'] ?? '0'}') ?? 0,
      modifiedAt: DateTime.tryParse('${map['modifiedTime'] ?? ''}'),
      md5: '${map['md5Checksum'] ?? ''}',
      parentId: parentId,
    );
  }

  CloudSyncException _buildApiError(
    String prefix,
    int statusCode,
    Map<String, dynamic>? decoded,
    String rawText,
  ) {
    String detail = rawText;
    if (decoded != null) {
      final errObj = decoded['error'];
      if (errObj is Map) {
        detail = '${errObj['message'] ?? rawText}';
      } else if (errObj != null) {
        detail = '$errObj';
      }
    }
    final isAuth =
        statusCode == HttpStatus.unauthorized ||
        statusCode == HttpStatus.forbidden &&
            detail.toLowerCase().contains('insufficient');
    final clean = CloudHttpUtils.sanitizeError(
      detail,
      secrets: _credentials.sensitiveValues(),
    );
    return CloudSyncException(
      '$prefix (HTTP $statusCode)：$clean',
      isAuthError: isAuth,
      statusCode: statusCode,
    );
  }

  static String _escapeQuery(String raw) =>
      raw.replaceAll(r'\', r'\\').replaceAll("'", r"\'");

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
