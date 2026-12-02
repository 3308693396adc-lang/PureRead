import 'package:flutter/foundation.dart';

/// Peer node discovered inside the same Tailscale tailnet via embedded userspace
/// `tsnet` (no Android VpnService slot consumed).
@immutable
class TsnetPeer {
  const TsnetPeer({
    required this.id,
    required this.hostname,
    required this.dnsName,
    required this.tailscaleIps,
    required this.online,
    required this.os,
    required this.isPureRead,
    required this.isRecording,
  });

  final String id;
  final String hostname;
  final String dnsName;
  final List<String> tailscaleIps;
  final bool online;
  final String os;
  final bool isPureRead;
  final bool isRecording;

  String get primaryIp => tailscaleIps.isNotEmpty ? tailscaleIps.first : '';

  factory TsnetPeer.fromJson(Map<String, dynamic> json) {
    final ipsRaw = json['tailscaleIps'];
    final ips = <String>[
      if (ipsRaw is List)
        for (final item in ipsRaw)
          if (item is String && item.trim().isNotEmpty) item.trim(),
    ];
    final host = '${json['hostname'] ?? ''}'.trim();
    final lower = host.toLowerCase();
    return TsnetPeer(
      id: '${json['id'] ?? ''}',
      hostname: host,
      dnsName: '${json['dnsName'] ?? ''}'.trim(),
      tailscaleIps: List.unmodifiable(ips),
      online: json['online'] == true,
      os: '${json['os'] ?? ''}'.trim(),
      isPureRead: json['isPureRead'] == true || lower.contains('pureread'),
      isRecording: json['isRecording'] == true || lower.contains('recording'),
    );
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    'hostname': hostname,
    'dnsName': dnsName,
    'tailscaleIps': tailscaleIps,
    'online': online,
    'os': os,
    'isPureRead': isPureRead,
    'isRecording': isRecording,
  };
}

/// Snapshot of the embedded userspace Tailscale (`tsnet`) node.
@immutable
class TsnetNodeStatus {
  const TsnetNodeStatus({
    this.nativeAvailable = false,
    this.running = false,
    this.backendState = 'Stopped',
    this.authUrl = '',
    this.hostname = '',
    this.stateDir = '',
    this.tailscaleIps = const [],
    this.selfDnsName = '',
    this.peers = const [],
    this.activeForwards = const [],
    this.activeProxies = const [],
    this.recentLogs = const [],
    this.error = '',
    this.bridgeVersion = '',
    this.userspaceNoVpn = true,
  });

  final bool nativeAvailable;
  final bool running;
  final String backendState;
  final String authUrl;
  final String hostname;
  final String stateDir;
  final List<String> tailscaleIps;
  final String selfDnsName;
  final List<TsnetPeer> peers;
  final List<int> activeForwards;
  final List<int> activeProxies;
  final List<String> recentLogs;
  final String error;
  final String bridgeVersion;
  final bool userspaceNoVpn;

  bool get isOnline => running && backendState == 'Running' && tailscaleIps.isNotEmpty;
  bool get needsLogin => running && (backendState == 'NeedsLogin' || authUrl.isNotEmpty);
  String get primaryIp => tailscaleIps.isNotEmpty ? tailscaleIps.first : '';

  List<TsnetPeer> get onlinePureReadPeers => [
    for (final p in peers)
      if (p.online && p.isPureRead && p.primaryIp.isNotEmpty) p,
  ];

  List<TsnetPeer> get onlineRecordingPeers => [
    for (final p in peers)
      if (p.online && p.isRecording && p.primaryIp.isNotEmpty) p,
  ];

  factory TsnetNodeStatus.fromJson(
    Map<String, dynamic> json, {
    bool nativeAvailable = true,
  }) {
    final ips = <String>[
      if (json['tailscaleIps'] is List)
        for (final item in json['tailscaleIps'] as List)
          if (item is String && item.trim().isNotEmpty) item.trim(),
    ];
    final peers = <TsnetPeer>[
      if (json['peers'] is List)
        for (final item in json['peers'] as List)
          if (item is Map)
            TsnetPeer.fromJson(Map<String, dynamic>.from(item)),
    ];
    final forwards = <int>[
      if (json['activeForwards'] is List)
        for (final p in json['activeForwards'] as List)
          if (p is num) p.toInt(),
    ];
    final proxies = <int>[
      if (json['activeProxies'] is List)
        for (final p in json['activeProxies'] as List)
          if (p is num) p.toInt(),
    ];
    final logs = <String>[
      if (json['recentLogs'] is List)
        for (final l in json['recentLogs'] as List)
          if (l is String && l.isNotEmpty) l,
    ];
    return TsnetNodeStatus(
      nativeAvailable: nativeAvailable,
      running: json['running'] == true,
      backendState: '${json['backendState'] ?? 'Stopped'}',
      authUrl: '${json['authUrl'] ?? ''}'.trim(),
      hostname: '${json['hostname'] ?? ''}'.trim(),
      stateDir: '${json['stateDir'] ?? ''}'.trim(),
      tailscaleIps: List.unmodifiable(ips),
      selfDnsName: '${json['selfDnsName'] ?? ''}'.trim(),
      peers: List.unmodifiable(peers),
      activeForwards: List.unmodifiable(forwards),
      activeProxies: List.unmodifiable(proxies),
      recentLogs: List.unmodifiable(logs),
      error: '${json['error'] ?? ''}'.trim(),
      bridgeVersion: '${json['bridgeVersion'] ?? ''}'.trim(),
      userspaceNoVpn: json['userspaceNoVpn'] != false,
    );
  }
}

@immutable
class TsnetLocalProxyHandle {
  const TsnetLocalProxyHandle({
    required this.localPort,
    required this.localUrl,
    required this.remoteAddr,
  });

  final int localPort;
  final String localUrl;
  final String remoteAddr;
}

@immutable
class TsnetDialProbe {
  const TsnetDialProbe({
    required this.reachable,
    required this.rttMs,
    this.error = '',
  });

  final bool reachable;
  final int rttMs;
  final String error;
}
