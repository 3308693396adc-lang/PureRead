import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:path/path.dart' as p;

import 'tsnet_models.dart';

typedef _GetVersionNative = Pointer<Utf8> Function();
typedef _StartNodeNative = Pointer<Utf8> Function(
  Pointer<Utf8> stateDir,
  Pointer<Utf8> hostname,
  Pointer<Utf8> authKey,
);
typedef _StopNodeNative = Pointer<Utf8> Function();
typedef _GetStatusNative = Pointer<Utf8> Function();
typedef _StartForwardNative = Pointer<Utf8> Function(
  Int32 tsPort,
  Pointer<Utf8> localTargetAddr,
);
typedef _StopForwardNative = Pointer<Utf8> Function(Int32 tsPort);
typedef _StartProxyNative = Pointer<Utf8> Function(Pointer<Utf8> remoteAddr);
typedef _StopProxyNative = Pointer<Utf8> Function(Int32 localPort);
typedef _DialCheckNative = Pointer<Utf8> Function(
  Pointer<Utf8> remoteAddr,
  Int32 timeoutMs,
);
typedef _FreeStringNative = Void Function(Pointer<Utf8> ptr);

typedef _StartForwardDart = Pointer<Utf8> Function(
  int tsPort,
  Pointer<Utf8> localTargetAddr,
);
typedef _StopForwardDart = Pointer<Utf8> Function(int tsPort);
typedef _StopProxyDart = Pointer<Utf8> Function(int localPort);
typedef _DialCheckDart = Pointer<Utf8> Function(
  Pointer<Utf8> remoteAddr,
  int timeoutMs,
);
typedef _FreeStringDart = void Function(Pointer<Utf8> ptr);

/// Abstract transport bridge so unit tests can inject a deterministic mock
/// without loading native dynamic libraries.
abstract class TsnetBridgeBackend {
  bool get isNativeAvailable;
  String get loadError;

  Map<String, dynamic> getVersion();
  Map<String, dynamic> startNode({
    required String stateDir,
    required String hostname,
    String authKey = '',
  });
  Map<String, dynamic> stopNode();
  TsnetNodeStatus getNodeStatus();
  Map<String, dynamic> startForwardServer({
    required int tsPort,
    required String localTargetAddr,
  });
  Map<String, dynamic> stopForwardServer(int tsPort);
  Map<String, dynamic> startLocalProxy(String remoteTailscaleAddr);
  Map<String, dynamic> stopLocalProxy(int localPort);
  TsnetDialProbe dialCheck(String remoteTailscaleAddr, {int timeoutMs = 5000});
}

/// FFI binding to the Go `tailscale.com/tsnet` userspace shared library:
/// - Windows x64: `tsnet_bridge.dll` (bundled alongside executable)
/// - Android arm64-v8a: `libtsnet_bridge.so` (bundled in `jniLibs/arm64-v8a`)
///
/// Strictly userspace Netstack — zero Android `VpnService` usage so it runs
/// concurrently alongside any system proxy VPN on mobile.
class NativeTsnetBridge implements TsnetBridgeBackend {
  NativeTsnetBridge({String? explicitLibraryPath}) {
    _tryLoad(explicitLibraryPath: explicitLibraryPath);
  }

  DynamicLibrary? _lib;
  String _loadError = '';

  _GetVersionNative? _getVersion;
  _StartNodeNative? _startNode;
  _StopNodeNative? _stopNode;
  _GetStatusNative? _getStatus;
  _StartForwardDart? _startForward;
  _StopForwardDart? _stopForward;
  _StartProxyNative? _startProxy;
  _StopProxyDart? _stopProxy;
  _DialCheckDart? _dialCheck;
  _FreeStringDart? _freeString;

  @override
  bool get isNativeAvailable => _lib != null;

  @override
  String get loadError => _loadError;

  void _tryLoad({String? explicitLibraryPath}) {
    final candidates = <String>[
      if (explicitLibraryPath != null && explicitLibraryPath.trim().isNotEmpty)
        explicitLibraryPath.trim(),
      if (Platform.isWindows) ...[
        p.join(p.dirname(Platform.resolvedExecutable), 'tsnet_bridge.dll'),
        p.join(Directory.current.path, 'tsnet_bridge.dll'),
        p.join(
          Directory.current.path,
          'native',
          'tsnet_bridge',
          'prebuilt',
          'windows-x64',
          'tsnet_bridge.dll',
        ),
        p.join(
          Directory.current.path,
          '..',
          'native',
          'tsnet_bridge',
          'prebuilt',
          'windows-x64',
          'tsnet_bridge.dll',
        ),
        'tsnet_bridge.dll',
      ] else if (Platform.isAndroid) ...[
        'libtsnet_bridge.so',
      ] else if (Platform.isLinux) ...[
        p.join(p.dirname(Platform.resolvedExecutable), 'lib', 'libtsnet_bridge.so'),
        'libtsnet_bridge.so',
      ] else if (Platform.isMacOS) ...[
        'libtsnet_bridge.dylib',
      ],
    ];

    Object? lastErr;
    for (final candidate in candidates) {
      try {
        final lib = DynamicLibrary.open(candidate);
        _getVersion = lib
            .lookup<NativeFunction<_GetVersionNative>>('TsnetGetVersion')
            .asFunction();
        _startNode = lib
            .lookup<NativeFunction<_StartNodeNative>>('TsnetStartNode')
            .asFunction();
        _stopNode = lib
            .lookup<NativeFunction<_StopNodeNative>>('TsnetStopNode')
            .asFunction();
        _getStatus = lib
            .lookup<NativeFunction<_GetStatusNative>>('TsnetGetNodeStatus')
            .asFunction();
        _startForward = lib
            .lookup<NativeFunction<_StartForwardNative>>(
              'TsnetStartForwardServer',
            )
            .asFunction();
        _stopForward = lib
            .lookup<NativeFunction<_StopForwardNative>>(
              'TsnetStopForwardServer',
            )
            .asFunction();
        _startProxy = lib
            .lookup<NativeFunction<_StartProxyNative>>('TsnetStartLocalProxy')
            .asFunction();
        _stopProxy = lib
            .lookup<NativeFunction<_StopProxyNative>>('TsnetStopLocalProxy')
            .asFunction();
        _dialCheck = lib
            .lookup<NativeFunction<_DialCheckNative>>('TsnetDialCheck')
            .asFunction();
        _freeString = lib
            .lookup<NativeFunction<_FreeStringNative>>('TsnetFreeString')
            .asFunction();
        _lib = lib;
        _loadError = '';
        return;
      } catch (err) {
        lastErr = err;
      }
    }
    _loadError =
        '内嵌 Tailscale (tsnet) 原生库未加载，已自动保持局域网/直连降级通道可用 ($lastErr)';
  }

  Map<String, dynamic> _consumeJson(Pointer<Utf8> ptr) {
    if (ptr == nullptr) {
      return {'ok': false, 'error': 'null pointer returned by tsnet_bridge'};
    }
    try {
      final raw = ptr.toDartString();
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic>) return decoded;
      if (decoded is Map) return Map<String, dynamic>.from(decoded);
      return {'ok': false, 'error': 'unexpected non-object json'};
    } catch (e) {
      return {'ok': false, 'error': 'invalid json from tsnet_bridge: $e'};
    } finally {
      _freeString?.call(ptr);
    }
  }

  @override
  Map<String, dynamic> getVersion() {
    if (!isNativeAvailable) {
      return {'ok': false, 'error': _loadError};
    }
    return _consumeJson(_getVersion!());
  }

  @override
  Map<String, dynamic> startNode({
    required String stateDir,
    required String hostname,
    String authKey = '',
  }) {
    if (!isNativeAvailable) {
      return {'ok': false, 'error': _loadError};
    }
    final pDir = stateDir.toNativeUtf8();
    final pHost = hostname.toNativeUtf8();
    final pKey = authKey.toNativeUtf8();
    try {
      return _consumeJson(_startNode!(pDir, pHost, pKey));
    } finally {
      calloc.free(pDir);
      calloc.free(pHost);
      calloc.free(pKey);
    }
  }

  @override
  Map<String, dynamic> stopNode() {
    if (!isNativeAvailable) return {'ok': true, 'stopped': false};
    return _consumeJson(_stopNode!());
  }

  @override
  TsnetNodeStatus getNodeStatus() {
    if (!isNativeAvailable) {
      return TsnetNodeStatus(
        nativeAvailable: false,
        running: false,
        backendState: 'Unavailable',
        error: _loadError,
      );
    }
    final map = _consumeJson(_getStatus!());
    return TsnetNodeStatus.fromJson(map, nativeAvailable: true);
  }

  @override
  Map<String, dynamic> startForwardServer({
    required int tsPort,
    required String localTargetAddr,
  }) {
    if (!isNativeAvailable) {
      return {'ok': false, 'error': _loadError};
    }
    final pTarget = localTargetAddr.toNativeUtf8();
    try {
      return _consumeJson(_startForward!(tsPort, pTarget));
    } finally {
      calloc.free(pTarget);
    }
  }

  @override
  Map<String, dynamic> stopForwardServer(int tsPort) {
    if (!isNativeAvailable) return {'ok': true, 'stopped': false};
    return _consumeJson(_stopForward!(tsPort));
  }

  @override
  Map<String, dynamic> startLocalProxy(String remoteTailscaleAddr) {
    if (!isNativeAvailable) {
      return {'ok': false, 'error': _loadError};
    }
    final pRemote = remoteTailscaleAddr.toNativeUtf8();
    try {
      return _consumeJson(_startProxy!(pRemote));
    } finally {
      calloc.free(pRemote);
    }
  }

  @override
  Map<String, dynamic> stopLocalProxy(int localPort) {
    if (!isNativeAvailable) return {'ok': true, 'stopped': false};
    return _consumeJson(_stopProxy!(localPort));
  }

  @override
  TsnetDialProbe dialCheck(
    String remoteTailscaleAddr, {
    int timeoutMs = 5000,
  }) {
    if (!isNativeAvailable) {
      return TsnetDialProbe(
        reachable: false,
        rttMs: 0,
        error: _loadError,
      );
    }
    final pRemote = remoteTailscaleAddr.toNativeUtf8();
    try {
      final map = _consumeJson(_dialCheck!(pRemote, timeoutMs));
      return TsnetDialProbe(
        reachable: map['reachable'] == true,
        rttMs: (map['rttMs'] as num?)?.toInt() ?? 0,
        error: '${map['error'] ?? ''}',
      );
    } finally {
      calloc.free(pRemote);
    }
  }
}
