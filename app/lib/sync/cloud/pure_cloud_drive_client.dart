import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../tsnet_service.dart';
import 'cloud_drive_models.dart';
import 'cloud_drive_provider.dart';

/// Windows 零配置自动发现候选文件路径（按优先级顺序）。
const List<String> kDefaultWindowsBridgeDiscoveryPaths = [
  r'F:\Pure series\PureCloud\Release\data\companion_bridge.json',
  r'F:\Pure series\Release\cloud\data\companion_bridge.json',
];

/// 对接电脑端 PureCloud `:5245` 实时同步中枢的网盘客户端实现：
/// - 支持 Windows 零配置读取 `companion_bridge.json` 秒连 `127.0.0.1:<port>`；
/// - 支持 Android 双通道智能择优路由（同一 Wi-Fi `1.5s` 直连 `lanEndpoint` -> 外网自动唤醒内置 `TsnetService` 用户态隧道）；
/// - 完整对齐 `/v1/health`、`/v1/fs/list`、`/v1/fs/mkdir`、流式 `PUT /v1/fs/file`、`GET /v1/fs/file`、`DELETE /v1/fs/file`、
///   `/v1/sync/watch` 与 `/v1/sync/notify` 协议，并严格执行单本 PDF `200 MB` 自动上传红线。
class PureCloudDriveClient implements CloudDriveClient {
  PureCloudDriveClient({
    required this.credentials,
    this.onCredentialsUpdated,
    TsnetService? tsnetService,
    HttpClient Function()? httpClientFactory,
    this.allowOversizeUpload = false,
    bool? isWindowsOverride,
    this.lanProbeTimeout = const Duration(milliseconds: 1500),
    this.hasPersistedTsnetStateOverride,
  }) : _tsnet = tsnetService ?? TsnetService.instance,
       _httpClientFactory = httpClientFactory ?? _createDirectHttpClient,
       _isWindows = isWindowsOverride ?? Platform.isWindows;

  CloudDriveCredentials credentials;
  final CredentialsUpdatedCallback? onCredentialsUpdated;
  final TsnetService _tsnet;
  final HttpClient Function() _httpClientFactory;
  final bool allowOversizeUpload;
  final bool _isWindows;
  final Duration lanProbeTimeout;
  final Future<bool> Function()? hasPersistedTsnetStateOverride;

  HttpClient? _client;
  String? _cachedBaseUrl;
  String _cachedChannelLabel = '直连';
  DateTime? _cachedBaseUrlAt;
  int _lastKnownRevision = 0;

  int get lastKnownRevision => _lastKnownRevision;
  String get activeChannelLabel => _cachedChannelLabel;

  @override
  CloudDriveProvider get provider => CloudDriveProvider.pureCloud;

  /// 默认桥接根挂载点为 `/gdrive`（自动识别 `/quark/...`、`/aliyun/...`、`/webdav/...` 及任意自定义挂载前缀）。
  @override
  String get rootParentId {
    final folder = credentials.normalizedPureCloudSyncFolder;
    final segs = folder.split('/').where((s) => s.isNotEmpty).toList();
    if (segs.isNotEmpty) {
      final first = segs.first.toLowerCase();
      if (first != 'pure series' &&
          first != 'pureseries' &&
          first != 'pureread') {
        return '/${segs.first}';
      }
    }
    return '/gdrive';
  }

  static HttpClient _createDirectHttpClient() {
    final c = HttpClient();
    // 绕过系统 HTTP 代理，确保本机 127.0.0.1、局域网 Wi-Fi 与 tsnet 本地端口直连不绕 VPN。
    c.findProxy = (_) => 'DIRECT';
    c.connectionTimeout = const Duration(seconds: 12);
    return c;
  }

  HttpClient get _http {
    _client ??= _httpClientFactory();
    return _client!;
  }

  /// Windows 本机零配置自动发现：按顺序读取 `companion_bridge.json`。
  static Future<CloudDriveCredentials?> discoverLocalWindowsBridge({
    List<String> candidatePaths = kDefaultWindowsBridgeDiscoveryPaths,
  }) async {
    for (final rawPath in candidatePaths) {
      try {
        final file = File(rawPath);
        if (!await file.exists()) continue;
        final content = await file.readAsString();
        if (content.trim().isEmpty) continue;
        final decoded = jsonDecode(content);
        if (decoded is! Map) continue;
        final map = Map<String, dynamic>.from(decoded);
        if (map['enabled'] == false) continue;

        final token = '${map['bridge_token'] ?? map['token'] ?? ''}'.trim();
        if (token.isEmpty) continue;

        final activePort = (map['active_port'] as num?)?.toInt() ?? 0;
        final cfgPort = (map['port'] as num?)?.toInt() ?? 5245;
        final port = activePort > 0
            ? activePort
            : (cfgPort > 0 ? cfgPort : 5245);

        final rawReadRoot = '${map['pureread_root'] ?? ''}'.trim();
        final rawSyncRoot = '${map['sync_root'] ?? ''}'.trim();
        final rawSyncFolder = rawReadRoot.isNotEmpty
            ? rawReadRoot
            : (rawSyncRoot.isNotEmpty
                  ? '${rawSyncRoot.replaceAll(RegExp(r'/+$'), '')}/PureRead'
                  : kDefaultPureCloudSyncFolder);
        final syncFolder = migrateLegacySyncFolderPath(
          rawSyncFolder,
          isPureCloud: true,
        );

        final localEp = 'http://127.0.0.1:$port';
        final lanIp = '${map['lan_ip'] ?? ''}'.trim();
        final tsIp = '${map['tailscale_ip'] ?? ''}'.trim();
        final lanEp = lanIp.isNotEmpty ? 'http://$lanIp:$port' : '';
        final tsEp = tsIp.isNotEmpty ? 'http://$tsIp:$port' : '';

        return CloudDriveCredentials(
          provider: CloudDriveProvider.pureCloud,
          endpoint: localEp,
          localEndpoint: localEp,
          lanEndpoint: lanEp,
          tsEndpoint: tsEp,
          bridgeToken: token,
          syncFolder: syncFolder,
          accountName: '本机 PureCloud (:$port)',
        );
      } catch (_) {
        continue;
      }
    }
    return null;
  }

  /// 标准化桥接完整路径（如 `/gdrive/PureSeries/PureRead`）。
  static String normalizeBridgePath(String rawPath) {
    final normalized = normalizeCloudFolderPath(
      rawPath,
      fallback: 'gdrive',
      preserveLeadingSlash: true,
    );
    return normalized.startsWith('/') ? normalized : '/$normalized';
  }

  /// 将父桥接路径与子名称/多级子路径安全拼接为完整桥接路径，自动消除重复的挂载根前缀。
  static String joinBridgePath(String parentPath, String nameOrSubPath) {
    final parent = normalizeBridgePath(parentPath);
    final rawSub = nameOrSubPath.trim().replaceAll('\\', '/');
    if (rawSub.isEmpty || rawSub == '/') return parent;

    final cleanSub = normalizeCloudFolderPath(
      rawSub,
      fallback: '',
      preserveLeadingSlash: false,
    );
    if (cleanSub.isEmpty) return parent;

    final parentNoSlash = parent.substring(1); // e.g. 'gdrive' or 'gdrive/PureSeries/PureRead'
    if (cleanSub == parentNoSlash || cleanSub.startsWith('$parentNoSlash/')) {
      return '/$cleanSub';
    }
    final firstSeg = cleanSub.split('/').first.toLowerCase();
    final parentRootSeg = parentNoSlash.split('/').first.toLowerCase();
    if (rawSub.startsWith('/') &&
        (firstSeg == parentRootSeg ||
            firstSeg == 'gdrive' ||
            firstSeg == 'quark' ||
            firstSeg == 'aliyun' ||
            firstSeg == 'webdav' ||
            firstSeg == 'smb' ||
            firstSeg == 'onedrive' ||
            firstSeg == 'baidu')) {
      return '/$cleanSub';
    }
    return '$parent/$cleanSub';
  }

  void _applyAuthHeaders(HttpClientRequest req) {
    final token = credentials.bridgeToken.trim();
    if (token.isNotEmpty) {
      req.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
      req.headers.set('X-Bridge-Token', token);
    }
  }

  static String _stripTrailingSlash(String url) =>
      url.trim().replaceAll(RegExp(r'/+$'), '');

  /// 构造桥接 HTTP URI，查询参数使用标准 RFC 3986 `%20` 百分号编码，确保含空格路径如
  /// `/gdrive/Pure Series/PureRead` 绝不被编码为 `+`。
  static Uri buildBridgeUri(
    String baseUrl,
    String route, [
    Map<String, String>? query,
  ]) {
    final cleanBase = _stripTrailingSlash(baseUrl);
    final cleanRoute = route.startsWith('/') ? route : '/$route';
    if (query == null || query.isEmpty) {
      return Uri.parse('$cleanBase$cleanRoute');
    }
    final qs = query.entries
        .map(
          (e) =>
              '${Uri.encodeComponent(e.key)}=${Uri.encodeComponent(e.value)}',
        )
        .join('&');
    return Uri.parse('$cleanBase$cleanRoute?$qs');
  }

  Future<bool> _probeHealthQuick(String baseUrl, Duration timeout) async {
    final clean = _stripTrailingSlash(baseUrl);
    if (clean.isEmpty) return false;
    final uri = Uri.tryParse('$clean/v1/health');
    if (uri == null || uri.host.isEmpty) return false;

    final probeClient = _httpClientFactory()..connectionTimeout = timeout;
    try {
      final req = await probeClient.getUrl(uri).timeout(timeout);
      _applyAuthHeaders(req);
      final resp = await req.close().timeout(timeout);
      await resp.drain<void>().timeout(timeout);
      return resp.statusCode == HttpStatus.ok ||
          resp.statusCode == HttpStatus.unauthorized ||
          resp.statusCode == HttpStatus.forbidden;
    } catch (_) {
      return false;
    } finally {
      probeClient.close(force: true);
    }
  }

  Future<bool> _hasPersistedTsnetLoginState() async {
    if (hasPersistedTsnetStateOverride != null) {
      return hasPersistedTsnetStateOverride!();
    }
    try {
      final support = await getApplicationSupportDirectory();
      final stateDir = Directory(p.join(support.path, 'tsnet_state'));
      if (!await stateDir.exists()) return false;
      await for (final entity in stateDir.list()) {
        if (entity is File && await entity.length() > 0) {
          return true;
        }
      }
      return false;
    } catch (_) {
      return false;
    }
  }

  Future<String?> _tryResolveViaTsnet(String rawTsEndpoint) async {
    final clean = _stripTrailingSlash(rawTsEndpoint);
    if (clean.isEmpty) return null;
    final uri = Uri.tryParse(clean);
    if (uri == null || uri.host.isEmpty) return null;

    if (TsnetService.isTailscaleHost(uri.host)) {
      if (!_tsnet.isOnline && _tsnet.isNativeAvailable && !_tsnet.isStarting) {
        final hasState = await _hasPersistedTsnetLoginState();
        if (hasState) {
          await _tsnet.start();
          // 等待已持久化的用户态节点上线（最多 4 秒）
          final deadline = DateTime.now().add(const Duration(seconds: 4));
          while (!_tsnet.isOnline && DateTime.now().isBefore(deadline)) {
            await Future<void>.delayed(const Duration(milliseconds: 200));
            _tsnet.refreshStatus();
          }
        }
      }
      if (_tsnet.isOnline) {
        final tunneled = _tsnet.resolveEndpointUrl(clean);
        if (tunneled.isNotEmpty && tunneled != clean) {
          return _stripTrailingSlash(tunneled);
        }
      }
    }
    return clean;
  }

  /// 智能双通道择优解析当前可用的桥接 Base URL。
  Future<String> resolveActiveBaseUrl({bool forceRefresh = false}) async {
    final now = DateTime.now();
    if (!forceRefresh &&
        _cachedBaseUrl != null &&
        _cachedBaseUrlAt != null &&
        now.difference(_cachedBaseUrlAt!) < const Duration(seconds: 30)) {
      return _cachedBaseUrl!;
    }

    final localEp = _stripTrailingSlash(credentials.localEndpoint);
    final lanEp = _stripTrailingSlash(credentials.lanEndpoint);
    final tsEp = _stripTrailingSlash(credentials.tsEndpoint);
    final primaryEp = _stripTrailingSlash(credentials.endpoint);

    String chosen = '';
    String label = '直连';

    if (_isWindows) {
      // Windows 桌面端：本机 127.0.0.1 零延迟直连优先
      final candidates = <({String url, String tag})>[
        if (localEp.isNotEmpty) (url: localEp, tag: '本机直连'),
        if (primaryEp.isNotEmpty && primaryEp != localEp)
          (url: primaryEp, tag: '直连'),
        if (lanEp.isNotEmpty && lanEp != primaryEp) (url: lanEp, tag: '局域网'),
      ];
      if (candidates.length == 1 && tsEp.isEmpty) {
        chosen = candidates.first.url;
        label = candidates.first.tag;
      } else {
        for (final c in candidates) {
          if (await _probeHealthQuick(c.url, lanProbeTimeout)) {
            chosen = c.url;
            label = c.tag;
            break;
          }
        }
        if (chosen.isEmpty && tsEp.isNotEmpty) {
          final resolvedTs = await _tryResolveViaTsnet(tsEp);
          if (resolvedTs != null &&
              await _probeHealthQuick(
                resolvedTs,
                const Duration(seconds: 4),
              )) {
            chosen = resolvedTs;
            label = '远程穿透';
          }
        }
        if (chosen.isEmpty && candidates.isNotEmpty) {
          chosen = candidates.first.url;
          label = candidates.first.tag;
        }
      }
    } else {
      // Android 移动端：1.5s 快速探测局域网 Wi-Fi -> 不通则走内置 TsnetService 用户态隧道
      final lanCandidates = <String>[
        if (lanEp.isNotEmpty) lanEp,
        if (primaryEp.isNotEmpty &&
            primaryEp != lanEp &&
            !_isTailscaleEndpoint(primaryEp))
          primaryEp,
      ];
      for (final cand in lanCandidates) {
        if (await _probeHealthQuick(cand, lanProbeTimeout)) {
          chosen = cand;
          label = '局域网 Wi-Fi';
          break;
        }
      }

      if (chosen.isEmpty) {
        final effectiveTs = tsEp.isNotEmpty
            ? tsEp
            : (_isTailscaleEndpoint(primaryEp) ? primaryEp : '');
        if (effectiveTs.isNotEmpty) {
          final tunneled = await _tryResolveViaTsnet(effectiveTs);
          if (tunneled != null && tunneled.isNotEmpty) {
            chosen = tunneled;
            label = tunneled != effectiveTs ? '内置远程通道' : '远程直连';
          }
        }
      }

      if (chosen.isEmpty) {
        chosen = primaryEp.isNotEmpty
            ? primaryEp
            : (lanEp.isNotEmpty ? lanEp : localEp);
      }
    }

    if (chosen.isEmpty) {
      throw const CloudSyncException(
        '尚未配置 PureCloud 服务地址，请一键连接或粘贴配对码。',
        isAuthError: true,
      );
    }

    _cachedBaseUrl = chosen;
    _cachedChannelLabel = label;
    _cachedBaseUrlAt = now;
    return chosen;
  }

  static bool _isTailscaleEndpoint(String rawUrl) {
    final uri = Uri.tryParse(rawUrl.trim());
    if (uri == null || uri.host.isEmpty) return false;
    return TsnetService.isTailscaleHost(uri.host);
  }

  void invalidateEndpointCache() {
    _cachedBaseUrl = null;
    _cachedBaseUrlAt = null;
  }

  Future<HttpClientResponse> _sendWithFailover(
    Future<HttpClientRequest> Function(String baseUrl) requestBuilder, {
    String? contentType,
    List<int>? bodyBytes,
    Duration timeout = const Duration(seconds: 30),
  }) async {
    Future<HttpClientResponse> executeOn(String baseUrl) async {
      final req = await requestBuilder(baseUrl).timeout(timeout);
      _applyAuthHeaders(req);
      if (contentType != null && contentType.isNotEmpty) {
        req.headers.set(HttpHeaders.contentTypeHeader, contentType);
      }
      if (bodyBytes != null) {
        req.contentLength = bodyBytes.length;
        req.add(bodyBytes);
      }
      return req.close().timeout(timeout);
    }

    final baseUrl = await resolveActiveBaseUrl();
    try {
      return await executeOn(baseUrl);
    } on SocketException {
      invalidateEndpointCache();
      final retryBase = await resolveActiveBaseUrl(forceRefresh: true);
      if (retryBase != baseUrl) {
        return executeOn(retryBase);
      }
      rethrow;
    } on TimeoutException {
      invalidateEndpointCache();
      final retryBase = await resolveActiveBaseUrl(forceRefresh: true);
      if (retryBase != baseUrl) {
        return executeOn(retryBase);
      }
      rethrow;
    }
  }

  static Map<String, dynamic>? _tryDecodeJsonMap(String text) {
    if (text.trim().isEmpty) return null;
    try {
      final decoded = jsonDecode(text);
      if (decoded is Map) return Map<String, dynamic>.from(decoded);
    } catch (_) {}
    return null;
  }

  CloudSyncException _mapHttpError(
    String action,
    int statusCode,
    Map<String, dynamic>? body,
    String rawText,
  ) {
    if (statusCode == HttpStatus.unauthorized) {
      return CloudSyncException(
        'PureCloud 鉴权失败：配对令牌不匹配，请重新连接或粘贴最新配对码。',
        isAuthError: true,
        statusCode: statusCode,
      );
    }
    final detail = '${body?['error'] ?? body?['message'] ?? rawText}'.trim();
    return CloudSyncException(
      '$action失败 (HTTP $statusCode)${detail.isNotEmpty ? '：$detail' : ''}',
      isAuthError: false,
      statusCode: statusCode,
    );
  }

  static String _normalizeRawMountPath(Object? raw) {
    final text = '${raw ?? ''}'.trim().replaceAll('\\', '/');
    if (text.isEmpty || text == '/') return '';
    final parts = text.split('/').where((s) => s.trim().isNotEmpty).toList();
    if (parts.isEmpty) return '';
    return '/${parts.join('/')}';
  }

  static bool _matchesSyncTargetMount({
    required String targetSyncFolderLower,
    required String targetRootLower,
    required String mountPathLower,
    required String kindLower,
  }) {
    if (mountPathLower.isNotEmpty) {
      return targetSyncFolderLower == mountPathLower ||
          targetSyncFolderLower.startsWith('$mountPathLower/') ||
          mountPathLower == targetRootLower;
    }
    if (kindLower.isNotEmpty) {
      return '/$kindLower' == targetRootLower;
    }
    return false;
  }

  @override
  Future<CloudDriveAccountInfo> verifyAccount() async {
    final resp = await _sendWithFailover(
      (base) => _http.getUrl(Uri.parse('$base/v1/health')),
      timeout: const Duration(seconds: 12),
    );
    final text = await CloudHttpUtils.readResponseText(resp);
    final map = _tryDecodeJsonMap(text);
    if (resp.statusCode != HttpStatus.ok || map == null || map['ok'] != true) {
      throw _mapHttpError('连接电脑端 PureCloud ', resp.statusCode, map, text);
    }

    if (map['revisions'] is Map) {
      final revMap = Map<String, dynamic>.from(map['revisions'] as Map);
      final rev = (revMap['pureread'] as num?)?.toInt();
      if (rev != null && rev > 0) {
        _lastKnownRevision = rev;
      }
    }

    final engineStateRaw = '${map['engine_state'] ?? ''}'.trim();
    if (engineStateRaw.isNotEmpty &&
        engineStateRaw.toLowerCase() != 'running') {
      throw CloudSyncException(
        '已连上电脑 PureCloud，但底层存储引擎尚未就绪（状态：$engineStateRaw），请稍候重试。',
      );
    }

    final targetSyncFolder = normalizeBridgePath(
      credentials.normalizedPureCloudSyncFolder,
    ).toLowerCase();
    final targetRoot = rootParentId.toLowerCase();
    final gdriveReachable = map['google_drive_reachable'];

    final standbySet = <String>{};
    final rawStandby = map['standby_drives'];
    if (rawStandby is List) {
      for (final item in rawStandby) {
        final mp = _normalizeRawMountPath(item).toLowerCase();
        if (mp.isNotEmpty) standbySet.add(mp);
      }
    }

    Map<String, dynamic>? matchedDrive;
    var bestMountLen = -1;
    final rawDrives = map['drives'];
    if (rawDrives is List) {
      for (final raw in rawDrives.whereType<Map>()) {
        final d = Map<String, dynamic>.from(raw);
        final mp = _normalizeRawMountPath(d['mount_path']).toLowerCase();
        final kindKey = '${d['kind'] ?? ''}'.trim().toLowerCase();
        if (mp.isNotEmpty) {
          if (targetSyncFolder == mp ||
              targetSyncFolder.startsWith('$mp/') ||
              mp == targetRoot) {
            if (mp.length > bestMountLen) {
              matchedDrive = d;
              bestMountLen = mp.length;
            }
          }
        } else if (matchedDrive == null &&
            kindKey.isNotEmpty &&
            '/$kindKey' == targetRoot) {
          matchedDrive = d;
        }
      }
    }

    final matchedMountLower = _normalizeRawMountPath(
      matchedDrive?['mount_path'],
    ).toLowerCase();
    final matchedKind = '${matchedDrive?['kind'] ?? ''}'.trim().toLowerCase();
    final matchedDriver = '${matchedDrive?['driver'] ?? ''}'
        .trim()
        .toLowerCase();
    final inVpnStandby =
        standbySet.contains(targetRoot) ||
        (matchedMountLower.isNotEmpty &&
            standbySet.contains(matchedMountLower));
    final isTargetGdrive =
        targetRoot == '/gdrive' ||
        matchedKind == 'gdrive' ||
        matchedDriver.contains('google') ||
        inVpnStandby;
    if ((isTargetGdrive && gdriveReachable == false) || inVpnStandby) {
      throw const CloudSyncException(
        '已连上电脑 PureCloud，但电脑端 Google Drive 待连接（请检查电脑 VPN）',
      );
    }

    if (matchedDrive != null) {
      final d = matchedDrive;
      final disabled = d['disabled'] == true;
      final authExpired = d['auth_expired'] == true;
      final statusRaw = '${d['status'] ?? ''}'.trim();
      final statusLower = statusRaw.toLowerCase();
      final online = !disabled &&
          !authExpired &&
          (statusRaw.isEmpty || statusLower == 'work');

      String pickLabel(List<Object?> candidates) {
        for (final c in candidates) {
          final s = '${c ?? ''}'.trim();
          if (s.isNotEmpty) return s;
        }
        return targetRoot;
      }

      final driveName = pickLabel([
        d['remark'],
        d['driver'],
        matchedKind,
        _normalizeRawMountPath(d['mount_path']),
      ]);
      final rawStatusMsg = '${d['status_message'] ?? ''}'.trim();
      final cleanStatusMsg =
          (rawStatusMsg == '已连接' || rawStatusMsg == '已暂停') ? '' : rawStatusMsg;
      final errText = cleanStatusMsg.isNotEmpty
          ? cleanStatusMsg
          : (statusLower != 'work' ? statusRaw : '');

      if (authExpired) {
        final detailPart = errText.isEmpty
            ? ''
            : (errText.contains('登录凭证已失效') || errText.contains('过期')
                  ? '：$errText'
                  : '（$errText）');
        throw CloudSyncException(
          '已连上电脑 PureCloud，但挂载网盘「$driveName」登录凭证已过期$detailPart，请在 PureCloud 中重新扫码或更新令牌。',
          isAuthError: true,
        );
      }
      if (disabled) {
        if (statusLower.contains('vpn')) {
          throw const CloudSyncException(
            '已连上电脑 PureCloud，但电脑端 Google Drive 待连接（请检查电脑 VPN）',
          );
        }
        throw CloudSyncException(
          '已连上电脑 PureCloud，但挂载网盘「$driveName」已暂停，请在 PureCloud 中启用。',
        );
      }
      if (!online) {
        throw CloudSyncException(
          '已连上电脑 PureCloud，但挂载网盘「$driveName」当前不可用：${errText.isNotEmpty ? errText : '挂载离线'}',
        );
      }
    }

    // 对齐 PureCloud `/v1/health` 的 `auth_warnings` JSON 对象数组（仅拦截当前同步根挂载盘告警）
    final rawWarnings = map['auth_warnings'];
    if (rawWarnings is List) {
      for (final rawWarn in rawWarnings.whereType<Map>()) {
        final w = Map<String, dynamic>.from(rawWarn);
        final wMount = _normalizeRawMountPath(w['mount_path']).toLowerCase();
        final wKind = '${w['kind'] ?? ''}'.trim().toLowerCase();
        if (!_matchesSyncTargetMount(
          targetSyncFolderLower: targetSyncFolder,
          targetRootLower: targetRoot,
          mountPathLower: wMount,
          kindLower: wKind,
        )) {
          continue;
        }
        final wExpired = w['auth_expired'] == true;
        final wMsg = '${w['message'] ?? w['status_message'] ?? ''}'.trim();
        final label = wMount.isNotEmpty
            ? wMount
            : (wKind.isNotEmpty ? wKind : targetRoot);
        if (wExpired) {
          throw CloudSyncException(
            '已连上电脑 PureCloud，但挂载网盘「$label」登录已过期${wMsg.isNotEmpty ? '：$wMsg' : ''}，请在 PureCloud 中重新授权。',
            isAuthError: true,
          );
        }
        if (wMsg.isNotEmpty) {
          throw CloudSyncException(
            '已连上电脑 PureCloud，但挂载网盘「$label」当前不可用：$wMsg',
          );
        }
      }
    }

    final display = 'PureCloud · $_cachedChannelLabel';
    if (display != credentials.accountName) {
      credentials = credentials.copyWith(accountName: display);
      await onCredentialsUpdated?.call(credentials);
    }

    return CloudDriveAccountInfo(
      provider: CloudDriveProvider.pureCloud,
      displayName: display,
      accountId: _cachedBaseUrl ?? credentials.endpoint,
      driveId: rootParentId,
    );
  }

  @override
  Future<List<CloudDriveRemoteEntry>> listFolder(String folderPath) async {
    final cleanPath = normalizeBridgePath(folderPath);
    final resp = await _sendWithFailover((base) {
      final uri = buildBridgeUri(base, '/v1/fs/list', {
        'path': cleanPath,
        'refresh': '1',
      });
      return _http.getUrl(uri);
    });
    final text = await CloudHttpUtils.readResponseText(resp);
    final map = _tryDecodeJsonMap(text);

    if (resp.statusCode == HttpStatus.notFound) {
      return const [];
    }
    if (resp.statusCode != HttpStatus.ok || map == null || map['ok'] != true) {
      final errStr = '${map?['error'] ?? text}'.toLowerCase();
      if (errStr.contains('not found') ||
          errStr.contains('notfound') ||
          errStr.contains('object not found') ||
          errStr.contains('不存在')) {
        return const [];
      }
      throw _mapHttpError('读取 PureCloud 目录', resp.statusCode, map, text);
    }

    final rawItems = map['items'];
    if (rawItems is! List) return const [];
    final entries = <CloudDriveRemoteEntry>[];
    for (final raw in rawItems) {
      if (raw is! Map) continue;
      final item = Map<String, dynamic>.from(raw);
      final name = '${item['name'] ?? ''}'.trim();
      if (name.isEmpty) continue;
      final fullPathRaw = '${item['full_path'] ?? ''}'.trim();
      final fullPath = fullPathRaw.isNotEmpty
          ? normalizeBridgePath(fullPathRaw)
          : joinBridgePath(cleanPath, name);
      final isDir = item['is_dir'] == true;
      final size = (item['size'] as num?)?.toInt() ?? 0;
      final modMs = (item['modified_ms'] as num?)?.toInt();
      final modifiedAt = modMs != null && modMs > 0
          ? DateTime.fromMillisecondsSinceEpoch(modMs, isUtc: true)
          : DateTime.tryParse('${item['modified'] ?? ''}')?.toUtc();
      entries.add(
        CloudDriveRemoteEntry(
          id: fullPath,
          name: name,
          isFolder: isDir,
          size: size,
          modifiedAt: modifiedAt,
          parentId: cleanPath,
        ),
      );
    }
    return entries;
  }

  @override
  Future<CloudDriveRemoteEntry> ensureFolder(
    String parentPath,
    String nameOrSubPath,
  ) async {
    final fullPath = joinBridgePath(parentPath, nameOrSubPath);
    final bodyBytes = utf8.encode(jsonEncode({'path': fullPath}));
    final resp = await _sendWithFailover(
      (base) => _http.postUrl(Uri.parse('$base/v1/fs/mkdir')),
      contentType: 'application/json',
      bodyBytes: bodyBytes,
    );
    final text = await CloudHttpUtils.readResponseText(resp);
    final map = _tryDecodeJsonMap(text);
    if (resp.statusCode != HttpStatus.ok || map == null || map['ok'] != true) {
      throw _mapHttpError('创建 PureCloud 目录', resp.statusCode, map, text);
    }
    final returnedPath = '${map['path'] ?? ''}'.trim();
    final effectivePath = returnedPath.isNotEmpty
        ? normalizeBridgePath(returnedPath)
        : fullPath;
    return CloudDriveRemoteEntry(
      id: effectivePath,
      name: p.posix.basename(effectivePath),
      isFolder: true,
      parentId: p.posix.dirname(effectivePath),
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
    final fullPath = joinBridgePath(parentId, fileName);
    final resp = await _sendWithFailover(
      (base) {
        final uri = buildBridgeUri(base, '/v1/fs/file', {
          'path': fullPath,
          'app': 'pureread',
        });
        return _http.putUrl(uri);
      },
      contentType: mimeType,
      bodyBytes: bytes,
      timeout: const Duration(seconds: 90),
    );

    onProgress?.call(bytes.length, bytes.length);
    final text = await CloudHttpUtils.readResponseText(resp);
    final map = _tryDecodeJsonMap(text);
    if (resp.statusCode != HttpStatus.ok || map == null || map['ok'] != true) {
      throw _mapHttpError('上传文件至 PureCloud ', resp.statusCode, map, text);
    }
    final finalPath = '${map['full_path'] ?? ''}'.trim().isNotEmpty
        ? normalizeBridgePath('${map['full_path']}')
        : fullPath;
    return CloudDriveRemoteEntry(
      id: finalPath,
      name: p.posix.basename(finalPath),
      isFolder: false,
      size: (map['size'] as num?)?.toInt() ?? bytes.length,
      modifiedAt: DateTime.tryParse('${map['modified'] ?? ''}')?.toUtc(),
      parentId: p.posix.dirname(finalPath),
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
    final fileLen = await file.length();
    if (!allowOversizeUpload && fileLen > kMaxAutoUploadPdfBytes) {
      throw CloudOversizeFileSkippedException(
        fileName: fileName,
        fileBytes: fileLen,
      );
    }

    final fullPath = joinBridgePath(parentId, fileName);
    final baseUrl = await resolveActiveBaseUrl();
    final uri = buildBridgeUri(baseUrl, '/v1/fs/file', {
      'path': fullPath,
      'app': 'pureread',
    });

    final req = await _http
        .putUrl(uri)
        .timeout(const Duration(seconds: 20));
    _applyAuthHeaders(req);
    req.headers.set(HttpHeaders.contentTypeHeader, mimeType);
    req.contentLength = fileLen;
    req.bufferOutput = false;

    var sent = 0;
    await for (final chunk in file.openRead()) {
      req.add(chunk);
      sent += chunk.length;
      onProgress?.call(sent, fileLen);
    }

    final resp = await req.close().timeout(const Duration(minutes: 10));
    final text = await CloudHttpUtils.readResponseText(resp);
    final map = _tryDecodeJsonMap(text);
    if (resp.statusCode != HttpStatus.ok || map == null || map['ok'] != true) {
      throw _mapHttpError('流式上传大文件至 PureCloud ', resp.statusCode, map, text);
    }

    final finalPath = '${map['full_path'] ?? ''}'.trim().isNotEmpty
        ? normalizeBridgePath('${map['full_path']}')
        : fullPath;
    return CloudDriveRemoteEntry(
      id: finalPath,
      name: p.posix.basename(finalPath),
      isFolder: false,
      size: (map['size'] as num?)?.toInt() ?? fileLen,
      modifiedAt: DateTime.tryParse('${map['modified'] ?? ''}')?.toUtc(),
      parentId: p.posix.dirname(finalPath),
    );
  }

  @override
  Future<Uint8List> downloadBytes(String fileId) async {
    final cleanPath = normalizeBridgePath(fileId);
    final lower = cleanPath.toLowerCase();
    final bypassCache =
        lower.endsWith('.json') ||
        lower.endsWith('.md') ||
        lower.endsWith('.txt');
    final resp = await _sendWithFailover((base) {
      final uri = buildBridgeUri(base, '/v1/fs/file', {
        'path': cleanPath,
        if (bypassCache) 'refresh': '1',
      });
      return _http.getUrl(uri);
    }, timeout: const Duration(seconds: 60));

    if (resp.statusCode != HttpStatus.ok &&
        resp.statusCode != HttpStatus.partialContent) {
      final text = await CloudHttpUtils.readResponseText(resp);
      final map = _tryDecodeJsonMap(text);
      throw _mapHttpError('从 PureCloud 读取文件', resp.statusCode, map, text);
    }
    return CloudHttpUtils.readResponseBytes(resp);
  }

  @override
  Future<void> downloadToFile(
    String fileId,
    File destination, {
    void Function(int received, int total)? onProgress,
  }) async {
    final cleanPath = normalizeBridgePath(fileId);
    final resp = await _sendWithFailover((base) {
      final uri = buildBridgeUri(base, '/v1/fs/file', {'path': cleanPath});
      return _http.getUrl(uri);
    }, timeout: const Duration(minutes: 10));

    if (resp.statusCode != HttpStatus.ok &&
        resp.statusCode != HttpStatus.partialContent) {
      final text = await CloudHttpUtils.readResponseText(resp);
      final map = _tryDecodeJsonMap(text);
      throw _mapHttpError('从 PureCloud 下载文件', resp.statusCode, map, text);
    }
    await CloudHttpUtils.streamResponseToFile(
      resp,
      destination,
      onProgress: onProgress,
    );
  }

  @override
  Future<void> deleteEntry(String fileId) async {
    final cleanPath = normalizeBridgePath(fileId);
    final resp = await _sendWithFailover((base) {
      final uri = buildBridgeUri(base, '/v1/fs/file', {
        'path': cleanPath,
        'app': 'pureread',
      });
      return _http.deleteUrl(uri);
    });
    final text = await CloudHttpUtils.readResponseText(resp);
    if (resp.statusCode == HttpStatus.notFound) return;
    final map = _tryDecodeJsonMap(text);
    if (resp.statusCode != HttpStatus.ok) {
      final errLower = '${map?['error'] ?? text}'.toLowerCase();
      if (errLower.contains('not found') ||
          errLower.contains('notfound') ||
          errLower.contains('404')) {
        return;
      }
      throw _mapHttpError('删除 PureCloud 条目', resp.statusCode, map, text);
    }
  }

  /// 长轮询监听远端 PureRead 同步修订号变化（`/v1/sync/watch`）。
  Future<({bool changed, int revision})> watchChanges({
    required int sinceRev,
    int timeoutMs = 25000,
  }) async {
    final baseUrl = await resolveActiveBaseUrl();
    final uri = buildBridgeUri(baseUrl, '/v1/sync/watch', {
      'app': 'pureread',
      'since_rev': '$sinceRev',
      'timeout_ms': '$timeoutMs',
    });
    final reqTimeout = Duration(milliseconds: timeoutMs + 8000);
    final req = await _http
        .getUrl(uri)
        .timeout(const Duration(seconds: 10));
    _applyAuthHeaders(req);
    final resp = await req.close().timeout(reqTimeout);
    final text = await CloudHttpUtils.readResponseText(resp);
    final map = _tryDecodeJsonMap(text);
    if (resp.statusCode != HttpStatus.ok || map == null || map['ok'] != true) {
      throw _mapHttpError('监听 PureCloud 实时同步事件', resp.statusCode, map, text);
    }
    final rev = (map['revision'] as num?)?.toInt() ?? sinceRev;
    final changed = map['changed'] == true || (rev > 0 && rev != sinceRev);
    if (rev > 0) {
      _lastKnownRevision = rev;
    }
    return (changed: changed, revision: rev);
  }

  /// 按文件名关键字跨挂载点检索远端条目（`/v1/fs/search`），辅助跨端逻辑资源定位。
  Future<List<CloudDriveRemoteEntry>> searchFiles({
    required String query,
    String? mountPath,
    int limit = 20,
  }) async {
    final cleanQuery = query.trim();
    if (cleanQuery.isEmpty) return const [];
    final resp = await _sendWithFailover((base) {
      final uri = buildBridgeUri(base, '/v1/fs/search', {
        'q': cleanQuery,
        'limit': '$limit',
        if (mountPath != null && mountPath.trim().isNotEmpty)
          'path': normalizeBridgePath(mountPath),
      });
      return _http.getUrl(uri);
    });
    final text = await CloudHttpUtils.readResponseText(resp);
    final map = _tryDecodeJsonMap(text);
    if (resp.statusCode != HttpStatus.ok || map == null || map['ok'] != true) {
      return const [];
    }
    final rawItems = map['items'];
    if (rawItems is! List) return const [];
    final entries = <CloudDriveRemoteEntry>[];
    for (final raw in rawItems.whereType<Map>()) {
      final item = Map<String, dynamic>.from(raw);
      final name = '${item['name'] ?? ''}'.trim();
      final fullPath = normalizeBridgePath('${item['full_path'] ?? ''}');
      if (name.isEmpty || fullPath == '/') continue;
      final modMs = (item['modified_ms'] as num?)?.toInt();
      entries.add(
        CloudDriveRemoteEntry(
          id: fullPath,
          name: name,
          isFolder: item['is_dir'] == true,
          size: (item['size'] as num?)?.toInt() ?? 0,
          modifiedAt: modMs != null && modMs > 0
              ? DateTime.fromMillisecondsSinceEpoch(modMs, isUtc: true)
              : DateTime.tryParse('${item['modified'] ?? ''}')?.toUtc(),
          parentId: p.posix.dirname(fullPath),
        ),
      );
    }
    return entries;
  }

  /// 通知 PureCloud 中枢广播一次 `pureread` 修订号递增（`POST /v1/sync/notify`）。
  Future<int?> notifyChanged({String? sourceDevice}) async {
    try {
      final payload = utf8.encode(
        jsonEncode({
          'app': 'pureread',
          if (sourceDevice != null && sourceDevice.trim().isNotEmpty)
            'source_device': sourceDevice.trim(),
        }),
      );
      final resp = await _sendWithFailover(
        (base) => _http.postUrl(Uri.parse('$base/v1/sync/notify')),
        contentType: 'application/json',
        bodyBytes: payload,
        timeout: const Duration(seconds: 8),
      );
      final text = await CloudHttpUtils.readResponseText(resp);
      final map = _tryDecodeJsonMap(text);
      if (resp.statusCode == HttpStatus.ok &&
          map != null &&
          map['ok'] == true) {
        final rev = (map['revision'] as num?)?.toInt();
        if (rev != null) _lastKnownRevision = rev;
        return rev;
      }
    } catch (_) {
      // 容忍旧版未升级 notify 端点的桥接服务，PUT /v1/fs/file?app=pureread 本身也会触发自增
    }
    return null;
  }

  @override
  void close() {
    _client?.close(force: true);
    _client = null;
  }
}
