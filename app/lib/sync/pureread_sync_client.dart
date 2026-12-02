import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../data/models.dart';
import '../data/pureread_db.dart';
import 'pureread_sync_server.dart';
import 'tsnet_models.dart';
import 'tsnet_service.dart';

@immutable
class RemoteBookSummary {
  const RemoteBookSummary({
    required this.id,
    required this.title,
    required this.categoryName,
    required this.discipline,
    required this.totalPages,
    required this.substantivePages,
    required this.skippedPages,
    required this.pdfBytes,
    required this.pdfSha256,
  });

  final String id;
  final String title;
  final String categoryName;
  final String discipline;
  final int totalPages;
  final int substantivePages;
  final int skippedPages;
  final int pdfBytes;
  final String pdfSha256;

  factory RemoteBookSummary.fromJson(Map<String, dynamic> m) => RemoteBookSummary(
    id: '${m['id'] ?? ''}',
    title: '${m['title'] ?? ''}',
    categoryName: '${m['categoryName'] ?? '专业文库'}',
    discipline: '${m['discipline'] ?? '通用学术'}',
    totalPages: (m['totalPages'] as num?)?.toInt() ?? 0,
    substantivePages: (m['substantivePages'] as num?)?.toInt() ?? 0,
    skippedPages: (m['skippedPages'] as num?)?.toInt() ?? 0,
    pdfBytes: (m['pdfBytes'] as num?)?.toInt() ?? 0,
    pdfSha256: '${m['pdfSha256'] ?? ''}',
  );
}

/// Mobile / client sync puller supporting:
/// 1) One-click discovery of `PureRead-*` desktop peers via embedded userspace `tsnet`
/// 2) Resumable HTTP Range (`206 Partial Content`) PDF download through local loopback tunnel
/// 3) Direct LAN HTTP fallback when both devices share Wi-Fi
class PureReadSyncClient {
  PureReadSyncClient({
    required this.db,
    required this.booksStorageDir,
    TsnetService? tsnet,
  }) : _tsnet = tsnet ?? TsnetService.instance;

  final PureReadDb db;
  final Directory booksStorageDir;
  final TsnetService _tsnet;

  /// Lists discovered `PureRead` peer endpoints from the live userspace tailnet.
  List<TsnetPeer> discoverPureReadPeers({bool refresh = false}) {
    final status = refresh ? _tsnet.refreshStatus() : _tsnet.status;
    final purePeers = status.peers
        .where((peer) => peer.isPureRead || peer.hostname.toLowerCase().contains('pureread'))
        .toList();
    if (purePeers.isNotEmpty) return purePeers;
    return status.peers.where((peer) => peer.primaryIp.isNotEmpty).toList();
  }

  String endpointForPeer(TsnetPeer peer, {int port = PureReadSyncServer.defaultPort}) {
    final host = peer.primaryIp.isNotEmpty ? peer.primaryIp : peer.dnsName;
    return 'http://$host:$port';
  }

  /// Lists books shared by a remote PureRead host (automatically routed over tsnet
  /// loopback tunnel if the endpoint is a `100.x.y.z` or `*.ts.net` address).
  Future<List<RemoteBookSummary>> fetchRemoteBooks(String rawEndpoint) async {
    final resolvedBase = _tsnet.resolveEndpointUrl(rawEndpoint);
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 15);
    try {
      final req = await client.getUrl(Uri.parse('$resolvedBase/v1/books'));
      final resp = await req.close().timeout(const Duration(seconds: 20));
      if (resp.statusCode != HttpStatus.ok) {
        throw HttpException('连接书库主机失败 (HTTP ${resp.statusCode})');
      }
      final body = await resp.transform(utf8.decoder).join();
      final decoded = jsonDecode(body);
      if (decoded is! Map || decoded['books'] is! List) {
        throw const FormatException('书库主机返回格式异常');
      }
      return (decoded['books'] as List)
          .whereType<Map>()
          .map((e) => RemoteBookSummary.fromJson(Map<String, dynamic>.from(e)))
          .toList(growable: false);
    } finally {
      client.close(force: true);
    }
  }

  /// Pulls a remote book with resumable HTTP Range (`206 Partial Content`) transfer
  /// for the PDF + full FTS5 index/TOC/coordinates JSON bundle.
  Future<PureBook> pullBookResumable({
    required String rawEndpoint,
    required RemoteBookSummary remoteBook,
    void Function(double progress, String statusText)? onProgress,
    int? simulateStopAfterBytes,
  }) async {
    final resolvedBase = _tsnet.resolveEndpointUrl(rawEndpoint);
    await booksStorageDir.create(recursive: true);

    final targetPdf = File(p.join(booksStorageDir.path, '${remoteBook.id}.pdf'));
    final partPdf = File('${targetPdf.path}.part');

    // Step 1: Resumable HTTP Range 206 download of original PDF
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 20);
    try {
      var existingBytes = await partPdf.exists() ? await partPdf.length() : 0;
      if (remoteBook.pdfBytes > 0 && existingBytes > remoteBook.pdfBytes) {
        await partPdf.delete();
        existingBytes = 0;
      }

      final pdfUri = Uri.parse(
        '$resolvedBase/v1/books/${Uri.encodeComponent(remoteBook.id)}/pdf',
      );
      final req = await client.getUrl(pdfUri);
      if (existingBytes > 0) {
        req.headers.set(HttpHeaders.rangeHeader, 'bytes=$existingBytes-');
      }
      final resp = await req.close().timeout(const Duration(seconds: 30));

      FileMode mode = FileMode.write;
      var received = 0;
      var total = remoteBook.pdfBytes;

      if (resp.statusCode == HttpStatus.partialContent) {
        mode = FileMode.append;
        received = existingBytes;
        final contentRange = resp.headers.value(HttpHeaders.contentRangeHeader) ?? '';
        final totalMatch = RegExp(r'/(\d+)$').firstMatch(contentRange);
        if (totalMatch != null) {
          total = int.tryParse(totalMatch.group(1)!) ?? total;
        }
      } else if (resp.statusCode == HttpStatus.ok) {
        mode = FileMode.write;
        received = 0;
        if (resp.contentLength > 0) total = resp.contentLength;
      } else if (resp.statusCode == HttpStatus.requestedRangeNotSatisfiable &&
          existingBytes > 0 &&
          existingBytes == remoteBook.pdfBytes) {
        // Already fully downloaded in .part
        received = existingBytes;
      } else {
        throw HttpException('拉取原书 PDF 失败 (HTTP ${resp.statusCode})');
      }

      if (resp.statusCode == HttpStatus.ok ||
          resp.statusCode == HttpStatus.partialContent) {
        final sink = partPdf.openWrite(mode: mode);
        try {
          await for (final chunk in resp) {
            if (simulateStopAfterBytes != null &&
                received + chunk.length >= simulateStopAfterBytes) {
              final remain = simulateStopAfterBytes - received;
              if (remain > 0) {
                sink.add(chunk.sublist(0, remain));
                received += remain;
              }
              await sink.flush();
              await sink.close();
              throw const HttpException('Simulated interruption for Range resume test');
            }
            sink.add(chunk);
            received += chunk.length;
            final ratio = total > 0 ? (received / total).clamp(0.0, 0.85) : 0.4;
            onProgress?.call(
              ratio,
              '正在断点续传原书 PDF (${(received / 1024).round()} KB)',
            );
          }
          await sink.flush();
        } finally {
          await sink.close();
        }
      }

      if (remoteBook.pdfSha256.isNotEmpty) {
        final actualHash = (await sha256.bind(partPdf.openRead()).first).toString();
        if (actualHash != remoteBook.pdfSha256) {
          throw const FormatException('原书 PDF 校验和不匹配，请重新拉取');
        }
      }
      if (await targetPdf.exists()) await targetPdf.delete();
      await partPdf.rename(targetPdf.path);

      // Step 2: Pull pre-cleaned paragraphs, bounding boxes, TOC tree & distilled key points
      onProgress?.call(0.9, '正在同步目录、正文坐标与 FTS5 索引…');
      final bundleUri = Uri.parse(
        '$resolvedBase/v1/books/${Uri.encodeComponent(remoteBook.id)}/bundle',
      );
      final bReq = await client.getUrl(bundleUri);
      final bResp = await bReq.close().timeout(const Duration(seconds: 30));
      if (bResp.statusCode != HttpStatus.ok) {
        throw HttpException('同步书册索引数据失败 (HTTP ${bResp.statusCode})');
      }
      final bBody = await bResp.transform(utf8.decoder).join();
      final bundle = Map<String, dynamic>.from(jsonDecode(bBody) as Map);
      final imported = db.importBookBundleData(
        bundle,
        localPdfPath: targetPdf.path,
      );
      onProgress?.call(1.0, '同步完成');
      return imported;
    } finally {
      client.close(force: true);
    }
  }
}
