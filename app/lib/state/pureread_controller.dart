import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:record/record.dart';

import '../ai/deepseek_client.dart';
import '../ai/local_llm/llm_model_registry.dart';
import '../ai/local_llm/llm_provider_router.dart';
import '../ai/local_llm/local_llm_runtime_manager.dart';
import '../ai/local_llm/local_model_manager.dart';
import '../data/models.dart';
import '../data/pureread_db.dart';
import '../evidence/chapter_check_service.dart';
import '../evidence/evidence_qa_service.dart';
import '../indexing/book_indexer.dart';
import '../novel/novel_ai_companion_service.dart';
import '../novel/novel_importer.dart';
import '../novel/novel_toc_recognizer.dart';
import '../secrets/secret_store.dart';
import '../speech/offline_transcriber.dart';
import '../speech/speech_model.dart';
import '../sync/cloud/cloud_drive_models.dart';
import '../sync/cloud/cloud_sync_manager.dart';
import '../sync/prpak_codec.dart';
import '../sync/pureread_sync_client.dart';
import '../sync/pureread_sync_server.dart';
import '../sync/tsnet_service.dart';

class PureReadSettings {
  static const double minSplitRatio = 0.25;
  static const double maxSplitRatio = 0.78;
  static const double defaultReaderSplitRatio = 0.55;
  static const double defaultWorkbenchSplitRatio = 0.46;

  PureReadSettings({
    this.themeMode = ThemeMode.system,
    this.cloudBaseUrl = LlmModelRegistry.officialDeepSeekBaseUrl,
    this.cloudModelName = LlmModelRegistry.defaultCloudModelName,
    this.activeModelId = deepseekFlashCloudModelId,
    this.lastSyncEndpoint = '',
    this.readerSplitRatio = defaultReaderSplitRatio,
    this.workbenchSplitRatio = defaultWorkbenchSplitRatio,
    this.useCustomCloudEndpoint = false,
    List<String> cachedRemoteModels = const [],
    this.cloudSync = const CloudDriveSyncConfig(),
    this.activeLibrarySpace = LibrarySpace.professional,
    this.novelReaderPrefs = const NovelReaderPrefs(),
  }) : cachedRemoteModels = List<String>.unmodifiable(cachedRemoteModels);

  ThemeMode themeMode;
  String cloudBaseUrl;
  String cloudModelName;
  String activeModelId;
  String lastSyncEndpoint;
  double readerSplitRatio;
  double workbenchSplitRatio;
  bool useCustomCloudEndpoint;
  List<String> cachedRemoteModels;
  CloudDriveSyncConfig cloudSync;

  /// 单机本地记忆的上次停留阅读库（退出在哪个库，下次点进去直接进哪个库；不同步覆盖另一台设备）。
  LibrarySpace activeLibrarySpace;

  /// 单机本地记忆的流式小说排版与主题偏好。
  NovelReaderPrefs novelReaderPrefs;

  Map<String, dynamic> toJson() => {
    'themeMode': themeMode.name,
    'cloudBaseUrl': cloudBaseUrl,
    'cloudModelName': cloudModelName,
    'activeModelId': activeModelId,
    'lastSyncEndpoint': lastSyncEndpoint,
    'readerSplitRatio': readerSplitRatio,
    'workbenchSplitRatio': workbenchSplitRatio,
    'useCustomCloudEndpoint': useCustomCloudEndpoint,
    'cachedRemoteModels': cachedRemoteModels,
    'cloudSync': cloudSync.toJson(),
    'activeLibrarySpace': activeLibrarySpace.code,
    'novelReaderPrefs': novelReaderPrefs.toJson(),
  };

  static double _parseSplitRatio(Object? raw, double fallback) {
    double? parsed;
    if (raw is num) {
      parsed = raw.toDouble();
    } else if (raw is String) {
      parsed = double.tryParse(raw.trim());
    }
    if (parsed == null || !parsed.isFinite) return fallback;
    return parsed.clamp(minSplitRatio, maxSplitRatio);
  }

  static List<String> _parseStringList(Object? raw) {
    if (raw is! List) return const [];
    final seen = <String>{};
    final result = <String>[];
    for (final item in raw) {
      final clean = '$item'.trim();
      if (clean.isNotEmpty && seen.add(clean)) {
        result.add(clean);
      }
    }
    return List<String>.unmodifiable(result);
  }

  factory PureReadSettings.fromJson(Map<String, dynamic> m) {
    final modeStr = '${m['themeMode'] ?? 'system'}';
    final mode = ThemeMode.values.firstWhere(
      (e) => e.name == modeStr,
      orElse: () => ThemeMode.system,
    );
    final rawBaseUrl =
        '${m['cloudBaseUrl'] ?? LlmModelRegistry.officialDeepSeekBaseUrl}'.trim();
    final baseUrl = rawBaseUrl.isEmpty
        ? LlmModelRegistry.officialDeepSeekBaseUrl
        : rawBaseUrl;
    final rawModelName =
        '${m['cloudModelName'] ?? LlmModelRegistry.defaultCloudModelName}'.trim();
    final modelName = rawModelName.isEmpty
        ? LlmModelRegistry.defaultCloudModelName
        : rawModelName;
    final rawActiveId =
        '${m['activeModelId'] ?? deepseekFlashCloudModelId}'.trim();
    final activeId = rawActiveId.isEmpty
        ? deepseekFlashCloudModelId
        : rawActiveId;

    // 兼容旧版 settings JSON：若缺少 useCustomCloudEndpoint，按 cloudBaseUrl 自动推断。
    final rawUseCustom = m['useCustomCloudEndpoint'];
    final useCustom = rawUseCustom is bool
        ? rawUseCustom
        : !LlmModelRegistry.isOfficialDeepSeekBaseUrl(baseUrl);

    return PureReadSettings(
      themeMode: mode,
      cloudBaseUrl: baseUrl,
      cloudModelName: modelName,
      activeModelId: activeId,
      lastSyncEndpoint: '${m['lastSyncEndpoint'] ?? ''}'.trim(),
      readerSplitRatio: _parseSplitRatio(
        m['readerSplitRatio'],
        defaultReaderSplitRatio,
      ),
      workbenchSplitRatio: _parseSplitRatio(
        m['workbenchSplitRatio'],
        defaultWorkbenchSplitRatio,
      ),
      useCustomCloudEndpoint: useCustom,
      cachedRemoteModels: _parseStringList(m['cachedRemoteModels']),
      cloudSync: CloudDriveSyncConfig.fromJson(
        m['cloudSync'] is Map
            ? Map<String, dynamic>.from(m['cloudSync'] as Map)
            : null,
      ),
      activeLibrarySpace: LibrarySpace.fromCode(
        '${m['activeLibrarySpace'] ?? ''}',
      ),
      novelReaderPrefs: NovelReaderPrefs.fromJson(
        m['novelReaderPrefs'] is Map
            ? Map<String, dynamic>.from(m['novelReaderPrefs'] as Map)
            : null,
      ),
    );
  }
}

/// 全局后台知识点提炼进度快照（跨页面持久化，不随文库页面销毁而中断）。
class KnowledgeExtractionProgress {
  const KnowledgeExtractionProgress({
    required this.bookId,
    required this.bookTitle,
    required this.completed,
    required this.total,
    required this.currentTitle,
    required this.currentUnitId,
    required this.targetUnitIds,
    this.unitWord = '节',
    this.isBatch = true,
    this.succeeded = 0,
    this.failed = 0,
    this.cancelling = false,
  });

  final String bookId;
  final String bookTitle;
  final int completed;
  final int total;
  final String currentTitle;
  final String currentUnitId;
  final Set<String> targetUnitIds;
  final String unitWord;
  final bool isBatch;
  final int succeeded;
  final int failed;
  final bool cancelling;

  double get ratio => total <= 0 ? 0.0 : (completed / total).clamp(0.0, 1.0);

  int get currentIndex => total > 0 ? (completed + 1).clamp(1, total) : 0;

  KnowledgeExtractionProgress copyWith({
    String? bookTitle,
    int? completed,
    int? total,
    String? currentTitle,
    String? currentUnitId,
    Set<String>? targetUnitIds,
    String? unitWord,
    bool? isBatch,
    int? succeeded,
    int? failed,
    bool? cancelling,
  }) {
    return KnowledgeExtractionProgress(
      bookId: bookId,
      bookTitle: bookTitle ?? this.bookTitle,
      completed: completed ?? this.completed,
      total: total ?? this.total,
      currentTitle: currentTitle ?? this.currentTitle,
      currentUnitId: currentUnitId ?? this.currentUnitId,
      targetUnitIds: targetUnitIds ?? this.targetUnitIds,
      unitWord: unitWord ?? this.unitWord,
      isBatch: isBatch ?? this.isBatch,
      succeeded: succeeded ?? this.succeeded,
      failed: failed ?? this.failed,
      cancelling: cancelling ?? this.cancelling,
    );
  }
}

/// 后台提炼完成/停止/失败的一次性通知事件（支持跨页提示且防重复消费）。
class KnowledgeExtractionEvent {
  KnowledgeExtractionEvent({
    required this.message,
    this.isError = false,
    this.isCancelled = false,
    this.durationSeconds = 3,
    this.retryBookId,
    this.retryChapterId,
    this.retryOverrideModelId,
  });

  final String message;
  final bool isError;
  final bool isCancelled;
  final int durationSeconds;
  final String? retryBookId;
  final String? retryChapterId;
  final String? retryOverrideModelId;

  bool _consumed = false;

  bool get canRetrySingle =>
      retryBookId != null &&
      retryBookId!.isNotEmpty &&
      retryChapterId != null &&
      retryChapterId!.isNotEmpty;

  bool tryConsume() {
    if (_consumed) return false;
    _consumed = true;
    return true;
  }
}

/// Central controller for the PureRead workbench.
class PureReadController extends ChangeNotifier {
  PureReadController({
    required this.db,
    required this.booksDir,
    required this.settingsFile,
    required this.settings,
    SecretStore? secrets,
    LocalModelManager? modelManager,
    LocalLlmRuntimeManager? runtimeManager,
    LlmProviderRouter? router,
    TsnetService? tsnet,
    CloudDriveClientFactory? cloudDriveClientFactory,
    this.speechModel,
  }) : secrets = secrets ?? SecretStore(),
       modelManager = modelManager ?? LocalModelManager.instance,
       runtimeManager = runtimeManager ?? LocalLlmRuntimeManager.instance,
       tsnet = tsnet ?? TsnetService.instance {
    this.router =
        router ??
        LlmProviderRouter(
          modelManager: this.modelManager,
          runtimeManager: this.runtimeManager,
        );
    indexer = BookIndexer(
      db: db,
      booksStorageDir: booksDir,
      router: this.router,
    );
    novelImporter = NovelImporter(
      db: db,
      booksStorageDir: booksDir,
      pdfIndexer: indexer,
    );
    novelCompanion = NovelAiCompanionService(db: db, router: this.router);
    qaService = EvidenceQaService(db: db, router: this.router);
    checkService = ChapterCheckService(db: db, router: this.router);
    syncServer = PureReadSyncServer(db: db, tsnet: this.tsnet);
    syncClient = PureReadSyncClient(
      db: db,
      booksStorageDir: booksDir,
      tsnet: this.tsnet,
    );
    cloudSync = CloudSyncManager(
      db: db,
      booksStorageDir: booksDir,
      secrets: this.secrets,
      initialConfig: settings.cloudSync,
      clientFactory: cloudDriveClientFactory,
      localAppearanceProvider: () => {
        'themeMode': settings.themeMode.name,
        'readerSplitRatio': settings.readerSplitRatio,
        'workbenchSplitRatio': settings.workbenchSplitRatio,
        if ((db.getMeta('appearance_updated_at') ?? '').isNotEmpty)
          'updatedAt': db.getMeta('appearance_updated_at'),
      },
      onAppearanceMerged: _applyMergedAppearance,
      onRemoteReadingJump: _handleRemoteReadingJump,
      onPersistConfig: (nextCfg) async {
        settings.cloudSync = nextCfg;
        await saveSettings();
      },
      onLocalDataMutated: () {
        if (_disposed) return;
        _refreshOpenPdfTabsAfterSync();
        _dataRevision++;
        notifyListeners();
      },
    );
    this.modelManager.addListener(_onDependencyChanged);
    this.runtimeManager.addListener(_onDependencyChanged);
    this.tsnet.addListener(_onDependencyChanged);
    cloudSync.addListener(_onDependencyChanged);
  }

  final PureReadDb db;
  final Directory booksDir;
  final File settingsFile;
  final PureReadSettings settings;
  final SecretStore secrets;
  final LocalModelManager modelManager;
  final LocalLlmRuntimeManager runtimeManager;
  late final LlmProviderRouter router;
  late final BookIndexer indexer;
  late final NovelImporter novelImporter;
  late final NovelAiCompanionService novelCompanion;
  late final EvidenceQaService qaService;
  late final ChapterCheckService checkService;
  final TsnetService tsnet;
  late final PureReadSyncServer syncServer;
  late final PureReadSyncClient syncClient;
  late final CloudSyncManager cloudSync;
  SpeechModel? speechModel;

  bool _hasCloudKey = false;
  bool _speechReady = false;
  int _topNavIndex = 0; // 0: 双阅读库主页（专业/娱乐）, 1: AI 助手工作台
  String? _activeProjectId;
  String? _activeSessionId;
  final List<PdfJumpTarget> _openPdfTabs = [];
  int _activePdfTabIndex = 0;
  int _dataRevision = 0;

  // SenseVoice recording state
  AudioRecorder? _recorder;
  bool _recordingVoice = false;
  bool _transcribingVoice = false;
  String? _recordingFilePath;

  // 应用级后台文库索引与知识点提炼任务状态（返回主页或任意切页绝不中断）
  IndexingProgress? _indexingProgress;
  String? _indexingBookId;
  KnowledgeExtractionProgress? _knowledgeExtraction;
  AiCancelToken? _extractionCancelToken;
  final StreamController<KnowledgeExtractionEvent> _extractionEvents =
      StreamController<KnowledgeExtractionEvent>.broadcast();
  final StreamController<({String bookId, int page, String chapterId})>
  _remoteReadingJumpEvents =
      StreamController<({String bookId, int page, String chapterId})>.broadcast();
  bool _disposed = false;

  bool get hasCloudKey => _hasCloudKey;
  bool get speechReady => _speechReady;
  int get topNavIndex => _topNavIndex;
  bool get isOnAiWorkbench => _topNavIndex == 1;
  LibrarySpace get activeLibrarySpace => settings.activeLibrarySpace;
  NovelReaderPrefs get novelReaderPrefs => settings.novelReaderPrefs;
  String? get activeProjectId => _activeProjectId;
  String? get activeSessionId => _activeSessionId;
  ChatProject? get activeProject =>
      _activeProjectId == null ? null : db.getChatProject(_activeProjectId!);
  ChatSession? get activeSession =>
      _activeSessionId == null ? null : db.getChatSession(_activeSessionId!);
  List<PdfJumpTarget> get openPdfTabs => List.unmodifiable(_openPdfTabs);
  int get activePdfTabIndex => _activePdfTabIndex;
  PdfJumpTarget? get activePdfTab =>
      _openPdfTabs.isEmpty ? null : _openPdfTabs[_activePdfTabIndex.clamp(0, _openPdfTabs.length - 1)];
  int get dataRevision => _dataRevision;
  bool get isRecordingVoice => _recordingVoice;
  bool get isTranscribingVoice => _transcribingVoice;
  IndexingProgress? get indexingProgress => _indexingProgress;
  String? get indexingBookId => _indexingBookId;
  bool get isIndexing => _indexingProgress != null;
  KnowledgeExtractionProgress? get knowledgeExtraction => _knowledgeExtraction;
  bool get isExtractingKnowledge => _knowledgeExtraction != null;
  bool get isLibraryTaskBusy =>
      _indexingProgress != null || _knowledgeExtraction != null;
  Stream<KnowledgeExtractionEvent> get extractionEvents =>
      _extractionEvents.stream;
  Stream<({String bookId, int page, String chapterId})>
  get remoteReadingJumpEvents => _remoteReadingJumpEvents.stream;

  bool isDistillingBook(String bookId) =>
      _knowledgeExtraction?.bookId == bookId;

  bool isDistillingNode(
    String bookId,
    String nodeId, {
    required bool isLeaf,
    Iterable<TocNode> leafUnits = const [],
  }) {
    final prog = _knowledgeExtraction;
    if (prog == null || prog.bookId != bookId) return false;
    if (isLeaf) {
      return prog.currentUnitId == nodeId ||
          (!prog.isBatch && prog.targetUnitIds.contains(nodeId));
    }
    return leafUnits.any((u) => prog.targetUnitIds.contains(u.id));
  }

  /// Callback invoked on narrow mobile screens (<840px) to present the 82% PDF drawer.
  void Function(PdfJumpTarget target)? onMobilePdfPreviewRequested;

  static Future<PureReadController> bootstrap({
    Directory? rootDirOverride,
    SecretStore? secretsOverride,
    LocalModelManager? modelManagerOverride,
    LocalLlmRuntimeManager? runtimeManagerOverride,
    LlmProviderRouter? routerOverride,
    TsnetService? tsnetOverride,
    CloudDriveClientFactory? cloudDriveClientFactory,
  }) async {
    final supportDir = rootDirOverride ?? await getApplicationSupportDirectory();
    await supportDir.create(recursive: true);
    final dbPath = p.join(supportDir.path, 'pureread_v1.sqlite');
    final booksDir = Directory(p.join(supportDir.path, 'books'));
    await booksDir.create(recursive: true);
    final settingsFile = File(p.join(supportDir.path, 'pureread_settings.json'));

    var settings = PureReadSettings();
    if (await settingsFile.exists()) {
      try {
        final raw = jsonDecode(await settingsFile.readAsString());
        if (raw is Map) {
          settings = PureReadSettings.fromJson(Map<String, dynamic>.from(raw));
        }
      } catch (_) {}
    }

    final db = await PureReadDb.open(dbPath);
    SpeechModel? speech;
    try {
      speech = SpeechModel(
        Directory(p.join(supportDir.path, 'speech-models', 'sensevoice-int8-v1')),
      );
    } catch (_) {}

    final resolvedSecrets =
        secretsOverride ??
        SecretStore(windowsStorageDirOverride: rootDirOverride);

    final controller = PureReadController(
      db: db,
      booksDir: booksDir,
      settingsFile: settingsFile,
      settings: settings,
      secrets: resolvedSecrets,
      modelManager: modelManagerOverride,
      runtimeManager: runtimeManagerOverride,
      router: routerOverride,
      tsnet: tsnetOverride,
      cloudDriveClientFactory: cloudDriveClientFactory,
      speechModel: speech,
    );
    await controller.refreshEnvironment();
    await controller.cloudSync.loadCredentials();
    controller.migrateLegacyTurnsIfNeeded();
    if (rootDirOverride == null &&
        Platform.isWindows &&
        !controller.cloudSync.isProviderConfigured(
          CloudDriveProvider.pureCloud,
        )) {
      unawaited(controller.cloudSync.autoDiscoverWindowsPureCloud());
    }
    return controller;
  }

  void _onDependencyChanged() {
    notifyListeners();
  }

  Future<void> refreshEnvironment() async {
    try {
      final key = await secrets.read();
      _hasCloudKey = key != null && key.trim().isNotEmpty;
    } catch (_) {
      _hasCloudKey = false;
    }
    try {
      await modelManager.refresh();
    } catch (_) {}
    try {
      _speechReady = speechModel != null && await speechModel!.ready();
    } catch (_) {
      _speechReady = false;
    }
    notifyListeners();
  }

  bool get isOfficialCloudProvider =>
      !settings.useCustomCloudEndpoint &&
      LlmModelRegistry.isOfficialDeepSeekBaseUrl(settings.cloudBaseUrl);

  /// 当处于 DeepSeek 官方模式且当前保存的是官方已正式退役的旧模型
  /// （如 `deepseek-chat` / `deepseek-reasoner`）时为 true，供 UI 引导用户升级至 V4 系列。
  bool get isLegacyRetiredOfficialCloudModel =>
      isOfficialCloudProvider &&
      LlmModelRegistry.isLegacyRetiredDeepSeekModel(settings.cloudModelName);

  /// 当处于 DeepSeek 官方模式，但保存的模型既不在内置现役 V4 预设中、也未在官方 `/models`
  /// 拉取缓存中验证过（含官方已退役的 `deepseek-chat` / `deepseek-reasoner`）时为 true。
  bool get hasInvalidOfficialCloudModel =>
      isOfficialCloudProvider &&
      !LlmModelRegistry.isValidOfficialDeepSeekModel(
        settings.cloudModelName,
        fetchedOfficialModels: settings.cachedRemoteModels,
      );

  List<String> get _quickSwitchRemoteModels {
    final result = <String>[];
    final seen = <String>{};
    final current = settings.cloudModelName.trim();
    if (isOfficialCloudProvider) {
      // 官方模式下优先置顶当前已选中的合法官方扩展新模型，避免被截断
      if (current.isNotEmpty &&
          LlmModelRegistry.officialPresetByApiName(current) == null &&
          LlmModelRegistry.isValidOfficialDeepSeekModel(
            current,
            fetchedOfficialModels: settings.cachedRemoteModels,
          ) &&
          seen.add(current.toLowerCase())) {
        result.add(current);
      }
      for (final item in settings.cachedRemoteModels) {
        final clean = item.trim();
        if (clean.isEmpty ||
            LlmModelRegistry.isLegacyRetiredDeepSeekModel(clean) ||
            LlmModelRegistry.officialPresetByApiName(clean) != null) {
          continue;
        }
        if (seen.add(clean.toLowerCase())) {
          result.add(clean);
          if (result.length >= 16) break;
        }
      }
    } else {
      for (final item in settings.cachedRemoteModels) {
        final clean = item.trim();
        if (clean.isEmpty) continue;
        if (seen.add(clean)) {
          result.add(clean);
          if (result.length >= 16) break;
        }
      }
    }
    return result;
  }

  List<ResolvedLlmModel> get availableModels => router.availableModels(
    hasCloudApiKey: _hasCloudKey,
    cloudModelName: settings.cloudModelName,
    cloudBaseUrl: settings.cloudBaseUrl,
    customCloudModels: _quickSwitchRemoteModels,
  );

  ResolvedLlmModel? get activeModel => router.resolveActive(
    preferredId: settings.activeModelId,
    hasCloudApiKey: _hasCloudKey,
    cloudModelName: settings.cloudModelName,
    cloudBaseUrl: settings.cloudBaseUrl,
    customCloudModels: _quickSwitchRemoteModels,
  );

  Future<void> selectModel(String modelId) async {
    final cleanId = modelId.trim();
    if (cleanId.isEmpty) return;

    final officialPreset = LlmModelRegistry.officialPresetById(cleanId);
    final customModelName = LlmModelRegistry.parseCustomCloudModelName(cleanId);
    if (officialPreset != null) {
      settings.activeModelId = officialPreset.id;
      settings.cloudModelName = officialPreset.apiModelName;
    } else if (customModelName != null && customModelName.isNotEmpty) {
      settings.cloudModelName = customModelName;
      settings.activeModelId = isOfficialCloudProvider
          ? LlmModelRegistry.officialCloudModelIdFor(customModelName)
          : deepseekCloudModelId;
    } else {
      settings.activeModelId = cleanId;
    }

    await router.onModelSelected(settings.activeModelId);
    await saveSettings();
    notifyListeners();
  }

  void _applyMergedAppearance(Map<String, dynamic> remoteApp) {
    if (_disposed) return;
    var changed = false;
    final rawMode = '${remoteApp['themeMode'] ?? ''}'.trim();
    if (rawMode.isNotEmpty) {
      final parsedMode = ThemeMode.values.firstWhere(
        (m) => m.name == rawMode,
        orElse: () => settings.themeMode,
      );
      if (parsedMode != settings.themeMode) {
        settings.themeMode = parsedMode;
        changed = true;
      }
    }
    if (remoteApp['readerSplitRatio'] != null) {
      final r = PureReadSettings._parseSplitRatio(
        remoteApp['readerSplitRatio'],
        settings.readerSplitRatio,
      );
      if ((r - settings.readerSplitRatio).abs() > 1e-4) {
        settings.readerSplitRatio = r;
        changed = true;
      }
    }
    if (remoteApp['workbenchSplitRatio'] != null) {
      final w = PureReadSettings._parseSplitRatio(
        remoteApp['workbenchSplitRatio'],
        settings.workbenchSplitRatio,
      );
      if ((w - settings.workbenchSplitRatio).abs() > 1e-4) {
        settings.workbenchSplitRatio = w;
        changed = true;
      }
    }
    if (changed) {
      unawaited(saveSettings());
      notifyListeners();
    }
  }

  void _refreshOpenPdfTabsAfterSync() {
    if (_disposed || _openPdfTabs.isEmpty) return;
    final updatedTabs = <PdfJumpTarget>[];
    for (final tab in _openPdfTabs) {
      final freshBook = db.getBook(tab.bookId);
      if (freshBook == null) continue;
      final nextPdfPath = freshBook.pdfPath.isNotEmpty
          ? freshBook.pdfPath
          : tab.pdfPath;
      if (nextPdfPath != tab.pdfPath || freshBook.title != tab.bookTitle) {
        updatedTabs.add(
          PdfJumpTarget(
            bookId: tab.bookId,
            bookTitle: freshBook.title,
            pdfPath: nextPdfPath,
            physicalPage: tab.physicalPage,
            logicalPage: freshBook.toLogicalPage(tab.physicalPage),
            pageOffset: freshBook.pageOffset,
            chapterId: tab.chapterId,
            chapterTitle: tab.chapterTitle,
            paragraphId: tab.paragraphId,
            highlightText: tab.highlightText,
            highlightBBoxes: tab.highlightBBoxes,
          ),
        );
      } else {
        updatedTabs.add(tab);
      }
    }
    _openPdfTabs
      ..clear()
      ..addAll(updatedTabs);
    if (_openPdfTabs.isEmpty) {
      _activePdfTabIndex = 0;
    } else if (_activePdfTabIndex >= _openPdfTabs.length) {
      _activePdfTabIndex = _openPdfTabs.length - 1;
    }
  }

  void _handleRemoteReadingJump(String bookId, int page, String chapterId) {
    if (_disposed) return;
    final book = db.getBook(bookId);
    for (var i = 0; i < _openPdfTabs.length; i++) {
      final tab = _openPdfTabs[i];
      if (tab.bookId == bookId && tab.physicalPage != page) {
        _openPdfTabs[i] = PdfJumpTarget(
          bookId: tab.bookId,
          bookTitle: book?.title ?? tab.bookTitle,
          pdfPath: book?.pdfPath.isNotEmpty == true ? book!.pdfPath : tab.pdfPath,
          physicalPage: page,
          logicalPage: book != null ? book.toLogicalPage(page) : tab.logicalPage,
          pageOffset: book?.pageOffset ?? tab.pageOffset,
          chapterId: chapterId.isNotEmpty ? chapterId : tab.chapterId,
          chapterTitle: tab.chapterTitle,
        );
      }
    }
    if (!_remoteReadingJumpEvents.isClosed) {
      _remoteReadingJumpEvents.add((
        bookId: bookId,
        page: page,
        chapterId: chapterId,
      ));
    }
    notifyListeners();
  }

  /// 记录阅读进度（写入 books 表及全局最近阅读 app_meta，并通知自动云同步）。
  void recordReadingProgress({
    required String bookId,
    required int physicalPage,
    String? chapterId,
    double? readProgress,
    bool triggerAutoSync = true,
  }) {
    if (_disposed || bookId.trim().isEmpty) return;
    db.updateBookReadingProgress(
      bookId: bookId,
      physicalPage: physicalPage,
      chapterId: chapterId,
      readProgress: readProgress,
      updateGlobalLastActive: true,
    );
    notifyDataChanged(triggerCloudAutoSync: triggerAutoSync);
  }

  /// 切换当前活跃阅读库（专业阅读 / 娱乐阅读）并立即原子落盘，确保切库后即使立刻强杀进程，下次启动也直达上次停留的库。
  Future<void> setActiveLibrarySpace(LibrarySpace space) async {
    if (space == LibrarySpace.entertainment) {
      db.ensureEntertainmentDefaultCategory();
    }
    if (settings.activeLibrarySpace == space) return;
    settings.activeLibrarySpace = space;
    _saveSettingsSync();
    _safeNotifyListeners();
  }

  /// 更新并本地持久化流式小说阅读排版、背景主题与翻页模式偏好。
  Future<void> updateNovelReaderPrefs(NovelReaderPrefs prefs) async {
    settings.novelReaderPrefs = prefs;
    _saveSettingsSync();
    _safeNotifyListeners();
  }

  void _saveSettingsSync() {
    try {
      settingsFile.parent.createSync(recursive: true);
      final tmp = File('${settingsFile.path}.tmp');
      tmp.writeAsStringSync(jsonEncode(settings.toJson()), flush: true);
      if (settingsFile.existsSync()) settingsFile.deleteSync();
      tmp.renameSync(settingsFile.path);
    } catch (_) {}
  }

  void openAiWorkbench() => setTopNavIndex(1);

  void openLibraryHome({LibrarySpace? space}) {
    if (space != null) {
      unawaited(setActiveLibrarySpace(space));
    }
    setTopNavIndex(0);
  }

  Future<void> setThemeMode(ThemeMode mode) async {
    settings.themeMode = mode;
    db.setMeta(
      'appearance_updated_at',
      DateTime.now().toUtc().toIso8601String(),
    );
    await saveSettings();
    notifyListeners();
    cloudSync.scheduleAutoSyncIfEnabled();
  }

  Future<void> setReaderSplitRatio(double ratio, {bool persist = true}) async {
    final clamped = ratio.isFinite
        ? ratio.clamp(
            PureReadSettings.minSplitRatio,
            PureReadSettings.maxSplitRatio,
          )
        : PureReadSettings.defaultReaderSplitRatio;
    final changed = (settings.readerSplitRatio - clamped).abs() > 1e-4;
    settings.readerSplitRatio = clamped;
    if (changed) {
      notifyListeners();
    }
    if (persist) {
      db.setMeta(
        'appearance_updated_at',
        DateTime.now().toUtc().toIso8601String(),
      );
      await saveSettings();
      if (changed) {
        cloudSync.scheduleAutoSyncIfEnabled();
      }
    }
  }

  Future<void> setWorkbenchSplitRatio(
    double ratio, {
    bool persist = true,
  }) async {
    final clamped = ratio.isFinite
        ? ratio.clamp(
            PureReadSettings.minSplitRatio,
            PureReadSettings.maxSplitRatio,
          )
        : PureReadSettings.defaultWorkbenchSplitRatio;
    final changed = (settings.workbenchSplitRatio - clamped).abs() > 1e-4;
    settings.workbenchSplitRatio = clamped;
    if (changed) {
      notifyListeners();
    }
    if (persist) {
      db.setMeta(
        'appearance_updated_at',
        DateTime.now().toUtc().toIso8601String(),
      );
      await saveSettings();
      if (changed) {
        cloudSync.scheduleAutoSyncIfEnabled();
      }
    }
  }

  Future<void> saveCloudConfig({
    required String baseUrl,
    required String modelName,
    String? apiKey,
    bool? useCustomEndpoint,
    List<String>? cachedRemoteModels,
  }) async {
    final prevBaseUrl = settings.cloudBaseUrl;
    final cleanBaseInput = baseUrl.trim();
    final effectiveUseCustom =
        useCustomEndpoint ??
        !LlmModelRegistry.isOfficialDeepSeekBaseUrl(cleanBaseInput);

    late final String nextBaseUrl;
    late final String nextModelName;
    var nextActiveModelId = settings.activeModelId;

    if (!effectiveUseCustom) {
      nextBaseUrl = cleanBaseInput.isEmpty
          ? LlmModelRegistry.officialDeepSeekBaseUrl
          : cleanBaseInput;
    } else {
      if (cleanBaseInput.isEmpty) {
        throw ArgumentError('自定义兼容接口必须填写有效的 API 地址。');
      }
      final parsedUri = Uri.tryParse(
        cleanBaseInput.contains('://') ? cleanBaseInput : 'https://$cleanBaseInput',
      );
      if (parsedUri == null || parsedUri.host.trim().isEmpty) {
        throw ArgumentError('API 地址格式无效，请检查是否包含正确的域名或 IP。');
      }
      nextBaseUrl = cleanBaseInput;
    }

    final List<String> effectiveCachedModels;
    if (cachedRemoteModels != null) {
      final seen = <String>{};
      final cleaned = <String>[];
      for (final item in cachedRemoteModels) {
        final trimmed = item.trim();
        if (trimmed.isNotEmpty && seen.add(trimmed)) {
          cleaned.add(trimmed);
        }
      }
      effectiveCachedModels = List<String>.unmodifiable(cleaned);
    } else if (nextBaseUrl == prevBaseUrl) {
      effectiveCachedModels = settings.cachedRemoteModels;
    } else {
      effectiveCachedModels = const [];
    }

    if (!effectiveUseCustom &&
        LlmModelRegistry.isOfficialDeepSeekBaseUrl(nextBaseUrl)) {
      final rawModel = modelName.trim().isEmpty
          ? LlmModelRegistry.defaultCloudModelName
          : modelName.trim();
      if (LlmModelRegistry.isLegacyRetiredDeepSeekModel(rawModel)) {
        throw ArgumentError(
          '模型「$rawModel」已被 DeepSeek 官方退役，请改选现役 DeepSeek V4 主力模型（deepseek-flash / deepseek-v4-pro），或先拉取官方最新可用模型列表。',
        );
      }
      if (!LlmModelRegistry.isValidOfficialDeepSeekModel(
        rawModel,
        fetchedOfficialModels: effectiveCachedModels,
      )) {
        throw ArgumentError(
          'DeepSeek 官方接口暂未识别模型「$rawModel」。请从现役预设（deepseek-flash / deepseek-v4-pro）选择、先点击拉取官方可用模型，或切换至「自定义兼容接口」。',
        );
      }
      final preset = LlmModelRegistry.officialPresetByApiName(rawModel);
      if (preset != null) {
        nextModelName = preset.apiModelName;
      } else {
        final lower = rawModel.toLowerCase();
        nextModelName = effectiveCachedModels.firstWhere(
          (m) => m.toLowerCase() == lower,
          orElse: () => rawModel,
        );
      }
      if (!LlmModelRegistry.isLocalId(nextActiveModelId)) {
        nextActiveModelId = LlmModelRegistry.officialCloudModelIdFor(
          nextModelName,
        );
      }
    } else {
      final rawModel = modelName.trim();
      if (rawModel.isEmpty) {
        throw ArgumentError('请填写或从模型列表选择自定义模型 ID。');
      }
      nextModelName = rawModel;
      if (!LlmModelRegistry.isLocalId(nextActiveModelId)) {
        nextActiveModelId = deepseekCloudModelId;
      }
    }

    settings.useCustomCloudEndpoint =
        effectiveUseCustom ||
        !LlmModelRegistry.isOfficialDeepSeekBaseUrl(nextBaseUrl);
    settings.cloudBaseUrl = nextBaseUrl;
    settings.cloudModelName = nextModelName;
    settings.activeModelId = nextActiveModelId;
    settings.cachedRemoteModels = effectiveCachedModels;

    if (apiKey != null) {
      await secrets.write(apiKey.trim());
    }
    await saveSettings();
    await refreshEnvironment();
  }

  /// 向当前（或指定覆盖的）云端兼容接口拉取可用模型列表，并缓存到持久化设置中。
  /// 严禁打印或回显明文 API Key。
  Future<List<String>> fetchRemoteCloudModels({
    String? baseUrlOverride,
    String? apiKeyOverride,
  }) async {
    final targetBase = (baseUrlOverride ?? '').trim().isNotEmpty
        ? baseUrlOverride!.trim()
        : settings.cloudBaseUrl;
    final overrideKey = (apiKeyOverride ?? '').trim();
    final resolvedKey = overrideKey.isNotEmpty
        ? overrideKey
        : ((await secrets.read()) ?? '').trim();
    if (resolvedKey.isEmpty) {
      throw StateError('请先填写或保存 API Key，再获取可用模型列表。');
    }
    final models = await router.fetchCloudModels(
      baseUrl: targetBase,
      apiKey: resolvedKey,
    );
    settings.cachedRemoteModels = List<String>.unmodifiable(models);
    await saveSettings();
    notifyListeners();
    return models;
  }

  /// 重命名指定书籍，同步刷新已打开的 PDF 对照标签页标题并通知全局界面更新。
  PureBook renameBook(String bookId, String newTitle) {
    final cleanTitle = newTitle.trim();
    db.renameBook(bookId, cleanTitle);
    for (var i = 0; i < _openPdfTabs.length; i++) {
      final tab = _openPdfTabs[i];
      if (tab.bookId == bookId) {
        _openPdfTabs[i] = PdfJumpTarget(
          bookId: tab.bookId,
          bookTitle: cleanTitle,
          pdfPath: tab.pdfPath,
          physicalPage: tab.physicalPage,
          logicalPage: tab.logicalPage,
          pageOffset: tab.pageOffset,
          chapterId: tab.chapterId,
          chapterTitle: tab.chapterTitle,
          paragraphId: tab.paragraphId,
          highlightText: tab.highlightText,
          highlightBBoxes: tab.highlightBBoxes,
        );
      }
    }
    if (_knowledgeExtraction?.bookId == bookId) {
      _knowledgeExtraction = _knowledgeExtraction!.copyWith(
        bookTitle: cleanTitle,
      );
    }
    final updated = db.getBook(bookId);
    if (updated == null) {
      throw StateError('书籍不存在：$bookId');
    }
    notifyDataChanged();
    return updated;
  }

  /// 删除指定书籍：若正在后台提炼该书则先安全停止，同时关闭已打开的 PDF 标签页并清理本地封面缓存。
  void deleteBookAndCleanup(String bookId) {
    if (_knowledgeExtraction?.bookId == bookId) {
      cancelKnowledgeExtraction();
    }
    final existing = db.getBook(bookId);
    _openPdfTabs.removeWhere((tab) => tab.bookId == bookId);
    if (_openPdfTabs.isEmpty) {
      _activePdfTabIndex = 0;
    } else if (_activePdfTabIndex >= _openPdfTabs.length) {
      _activePdfTabIndex = _openPdfTabs.length - 1;
    }
    db.deleteBook(bookId);
    db.recordDeletedBook(bookId);
    if (existing != null && existing.coverPath.isNotEmpty) {
      _deleteManagedBookFileQuietly(existing.coverPath);
    }
    notifyDataChanged();
  }

  /// 为指定书籍导入并持久化自定义封面图片（原子拷贝至应用书库目录，绕过外部路径权限失效与旧图缓存）。
  Future<PureBook> setBookCoverImage({
    required String bookId,
    required File sourceImage,
  }) async {
    final existing = db.getBook(bookId);
    if (existing == null) {
      throw StateError('未找到该书籍：$bookId');
    }
    if (!await sourceImage.exists()) {
      throw FileSystemException('封面图片文件不存在', sourceImage.path);
    }
    final bytes = await sourceImage.readAsBytes();
    if (bytes.isEmpty) {
      throw StateError('所选图片为空文件');
    }
    const maxCoverBytes = 20 * 1024 * 1024;
    if (bytes.length > maxCoverBytes) {
      throw StateError('封面图片不能超过 20 MB');
    }

    const allowedExts = {
      'png',
      'jpg',
      'jpeg',
      'webp',
      'gif',
      'bmp',
      'heic',
      'heif',
    };
    final rawExt = p
        .extension(sourceImage.path)
        .replaceFirst('.', '')
        .toLowerCase();
    final safeExt = allowedExts.contains(rawExt) ? rawExt : 'jpg';

    await booksDir.create(recursive: true);
    final stamp = DateTime.now().toUtc().microsecondsSinceEpoch;
    final targetPath = p.join(booksDir.path, '${bookId}_cover_$stamp.$safeExt');
    final tmpFile = File('$targetPath.tmp');
    await tmpFile.writeAsBytes(bytes, flush: true);
    final targetFile = File(targetPath);
    if (await targetFile.exists()) {
      await targetFile.delete();
    }
    await tmpFile.rename(targetPath);

    final previousCoverPath = existing.coverPath;
    db.updateBookCoverPath(bookId, targetPath);

    if (previousCoverPath.isNotEmpty && previousCoverPath != targetPath) {
      _deleteManagedBookFileQuietly(previousCoverPath);
    }

    if (!_disposed) {
      notifyDataChanged();
    }
    return db.getBook(bookId) ?? existing.copyWith(coverPath: targetPath);
  }

  /// 清除指定书籍的自定义封面并恢复默认封面。
  Future<void> clearBookCoverImage(String bookId) async {
    final existing = db.getBook(bookId);
    if (existing == null) return;
    final previousCoverPath = existing.coverPath;
    db.updateBookCoverPath(bookId, '');
    if (previousCoverPath.isNotEmpty) {
      _deleteManagedBookFileQuietly(previousCoverPath);
    }
    if (!_disposed) {
      notifyDataChanged();
    }
  }

  /// 仅安全删除位于 `booksDir` 内部由应用托管的旧封面文件，绝不误删外部相册原图。
  void _deleteManagedBookFileQuietly(String filePath) {
    try {
      final clean = filePath.trim();
      if (clean.isEmpty) return;
      final normalizedRoot = p.normalize(booksDir.absolute.path).toLowerCase();
      final normalizedFile = p.normalize(File(clean).absolute.path).toLowerCase();
      if (!normalizedFile.startsWith(normalizedRoot)) return;
      final f = File(clean);
      if (f.existsSync()) {
        unawaited(FileImage(f).evict());
        f.deleteSync();
      }
    } catch (_) {}
  }

  Future<void> saveSettings() async {
    try {
      await settingsFile.parent.create(recursive: true);
      final tmp = File('${settingsFile.path}.tmp');
      await tmp.writeAsString(jsonEncode(settings.toJson()), flush: true);
      if (await settingsFile.exists()) await settingsFile.delete();
      await tmp.rename(settingsFile.path);
    } catch (_) {}
  }

  void setTopNavIndex(int index) {
    if (_topNavIndex == index) return;
    _topNavIndex = index;
    notifyListeners();
  }

  void notifyDataChanged({bool triggerCloudAutoSync = true}) {
    _dataRevision++;
    notifyListeners();
    if (triggerCloudAutoSync) {
      cloudSync.scheduleAutoSyncIfEnabled();
    }
  }

  // ---- 简洁对话项目与会话管理（ChatGPT Projects 风格） ----

  List<ChatProject> listChatProjects() => db.listChatProjects();

  List<ChatSession> listChatSessions({String? projectId}) =>
      db.listChatSessions(projectId: projectId);

  /// 获取当前激活会话的问答记录；处于全新空白对话时返回空列表。
  List<QaTurn> listActiveQaTurns() {
    if (_activeSessionId != null && _activeSessionId!.isNotEmpty) {
      return db.listQaTurns(sessionId: _activeSessionId);
    }
    return const [];
  }

  /// 将旧版无 session_id 的问答记录平滑归档到默认会话，避免升级后历史记录丢失。
  void migrateLegacyTurnsIfNeeded() {
    final legacy = db.listQaTurns(sessionId: '', limit: 1);
    if (legacy.isEmpty) return;
    final now = DateTime.now().toUtc();
    final sessionId = 'sess_legacy_${now.microsecondsSinceEpoch}';
    final rawQ = QaAttachmentCodec.decodeQuestion(legacy.first.question).question;
    final title = _deriveSessionTitle(rawQ);
    db.upsertChatSession(
      ChatSession(
        id: sessionId,
        projectId: '',
        title: title,
        createdAt: legacy.first.createdAt,
        updatedAt: now,
      ),
    );
    for (final turn in db.listQaTurns(sessionId: '', limit: 200)) {
      db.upsertQaTurn(turn.copyWith(sessionId: sessionId));
    }
  }

  ChatProject createChatProject({
    required String name,
    String instruction = '',
    List<String> bookIds = const [],
  }) {
    final now = DateTime.now().toUtc();
    final project = ChatProject(
      id: 'proj_${now.microsecondsSinceEpoch}',
      name: name.trim(),
      instruction: instruction.trim(),
      bookIds: bookIds.toSet().toList(growable: false),
      createdAt: now,
      updatedAt: now,
    );
    db.upsertChatProject(project);
    _activeProjectId = project.id;
    _activeSessionId = null;
    notifyDataChanged();
    return project;
  }

  void updateChatProject(ChatProject project) {
    db.upsertChatProject(project.copyWith(updatedAt: DateTime.now().toUtc()));
    notifyDataChanged();
  }

  void deleteChatProject(String projectId) {
    db.deleteChatProject(projectId);
    if (_activeProjectId == projectId) {
      _activeProjectId = null;
      _activeSessionId = null;
    }
    notifyDataChanged();
  }

  /// 切换到指定项目（或传 null 退出项目回到自由对话）。
  /// 切入已有项目时自动打开该项目最近一条对话（若无则处于项目空白新对话）。
  void selectChatProject(String? projectId) {
    final cleanId = (projectId == null || projectId.trim().isEmpty)
        ? null
        : projectId.trim();
    _activeProjectId = cleanId;
    if (cleanId != null) {
      final sessions = db.listChatSessions(projectId: cleanId, limit: 1);
      _activeSessionId = sessions.isNotEmpty ? sessions.first.id : null;
    } else {
      _activeSessionId = null;
    }
    notifyDataChanged();
  }

  /// 开启新对话（默认留在当前项目内；可传 projectId 覆盖）。
  void startNewChat({String? projectId, bool clearProject = false}) {
    if (clearProject) {
      _activeProjectId = null;
    } else if (projectId != null) {
      _activeProjectId = projectId.isEmpty ? null : projectId;
    }
    _activeSessionId = null;
    notifyDataChanged();
  }

  void selectChatSession(String sessionId) {
    final session = db.getChatSession(sessionId);
    if (session == null) return;
    _activeProjectId = session.projectId.isEmpty ? null : session.projectId;
    _activeSessionId = session.id;
    notifyDataChanged();
  }

  void deleteChatSession(String sessionId) {
    db.deleteChatSession(sessionId);
    if (_activeSessionId == sessionId) {
      _activeSessionId = null;
    }
    notifyDataChanged();
  }

  /// 在用户发送消息时确保已有持久化会话，并刷新会话与所属项目的活跃时间。
  String ensureActiveSessionForQuestion(String cleanQuestion) {
    final now = DateTime.now().toUtc();
    final existing = activeSession;
    if (existing != null) {
      db.upsertChatSession(existing.copyWith(updatedAt: now));
      final proj = activeProject;
      if (proj != null) {
        db.upsertChatProject(proj.copyWith(updatedAt: now));
      }
      return existing.id;
    }
    final session = ChatSession(
      id: 'sess_${now.microsecondsSinceEpoch}',
      projectId: _activeProjectId ?? '',
      title: _deriveSessionTitle(cleanQuestion),
      createdAt: now,
      updatedAt: now,
    );
    db.upsertChatSession(session);
    final proj = activeProject;
    if (proj != null) {
      db.upsertChatProject(proj.copyWith(updatedAt: now));
    }
    _activeSessionId = session.id;
    notifyDataChanged();
    return session.id;
  }

  static String _deriveSessionTitle(String raw) {
    final compact = raw.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (compact.isEmpty) return '新对话';
    if (compact.characters.length <= 22) return compact;
    return '${compact.characters.take(22)}…';
  }

  /// Opens or updates a PDF target tab. On desktop (`isWide == true`) it opens
  /// side-by-side supporting multiple simultaneous PDF comparison tabs; on mobile
  /// (`isWide == false`) it fires the 82% height bottom preview drawer.
  void openPdfEvidence(PdfJumpTarget target, {required bool isWide}) {
    db.updateBookReadingProgress(
      bookId: target.bookId,
      physicalPage: target.physicalPage,
      chapterId: target.chapterId.isNotEmpty ? target.chapterId : null,
      updateGlobalLastActive: true,
    );
    cloudSync.scheduleAutoSyncIfEnabled();

    final existingIdx = _openPdfTabs.indexWhere((t) => t.bookId == target.bookId);
    if (existingIdx >= 0) {
      _openPdfTabs[existingIdx] = target;
      _activePdfTabIndex = existingIdx;
    } else {
      _openPdfTabs.add(target);
      _activePdfTabIndex = _openPdfTabs.length - 1;
    }
    notifyListeners();

    if (!isWide) {
      onMobilePdfPreviewRequested?.call(target);
    }
  }

  void selectPdfTab(int index) {
    if (index < 0 || index >= _openPdfTabs.length) return;
    _activePdfTabIndex = index;
    notifyListeners();
  }

  void closePdfTab(int index) {
    if (index < 0 || index >= _openPdfTabs.length) return;
    _openPdfTabs.removeAt(index);
    if (_openPdfTabs.isEmpty) {
      _activePdfTabIndex = 0;
    } else if (_activePdfTabIndex >= _openPdfTabs.length) {
      _activePdfTabIndex = _openPdfTabs.length - 1;
    }
    notifyListeners();
  }

  Future<File> exportBookPrpak(String bookId, File destination) =>
      PrpakCodec.exportBook(db: db, bookId: bookId, outputFile: destination);

  Future<PureBook> importBookPrpak(File archiveFile) async {
    final book = await PrpakCodec.importArchive(
      db: db,
      prpakFile: archiveFile,
      booksStorageDir: booksDir,
    );
    notifyDataChanged();
    return book;
  }

  // ---- Offline SenseVoice Voice Recording -> Text ----
  Future<void> startVoiceCapture() async {
    if (_recordingVoice || _transcribingVoice) return;
    if (speechModel == null || !await speechModel!.ready()) {
      throw StateError('请先在「设置 -> 语音输入」中下载离线语音模型。');
    }
    final rec = AudioRecorder();
    final hasPerm = await rec.hasPermission();
    if (!hasPerm) {
      await rec.dispose();
      throw StateError('未获得麦克风权限，无法启动离线语音输入。');
    }
    final tmpDir = await getTemporaryDirectory();
    final wavPath = p.join(
      tmpDir.path,
      'pureread_voice_${DateTime.now().millisecondsSinceEpoch}.wav',
    );
    await rec.start(
      const RecordConfig(
        encoder: AudioEncoder.wav,
        sampleRate: 16000,
        numChannels: 1,
      ),
      path: wavPath,
    );
    _recorder = rec;
    _recordingFilePath = wavPath;
    _recordingVoice = true;
    notifyListeners();
  }

  Future<String> stopVoiceCaptureAndTranscribe() async {
    if (!_recordingVoice || _recorder == null) return '';
    _recordingVoice = false;
    _transcribingVoice = true;
    notifyListeners();

    final rec = _recorder!;
    _recorder = null;
    String? recordedPath;
    try {
      recordedPath = await rec.stop();
    } finally {
      await rec.dispose();
    }
    final audioPath = recordedPath ?? _recordingFilePath;
    _recordingFilePath = null;
    if (audioPath == null || !await File(audioPath).exists()) {
      _transcribingVoice = false;
      notifyListeners();
      return '';
    }

    try {
      final transcriber = OfflineTranscriber();
      final result = await transcriber.transcribe(
        audioPath: audioPath,
        modelDirectory: speechModel!.directory.path,
        onProgress: (_, _) {},
      );
      return result.text.trim();
    } finally {
      _transcribingVoice = false;
      notifyListeners();
      try {
        await File(audioPath).delete();
      } catch (_) {}
    }
  }

  void _safeNotifyListeners() {
    if (_disposed) return;
    notifyListeners();
  }

  void _emitExtractionEvent(KnowledgeExtractionEvent event) {
    if (_disposed || _extractionEvents.isClosed) return;
    _extractionEvents.add(event);
  }

  static String cleanTaskErrorText(Object error) {
    if (error is SocketException ||
        error is HttpException ||
        error is HandshakeException) {
      return publicAiFailure(error);
    }
    var msg = '$error'.trim();
    if (msg.contains('TimeoutException')) {
      return '请求超时，请检查手机网络或稍后重试。';
    }
    for (final prefix in const [
      'Bad state: ',
      'Exception: ',
      'Invalid argument(s): ',
    ]) {
      if (msg.startsWith(prefix)) {
        msg = msg.substring(prefix.length).trim();
      }
    }
    return msg.isEmpty ? '未知错误' : msg;
  }

  /// 应用级 PDF 导入建库（切换至主页不丢失进度状态）。
  Future<PureBook> importPdfBook({
    required File sourcePdf,
    required String categoryId,
    required String discipline,
  }) async {
    if (isLibraryTaskBusy) {
      throw StateError('当前已有后台文库任务正在进行，请稍候。');
    }
    _indexingBookId = null;
    _indexingProgress = const IndexingProgress(
      stage: '正在导入书籍并提取目录…',
      progress: 0.02,
    );
    _safeNotifyListeners();
    try {
      final book = await indexer.importAndIndexPdf(
        sourcePdf: sourcePdf,
        categoryId: categoryId,
        discipline: discipline,
        onProgress: (prog) {
          if (_disposed) return;
          _indexingProgress = prog;
          _safeNotifyListeners();
        },
      );
      _indexingProgress = null;
      _indexingBookId = null;
      if (!_disposed) {
        notifyDataChanged();
      }
      return book;
    } catch (_) {
      _indexingProgress = null;
      _indexingBookId = null;
      _safeNotifyListeners();
      rethrow;
    }
  }

  /// 应用级整本小说导入（覆盖 TXT / EPUB / MOBI / AZW3 / FB2 / MD / HTML / PDF + 自动目录识别）。
  Future<({PureBook book, int chapterCount, String tocStrategyLabel})>
  importNovelBook({
    required File sourceFile,
    String? categoryId,
    LibrarySpace librarySpace = LibrarySpace.entertainment,
    String? titleOverride,
    NovelTocRuleMode tocMode = NovelTocRuleMode.auto,
    String? customRegexPattern,
  }) async {
    if (isLibraryTaskBusy) {
      throw StateError('当前已有后台文库任务正在进行，请稍候。');
    }
    final effectiveCatId = (categoryId != null && categoryId.trim().isNotEmpty)
        ? categoryId.trim()
        : (librarySpace == LibrarySpace.entertainment
              ? db.ensureEntertainmentDefaultCategory().id
              : PureReadDb.defaultProfessionalCategoryId);

    _indexingBookId = null;
    _indexingProgress = const IndexingProgress(
      stage: '正在导入小说并识别整本目录…',
      progress: 0.04,
    );
    _safeNotifyListeners();
    try {
      final result = await novelImporter.importNovelFile(
        sourceFile: sourceFile,
        categoryId: effectiveCatId,
        librarySpace: librarySpace,
        titleOverride: titleOverride,
        tocMode: tocMode,
        customRegexPattern: customRegexPattern,
        onProgress: (prog) {
          if (_disposed) return;
          _indexingProgress = prog;
          _safeNotifyListeners();
        },
      );
      _indexingProgress = null;
      _indexingBookId = null;
      if (!_disposed) {
        notifyDataChanged();
      }
      return result;
    } catch (_) {
      _indexingProgress = null;
      _indexingBookId = null;
      _safeNotifyListeners();
      rethrow;
    }
  }

  /// 一键按指定模式或自定义正则重新识别已导入流式小说的全书目录。
  Future<({PureBook book, int chapterCount, String tocStrategyLabel})>
  rebuildNovelToc({
    required String bookId,
    required NovelTocRuleMode mode,
    String? customRegexPattern,
  }) async {
    final result = await novelImporter.rebuildNovelToc(
      bookId: bookId,
      mode: mode,
      customRegexPattern: customRegexPattern,
    );
    if (!_disposed) {
      notifyDataChanged();
    }
    return result;
  }

  /// 应用级重新提取书籍目录（切换至主页不丢失进度状态）。
  Future<PureBook> reextractBookToc(String bookId) async {
    if (isLibraryTaskBusy) {
      throw StateError('当前已有后台文库任务正在进行，请稍候。');
    }
    _indexingBookId = bookId;
    _indexingProgress = const IndexingProgress(
      stage: '正在提取目录…',
      progress: 0.05,
    );
    _safeNotifyListeners();
    try {
      final updated = await indexer.reextractBookToc(
        bookId,
        onProgress: (prog) {
          if (_disposed) return;
          _indexingProgress = prog;
          _safeNotifyListeners();
        },
      );
      _indexingProgress = null;
      _indexingBookId = null;
      if (!_disposed) {
        notifyDataChanged();
      }
      return updated;
    } catch (_) {
      _indexingProgress = null;
      _indexingBookId = null;
      _safeNotifyListeners();
      rethrow;
    }
  }

  /// 停止当前正在后台运行的知识点提炼任务（用户主动停止或 App 退出时调用）。
  void cancelKnowledgeExtraction() {
    final token = _extractionCancelToken;
    if (token == null) return;
    token.cancel();
    if (_knowledgeExtraction != null && !_knowledgeExtraction!.cancelling) {
      _knowledgeExtraction = _knowledgeExtraction!.copyWith(cancelling: true);
      _safeNotifyListeners();
    }
  }

  /// 应用级单节/单章后台知识点提炼：离开文库返回主页仍持续运行并在完成后自动落库与通知。
  Future<void> startSingleChapterExtraction({
    required PureBook book,
    required TocNode chapter,
    String? overrideModelId,
  }) async {
    if (isLibraryTaskBusy || _disposed) return;
    final modelId = overrideModelId ?? activeModel?.id;
    if (modelId == null || modelId.isEmpty) {
      _emitExtractionEvent(
        KnowledgeExtractionEvent(
          message: '请先在设置中配置 DeepSeek Key 或下载本地 Qwen 模型',
          isError: true,
        ),
      );
      return;
    }

    final token = AiCancelToken();
    _extractionCancelToken = token;
    _knowledgeExtraction = KnowledgeExtractionProgress(
      bookId: book.id,
      bookTitle: book.title,
      completed: 0,
      total: 1,
      currentTitle: chapter.title,
      currentUnitId: chapter.id,
      targetUnitIds: Set<String>.unmodifiable({chapter.id}),
      unitWord: '节',
      isBatch: false,
    );
    _safeNotifyListeners();

    try {
      final isCloud = !LlmModelRegistry.isLocalId(modelId);
      final apiKey = isCloud ? (await secrets.read() ?? '') : '';
      if (_disposed || token.isCancelled) {
        throw const AiRequestCancelled();
      }
      final pts = await indexer.distillChapterKeyPoints(
        book: book,
        chapter: chapter,
        providerModelId: modelId,
        cloudBaseUrl: settings.cloudBaseUrl,
        cloudApiKey: apiKey,
        cloudModelName: settings.cloudModelName,
        cancelToken: token,
      );
      if (_disposed) return;
      _knowledgeExtraction = null;
      if (_extractionCancelToken == token) _extractionCancelToken = null;
      notifyDataChanged();
      _emitExtractionEvent(
        KnowledgeExtractionEvent(
          message: '《${chapter.title}》已提取 ${pts.length} 个知识点',
        ),
      );
    } catch (error) {
      if (_disposed) return;
      final cancelled = token.isCancelled || error is AiRequestCancelled;
      _knowledgeExtraction = null;
      if (_extractionCancelToken == token) _extractionCancelToken = null;
      _safeNotifyListeners();
      if (cancelled) {
        _emitExtractionEvent(
          KnowledgeExtractionEvent(
            message: '已停止提取《${chapter.title}》',
            isCancelled: true,
          ),
        );
      } else {
        _emitExtractionEvent(
          KnowledgeExtractionEvent(
            message: '提取知识点失败：${cleanTaskErrorText(error)}',
            isError: true,
            durationSeconds: 6,
            retryBookId: book.id,
            retryChapterId: chapter.id,
            retryOverrideModelId: overrideModelId,
          ),
        );
      }
    } finally {
      if (_extractionCancelToken == token) {
        _extractionCancelToken = null;
      }
      if (_knowledgeExtraction != null) {
        _knowledgeExtraction = null;
        _safeNotifyListeners();
      }
    }
  }

  /// 应用级批量后台知识点提炼：
  /// - 由全局控制器持有生命周期，返回主页、切换书籍或进入设置页均不会中断；
  /// - 每完成一节立即落库并通知全局刷新（书架卡片/目录/主页进度胶囊同步实时更新）；
  /// - 仅在用户主动点击「停止」、删除对应书本或应用退出时才会取消。
  Future<void> startBatchKnowledgeExtraction({
    required PureBook book,
    required List<TocNode> chapters,
    required String modelId,
    String? unitWord,
    bool skipExisting = false,
  }) async {
    if (chapters.isEmpty || isLibraryTaskBusy || _disposed) return;

    final resolvedUnitWord =
        unitWord ??
        (() {
          final allNodes = db.listTocNodes(book.id, substantiveOnly: true);
          final chTargets = BookIndexer.resolveChapterGroups(allNodes);
          final summary = BookIndexer.summarizeBookKnowledge(allNodes);
          final hasSubsections =
              summary.totalUnits > chTargets.length ||
              chTargets.any((c) => !BookIndexer.isLeafTocNode(c, allNodes));
          return hasSubsections ? '节' : '章';
        })();

    final targetIds = Set<String>.unmodifiable(chapters.map((c) => c.id));
    final token = AiCancelToken();
    _extractionCancelToken = token;
    _knowledgeExtraction = KnowledgeExtractionProgress(
      bookId: book.id,
      bookTitle: book.title,
      completed: 0,
      total: chapters.length,
      currentTitle: chapters.first.title,
      currentUnitId: chapters.first.id,
      targetUnitIds: targetIds,
      unitWord: resolvedUnitWord,
      isBatch: true,
    );
    _safeNotifyListeners();

    var succeededSoFar = 0;
    var failedSoFar = 0;

    try {
      final isCloud = !LlmModelRegistry.isLocalId(modelId);
      final apiKey = isCloud ? (await secrets.read() ?? '') : '';
      if (_disposed) return;
      final result = await indexer.distillChaptersBatch(
        book: book,
        chapters: chapters,
        providerModelId: modelId,
        cloudBaseUrl: settings.cloudBaseUrl,
        cloudApiKey: apiKey,
        cloudModelName: settings.cloudModelName,
        cancelToken: token,
        skipExisting: skipExisting,
        onChapterStart: (completed, total, current) {
          if (_disposed) return;
          final latestBookTitle = db.getBook(book.id)?.title ?? book.title;
          _knowledgeExtraction = KnowledgeExtractionProgress(
            bookId: book.id,
            bookTitle: latestBookTitle,
            completed: completed,
            total: total,
            currentTitle: current.title,
            currentUnitId: current.id,
            targetUnitIds: targetIds,
            unitWord: resolvedUnitWord,
            isBatch: true,
            succeeded: succeededSoFar,
            failed: failedSoFar,
            cancelling: token.isCancelled,
          );
          _safeNotifyListeners();
        },
        onChapterDone: (completed, total, _) {
          if (_disposed) return;
          succeededSoFar++;
          final latestBookTitle = db.getBook(book.id)?.title ?? book.title;
          _knowledgeExtraction = KnowledgeExtractionProgress(
            bookId: book.id,
            bookTitle: latestBookTitle,
            completed: completed,
            total: total,
            currentTitle: completed < chapters.length
                ? chapters[completed].title
                : '',
            currentUnitId: completed < chapters.length
                ? chapters[completed].id
                : '',
            targetUnitIds: targetIds,
            unitWord: resolvedUnitWord,
            isBatch: true,
            succeeded: succeededSoFar,
            failed: failedSoFar,
            cancelling: token.isCancelled,
          );
          notifyDataChanged();
        },
        onChapterSkipped: (completed, total, _) {
          if (_disposed) return;
          final latestBookTitle = db.getBook(book.id)?.title ?? book.title;
          _knowledgeExtraction = KnowledgeExtractionProgress(
            bookId: book.id,
            bookTitle: latestBookTitle,
            completed: completed,
            total: total,
            currentTitle: completed < chapters.length
                ? chapters[completed].title
                : '',
            currentUnitId: completed < chapters.length
                ? chapters[completed].id
                : '',
            targetUnitIds: targetIds,
            unitWord: resolvedUnitWord,
            isBatch: true,
            succeeded: succeededSoFar,
            failed: failedSoFar,
            cancelling: token.isCancelled,
          );
          _safeNotifyListeners();
        },
        onChapterError: (completed, total, _, _) {
          if (_disposed) return;
          failedSoFar++;
          final latestBookTitle = db.getBook(book.id)?.title ?? book.title;
          _knowledgeExtraction = KnowledgeExtractionProgress(
            bookId: book.id,
            bookTitle: latestBookTitle,
            completed: completed,
            total: total,
            currentTitle: completed < chapters.length
                ? chapters[completed].title
                : '',
            currentUnitId: completed < chapters.length
                ? chapters[completed].id
                : '',
            targetUnitIds: targetIds,
            unitWord: resolvedUnitWord,
            isBatch: true,
            succeeded: succeededSoFar,
            failed: failedSoFar,
            cancelling: token.isCancelled,
          );
          _safeNotifyListeners();
        },
      );
      if (_disposed) return;
      _knowledgeExtraction = null;
      if (_extractionCancelToken == token) _extractionCancelToken = null;
      notifyDataChanged();

      final reason = result.lastError == null
          ? ''
          : cleanTaskErrorText(result.lastError!);
      final String msg;
      if (result.cancelled) {
        msg = result.failed > 0
            ? '已停止提取，完成 ${result.succeeded} $resolvedUnitWord，失败 ${result.failed} $resolvedUnitWord'
            : '已停止提取，完成 ${result.succeeded} $resolvedUnitWord';
      } else if (result.failed == 0) {
        msg = '知识点提取完成：共 ${result.succeeded} $resolvedUnitWord';
      } else if (result.succeeded == 0) {
        msg = reason.isNotEmpty
            ? '提炼失败（共 ${result.failed} $resolvedUnitWord未通过）：$reason'
            : '提炼失败：共 ${result.failed} $resolvedUnitWord未通过';
      } else {
        msg = reason.isNotEmpty
            ? '完成 ${result.succeeded} $resolvedUnitWord，失败 ${result.failed} $resolvedUnitWord（$reason）'
            : '完成 ${result.succeeded} $resolvedUnitWord，失败 ${result.failed} $resolvedUnitWord';
      }
      _emitExtractionEvent(
        KnowledgeExtractionEvent(
          message: msg,
          isError: !result.cancelled && result.failed > 0,
          isCancelled: result.cancelled,
          durationSeconds: result.failed > 0 ? 6 : 3,
        ),
      );
    } catch (error) {
      if (_disposed) return;
      _knowledgeExtraction = null;
      if (_extractionCancelToken == token) _extractionCancelToken = null;
      _safeNotifyListeners();
      _emitExtractionEvent(
        KnowledgeExtractionEvent(
          message: '批量提取失败：${cleanTaskErrorText(error)}',
          isError: true,
          durationSeconds: 6,
        ),
      );
    } finally {
      if (_extractionCancelToken == token) {
        _extractionCancelToken = null;
      }
      if (_knowledgeExtraction != null) {
        _knowledgeExtraction = null;
        _safeNotifyListeners();
      }
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _extractionCancelToken?.cancel();
    _extractionCancelToken = null;
    _knowledgeExtraction = null;
    _indexingProgress = null;
    unawaited(_extractionEvents.close());
    unawaited(_remoteReadingJumpEvents.close());
    modelManager.removeListener(_onDependencyChanged);
    runtimeManager.removeListener(_onDependencyChanged);
    tsnet.removeListener(_onDependencyChanged);
    cloudSync.removeListener(_onDependencyChanged);
    cloudSync.dispose();
    unawaited(syncServer.stop());
    unawaited(_recorder?.dispose());
    db.close();
    super.dispose();
  }
}
