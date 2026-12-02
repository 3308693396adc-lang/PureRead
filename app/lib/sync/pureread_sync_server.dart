import 'dart:convert';
import 'dart:io';

import '../data/pureread_db.dart';
import 'tsnet_service.dart';

/// Desktop-side HTTP library sync server supporting true HTTP Range
/// (`206 Partial Content`) resumable downloads for large PDFs and JSON bundles.
/// Exposed simultaneously over loopback + embedded userspace Tailscale (`tsnet`)
/// without requiring any system VPN service.
class PureReadSyncServer {
  PureReadSyncServer({
    required this.db,
    TsnetService? tsnet,
    this.tsnetPort = defaultPort,
  }) : _tsnet = tsnet ?? TsnetService.instance;

  static const int defaultPort = 18742;

  final PureReadDb db;
  final TsnetService _tsnet;
  final int tsnetPort;

  HttpServer? _server;
  int _boundLocalPort = 0;
  bool _exposedOnTsnet = false;

  bool get isRunning => _server != null;
  int get localPort => _boundLocalPort;
  bool get exposedOnTsnet => _exposedOnTsnet;

  Future<int> start({
    bool bindAnyLan = false,
    int port = 0,
    bool exposeViaTsnet = true,
  }) async {
    if (_server != null) return _boundLocalPort;
    final bindAddr = bindAnyLan
        ? InternetAddress.anyIPv4
        : InternetAddress.loopbackIPv4;
    final srv = await HttpServer.bind(bindAddr, port);
    _server = srv;
    _boundLocalPort = srv.port;
    srv.listen(_handleRequest);

    if (exposeViaTsnet && _tsnet.isOnline) {
      _exposedOnTsnet = _tsnet.exposeLocalHttpServer(
        tsPort: tsnetPort,
        localHttpPort: _boundLocalPort,
      );
    }
    return _boundLocalPort;
  }

  /// Exposes the already-running local server over tsnet once tsnet comes online.
  bool ensureTsnetExposed() {
    if (_server == null || !_tsnet.isOnline) return false;
    _exposedOnTsnet = _tsnet.exposeLocalHttpServer(
      tsPort: tsnetPort,
      localHttpPort: _boundLocalPort,
    );
    return _exposedOnTsnet;
  }

  Future<void> stop() async {
    if (_exposedOnTsnet) {
      _tsnet.stopExposedServer(tsnetPort);
      _exposedOnTsnet = false;
    }
    final srv = _server;
    _server = null;
    _boundLocalPort = 0;
    await srv?.close(force: true);
  }

  Future<void> _handleRequest(HttpRequest req) async {
    try {
      final path = req.uri.path;
      if (req.method == 'GET' && path == '/v1/info') {
        final books = db.listBooks();
        _sendJson(req.response, {
          'ok': true,
          'service': 'PureRead Sync',
          'version': '1.0.0',
          'hostname': Platform.localHostname,
          'bookCount': books.length,
          'tsnetPort': tsnetPort,
        });
        return;
      }

      if (req.method == 'GET' && path == '/v1/books') {
        final books = db.listBooks();
        final cats = {for (final c in db.listCategories()) c.id: c.name};
        _sendJson(req.response, {
          'ok': true,
          'books': [
            for (final b in books)
              {
                'id': b.id,
                'title': b.title,
                'categoryId': b.categoryId,
                'categoryName': cats[b.categoryId] ?? '专业文库',
                'discipline': b.discipline,
                'totalPages': b.totalPages,
                'substantivePages': b.substantivePages,
                'skippedPages': b.skippedPages,
                'pdfBytes': b.pdfBytes,
                'pdfSha256': b.pdfSha256,
                'updatedAt': b.updatedAt.toIso8601String(),
              },
          ],
        });
        return;
      }

      final bundleMatch = RegExp(r'^/v1/books/([^/]+)/bundle$').firstMatch(path);
      if (req.method == 'GET' && bundleMatch != null) {
        final bookId = Uri.decodeComponent(bundleMatch.group(1)!);
        final book = db.getBook(bookId);
        if (book == null) {
          req.response.statusCode = HttpStatus.notFound;
          await req.response.close();
          return;
        }
        final data = db.exportBookBundleData(bookId);
        _sendJson(req.response, data);
        return;
      }

      final pdfMatch = RegExp(r'^/v1/books/([^/]+)/pdf$').firstMatch(path);
      if ((req.method == 'GET' || req.method == 'HEAD') && pdfMatch != null) {
        final bookId = Uri.decodeComponent(pdfMatch.group(1)!);
        final book = db.getBook(bookId);
        if (book == null) {
          req.response.statusCode = HttpStatus.notFound;
          await req.response.close();
          return;
        }
        final file = File(book.pdfPath);
        if (!await file.exists()) {
          req.response.statusCode = HttpStatus.notFound;
          await req.response.close();
          return;
        }
        await _serveFileWithRange(req, file, etag: book.pdfSha256);
        return;
      }

      req.response.statusCode = HttpStatus.notFound;
      await req.response.close();
    } catch (error) {
      try {
        req.response.statusCode = HttpStatus.internalServerError;
        req.response.write(jsonEncode({'ok': false, 'error': '$error'}));
        await req.response.close();
      } catch (_) {}
    }
  }

  /// Serves a file with full RFC 7233 `Range: bytes=start-end` -> `206 Partial Content`.
  Future<void> _serveFileWithRange(
    HttpRequest req,
    File file, {
    String etag = '',
  }) async {
    final totalLen = await file.length();
    final resp = req.response;
    resp.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
    resp.headers.contentType = ContentType('application', 'pdf');
    if (etag.isNotEmpty) {
      resp.headers.set(HttpHeaders.etagHeader, '"$etag"');
    }

    final rangeHeader = req.headers.value(HttpHeaders.rangeHeader);
    var start = 0;
    var end = totalLen > 0 ? totalLen - 1 : 0;
    var isPartial = false;

    if (rangeHeader != null && rangeHeader.startsWith('bytes=')) {
      final spec = rangeHeader.substring('bytes='.length).split(',').first.trim();
      final parts = spec.split('-');
      if (parts.length == 2) {
        final s = int.tryParse(parts[0].trim());
        final e = int.tryParse(parts[1].trim());
        if (s != null && s >= 0 && s < totalLen) {
          start = s;
          end = (e != null && e >= s && e < totalLen) ? e : (totalLen - 1);
          isPartial = true;
        } else if (s != null && s >= totalLen) {
          resp.statusCode = HttpStatus.requestedRangeNotSatisfiable;
          resp.headers.set(HttpHeaders.contentRangeHeader, 'bytes */$totalLen');
          await resp.close();
          return;
        }
      }
    }

    final contentLength = totalLen == 0 ? 0 : (end - start + 1);
    resp.headers.contentLength = contentLength;
    if (isPartial) {
      resp.statusCode = HttpStatus.partialContent;
      resp.headers.set(
        HttpHeaders.contentRangeHeader,
        'bytes $start-$end/$totalLen',
      );
    } else {
      resp.statusCode = HttpStatus.ok;
    }

    if (req.method == 'HEAD' || contentLength == 0) {
      await resp.close();
      return;
    }

    await resp.addStream(file.openRead(start, end + 1));
    await resp.close();
  }

  void _sendJson(HttpResponse resp, Object payload) {
    final encoded = utf8.encode(jsonEncode(payload));
    resp.statusCode = HttpStatus.ok;
    resp.headers.contentType = ContentType.json;
    resp.headers.contentLength = encoded.length;
    resp.add(encoded);
    resp.close();
  }
}
