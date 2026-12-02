import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

import '../ai/local_llm/llm_model_registry.dart';
import '../ai/local_llm/local_model_manager.dart';
import '../speech/speech_model.dart';
import '../state/pureread_controller.dart';
import '../sync/cloud/cloud_drive_models.dart';
import '../sync/pureread_sync_client.dart';
import '../sync/pureread_sync_server.dart';
import '../sync/tsnet_models.dart';
import '../theme/pureread_theme.dart';
import 'cloud_sync_section.dart';
import 'liquid_glass.dart';
import 'motion_primitives.dart';

/// Minimalist Liquid Glass Settings & Sync page:
/// Keeps only user-essential controls without exposing low-level implementation jargon.
class SettingsSyncPage extends StatefulWidget {
  const SettingsSyncPage({super.key, required this.controller});

  final PureReadController controller;

  static const String appVersion = '1.0.0';

  @override
  State<SettingsSyncPage> createState() => _SettingsSyncPageState();
}

class _SettingsSyncPageState extends State<SettingsSyncPage> {
  late final TextEditingController _baseUrlCtrl;
  late final TextEditingController _modelNameCtrl;
  final TextEditingController _apiKeyCtrl = TextEditingController();
  final TextEditingController _tsAuthKeyCtrl = TextEditingController();
  late final TextEditingController _syncEndpointCtrl;

  late bool _useCustomEndpoint;
  late String _selectedOfficialModelName;
  late String _lastSyncedCloudModelName;
  late bool _lastSyncedUseCustom;
  bool _customInputsDirty = false;

  bool _showAdvancedSync = false;
  bool _showSyncAuthKey = false;
  bool _savingCloud = false;
  bool _fetchingRemoteModels = false;
  List<String> _fetchedRemoteModels = const [];
  String? _remoteCheckMessage;
  String? _remoteCheckError;

  bool _loadingRemoteBooks = false;
  List<RemoteBookSummary> _remoteBooks = const [];
  String? _pullingBookId;
  double _pullProgress = 0;
  String _pullStatus = '';
  String? _syncError;

  @override
  void initState() {
    super.initState();
    final settings = widget.controller.settings;
    _useCustomEndpoint = !widget.controller.isOfficialCloudProvider;
    final officialPool = widget.controller.isOfficialCloudProvider
        ? settings.cachedRemoteModels
        : const <String>[];
    _selectedOfficialModelName = _resolveValidOfficialSelection(
      settings.cloudModelName,
      officialPool,
    );
    _lastSyncedCloudModelName = settings.cloudModelName;
    _lastSyncedUseCustom = _useCustomEndpoint;

    _baseUrlCtrl = TextEditingController(
      text: _useCustomEndpoint ? settings.cloudBaseUrl : '',
    );
    _modelNameCtrl = TextEditingController(
      text: settings.cloudModelName,
    );
    _syncEndpointCtrl = TextEditingController(
      text: settings.lastSyncEndpoint,
    );
    widget.controller.addListener(_onChanged);
    widget.controller.cloudSync.addListener(_onChanged);
    widget.controller.tsnet.addListener(_onChanged);
    widget.controller.speechModel?.addListener(_onChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      widget.controller.tsnet.refreshStatus();
      widget.controller.speechModel?.refresh();
    });
  }

  String _resolveValidOfficialSelection(
    String rawModelName,
    List<String> officialPool,
  ) {
    final preset = LlmModelRegistry.officialPresetByApiName(rawModelName);
    if (preset != null) return preset.apiModelName;
    if (LlmModelRegistry.isValidOfficialDeepSeekModel(
      rawModelName,
      fetchedOfficialModels: officialPool,
    )) {
      final lower = rawModelName.trim().toLowerCase();
      return officialPool.firstWhere(
        (m) => m.trim().toLowerCase() == lower,
        orElse: () => rawModelName.trim(),
      );
    }
    return '';
  }

  List<String> _extraOfficialModels(List<String> sourceModels) {
    final seen = <String>{};
    final result = <String>[];
    for (final raw in sourceModels) {
      final clean = raw.trim();
      if (clean.isEmpty ||
          LlmModelRegistry.isLegacyRetiredDeepSeekModel(clean) ||
          LlmModelRegistry.officialPresetByApiName(clean) != null) {
        continue;
      }
      if (seen.add(clean.toLowerCase())) {
        result.add(clean);
      }
    }
    return result;
  }

  @override
  void didUpdateWidget(covariant SettingsSyncPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_onChanged);
      oldWidget.controller.cloudSync.removeListener(_onChanged);
      oldWidget.controller.tsnet.removeListener(_onChanged);
      oldWidget.controller.speechModel?.removeListener(_onChanged);
      widget.controller.addListener(_onChanged);
      widget.controller.cloudSync.addListener(_onChanged);
      widget.controller.tsnet.addListener(_onChanged);
      widget.controller.speechModel?.addListener(_onChanged);
    }
  }

  @override
  void dispose() {
    widget.controller.removeListener(_onChanged);
    widget.controller.cloudSync.removeListener(_onChanged);
    widget.controller.tsnet.removeListener(_onChanged);
    widget.controller.speechModel?.removeListener(_onChanged);
    _baseUrlCtrl.dispose();
    _modelNameCtrl.dispose();
    _apiKeyCtrl.dispose();
    _tsAuthKeyCtrl.dispose();
    _syncEndpointCtrl.dispose();
    super.dispose();
  }

  void _onChanged() {
    if (!mounted) return;
    final settings = widget.controller.settings;
    final controllerUseCustom = !widget.controller.isOfficialCloudProvider;
    if (settings.cloudModelName != _lastSyncedCloudModelName ||
        controllerUseCustom != _lastSyncedUseCustom) {
      _lastSyncedCloudModelName = settings.cloudModelName;
      _lastSyncedUseCustom = controllerUseCustom;
      if (!_useCustomEndpoint) {
        final officialPool = _fetchedRemoteModels.isNotEmpty
            ? _fetchedRemoteModels
            : (widget.controller.isOfficialCloudProvider
                  ? settings.cachedRemoteModels
                  : const <String>[]);
        _selectedOfficialModelName = _resolveValidOfficialSelection(
          settings.cloudModelName,
          officialPool,
        );
      } else if (!_customInputsDirty) {
        _modelNameCtrl.text = settings.cloudModelName;
        if (!LlmModelRegistry.isOfficialDeepSeekBaseUrl(settings.cloudBaseUrl)) {
          _baseUrlCtrl.text = settings.cloudBaseUrl;
        }
      }
    }
    setState(() {});
  }

  String _sanitizeErrorMessage(Object error) {
    var text = error is ArgumentError
        ? '${error.message ?? error}'
        : '$error';
    const prefixes = [
      'Bad state: ',
      'Invalid argument(s): ',
      'Exception: ',
      'FormatException: ',
    ];
    for (final prefix in prefixes) {
      if (text.startsWith(prefix)) {
        text = text.substring(prefix.length);
      }
    }
    final typedKey = _apiKeyCtrl.text.trim();
    if (typedKey.length >= 4 && text.contains(typedKey)) {
      text = text.replaceAll(typedKey, '***');
    }
    return text.trim();
  }

  void _switchCloudMode(bool useCustom) {
    if (_useCustomEndpoint == useCustom) return;
    setState(() {
      _useCustomEndpoint = useCustom;
      _fetchedRemoteModels = const [];
      _remoteCheckMessage = null;
      _remoteCheckError = null;
      if (!useCustom) {
        if (_selectedOfficialModelName.isEmpty &&
            !widget.controller.hasInvalidOfficialCloudModel) {
          _selectedOfficialModelName = LlmModelRegistry.defaultCloudModelName;
        }
      } else {
        if (_baseUrlCtrl.text.trim().isEmpty &&
            !LlmModelRegistry.isOfficialDeepSeekBaseUrl(
              widget.controller.settings.cloudBaseUrl,
            )) {
          _baseUrlCtrl.text = widget.controller.settings.cloudBaseUrl;
        }
        if (_modelNameCtrl.text.trim().isEmpty) {
          _modelNameCtrl.text = widget.controller.settings.cloudModelName;
        }
      }
    });
  }

  Future<void> _fetchRemoteModels() async {
    if (_fetchingRemoteModels) return;
    final targetBase = _useCustomEndpoint
        ? _baseUrlCtrl.text.trim()
        : LlmModelRegistry.officialDeepSeekBaseUrl;
    if (_useCustomEndpoint && targetBase.isEmpty) {
      setState(() {
        _remoteCheckMessage = null;
        _remoteCheckError = '请先填写自定义接口 API 地址，再拉取可用模型列表。';
      });
      return;
    }

    setState(() {
      _fetchingRemoteModels = true;
      _remoteCheckMessage = null;
      _remoteCheckError = null;
    });
    try {
      final rawKey = _apiKeyCtrl.text.trim();
      final models = await widget.controller.fetchRemoteCloudModels(
        baseUrlOverride: targetBase,
        apiKeyOverride: rawKey.isEmpty ? null : rawKey,
      );
      if (!mounted) return;
      setState(() {
        _fetchedRemoteModels = models;
        if (!_useCustomEndpoint) {
          if (_selectedOfficialModelName.isEmpty) {
            final validatedSaved = _resolveValidOfficialSelection(
              widget.controller.settings.cloudModelName,
              models,
            );
            if (validatedSaved.isNotEmpty) {
              _selectedOfficialModelName = validatedSaved;
            }
          }
          final activeModels = models
              .where((m) => !LlmModelRegistry.isLegacyRetiredDeepSeekModel(m))
              .toList(growable: false);
          if (models.isEmpty) {
            _remoteCheckMessage = '连接正常';
          } else if (activeModels.isEmpty) {
            _remoteCheckMessage = '连接正常 · 返回模型：${models.join(', ')}';
          } else {
            _remoteCheckMessage = '连接正常 · 可用模型：${activeModels.join(', ')}';
          }
        } else {
          if (models.isEmpty) {
            _remoteCheckMessage = '连接正常，但接口未返回模型列表，请手动填写模型名称。';
          } else {
            _remoteCheckMessage = '已获取 ${models.length} 个可用模型，点击下方标签即可填入';
            if (_modelNameCtrl.text.trim().isEmpty) {
              _modelNameCtrl.text = models.first;
              _customInputsDirty = true;
            }
          }
        }
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _remoteCheckMessage = null;
        _remoteCheckError = _sanitizeErrorMessage(error);
      });
    } finally {
      if (mounted) setState(() => _fetchingRemoteModels = false);
    }
  }

  Future<void> _saveCloud() async {
    setState(() => _savingCloud = true);
    try {
      final rawKey = _apiKeyCtrl.text.trim();
      final submitBaseUrl = _useCustomEndpoint
          ? _baseUrlCtrl.text.trim()
          : LlmModelRegistry.officialDeepSeekBaseUrl;
      final submitModelName = _useCustomEndpoint
          ? _modelNameCtrl.text.trim()
          : (_selectedOfficialModelName.isNotEmpty
                ? _selectedOfficialModelName
                : (widget.controller.hasInvalidOfficialCloudModel
                      ? widget.controller.settings.cloudModelName
                      : LlmModelRegistry.defaultCloudModelName));

      await widget.controller.saveCloudConfig(
        baseUrl: submitBaseUrl,
        modelName: submitModelName,
        apiKey: rawKey.isEmpty ? null : rawKey,
        useCustomEndpoint: _useCustomEndpoint,
        cachedRemoteModels: _fetchedRemoteModels.isNotEmpty
            ? _fetchedRemoteModels
            : null,
      );
      _apiKeyCtrl.clear();
      _customInputsDirty = false;
      final savedModel = widget.controller.settings.cloudModelName;
      final savedUseCustom = !widget.controller.isOfficialCloudProvider;
      _lastSyncedCloudModelName = savedModel;
      _lastSyncedUseCustom = savedUseCustom;
      if (!savedUseCustom) {
        final officialPool = _fetchedRemoteModels.isNotEmpty
            ? _fetchedRemoteModels
            : widget.controller.settings.cachedRemoteModels;
        final resolved = _resolveValidOfficialSelection(
          savedModel,
          officialPool,
        );
        _selectedOfficialModelName = resolved.isNotEmpty
            ? resolved
            : LlmModelRegistry.defaultCloudModelName;
      }

      if (mounted) {
        final String savedTip;
        if (!savedUseCustom) {
          final preset = LlmModelRegistry.officialPresetByApiName(savedModel);
          savedTip = preset != null
              ? '已保存：${preset.displayName} (${preset.apiModelName})'
              : '已保存：$savedModel（DeepSeek 官方）';
        } else {
          final host = LlmModelRegistry.extractBaseUrlHost(
            widget.controller.settings.cloudBaseUrl,
          );
          savedTip = host.isNotEmpty
              ? '已保存：$savedModel（$host）'
              : '已保存：$savedModel';
        }
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(savedTip)),
        );
      }
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('保存失败：${_sanitizeErrorMessage(error)}')),
        );
      }
    } finally {
      if (mounted) setState(() => _savingCloud = false);
    }
  }

  Future<void> _downloadSpeechModel() async {
    final sm = widget.controller.speechModel;
    if (sm == null) return;
    await sm.startOrResumeDownload();
    if (sm.state.isReady) {
      await widget.controller.refreshEnvironment();
    } else if (sm.state.isError &&
        mounted &&
        sm.state.errorMessage.isNotEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('语音模型${sm.state.errorMessage}')),
      );
    }
  }

  Future<void> _pauseSpeechModel() async {
    await widget.controller.speechModel?.pauseDownload();
  }

  Future<void> _cancelSpeechModel() async {
    await widget.controller.speechModel?.cancelDownload();
  }

  Future<void> _toggleDesktopShare() async {
    try {
      if (widget.controller.syncServer.isRunning) {
        await widget.controller.syncServer.stop();
      } else {
        await widget.controller.syncServer.start(
          bindAnyLan: true,
          port: PureReadSyncServer.defaultPort,
          exposeViaTsnet: true,
        );
      }
      setState(() {});
    } catch (error) {
      setState(() => _syncError = '共享启动失败：$error');
    }
  }

  Future<void> _fetchRemoteBooks(String endpoint) async {
    final trimmed = endpoint.trim();
    if (trimmed.isEmpty) return;
    widget.controller.settings.lastSyncEndpoint = trimmed;
    await widget.controller.saveSettings();
    setState(() {
      _loadingRemoteBooks = true;
      _syncError = null;
      _remoteBooks = const [];
    });
    try {
      final list = await widget.controller.syncClient.fetchRemoteBooks(trimmed);
      if (mounted) setState(() => _remoteBooks = list);
    } catch (error) {
      if (mounted) setState(() => _syncError = '$error');
    } finally {
      if (mounted) setState(() => _loadingRemoteBooks = false);
    }
  }

  Future<void> _pullBook(RemoteBookSummary book) async {
    final endpoint = _syncEndpointCtrl.text.trim();
    if (endpoint.isEmpty) return;
    setState(() {
      _pullingBookId = book.id;
      _pullProgress = 0;
      _pullStatus = '准备连接…';
      _syncError = null;
    });
    try {
      await widget.controller.syncClient.pullBookResumable(
        rawEndpoint: endpoint,
        remoteBook: book,
        onProgress: (ratio, status) {
          if (mounted) {
            setState(() {
              _pullProgress = ratio;
              _pullStatus = status;
            });
          }
        },
      );
      widget.controller.notifyDataChanged();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('《${book.title}》同步完成')),
        );
      }
    } catch (error) {
      if (mounted) setState(() => _syncError = '$error');
    } finally {
      if (mounted) setState(() => _pullingBookId = null);
    }
  }

  Future<void> _quickSyncNow() async {
    final mgr = widget.controller.cloudSync;
    if (!mgr.isActiveProviderConfigured || mgr.isManualSyncing) return;
    try {
      final report = await mgr.syncNow(mode: CloudSyncMode.bidirectional);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('同步完成：${report.toConciseSummary()}')),
        );
      }
    } catch (err) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('同步失败：${_sanitizeErrorMessage(err)}')),
        );
      }
    }
  }

  String _formatCloudLastSync(DateTime? dt) {
    if (dt == null) return '尚未同步';
    final local = dt.toLocal();
    final diff = DateTime.now().difference(local);
    if (diff.inSeconds < 60) return '刚刚';
    if (diff.inMinutes < 60) return '${diff.inMinutes} 分钟前';
    if (diff.inHours < 24) return '${diff.inHours} 小时前';
    String two(int n) => n.toString().padLeft(2, '0');
    return '${local.month}-${local.day} ${two(local.hour)}:${two(local.minute)}';
  }

  String _quietCloudSyncMetaLabel() {
    final mgr = widget.controller.cloudSync;
    if (!mgr.isActiveProviderConfigured) {
      return '云盘/中枢同步：尚未连接（展开下方选择 PureCloud 中枢或直连网盘）';
    }
    final channel = '${mgr.activeProvider.label} · ${mgr.displaySyncPath}';
    final lastAt = mgr.config.lastSyncAt;
    final lastTimeText = '最近同步：${_formatCloudLastSync(lastAt)}';
    if (mgr.isManualSyncing) {
      return '$channel · 正在同步… · $lastTimeText';
    }
    if (mgr.isSilentSyncing) {
      return '$channel · 静默同步中 · $lastTimeText';
    }
    if (mgr.isTransferringPdfInBackground &&
        mgr.backgroundPdfTransferLabel != null) {
      return '$channel · 元数据已同步（${mgr.backgroundPdfTransferLabel}）· $lastTimeText';
    }
    if (lastAt != null) {
      final summary = mgr.config.lastSyncSummary.trim();
      return '$channel · $lastTimeText${summary.isNotEmpty ? '（$summary）' : ''}';
    }
    return '$channel · $lastTimeText';
  }

  String _syncStatusLabel(TsnetNodeStatus tsStatus) {
    if (tsStatus.isOnline) {
      return 'Tailscale 已在线 · 跨网络远程同步就绪';
    }
    if (widget.controller.tsnet.isStarting) return '正在连接 Tailscale…';
    if (tsStatus.needsLogin) return '等待网页登录授权';
    if (!tsStatus.nativeAvailable) return '未检测到内置远程模块';
    if (tsStatus.running) return '正在连接…';
    return '未开启';
  }

  void _showAboutDialog(PureReadPalette p) {
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Row(
          children: [
            ClipRRect(
              borderRadius: BorderRadius.circular(8),
              child: Image.asset(
                'assets/icon/app_icon.png',
                width: 28,
                height: 28,
                errorBuilder: (_, _, _) => Icon(
                  Icons.menu_book_rounded,
                  size: 24,
                  color: p.ink,
                ),
              ),
            ),
            const SizedBox(width: 10),
            const Text(
              '关于 PureRead',
              style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
            ),
          ],
        ),
        content: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 380),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '版本 ${SettingsSyncPage.appVersion}',
                style: TextStyle(fontSize: 12.5, color: p.inkMuted),
              ),
              const SizedBox(height: 12),
              Text(
                'PureRead 是一款专注于原书阅读与本地检索的纯净阅读工具。',
                style: TextStyle(fontSize: 13.5, color: p.ink, height: 1.55),
              ),
              const SizedBox(height: 10),
              Text(
                '• 本地 PDF 全文检索，点击直达原书对应页码并高亮定位\n'
                '• 依据书库原文进行溯源问答，支持云端与本地离线模型\n'
                '• 章节要点整理、自测与口述复盘，辅助系统化阅读\n'
                '• 支持 Google / 夸克 / 阿里云盘 pureread 目录手机电脑双向同步，及离线归档包导入导出',
                style: TextStyle(
                  fontSize: 12.5,
                  color: p.inkSecondary,
                  height: 1.65,
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final p = PureReadPalette.of(context);
    final tsStatus = widget.controller.tsnet.status;
    final discoveredPeers = widget.controller.syncClient.discoverPureReadPeers();

    return Scaffold(
      backgroundColor: p.canvas,
      body: LiquidAmbientBackdrop(
        child: SafeArea(
          child: Column(
            children: [
              SizedBox(
                height: 54,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 14),
                  child: Row(
                    children: [
                      LiquidGlassCircleButton(
                        key: const ValueKey('btn-settings-back'),
                        size: 38,
                        iconSize: 16,
                        icon: Icons.arrow_back_ios_new_rounded,
                        semanticLabel: '返回',
                        tooltip: '返回',
                        onTap: () => Navigator.of(context).maybePop(),
                      ),
                      const SizedBox(width: 12),
                      Text(
                        '设置',
                        style: TextStyle(
                          fontSize: 16.5,
                          fontWeight: FontWeight.w600,
                          color: p.ink,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              Expanded(
                child: Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 720),
                    child: ListView(
                      key: const ValueKey('settings-list-view'),
                      padding: const EdgeInsets.fromLTRB(16, 4, 16, 20),
                      children: [
              // 1. 远程同步（以内置 Tailscale 为核心主角，多通道网盘与局域网手动配置折叠在更多设置里）
              _sectionCard(
                p,
                title: '远程同步',
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        Container(
                          width: 8,
                          height: 8,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: tsStatus.isOnline ? p.verifiedInk : p.inkMuted,
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                '内置 Tailscale 远程同步',
                                style: TextStyle(
                                  fontSize: 13.8,
                                  fontWeight: FontWeight.w600,
                                  color: p.ink,
                                ),
                              ),
                              const SizedBox(height: 2),
                              Text(
                                _syncStatusLabel(tsStatus),
                                style: TextStyle(
                                  fontSize: 12,
                                  color: p.inkMuted,
                                ),
                              ),
                            ],
                          ),
                        ),
                        if (widget.controller.cloudSync.isActiveProviderConfigured) ...[
                          const SizedBox(width: 6),
                          OutlinedButton(
                            key: const ValueKey('btn-settings-quick-cloud-sync'),
                            style: _compactOutlinedStyle(p),
                            onPressed: widget.controller.cloudSync.isManualSyncing
                                ? null
                                : _quickSyncNow,
                            child: Text(
                              widget.controller.cloudSync.isManualSyncing
                                  ? '同步中…'
                                  : '立即同步',
                            ),
                          ),
                        ],
                        const SizedBox(width: 8),
                        if (tsStatus.running)
                          OutlinedButton(
                            style: _compactOutlinedStyle(p),
                            onPressed: () => widget.controller.tsnet.stop(),
                            child: const Text('断开'),
                          )
                        else
                          FilledButton(
                            key: const ValueKey('btn-tsnet-start'),
                            style: _compactFilledStyle(),
                            onPressed: widget.controller.tsnet.isStarting
                                ? null
                                : () async {
                                    await widget.controller.tsnet.start(
                                      authKey: _tsAuthKeyCtrl.text.trim(),
                                    );
                                    if (widget.controller.syncServer.isRunning) {
                                      widget.controller.syncServer
                                          .ensureTsnetExposed();
                                    }
                                  },
                            child: Text(
                              widget.controller.tsnet.isStarting
                                  ? '连接中…'
                                  : '开启',
                            ),
                          ),
                      ],
                    ),
                    if (tsStatus.authUrl.isNotEmpty && !tsStatus.isOnline) ...[
                      const SizedBox(height: 8),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 8,
                        ),
                        decoration: BoxDecoration(
                          color: p.reviewBg,
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: Row(
                          children: [
                            Expanded(
                              child: Text(
                                '请打开网页完成账号登录授权',
                                style: TextStyle(
                                  fontSize: 12.5,
                                  color: p.reviewInk,
                                ),
                              ),
                            ),
                            TextButton(
                              onPressed: () => launchUrl(
                                Uri.parse(tsStatus.authUrl),
                                mode: LaunchMode.externalApplication,
                              ),
                              child: const Text('去登录'),
                            ),
                            IconButton(
                              tooltip: '复制链接',
                              icon: const Icon(Icons.copy_rounded, size: 16),
                              onPressed: () => Clipboard.setData(
                                ClipboardData(text: tsStatus.authUrl),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                    const SizedBox(height: 8),
                    Container(
                      key: const ValueKey('pureread-sync-meta'),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 7,
                      ),
                      decoration: BoxDecoration(
                        color: p.surfaceSubtle,
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(color: p.border),
                      ),
                      child: Row(
                        children: [
                          Icon(
                            widget.controller.cloudSync.isActiveProviderConfigured
                                ? Icons.cloud_done_outlined
                                : Icons.cloud_outlined,
                            size: 15,
                            color: widget.controller.cloudSync.isActiveProviderConfigured
                                ? p.verifiedInk
                                : p.inkMuted,
                          ),
                          const SizedBox(width: 7),
                          Expanded(
                            child: Text(
                              _quietCloudSyncMetaLabel(),
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 11.8,
                                height: 1.35,
                                color: p.inkSecondary,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                    if (widget.controller.cloudSync.lastError != null &&
                        widget.controller.cloudSync.lastError!
                            .trim()
                            .isNotEmpty) ...[
                      const SizedBox(height: 8),
                      Container(
                        key: const ValueKey('pureread-sync-error-banner'),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 7,
                        ),
                        decoration: BoxDecoration(
                          color: p.dangerBg,
                          borderRadius: BorderRadius.circular(10),
                          border: Border.all(
                            color: p.dangerInk.withValues(alpha: 0.30),
                          ),
                        ),
                        child: Row(
                          children: [
                            Icon(
                              Icons.error_outline_rounded,
                              size: 15,
                              color: p.dangerInk,
                            ),
                            const SizedBox(width: 6),
                            Expanded(
                              child: Text(
                                widget.controller.cloudSync.lastError!,
                                style: TextStyle(
                                  fontSize: 12,
                                  height: 1.35,
                                  color: p.dangerInk,
                                ),
                              ),
                            ),
                            if (widget
                                .controller
                                .cloudSync
                                .isActiveProviderConfigured)
                              TextButton(
                                key: const ValueKey('btn-pureread-sync-retry'),
                                style: TextButton.styleFrom(
                                  minimumSize: const Size(0, 28),
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 8,
                                  ),
                                ),
                                onPressed:
                                    widget.controller.cloudSync.isManualSyncing
                                    ? null
                                    : _quickSyncNow,
                                child: Text(
                                  '重试',
                                  style: TextStyle(
                                    fontSize: 12,
                                    fontWeight: FontWeight.w600,
                                    color: p.dangerInk,
                                  ),
                                ),
                              ),
                          ],
                        ),
                      ),
                    ],
                    const SizedBox(height: 6),
                    InkWell(
                      key: const ValueKey('pureread-advanced-sync-toggle'),
                      borderRadius: BorderRadius.circular(8),
                      onTap: () => setState(
                        () => _showAdvancedSync = !_showAdvancedSync,
                      ),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 2,
                          vertical: 6,
                        ),
                        child: Row(
                          children: [
                            Text(
                              '更多同步设置（网盘 / 中枢 / 局域网）',
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w500,
                                color: p.inkMuted,
                              ),
                            ),
                            const Spacer(),
                            Icon(
                              _showAdvancedSync
                                  ? Icons.keyboard_arrow_up_rounded
                                  : Icons.keyboard_arrow_down_rounded,
                              size: 18,
                              color: p.inkMuted,
                            ),
                          ],
                        ),
                      ),
                    ),
                    if (_showAdvancedSync) ...[
                      Divider(height: 1, color: p.border),
                      const SizedBox(height: 10),
                      CloudSyncSection(controller: widget.controller),
                      const SizedBox(height: 12),
                      Divider(height: 1, color: p.border),
                      const SizedBox(height: 10),
                      if (!tsStatus.running) ...[
                        Align(
                          alignment: Alignment.centerLeft,
                          child: TextButton(
                            style: TextButton.styleFrom(
                              padding: const EdgeInsets.symmetric(horizontal: 2),
                              minimumSize: const Size(0, 30),
                            ),
                            onPressed: () => setState(
                              () => _showSyncAuthKey = !_showSyncAuthKey,
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(
                                  '使用 Tailscale 密钥登录（可选）',
                                  style: TextStyle(
                                    fontSize: 12,
                                    color: p.inkMuted,
                                  ),
                                ),
                                Icon(
                                  _showSyncAuthKey
                                      ? Icons.expand_less_rounded
                                      : Icons.expand_more_rounded,
                                  size: 15,
                                  color: p.inkMuted,
                                ),
                              ],
                            ),
                          ),
                        ),
                        if (_showSyncAuthKey) ...[
                          TextField(
                            controller: _tsAuthKeyCtrl,
                            obscureText: true,
                            decoration: const InputDecoration(
                              isDense: true,
                              labelText: 'Tailscale AuthKey',
                              hintText: '留空将使用网页授权',
                            ),
                          ),
                          const SizedBox(height: 8),
                        ],
                      ],
                      if (Platform.isWindows) ...[
                        Row(
                          children: [
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    '本机书库共享',
                                    style: TextStyle(
                                      fontSize: 13,
                                      fontWeight: FontWeight.w600,
                                      color: p.ink,
                                    ),
                                  ),
                                  Text(
                                    widget.controller.syncServer.isRunning
                                        ? '已开启 · 端口 :${widget.controller.syncServer.localPort}'
                                        : '开启后可从手机直连拉取本机书籍',
                                    style: TextStyle(
                                      fontSize: 11.5,
                                      color: p.inkMuted,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            FilledButton(
                              key: const ValueKey('btn-toggle-desktop-share'),
                              style: _compactFilledStyle(),
                              onPressed: _toggleDesktopShare,
                              child: Text(
                                widget.controller.syncServer.isRunning
                                    ? '停止'
                                    : '开启',
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 10),
                      ],
                      if (discoveredPeers.isNotEmpty) ...[
                        Text(
                          '已发现设备',
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                            color: p.inkSecondary,
                          ),
                        ),
                        const SizedBox(height: 6),
                        Wrap(
                          spacing: 8,
                          runSpacing: 8,
                          children: [
                            for (final peer in discoveredPeers)
                              ActionChip(
                                label: Text(
                                  '${peer.hostname} (${peer.primaryIp})',
                                ),
                                onPressed: () {
                                  final ep = widget.controller.syncClient
                                      .endpointForPeer(peer);
                                  _syncEndpointCtrl.text = ep;
                                  _fetchRemoteBooks(ep);
                                },
                              ),
                          ],
                        ),
                        const SizedBox(height: 10),
                      ],
                      Row(
                        children: [
                          Expanded(
                            child: TextField(
                              key: const ValueKey('input-sync-endpoint'),
                              controller: _syncEndpointCtrl,
                              decoration: const InputDecoration(
                                isDense: true,
                                labelText: '手动直连设备地址',
                                hintText: '如 192.168.1.10:18742',
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          FilledButton(
                            style: _compactFilledStyle(),
                            onPressed: _loadingRemoteBooks
                                ? null
                                : () =>
                                    _fetchRemoteBooks(_syncEndpointCtrl.text),
                            child: Text(_loadingRemoteBooks ? '连接中…' : '获取书单'),
                          ),
                        ],
                      ),
                      if (_syncError != null) ...[
                        const SizedBox(height: 8),
                        Text(
                          _syncError!,
                          style: TextStyle(fontSize: 12, color: p.dangerInk),
                        ),
                      ],
                      if (_remoteBooks.isNotEmpty) ...[
                        const SizedBox(height: 10),
                        for (final rb in _remoteBooks)
                          Container(
                            margin: const EdgeInsets.only(bottom: 8),
                            padding: const EdgeInsets.all(10),
                            decoration: BoxDecoration(
                              color: p.surfaceSubtle,
                              borderRadius: BorderRadius.circular(10),
                            ),
                            child: Row(
                              children: [
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        rb.title,
                                        style: TextStyle(
                                          fontSize: 13.5,
                                          fontWeight: FontWeight.w600,
                                          color: p.ink,
                                        ),
                                      ),
                                      Text(
                                        '${rb.categoryName} · ${rb.substantivePages} 页 · ${(rb.pdfBytes / (1024 * 1024)).toStringAsFixed(1)} MB',
                                        style: TextStyle(
                                          fontSize: 11.5,
                                          color: p.inkMuted,
                                        ),
                                      ),
                                      if (_pullingBookId == rb.id) ...[
                                        const SizedBox(height: 5),
                                        LinearProgressIndicator(
                                          value: _pullProgress,
                                          minHeight: 3,
                                        ),
                                        Text(
                                          _pullStatus,
                                          style: TextStyle(
                                            fontSize: 11,
                                            color: p.inkMuted,
                                          ),
                                        ),
                                      ],
                                    ],
                                  ),
                                ),
                                FilledButton(
                                  style: _compactFilledStyle(),
                                  onPressed: _pullingBookId != null
                                      ? null
                                      : () => _pullBook(rb),
                                  child: const Text('拉取'),
                                ),
                              ],
                            ),
                          ),
                      ],
                    ],
                  ],
                ),
              ),
              const SizedBox(height: 10),

              // 2. AI Models
              _sectionCard(
                p,
                title: 'AI 模型',
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    _buildCloudModelSection(context, p),
                    const SizedBox(height: 8),
                    Divider(height: 1, color: p.border),
                    const SizedBox(height: 8),
                    Text(
                      '离线模型',
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: p.inkSecondary,
                      ),
                    ),
                    const SizedBox(height: 6),
                    for (final st in widget.controller.modelManager.allStates)
                      _buildLocalModelRow(p, st),
                    if (widget.controller.runtimeManager.isModelLoaded) ...[
                      const SizedBox(height: 4),
                      Align(
                        alignment: Alignment.centerRight,
                        child: OutlinedButton(
                          onPressed: () =>
                              widget.controller.runtimeManager.unload(),
                          child: const Text('释放内存'),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(height: 10),

              // 3. Appearance
              _sectionCard(
                p,
                title: '外观',
                child: SpringSegmentedPill<ThemeMode>(
                  items: const [
                    (
                      value: ThemeMode.system,
                      label: '跟随系统',
                      key: ValueKey('theme-system'),
                    ),
                    (
                      value: ThemeMode.light,
                      label: '浅色',
                      key: ValueKey('theme-light'),
                    ),
                    (
                      value: ThemeMode.dark,
                      label: '深色',
                      key: ValueKey('theme-dark'),
                    ),
                  ],
                  selected: widget.controller.settings.themeMode,
                  onSelected: (m) => widget.controller.setThemeMode(m),
                ),
              ),
              const SizedBox(height: 10),

              // 4. Offline Voice
              _sectionCard(
                p,
                title: '语音输入',
                child: _buildSpeechModelContent(p),
              ),
              const SizedBox(height: 10),

              // 5. About PureRead
              SpringTactileSurface(
                key: const ValueKey('btn-about-pureread'),
                borderRadius: BorderRadius.circular(20),
                onTap: () => _showAboutDialog(p),
                child: LiquidGlassSurface(
                  tier: LiquidGlassTier.standard,
                  enableShaderRefraction: false,
                  borderRadius: BorderRadius.circular(20),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 15,
                  ),
                  child: Row(
                    children: [
                      Text(
                        '关于 PureRead',
                        style: TextStyle(
                          fontSize: 14.5,
                          fontWeight: FontWeight.w600,
                          color: p.ink,
                        ),
                      ),
                      const Spacer(),
                      Text(
                        'v${SettingsSyncPage.appVersion}',
                        style: TextStyle(fontSize: 12.5, color: p.inkMuted),
                      ),
                      const SizedBox(width: 4),
                      Icon(
                        Icons.chevron_right_rounded,
                        size: 18,
                        color: p.inkMuted,
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// 专业、透明的云端模型配置区：
  /// - DeepSeek 官方模式：固定官方地址 + 直接外露最新 DeepSeek V4 官方预设（DeepSeek Flash / V4 Pro）
  ///   及官方 `/models` 动态拉取的新增模型，区分已退役旧模型与未验证模型并给出精准提示；
  /// - 自定义兼容接口模式：支持填写第三方 OpenAI 兼容地址与模型名称，
  ///   并支持直接拉取服务端真实模型列表点选填入。
  Widget _buildCloudModelSection(BuildContext context, PureReadPalette p) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final isLegacyRetired =
        !_useCustomEndpoint &&
        widget.controller.isLegacyRetiredOfficialCloudModel;
    final hasInvalidSaved =
        !_useCustomEndpoint && widget.controller.hasInvalidOfficialCloudModel;
    final needsOfficialFix =
        hasInvalidSaved && _selectedOfficialModelName.isEmpty;
    final officialRemoteSource = _fetchedRemoteModels.isNotEmpty
        ? _fetchedRemoteModels
        : (widget.controller.isOfficialCloudProvider
              ? widget.controller.settings.cachedRemoteModels
              : const <String>[]);
    final extraOfficialModels = _extraOfficialModels(officialRemoteSource);

    final matchesSavedCustomBase =
        !widget.controller.isOfficialCloudProvider &&
        _baseUrlCtrl.text.trim() ==
            widget.controller.settings.cloudBaseUrl.trim();
    final customRemoteModels = _fetchedRemoteModels.isNotEmpty
        ? _fetchedRemoteModels
        : (matchesSavedCustomBase
              ? widget.controller.settings.cachedRemoteModels
              : const <String>[]);

    final invalidBannerText = isLegacyRetired
        ? '检测到旧版模型「${widget.controller.settings.cloudModelName}」（已由 DeepSeek 官方退役），建议切换为最新 DeepSeek Flash (deepseek-flash) 或 DeepSeek V4 Pro (deepseek-v4-pro)。'
        : '当前保存的模型名称「${widget.controller.settings.cloudModelName}」不在 DeepSeek 官方可用模型列表中，请点选下方模型、点击「刷新官方模型」同步最新列表，或切换为「自定义兼容接口」。';

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Text(
              '云端模型',
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w600,
                color: p.inkSecondary,
              ),
            ),
            const Spacer(),
            if (!_useCustomEndpoint)
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.lock_outline_rounded, size: 12, color: p.inkMuted),
                  const SizedBox(width: 4),
                  Text(
                    'api.deepseek.com',
                    style: TextStyle(fontSize: 11.5, color: p.inkMuted),
                  ),
                ],
              ),
          ],
        ),
        const SizedBox(height: 6),
        SpringSegmentedPill<bool>(
          height: 34,
          items: const [
            (
              value: false,
              label: 'DeepSeek 官方',
              key: ValueKey('cloud-mode-official'),
            ),
            (
              value: true,
              label: '自定义兼容接口',
              key: ValueKey('cloud-mode-custom'),
            ),
          ],
          selected: _useCustomEndpoint,
          onSelected: _switchCloudMode,
        ),
        const SizedBox(height: 8),
        TextField(
          key: const ValueKey('input-deepseek-key'),
          controller: _apiKeyCtrl,
          obscureText: true,
          decoration: InputDecoration(
            isDense: true,
            contentPadding: const EdgeInsets.symmetric(
              horizontal: 12,
              vertical: 9,
            ),
            labelText: 'API Key',
            hintText: widget.controller.hasCloudKey
                ? '已保存，留空保持不变'
                : (!_useCustomEndpoint
                      ? '输入 DeepSeek API Key'
                      : '输入兼容接口 API Key'),
          ),
        ),
        if (!_useCustomEndpoint) ...[
          if (hasInvalidSaved) ...[
            const SizedBox(height: 8),
            Container(
              key: const ValueKey('invalid-official-model-banner'),
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              decoration: BoxDecoration(
                color: p.reviewBg,
                borderRadius: BorderRadius.circular(11),
                border: Border.all(
                  color: p.amberBorder.withValues(alpha: 0.55),
                ),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Padding(
                    padding: const EdgeInsets.only(top: 1),
                    child: Icon(
                      Icons.warning_amber_rounded,
                      size: 16,
                      color: p.amberInk,
                    ),
                  ),
                  const SizedBox(width: 7),
                  Expanded(
                    child: Text(
                      invalidBannerText,
                      style: TextStyle(
                        fontSize: 12,
                        height: 1.45,
                        color: p.amberInk,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
          const SizedBox(height: 8),
          Row(
            children: [
              Text(
                '选择模型',
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: p.inkSecondary,
                ),
              ),
              if (needsOfficialFix) ...[
                const SizedBox(width: 6),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 6,
                    vertical: 1.5,
                  ),
                  decoration: BoxDecoration(
                    color: p.reviewBg,
                    borderRadius: BorderRadius.circular(6),
                    border: Border.all(
                      color: p.amberBorder.withValues(alpha: 0.5),
                    ),
                  ),
                  child: Text(
                    isLegacyRetired ? '建议升级' : '待修正',
                    style: TextStyle(
                      fontSize: 10.5,
                      fontWeight: FontWeight.w600,
                      color: p.amberInk,
                    ),
                  ),
                ),
              ],
            ],
          ),
          const SizedBox(height: 5),
          for (var i = 0; i < LlmModelRegistry.officialDeepSeekPresets.length; i++) ...[
            if (i > 0) const SizedBox(height: 5),
            _buildOfficialPresetCard(
              p,
              LlmModelRegistry.officialDeepSeekPresets[i],
              selected:
                  _selectedOfficialModelName.toLowerCase() ==
                  LlmModelRegistry.officialDeepSeekPresets[i].apiModelName
                      .toLowerCase(),
              highlightFix: needsOfficialFix,
              isDark: isDark,
            ),
          ],
          if (extraOfficialModels.isNotEmpty) ...[
            const SizedBox(height: 8),
            Row(
              children: [
                Text(
                  '官方新增模型（点选启用）',
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w600,
                    color: p.inkMuted,
                  ),
                ),
                const Spacer(),
                Text(
                  '共 ${extraOfficialModels.length} 个',
                  style: TextStyle(fontSize: 11, color: p.inkMuted),
                ),
              ],
            ),
            const SizedBox(height: 5),
            ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 112),
              child: SingleChildScrollView(
                child: Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    for (final modelId in extraOfficialModels.take(32))
                      _buildRemoteModelChip(
                        p,
                        key: ValueKey('official-remote-model-$modelId'),
                        modelId: modelId,
                        selected:
                            _selectedOfficialModelName.toLowerCase() ==
                            modelId.toLowerCase(),
                        isDark: isDark,
                        onTap: () {
                          setState(() {
                            _selectedOfficialModelName = modelId;
                            _remoteCheckError = null;
                          });
                        },
                      ),
                  ],
                ),
              ),
            ),
          ],
        ] else ...[
          const SizedBox(height: 8),
          TextField(
            key: const ValueKey('input-custom-base-url'),
            controller: _baseUrlCtrl,
            onChanged: (_) {
              _customInputsDirty = true;
              setState(() {
                _fetchedRemoteModels = const [];
                _remoteCheckMessage = null;
                _remoteCheckError = null;
              });
            },
            decoration: const InputDecoration(
              isDense: true,
              contentPadding: EdgeInsets.symmetric(horizontal: 12, vertical: 9),
              labelText: 'API 地址',
              hintText: '如 https://api.openai.com/v1',
            ),
          ),
          const SizedBox(height: 8),
          TextField(
            key: const ValueKey('input-custom-model-name'),
            controller: _modelNameCtrl,
            onChanged: (_) {
              _customInputsDirty = true;
              setState(() {});
            },
            decoration: const InputDecoration(
              isDense: true,
              contentPadding: EdgeInsets.symmetric(horizontal: 12, vertical: 9),
              labelText: '模型名称',
              hintText: '填写或从下方拉取真实模型 ID',
            ),
          ),
          if (customRemoteModels.isNotEmpty) ...[
            const SizedBox(height: 8),
            Row(
              children: [
                Text(
                  '可选模型（点击填入）',
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w600,
                    color: p.inkMuted,
                  ),
                ),
                const Spacer(),
                Text(
                  '共 ${customRemoteModels.length} 个',
                  style: TextStyle(fontSize: 11, color: p.inkMuted),
                ),
              ],
            ),
            const SizedBox(height: 6),
            ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 128),
              child: SingleChildScrollView(
                child: Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    for (final modelId in customRemoteModels.take(40))
                      _buildRemoteModelChip(
                        p,
                        key: ValueKey('remote-model-chip-$modelId'),
                        modelId: modelId,
                        selected: _modelNameCtrl.text.trim() == modelId,
                        isDark: isDark,
                        onTap: () {
                          setState(() {
                            _modelNameCtrl.text = modelId;
                            _customInputsDirty = true;
                          });
                        },
                      ),
                  ],
                ),
              ),
            ),
          ],
        ],
        if (_remoteCheckMessage != null) ...[
          const SizedBox(height: 8),
          Container(
            key: const ValueKey('cloud-remote-check-status'),
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
            decoration: BoxDecoration(
              color: p.verifiedBg,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: p.verifiedInk.withValues(alpha: 0.30)),
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.only(top: 1),
                  child: Icon(
                    Icons.check_circle_outline_rounded,
                    size: 15,
                    color: p.verifiedInk,
                  ),
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    _remoteCheckMessage!,
                    style: TextStyle(
                      fontSize: 12,
                      height: 1.4,
                      color: p.verifiedInk,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
        if (_remoteCheckError != null) ...[
          const SizedBox(height: 8),
          Container(
            key: const ValueKey('cloud-remote-check-error'),
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
            decoration: BoxDecoration(
              color: p.dangerBg,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: p.dangerInk.withValues(alpha: 0.30)),
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.only(top: 1),
                  child: Icon(
                    Icons.error_outline_rounded,
                    size: 15,
                    color: p.dangerInk,
                  ),
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    _remoteCheckError!,
                    style: TextStyle(
                      fontSize: 12,
                      height: 1.4,
                      color: p.dangerInk,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
        const SizedBox(height: 8),
        Row(
          children: [
            OutlinedButton(
              key: ValueKey(
                _useCustomEndpoint
                    ? 'btn-fetch-remote-models'
                    : 'btn-verify-cloud-models',
              ),
              style: _compactOutlinedStyle(p),
              onPressed: _fetchingRemoteModels ? null : _fetchRemoteModels,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (_fetchingRemoteModels) ...[
                    LdrsOrbit(size: 13, color: p.inkSecondary),
                    const SizedBox(width: 6),
                  ] else ...[
                    Icon(
                      Icons.refresh_rounded,
                      size: 14,
                      color: p.inkSecondary,
                    ),
                    const SizedBox(width: 5),
                  ],
                  Text(
                    _fetchingRemoteModels
                        ? (_useCustomEndpoint ? '拉取中…' : '刷新中…')
                        : (_useCustomEndpoint ? '拉取模型列表' : '刷新官方模型'),
                  ),
                ],
              ),
            ),
            const Spacer(),
            FilledButton(
              key: const ValueKey('btn-save-cloud-config'),
              style: _compactFilledStyle(),
              onPressed: _savingCloud ? null : _saveCloud,
              child: Text(_savingCloud ? '保存中…' : '保存'),
            ),
          ],
        ),
      ],
    );
  }

  Widget _buildOfficialPresetCard(
    PureReadPalette p,
    CloudModelPreset preset, {
    required bool selected,
    required bool highlightFix,
    required bool isDark,
  }) {
    final bgColor = selected
        ? p.accentSoft.withValues(alpha: isDark ? 0.78 : 0.78)
        : p.surfaceSubtle.withValues(alpha: isDark ? 0.65 : 0.72);
    final borderColor = selected
        ? p.ink.withValues(alpha: isDark ? 0.52 : 0.45)
        : (highlightFix ? p.amberBorder.withValues(alpha: 0.62) : p.border);

    return Material(
      color: bgColor,
      borderRadius: BorderRadius.circular(12),
      child: InkWell(
        key: ValueKey('cloud-preset-${preset.id}'),
        borderRadius: BorderRadius.circular(12),
        splashColor: Colors.transparent,
        highlightColor: p.ink.withValues(alpha: 0.05),
        onTap: () {
          setState(() {
            _selectedOfficialModelName = preset.apiModelName;
            _remoteCheckError = null;
          });
        },
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(12),
            border: Border.all(
              color: borderColor,
              width: selected ? 1.2 : 1.0,
            ),
          ),
          child: Row(
            children: [
              Icon(
                selected
                    ? Icons.check_circle_rounded
                    : Icons.radio_button_unchecked_rounded,
                size: 17,
                color: selected
                    ? p.ink
                    : (highlightFix ? p.amberInk : p.inkMuted),
              ),
              const SizedBox(width: 9),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Row(
                      children: [
                        Flexible(
                          child: Text(
                            preset.displayName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 13.5,
                              fontWeight: FontWeight.w600,
                              color: p.ink,
                            ),
                          ),
                        ),
                        if (preset.badge.isNotEmpty) ...[
                          const SizedBox(width: 6),
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 6,
                              vertical: 1,
                            ),
                            decoration: BoxDecoration(
                              color: selected
                                  ? p.ink.withValues(alpha: isDark ? 0.18 : 0.10)
                                  : p.surface.withValues(
                                      alpha: isDark ? 0.55 : 0.85,
                                    ),
                              borderRadius: BorderRadius.circular(6),
                              border: Border.all(color: p.border),
                            ),
                            child: Text(
                              preset.badge,
                              style: TextStyle(
                                fontSize: 10.5,
                                fontWeight: FontWeight.w600,
                                color: p.inkSecondary,
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                    const SizedBox(height: 2),
                    Text(
                      preset.subtitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 11.5, color: p.inkMuted),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildRemoteModelChip(
    PureReadPalette p, {
    required Key key,
    required String modelId,
    required bool selected,
    required bool isDark,
    required VoidCallback onTap,
  }) {
    return Material(
      color: selected
          ? p.accentSoft.withValues(alpha: isDark ? 0.86 : 0.85)
          : p.surfaceSubtle.withValues(alpha: 0.72),
      borderRadius: BorderRadius.circular(9),
      child: InkWell(
        key: key,
        borderRadius: BorderRadius.circular(9),
        splashColor: Colors.transparent,
        highlightColor: p.ink.withValues(alpha: 0.05),
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(9),
            border: Border.all(
              color: selected ? p.ink.withValues(alpha: 0.45) : p.border,
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (selected) ...[
                Icon(Icons.check_rounded, size: 12.5, color: p.ink),
                const SizedBox(width: 4),
              ],
              ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 220),
                child: Text(
                  modelId,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                    color: selected ? p.ink : p.inkSecondary,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  ButtonStyle _compactFilledStyle() => FilledButton.styleFrom(
    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
    minimumSize: const Size(0, 32),
    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
    textStyle: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w500),
  );

  ButtonStyle _compactOutlinedStyle(PureReadPalette p, {bool danger = false}) =>
      OutlinedButton.styleFrom(
        foregroundColor: danger ? p.dangerInk : p.ink,
        side: danger
            ? BorderSide(color: p.dangerInk.withValues(alpha: 0.42))
            : null,
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        minimumSize: const Size(0, 32),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        textStyle: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w500),
      );

  /// 通用下载进度详情区块（精确百分比 + 已下载/总大小 + 速率/状态 + 全宽圆角进度条）。
  Widget _buildDownloadProgressBlock(
    PureReadPalette p, {
    required Key progressBarKey,
    required Key progressTextKey,
    required String summaryLabel,
    required String trailingLabel,
    required Color trailingColor,
    required bool hasKnownTotalBytes,
    required double progress,
    required bool isDownloading,
    required bool isPaused,
    required bool isError,
  }) {
    final indicatorColor = isError
        ? p.dangerInk
        : (isPaused ? p.inkMuted : p.ink);
    final double? indicatorValue = hasKnownTotalBytes
        ? progress.clamp(0.0, 1.0)
        : (isDownloading ? null : 0.0);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                summaryLabel,
                key: progressTextKey,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: isPaused ? p.inkSecondary : p.ink,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ),
            if (trailingLabel.isNotEmpty) ...[
              const SizedBox(width: 8),
              Text(
                trailingLabel,
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w500,
                  color: trailingColor,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ],
          ],
        ),
        const SizedBox(height: 6),
        ClipRRect(
          borderRadius: BorderRadius.circular(999),
          child: LinearProgressIndicator(
            key: progressBarKey,
            value: indicatorValue,
            minHeight: 5,
            backgroundColor: p.border,
            valueColor: AlwaysStoppedAnimation<Color>(indicatorColor),
          ),
        ),
      ],
    );
  }

  Widget _buildSpeechModelContent(PureReadPalette p) {
    final sm = widget.controller.speechModel;
    final st = sm?.state ?? const SpeechModelDownloadState();
    final isReady = widget.controller.speechReady || st.isReady;
    final showProgressArea =
        !isReady &&
        (st.isDownloading ||
            st.isPaused ||
            st.isVerifying ||
            (st.isError && st.hasPartialData));

    if (!showProgressArea) {
      return Container(
        key: const ValueKey('speech-model-card'),
        child: Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    isReady ? '离线语音模型已就绪' : '离线语音模型（约 228 MB）',
                    style: TextStyle(
                      fontSize: 13.5,
                      fontWeight: FontWeight.w500,
                      color: p.ink,
                    ),
                  ),
                  if (!isReady && st.errorMessage.isNotEmpty) ...[
                    const SizedBox(height: 4),
                    Text(
                      st.errorMessage,
                      style: TextStyle(fontSize: 11.5, color: p.dangerInk),
                    ),
                  ],
                ],
              ),
            ),
            if (!isReady && sm != null) ...[
              const SizedBox(width: 8),
              FilledButton(
                key: const ValueKey('btn-download-speech-model'),
                onPressed: _downloadSpeechModel,
                child: Text(st.isError ? '重试' : '下载'),
              ),
            ],
          ],
        ),
      );
    }

    final trailingLabel = st.isDownloading
        ? (st.speedLabel.isNotEmpty ? st.speedLabel : '下载中')
        : st.isPaused
        ? '已暂停'
        : st.isVerifying
        ? '校验中'
        : '下载中断';
    final trailingColor = st.isError
        ? p.dangerInk
        : (st.isPaused ? p.amberInk : p.inkMuted);

    return Column(
      key: const ValueKey('speech-model-card'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          '离线语音模型（约 228 MB）',
          style: TextStyle(
            fontSize: 13.5,
            fontWeight: FontWeight.w500,
            color: p.ink,
          ),
        ),
        const SizedBox(height: 8),
        _buildDownloadProgressBlock(
          p,
          progressBarKey: const ValueKey('speech-model-progress'),
          progressTextKey: const ValueKey('speech-model-progress-text'),
          summaryLabel: st.progressSummaryLabel,
          trailingLabel: trailingLabel,
          trailingColor: trailingColor,
          hasKnownTotalBytes: st.hasKnownTotalBytes,
          progress: st.progress,
          isDownloading: st.isDownloading,
          isPaused: st.isPaused,
          isError: st.isError,
        ),
        if (st.errorMessage.isNotEmpty) ...[
          const SizedBox(height: 6),
          Text(
            st.errorMessage,
            style: TextStyle(fontSize: 11.5, color: p.dangerInk),
          ),
        ],
        const SizedBox(height: 10),
        Align(
          alignment: Alignment.centerRight,
          child: Wrap(
            spacing: 8,
            runSpacing: 6,
            alignment: WrapAlignment.end,
            children: [
              if (st.isDownloading) ...[
                OutlinedButton(
                  key: const ValueKey('btn-pause-speech-model'),
                  style: _compactOutlinedStyle(p),
                  onPressed: _pauseSpeechModel,
                  child: const Text('暂停'),
                ),
                OutlinedButton(
                  key: const ValueKey('btn-cancel-speech-model'),
                  style: _compactOutlinedStyle(p, danger: true),
                  onPressed: _cancelSpeechModel,
                  child: const Text('取消'),
                ),
              ] else if (st.isPaused || st.isError) ...[
                FilledButton(
                  key: const ValueKey('btn-resume-speech-model'),
                  style: _compactFilledStyle(),
                  onPressed: _downloadSpeechModel,
                  child: const Text('继续'),
                ),
                OutlinedButton(
                  key: const ValueKey('btn-cancel-speech-model'),
                  style: _compactOutlinedStyle(p, danger: true),
                  onPressed: _cancelSpeechModel,
                  child: const Text('取消'),
                ),
              ] else if (st.isVerifying) ...[
                OutlinedButton(
                  key: const ValueKey('btn-cancel-speech-model'),
                  style: _compactOutlinedStyle(p, danger: true),
                  onPressed: _cancelSpeechModel,
                  child: const Text('取消'),
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildLocalModelRow(PureReadPalette p, LocalModelState st) {
    final spec = st.spec;
    final showProgressArea =
        st.isDownloading ||
        st.isPaused ||
        st.isVerifying ||
        (st.isError && st.hasPartialData);

    return Container(
      key: ValueKey('local-model-card-${spec.id}'),
      margin: const EdgeInsets.only(bottom: 6),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
      decoration: BoxDecoration(
        color: p.surfaceSubtle,
        borderRadius: BorderRadius.circular(10),
      ),
      child: !showProgressArea
          ? Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '${spec.displayName} · ${spec.sizeLabel}',
                        style: TextStyle(
                          fontSize: 13.5,
                          fontWeight: FontWeight.w600,
                          color: p.ink,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        spec.description,
                        style: TextStyle(fontSize: 12, color: p.inkMuted),
                      ),
                      if (st.errorMessage.isNotEmpty) ...[
                        const SizedBox(height: 4),
                        Text(
                          st.errorMessage,
                          style: TextStyle(fontSize: 11.5, color: p.dangerInk),
                        ),
                      ],
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                if (st.isReady)
                  OutlinedButton(
                    key: ValueKey('btn-delete-model-${spec.id}'),
                    onPressed: () async {
                      await widget.controller.runtimeManager.unload(
                        onlyIfModelId: spec.id,
                      );
                      await widget.controller.modelManager.deleteModel(spec.id);
                    },
                    child: const Text('移除'),
                  )
                else
                  FilledButton(
                    key: ValueKey('btn-download-model-${spec.id}'),
                    onPressed: () => widget.controller.modelManager
                        .startOrResumeDownload(spec.id),
                    child: Text(st.isError ? '重试' : '下载'),
                  ),
              ],
            )
          : Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  '${spec.displayName} · ${spec.sizeLabel}',
                  style: TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w600,
                    color: p.ink,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  spec.description,
                  style: TextStyle(fontSize: 12, color: p.inkMuted),
                ),
                const SizedBox(height: 10),
                _buildDownloadProgressBlock(
                  p,
                  progressBarKey: ValueKey('local-model-progress-${spec.id}'),
                  progressTextKey: ValueKey(
                    'local-model-progress-text-${spec.id}',
                  ),
                  summaryLabel: st.progressSummaryLabel,
                  trailingLabel: st.isDownloading
                      ? (st.speedLabel.isNotEmpty ? st.speedLabel : '下载中')
                      : st.isPaused
                      ? '已暂停'
                      : st.isVerifying
                      ? '校验中'
                      : '下载中断',
                  trailingColor: st.isError
                      ? p.dangerInk
                      : (st.isPaused ? p.amberInk : p.inkMuted),
                  hasKnownTotalBytes: st.hasKnownTotalBytes,
                  progress: st.progress,
                  isDownloading: st.isDownloading,
                  isPaused: st.isPaused,
                  isError: st.isError,
                ),
                if (st.errorMessage.isNotEmpty) ...[
                  const SizedBox(height: 6),
                  Text(
                    st.errorMessage,
                    style: TextStyle(fontSize: 11.5, color: p.dangerInk),
                  ),
                ],
                const SizedBox(height: 10),
                Align(
                  alignment: Alignment.centerRight,
                  child: Wrap(
                    spacing: 8,
                    runSpacing: 6,
                    alignment: WrapAlignment.end,
                    children: [
                      if (st.isDownloading) ...[
                        OutlinedButton(
                          key: ValueKey('btn-pause-model-${spec.id}'),
                          style: _compactOutlinedStyle(p),
                          onPressed: () => widget.controller.modelManager
                              .pauseDownload(spec.id),
                          child: const Text('暂停'),
                        ),
                        OutlinedButton(
                          key: ValueKey('btn-cancel-model-${spec.id}'),
                          style: _compactOutlinedStyle(p, danger: true),
                          onPressed: () => widget.controller.modelManager
                              .cancelDownload(spec.id),
                          child: const Text('取消'),
                        ),
                      ] else if (st.isPaused || st.isError) ...[
                        FilledButton(
                          key: ValueKey('btn-resume-model-${spec.id}'),
                          style: _compactFilledStyle(),
                          onPressed: () => widget.controller.modelManager
                              .startOrResumeDownload(spec.id),
                          child: const Text('继续'),
                        ),
                        OutlinedButton(
                          key: ValueKey('btn-cancel-model-${spec.id}'),
                          style: _compactOutlinedStyle(p, danger: true),
                          onPressed: () => widget.controller.modelManager
                              .cancelDownload(spec.id),
                          child: const Text('取消'),
                        ),
                      ] else if (st.isVerifying) ...[
                        OutlinedButton(
                          key: ValueKey('btn-cancel-model-${spec.id}'),
                          style: _compactOutlinedStyle(p, danger: true),
                          onPressed: () => widget.controller.modelManager
                              .cancelDownload(spec.id),
                          child: const Text('取消'),
                        ),
                      ],
                    ],
                  ),
                ),
              ],
            ),
    );
  }

  Widget _sectionCard(
    PureReadPalette p, {
    required String title,
    required Widget child,
  }) {
    return LiquidGlassSurface(
      tier: LiquidGlassTier.standard,
      enableShaderRefraction: false,
      borderRadius: BorderRadius.circular(20),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            title,
            style: TextStyle(
              fontSize: 14.5,
              fontWeight: FontWeight.w600,
              color: p.ink,
            ),
          ),
          const SizedBox(height: 9),
          child,
        ],
      ),
    );
  }
}
