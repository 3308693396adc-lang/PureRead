import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:qr/qr.dart';
import 'package:url_launcher/url_launcher.dart';

import '../state/pureread_controller.dart';
import '../sync/cloud/aliyun_drive_client.dart';
import '../sync/cloud/cloud_drive_models.dart';
import '../sync/cloud/cloud_drive_provider.dart';
import '../sync/cloud/google_drive_client.dart';
import '../sync/cloud/oauth_loopback_helper.dart';
import '../sync/cloud/quark_drive_client.dart';
import '../theme/pureread_theme.dart';
import 'motion_primitives.dart';

/// 设置页核心模块：PureCloud 实时同步中枢（推荐，自动维护 `/gdrive/Pure Series/PureRead`）
/// 以及夸克网盘 / 阿里云盘 / Google 网盘独立直连双向实时同步（统一维护 `Pure Series/{PureView, PureRead, PureNote}`）。
class CloudSyncSection extends StatefulWidget {
  const CloudSyncSection({super.key, required this.controller});

  final PureReadController controller;

  @override
  State<CloudSyncSection> createState() => _CloudSyncSectionState();
}

class _CloudSyncSectionState extends State<CloudSyncSection> {
  // PureCloud 实时联动表单控制器
  final TextEditingController _pcPairingCodeCtrl = TextEditingController();
  final TextEditingController _pcEndpointCtrl = TextEditingController();
  final TextEditingController _pcTokenCtrl = TextEditingController();

  // Google Drive 表单控制器
  final TextEditingController _gClientIdCtrl = TextEditingController();
  final TextEditingController _gClientSecretCtrl = TextEditingController();
  final TextEditingController _gRefreshTokenCtrl = TextEditingController();
  final TextEditingController _gAccessTokenCtrl = TextEditingController();

  // 阿里云盘表单控制器
  final TextEditingController _aliClientIdCtrl = TextEditingController();
  final TextEditingController _aliClientSecretCtrl = TextEditingController();
  final TextEditingController _aliRefreshTokenCtrl = TextEditingController();
  final TextEditingController _aliAccessTokenCtrl = TextEditingController();
  final TextEditingController _aliOAuthTokenUrlCtrl = TextEditingController();
  AliyunDriveScope _aliScope = AliyunDriveScope.resource;

  // 夸克网盘表单控制器
  final TextEditingController _quarkCookieCtrl = TextEditingController();

  bool _showPureCloudManual = false;
  bool _showGoogleAdvanced = false;
  bool _showAliyunAdvanced = false;
  bool _showQuarkGuide = false;
  bool _showGoogleGuide = false;
  bool _showAliyunGuide = false;
  bool _showConfigForm = true;
  bool _authorizing = false;
  bool _saving = false;
  String? _statusMessage;
  String? _errorMessage;
  OAuthLoopbackSession? _activeOAuthSession;

  CloudDriveProvider? _syncedFormProvider;

  @override
  void initState() {
    super.initState();
    widget.controller.cloudSync.addListener(_onCloudStateChanged);
    widget.controller.tsnet.addListener(_onCloudStateChanged);
    _syncControllersFromManager(force: true);
  }

  @override
  void didUpdateWidget(covariant CloudSyncSection oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.cloudSync.removeListener(_onCloudStateChanged);
      oldWidget.controller.tsnet.removeListener(_onCloudStateChanged);
      widget.controller.cloudSync.addListener(_onCloudStateChanged);
      widget.controller.tsnet.addListener(_onCloudStateChanged);
      _syncControllersFromManager(force: true);
    }
  }

  @override
  void dispose() {
    widget.controller.cloudSync.removeListener(_onCloudStateChanged);
    widget.controller.tsnet.removeListener(_onCloudStateChanged);
    unawaited(_activeOAuthSession?.close());
    _pcPairingCodeCtrl.dispose();
    _pcEndpointCtrl.dispose();
    _pcTokenCtrl.dispose();
    _gClientIdCtrl.dispose();
    _gClientSecretCtrl.dispose();
    _gRefreshTokenCtrl.dispose();
    _gAccessTokenCtrl.dispose();
    _aliClientIdCtrl.dispose();
    _aliClientSecretCtrl.dispose();
    _aliRefreshTokenCtrl.dispose();
    _aliAccessTokenCtrl.dispose();
    _aliOAuthTokenUrlCtrl.dispose();
    _quarkCookieCtrl.dispose();
    super.dispose();
  }

  void _onCloudStateChanged() {
    if (!mounted) return;
    _syncControllersFromManager();
    setState(() {});
  }

  void _syncControllersFromManager({bool force = false}) {
    final mgr = widget.controller.cloudSync;
    if (!force && _syncedFormProvider == mgr.activeProvider) return;
    _syncedFormProvider = mgr.activeProvider;

    final pc = mgr.credentialsFor(CloudDriveProvider.pureCloud);
    _pcEndpointCtrl.text = pc.endpoint.isNotEmpty
        ? pc.endpoint
        : pc.localEndpoint;
    _pcTokenCtrl.clear();
    _pcPairingCodeCtrl.clear();

    final g = mgr.credentialsFor(CloudDriveProvider.googleDrive);
    _gClientIdCtrl.text = g.clientId;
    _gClientSecretCtrl.clear();
    _gRefreshTokenCtrl.clear();
    _gAccessTokenCtrl.clear();

    final ali = mgr.credentialsFor(CloudDriveProvider.aliyunDrive);
    _aliClientIdCtrl.text = ali.clientId;
    _aliClientSecretCtrl.clear();
    _aliRefreshTokenCtrl.clear();
    _aliAccessTokenCtrl.clear();
    _aliOAuthTokenUrlCtrl.text = ali.oauthTokenUrl;
    _aliScope = ali.aliyunScope;

    _quarkCookieCtrl.clear();
    _showConfigForm = !mgr.isActiveProviderConfigured;
  }

  String _cleanErr(Object error) {
    final mgr = widget.controller.cloudSync;
    return CloudHttpUtils.sanitizeError(
      error,
      secrets: [
        ...mgr.activeCredentials.sensitiveValues(),
        _pcTokenCtrl.text.trim(),
        _gClientSecretCtrl.text.trim(),
        _gRefreshTokenCtrl.text.trim(),
        _gAccessTokenCtrl.text.trim(),
        _aliClientSecretCtrl.text.trim(),
        _aliRefreshTokenCtrl.text.trim(),
        _aliAccessTokenCtrl.text.trim(),
        _quarkCookieCtrl.text.trim(),
      ],
    );
  }

  Future<void> _selectProvider(CloudDriveProvider provider) async {
    await widget.controller.cloudSync.selectProvider(provider);
    if (!mounted) return;
    setState(() {
      _statusMessage = null;
      _errorMessage = null;
      _syncControllersFromManager(force: true);
    });
  }

  Future<void> _autoConnectLocalPureCloud() async {
    if (_saving || _authorizing) return;
    setState(() {
      _authorizing = true;
      _statusMessage = null;
      _errorMessage = null;
    });
    try {
      final mgr = widget.controller.cloudSync;
      final creds = await mgr.autoDiscoverWindowsPureCloud(
        verifyImmediately: false,
      );
      if (creds == null) {
        throw const CloudSyncException(
          '未检测到本机 PureCloud 联动配置文件，请先启动电脑端 PureCloud 或粘贴 cgbridge:// 连接码。',
        );
      }
      final info = await mgr.testConnection(
        providerOverride: CloudDriveProvider.pureCloud,
      );
      if (mounted) {
        setState(() {
          _showConfigForm = false;
          _statusMessage =
              '已一键连接本机 PureCloud（${info.displayName}），实时双向同步目录：${mgr.displaySyncPath}';
        });
      }
    } catch (err) {
      if (mounted) {
        setState(() => _errorMessage = _cleanErr(err));
      }
    } finally {
      if (mounted) setState(() => _authorizing = false);
    }
  }

  Future<void> _bindPureCloudByPairingCode() async {
    var raw = _pcPairingCodeCtrl.text.trim();
    if (raw.isEmpty) {
      final clip = await Clipboard.getData(Clipboard.kTextPlain);
      raw = clip?.text?.trim() ?? '';
      if (raw.isNotEmpty) {
        _pcPairingCodeCtrl.text = raw;
      }
    }
    if (raw.isEmpty) {
      setState(() => _errorMessage = '请先粘贴从电脑 PureCloud 复制的 cgbridge:// 连接码。');
      return;
    }

    setState(() {
      _saving = true;
      _statusMessage = null;
      _errorMessage = null;
    });
    try {
      final mgr = widget.controller.cloudSync;
      await mgr.importTransferCode(raw);
      _pcPairingCodeCtrl.clear();
      try {
        final info = await mgr.testConnection(
          providerOverride: CloudDriveProvider.pureCloud,
        );
        if (mounted) {
          setState(() {
            _showConfigForm = false;
            _statusMessage =
                'PureCloud 配对成功（${info.displayName}），已开启实时双向同步：${mgr.displaySyncPath}';
          });
        }
      } catch (verifyErr) {
        if (mounted) {
          setState(() {
            _showConfigForm = false;
            _statusMessage =
                '已保存 PureCloud 配对配置（${mgr.displaySyncPath}），待连接就绪后自动同步。';
            _errorMessage = _cleanErr(verifyErr);
          });
        }
      }
    } catch (err) {
      if (mounted) setState(() => _errorMessage = _cleanErr(err));
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _saveCurrentCredentials() async {
    if (_saving) return;
    setState(() {
      _saving = true;
      _statusMessage = null;
      _errorMessage = null;
    });
    try {
      final mgr = widget.controller.cloudSync;
      final provider = mgr.activeProvider;
      final existing = mgr.credentialsFor(provider);

      late final CloudDriveCredentials next;
      switch (provider) {
        case CloudDriveProvider.pureCloud:
          final pastedCode = _pcPairingCodeCtrl.text.trim();
          if (pastedCode.isNotEmpty) {
            final parsed = PureCloudPairingCodec.parse(pastedCode);
            next = parsed;
            _pcPairingCodeCtrl.clear();
          } else {
            var ep = _pcEndpointCtrl.text.trim();
            if (ep.isNotEmpty && !ep.contains('://')) {
              ep = 'http://$ep';
            }
            if (ep.isEmpty) {
              ep = existing.endpoint.isNotEmpty
                  ? existing.endpoint
                  : 'http://127.0.0.1:5245';
            }
            final token = _pcTokenCtrl.text.trim().isNotEmpty
                ? _pcTokenCtrl.text.trim()
                : existing.bridgeToken;
            if (token.isEmpty) {
              throw const CloudSyncException(
                '请粘贴 cgbridge:// 配对连接码，或填写 PureCloud 安全令牌。',
              );
            }
            next = existing.copyWith(
              endpoint: ep,
              localEndpoint: ep.contains('127.0.0.1') || ep.contains('localhost')
                  ? ep
                  : existing.localEndpoint,
              bridgeToken: token,
            );
          }
          break;
        case CloudDriveProvider.googleDrive:
          final clientId = _gClientIdCtrl.text.trim();
          final clientSecret = _gClientSecretCtrl.text.trim().isNotEmpty
              ? _gClientSecretCtrl.text.trim()
              : existing.clientSecret;
          final refresh = _gRefreshTokenCtrl.text.trim().isNotEmpty
              ? _gRefreshTokenCtrl.text.trim()
              : existing.refreshToken;
          final access = _gAccessTokenCtrl.text.trim().isNotEmpty
              ? _gAccessTokenCtrl.text.trim()
              : existing.accessToken;
          next = existing.copyWith(
            clientId: clientId,
            clientSecret: clientSecret,
            refreshToken: refresh,
            accessToken: access,
            clearAccessTokenExpiresAt: _gAccessTokenCtrl.text.trim().isNotEmpty,
          );
          if (!next.hasUsableAuth && next.clientId.isEmpty) {
            throw const CloudSyncException(
              '请填写 Google OAuth Client ID 并点击浏览器授权，或直接填写令牌。',
            );
          }
          break;
        case CloudDriveProvider.aliyunDrive:
          final clientId = _aliClientIdCtrl.text.trim();
          final clientSecret = _aliClientSecretCtrl.text.trim().isNotEmpty
              ? _aliClientSecretCtrl.text.trim()
              : existing.clientSecret;
          final refresh = _aliRefreshTokenCtrl.text.trim().isNotEmpty
              ? _aliRefreshTokenCtrl.text.trim()
              : existing.refreshToken;
          final access = _aliAccessTokenCtrl.text.trim().isNotEmpty
              ? _aliAccessTokenCtrl.text.trim()
              : existing.accessToken;
          final oauthUrl = _aliOAuthTokenUrlCtrl.text.trim();
          final scopeChanged = existing.aliyunScope != _aliScope;
          next = existing.copyWith(
            clientId: clientId,
            clientSecret: clientSecret,
            refreshToken: refresh,
            accessToken: access,
            aliyunScope: _aliScope,
            oauthTokenUrl: oauthUrl,
            driveId: scopeChanged ? '' : existing.driveId,
            clearAccessTokenExpiresAt:
                _aliAccessTokenCtrl.text.trim().isNotEmpty,
          );
          if (!next.hasUsableAuth && next.clientId.isEmpty) {
            throw const CloudSyncException(
              '请填写阿里云盘 Client ID / Secret 进行授权，或直接填写令牌。',
            );
          }
          break;
        case CloudDriveProvider.quarkDrive:
          final cookie = _quarkCookieCtrl.text.trim().isNotEmpty
              ? _quarkCookieCtrl.text.trim()
              : existing.cookie;
          if (cookie.isEmpty) {
            throw const CloudSyncException('请先粘贴夸克网盘 Cookie 后再保存。');
          }
          next = existing.copyWith(cookie: cookie);
          break;
      }

      await mgr.saveCredentials(next);
      _pcTokenCtrl.clear();
      _gClientSecretCtrl.clear();
      _gRefreshTokenCtrl.clear();
      _gAccessTokenCtrl.clear();
      _aliClientSecretCtrl.clear();
      _aliRefreshTokenCtrl.clear();
      _aliAccessTokenCtrl.clear();
      _quarkCookieCtrl.clear();

      if (mounted) {
        setState(() {
          _statusMessage =
              '已加密保存${provider.label}凭证，可点击「测试连接」验证并定位 ${mgr.displaySyncPath} 目录。';
          if (next.hasUsableAuth) _showConfigForm = false;
        });
      }
    } catch (err) {
      if (mounted) {
        setState(() => _errorMessage = _cleanErr(err));
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _authorizeGoogleInBrowser() async {
    if (_authorizing) return;
    final mgr = widget.controller.cloudSync;
    final existing = mgr.credentialsFor(CloudDriveProvider.googleDrive);
    final clientId = _gClientIdCtrl.text.trim().isNotEmpty
        ? _gClientIdCtrl.text.trim()
        : existing.clientId;
    final clientSecret = _gClientSecretCtrl.text.trim().isNotEmpty
        ? _gClientSecretCtrl.text.trim()
        : existing.clientSecret;
    if (clientId.isEmpty) {
      setState(() {
        _errorMessage = '请先填写 Google OAuth Client ID（桌面应用类型），再点击一键授权。';
      });
      return;
    }

    setState(() {
      _authorizing = true;
      _errorMessage = null;
      _statusMessage = '正在打开系统浏览器完成 Google 网盘授权…';
    });

    OAuthLoopbackSession? session;
    try {
      final pkce = OAuthPkcePair.generate();
      session = await OAuthLoopbackSession.start(expectedState: pkce.state);
      _activeOAuthSession = session;
      final authUrl = GoogleDriveClient.buildAuthorizeUrl(
        clientId: clientId,
        redirectUri: session.redirectUri,
        codeChallenge: pkce.codeChallenge,
        state: pkce.state,
      );
      await launchUrl(authUrl, mode: LaunchMode.externalApplication);
      final code = await session.waitForCode();
      final creds = await GoogleDriveClient.exchangeAuthorizationCode(
        clientId: clientId,
        clientSecret: clientSecret,
        code: code,
        redirectUri: session.redirectUri,
        codeVerifier: pkce.codeVerifier,
      );
      await mgr.saveCredentials(creds);
      _gClientSecretCtrl.clear();
      final info = await mgr.testConnection(
        providerOverride: CloudDriveProvider.googleDrive,
      );
      if (mounted) {
        setState(() {
          _showConfigForm = false;
          _statusMessage =
              'Google 网盘授权成功：${info.displayName}，已自动定位 ${mgr.displaySyncPath}';
        });
      }
    } catch (err) {
      if (mounted) {
        setState(() {
          _statusMessage = null;
          _errorMessage = _cleanErr(err);
        });
      }
    } finally {
      if (_activeOAuthSession == session) _activeOAuthSession = null;
      await session?.close();
      if (mounted) setState(() => _authorizing = false);
    }
  }

  Future<void> _authorizeAliyunInBrowser() async {
    if (_authorizing) return;
    final mgr = widget.controller.cloudSync;
    final existing = mgr.credentialsFor(CloudDriveProvider.aliyunDrive);
    final clientId = _aliClientIdCtrl.text.trim().isNotEmpty
        ? _aliClientIdCtrl.text.trim()
        : existing.clientId;
    final clientSecret = _aliClientSecretCtrl.text.trim().isNotEmpty
        ? _aliClientSecretCtrl.text.trim()
        : existing.clientSecret;
    if (clientId.isEmpty || clientSecret.isEmpty) {
      setState(() {
        _errorMessage = '请先填写阿里云盘开放平台 Client ID 与 Client Secret。';
      });
      return;
    }

    setState(() {
      _authorizing = true;
      _errorMessage = null;
      _statusMessage = '正在打开浏览器完成阿里云盘授权…';
    });

    OAuthLoopbackSession? session;
    try {
      final pkce = OAuthPkcePair.generate();
      session = await OAuthLoopbackSession.start(expectedState: pkce.state);
      _activeOAuthSession = session;
      final authUrl = AliyunDriveClient.buildAuthorizeUrl(
        clientId: clientId,
        redirectUri: session.redirectUri,
        state: pkce.state,
      );
      await launchUrl(authUrl, mode: LaunchMode.externalApplication);
      final code = await session.waitForCode();
      final creds = await AliyunDriveClient.exchangeAuthorizationCode(
        clientId: clientId,
        clientSecret: clientSecret,
        code: code,
        scope: _aliScope,
        oauthTokenUrl: _aliOAuthTokenUrlCtrl.text.trim(),
      );
      await mgr.saveCredentials(creds);
      _aliClientSecretCtrl.clear();
      final info = await mgr.testConnection(
        providerOverride: CloudDriveProvider.aliyunDrive,
      );
      if (mounted) {
        setState(() {
          _showConfigForm = false;
          _statusMessage =
              '阿里云盘授权成功：${info.displayName}，已自动定位 ${mgr.displaySyncPath}';
        });
      }
    } catch (err) {
      if (mounted) {
        setState(() {
          _statusMessage = null;
          _errorMessage = _cleanErr(err);
        });
      }
    } finally {
      if (_activeOAuthSession == session) _activeOAuthSession = null;
      await session?.close();
      if (mounted) setState(() => _authorizing = false);
    }
  }

  Future<void> _authorizeAliyunByQrCode() async {
    if (_authorizing) return;
    final mgr = widget.controller.cloudSync;
    final existing = mgr.credentialsFor(CloudDriveProvider.aliyunDrive);
    final clientId = _aliClientIdCtrl.text.trim().isNotEmpty
        ? _aliClientIdCtrl.text.trim()
        : existing.clientId;
    final clientSecret = _aliClientSecretCtrl.text.trim().isNotEmpty
        ? _aliClientSecretCtrl.text.trim()
        : existing.clientSecret;
    if (clientId.isEmpty || clientSecret.isEmpty) {
      setState(() {
        _errorMessage = '扫码授权需先填写阿里云盘开放平台 Client ID 与 Client Secret。';
      });
      return;
    }

    setState(() {
      _authorizing = true;
      _errorMessage = null;
      _statusMessage = '正在向阿里云盘请求扫码授权二维码…';
    });

    try {
      final qrSession = await AliyunDriveClient.createQrCodeLogin(
        clientId: clientId,
        clientSecret: clientSecret,
      );
      if (!mounted) return;
      final authCode = await showDialog<String>(
        context: context,
        barrierDismissible: false,
        builder: (ctx) => _AliyunQrDialog(session: qrSession),
      );
      if (authCode == null || authCode.isEmpty) {
        if (mounted) {
          setState(() => _statusMessage = null);
        }
        return;
      }
      final creds = await AliyunDriveClient.exchangeAuthorizationCode(
        clientId: clientId,
        clientSecret: clientSecret,
        code: authCode,
        scope: _aliScope,
        oauthTokenUrl: _aliOAuthTokenUrlCtrl.text.trim(),
      );
      await mgr.saveCredentials(creds);
      _aliClientSecretCtrl.clear();
      final info = await mgr.testConnection(
        providerOverride: CloudDriveProvider.aliyunDrive,
      );
      if (mounted) {
        setState(() {
          _showConfigForm = false;
          _statusMessage =
              '阿里云盘扫码登录成功：${info.displayName}，已定位 ${mgr.displaySyncPath}';
        });
      }
    } catch (err) {
      if (mounted) {
        setState(() {
          _statusMessage = null;
          _errorMessage = _cleanErr(err);
        });
      }
    } finally {
      if (mounted) setState(() => _authorizing = false);
    }
  }

  Future<void> _authorizeQuarkByQrCode() async {
    if (_authorizing) return;
    final mgr = widget.controller.cloudSync;
    setState(() {
      _authorizing = true;
      _errorMessage = null;
      _statusMessage = '正在获取夸克网盘 App 扫码登录二维码…';
    });

    try {
      final qrSession = await QuarkDriveClient.createQrCodeLogin();
      if (!mounted) return;
      final pollResult = await showDialog<QuarkQrPollResult>(
        context: context,
        barrierDismissible: false,
        builder: (ctx) => _QuarkQrDialog(initialSession: qrSession),
      );
      if (pollResult == null || pollResult.cookie.trim().isEmpty) {
        if (mounted) {
          setState(() => _statusMessage = null);
        }
        return;
      }
      final existing = mgr.credentialsFor(CloudDriveProvider.quarkDrive);
      final creds = existing.copyWith(
        cookie: pollResult.cookie.trim(),
        accountName: pollResult.nickname.trim().isNotEmpty
            ? pollResult.nickname.trim()
            : existing.accountName,
      );
      await mgr.saveCredentials(creds);
      _quarkCookieCtrl.clear();
      final info = await mgr.testConnection(
        providerOverride: CloudDriveProvider.quarkDrive,
      );
      if (mounted) {
        setState(() {
          _showConfigForm = false;
          _statusMessage =
              '夸克网盘扫码登录成功：${info.displayName}，已自动创建并就绪 ${mgr.displaySyncPath}';
        });
      }
    } catch (err) {
      if (mounted) {
        setState(() {
          _statusMessage = null;
          _errorMessage = _cleanErr(err);
        });
      }
    } finally {
      if (mounted) setState(() => _authorizing = false);
    }
  }

  Future<void> _showManualCallbackInputDialog() async {
    final session = _activeOAuthSession;
    if (session == null) return;
    final pasted = await showDialog<String>(
      context: context,
      builder: (_) => const _ManualCallbackInputDialog(),
    );
    if (pasted != null && pasted.isNotEmpty) {
      try {
        session.submitManualInput(pasted);
      } catch (err) {
        if (mounted) setState(() => _errorMessage = _cleanErr(err));
      }
    }
  }

  Future<void> _testConnection() async {
    setState(() {
      _statusMessage = null;
      _errorMessage = null;
    });
    try {
      final mgr = widget.controller.cloudSync;
      final info = await mgr.testConnection();
      if (!mounted) return;
      final quota = info.quotaLabel.isNotEmpty ? '（${info.quotaLabel}）' : '';
      setState(() {
        _showConfigForm = false;
        _statusMessage =
            '连接成功：${info.displayName}$quota，已就绪 ${mgr.displaySyncPath}';
      });
    } catch (err) {
      if (mounted) {
        setState(() => _errorMessage = _cleanErr(err));
      }
    }
  }

  Future<void> _runSync(CloudSyncMode mode) async {
    setState(() {
      _statusMessage = null;
      _errorMessage = null;
    });
    try {
      final report = await widget.controller.cloudSync.syncNow(mode: mode);
      if (!mounted) return;
      setState(() {
        _statusMessage =
            '${report.provider.label} /${report.folderName} 同步完成：${report.toConciseSummary()}';
      });
    } catch (err) {
      if (mounted) {
        setState(() => _errorMessage = _cleanErr(err));
      }
    }
  }

  Future<void> _editFolderNameDialog() async {
    final mgr = widget.controller.cloudSync;
    final isPureCloud = mgr.activeProvider == CloudDriveProvider.pureCloud;
    final initialText = isPureCloud
        ? mgr.effectiveSyncFolderFor(CloudDriveProvider.pureCloud)
        : mgr.config.normalizedFolderName;
    final ctrl = TextEditingController(text: initialText);
    final next = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('设置同步目录路径', style: TextStyle(fontSize: 16)),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TextField(
              key: const ValueKey('input-cloud-folder-name'),
              controller: ctrl,
              autofocus: true,
              decoration: InputDecoration(
                labelText: isPureCloud ? 'PureCloud 桥接路径' : '网盘文件夹路径',
                hintText: isPureCloud
                    ? kDefaultPureCloudSyncFolder
                    : kDefaultDirectCloudSyncFolder,
              ),
            ),
            const SizedBox(height: 8),
            Text(
              isPureCloud
                  ? '默认同步至 /gdrive/Pure Series/PureRead，支持手机与电脑实时互通。'
                  : '默认同步至 Pure Series/PureRead（并自动建立 PureView / PureRead / PureNote 统一目录）。',
              style: const TextStyle(fontSize: 12),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const ValueKey('btn-confirm-cloud-folder'),
            onPressed: () => Navigator.of(ctx).pop(ctrl.text.trim()),
            child: const Text('保存'),
          ),
        ],
      ),
    );
    ctrl.dispose();
    if (next != null && mounted) {
      await mgr.updateSettings(rootFolderName: next);
      if (mounted) {
        setState(() {
          _statusMessage = '同步目录已设为 ${mgr.displaySyncPath}';
        });
      }
    }
  }

  Future<void> _exportTransferCode() async {
    final mgr = widget.controller.cloudSync;
    if (!mgr.isActiveProviderConfigured) {
      setState(() => _errorMessage = '请先配置并保存当前网盘凭证后再导出给其他设备。');
      return;
    }
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('复制配置到另一台设备', style: TextStyle(fontSize: 16)),
        content: const Text(
          '配置码包含当前网盘的登录授权凭证，仅限在你本人的手机与电脑之间私密粘贴使用，切勿发给他人。',
          style: TextStyle(fontSize: 13, height: 1.5),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('复制到剪贴板'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    try {
      final code = mgr.exportActiveTransferCode();
      await Clipboard.setData(ClipboardData(text: code));
      if (mounted) {
        setState(() {
          _errorMessage = null;
          _statusMessage =
              '已复制${mgr.activeProvider.label}同步配置码，在另一台设备点击「粘贴设备配置」即可一键连通。';
        });
      }
    } catch (err) {
      if (mounted) setState(() => _errorMessage = _cleanErr(err));
    }
  }

  Future<void> _importTransferCodeDialog() async {
    final ctrl = TextEditingController();
    final pasted = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('粘贴配对码或设备同步配置', style: TextStyle(fontSize: 16)),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TextField(
              key: const ValueKey('input-cloud-transfer-code'),
              controller: ctrl,
              maxLines: 3,
              decoration: const InputDecoration(
                labelText: 'PureCloud 连接码或同步配置码',
                hintText: 'cgbridge://connect?... 或 pureread-cloud://v1/...',
              ),
            ),
            const SizedBox(height: 6),
            TextButton.icon(
              onPressed: () async {
                final data = await Clipboard.getData(Clipboard.kTextPlain);
                if (data?.text != null) {
                  ctrl.text = data!.text!.trim();
                }
              },
              icon: const Icon(Icons.content_paste_rounded, size: 15),
              label: const Text('从剪贴板粘贴'),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const ValueKey('btn-confirm-cloud-transfer'),
            onPressed: () => Navigator.of(ctx).pop(ctrl.text.trim()),
            child: const Text('导入配置'),
          ),
        ],
      ),
    );
    ctrl.dispose();
    if (pasted == null || pasted.isEmpty || !mounted) return;
    try {
      final provider = await widget.controller.cloudSync.importTransferCode(
        pasted,
      );
      if (!mounted) return;
      _syncControllersFromManager(force: true);
      setState(() {
        _showConfigForm = false;
        _errorMessage = null;
        _statusMessage =
            '已导入${provider.label}同步配置（${widget.controller.cloudSync.displaySyncPath}），可直接点击「立即同步」。';
      });
    } catch (err) {
      if (mounted) setState(() => _errorMessage = _cleanErr(err));
    }
  }

  String _formatLastSyncTime(DateTime? dt) {
    if (dt == null) return '尚未同步';
    final local = dt.toLocal();
    final diff = DateTime.now().difference(local);
    if (diff.inSeconds < 60) return '刚刚';
    if (diff.inMinutes < 60) return '${diff.inMinutes} 分钟前';
    if (diff.inHours < 24) return '${diff.inHours} 小时前';
    String two(int n) => n.toString().padLeft(2, '0');
    return '${local.month}-${local.day} ${two(local.hour)}:${two(local.minute)}';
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

  @override
  Widget build(BuildContext context) {
    final p = PureReadPalette.of(context);
    final mgr = widget.controller.cloudSync;
    final provider = mgr.activeProvider;
    final cfg = mgr.config;
    final creds = mgr.activeCredentials;
    final account = mgr.activeAccountInfo;
    final configured = mgr.isActiveProviderConfigured;
    final progress = mgr.progress;
    final busy = mgr.isManualSyncing || mgr.isVerifying || _authorizing;
    final isPureCloud = provider == CloudDriveProvider.pureCloud;

    return Column(
      key: const ValueKey('cloud-drive-sync-section'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // 1. 四大同步通道并列切换（PureCloud 中枢 + 三大网盘独立直连）
        SpringSegmentedPill<CloudDriveProvider>(
          height: 36,
          items: const [
            (
              value: CloudDriveProvider.pureCloud,
              label: 'PureCloud 中枢',
              key: ValueKey('cloud-provider-pure_cloud'),
            ),
            (
              value: CloudDriveProvider.quarkDrive,
              label: '夸克网盘',
              key: ValueKey('cloud-provider-quark_drive'),
            ),
            (
              value: CloudDriveProvider.aliyunDrive,
              label: '阿里云盘',
              key: ValueKey('cloud-provider-aliyun_drive'),
            ),
            (
              value: CloudDriveProvider.googleDrive,
              label: 'Google 网盘',
              key: ValueKey('cloud-provider-google_drive'),
            ),
          ],
          selected: provider,
          onSelected: _selectProvider,
        ),
        const SizedBox(height: 10),

        // 2. 网盘目录与同步内容概览条
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 8),
          decoration: BoxDecoration(
            color: p.surfaceSubtle,
            borderRadius: BorderRadius.circular(11),
            border: Border.all(color: p.border),
          ),
          child: Row(
            children: [
              Icon(
                isPureCloud ? Icons.bolt_rounded : Icons.folder_outlined,
                size: 17,
                color: p.inkSecondary,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Flexible(
                          child: Text(
                            isPureCloud
                                ? 'PureCloud 实时同步（推荐）：${mgr.displaySyncPath}'
                                : '网盘统一目录：${mgr.displaySyncPath}',
                            key: const ValueKey('cloud-folder-label'),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w600,
                              color: p.ink,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 2),
                    Text(
                      isPureCloud
                          ? '经电脑端 PureCloud 实时双向同步书库（≤200MB 自动传原书）、翻页进度、知识点、批注与问答，自动维护 Pure Series 统一目录'
                          : '连接后自动在网盘创建 Pure Series/{PureView, PureRead, PureNote} 目录，双向实时同步原书（≤200MB）、翻页页码、知识点与笔记',
                      style: TextStyle(
                        fontSize: 11.5,
                        color: p.inkMuted,
                        height: 1.35,
                      ),
                    ),
                  ],
                ),
              ),
              IconButton(
                key: const ValueKey('btn-edit-cloud-folder'),
                tooltip: '修改同步路径',
                visualDensity: VisualDensity.compact,
                icon: Icon(Icons.edit_outlined, size: 16, color: p.inkMuted),
                onPressed: busy ? null : _editFolderNameDialog,
              ),
            ],
          ),
        ),
        const SizedBox(height: 10),

        // 3. 当前账号与实时状态指示灯
        Row(
          children: [
            Container(
              width: 8,
              height: 8,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: configured ? p.verifiedInk : p.inkMuted,
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Flexible(
                        child: Text(
                          configured
                              ? '已配置 · ${account?.displayName ?? (creds.accountName.isNotEmpty ? creds.accountName : provider.label)}'
                              : '未连接 ${provider.label}',
                          key: const ValueKey('cloud-connection-status'),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                            color: p.ink,
                          ),
                        ),
                      ),
                      if ((isPureCloud && mgr.isRealtimeWatchActive) ||
                          (!isPureCloud && configured && cfg.autoSyncEnabled)) ...[
                        const SizedBox(width: 6),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 1.5,
                          ),
                          decoration: BoxDecoration(
                            color: p.verifiedBg,
                            borderRadius: BorderRadius.circular(999),
                          ),
                          child: Text(
                            isPureCloud ? '实时监听中' : '实时自动同步',
                            style: TextStyle(
                              fontSize: 10.5,
                              fontWeight: FontWeight.w600,
                              color: p.verifiedInk,
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                  if (account != null && account.quotaLabel.isNotEmpty)
                    Text(
                      '网盘空间：${account.quotaLabel}',
                      style: TextStyle(fontSize: 11.5, color: p.inkMuted),
                    ),
                  if (mgr.isSilentSyncing)
                    Text(
                      '状态：静默同步中…',
                      key: const ValueKey('cloud-silent-sync-hint'),
                      style: TextStyle(fontSize: 11.5, color: p.inkMuted),
                    )
                  else if (mgr.isTransferringPdfInBackground &&
                      mgr.backgroundPdfTransferLabel != null)
                    Text(
                      '状态：元数据已就绪 · ${mgr.backgroundPdfTransferLabel}',
                      key: const ValueKey('cloud-bg-pdf-transfer-hint'),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 11.5, color: p.inkMuted),
                    ),
                  if (configured || cfg.lastSyncAt != null)
                    Text(
                      cfg.lastSyncAt != null &&
                              cfg.lastSyncSummary.trim().isNotEmpty
                          ? '最近实时同步：${_formatLastSyncTime(cfg.lastSyncAt)} · ${cfg.lastSyncSummary}'
                          : '最近实时同步：${_formatLastSyncTime(cfg.lastSyncAt)}',
                      key: const ValueKey('cloud-last-sync-time-label'),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 11.5, color: p.inkMuted),
                    ),
                ],
              ),
            ),
            TextButton(
              key: const ValueKey('btn-toggle-cloud-config'),
              style: TextButton.styleFrom(
                padding: const EdgeInsets.symmetric(horizontal: 8),
                minimumSize: const Size(0, 30),
              ),
              onPressed: () =>
                  setState(() => _showConfigForm = !_showConfigForm),
              child: Text(
                _showConfigForm ? '收起配置' : '修改配置',
                style: TextStyle(fontSize: 12, color: p.inkSecondary),
              ),
            ),
          ],
        ),

        // 4. 各服务商专属连接/凭证配置区
        if (_showConfigForm) ...[
          const SizedBox(height: 8),
          Container(
            padding: const EdgeInsets.all(11),
            decoration: BoxDecoration(
              color: p.surfaceSubtle.withValues(alpha: 0.72),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: p.border),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (provider == CloudDriveProvider.pureCloud)
                  _buildPureCloudConfigForm(p, creds, busy)
                else if (provider == CloudDriveProvider.googleDrive)
                  _buildGoogleConfigForm(p, creds, busy)
                else if (provider == CloudDriveProvider.aliyunDrive)
                  _buildAliyunConfigForm(p, creds, busy)
                else
                  _buildQuarkConfigForm(p, creds, busy),
                const SizedBox(height: 10),
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  alignment: WrapAlignment.spaceBetween,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Wrap(
                      spacing: 8,
                      runSpacing: 6,
                      children: [
                        OutlinedButton(
                          key: const ValueKey('btn-cloud-test-connection'),
                          style: _compactOutlinedStyle(p),
                          onPressed: busy || !configured
                              ? null
                              : _testConnection,
                          child: Text(mgr.isVerifying ? '验证中…' : '测试连接'),
                        ),
                        if (configured)
                          OutlinedButton(
                            key: const ValueKey('btn-cloud-clear-credentials'),
                            style: _compactOutlinedStyle(p, danger: true),
                            onPressed: busy
                                ? null
                                : () async {
                                    await mgr.clearCredentials(provider);
                                    if (mounted) {
                                      setState(() {
                                        _statusMessage =
                                            '已断开并清除${provider.label}本机连接凭证。';
                                      });
                                    }
                                  },
                            child: const Text('断开清除'),
                          ),
                      ],
                    ),
                    if (!isPureCloud || _showPureCloudManual)
                      FilledButton(
                        key: const ValueKey('btn-cloud-save-credentials'),
                        style: _compactFilledStyle(),
                        onPressed: busy || _saving
                            ? null
                            : _saveCurrentCredentials,
                        child: Text(_saving ? '保存中…' : '保存凭证'),
                      ),
                  ],
                ),
              ],
            ),
          ),
        ],

        // 5. 同步进度区（仅在用户手动触发同步时展示，后台静默同步零闪烁）
        if (mgr.isManualSyncing && progress != null) ...[
          const SizedBox(height: 10),
          Container(
            key: const ValueKey('cloud-sync-progress-box'),
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            decoration: BoxDecoration(
              color: p.surfaceSubtle,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: p.border),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    LdrsOrbit(size: 13, color: p.ink),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        progress.detail.isNotEmpty
                            ? '${progress.stage} (${progress.detail})'
                            : progress.stage,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w500,
                          color: p.ink,
                        ),
                      ),
                    ),
                    TextButton(
                      style: TextButton.styleFrom(
                        minimumSize: const Size(0, 26),
                        padding: const EdgeInsets.symmetric(horizontal: 6),
                      ),
                      onPressed: mgr.cancelSync,
                      child: Text(
                        '取消',
                        style: TextStyle(fontSize: 11.5, color: p.dangerInk),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 5),
                ClipRRect(
                  borderRadius: BorderRadius.circular(999),
                  child: LinearProgressIndicator(
                    value: progress.progress,
                    minHeight: 4,
                    backgroundColor: p.border,
                    valueColor: AlwaysStoppedAnimation<Color>(p.ink),
                  ),
                ),
              ],
            ),
          ),
        ],

        // 6. 状态/错误提示条
        if (_statusMessage != null) ...[
          const SizedBox(height: 8),
          Container(
            key: const ValueKey('cloud-sync-status-banner'),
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
                    _statusMessage!,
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
        if (_errorMessage != null || mgr.lastError != null) ...[
          const SizedBox(height: 8),
          Container(
            key: const ValueKey('cloud-sync-error-banner'),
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
                    _errorMessage ?? mgr.lastError!,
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

        const SizedBox(height: 10),
        // 7. 主同步按钮与跨端配置迁移按钮
        Wrap(
          spacing: 8,
          runSpacing: 8,
          alignment: WrapAlignment.spaceBetween,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                FilledButton.icon(
                  key: const ValueKey('btn-cloud-sync-now'),
                  style: _compactFilledStyle(),
                  onPressed: busy || !configured
                      ? null
                      : () => _runSync(CloudSyncMode.bidirectional),
                  icon: const Icon(Icons.cloud_sync_rounded, size: 15),
                  label: Text(mgr.isManualSyncing ? '同步中…' : '立即同步'),
                ),
                PopupMenuButton<CloudSyncMode>(
                  key: const ValueKey('btn-cloud-sync-direction'),
                  enabled: !busy && configured,
                  tooltip: '指定单向同步',
                  onSelected: _runSync,
                  itemBuilder: (_) => const [
                    PopupMenuItem(
                      value: CloudSyncMode.pushLocal,
                      child: Text('仅上传本机资料到云端'),
                    ),
                    PopupMenuItem(
                      value: CloudSyncMode.pullRemote,
                      child: Text('仅从云端拉取合并到本机'),
                    ),
                  ],
                  child: OutlinedButton(
                    style: _compactOutlinedStyle(p),
                    onPressed: null,
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          '单向',
                          style: TextStyle(
                            color: (!busy && configured) ? p.ink : p.inkMuted,
                          ),
                        ),
                        Icon(
                          Icons.arrow_drop_down_rounded,
                          size: 16,
                          color: (!busy && configured) ? p.ink : p.inkMuted,
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                if (configured)
                  OutlinedButton(
                    key: const ValueKey('btn-cloud-export-transfer'),
                    style: _compactOutlinedStyle(p),
                    onPressed: busy ? null : _exportTransferCode,
                    child: const Text('复制到另一设备'),
                  ),
                OutlinedButton(
                  key: const ValueKey('btn-cloud-import-transfer'),
                  style: _compactOutlinedStyle(p),
                  onPressed: busy ? null : _importTransferCodeDialog,
                  child: const Text('粘贴设备配置'),
                ),
              ],
            ),
          ],
        ),
        const SizedBox(height: 8),
        Divider(height: 1, color: p.border),

        // 8. 自动同步与原书 PDF 同步开关
        SwitchListTile.adaptive(
          key: const ValueKey('switch-cloud-auto-sync'),
          contentPadding: EdgeInsets.zero,
          dense: true,
          title: Text(
            '资料、阅读进度与知识点变更后实时自动同步',
            style: TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w500,
              color: p.ink,
            ),
          ),
          subtitle: Text(
            '导入新书、翻页阅读、提炼章节知识点或编辑批注后自动增量同步到 ${mgr.displaySyncPath}',
            style: TextStyle(fontSize: 11.5, color: p.inkMuted),
          ),
          value: cfg.autoSyncEnabled,
          onChanged: (v) => mgr.updateSettings(autoSyncEnabled: v),
        ),
        SwitchListTile.adaptive(
          key: const ValueKey('switch-cloud-sync-pdf'),
          contentPadding: EdgeInsets.zero,
          dense: true,
          title: Text(
            '同步原书 PDF 文件（≤ 200 MB 自动上传）',
            style: TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w500,
              color: p.ink,
            ),
          ),
          subtitle: Text(
            '大于 200 MB 的本地大体积 PDF 自动跳过原件，仅毫秒级同步目录、要点、批注与页码进度',
            style: TextStyle(fontSize: 11.5, color: p.inkMuted),
          ),
          value: cfg.syncPdfFiles,
          onChanged: (v) => mgr.updateSettings(syncPdfFiles: v),
        ),
      ],
    );
  }

  Widget _buildPureCloudConfigForm(
    PureReadPalette p,
    CloudDriveCredentials creds,
    bool busy,
  ) {
    final ts = widget.controller.tsnet;
    final tsStatus = ts.status;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (Platform.isWindows) ...[
          FilledButton.icon(
            key: const ValueKey('btn-purecloud-auto-discover'),
            style: FilledButton.styleFrom(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
              textStyle: const TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w600,
              ),
            ),
            onPressed: busy || _saving ? null : _autoConnectLocalPureCloud,
            icon: const Icon(Icons.flash_on_rounded, size: 16),
            label: Text(
              _authorizing ? '正在探测本机 PureCloud…' : '一键连接本机 PureCloud',
            ),
          ),
          const SizedBox(height: 6),
          Text(
            '自动读取电脑端 PureCloud 联动配置，零输入直连 /gdrive/Pure Series/PureRead。',
            style: TextStyle(fontSize: 11.5, color: p.inkMuted),
          ),
          const SizedBox(height: 10),
        ],

        // 目标挂载盘快捷切换（Google 网盘 / 夸克网盘 / 阿里云盘）
        Wrap(
          spacing: 6,
          runSpacing: 6,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Text(
              '桥接存储盘：',
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w600,
                color: p.inkSecondary,
              ),
            ),
            for (final preset in kPureCloudMountPresets)
              ChoiceChip(
                key: ValueKey('chip-purecloud-mount-${preset.syncFolder}'),
                label: Text(
                  preset.label,
                  style: const TextStyle(fontSize: 11.5),
                ),
                visualDensity: VisualDensity.compact,
                selected: creds.normalizedPureCloudSyncFolder == preset.syncFolder,
                onSelected: busy
                    ? null
                    : (sel) async {
                        if (!sel) return;
                        await widget.controller.cloudSync.updateSettings(
                          rootFolderName: preset.syncFolder,
                        );
                        if (mounted) {
                          setState(() {
                            _statusMessage =
                                '已切换 PureCloud 桥接目录至 ${preset.syncFolder}';
                          });
                        }
                      },
              ),
          ],
        ),
        const SizedBox(height: 8),

        // 粘贴统一 cgbridge:// 连接码一键绑定（手机与跨端首选）
        Row(
          children: [
            Expanded(
              child: TextField(
                key: const ValueKey('input-purecloud-pairing-code'),
                controller: _pcPairingCodeCtrl,
                decoration: InputDecoration(
                  isDense: true,
                  labelText: 'PureCloud 统一配对连接码',
                  hintText: '粘贴 cgbridge://connect?... 一键绑定',
                  suffixIcon: IconButton(
                    tooltip: '粘贴剪贴板',
                    icon: const Icon(Icons.content_paste_rounded, size: 16),
                    onPressed: busy
                        ? null
                        : () async {
                            final data = await Clipboard.getData(
                              Clipboard.kTextPlain,
                            );
                            if (data?.text != null && mounted) {
                              setState(() {
                                _pcPairingCodeCtrl.text = data!.text!.trim();
                              });
                            }
                          },
                  ),
                ),
              ),
            ),
            const SizedBox(width: 8),
            FilledButton(
              key: const ValueKey('btn-purecloud-pair-connect'),
              style: _compactFilledStyle(),
              onPressed: busy || _saving ? null : _bindPureCloudByPairingCode,
              child: Text(_saving ? '绑定中…' : '一键绑定'),
            ),
          ],
        ),

        // 移动端或存在远程穿透地址时，展示内置 Tailscale 远程穿透状态卡片
        if (!Platform.isWindows || creds.tsEndpoint.isNotEmpty) ...[
          const SizedBox(height: 10),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            decoration: BoxDecoration(
              color: p.surface,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: p.border),
            ),
            child: Row(
              children: [
                Container(
                  width: 7,
                  height: 7,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: tsStatus.isOnline ? p.verifiedInk : p.inkMuted,
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    tsStatus.isOnline
                        ? '外网远程穿透已就绪（同一 Wi-Fi 秒走局域网，出门自动远程直连）'
                        : '同一 Wi-Fi 自动秒连；如需在移动网络下远程同步，可开启内置远程穿透',
                    style: TextStyle(
                      fontSize: 11.5,
                      color: p.inkSecondary,
                      height: 1.35,
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                if (tsStatus.authUrl.isNotEmpty && !tsStatus.isOnline)
                  TextButton(
                    style: TextButton.styleFrom(
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      minimumSize: const Size(0, 28),
                    ),
                    onPressed: () => launchUrl(
                      Uri.parse(tsStatus.authUrl),
                      mode: LaunchMode.externalApplication,
                    ),
                    child: const Text('去登录', style: TextStyle(fontSize: 12)),
                  )
                else if (!tsStatus.running && ts.isNativeAvailable)
                  OutlinedButton(
                    style: _compactOutlinedStyle(p),
                    onPressed: ts.isStarting ? null : () => ts.start(),
                    child: Text(ts.isStarting ? '启动中…' : '开启远程'),
                  ),
              ],
            ),
          ),
        ],

        Align(
          alignment: Alignment.centerLeft,
          child: TextButton(
            style: TextButton.styleFrom(
              padding: const EdgeInsets.symmetric(horizontal: 2),
              minimumSize: const Size(0, 30),
            ),
            onPressed: () =>
                setState(() => _showPureCloudManual = !_showPureCloudManual),
            child: Text(
              _showPureCloudManual ? '收起手动地址配置 ▲' : '手动填写服务地址与令牌 ▼',
              style: TextStyle(fontSize: 11.5, color: p.inkMuted),
            ),
          ),
        ),
        if (_showPureCloudManual) ...[
          TextField(
            key: const ValueKey('input-purecloud-endpoint'),
            controller: _pcEndpointCtrl,
            decoration: const InputDecoration(
              isDense: true,
              labelText: 'PureCloud 桥接地址',
              hintText: '如 http://127.0.0.1:5245 或 http://192.168.1.10:5245',
            ),
          ),
          const SizedBox(height: 8),
          TextField(
            key: const ValueKey('input-purecloud-token'),
            controller: _pcTokenCtrl,
            obscureText: true,
            decoration: InputDecoration(
              isDense: true,
              labelText: '安全令牌 (Bridge Token)',
              hintText: creds.bridgeToken.isNotEmpty
                  ? '已加密保存，留空保持不变'
                  : '输入 cgb_ 开头的桥接令牌',
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildGoogleConfigForm(
    PureReadPalette p,
    CloudDriveCredentials creds,
    bool busy,
  ) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        TextField(
          key: const ValueKey('input-gdrive-client-id'),
          controller: _gClientIdCtrl,
          decoration: const InputDecoration(
            isDense: true,
            labelText: 'Google OAuth Client ID',
            hintText: 'xxxx.apps.googleusercontent.com',
          ),
        ),
        const SizedBox(height: 8),
        TextField(
          key: const ValueKey('input-gdrive-client-secret'),
          controller: _gClientSecretCtrl,
          obscureText: true,
          decoration: InputDecoration(
            isDense: true,
            labelText: 'Client Secret（桌面客户端）',
            hintText: creds.clientSecret.isNotEmpty
                ? '已加密保存，留空保持不变'
                : '输入 Google OAuth Client Secret',
          ),
        ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          runSpacing: 6,
          children: [
            FilledButton.icon(
              key: const ValueKey('btn-gdrive-oauth-login'),
              style: _compactFilledStyle(),
              onPressed: busy ? null : _authorizeGoogleInBrowser,
              icon: const Icon(Icons.open_in_browser_rounded, size: 15),
              label: Text(_authorizing ? '等待授权…' : '浏览器一键登录授权'),
            ),
            if (_authorizing && _activeOAuthSession != null)
              OutlinedButton(
                style: _compactOutlinedStyle(p),
                onPressed: _showManualCallbackInputDialog,
                child: const Text('手动粘贴回调'),
              ),
            TextButton(
              style: TextButton.styleFrom(
                padding: const EdgeInsets.symmetric(horizontal: 6),
                minimumSize: const Size(0, 30),
              ),
              onPressed: () =>
                  setState(() => _showGoogleGuide = !_showGoogleGuide),
              child: Text(
                _showGoogleGuide ? '收起说明' : '如何获取凭证？',
                style: TextStyle(fontSize: 12, color: p.inkMuted),
              ),
            ),
          ],
        ),
        if (_showGoogleGuide) ...[
          const SizedBox(height: 6),
          Text(
            '1. 打开 Google Cloud Console，启用 Google Drive API；\n'
            '2. 在「凭据」创建 OAuth 2.0 客户端 ID（应用类型选「桌面应用」）；\n'
            '3. 将 Client ID 与 Client Secret 填入上方，点击「浏览器一键登录授权」；\n'
            '4. 电脑登录成功后，可点「复制到另一设备」直接粘贴到手机使用。',
            style: TextStyle(
              fontSize: 11.5,
              color: p.inkSecondary,
              height: 1.5,
            ),
          ),
        ],
        Align(
          alignment: Alignment.centerLeft,
          child: TextButton(
            style: TextButton.styleFrom(
              padding: const EdgeInsets.symmetric(horizontal: 2),
              minimumSize: const Size(0, 30),
            ),
            onPressed: () =>
                setState(() => _showGoogleAdvanced = !_showGoogleAdvanced),
            child: Text(
              _showGoogleAdvanced
                  ? '收起手动令牌项 ▲'
                  : '手动填写 Refresh / Access Token ▼',
              style: TextStyle(fontSize: 11.5, color: p.inkMuted),
            ),
          ),
        ),
        if (_showGoogleAdvanced) ...[
          TextField(
            key: const ValueKey('input-gdrive-refresh-token'),
            controller: _gRefreshTokenCtrl,
            obscureText: true,
            decoration: InputDecoration(
              isDense: true,
              labelText: 'Refresh Token（长期自动续期）',
              hintText: creds.refreshToken.isNotEmpty
                  ? '已加密保存，留空保持不变'
                  : '可选，授权后自动写入',
            ),
          ),
          const SizedBox(height: 8),
          TextField(
            key: const ValueKey('input-gdrive-access-token'),
            controller: _gAccessTokenCtrl,
            obscureText: true,
            decoration: InputDecoration(
              isDense: true,
              labelText: 'Access Token（临时直连）',
              hintText: creds.accessToken.isNotEmpty
                  ? '已加密保存，留空保持不变'
                  : '可选，直接粘贴 Bearer Access Token',
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildAliyunConfigForm(
    PureReadPalette p,
    CloudDriveCredentials creds,
    bool busy,
  ) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Text(
              '存放空间',
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: p.inkSecondary,
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: SpringSegmentedPill<AliyunDriveScope>(
                height: 30,
                items: const [
                  (
                    value: AliyunDriveScope.resource,
                    label: '资源库',
                    key: ValueKey('aliyun-scope-resource'),
                  ),
                  (
                    value: AliyunDriveScope.backup,
                    label: '备份盘',
                    key: ValueKey('aliyun-scope-backup'),
                  ),
                ],
                selected: _aliScope,
                onSelected: (v) => setState(() => _aliScope = v),
              ),
            ),
          ],
        ),
        const SizedBox(height: 8),
        TextField(
          key: const ValueKey('input-aliyun-client-id'),
          controller: _aliClientIdCtrl,
          decoration: const InputDecoration(
            isDense: true,
            labelText: '阿里云盘开放平台 Client ID',
            hintText: '在阿里云盘开放平台创建应用获取',
          ),
        ),
        const SizedBox(height: 8),
        TextField(
          key: const ValueKey('input-aliyun-client-secret'),
          controller: _aliClientSecretCtrl,
          obscureText: true,
          decoration: InputDecoration(
            isDense: true,
            labelText: 'Client Secret',
            hintText: creds.clientSecret.isNotEmpty
                ? '已加密保存，留空保持不变'
                : '输入阿里云盘应用 Client Secret',
          ),
        ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          runSpacing: 6,
          children: [
            FilledButton.icon(
              key: const ValueKey('btn-aliyun-qr-login'),
              style: _compactFilledStyle(),
              onPressed: busy ? null : _authorizeAliyunByQrCode,
              icon: const Icon(Icons.qr_code_2_rounded, size: 15),
              label: const Text('App 扫码授权'),
            ),
            OutlinedButton.icon(
              key: const ValueKey('btn-aliyun-oauth-login'),
              style: _compactOutlinedStyle(p),
              onPressed: busy ? null : _authorizeAliyunInBrowser,
              icon: const Icon(Icons.open_in_browser_rounded, size: 15),
              label: const Text('网页授权'),
            ),
            if (_authorizing && _activeOAuthSession != null)
              OutlinedButton(
                style: _compactOutlinedStyle(p),
                onPressed: _showManualCallbackInputDialog,
                child: const Text('手动粘贴回调'),
              ),
            TextButton(
              style: TextButton.styleFrom(
                padding: const EdgeInsets.symmetric(horizontal: 6),
                minimumSize: const Size(0, 30),
              ),
              onPressed: () =>
                  setState(() => _showAliyunGuide = !_showAliyunGuide),
              child: Text(
                _showAliyunGuide ? '收起说明' : '接入说明',
                style: TextStyle(fontSize: 12, color: p.inkMuted),
              ),
            ),
          ],
        ),
        if (_showAliyunGuide) ...[
          const SizedBox(height: 6),
          Text(
            '• 方式一：填入阿里云盘开放平台应用的 Client ID 与 Secret，点击「App 扫码授权」或「网页授权」即可；\n'
            '• 方式二：若已有阿里云盘开放平台 Refresh Token（或自建令牌刷新服务），展开下方填入即可直接同步。',
            style: TextStyle(
              fontSize: 11.5,
              color: p.inkSecondary,
              height: 1.5,
            ),
          ),
        ],
        Align(
          alignment: Alignment.centerLeft,
          child: TextButton(
            style: TextButton.styleFrom(
              padding: const EdgeInsets.symmetric(horizontal: 2),
              minimumSize: const Size(0, 30),
            ),
            onPressed: () =>
                setState(() => _showAliyunAdvanced = !_showAliyunAdvanced),
            child: Text(
              _showAliyunAdvanced
                  ? '收起手动令牌项 ▲'
                  : '手动填写 Refresh / Access Token 或刷新地址 ▼',
              style: TextStyle(fontSize: 11.5, color: p.inkMuted),
            ),
          ),
        ),
        if (_showAliyunAdvanced) ...[
          TextField(
            key: const ValueKey('input-aliyun-refresh-token'),
            controller: _aliRefreshTokenCtrl,
            obscureText: true,
            decoration: InputDecoration(
              isDense: true,
              labelText: 'Refresh Token',
              hintText: creds.refreshToken.isNotEmpty
                  ? '已加密保存，留空保持不变'
                  : '输入阿里云盘 OpenAPI Refresh Token',
            ),
          ),
          const SizedBox(height: 8),
          TextField(
            key: const ValueKey('input-aliyun-access-token'),
            controller: _aliAccessTokenCtrl,
            obscureText: true,
            decoration: InputDecoration(
              isDense: true,
              labelText: 'Access Token（临时直连）',
              hintText: creds.accessToken.isNotEmpty
                  ? '已加密保存，留空保持不变'
                  : '可选，直接填入 Bearer Access Token',
            ),
          ),
          const SizedBox(height: 8),
          TextField(
            key: const ValueKey('input-aliyun-oauth-url'),
            controller: _aliOAuthTokenUrlCtrl,
            decoration: const InputDecoration(
              isDense: true,
              labelText: '自定义 OAuth 令牌刷新地址（可选）',
              hintText: '留空默认官方 openapi.alipan.com/oauth/access_token',
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildQuarkConfigForm(
    PureReadPalette p,
    CloudDriveCredentials creds,
    bool busy,
  ) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Wrap(
          spacing: 8,
          runSpacing: 6,
          children: [
            FilledButton.icon(
              key: const ValueKey('btn-quark-qr-login'),
              style: _compactFilledStyle(),
              onPressed: busy ? null : _authorizeQuarkByQrCode,
              icon: const Icon(Icons.qr_code_2_rounded, size: 15),
              label: const Text('夸克 App 扫码登录'),
            ),
            OutlinedButton.icon(
              key: const ValueKey('btn-open-quark-web'),
              style: _compactOutlinedStyle(p),
              onPressed: () => launchUrl(
                Uri.parse('https://pan.quark.cn/'),
                mode: LaunchMode.externalApplication,
              ),
              icon: const Icon(Icons.open_in_new_rounded, size: 14),
              label: const Text('打开夸克网盘网页版'),
            ),
            TextButton(
              style: TextButton.styleFrom(
                padding: const EdgeInsets.symmetric(horizontal: 6),
                minimumSize: const Size(0, 30),
              ),
              onPressed: () =>
                  setState(() => _showQuarkGuide = !_showQuarkGuide),
              child: Text(
                _showQuarkGuide ? '收起获取步骤' : '手动获取 Cookie 说明',
                style: TextStyle(fontSize: 12, color: p.inkMuted),
              ),
            ),
          ],
        ),
        const SizedBox(height: 8),
        TextField(
          key: const ValueKey('input-quark-cookie'),
          controller: _quarkCookieCtrl,
          obscureText: true,
          decoration: InputDecoration(
            isDense: true,
            labelText: '夸克网盘 Cookie（扫码自动提取，也可手动粘贴）',
            hintText: creds.cookie.isNotEmpty
                ? '已加密保存（支持自动续期），留空保持不变'
                : '点击上方扫码登录，或粘贴 pan.quark.cn 请求头中的完整 Cookie',
          ),
        ),
        if (_showQuarkGuide) ...[
          const SizedBox(height: 6),
          Text(
            '• 推荐：点击「夸克 App 扫码登录」，使用手机夸克扫描二维码即可自动提取凭证并建立 Pure Series/PureRead 目录；\n'
            '• 备选：电脑浏览器打开 pan.quark.cn 登录后，按 F12 切到「网络 (Network)」，复制 drive-pc.quark.cn 请求头中的 Cookie 粘贴保存；\n'
            '• 电脑配置完成后，点「复制到另一设备」即可一键粘贴给手机同步。',
            style: TextStyle(
              fontSize: 11.5,
              color: p.inkSecondary,
              height: 1.5,
            ),
          ),
        ],
      ],
    );
  }
}

/// 夸克网盘手机 App 扫码登录弹窗（本地高清矢量渲染二维码，每 2 秒轮询确认并自动换取 Cookie）。
class _QuarkQrDialog extends StatefulWidget {
  const _QuarkQrDialog({required this.initialSession});

  final QuarkQrLoginSession initialSession;

  @override
  State<_QuarkQrDialog> createState() => _QuarkQrDialogState();
}

class _QuarkQrDialogState extends State<_QuarkQrDialog> {
  late QuarkQrLoginSession _session;
  Timer? _pollTimer;
  String _statusLabel = '请打开手机「夸克 App」扫描下方二维码确认登录';
  bool _expired = false;
  bool _refreshing = false;
  bool _polling = false;

  @override
  void initState() {
    super.initState();
    _session = widget.initialSession;
    _startPolling();
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    super.dispose();
  }

  void _startPolling() {
    _pollTimer?.cancel();
    _pollTimer = Timer.periodic(const Duration(seconds: 2), (_) => _poll());
  }

  Future<void> _poll() async {
    if (_polling || _expired || _refreshing) return;
    _polling = true;
    try {
      final res = await QuarkDriveClient.pollQrCodeStatus(
        token: _session.token,
      );
      if (!mounted) return;
      if (res.status == 'confirmed' && res.cookie.isNotEmpty) {
        _pollTimer?.cancel();
        Navigator.of(context).pop(res);
      } else if (res.status == 'expired') {
        _pollTimer?.cancel();
        setState(() {
          _expired = true;
          _statusLabel = res.message.isNotEmpty
              ? res.message
              : '二维码已过期，请点击下方「刷新二维码」。';
        });
      }
    } catch (_) {
      // 网络瞬时抖动静默忽略，等待下一轮轮询
    } finally {
      _polling = false;
    }
  }

  Future<void> _refreshQr() async {
    if (_refreshing) return;
    setState(() {
      _refreshing = true;
      _statusLabel = '正在重新生成二维码…';
    });
    try {
      final next = await QuarkDriveClient.createQrCodeLogin();
      if (!mounted) return;
      setState(() {
        _session = next;
        _expired = false;
        _refreshing = false;
        _statusLabel = '请打开手机「夸克 App」扫描下方二维码确认登录';
      });
      _startPolling();
    } catch (err) {
      if (!mounted) return;
      setState(() {
        _refreshing = false;
        _expired = true;
        _statusLabel = '刷新失败：${CloudHttpUtils.sanitizeError(err)}';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = PureReadPalette.of(context);
    final qrCode = QrCode(
      payload: QrPayload.fromString(_session.qrUrl),
      errorCorrectLevel: QrErrorCorrectLevel.low,
    );
    final qrImage = QrImage(qrCode);

    return AlertDialog(
      title: const Text('夸克网盘 App 扫码登录', style: TextStyle(fontSize: 16)),
      content: SizedBox(
        width: 280,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 196,
              height: 196,
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: p.border),
              ),
              child: CustomPaint(
                size: const Size.square(172),
                painter: _QrMatrixPainter(qrImage),
              ),
            ),
            const SizedBox(height: 12),
            Text(
              _statusLabel,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 12.5,
                color: _expired ? p.dangerInk : p.inkSecondary,
                height: 1.4,
              ),
            ),
          ],
        ),
      ),
      actions: [
        if (_expired)
          TextButton(
            onPressed: _refreshing ? null : _refreshQr,
            child: const Text('刷新二维码'),
          ),
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
      ],
    );
  }
}

class _QrMatrixPainter extends CustomPainter {
  const _QrMatrixPainter(this.qrImage);

  final QrImage qrImage;

  @override
  void paint(Canvas canvas, Size size) {
    final count = qrImage.moduleCount;
    if (count <= 0) return;
    final cell = size.width / count;
    final darkPaint = Paint()
      ..color = const Color(0xFF09090B)
      ..style = PaintingStyle.fill
      ..isAntiAlias = false;

    for (var y = 0; y < count; y++) {
      for (var x = 0; x < count; x++) {
        if (qrImage.isDark(y, x)) {
          canvas.drawRect(
            Rect.fromLTWH(x * cell, y * cell, cell + 0.35, cell + 0.35),
            darkPaint,
          );
        }
      }
    }
  }

  @override
  bool shouldRepaint(covariant _QrMatrixPainter oldDelegate) =>
      oldDelegate.qrImage != qrImage;
}

/// 阿里云盘 App 扫码授权弹窗（自动每 2 秒轮询扫码确认状态）。
class _AliyunQrDialog extends StatefulWidget {
  const _AliyunQrDialog({required this.session});

  final AliyunQrLoginSession session;

  @override
  State<_AliyunQrDialog> createState() => _AliyunQrDialogState();
}

class _AliyunQrDialogState extends State<_AliyunQrDialog> {
  Timer? _pollTimer;
  String _statusLabel = '请使用手机「阿里云盘 App」扫描下方二维码完成授权';
  bool _expired = false;

  @override
  void initState() {
    super.initState();
    _pollTimer = Timer.periodic(const Duration(seconds: 2), (_) => _poll());
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    super.dispose();
  }

  Future<void> _poll() async {
    try {
      final res = await AliyunDriveClient.pollQrCodeStatus(
        sid: widget.session.sid,
      );
      if (!mounted) return;
      if (res.status == 'ScanSuccess') {
        setState(() => _statusLabel = '已扫码，请在阿里云盘 App 点击确认授权…');
      } else if (res.status == 'LoginSuccess' && res.authCode.isNotEmpty) {
        _pollTimer?.cancel();
        Navigator.of(context).pop(res.authCode);
      } else if (res.status == 'QRCodeExpired') {
        _pollTimer?.cancel();
        setState(() {
          _expired = true;
          _statusLabel = '二维码已过期，请关闭后重新点击获取。';
        });
      }
    } catch (_) {}
  }

  @override
  Widget build(BuildContext context) {
    final p = PureReadPalette.of(context);
    return AlertDialog(
      title: const Text('阿里云盘 App 扫码登录', style: TextStyle(fontSize: 16)),
      content: SizedBox(
        width: 280,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 196,
              height: 196,
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: p.border),
              ),
              child: Image.network(
                widget.session.qrCodeUrl,
                fit: BoxFit.contain,
                errorBuilder: (_, _, _) => Center(
                  child: Text(
                    '二维码加载失败，请检查网络或改用网页授权',
                    textAlign: TextAlign.center,
                    style: TextStyle(fontSize: 12, color: p.dangerInk),
                  ),
                ),
              ),
            ),
            const SizedBox(height: 12),
            Text(
              _statusLabel,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 12.5,
                color: _expired ? p.dangerInk : p.inkSecondary,
                height: 1.4,
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
      ],
    );
  }
}

class _ManualCallbackInputDialog extends StatefulWidget {
  const _ManualCallbackInputDialog();

  @override
  State<_ManualCallbackInputDialog> createState() =>
      _ManualCallbackInputDialogState();
}

class _ManualCallbackInputDialogState
    extends State<_ManualCallbackInputDialog> {
  final TextEditingController _ctrl = TextEditingController();

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('手动粘贴授权回调', style: TextStyle(fontSize: 16)),
      content: TextField(
        controller: _ctrl,
        autofocus: true,
        decoration: const InputDecoration(
          labelText: '回调地址或授权码 (code)',
          hintText: '粘贴浏览器地址栏完整链接或 code 参数',
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop(_ctrl.text.trim()),
          child: const Text('确认'),
        ),
      ],
    );
  }
}
