import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../../data/pureread_db.dart';
import '../../secrets/secret_store.dart';
import 'aliyun_drive_client.dart';
import 'cloud_drive_models.dart';
import 'cloud_drive_provider.dart';
import 'cloud_sync_engine.dart';
import 'google_drive_client.dart';
import 'pure_cloud_drive_client.dart';
import 'quark_drive_client.dart';

typedef CloudDriveClientFactory =
    CloudDriveClient Function(
      CloudDriveCredentials credentials,
      CredentialsUpdatedCallback onCredentialsUpdated,
    );

/// 应用级多端实时云同步管理器：
/// - 支持电脑端 PureCloud `:5245` 实时联动中枢（默认 `/gdrive/Pure Series/PureRead`）与
///   夸克网盘 / 阿里云盘 / Google 网盘独立直连（默认 `Pure Series/PureRead`），统一自动创建
///   `Pure Series/{PureView, PureRead, PureNote}` 目录树；
/// - PureCloud 模式启用 1.5s 快速防抖增量上推 + `/v1/sync/watch` 亚秒级长轮询唤醒；
/// - 三大网盘独立直连模式同样启用 1.5s 防抖自动上推 + 前台 20s 轻量 `manifest.json` 巡检与切回前台即刻拉取；
/// - 合并落库后自动触发全局 UI 热刷新及阅读器实时页码跳转。
class CloudSyncManager extends ChangeNotifier {
  CloudSyncManager({
    required this.db,
    required this.booksStorageDir,
    required this.secrets,
    required CloudDriveSyncConfig initialConfig,
    required this.onPersistConfig,
    required this.onLocalDataMutated,
    this.localAppearanceProvider,
    this.onAppearanceMerged,
    this.onRemoteReadingJump,
    this.enableBackgroundWatch = true,
    this.directPollInterval = const Duration(seconds: 20),
    bool? enableDirectPollingOverride,
    CloudDriveClientFactory? clientFactory,
    String? deviceName,
  }) : _config = initialConfig,
       _clientFactory = clientFactory ?? defaultClientFactory,
       _enableDirectPolling =
           enableDirectPollingOverride ??
           (clientFactory == null ||
               identical(clientFactory, defaultClientFactory)),
       _engine = CloudSyncEngine(
         db: db,
         booksStorageDir: booksStorageDir,
         deviceName: deviceName,
       );

  static CloudDriveClient defaultClientFactory(
    CloudDriveCredentials credentials,
    CredentialsUpdatedCallback onCredentialsUpdated,
  ) {
    switch (credentials.provider) {
      case CloudDriveProvider.pureCloud:
        return PureCloudDriveClient(
          credentials: credentials,
          onCredentialsUpdated: onCredentialsUpdated,
        );
      case CloudDriveProvider.googleDrive:
        return GoogleDriveClient(
          credentials: credentials,
          onCredentialsUpdated: onCredentialsUpdated,
        );
      case CloudDriveProvider.aliyunDrive:
        return AliyunDriveClient(
          credentials: credentials,
          onCredentialsUpdated: onCredentialsUpdated,
        );
      case CloudDriveProvider.quarkDrive:
        return QuarkDriveClient(
          credentials: credentials,
          onCredentialsUpdated: onCredentialsUpdated,
        );
    }
  }

  final PureReadDb db;
  final Directory booksStorageDir;
  final SecretStore secrets;
  final Future<void> Function(CloudDriveSyncConfig config) onPersistConfig;
  final VoidCallback onLocalDataMutated;
  final Map<String, dynamic> Function()? localAppearanceProvider;
  final void Function(Map<String, dynamic> updatedAppearance)?
  onAppearanceMerged;
  final void Function(String bookId, int page, String chapterId)?
  onRemoteReadingJump;
  final bool enableBackgroundWatch;
  final Duration directPollInterval;
  final bool _enableDirectPolling;
  final CloudDriveClientFactory _clientFactory;
  final CloudSyncEngine _engine;

  CloudDriveSyncConfig _config;
  final Map<CloudDriveProvider, CloudDriveCredentials> _credentialsCache = {};
  final Map<CloudDriveProvider, CloudDriveAccountInfo> _accountCache = {};

  bool _loaded = false;
  bool _metadataSyncing = false;
  bool _manualSyncing = false;
  bool _verifying = false;
  bool _hasCompletedInitialSync = false;
  CloudSyncProgress? _progress;
  CloudSyncReport? _lastReport;
  String? _lastError;
  CloudSyncCancelToken? _cancelToken;
  Timer? _autoSyncTimer;
  bool _pendingAutoSync = false;
  bool _disposed = false;
  Future<void>? _activeSilentSyncFuture;

  // 后台原书 PDF 慢车道队列（与亚秒级元数据快车道彻底解耦）
  final Map<String, PendingPdfTransfer> _pendingPdfQueue = {};
  final Set<String> _inFlightPdfKeys = {};
  bool _pdfWorkerRunning = false;
  Future<void>? _activePdfWorkerFuture;
  String? _currentPdfTransferLabel;

  // PureCloud /v1/sync/watch 实时监听状态
  bool _appInForeground = true;
  bool _watchLoopActive = false;
  int _watchGeneration = 0;
  int _lastWatchedRevision = 0;
  int _lastOwnPushedRevision = -1;
  PureCloudDriveClient? _activeWatchClient;
  Timer? _watchRetryTimer;
  Completer<void>? _watchRetryCompleter;
  Timer? _watchTriggerTimer;

  // 直连网盘与混用模式前台轻量巡检状态
  Timer? _directPollTimer;
  bool _directPollActive = false;
  bool _checkingDirectRemote = false;

  CloudDriveSyncConfig get config => _config;
  CloudDriveProvider get activeProvider => _config.activeProvider;
  bool get isLoaded => _loaded;
  bool get isSyncing => _metadataSyncing || _manualSyncing;
  bool get isSilentSyncing => _metadataSyncing && !_manualSyncing;
  bool get isManualSyncing => _manualSyncing;
  bool get isTransferringPdfInBackground => _pdfWorkerRunning;
  String? get backgroundPdfTransferLabel => _currentPdfTransferLabel;
  bool get isVerifying => _verifying;
  bool get isRealtimeWatchActive => _watchLoopActive;
  bool get isDirectPollActive => _directPollActive;
  int get lastWatchedRevision => _lastWatchedRevision;
  CloudSyncProgress? get progress => _progress;
  CloudSyncReport? get lastReport => _lastReport;
  String? get lastError => _lastError;

  CloudDriveCredentials credentialsFor(CloudDriveProvider provider) =>
      _credentialsCache[provider] ?? CloudDriveCredentials(provider: provider);

  CloudDriveCredentials get activeCredentials => credentialsFor(activeProvider);

  CloudDriveAccountInfo? accountInfoFor(CloudDriveProvider provider) =>
      _accountCache[provider];

  CloudDriveAccountInfo? get activeAccountInfo => accountInfoFor(activeProvider);

  bool isProviderConfigured(CloudDriveProvider provider) =>
      credentialsFor(provider).hasUsableAuth;

  bool get isActiveProviderConfigured => isProviderConfigured(activeProvider);

  /// 返回指定（或当前激活）服务商实际使用的同步文件夹标识。
  String effectiveSyncFolderFor([CloudDriveProvider? providerOverride]) {
    final p = providerOverride ?? activeProvider;
    if (p == CloudDriveProvider.pureCloud) {
      return credentialsFor(p).normalizedPureCloudSyncFolder;
    }
    return _config.normalizedFolderName;
  }

  /// 用于 UI 展示的标准带前导斜杠同步路径（如 `/gdrive/PureSeries/PureRead` 或 `/pureread`）。
  String get displaySyncPath {
    final folder = effectiveSyncFolderFor();
    return folder.startsWith('/') ? folder : '/$folder';
  }

  void _safeNotify() {
    if (!_disposed) notifyListeners();
  }

  /// App 前后台生命周期通知：切后台暂停监听/巡检，切回前台立即恢复并探测远端增量。
  void setAppForeground(bool inForeground) {
    if (_disposed || _appInForeground == inForeground) return;
    _appInForeground = inForeground;
    _reconcileWatchLoop();
    if (inForeground && isActiveProviderConfigured && _config.autoSyncEnabled) {
      if (activeProvider == CloudDriveProvider.pureCloud) {
        scheduleAutoSyncIfEnabled(debounce: const Duration(milliseconds: 300));
      } else {
        unawaited(checkDirectRemoteUpdatesNow());
      }
    }
  }

  /// 从安全密钥库加载全部网盘凭证。
  Future<void> loadCredentials() async {
    for (final provider in CloudDriveProvider.values) {
      try {
        final raw = await secrets.readSlot(provider.secretSlot);
        if (raw != null && raw.trim().isNotEmpty) {
          final decoded = jsonDecode(raw);
          if (decoded is Map) {
            _credentialsCache[provider] = CloudDriveCredentials.fromJson(
              Map<String, dynamic>.from(decoded),
              fallbackProvider: provider,
            );
          }
        }
      } catch (_) {}
    }
    _loaded = true;
    _reconcileWatchLoop();
    _safeNotify();
  }

  Future<void> selectProvider(CloudDriveProvider provider) async {
    if (_config.activeProvider == provider) return;
    final enableRealtimeAuto =
        provider == CloudDriveProvider.pureCloud &&
            isProviderConfigured(CloudDriveProvider.pureCloud)
        ? true
        : _config.autoSyncEnabled;
    _config = _config.copyWith(
      activeProvider: provider,
      autoSyncEnabled: enableRealtimeAuto,
    );
    _hasCompletedInitialSync = false;
    _lastWatchedRevision = 0;
    _lastError = null;
    _reconcileWatchLoop();
    _safeNotify();
    await onPersistConfig(_config);
  }

  Future<void> updateSettings({
    String? rootFolderName,
    bool? autoSyncEnabled,
    bool? syncPdfFiles,
  }) async {
    final prevEffectiveFolder = effectiveSyncFolderFor();
    if (rootFolderName != null && activeProvider == CloudDriveProvider.pureCloud) {
      final existing = credentialsFor(CloudDriveProvider.pureCloud);
      final updatedCreds = existing.copyWith(
        syncFolder: rootFolderName.trim().isEmpty
            ? kDefaultPureCloudSyncFolder
            : rootFolderName.trim(),
      );
      await saveCredentials(updatedCreds);
    } else if (rootFolderName != null) {
      _config = _config.copyWith(rootFolderName: rootFolderName);
    }

    if (rootFolderName != null &&
        effectiveSyncFolderFor() != prevEffectiveFolder) {
      _hasCompletedInitialSync = false;
      _lastWatchedRevision = 0;
      _lastError = null;
      _stopWatchLoop();
    }

    _config = _config.copyWith(
      autoSyncEnabled: autoSyncEnabled ?? _config.autoSyncEnabled,
      syncPdfFiles: syncPdfFiles ?? _config.syncPdfFiles,
    );
    _reconcileWatchLoop();
    _safeNotify();
    await onPersistConfig(_config);
  }

  Future<void> saveCredentials(CloudDriveCredentials credentials) async {
    final hadAuthBefore = credentialsFor(credentials.provider).hasUsableAuth;
    _credentialsCache[credentials.provider] = credentials;
    await secrets.writeSlot(
      credentials.provider.secretSlot,
      jsonEncode(credentials.toJson()),
    );
    // 无论连接 PureCloud 还是单独直连夸克/阿里/Google，首次保存有效凭证均默认开启实时自动同步
    if (!hadAuthBefore && credentials.hasUsableAuth && !_config.autoSyncEnabled) {
      _config = _config.copyWith(autoSyncEnabled: true);
      await onPersistConfig(_config);
    }
    _lastError = null;
    _reconcileWatchLoop();
    _safeNotify();
  }

  Future<void> clearCredentials(CloudDriveProvider provider) async {
    _credentialsCache.remove(provider);
    _accountCache.remove(provider);
    await secrets.writeSlot(provider.secretSlot, '');
    if (_config.activeProvider == provider) {
      _config = _config.copyWith(lastAccountName: '');
      await onPersistConfig(_config);
    }
    _lastError = null;
    _reconcileWatchLoop();
    _safeNotify();
  }

  /// Windows 零配置自动发现并连接本机运行中的 PureCloud (`companion_bridge.json`)。
  Future<CloudDriveCredentials?> autoDiscoverWindowsPureCloud({
    List<String> candidatePaths = kDefaultWindowsBridgeDiscoveryPaths,
    bool verifyImmediately = true,
  }) async {
    final discovered = await PureCloudDriveClient.discoverLocalWindowsBridge(
      candidatePaths: candidatePaths,
    );
    if (discovered == null || _disposed) return null;

    await saveCredentials(discovered);
    _config = _config.copyWith(
      activeProvider: CloudDriveProvider.pureCloud,
      autoSyncEnabled: true,
      lastAccountName: discovered.accountName,
    );
    await onPersistConfig(_config);
    _reconcileWatchLoop();
    _safeNotify();

    if (verifyImmediately) {
      try {
        await testConnection(providerOverride: CloudDriveProvider.pureCloud);
        if (!_disposed && _config.autoSyncEnabled) {
          scheduleAutoSyncIfEnabled(debounce: const Duration(milliseconds: 120));
        }
      } catch (_) {
        // 允许本机 PureCloud 暂未启动或电脑 VPN 待连接时先完成零配置绑定，后续后台监听自愈
      }
    }
    return discovered;
  }

  /// 导出当前激活网盘的加密/编码同步配置码，便于一键复制到另一台手机或电脑。
  String exportActiveTransferCode() {
    final creds = activeCredentials;
    if (!creds.hasUsableAuth) {
      throw StateError('当前网盘尚未配置登录凭证，无法导出同步配置。');
    }
    return CloudConfigTransferCodec.encode(
      credentials: creds,
      rootFolderName: effectiveSyncFolderFor(creds.provider),
    );
  }

  /// 从另一台设备粘贴 `cgbridge://connect?...` 或 `pureread-cloud://v1/...` 配置码并立即激活。
  Future<CloudDriveProvider> importTransferCode(String rawCode) async {
    final decoded = CloudConfigTransferCodec.decode(rawCode);
    await saveCredentials(decoded.credentials);
    final isPureCloud = decoded.credentials.provider == CloudDriveProvider.pureCloud;
    final migratedFolder = migrateLegacySyncFolderPath(
      decoded.rootFolderName,
      isPureCloud: false,
    );
    _hasCompletedInitialSync = false;
    _lastWatchedRevision = 0;
    _config = _config.copyWith(
      activeProvider: decoded.credentials.provider,
      rootFolderName: isPureCloud ? _config.rootFolderName : migratedFolder,
      autoSyncEnabled: decoded.credentials.hasUsableAuth
          ? true
          : _config.autoSyncEnabled,
      lastAccountName: decoded.credentials.accountName,
    );
    await onPersistConfig(_config);
    _reconcileWatchLoop();
    _safeNotify();
    return decoded.credentials.provider;
  }

  /// 验证当前网盘连接并自动确保 `Pure Series/{PureView, PureRead, PureNote}` 目录树就绪。
  Future<CloudDriveAccountInfo> testConnection({
    CloudDriveProvider? providerOverride,
    bool ensureSyncFolder = true,
  }) async {
    final targetProvider = providerOverride ?? activeProvider;
    final creds = credentialsFor(targetProvider);
    if (!creds.hasUsableAuth) {
      throw CloudSyncException(
        '请先完成${targetProvider.label}的连接配置或凭证填写。',
        isAuthError: true,
      );
    }

    _verifying = true;
    _lastError = null;
    _safeNotify();

    final client = _clientFactory(creds, (updated) async {
      await saveCredentials(updated);
    });
    try {
      final info = await client.verifyAccount();
      // 仅在本会话已完成过至少一次真实数据拉取后才对齐 revision，避免冷启动提前覆盖 since_rev 漏拉远端新书
      if (_hasCompletedInitialSync &&
          client is PureCloudDriveClient &&
          client.lastKnownRevision > 0) {
        _lastWatchedRevision = client.lastKnownRevision;
      }
      if (ensureSyncFolder) {
        await CloudSyncEngine.ensurePureSeriesFolders(
          client,
          effectiveSyncFolderFor(targetProvider),
        );
      }
      _accountCache[targetProvider] = info;
      if (targetProvider == activeProvider) {
        _config = _config.copyWith(lastAccountName: info.displayName);
        await onPersistConfig(_config);
      }
      _reconcileWatchLoop();
      return info;
    } catch (err) {
      final clean = CloudHttpUtils.sanitizeError(
        err,
        secrets: creds.sensitiveValues(),
      );
      _lastError = clean;
      throw CloudSyncException(
        clean,
        isAuthError: err is CloudSyncException ? err.isAuthError : false,
        statusCode: err is CloudSyncException ? err.statusCode : null,
      );
    } finally {
      client.close();
      _verifying = false;
      _safeNotify();
    }
  }

  CloudDriveClient _buildDriveClient(
    CloudDriveProvider targetProvider,
    CloudDriveCredentials creds, {
    bool allowLargePdfUpload = false,
  }) {
    if (allowLargePdfUpload && identical(_clientFactory, defaultClientFactory)) {
      Future<void> onCredUpdated(CloudDriveCredentials updated) async =>
          saveCredentials(updated);
      switch (targetProvider) {
        case CloudDriveProvider.pureCloud:
          return PureCloudDriveClient(
            credentials: creds,
            onCredentialsUpdated: onCredUpdated,
            allowOversizeUpload: true,
          );
        case CloudDriveProvider.googleDrive:
          return GoogleDriveClient(
            credentials: creds,
            onCredentialsUpdated: onCredUpdated,
            allowOversizeUpload: true,
          );
        case CloudDriveProvider.aliyunDrive:
          return AliyunDriveClient(
            credentials: creds,
            onCredentialsUpdated: onCredUpdated,
            allowOversizeUpload: true,
          );
        case CloudDriveProvider.quarkDrive:
          return QuarkDriveClient(
            credentials: creds,
            onCredentialsUpdated: onCredUpdated,
            allowOversizeUpload: true,
          );
      }
    }
    return _clientFactory(creds, (updated) async {
      await saveCredentials(updated);
    });
  }

  /// 执行一次双向/单向同步：
  /// - `silent: true` 且 `waitForPdfTransfers: false`（后台自动/实时唤醒模式）时：
  ///   仅持有几百毫秒的轻量元数据锁，亚秒级完成书架目录、阅读页码、批注与知识点同步并立刻热刷新 UI，
  ///   原书大体积 `book.pdf` 自动进入后台慢车道流式队列传输，绝不阻塞元数据同步或闪烁进度条；
  /// - 默认 `silent: false, waitForPdfTransfers: true`（用户手动点击「立即同步」或测试显式调用）时：
  ///   完整执行元数据与原书 PDF 传输后返回同步报告。
  Future<CloudSyncReport> syncNow({
    CloudSyncMode mode = CloudSyncMode.bidirectional,
    CloudDriveProvider? providerOverride,
    bool allowLargePdfUpload = false,
    bool silent = false,
    bool waitForPdfTransfers = true,
  }) async {
    if (!silent && _activeSilentSyncFuture != null) {
      // 若恰好有一次亚秒级后台静默元数据同步正在收尾，先平滑等待其完成，避免手动同步误报冲突
      try {
        await _activeSilentSyncFuture;
      } catch (_) {}
    }
    if (_metadataSyncing || _manualSyncing) {
      throw const CloudSyncException('正在同步中，请稍候。');
    }
    final targetProvider = providerOverride ?? activeProvider;
    final creds = credentialsFor(targetProvider);
    if (!creds.hasUsableAuth) {
      throw CloudSyncException(
        '请先在设置中连接或配置${targetProvider.label}。',
        isAuthError: true,
      );
    }

    _autoSyncTimer?.cancel();
    _watchTriggerTimer?.cancel();
    _pendingAutoSync = false;
    _metadataSyncing = true;
    if (!silent) {
      _manualSyncing = true;
      _progress = CloudSyncProgress(
        stage: '正在准备同步至${targetProvider.label}…',
        progress: 0.02,
      );
    }
    _lastError = null;
    final cancelToken = CloudSyncCancelToken();
    _cancelToken = cancelToken;
    _safeNotify();

    final deferPdfsToQueue = !waitForPdfTransfers;
    final deferredPdfTasks = <PendingPdfTransfer>[];
    final client = _buildDriveClient(
      targetProvider,
      creds,
      allowLargePdfUpload: allowLargePdfUpload,
    );

    try {
      final report = await _engine.sync(
        client: client,
        rootFolderName: effectiveSyncFolderFor(targetProvider),
        mode: mode,
        syncPdfFiles: _config.syncPdfFiles,
        allowLargePdfUpload: allowLargePdfUpload,
        deferPdfTransfers: deferPdfsToQueue,
        outDeferredPdfTransfers: deferPdfsToQueue ? deferredPdfTasks : null,
        localAppearance: localAppearanceProvider?.call(),
        onAppearanceMerged: onAppearanceMerged,
        cancelToken: cancelToken,
        onProgress: silent
            ? null
            : (prog) {
                _progress = prog;
                _safeNotify();
              },
      );

      _hasCompletedInitialSync = true;

      if (client is PureCloudDriveClient) {
        if (report.hasRemoteMutations) {
          final rev = await client.notifyChanged(
            sourceDevice: _engine.deviceName,
          );
          if (rev != null && rev > 0) {
            _lastOwnPushedRevision = rev;
            _lastWatchedRevision = rev;
          }
        } else if (client.lastKnownRevision > 0) {
          _lastWatchedRevision = client.lastKnownRevision;
        }
      }

      _lastReport = report;
      _config = _config.copyWith(
        lastSyncAt: report.finishedAt,
        lastSyncSummary: report.toConciseSummary(),
      );
      await onPersistConfig(_config);

      if (report.hasLocalMutations) {
        onLocalDataMutated();
      }
      if (report.remoteReadingJumps.isNotEmpty && onRemoteReadingJump != null) {
        for (final entry in report.remoteReadingJumps.entries) {
          onRemoteReadingJump!(
            entry.key,
            entry.value.page,
            entry.value.chapterId,
          );
        }
      }

      if (deferredPdfTasks.isNotEmpty && !_disposed) {
        _enqueueDeferredPdfTransfers(
          deferredPdfTasks,
          provider: targetProvider,
        );
      }

      return report;
    } catch (err) {
      final clean = CloudHttpUtils.sanitizeError(
        err,
        secrets: creds.sensitiveValues(),
      );
      _lastError = clean;
      throw CloudSyncException(
        clean,
        isAuthError: err is CloudSyncException ? err.isAuthError : false,
        statusCode: err is CloudSyncException ? err.statusCode : null,
      );
    } finally {
      client.close();
      if (_cancelToken == cancelToken) _cancelToken = null;
      _metadataSyncing = false;
      if (!silent) {
        _manualSyncing = false;
        _progress = null;
      }
      _safeNotify();
      if (_pendingAutoSync && !_disposed) {
        _pendingAutoSync = false;
        scheduleAutoSyncIfEnabled(debounce: const Duration(milliseconds: 250));
      }
    }
  }

  void _triggerSilentAutoSyncPass() {
    if (_disposed || !_config.autoSyncEnabled || !isActiveProviderConfigured) {
      return;
    }
    if (_metadataSyncing || _manualSyncing) {
      _pendingAutoSync = true;
      return;
    }
    late final Future<void> fut;
    fut = syncNow(
      mode: CloudSyncMode.bidirectional,
      silent: true,
      waitForPdfTransfers: false,
    ).then<void>((_) {}, onError: (_) {}).whenComplete(() {
      if (_activeSilentSyncFuture == fut) {
        _activeSilentSyncFuture = null;
      }
    });
    _activeSilentSyncFuture = fut;
  }

  void _enqueueDeferredPdfTransfers(
    List<PendingPdfTransfer> tasks, {
    required CloudDriveProvider provider,
  }) {
    if (_disposed || tasks.isEmpty) return;
    for (final t in tasks) {
      final key = '${provider.name}:${t.direction.name}:${t.bookId}';
      if (_inFlightPdfKeys.contains(key)) continue;
      _pendingPdfQueue[key] = t;
    }
    if (!_pdfWorkerRunning && _pendingPdfQueue.isNotEmpty) {
      _activePdfWorkerFuture = _drainPdfTransferQueue(provider);
    }
  }

  Future<void> _drainPdfTransferQueue(CloudDriveProvider initialProvider) async {
    if (_pdfWorkerRunning || _disposed) return;
    _pdfWorkerRunning = true;
    _safeNotify();

    try {
      while (!_disposed && _pendingPdfQueue.isNotEmpty) {
        final firstKey = _pendingPdfQueue.keys.first;
        final task = _pendingPdfQueue.remove(firstKey)!;
        final parts = firstKey.split(':');
        final providerName = parts.first;
        final targetProvider = CloudDriveProvider.values.firstWhere(
          (p) => p.name == providerName,
          orElse: () => initialProvider,
        );
        final creds = credentialsFor(targetProvider);
        if (!creds.hasUsableAuth) continue;

        _inFlightPdfKeys.add(firstKey);
        _currentPdfTransferLabel =
            task.direction == PendingPdfTransferDirection.upload
            ? '后台同步原书 PDF：《${task.bookTitle}》'
            : '后台接收原书 PDF：《${task.bookTitle}》';
        _safeNotify();

        final client = _buildDriveClient(
          targetProvider,
          creds,
          allowLargePdfUpload: task.allowLargePdfUpload,
        );
        try {
          if (task.direction == PendingPdfTransferDirection.download) {
            final path = await _engine.downloadDeferredBookPdf(
              client: client,
              task: task,
            );
            if (!_disposed && path != null && path.isNotEmpty) {
              onLocalDataMutated();
            }
          } else {
            final ok = await _engine.uploadDeferredBookPdf(
              client: client,
              task: task,
            );
            if (!_disposed && ok) {
              await _commitUploadedPdfToManifestSafely(
                provider: targetProvider,
                bookId: task.bookId,
                pdfSha256: task.pdfSha256,
                pdfBytes: task.pdfBytes,
              );
            }
          }
        } catch (err) {
          if (!_disposed && err is CloudSyncException && err.isAuthError) {
            _lastError = CloudHttpUtils.sanitizeError(
              err,
              secrets: creds.sensitiveValues(),
            );
            _safeNotify();
          }
        } finally {
          client.close();
          _inFlightPdfKeys.remove(firstKey);
        }
      }
    } finally {
      _currentPdfTransferLabel = null;
      _pdfWorkerRunning = false;
      _activePdfWorkerFuture = null;
      _safeNotify();
    }
  }

  /// 在等待当前轻量元数据锁空闲后，将后台已上传完毕的 `book.pdf` 写入远端 `manifest.json` 并广播通知。
  Future<void> _commitUploadedPdfToManifestSafely({
    required CloudDriveProvider provider,
    required String bookId,
    required String pdfSha256,
    required int pdfBytes,
  }) async {
    while (!_disposed && (_metadataSyncing || _manualSyncing)) {
      await Future<void>.delayed(const Duration(milliseconds: 60));
    }
    if (_disposed) return;
    final creds = credentialsFor(provider);
    if (!creds.hasUsableAuth) return;

    _metadataSyncing = true;
    final client = _buildDriveClient(provider, creds);
    try {
      final changed = await _engine.markUploadedBooksPdfReadyInManifest(
        client: client,
        rootFolderName: effectiveSyncFolderFor(provider),
        uploadedPdfByBookId: {
          bookId: (pdfSha256: pdfSha256, pdfBytes: pdfBytes),
        },
      );
      if (changed && client is PureCloudDriveClient) {
        final rev = await client.notifyChanged(
          sourceDevice: _engine.deviceName,
        );
        if (rev != null && rev > 0) {
          _lastOwnPushedRevision = rev;
          _lastWatchedRevision = rev;
        }
      }
    } catch (_) {
    } finally {
      client.close();
      _metadataSyncing = false;
      _safeNotify();
      if (_pendingAutoSync && !_disposed) {
        _pendingAutoSync = false;
        scheduleAutoSyncIfEnabled(debounce: const Duration(milliseconds: 250));
      }
    }
  }

  /// 等待当前正在执行的静默元数据同步与后台原书 PDF 队列全部空闲（便于测试与退出清理）。
  Future<void> waitForIdle() async {
    while (!_disposed &&
        (_metadataSyncing ||
            _manualSyncing ||
            _pdfWorkerRunning ||
            _activeSilentSyncFuture != null ||
            _activePdfWorkerFuture != null)) {
      await (_activeSilentSyncFuture ??
          _activePdfWorkerFuture ??
          Future<void>.delayed(const Duration(milliseconds: 25)));
    }
  }

  void cancelSync() {
    _cancelToken?.cancel();
  }

  /// 在导入资料、翻页阅读、提炼章节知识点、增删批注或 AI 问答后按 1.5s 防抖静默执行增量同步。
  void scheduleAutoSyncIfEnabled({
    Duration? debounce,
    bool deferBecauseBusy = false,
  }) {
    if (_disposed || !_config.autoSyncEnabled || !isActiveProviderConfigured) {
      return;
    }
    if (deferBecauseBusy || _metadataSyncing || _manualSyncing) {
      _pendingAutoSync = true;
      return;
    }
    final effectiveDebounce =
        debounce ?? const Duration(milliseconds: 1500);
    _autoSyncTimer?.cancel();
    _autoSyncTimer = Timer(effectiveDebounce, () {
      if (_disposed ||
          !_config.autoSyncEnabled ||
          !isActiveProviderConfigured) {
        return;
      }
      _triggerSilentAutoSyncPass();
    });
  }

  // ---- PureCloud /v1/sync/watch 监听与网盘/混用模式轻量远端巡检 ----

  bool get _shouldRunWatchLoop =>
      !_disposed &&
      enableBackgroundWatch &&
      _appInForeground &&
      activeProvider == CloudDriveProvider.pureCloud &&
      isProviderConfigured(CloudDriveProvider.pureCloud);

  bool get _shouldRunDirectPollLoop =>
      !_disposed &&
      enableBackgroundWatch &&
      _enableDirectPolling &&
      _appInForeground &&
      isActiveProviderConfigured &&
      _config.autoSyncEnabled;

  Duration get _effectivePollInterval {
    if (activeProvider == CloudDriveProvider.pureCloud) {
      // PureCloud 主通道已有 /v1/sync/watch 亚秒级推送，外加低频清单巡检兜底跨端直连混用改动
      return directPollInterval > const Duration(seconds: 25)
          ? directPollInterval
          : const Duration(seconds: 25);
    }
    return directPollInterval;
  }

  void _reconcileWatchLoop() {
    if (_shouldRunWatchLoop) {
      if (!_watchLoopActive) {
        _startWatchLoop();
      }
    } else {
      _stopWatchLoop();
    }

    if (_shouldRunDirectPollLoop) {
      if (!_directPollActive) {
        _startDirectPollLoop();
      }
    } else {
      _stopDirectPollLoop();
    }
  }

  void _startDirectPollLoop() {
    if (_directPollActive || !_shouldRunDirectPollLoop) return;
    _directPollActive = true;
    // 直连网盘冷启动首次挂载巡检时，立即异步检查一次远端是否有离线期间的新书/新进度，无需傻等 20s
    if (!_hasCompletedInitialSync &&
        activeProvider != CloudDriveProvider.pureCloud) {
      Timer(const Duration(milliseconds: 180), () {
        if (!_disposed && _directPollActive && !_hasCompletedInitialSync) {
          unawaited(checkDirectRemoteUpdatesNow());
        }
      });
    }
    _scheduleNextDirectPoll();
  }

  void _scheduleNextDirectPoll() {
    _directPollTimer?.cancel();
    if (!_directPollActive || !_shouldRunDirectPollLoop) return;
    _directPollTimer = Timer(_effectivePollInterval, () async {
      if (_disposed || !_directPollActive || !_shouldRunDirectPollLoop) return;
      await checkDirectRemoteUpdatesNow();
      if (!_disposed && _directPollActive && _shouldRunDirectPollLoop) {
        _scheduleNextDirectPoll();
      }
    });
  }

  void _stopDirectPollLoop() {
    _directPollActive = false;
    _directPollTimer?.cancel();
    _directPollTimer = null;
  }

  /// 轻量读取远端 `manifest.json` 比对哈希（支持三大直连网盘及 PureCloud 混用兜底）：
  /// 无变化时 0 磁盘开销；有变化立即走静默快车道合入并热刷新 UI，大体积 PDF 后台流式拉取。
  Future<bool> checkDirectRemoteUpdatesNow() async {
    if (_disposed ||
        _metadataSyncing ||
        _manualSyncing ||
        _verifying ||
        _checkingDirectRemote ||
        !isActiveProviderConfigured) {
      return false;
    }

    _checkingDirectRemote = true;
    final targetProvider = activeProvider;
    final creds = credentialsFor(targetProvider);
    final probeClient = _clientFactory(creds, (updated) async {
      await saveCredentials(updated);
    });
    var shouldSync = false;
    try {
      shouldSync = await _engine.probeRemoteManifestHasChanges(
        client: probeClient,
        rootFolderName: effectiveSyncFolderFor(targetProvider),
        syncPdfFiles: _config.syncPdfFiles,
        localAppearance: localAppearanceProvider?.call(),
      );
      _hasCompletedInitialSync = true;
    } catch (err) {
      shouldSync = false;
      if (!_disposed && err is CloudSyncException && err.isAuthError) {
        _lastError = CloudHttpUtils.sanitizeError(
          err,
          secrets: creds.sensitiveValues(),
        );
        _safeNotify();
      }
    } finally {
      probeClient.close();
      _checkingDirectRemote = false;
    }

    if (shouldSync &&
        !_disposed &&
        !_metadataSyncing &&
        !_manualSyncing &&
        activeProvider == targetProvider) {
      try {
        await syncNow(
          mode: CloudSyncMode.bidirectional,
          silent: true,
          waitForPdfTransfers: false,
        );
        return true;
      } catch (_) {}
    }
    return false;
  }

  void _startWatchLoop() {
    if (_watchLoopActive || !_shouldRunWatchLoop) return;
    final creds = credentialsFor(CloudDriveProvider.pureCloud);
    final testClient = _clientFactory(creds, (updated) async {
      await saveCredentials(updated);
    });
    if (testClient is! PureCloudDriveClient) {
      testClient.close();
      return;
    }

    _watchLoopActive = true;
    final gen = ++_watchGeneration;
    _activeWatchClient = testClient;
    _safeNotify();
    unawaited(_runWatchLoop(gen, testClient));
  }

  void _stopWatchLoop() {
    _watchGeneration++;
    _watchLoopActive = false;
    _watchTriggerTimer?.cancel();
    _watchTriggerTimer = null;
    _watchRetryTimer?.cancel();
    _watchRetryTimer = null;
    if (_watchRetryCompleter != null && !_watchRetryCompleter!.isCompleted) {
      _watchRetryCompleter!.complete();
    }
    _watchRetryCompleter = null;
    _activeWatchClient?.close();
    _activeWatchClient = null;
  }

  Future<void> _sleepWithCancel(Duration delay, int gen) async {
    if (_disposed || gen != _watchGeneration) return;
    final completer = Completer<void>();
    _watchRetryCompleter = completer;
    _watchRetryTimer?.cancel();
    _watchRetryTimer = Timer(delay, () {
      if (!completer.isCompleted) completer.complete();
    });
    await completer.future;
  }

  void _triggerWatchSyncWithin100Ms() {
    if (_disposed || !_shouldRunWatchLoop) return;
    if (_metadataSyncing || _manualSyncing) {
      _pendingAutoSync = true;
      return;
    }
    _watchTriggerTimer?.cancel();
    // 50ms (< 100ms) 内立即触发静默元数据拉取与热刷新，原书 PDF 后台异步流式接收
    _watchTriggerTimer = Timer(const Duration(milliseconds: 50), () {
      if (_disposed || !_shouldRunWatchLoop) return;
      _triggerSilentAutoSyncPass();
    });
  }

  Future<void> _runWatchLoop(int gen, PureCloudDriveClient watchClient) async {
    var consecutiveFailures = 0;
    try {
      while (!_disposed && gen == _watchGeneration && _shouldRunWatchLoop) {
        // 同步最新的加密凭证快照
        watchClient.credentials = credentialsFor(CloudDriveProvider.pureCloud);

        try {
          if (_lastWatchedRevision <= 0) {
            await watchClient.verifyAccount();
            if (watchClient.lastKnownRevision > 0) {
              _lastWatchedRevision = watchClient.lastKnownRevision;
            }
            // 修复冷启动漏拉 Bug：即使以前同步过 (lastSyncAt != null)，本会话首次连上 PureCloud 时
            // 也必须立即执行一次增量追平，拉取电脑关机期间手机新上传的书籍与阅读进度！
            if (!_hasCompletedInitialSync &&
                _config.autoSyncEnabled &&
                !_disposed &&
                gen == _watchGeneration) {
              _triggerWatchSyncWithin100Ms();
            }
          }

          final result = await watchClient.watchChanges(
            sinceRev: _lastWatchedRevision,
            timeoutMs: 25000,
          );
          if (consecutiveFailures > 0 && _lastError != null) {
            _lastError = null;
            _safeNotify();
          }
          consecutiveFailures = 0;
          if (_disposed || gen != _watchGeneration) break;

          if (result.changed ||
              (result.revision > 0 && result.revision != _lastWatchedRevision)) {
            final prevOwn = _lastOwnPushedRevision;
            _lastWatchedRevision = result.revision;
            if (result.revision != prevOwn) {
              _triggerWatchSyncWithin100Ms();
            }
          }
        } catch (err) {
          if (_disposed || gen != _watchGeneration || !_shouldRunWatchLoop) {
            break;
          }
          consecutiveFailures++;
          watchClient.invalidateEndpointCache();
          // 显式上报鉴权/挂载网盘过期或连续断联异常，绝不静默吞错
          if (err is CloudSyncException &&
              (err.isAuthError || consecutiveFailures >= 2)) {
            final clean = CloudHttpUtils.sanitizeError(
              err,
              secrets: watchClient.credentials.sensitiveValues(),
            );
            if (_lastError != clean) {
              _lastError = clean;
              _safeNotify();
            }
          }
          // 指数退避 3s -> 6s -> 12s -> 15s（上限 15s）
          final backoffSecs = switch (consecutiveFailures) {
            1 => 3,
            2 => 6,
            3 => 12,
            _ => 15,
          };
          await _sleepWithCancel(Duration(seconds: backoffSecs), gen);
        }
      }
    } finally {
      if (_activeWatchClient == watchClient) {
        _activeWatchClient = null;
        _watchLoopActive = false;
        _safeNotify();
      }
      watchClient.close();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _pendingPdfQueue.clear();
    _stopWatchLoop();
    _stopDirectPollLoop();
    _autoSyncTimer?.cancel();
    _cancelToken?.cancel();
    super.dispose();
  }
}
