import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'sse.dart';
import 'ai_preferences.dart';

/// 根据图片原始字节与文件名构造标准 `data:image/<mime>;base64,...` URL。
/// 仅支持 png / jpg / jpeg / webp，超出单张体积限制时抛出清晰中文异常。
String buildImageDataUrlFromBytes(
  Uint8List bytes, {
  required String fileName,
  int maxRawBytes = 8 * 1024 * 1024,
}) {
  if (bytes.isEmpty) {
    throw ArgumentError('图片文件内容为空：$fileName');
  }
  if (bytes.length > maxRawBytes) {
    final mb = (bytes.length / (1024 * 1024)).toStringAsFixed(1);
    final limitMb = (maxRawBytes / (1024 * 1024)).toStringAsFixed(0);
    throw ArgumentError('图片「$fileName」体积过大（$mb MB），请控制在 $limitMb MB 以内');
  }
  final mime = _detectImageMime(bytes, fileName);
  if (mime == null) {
    throw ArgumentError('暂不支持的图片格式：$fileName（仅支持 PNG / JPG / WEBP）');
  }
  final encoded = base64Encode(bytes);
  final dataUrl = 'data:$mime;base64,$encoded';
  if (dataUrl.length > 12 * 1024 * 1024 || !_validImageDataUrl(dataUrl)) {
    throw ArgumentError('图片「$fileName」编码后超出大小上限或格式无效');
  }
  return dataUrl;
}

String? _detectImageMime(Uint8List bytes, String fileName) {
  // 优先根据文件头魔数识别，防止扩展名与实际编码不一致
  if (bytes.length >= 8 &&
      bytes[0] == 0x89 &&
      bytes[1] == 0x50 &&
      bytes[2] == 0x4E &&
      bytes[3] == 0x47) {
    return 'image/png';
  }
  if (bytes.length >= 3 &&
      bytes[0] == 0xFF &&
      bytes[1] == 0xD8 &&
      bytes[2] == 0xFF) {
    return 'image/jpeg';
  }
  if (bytes.length >= 12 &&
      bytes[0] == 0x52 &&
      bytes[1] == 0x49 &&
      bytes[2] == 0x46 &&
      bytes[3] == 0x46 &&
      bytes[8] == 0x57 &&
      bytes[9] == 0x45 &&
      bytes[10] == 0x42 &&
      bytes[11] == 0x50) {
    return 'image/webp';
  }
  final lower = fileName.toLowerCase();
  if (lower.endsWith('.png')) return 'image/png';
  if (lower.endsWith('.jpg') || lower.endsWith('.jpeg')) return 'image/jpeg';
  if (lower.endsWith('.webp')) return 'image/webp';
  return null;
}

bool _validImageDataUrl(String value) {
  final comma = value.indexOf(',');
  if (comma < 0 ||
      !const {
        'data:image/jpeg;base64',
        'data:image/png;base64',
        'data:image/webp;base64',
      }.contains(value.substring(0, comma))) {
    return false;
  }
  final length = value.length - comma - 1;
  if (length == 0 || length % 4 != 0) return false;
  var padding = 0;
  for (var i = comma + 1; i < value.length; i++) {
    final c = value.codeUnitAt(i);
    if (c == 61) {
      padding++;
      if (padding > 2 || i < value.length - 2) return false;
    } else if (padding != 0 ||
        !((c >= 65 && c <= 90) ||
            (c >= 97 && c <= 122) ||
            (c >= 48 && c <= 57) ||
            c == 43 ||
            c == 47)) {
      return false;
    }
  }
  return true;
}

Future<List<int>> _encodeRequest(
  String model,
  String? systemPrompt,
  List<AiMessage> messages, {
  bool disableThinking = false,
  bool includeStreamOptions = true,
  List<Map<String, dynamic>>? tools,
  int? maxTokens,
  double? temperature,
  Map<String, dynamic>? responseFormat,
}) => Isolate.run(
  () => utf8.encode(
    jsonEncode(
      buildChatBody(
        model: model,
        messages: [
          {'role': 'system', 'content': systemPrompt ?? buildSystemPrompt()},
          ...messages.map((message) => message.toJson()),
        ],
        disableThinking: disableThinking,
        includeStreamOptions: includeStreamOptions,
        tools: tools,
        maxTokens: maxTokens,
        temperature: temperature,
        responseFormat: responseFormat,
      ),
    ),
  ),
);

class AiMessage {
  const AiMessage({
    required this.role,
    required this.content,
    this.reasoning = '',
    this.imageDataUrl,
    this.imageDataUrls = const [],
    this.toolCalls,
    this.toolCallId,
  });

  final String role;
  final String content;
  final String reasoning;
  final String? imageDataUrl;
  final List<String> imageDataUrls;
  final List<AiToolCall>? toolCalls;
  final String? toolCallId;

  List<String> get allImageDataUrls {
    final result = <String>[];
    if (imageDataUrl != null && imageDataUrl!.isNotEmpty) {
      result.add(imageDataUrl!);
    }
    for (final url in imageDataUrls) {
      if (url.isNotEmpty && !result.contains(url)) {
        result.add(url);
      }
    }
    return result;
  }

  bool get hasImages => allImageDataUrls.isNotEmpty;

  /// 返回移除图片字段后的纯文本版本，便于纯文本模型降级重发。
  AiMessage withoutImages({String? appendText}) {
    final extra = (appendText ?? '').trim();
    final mergedContent = extra.isEmpty
        ? content
        : (content.trim().isEmpty ? extra : '$content\n\n$extra');
    return AiMessage(
      role: role,
      content: mergedContent,
      reasoning: reasoning,
      toolCalls: toolCalls,
      toolCallId: toolCallId,
    );
  }

  Map<String, dynamic> toJson() {
    if (role == 'tool') {
      return {
        'role': 'tool',
        'tool_call_id': toolCallId ?? '',
        'content': content,
      };
    }
    if (role == 'assistant' && toolCalls != null && toolCalls!.isNotEmpty) {
      return {
        'role': 'assistant',
        'content': content,
        'tool_calls': [for (final call in toolCalls!) call.toJson()],
      };
    }
    final images = allImageDataUrls;
    if (images.isEmpty) return {'role': role, 'content': content};
    if (role != 'user') {
      throw ArgumentError("Image message is invalid or too large");
    }
    var totalLength = 0;
    for (final image in images) {
      totalLength += image.length;
      if (image.length > 12 * 1024 * 1024 || !_validImageDataUrl(image)) {
        throw ArgumentError("Image message is invalid or too large");
      }
    }
    if (totalLength > 60 * 1024 * 1024) {
      throw ArgumentError("Image message is invalid or too large");
    }
    return {
      'role': role,
      'content': [
        {'type': 'text', 'text': content},
        for (final image in images)
          {
            'type': 'image_url',
            'image_url': {'url': image},
          },
      ],
    };
  }
}

String publicAiFailure(Object error, {String? apiKey}) {
  if (error is TimeoutException) {
    return '请求超时，请检查手机网络或稍后重试。';
  }
  if (error is HandshakeException) {
    return '无法建立安全连接，请检查网络、代理设置、API 地址与系统时间。';
  }
  if (error is SocketException) {
    return '无法连接到云端模型服务，请检查当前网络与 API 地址。';
  }
  if (error is HttpException) {
    return '响应连接中途断开，请重试。';
  }
  if (error is StateError) {
    return redactAiError(error.message, apiKey: apiKey);
  }
  return '请求未能完成，请稍后重试。';
}

/// Thrown by [DeepSeekClient.stream] when that particular request was
/// cancelled through its [AiCancelToken] or [DeepSeekClient.stop]. It extends
/// [HttpException] so callers that already treat an aborted connection as an
/// interrupted response keep working.
class AiRequestCancelled extends HttpException {
  const AiRequestCancelled() : super('Request cancelled');
}

/// Request-scoped cancellation. Cancelling a token aborts only the request
/// that was started with it; other requests, even on the same
/// [DeepSeekClient] or the same underlying [HttpClient], continue.
class AiCancelToken {
  final _cancelled = Completer<void>();

  bool get isCancelled => _cancelled.isCompleted;
  Future<void> get whenCancelled => _cancelled.future;

  void cancel() {
    if (!_cancelled.isCompleted) _cancelled.complete();
  }
}

/// One in-flight request: its token and, once connected, its socket.
class _InflightRequest {
  _InflightRequest(this.token) {
    token.whenCancelled.then((_) => _abort());
  }

  final AiCancelToken token;
  HttpClientRequest? _request;

  void attach(HttpClientRequest request) {
    _request = request;
    if (token.isCancelled) _abort();
  }

  void _abort() {
    try {
      _request?.abort(const AiRequestCancelled());
    } catch (_) {
      /* the connection may already be finished */
    }
  }
}

/// DeepSeek streaming client.
///
/// Lifetime rules (P0-5):
/// * Cancellation is request scoped. [stop] aborts only the requests started
///   through this instance; it never closes the underlying [HttpClient], so a
///   transport shared with other instances keeps serving their requests, and
///   this instance can start a new request afterwards.
/// * [close] releases the [HttpClient] only when this instance created it, and
///   does so gracefully so requests that are still running are not cut off.
class DeepSeekClient {
  DeepSeekClient({
    HttpClient? httpClient,
    this.inactivityTimeout = const Duration(seconds: 90),
  }) : _owned = httpClient == null,
       _client = httpClient ?? HttpClient();

  final HttpClient _client;
  final bool _owned;
  final Duration inactivityTimeout;
  final _inflight = <_InflightRequest>{};
  bool _closed = false;

  /// Number of requests currently running on this instance (diagnostics/tests).
  int get activeRequests => _inflight.length;
  bool get isClosed => _closed;

  Future<void> stream({
    required String baseUrl,
    required String apiKey,
    required String model,
    required List<AiMessage> messages,
    required void Function(ChatDelta delta) onDelta,
    String? systemPrompt,
    AiCancelToken? cancelToken,
    int? maxTokens,
    double? temperature,
    Map<String, dynamic>? responseFormat,
  }) => _streamInternal(
    baseUrl: baseUrl,
    apiKey: apiKey,
    model: model,
    messages: messages,
    onDelta: onDelta,
    systemPrompt: systemPrompt,
    cancelToken: cancelToken,
    maxTokens: maxTokens,
    temperature: temperature,
    responseFormat: responseFormat,
  );

  Future<void> streamWithTools({
    required String baseUrl,
    required String apiKey,
    required String model,
    required List<AiMessage> messages,
    required void Function(ChatDelta delta) onDelta,
    List<Map<String, dynamic>>? tools,
    String? systemPrompt,
    AiCancelToken? cancelToken,
    int? maxTokens,
    double? temperature,
    Map<String, dynamic>? responseFormat,
  }) async {
    if (runtimeType != DeepSeekClient) {
      await stream(
        baseUrl: baseUrl,
        apiKey: apiKey,
        model: model,
        messages: messages,
        onDelta: onDelta,
        systemPrompt: systemPrompt,
        cancelToken: cancelToken,
        maxTokens: maxTokens,
        temperature: temperature,
        responseFormat: responseFormat,
      );
      return;
    }
    final hasImage = messages.any((m) => m.hasImages);
    final activeTools =
        (!hasImage && tools != null && tools.isNotEmpty) ? tools : null;
    var emittedOutput = false;
    try {
      await _streamInternal(
        baseUrl: baseUrl,
        apiKey: apiKey,
        model: model,
        messages: messages,
        tools: activeTools,
        systemPrompt: systemPrompt,
        cancelToken: cancelToken,
        maxTokens: maxTokens,
        temperature: temperature,
        responseFormat: responseFormat,
        onDelta: (delta) {
          if (delta.content.isNotEmpty ||
              delta.reasoning.isNotEmpty ||
              delta.toolCalls.isNotEmpty) {
            emittedOutput = true;
          }
          onDelta(delta);
        },
      );
    } on _ToolsUnsupportedError {
      if (activeTools == null || emittedOutput) rethrow;
      await _streamInternal(
        baseUrl: baseUrl,
        apiKey: apiKey,
        model: model,
        messages: messages,
        systemPrompt: systemPrompt,
        cancelToken: cancelToken,
        maxTokens: maxTokens,
        temperature: temperature,
        responseFormat: responseFormat,
        onDelta: onDelta,
      );
    }
  }

  Future<void> _streamInternal({
    required String baseUrl,
    required String apiKey,
    required String model,
    required List<AiMessage> messages,
    required void Function(ChatDelta delta) onDelta,
    List<Map<String, dynamic>>? tools,
    String? systemPrompt,
    AiCancelToken? cancelToken,
    bool disableThinking = false,
    bool includeStreamOptions = true,
    int? maxTokens,
    double? temperature,
    Map<String, dynamic>? responseFormat,
  }) async {
    if (_closed) throw StateError('AI client is closed');
    final token = cancelToken ?? AiCancelToken();
    if (token.isCancelled) throw const AiRequestCancelled();
    final inflight = _InflightRequest(token);
    _inflight.add(inflight);
    final lowerModel = model.trim().toLowerCase();
    final isReasoner =
        lowerModel.contains('reasoner') || lowerModel.contains('r1');
    final effectiveTemp = isReasoner ? null : temperature;
    final effectiveResponseFormat = isReasoner ? null : responseFormat;
    try {
      await _run(
        inflight,
        baseUrl: baseUrl,
        apiKey: apiKey,
        model: model,
        messages: messages,
        tools: tools,
        onDelta: onDelta,
        systemPrompt: systemPrompt,
        disableThinking: disableThinking,
        includeStreamOptions: includeStreamOptions,
        maxTokens: maxTokens,
        temperature: effectiveTemp,
        responseFormat: effectiveResponseFormat,
      );
    } on _ThinkingParamUnsupportedError {
      final hasOptionalParams =
          disableThinking ||
          includeStreamOptions ||
          effectiveResponseFormat != null ||
          effectiveTemp != null ||
          maxTokens != null;
      if (!hasOptionalParams || token.isCancelled) {
        rethrow;
      }
      await _run(
        inflight,
        baseUrl: baseUrl,
        apiKey: apiKey,
        model: model,
        messages: messages,
        tools: tools,
        onDelta: onDelta,
        systemPrompt: systemPrompt,
        disableThinking: false,
        includeStreamOptions: false,
        maxTokens: null,
        temperature: null,
        responseFormat: null,
      );
    } catch (error) {
      if (token.isCancelled) throw const AiRequestCancelled();
      rethrow;
    } finally {
      _inflight.remove(inflight);
    }
  }

  Future<void> _run(
    _InflightRequest inflight, {
    required String baseUrl,
    required String apiKey,
    required String model,
    required List<AiMessage> messages,
    required void Function(ChatDelta delta) onDelta,
    List<Map<String, dynamic>>? tools,
    String? systemPrompt,
    bool disableThinking = false,
    bool includeStreamOptions = true,
    int? maxTokens,
    double? temperature,
    Map<String, dynamic>? responseFormat,
  }) async {
    final token = inflight.token;
    final cleanBase = baseUrl.trim().replaceAll(RegExp(r'/+$'), '');
    final endpointUrl = cleanBase.endsWith('/chat/completions')
        ? cleanBase
        : '$cleanBase/chat/completions';
    final uri = Uri.parse(endpointUrl);
    final connecting = _client
        .postUrl(uri)
        .timeout(const Duration(seconds: 25));
    // A cancel must not wait for a slow connect. If the token wins, the
    // late connection is aborted as soon as it exists.
    final request = await Future.any<HttpClientRequest?>([
      connecting,
      token.whenCancelled.then((_) => null),
    ]);
    if (request == null) {
      unawaited(
        connecting.then(
          (late) => late.abort(const AiRequestCancelled()),
          onError: (Object _) {},
        ),
      );
      throw const AiRequestCancelled();
    }
    inflight.attach(request);
    if (token.isCancelled) throw const AiRequestCancelled();
    request.headers.set(
      HttpHeaders.authorizationHeader,
      'Bearer ${apiKey.trim()}',
    );
    request.headers.set(HttpHeaders.acceptHeader, 'text/event-stream');
    request.headers.contentType = ContentType.json;
    final encodeClock = Stopwatch()..start();
    final body = await _encodeRequest(
      model,
      systemPrompt,
      messages,
      disableThinking: disableThinking,
      includeStreamOptions: includeStreamOptions,
      tools: tools,
      maxTokens: maxTokens,
      temperature: temperature,
      responseFormat: responseFormat,
    );
    if (token.isCancelled) throw const AiRequestCancelled();
    request.add(body);
    final encodeMs = encodeClock.elapsedMilliseconds;
    final networkClock = Stopwatch()..start();
    final response = await request.close().timeout(inactivityTimeout);
    if (response.statusCode < 200 || response.statusCode >= 300) {
      final errBody = await response
          .transform(const Utf8Decoder(allowMalformed: true))
          .timeout(inactivityTimeout)
          .join();
      final msg = publicAiError(response.statusCode, errBody, apiKey: apiKey);
      final sentImages = messages.any((m) => m.hasImages);
      if (sentImages &&
          (response.statusCode == 400 || response.statusCode == 422) &&
          _isVisionUnsupportedBody(errBody)) {
        throw AiVisionUnsupportedError(msg);
      }
      if (tools != null &&
          tools.isNotEmpty &&
          (response.statusCode == 400 || response.statusCode == 422) &&
          RegExp(
            r'tool|function_call|functions',
            caseSensitive: false,
          ).hasMatch(errBody)) {
        throw _ToolsUnsupportedError(msg);
      }
      final hasOptionalParams =
          disableThinking ||
          includeStreamOptions ||
          responseFormat != null ||
          temperature != null ||
          maxTokens != null;
      if (hasOptionalParams &&
          (response.statusCode == 400 || response.statusCode == 422) &&
          (_isOptionalParamUnsupportedBody(errBody) ||
              !_isNonParamBadRequestBody(errBody))) {
        throw _ThinkingParamUnsupportedError(msg);
      }
      throw StateError(msg);
    }
    final parser = SseParser();
    var firstDelta = true;
    var sawAnySseEvent = false;
    var sawUsefulOutput = false;
    String? lastFinishReason;
    final rawFallbackBuf = StringBuffer();

    bool handleEvent(SseEvent event) {
      sawAnySseEvent = true;
      final delta = parseDelta(event.data);
      if (delta.error != null) {
        throw StateError(redactAiError(delta.error!, apiKey: apiKey));
      }
      if (delta.finishReason != null && delta.finishReason!.isNotEmpty) {
        lastFinishReason = delta.finishReason;
      }
      if (delta.content.isNotEmpty ||
          delta.reasoning.isNotEmpty ||
          delta.toolCalls.isNotEmpty) {
        sawUsefulOutput = true;
      }
      if (delta.content.isNotEmpty ||
          delta.reasoning.isNotEmpty ||
          delta.toolCalls.isNotEmpty ||
          delta.finishReason != null ||
          delta.usage != null ||
          delta.done) {
        onDelta(delta);
        if (firstDelta) {
          firstDelta = false;
          // Phase timings only; never log keys, paths, prompts or image data.
          // ignore: avoid_print
          print(
            'RecordingAI requestEncodeMs=$encodeMs firstDeltaMs=${networkClock.elapsedMilliseconds}',
          );
        }
      }
      return delta.done;
    }

    await for (final chunk
        in response
            .transform(const Utf8Decoder(allowMalformed: true))
            .timeout(inactivityTimeout)) {
      if (token.isCancelled) throw const AiRequestCancelled();
      if (!sawAnySseEvent && rawFallbackBuf.length < 128 * 1024) {
        rawFallbackBuf.write(chunk);
      }
      for (final event in parser.add(chunk)) {
        if (handleEvent(event)) return;
      }
    }
    if (token.isCancelled) throw const AiRequestCancelled();
    for (final event in parser.flush()) {
      if (handleEvent(event)) return;
    }
    if (sawUsefulOutput || lastFinishReason != null) {
      onDelta(
        ChatDelta(done: true, finishReason: lastFinishReason ?? 'stop'),
      );
      return;
    }
    // 兼容忽略 `stream: true` 而直接返回整段 JSON 的 OpenAI 兼容服务端
    if (!sawAnySseEvent && rawFallbackBuf.isNotEmpty) {
      final rawText = rawFallbackBuf.toString().trim();
      if (rawText.startsWith('{')) {
        try {
          final decoded = jsonDecode(rawText);
          if (decoded is Map) {
            final err = decoded['error'];
            if (err is Map && err['message'] != null) {
              throw StateError(
                redactAiError('${err['message']}', apiKey: apiKey),
              );
            }
            final choices = decoded['choices'];
            if (choices is List && choices.isNotEmpty && choices.first is Map) {
              final choice = choices.first as Map;
              final msg = choice['message'];
              final content = msg is Map ? '${msg['content'] ?? ''}' : '';
              final finish = choice['finish_reason'] is String
                  ? choice['finish_reason'] as String
                  : 'stop';
              if (content.isNotEmpty) {
                onDelta(ChatDelta(content: content));
                onDelta(ChatDelta(done: true, finishReason: finish));
                return;
              }
            }
          }
        } on StateError {
          rethrow;
        } catch (_) {}
      }
    }
    throw const HttpException(
      '云端模型响应提前中断，请稍后重试。',
    );
  }

  /// 拉取 OpenAI 兼容服务端当前账号可用的模型 ID 列表（`GET <baseUrl>/models`）。
  /// 返回去重并按字典序排序的模型 ID 列表；错误消息严格脱敏，绝不泄露明文 API Key。
  Future<List<String>> fetchAvailableModels({
    required String baseUrl,
    required String apiKey,
  }) async {
    if (_closed) throw StateError('AI client is closed');
    final cleanKey = apiKey.trim();
    if (cleanKey.isEmpty) {
      throw StateError('请先填写有效的 API Key 后再获取可用模型列表。');
    }

    var cleanBase = baseUrl.trim().replaceAll(RegExp(r'/+$'), '');
    if (cleanBase.isEmpty) {
      cleanBase = 'https://api.deepseek.com/v1';
    }
    if (cleanBase.endsWith('/chat/completions')) {
      cleanBase = cleanBase.substring(
        0,
        cleanBase.length - '/chat/completions'.length,
      );
    }
    final endpointUrl = cleanBase.endsWith('/models')
        ? cleanBase
        : '$cleanBase/models';

    final Uri uri;
    try {
      uri = Uri.parse(endpointUrl);
      if (!uri.hasScheme || uri.host.isEmpty) {
        throw const FormatException('invalid url');
      }
    } catch (_) {
      throw StateError('API 地址格式无效，请检查是否包含 http:// 或 https://。');
    }

    const timeout = Duration(seconds: 15);
    try {
      final request = await _client.getUrl(uri).timeout(timeout);
      request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $cleanKey');
      request.headers.set(HttpHeaders.acceptHeader, 'application/json');
      final response = await request.close().timeout(timeout);
      final body = await response
          .transform(const Utf8Decoder(allowMalformed: true))
          .timeout(timeout)
          .join();
      if (response.statusCode < 200 || response.statusCode >= 300) {
        throw StateError(
          publicAiError(response.statusCode, body, apiKey: cleanKey),
        );
      }
      final decoded = jsonDecode(body);
      final rawList = decoded is Map
          ? (decoded['data'] ?? decoded['models'])
          : (decoded is List ? decoded : null);
      if (rawList is! List) {
        throw StateError('服务端未返回标准 OpenAI 模型列表（缺少 data 字段）。');
      }
      final ids = <String>{};
      for (final item in rawList) {
        if (item is Map) {
          final id = '${item['id'] ?? item['name'] ?? ''}'.trim();
          if (id.isNotEmpty) ids.add(id);
        } else if (item is String && item.trim().isNotEmpty) {
          ids.add(item.trim());
        }
      }
      final sorted = ids.toList()
        ..sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase()));
      return sorted;
    } on StateError {
      rethrow;
    } on FormatException {
      throw StateError('模型列表响应不是合法 JSON，请检查 API 地址是否指向兼容接口。');
    } catch (error) {
      throw StateError(publicAiFailure(error, apiKey: cleanKey));
    }
  }

  /// Cancels the requests started through this instance only. The shared
  /// [HttpClient] stays open and this instance remains usable for new
  /// requests. Safe to call repeatedly.
  void stop() {
    for (final inflight in _inflight.toList()) {
      inflight.token.cancel();
    }
  }

  /// Ends this instance. An owned transport is closed gracefully (running
  /// requests may finish); an injected transport is left to its owner.
  void close() {
    if (_closed) return;
    _closed = true;
    if (_owned) _client.close();
  }
}

class _ToolsUnsupportedError extends StateError {
  _ToolsUnsupportedError(super.message);
}

class _ThinkingParamUnsupportedError extends StateError {
  _ThinkingParamUnsupportedError(super.message);
}

/// 当云端 OpenAI 兼容接口明确拒绝多模态 `image_url` 内容块时抛出，
/// 供上层路由器优雅降级为纯文本并提示用户。
class AiVisionUnsupportedError extends StateError {
  AiVisionUnsupportedError(super.message);
}

bool _isOptionalParamUnsupportedBody(String body) {
  return RegExp(
    r'thinking|stream_options|response_format|json_object|max_tokens|temperature|extra_forbidden|unknown field|unrecognized request argument|additional properties|unsupported parameter|invalid parameter',
    caseSensitive: false,
  ).hasMatch(body);
}

bool _isNonParamBadRequestBody(String body) {
  return RegExp(
    r'context_length_exceeded|maximum context length|too many tokens|content_filter|content_management|invalid_api_key|incorrect api key|insufficient_quota|insufficient balance',
    caseSensitive: false,
  ).hasMatch(body);
}

bool _isVisionUnsupportedBody(String body) {
  return RegExp(
    r'image_url|vision|multimodal|unknown variant|invalid type:\s*sequence|content must be a string|does not support.{0,24}image|not support.{0,24}image|unsupported.{0,24}image',
    caseSensitive: false,
  ).hasMatch(body);
}
