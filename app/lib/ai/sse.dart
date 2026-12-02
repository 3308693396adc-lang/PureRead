import 'dart:convert';
import 'ai_usage.dart';

class SseEvent {
  const SseEvent(this.data);
  final String data;
}

class SseParser {
  String _buffer = '';

  List<SseEvent> add(String chunk) {
    _buffer += chunk;
    final events = <SseEvent>[];
    while (true) {
      final index = _buffer.indexOf('\n');
      if (index < 0) break;
      var line = _buffer.substring(0, index);
      _buffer = _buffer.substring(index + 1);
      if (line.endsWith('\r')) line = line.substring(0, line.length - 1);
      if (line.startsWith('data:')) {
        events.add(SseEvent(line.substring(5).trimLeft()));
      }
    }
    return events;
  }

  /// 流结束时冲洗可能缺少尾换行的最后一行 `data:` 事件。
  List<SseEvent> flush() {
    if (_buffer.isEmpty) return const [];
    var line = _buffer;
    _buffer = '';
    if (line.endsWith('\r')) line = line.substring(0, line.length - 1);
    if (line.startsWith('data:')) {
      return [SseEvent(line.substring(5).trimLeft())];
    }
    return const [];
  }
}

class AiToolCall {
  const AiToolCall({
    required this.id,
    required this.name,
    required this.arguments,
  });

  final String id;
  final String name;
  final String arguments;

  Map<String, dynamic> toJson() => {
    'id': id,
    'type': 'function',
    'function': {'name': name, 'arguments': arguments},
  };

  factory AiToolCall.fromJson(Map<String, dynamic> json) {
    final fn = json['function'];
    final fnMap = fn is Map ? fn : const {};
    return AiToolCall(
      id: '${json['id'] ?? ''}',
      name: '${fnMap['name'] ?? json['name'] ?? ''}',
      arguments: '${fnMap['arguments'] ?? json['arguments'] ?? '{}'}',
    );
  }
}

class ToolCallDelta {
  const ToolCallDelta({
    required this.index,
    this.id,
    this.name,
    this.argumentsDelta = '',
  });

  final int index;
  final String? id;
  final String? name;
  final String argumentsDelta;
}

class ToolCallAccumulator {
  final _ids = <int, String>{};
  final _names = <int, StringBuffer>{};
  final _args = <int, StringBuffer>{};

  bool get isNotEmpty => _names.isNotEmpty || _ids.isNotEmpty;

  void addAll(List<ToolCallDelta> deltas) {
    for (final d in deltas) {
      if (d.id != null && d.id!.isNotEmpty) {
        _ids[d.index] = d.id!;
      }
      if (d.name != null && d.name!.isNotEmpty) {
        (_names[d.index] ??= StringBuffer()).write(d.name!);
      }
      if (d.argumentsDelta.isNotEmpty) {
        (_args[d.index] ??= StringBuffer()).write(d.argumentsDelta);
      }
    }
  }

  List<AiToolCall> build() {
    final indices = {..._ids.keys, ..._names.keys, ..._args.keys}.toList()
      ..sort();
    final calls = <AiToolCall>[];
    for (final index in indices) {
      final name = _names[index]?.toString().trim() ?? '';
      if (name.isEmpty) continue;
      final id = _ids[index]?.trim();
      final rawArgs = _args[index]?.toString().trim() ?? '';
      calls.add(
        AiToolCall(
          id: (id != null && id.isNotEmpty) ? id : 'call_$index',
          name: name,
          arguments: rawArgs.isEmpty ? '{}' : rawArgs,
        ),
      );
    }
    return calls;
  }
}

class ChatDelta {
  const ChatDelta({
    this.content = '',
    this.reasoning = '',
    this.done = false,
    this.error,
    this.usage,
    this.toolCalls = const [],
    this.finishReason,
  });

  final String content;
  final String reasoning;
  final bool done;
  final String? error;
  final Map<String, dynamic>? usage;
  final List<ToolCallDelta> toolCalls;
  final String? finishReason;
}

ChatDelta parseDelta(String data) {
  if (data.trim() == '[DONE]') return const ChatDelta(done: true);
  try {
    final json = jsonDecode(data);
    if (json is! Map) return const ChatDelta();
    final error = json['error'];
    if (error is Map && error['message'] != null) {
      return ChatDelta(error: '${error['message']}');
    }
    final usage = AiUsage.providerCounts(json['usage']);
    final choices = json['choices'];
    if (choices is! List || choices.isEmpty || choices.first is! Map) {
      return ChatDelta(usage: usage);
    }
    final choice = choices.first as Map;
    final finishReason = choice['finish_reason'] is String
        ? choice['finish_reason'] as String
        : null;
    final delta = choice['delta'];
    if (delta is! Map) {
      return ChatDelta(usage: usage, finishReason: finishReason);
    }
    final rawTools = delta['tool_calls'];
    final toolCalls = <ToolCallDelta>[];
    if (rawTools is List) {
      for (var i = 0; i < rawTools.length; i++) {
        final item = rawTools[i];
        if (item is! Map) continue;
        final idx = item['index'] is int ? item['index'] as int : i;
        final id = item['id'] is String ? item['id'] as String : null;
        final fn = item['function'];
        String? name;
        var args = '';
        if (fn is Map) {
          if (fn['name'] is String) name = fn['name'] as String;
          if (fn['arguments'] != null) args = '${fn['arguments']}';
        }
        toolCalls.add(
          ToolCallDelta(
            index: idx,
            id: id,
            name: name,
            argumentsDelta: args,
          ),
        );
      }
    }
    return ChatDelta(
      content: '${delta['content'] ?? ''}',
      reasoning: '${delta['reasoning_content'] ?? ''}',
      usage: usage,
      toolCalls: toolCalls,
      finishReason: finishReason,
    );
  } on Object {
    return const ChatDelta();
  }
}

Map<String, dynamic> buildChatBody({
  required String model,
  required List<Map<String, dynamic>> messages,
  bool stream = true,
  bool disableThinking = false,
  bool includeStreamOptions = true,
  List<Map<String, dynamic>>? tools,
  int? maxTokens,
  double? temperature,
  Map<String, dynamic>? responseFormat,
}) {
  return {
    'model': model,
    'messages': messages,
    'stream': stream,
    if (stream && includeStreamOptions)
      'stream_options': {'include_usage': true},
    if (disableThinking) 'thinking': {'type': 'disabled'},
    if (maxTokens != null && maxTokens > 0) 'max_tokens': maxTokens,
    'temperature': ?temperature,
    if (responseFormat != null && responseFormat.isNotEmpty)
      'response_format': responseFormat,
    if (tools != null && tools.isNotEmpty) ...{
      'tools': tools,
      'tool_choice': 'auto',
    },
  };
}

String redactAiError(String message, {String? apiKey}) {
  if (apiKey != null && apiKey.isNotEmpty) {
    message = message.replaceAll(apiKey, '***');
  }
  return message.replaceAll(RegExp(r'sk-[A-Za-z0-9_\-]+'), 'sk-***');
}

String publicAiError(int status, String body, {String? apiKey}) {
  String message = '云端模型请求失败 (HTTP $status)';
  try {
    final json = jsonDecode(body);
    if (json is Map &&
        json['error'] is Map &&
        json['error']['message'] != null) {
      message = '${json['error']['message']}';
    }
  } on Object {
    if (body.trim().isNotEmpty && body.length < 180 && !body.contains('sk-')) {
      message = body.trim();
    }
  }
  if (status == 401) return 'API Key 无效或已过期，请在设置中检查后重试';
  if (status == 402) return 'DeepSeek 账户余额不足，请充值后重试';
  if (status == 429) return '请求过于频繁或触发限流，请稍后重试';
  if (status >= 500 && status < 600) {
    return '云端模型服务暂时繁忙 (HTTP $status)，请稍后重试';
  }
  return redactAiError(message, apiKey: apiKey);
}
