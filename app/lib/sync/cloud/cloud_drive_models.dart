import 'dart:convert';

import 'package:flutter/foundation.dart';

/// 单文件自动上传体积红线：200 MB（大于 200 MB 的本地 PDF 自动同步时跳过原件，仅同步轻量元数据与知识点）。
const int kMaxAutoUploadPdfBytes = 200 * 1024 * 1024;

/// Pure 系列跨四端统一顶层共享目录名称（注意中间带一个半角空格）。
const String kPureSeriesRootFolderName = 'Pure Series';

/// Pure 系列在 `Pure Series` 下固定自动创建的三端应用子目录名称。
const List<String> kPureSeriesAppFolderNames = [
  'PureView',
  'PureRead',
  'PureNote',
];

/// 三大网盘（Google / 夸克 / 阿里）独立直连默认同步目录。
const String kDefaultDirectCloudSyncFolder = 'Pure Series/PureRead';

/// PureCloud 跨端统一实时同步默认桥接目录。
const String kDefaultPureCloudSyncFolder = '/gdrive/Pure Series/PureRead';

/// PureCloud 支持一键切换的三大网盘桥接同步目录预设。
const List<({String syncFolder, String label})> kPureCloudMountPresets = [
  (syncFolder: '/gdrive/Pure Series/PureRead', label: 'Google 网盘'),
  (syncFolder: '/quark/Pure Series/PureRead', label: '夸克网盘'),
  (syncFolder: '/aliyun/Pure Series/PureRead', label: '阿里云盘'),
];

/// 支持的云同步服务商（首推电脑端 PureCloud 实时联动中枢，同时支持三大网盘直连）。
enum CloudDriveProvider {
  pureCloud(
    code: 'pure_cloud',
    label: 'PureCloud 实时联动',
    shortLabel: 'PureCloud',
    secretSlot: 'cloud_purecloud_v1',
  ),
  googleDrive(
    code: 'google_drive',
    label: 'Google 网盘',
    shortLabel: 'Google',
    secretSlot: 'cloud_google_drive_v1',
  ),
  quarkDrive(
    code: 'quark_drive',
    label: '夸克网盘',
    shortLabel: '夸克',
    secretSlot: 'cloud_quark_drive_v1',
  ),
  aliyunDrive(
    code: 'aliyun_drive',
    label: '阿里云盘',
    shortLabel: '阿里',
    secretSlot: 'cloud_aliyun_drive_v1',
  );

  const CloudDriveProvider({
    required this.code,
    required this.label,
    required this.shortLabel,
    required this.secretSlot,
  });

  final String code;
  final String label;
  final String shortLabel;
  final String secretSlot;

  static CloudDriveProvider? tryFromCode(String? raw) {
    final clean = (raw ?? '').trim().toLowerCase();
    for (final p in values) {
      if (p.code == clean) return p;
    }
    return null;
  }

  static CloudDriveProvider fromCode(String? raw) =>
      tryFromCode(raw) ?? CloudDriveProvider.pureCloud;
}

/// 同步方向模式。
enum CloudSyncMode {
  bidirectional('bidirectional', '双向智能同步'),
  pushLocal('push_local', '上传本机到网盘'),
  pullRemote('pull_remote', '从网盘拉取合并');

  const CloudSyncMode(this.code, this.label);

  final String code;
  final String label;
}

/// 阿里云盘空间选择：资源库（默认，在官方 App「文件」页直观可见）或备份盘。
enum AliyunDriveScope {
  resource('resource', '资源库'),
  backup('backup', '备份盘');

  const AliyunDriveScope(this.code, this.label);

  final String code;
  final String label;

  static AliyunDriveScope fromCode(String? raw) {
    final clean = (raw ?? '').trim().toLowerCase();
    for (final s in values) {
      if (s.code == clean) return s;
    }
    return AliyunDriveScope.resource;
  }
}

/// 规范化多级同步文件夹路径（允许 `/` 多级子目录，保留段内单个合法空格如 `Pure Series`，剥离危险字符与 `..` 段）。
String normalizeCloudFolderPath(
  String raw, {
  required String fallback,
  bool preserveLeadingSlash = false,
}) {
  final replaced = raw.trim().replaceAll('\\', '/');
  final hasLeadingSlash = replaced.startsWith('/');
  final segments = <String>[];
  for (final part in replaced.split('/')) {
    final clean = part.replaceAll(RegExp(r'[:*?"<>|]'), '').trim();
    if (clean.isEmpty || clean == '.' || clean == '..') continue;
    segments.add(clean);
  }
  if (segments.isEmpty) return fallback;
  final joined = segments.join('/');
  return (preserveLeadingSlash && hasLeadingSlash) ? '/$joined' : joined;
}

/// 将历史旧默认路径（如 `'pureread'`、无空格 `'PureSeries/PureRead'`、`'/gdrive/PureSeries/PureRead'`）
/// 平滑迁移升级为统一的带空格 `'Pure Series/PureRead'` 或 `'/<mount>/Pure Series/PureRead'`。
String migrateLegacySyncFolderPath(
  String raw, {
  required bool isPureCloud,
}) {
  final normalized = normalizeCloudFolderPath(
    raw,
    fallback: isPureCloud
        ? kDefaultPureCloudSyncFolder
        : kDefaultDirectCloudSyncFolder,
    preserveLeadingSlash: isPureCloud,
  );
  final segs = normalized.split('/').where((s) => s.isNotEmpty).toList();
  if (segs.isEmpty) {
    return isPureCloud
        ? kDefaultPureCloudSyncFolder
        : kDefaultDirectCloudSyncFolder;
  }

  if (isPureCloud) {
    var mount = 'gdrive';
    var rest = segs;
    final firstLower = segs.first.toLowerCase();
    if (firstLower != 'pure series' &&
        firstLower != 'pureseries' &&
        firstLower != 'pureread') {
      mount = segs.first;
      rest = segs.sublist(1);
    }
    if (rest.isEmpty ||
        (rest.length == 1 && rest.first.toLowerCase() == 'pureread')) {
      return '/$mount/$kDefaultDirectCloudSyncFolder';
    }
    if (rest.first.toLowerCase() == 'pureseries') {
      final upgraded = <String>[
        kPureSeriesRootFolderName,
        ...rest.sublist(1),
      ];
      if (upgraded.length == 1) upgraded.add('PureRead');
      return '/$mount/${upgraded.join('/')}';
    }
    return '/$mount/${rest.join('/')}';
  } else {
    if (segs.length == 1 && segs.first.toLowerCase() == 'pureread') {
      return kDefaultDirectCloudSyncFolder;
    }
    if (segs.first.toLowerCase() == 'pureseries') {
      final upgraded = <String>[
        kPureSeriesRootFolderName,
        ...segs.sublist(1),
      ];
      if (upgraded.length == 1) upgraded.add('PureRead');
      return upgraded.join('/');
    }
    return segs.join('/');
  }
}

/// 网盘远端目录/文件条目统一表示。
@immutable
class CloudDriveRemoteEntry {
  const CloudDriveRemoteEntry({
    required this.id,
    required this.name,
    required this.isFolder,
    this.size = 0,
    this.modifiedAt,
    this.md5 = '',
    this.parentId = '',
  });

  final String id;
  final String name;
  final bool isFolder;
  final int size;
  final DateTime? modifiedAt;
  final String md5;
  final String parentId;
}

/// 已连接网盘的账号与存储空间摘要。
@immutable
class CloudDriveAccountInfo {
  const CloudDriveAccountInfo({
    required this.provider,
    required this.displayName,
    this.accountId = '',
    this.usedBytes = 0,
    this.totalBytes = 0,
    this.driveId = '',
  });

  final CloudDriveProvider provider;
  final String displayName;
  final String accountId;
  final int usedBytes;
  final int totalBytes;
  final String driveId;

  String get quotaLabel {
    if (totalBytes <= 0) return '';
    return '${formatCloudBytes(usedBytes)} / ${formatCloudBytes(totalBytes)}';
  }
}

String formatCloudBytes(int bytes) {
  if (bytes <= 0) return '0 B';
  const units = ['B', 'KB', 'MB', 'GB', 'TB'];
  var value = bytes.toDouble();
  var idx = 0;
  while (value >= 1024 && idx < units.length - 1) {
    value /= 1024;
    idx++;
  }
  return idx == 0
      ? '${value.round()} B'
      : '${value.toStringAsFixed(1)} ${units[idx]}';
}

/// 单个网盘的加密凭证集合（仅存储在 SecretStore 加密槽位中，绝不写入 settings.json 明文）。
@immutable
class CloudDriveCredentials {
  const CloudDriveCredentials({
    required this.provider,
    this.clientId = '',
    this.clientSecret = '',
    this.refreshToken = '',
    this.accessToken = '',
    this.accessTokenExpiresAt,
    this.cookie = '',
    this.driveId = '',
    this.aliyunScope = AliyunDriveScope.resource,
    this.oauthTokenUrl = '',
    this.accountName = '',
    this.endpoint = '',
    this.lanEndpoint = '',
    this.tsEndpoint = '',
    this.localEndpoint = '',
    this.bridgeToken = '',
    this.syncFolder = kDefaultPureCloudSyncFolder,
  });

  final CloudDriveProvider provider;
  final String clientId;
  final String clientSecret;
  final String refreshToken;
  final String accessToken;
  final DateTime? accessTokenExpiresAt;
  final String cookie;
  final String driveId;
  final AliyunDriveScope aliyunScope;
  final String oauthTokenUrl;
  final String accountName;

  // PureCloud :5245 实时联动桥接专属字段
  final String endpoint;
  final String lanEndpoint;
  final String tsEndpoint;
  final String localEndpoint;
  final String bridgeToken;
  final String syncFolder;

  String get normalizedPureCloudSyncFolder =>
      migrateLegacySyncFolderPath(syncFolder, isPureCloud: true);

  bool get hasUsableAuth {
    switch (provider) {
      case CloudDriveProvider.pureCloud:
        return bridgeToken.trim().isNotEmpty &&
            (endpoint.trim().isNotEmpty ||
                localEndpoint.trim().isNotEmpty ||
                lanEndpoint.trim().isNotEmpty ||
                tsEndpoint.trim().isNotEmpty);
      case CloudDriveProvider.googleDrive:
        return accessToken.trim().isNotEmpty ||
            (refreshToken.trim().isNotEmpty && clientId.trim().isNotEmpty);
      case CloudDriveProvider.aliyunDrive:
        return accessToken.trim().isNotEmpty ||
            (refreshToken.trim().isNotEmpty &&
                ((clientId.trim().isNotEmpty &&
                        clientSecret.trim().isNotEmpty) ||
                    oauthTokenUrl.trim().isNotEmpty));
      case CloudDriveProvider.quarkDrive:
        return cookie.trim().isNotEmpty;
    }
  }

  bool get isAccessTokenFresh {
    if (accessToken.trim().isEmpty) return false;
    final exp = accessTokenExpiresAt;
    if (exp == null) return true;
    // 提前 90 秒刷新，避免传输中途过期
    return DateTime.now().toUtc().isBefore(
      exp.toUtc().subtract(const Duration(seconds: 90)),
    );
  }

  /// 返回需在异常消息中脱敏的敏感字符串集合。
  List<String> sensitiveValues() {
    final values = <String>[];
    for (final s in [
      clientSecret,
      refreshToken,
      accessToken,
      cookie,
      bridgeToken,
    ]) {
      final clean = s.trim();
      if (clean.length >= 6) values.add(clean);
    }
    return values;
  }

  CloudDriveCredentials copyWith({
    String? clientId,
    String? clientSecret,
    String? refreshToken,
    String? accessToken,
    DateTime? accessTokenExpiresAt,
    bool clearAccessTokenExpiresAt = false,
    String? cookie,
    String? driveId,
    AliyunDriveScope? aliyunScope,
    String? oauthTokenUrl,
    String? accountName,
    String? endpoint,
    String? lanEndpoint,
    String? tsEndpoint,
    String? localEndpoint,
    String? bridgeToken,
    String? syncFolder,
  }) => CloudDriveCredentials(
    provider: provider,
    clientId: clientId ?? this.clientId,
    clientSecret: clientSecret ?? this.clientSecret,
    refreshToken: refreshToken ?? this.refreshToken,
    accessToken: accessToken ?? this.accessToken,
    accessTokenExpiresAt: clearAccessTokenExpiresAt
        ? null
        : (accessTokenExpiresAt ?? this.accessTokenExpiresAt),
    cookie: cookie ?? this.cookie,
    driveId: driveId ?? this.driveId,
    aliyunScope: aliyunScope ?? this.aliyunScope,
    oauthTokenUrl: oauthTokenUrl ?? this.oauthTokenUrl,
    accountName: accountName ?? this.accountName,
    endpoint: endpoint ?? this.endpoint,
    lanEndpoint: lanEndpoint ?? this.lanEndpoint,
    tsEndpoint: tsEndpoint ?? this.tsEndpoint,
    localEndpoint: localEndpoint ?? this.localEndpoint,
    bridgeToken: bridgeToken ?? this.bridgeToken,
    syncFolder: syncFolder ?? this.syncFolder,
  );

  Map<String, dynamic> toJson() => {
    'provider': provider.code,
    if (clientId.trim().isNotEmpty) 'clientId': clientId.trim(),
    if (clientSecret.trim().isNotEmpty) 'clientSecret': clientSecret.trim(),
    if (refreshToken.trim().isNotEmpty) 'refreshToken': refreshToken.trim(),
    if (accessToken.trim().isNotEmpty) 'accessToken': accessToken.trim(),
    if (accessTokenExpiresAt != null)
      'accessTokenExpiresAt': accessTokenExpiresAt!.toUtc().toIso8601String(),
    if (cookie.trim().isNotEmpty) 'cookie': cookie.trim(),
    if (driveId.trim().isNotEmpty) 'driveId': driveId.trim(),
    'aliyunScope': aliyunScope.code,
    if (oauthTokenUrl.trim().isNotEmpty) 'oauthTokenUrl': oauthTokenUrl.trim(),
    if (accountName.trim().isNotEmpty) 'accountName': accountName.trim(),
    if (endpoint.trim().isNotEmpty) 'endpoint': endpoint.trim(),
    if (lanEndpoint.trim().isNotEmpty) 'lanEndpoint': lanEndpoint.trim(),
    if (tsEndpoint.trim().isNotEmpty) 'tsEndpoint': tsEndpoint.trim(),
    if (localEndpoint.trim().isNotEmpty) 'localEndpoint': localEndpoint.trim(),
    if (bridgeToken.trim().isNotEmpty) 'bridgeToken': bridgeToken.trim(),
    if (provider == CloudDriveProvider.pureCloud &&
        syncFolder.trim().isNotEmpty)
      'syncFolder': normalizedPureCloudSyncFolder,
  };

  factory CloudDriveCredentials.fromJson(
    Map<String, dynamic> map, {
    CloudDriveProvider? fallbackProvider,
  }) {
    final provider =
        CloudDriveProvider.tryFromCode('${map['provider'] ?? ''}') ??
        fallbackProvider ??
        CloudDriveProvider.pureCloud;
    final rawSyncFolder = '${map['syncFolder'] ?? ''}'.trim();
    return CloudDriveCredentials(
      provider: provider,
      clientId: '${map['clientId'] ?? ''}'.trim(),
      clientSecret: '${map['clientSecret'] ?? ''}'.trim(),
      refreshToken: '${map['refreshToken'] ?? ''}'.trim(),
      accessToken: '${map['accessToken'] ?? ''}'.trim(),
      accessTokenExpiresAt: DateTime.tryParse(
        '${map['accessTokenExpiresAt'] ?? ''}',
      ),
      cookie: '${map['cookie'] ?? ''}'.trim(),
      driveId: '${map['driveId'] ?? ''}'.trim(),
      aliyunScope: AliyunDriveScope.fromCode('${map['aliyunScope'] ?? ''}'),
      oauthTokenUrl: '${map['oauthTokenUrl'] ?? ''}'.trim(),
      accountName: '${map['accountName'] ?? ''}'.trim(),
      endpoint: '${map['endpoint'] ?? ''}'.trim(),
      lanEndpoint: '${map['lanEndpoint'] ?? ''}'.trim(),
      tsEndpoint: '${map['tsEndpoint'] ?? ''}'.trim(),
      localEndpoint: '${map['localEndpoint'] ?? ''}'.trim(),
      bridgeToken: '${map['bridgeToken'] ?? ''}'.trim(),
      syncFolder: rawSyncFolder.isEmpty
          ? kDefaultPureCloudSyncFolder
          : rawSyncFolder,
    );
  }
}

/// 持久化在 pureread_settings.json 中的非敏感网盘同步配置。
@immutable
class CloudDriveSyncConfig {
  static const String defaultRootFolderName = kDefaultDirectCloudSyncFolder;

  const CloudDriveSyncConfig({
    this.activeProvider = CloudDriveProvider.pureCloud,
    this.rootFolderName = defaultRootFolderName,
    this.autoSyncEnabled = false,
    this.syncPdfFiles = true,
    this.lastSyncAt,
    this.lastSyncSummary = '',
    this.lastAccountName = '',
  });

  final CloudDriveProvider activeProvider;
  final String rootFolderName;
  final bool autoSyncEnabled;
  final bool syncPdfFiles;
  final DateTime? lastSyncAt;
  final String lastSyncSummary;
  final String lastAccountName;

  /// 支持多级相对路径（默认 `Pure Series/PureRead`，自动兼容迁移旧版 `pureread` / `PureSeries/PureRead`）。
  String get normalizedFolderName =>
      migrateLegacySyncFolderPath(rootFolderName, isPureCloud: false);

  CloudDriveSyncConfig copyWith({
    CloudDriveProvider? activeProvider,
    String? rootFolderName,
    bool? autoSyncEnabled,
    bool? syncPdfFiles,
    DateTime? lastSyncAt,
    bool clearLastSyncAt = false,
    String? lastSyncSummary,
    String? lastAccountName,
  }) => CloudDriveSyncConfig(
    activeProvider: activeProvider ?? this.activeProvider,
    rootFolderName: rootFolderName ?? this.rootFolderName,
    autoSyncEnabled: autoSyncEnabled ?? this.autoSyncEnabled,
    syncPdfFiles: syncPdfFiles ?? this.syncPdfFiles,
    lastSyncAt: clearLastSyncAt ? null : (lastSyncAt ?? this.lastSyncAt),
    lastSyncSummary: lastSyncSummary ?? this.lastSyncSummary,
    lastAccountName: lastAccountName ?? this.lastAccountName,
  );

  Map<String, dynamic> toJson() => {
    'activeProvider': activeProvider.code,
    'rootFolderName': normalizedFolderName,
    'autoSyncEnabled': autoSyncEnabled,
    'syncPdfFiles': syncPdfFiles,
    'lastSyncAt': lastSyncAt?.toUtc().toIso8601String(),
    'lastSyncSummary': lastSyncSummary,
    'lastAccountName': lastAccountName,
  };

  factory CloudDriveSyncConfig.fromJson(Map<String, dynamic>? map) {
    if (map == null) return const CloudDriveSyncConfig();
    final rawFolder = '${map['rootFolderName'] ?? defaultRootFolderName}'
        .trim();
    final migratedFolder = migrateLegacySyncFolderPath(
      rawFolder,
      isPureCloud: false,
    );
    return CloudDriveSyncConfig(
      activeProvider: CloudDriveProvider.fromCode(
        '${map['activeProvider'] ?? ''}',
      ),
      rootFolderName: migratedFolder,
      autoSyncEnabled: map['autoSyncEnabled'] == true,
      syncPdfFiles: map['syncPdfFiles'] != false,
      lastSyncAt: DateTime.tryParse('${map['lastSyncAt'] ?? ''}'),
      lastSyncSummary: '${map['lastSyncSummary'] ?? ''}'.trim(),
      lastAccountName: '${map['lastAccountName'] ?? ''}'.trim(),
    );
  }
}

/// 同步执行中的实时进度快照。
@immutable
class CloudSyncProgress {
  const CloudSyncProgress({
    required this.stage,
    required this.progress,
    this.detail = '',
    this.completedItems = 0,
    this.totalItems = 0,
  });

  final String stage;
  final double progress;
  final String detail;
  final int completedItems;
  final int totalItems;
}

/// 单次网盘同步结果报告。
@immutable
class CloudSyncReport {
  const CloudSyncReport({
    required this.provider,
    required this.folderName,
    required this.mode,
    required this.uploadedBooks,
    required this.downloadedBooks,
    required this.mergedBooks,
    required this.skippedBooks,
    required this.deletedLocalBooks,
    required this.deletedRemoteBooks,
    required this.syncedKnowledgePoints,
    required this.finishedAt,
    required this.elapsedMs,
    this.skippedLargePdfBooks = 0,
    this.workspaceUpdated = false,
    this.workspacePushed = false,
    this.globalReadingUpdated = false,
    this.remoteReadingJumps = const {},
  });

  final CloudDriveProvider provider;
  final String folderName;
  final CloudSyncMode mode;
  final int uploadedBooks;
  final int downloadedBooks;
  final int mergedBooks;
  final int skippedBooks;
  final int deletedLocalBooks;
  final int deletedRemoteBooks;
  final int syncedKnowledgePoints;
  final DateTime finishedAt;
  final int elapsedMs;
  final int skippedLargePdfBooks;
  final bool workspaceUpdated;
  final bool workspacePushed;
  final bool globalReadingUpdated;

  /// 记录本次因远端 `lastReadAt` 更新而推进页码的书籍：`bookId -> (page, chapterId)`。
  final Map<String, ({int page, String chapterId})> remoteReadingJumps;

  bool get hasChanges =>
      uploadedBooks > 0 ||
      downloadedBooks > 0 ||
      mergedBooks > 0 ||
      deletedLocalBooks > 0 ||
      deletedRemoteBooks > 0 ||
      workspaceUpdated ||
      workspacePushed ||
      globalReadingUpdated;

  bool get hasLocalMutations =>
      downloadedBooks > 0 ||
      mergedBooks > 0 ||
      deletedLocalBooks > 0 ||
      workspaceUpdated ||
      globalReadingUpdated;

  bool get hasRemoteMutations =>
      uploadedBooks > 0 ||
      mergedBooks > 0 ||
      deletedRemoteBooks > 0 ||
      workspacePushed;

  String toConciseSummary() {
    final parts = <String>[];
    if (uploadedBooks > 0) parts.add('上传 $uploadedBooks 本');
    if (downloadedBooks > 0) parts.add('拉取 $downloadedBooks 本');
    if (mergedBooks > 0) parts.add('合并更新 $mergedBooks 本');
    if (deletedLocalBooks > 0) parts.add('本地清理 $deletedLocalBooks 本');
    if (deletedRemoteBooks > 0) parts.add('云端清理 $deletedRemoteBooks 本');
    if (workspaceUpdated || workspacePushed) parts.add('问答与偏好已同步');
    if (skippedLargePdfBooks > 0) {
      parts.add('$skippedLargePdfBooks 本超大PDF仅同步要点');
    }
    if (parts.isEmpty) {
      return '已是最新（共 $skippedBooks 本资料，$syncedKnowledgePoints 条知识点）';
    }
    return '${parts.join(' · ')}（共 $syncedKnowledgePoints 条知识点）';
  }
}

/// 统一网盘异常类型（内置友好中文错误信息与鉴权失效标记）。
class CloudSyncException implements Exception {
  const CloudSyncException(
    this.message, {
    this.isAuthError = false,
    this.statusCode,
  });

  final String message;
  final bool isAuthError;
  final int? statusCode;

  @override
  String toString() => message;
}

/// 当本地 PDF 超过 200 MB 自动上传体积上限时抛出的受控跳过标记异常。
class CloudOversizeFileSkippedException extends CloudSyncException {
  const CloudOversizeFileSkippedException({
    required this.fileName,
    required this.fileBytes,
    this.limitBytes = kMaxAutoUploadPdfBytes,
  }) : super('文件《$fileName》超过 200 MB 自动上传上限，已仅同步元数据与知识点。');

  final String fileName;
  final int fileBytes;
  final int limitBytes;
}

/// PureCloud 跨四端统一 `cgbridge://connect?...` 配对码编解码器。
abstract final class PureCloudPairingCodec {
  static const String schemePrefix = 'cgbridge://';

  static String _cleanHttpOrigin(String? raw) {
    var text = (raw ?? '').trim();
    if (text.isEmpty) return '';
    if (!text.contains('://')) {
      text = 'http://$text';
    }
    final uri = Uri.tryParse(text);
    if (uri == null || uri.host.trim().isEmpty) return '';
    return text.replaceAll(RegExp(r'/+$'), '');
  }

  /// 解析 `cgbridge://connect?endpoint=...&token=...&lan_endpoint=...&ts_endpoint=...&local_endpoint=...&pureread_root=...`
  static CloudDriveCredentials parse(String rawInput) {
    final trimmed = rawInput.trim();
    if (trimmed.isEmpty) {
      throw const FormatException('请粘贴 PureCloud 配对连接码（cgbridge://connect?...）。');
    }
    // 允许从包含前后说明文字的多行剪贴板中提取 cgbridge:// URI
    final match = RegExp(r'cgbridge://[^\s"<>]+', caseSensitive: false)
        .firstMatch(trimmed);
    final uriText = match?.group(0) ?? trimmed;
    final uri = Uri.tryParse(uriText);
    if (uri == null || uri.scheme.toLowerCase() != 'cgbridge') {
      throw const FormatException(
        '连接码格式不正确，请粘贴电脑端 PureCloud 生成的 cgbridge:// 连接码。',
      );
    }

    final q = uri.queryParameters;
    final token = (q['token'] ?? q['bridge_token'] ?? '').trim();
    if (token.isEmpty) {
      throw const FormatException('PureCloud 连接码缺少安全令牌 (token)。');
    }

    final lanEp = _cleanHttpOrigin(q['lan_endpoint']);
    final tsEp = _cleanHttpOrigin(q['ts_endpoint'] ?? q['tailscale_endpoint']);
    final localEp = _cleanHttpOrigin(q['local_endpoint']);
    var primaryEp = _cleanHttpOrigin(q['endpoint']);
    if (primaryEp.isEmpty) {
      primaryEp = lanEp.isNotEmpty
          ? lanEp
          : (tsEp.isNotEmpty ? tsEp : localEp);
    }
    if (primaryEp.isEmpty && lanEp.isEmpty && tsEp.isEmpty && localEp.isEmpty) {
      throw const FormatException('PureCloud 连接码未包含有效的服务地址 (endpoint)。');
    }

    final explicitReadRoot = (q['pureread_root'] ?? '').trim();
    final syncRoot = (q['sync_root'] ?? '').trim();
    String resolvedFolder = kDefaultPureCloudSyncFolder;
    if (explicitReadRoot.isNotEmpty) {
      resolvedFolder = explicitReadRoot;
    } else if (syncRoot.isNotEmpty) {
      final cleanSyncRoot = syncRoot.replaceAll(RegExp(r'/+$'), '');
      resolvedFolder = '$cleanSyncRoot/PureRead';
    }
    resolvedFolder = migrateLegacySyncFolderPath(
      resolvedFolder,
      isPureCloud: true,
    );

    return CloudDriveCredentials(
      provider: CloudDriveProvider.pureCloud,
      endpoint: primaryEp,
      lanEndpoint: lanEp,
      tsEndpoint: tsEp,
      localEndpoint: localEp,
      bridgeToken: token,
      syncFolder: resolvedFolder,
      accountName: 'PureCloud 实时中枢',
    );
  }

  /// 生成标准 `cgbridge://connect?...` 连接码，方便跨设备复制粘贴。
  static String encode(CloudDriveCredentials creds) {
    final params = <String, String>{
      if (creds.endpoint.trim().isNotEmpty) 'endpoint': creds.endpoint.trim(),
      'token': creds.bridgeToken.trim(),
      if (creds.lanEndpoint.trim().isNotEmpty)
        'lan_endpoint': creds.lanEndpoint.trim(),
      if (creds.tsEndpoint.trim().isNotEmpty)
        'ts_endpoint': creds.tsEndpoint.trim(),
      if (creds.localEndpoint.trim().isNotEmpty)
        'local_endpoint': creds.localEndpoint.trim(),
      'pureread_root': creds.normalizedPureCloudSyncFolder,
    };
    return Uri(
      scheme: 'cgbridge',
      host: 'connect',
      queryParameters: params,
    ).toString();
  }
}

/// 跨设备快速迁移网盘连接配置编解码器：
/// 同时支持 `pureread-cloud://v1/...` 与 Pure 系列统一的 `cgbridge://connect?...` 连接码！
abstract final class CloudConfigTransferCodec {
  static const String prefix = 'pureread-cloud://v1/';

  static String encode({
    required CloudDriveCredentials credentials,
    required String rootFolderName,
  }) {
    if (credentials.provider == CloudDriveProvider.pureCloud) {
      return PureCloudPairingCodec.encode(credentials);
    }
    final payload = {
      'v': 1,
      'folder': rootFolderName.trim().isEmpty
          ? CloudDriveSyncConfig.defaultRootFolderName
          : rootFolderName.trim(),
      'credentials': credentials.toJson(),
    };
    final encoded = base64UrlEncode(utf8.encode(jsonEncode(payload)));
    return '$prefix$encoded';
  }

  static ({CloudDriveCredentials credentials, String rootFolderName}) decode(
    String rawText,
  ) {
    final clean = rawText.trim();
    if (clean.toLowerCase().contains('cgbridge://')) {
      final creds = PureCloudPairingCodec.parse(clean);
      return (
        credentials: creds,
        rootFolderName: creds.normalizedPureCloudSyncFolder,
      );
    }
    if (!clean.startsWith(prefix)) {
      throw const FormatException(
        '配置格式不正确，请粘贴 cgbridge:// 连接码或从另一台 PureRead 复制的同步配置码。',
      );
    }
    final b64 = clean.substring(prefix.length).trim();
    try {
      final padded = base64Url.normalize(b64);
      final jsonStr = utf8.decode(base64Url.decode(padded));
      final map = jsonDecode(jsonStr);
      if (map is! Map || map['credentials'] is! Map) {
        throw const FormatException('同步配置码内容不完整。');
      }
      final creds = CloudDriveCredentials.fromJson(
        Map<String, dynamic>.from(map['credentials'] as Map),
      );
      final folder =
          '${map['folder'] ?? CloudDriveSyncConfig.defaultRootFolderName}'
              .trim();
      return (
        credentials: creds,
        rootFolderName: folder.isEmpty
            ? CloudDriveSyncConfig.defaultRootFolderName
            : folder,
      );
    } on FormatException {
      rethrow;
    } catch (_) {
      throw const FormatException('同步配置码解析失败，请确认是否完整复制。');
    }
  }
}
