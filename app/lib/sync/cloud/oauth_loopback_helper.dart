import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';

/// PKCE（Proof Key for Code Exchange）随机对，防止 OAuth 授权码截获。
class OAuthPkcePair {
  OAuthPkcePair._({
    required this.codeVerifier,
    required this.codeChallenge,
    required this.state,
  });

  final String codeVerifier;
  final String codeChallenge;
  final String state;

  factory OAuthPkcePair.generate() {
    final rng = Random.secure();
    String randomToken(int byteLen) {
      final bytes = List<int>.generate(byteLen, (_) => rng.nextInt(256));
      return base64UrlEncode(bytes).replaceAll('=', '');
    }

    final verifier = randomToken(48);
    final digest = sha256.convert(ascii.encode(verifier));
    final challenge = base64UrlEncode(digest.bytes).replaceAll('=', '');
    final state = randomToken(24);
    return OAuthPkcePair._(
      codeVerifier: verifier,
      codeChallenge: challenge,
      state: state,
    );
  }
}

/// 本地 Loopback OAuth 回调接收器（`http://127.0.0.1:<port>/callback`）。
/// 桌面端与多数移动端浏览器完成网页登录授权后会自动回调到本机端口并回传 authorization code。
class OAuthLoopbackSession {
  OAuthLoopbackSession._(this._server, this.redirectUri, this.expectedState) {
    _listen();
  }

  final HttpServer _server;
  final String redirectUri;
  final String expectedState;
  final Completer<String> _codeCompleter = Completer<String>();
  bool _closed = false;

  static Future<OAuthLoopbackSession> start({
    required String expectedState,
    String callbackPath = '/callback',
  }) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final path = callbackPath.startsWith('/') ? callbackPath : '/$callbackPath';
    final uri = 'http://127.0.0.1:${server.port}$path';
    return OAuthLoopbackSession._(server, uri, expectedState);
  }

  void _listen() {
    _server.listen(
      (HttpRequest req) async {
        try {
          if (req.uri.path == '/favicon.ico') {
            req.response.statusCode = HttpStatus.notFound;
            await req.response.close();
            return;
          }
          final params = req.uri.queryParameters;
          final error = params['error'];
          final code = params['code']?.trim() ?? '';
          final state = params['state']?.trim() ?? '';

          if (error != null && error.isNotEmpty) {
            await _writeHtml(
              req.response,
              statusCode: HttpStatus.badRequest,
              title: '授权未完成',
              detail: '网盘返回错误：$error，请关闭此页面后在 PureRead 重试。',
            );
            if (!_codeCompleter.isCompleted) {
              _codeCompleter.completeError(
                StateError('网盘网页授权未完成（$error）'),
              );
            }
            return;
          }

          if (expectedState.isNotEmpty &&
              state.isNotEmpty &&
              state != expectedState) {
            await _writeHtml(
              req.response,
              statusCode: HttpStatus.badRequest,
              title: '状态校验失败',
              detail: 'OAuth state 不匹配，请关闭页面并重新发起授权。',
            );
            if (!_codeCompleter.isCompleted) {
              _codeCompleter.completeError(StateError('授权状态校验失败，请重试。'));
            }
            return;
          }

          if (code.isEmpty) {
            await _writeHtml(
              req.response,
              statusCode: HttpStatus.badRequest,
              title: '未收到授权码',
              detail: '回调参数缺少 code，请关闭页面并重新发起授权。',
            );
            return;
          }

          await _writeHtml(
            req.response,
            statusCode: HttpStatus.ok,
            title: '授权成功',
            detail: 'PureRead 已安全接收网盘授权凭证，现在可以关闭此浏览器标签页并返回应用。',
          );
          if (!_codeCompleter.isCompleted) {
            _codeCompleter.complete(code);
          }
        } catch (err) {
          if (!_codeCompleter.isCompleted) {
            _codeCompleter.completeError(err);
          }
        }
      },
      onError: (Object err) {
        if (!_codeCompleter.isCompleted) {
          _codeCompleter.completeError(err);
        }
      },
    );
  }

  Future<String> waitForCode({
    Duration timeout = const Duration(minutes: 3),
  }) async {
    try {
      return await _codeCompleter.future.timeout(
        timeout,
        onTimeout: () => throw TimeoutException('等待浏览器授权回调超时，请重试或手动粘贴回调链接。'),
      );
    } finally {
      await close();
    }
  }

  /// 支持外部手动粘贴回调链接或纯授权码来提前完成等待会话。
  void submitManualInput(String rawInput) {
    final code = extractCodeFromManualInput(rawInput);
    if (code.isEmpty) {
      throw const FormatException('未能识别有效的授权码或回调链接。');
    }
    if (!_codeCompleter.isCompleted) {
      _codeCompleter.complete(code);
    }
  }

  /// 从完整回调 URL 或纯 code 文本中提取 OAuth authorization code。
  static String extractCodeFromManualInput(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return '';
    if (trimmed.startsWith('http://') || trimmed.startsWith('https://')) {
      final parsed = Uri.tryParse(trimmed);
      final fromQuery = parsed?.queryParameters['code']?.trim() ?? '';
      if (fromQuery.isNotEmpty) return fromQuery;
    }
    final match = RegExp(r'(?:^|[?&])code=([^&\s]+)').firstMatch(trimmed);
    if (match != null) {
      return Uri.decodeComponent(match.group(1)!).trim();
    }
    return trimmed;
  }

  Future<void> _writeHtml(
    HttpResponse resp, {
    required int statusCode,
    required String title,
    required String detail,
  }) async {
    final html =
        '''<!DOCTYPE html>
<html lang="zh-CN">
<head>
<meta charset="utf-8" />
<meta name="viewport" content="width=device-width,initial-scale=1" />
<title>PureRead · $title</title>
<style>
  body { font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", sans-serif;
         background: #f5f5f7; color: #1d1d1f; display: flex; align-items: center;
         justify-content: center; min-height: 100vh; margin: 0; padding: 24px; }
  .card { background: #fff; border-radius: 18px; padding: 28px 32px; max-width: 440px;
          box-shadow: 0 12px 36px rgba(0,0,0,0.08); text-align: center; }
  h1 { font-size: 20px; margin: 0 0 12px; }
  p { font-size: 14px; line-height: 1.6; color: #555; margin: 0; }
</style>
</head>
<body>
  <div class="card">
    <h1>$title</h1>
    <p>$detail</p>
  </div>
</body>
</html>''';
    final bytes = utf8.encode(html);
    resp.statusCode = statusCode;
    resp.headers.contentType = ContentType.html;
    resp.headers.contentLength = bytes.length;
    resp.add(bytes);
    await resp.close();
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await _server.close(force: true);
  }
}
