import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'tsnet_ffi.dart';
import 'tsnet_models.dart';

/// App-level controller for the embedded userspace Tailscale (`tsnet`) engine.
///
/// Key guarantees:
/// - Zero Android `VpnService` usage (coexists cleanly with any active proxy VPN).
/// - Persistent state stored strictly inside `supportDir/tsnet_state`.
/// - Exposes local loopback HTTP tunnel (`127.0.0.1:<port>`) for standard Dart
///   `HttpClient` Range requests (`206 Partial Content`) over the tailnet.
/// - Graceful LAN / direct HTTP fallback whenever a direct host URL is used or
///   native tsnet is not active.
class TsnetService extends ChangeNotifier {
  TsnetService({
    TsnetBridgeBackend? backend,
    this.stateDirProvider,
    this.defaultHostnamePrefix = 'PureRead',
  }) : _backend = backend ?? NativeTsnetBridge() {
    _status = _backend.getNodeStatus();
  }

  static final TsnetService instance = TsnetService();

  final TsnetBridgeBackend _backend;
  final Future<Directory> Function()? stateDirProvider;
  final String defaultHostnamePrefix;

  TsnetNodeStatus _status = const TsnetNodeStatus();
  Timer? _pollTimer;
  bool _starting = false;
  final Map<String, TsnetLocalProxyHandle> _activeProxies = {};

  TsnetNodeStatus get status => _status;
  bool get isNativeAvailable => _backend.isNativeAvailable;
  bool get isStarting => _starting;
  bool get isOnline => _status.isOnline;

  Future<Directory> _resolveStateDir() async {
    if (stateDirProvider != null) {
      final dir = await stateDirProvider!();
      await dir.create(recursive: true);
      return dir;
    }
    final support = await getApplicationSupportDirectory();
    final dir = Directory(p.join(support.path, 'tsnet_state'));
    await dir.create(recursive: true);
    return dir;
  }

  String _defaultHostname() {
    final platformTag = Platform.isWindows
        ? 'Desktop'
        : (Platform.isAndroid ? 'Android' : Platform.operatingSystem);
    return '$defaultHostnamePrefix-$platformTag';
  }

  /// Starts the embedded userspace Tailscale node.
  /// Pass an optional Tailscale `authKey` for headless zero-click login, or
  /// leave empty to obtain an interactive `status.authUrl` once (persisted on disk).
  Future<TsnetNodeStatus> start({
    String? hostname,
    String authKey = '',
  }) async {
    if (_starting) return _status;
    _starting = true;
    notifyListeners();
    try {
      final dir = await _resolveStateDir();
      final name = (hostname != null && hostname.trim().isNotEmpty)
          ? hostname.trim()
          : _defaultHostname();
      final res = _backend.startNode(
        stateDir: dir.path,
        hostname: name,
        authKey: authKey.trim(),
      );
      if (res['ok'] != true) {
        _status = TsnetNodeStatus(
          nativeAvailable: _backend.isNativeAvailable,
          running: false,
          backendState: 'Error',
          hostname: name,
          stateDir: dir.path,
          error: '${res['error'] ?? '启动内嵌 Tailscale 节点失败'}',
        );
        notifyListeners();
        return _status;
      }
      refreshStatus();
      _ensurePolling();
      return _status;
    } finally {
      _starting = false;
      notifyListeners();
    }
  }

  /// Stops the embedded userspace Tailscale node and closes all tunnels.
  Future<void> stop() async {
    _stopPolling();
    _activeProxies.clear();
    _backend.stopNode();
    _status = _backend.getNodeStatus();
    notifyListeners();
  }

  TsnetNodeStatus refreshStatus() {
    _status = _backend.getNodeStatus();
    notifyListeners();
    return _status;
  }

  /// Desktop host helper: exposes a local HTTP server (`127.0.0.1:<localPort>`)
  /// inside the Tailscale userspace network on `tsPort`.
  bool exposeLocalHttpServer({
    required int tsPort,
    required int localHttpPort,
  }) {
    final res = _backend.startForwardServer(
      tsPort: tsPort,
      localTargetAddr: '127.0.0.1:$localHttpPort',
    );
    refreshStatus();
    return res['ok'] == true;
  }

  void stopExposedServer(int tsPort) {
    _backend.stopForwardServer(tsPort);
    refreshStatus();
  }

  /// Mobile / client helper: opens a local loopback tunnel (`http://127.0.0.1:<port>`)
  /// backed by `tsnet.Server.Dial(remoteTailscaleIp:remotePort)`.
  /// Standard Dart `HttpClient` requests (including HTTP Range 206) flow
  /// directly through userspace WireGuard without touching Android VpnService.
  TsnetLocalProxyHandle? openTunnelToPeer({
    required String tailscaleIp,
    required int remotePort,
  }) {
    final ip = tailscaleIp.trim();
    if (ip.isEmpty || remotePort <= 0) return null;
    final addr = ip.contains(':') ? '[$ip]:$remotePort' : '$ip:$remotePort';
    final cached = _activeProxies[addr];
    if (cached != null) return cached;

    final res = _backend.startLocalProxy(addr);
    if (res['ok'] != true) return null;
    final port = (res['localPort'] as num?)?.toInt() ?? 0;
    final url = '${res['localUrl'] ?? ''}'.trim();
    if (port <= 0 || url.isEmpty) return null;

    final handle = TsnetLocalProxyHandle(
      localPort: port,
      localUrl: url,
      remoteAddr: addr,
    );
    _activeProxies[addr] = handle;
    refreshStatus();
    return handle;
  }

  /// Resolves a target URL for a remote peer or direct LAN endpoint:
  /// - If `rawEndpoint` points to a Tailscale `100.64.0.0/10` IP or `*.ts.net`
  ///   and native `tsnet` is online, automatically routes it through an
  ///   in-process userspace loopback proxy (bypassing Android VPN conflict).
  /// - Otherwise returns `rawEndpoint` directly (LAN / direct HTTP fallback).
  String resolveEndpointUrl(String rawEndpoint) {
    final trimmed = rawEndpoint.trim().replaceAll(RegExp(r'/+$'), '');
    if (trimmed.isEmpty) return '';
    final uri = Uri.tryParse(trimmed);
    if (uri == null || uri.host.isEmpty) return trimmed;

    if (isTailscaleHost(uri.host) && isOnline) {
      final port = uri.hasPort
          ? uri.port
          : (uri.scheme == 'https' ? 443 : 80);
      final tunnel = openTunnelToPeer(tailscaleIp: uri.host, remotePort: port);
      if (tunnel != null) {
        final suffix = uri.path.isEmpty || uri.path == '/' ? '' : uri.path;
        return '${tunnel.localUrl}$suffix';
      }
    }
    return trimmed;
  }

  static bool isTailscaleHost(String host) {
    final lower = host.trim().toLowerCase();
    if (lower.endsWith('.ts.net')) return true;
    final parts = lower.split('.');
    if (parts.length == 4) {
      final a = int.tryParse(parts[0]);
      final b = int.tryParse(parts[1]);
      if (a == 100 && b != null && b >= 64 && b <= 127) {
        return true;
      }
    }
    return false;
  }

  TsnetDialProbe probePeer({
    required String tailscaleIp,
    required int remotePort,
    int timeoutMs = 4500,
  }) {
    final ip = tailscaleIp.trim();
    final addr = ip.contains(':') ? '[$ip]:$remotePort' : '$ip:$remotePort';
    return _backend.dialCheck(addr, timeoutMs: timeoutMs);
  }

  void _ensurePolling() {
    _pollTimer ??= Timer.periodic(const Duration(seconds: 3), (_) {
      final snap = refreshStatus();
      if (!snap.running) {
        _stopPolling();
      }
    });
  }

  void _stopPolling() {
    _pollTimer?.cancel();
    _pollTimer = null;
  }

  @override
  void dispose() {
    _stopPolling();
    super.dispose();
  }
}
