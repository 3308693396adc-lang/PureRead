import 'dart:convert';

/// Streaming and batch filter that strips any residual `<think>...</think>`
/// reasoning blocks and ChatML stop artifacts so local Qwen models strictly
/// output clean body text.
class ThinkTagStreamFilter {
  static const _openTag = '<think>';
  static const _closeTag = '</think>';
  static const _stopMarkers = <String>[
    '<|im_end|>',
    '<|endoftext|>',
    '<|im_start|>',
  ];

  bool _insideThink = false;
  bool _leadingTrimPending = true;
  String _pending = '';

  /// Feeds a streamed token/chunk and returns only clean body text safe to emit.
  String add(String chunk) {
    if (chunk.isEmpty) return '';
    _pending += chunk;
    final out = StringBuffer();

    while (_pending.isNotEmpty) {
      final lower = _pending.toLowerCase();
      if (_insideThink) {
        final closeIdx = lower.indexOf(_closeTag);
        if (closeIdx >= 0) {
          _pending = _pending.substring(closeIdx + _closeTag.length);
          _insideThink = false;
          _leadingTrimPending = true;
          continue;
        }
        // Keep only the tail that could be a partial `</think>` tag.
        final keep = _longestSuffixMatchingPrefix(lower, _closeTag);
        _pending = keep > 0
            ? _pending.substring(_pending.length - keep)
            : '';
        break;
      }

      // Check for stop markers first and strip them cleanly.
      var matchedStop = false;
      for (final marker in _stopMarkers) {
        final idx = lower.indexOf(marker);
        if (idx >= 0) {
          if (idx > 0) {
            _writeFiltered(out, _pending.substring(0, idx));
          }
          _pending = _pending.substring(idx + marker.length);
          matchedStop = true;
          break;
        }
      }
      if (matchedStop) continue;

      final openIdx = lower.indexOf(_openTag);
      if (openIdx >= 0) {
        if (openIdx > 0) {
          _writeFiltered(out, _pending.substring(0, openIdx));
        }
        _pending = _pending.substring(openIdx + _openTag.length);
        _insideThink = true;
        continue;
      }

      // Also strip stray closing `</think>` if a prefilled prompt started inside
      // an empty thinking tag.
      final strayCloseIdx = lower.indexOf(_closeTag);
      if (strayCloseIdx >= 0) {
        if (strayCloseIdx > 0) {
          _writeFiltered(out, _pending.substring(0, strayCloseIdx));
        }
        _pending = _pending.substring(strayCloseIdx + _closeTag.length);
        _leadingTrimPending = true;
        continue;
      }

      // Hold back any suffix that might start `<think>`, `</think>`, or stop tags.
      var hold = _longestSuffixMatchingPrefix(lower, _openTag);
      final holdClose = _longestSuffixMatchingPrefix(lower, _closeTag);
      if (holdClose > hold) hold = holdClose;
      for (final marker in _stopMarkers) {
        final h = _longestSuffixMatchingPrefix(lower, marker);
        if (h > hold) hold = h;
      }

      final emitLen = _pending.length - hold;
      if (emitLen > 0) {
        _writeFiltered(out, _pending.substring(0, emitLen));
        _pending = _pending.substring(emitLen);
      }
      break;
    }

    return out.toString();
  }

  /// Flushes any buffered non-thinking characters at stream end.
  String flush() {
    if (_insideThink) {
      _pending = '';
      return '';
    }
    final out = StringBuffer();
    if (_pending.isNotEmpty) {
      _writeFiltered(out, _pending);
      _pending = '';
    }
    return out.toString();
  }

  void _writeFiltered(StringBuffer out, String text) {
    var segment = text;
    if (_leadingTrimPending) {
      segment = segment.trimLeft();
      if (segment.isEmpty) return;
      _leadingTrimPending = false;
    }
    out.write(segment);
  }

  static int _longestSuffixMatchingPrefix(String haystack, String needle) {
    final maxLen =
        haystack.length < needle.length - 1 ? haystack.length : needle.length - 1;
    for (var len = maxLen; len > 0; len--) {
      if (haystack.endsWith(needle.substring(0, len))) {
        return len;
      }
    }
    return 0;
  }

  /// Non-streaming helper that removes complete and unclosed `<think>` blocks
  /// plus ChatML stop markers.
  static String stripThinkBlocks(String raw) {
    if (raw.isEmpty) return '';
    var text = raw;
    // Remove complete `<think>...</think>` blocks (multiline, case-insensitive).
    text = text.replaceAll(
      RegExp(r'<think>[\s\S]*?</think>', caseSensitive: false),
      '',
    );
    // Remove unclosed trailing `<think>...` block if cut off by token limit.
    text = text.replaceAll(
      RegExp(r'<think>[\s\S]*$', caseSensitive: false),
      '',
    );
    // Remove any stray `</think>` closing tag.
    text = text.replaceAll(
      RegExp(r'</think>', caseSensitive: false),
      '',
    );
    for (final marker in _stopMarkers) {
      text = text.replaceAll(marker, '');
    }
    return text.trim();
  }
}

/// Fault-tolerant JSON repair and text-degradation parser specifically designed
/// so compact local models (Qwen3-0.6B / Qwen3-4B) never crash extraction,
/// Feynman self-check, or quiz generation when formatting slips slightly.
abstract final class LenientLlmJsonParser {
  /// Attempts to decode a JSON object (`Map<String, dynamic>`) from [raw].
  /// Handles `<think>` blocks, Markdown code fences, trailing commas, unescaped
  /// newlines inside strings, single-quoted keys/values, and truncated outputs.
  static Map<String, dynamic>? tryDecodeObject(String raw) {
    final cleaned = _stripFences(ThinkTagStreamFilter.stripThinkBlocks(raw));
    if (cleaned.isEmpty) return null;

    // Pass 1: direct decode.
    final direct = _tryMapDecode(cleaned);
    if (direct != null) return direct;

    // Pass 2: extract outermost `{ ... }` slice and decode directly.
    final slice = _extractBraceSlice(cleaned);
    if (slice != null) {
      final sliced = _tryMapDecode(slice);
      if (sliced != null) return sliced;

      // Pass 3: repair common small-model syntax flaws.
      final repaired = repairJsonText(slice);
      final decodedRepaired = _tryMapDecode(repaired);
      if (decodedRepaired != null) return decodedRepaired;

      // Pass 4: close truncated structures (e.g. cut off mid-array/object).
      final closed = _closeTruncatedJson(repaired);
      final decodedClosed = _tryMapDecode(closed);
      if (decodedClosed != null) return decodedClosed;
    }

    // Pass 5: handle output that starts with `{` but never had a closing `}`.
    final firstBrace = cleaned.indexOf('{');
    if (firstBrace >= 0) {
      final tail = repairJsonText(cleaned.substring(firstBrace));
      final closed = _closeTruncatedJson(tail);
      final decodedClosed = _tryMapDecode(closed);
      if (decodedClosed != null) return decodedClosed;
    }

    // Pass 6: if model returned a bare JSON array `[...]`, wrap it so callers
    // expecting `knowledge_points` / `questions` can still read it.
    final firstBracket = cleaned.indexOf('[');
    if (firstBracket >= 0) {
      final candidate = repairJsonText(cleaned.substring(firstBracket));
      final closed = _closeTruncatedJson(candidate);
      try {
        final decoded = jsonDecode(closed);
        if (decoded is List) {
          return {'items': decoded};
        }
      } catch (_) {}
    }

    return null;
  }

  /// Applies safe syntactic repairs without corrupting valid string content:
  /// - Normalizes smart quotes ONLY outside JSON strings (never breaks Chinese
  ///   quotation marks `“...”` inside string values!)
  /// - Escapes bare newlines/tabs and stray unescaped `"` inside double-quoted strings
  /// - Converts Python-style single-quoted JSON keys/values when valid
  /// - Strips trailing commas before `}` or `]`
  /// - Strips `//` line comments outside strings
  static String repairJsonText(String input) {
    var text = input.trim();
    if (text.isEmpty) return text;
    // Strip BOM & zero-width spaces.
    text = text.replaceAll(RegExp(r'[\uFEFF\u200B-\u200D]'), '');

    bool looksLikeStringCloser(int quoteIdx) {
      var j = quoteIdx + 1;
      while (j < text.length) {
        final c = text[j];
        if (c == ' ' || c == '\t' || c == '\r' || c == '\n') {
          j++;
          continue;
        }
        return c == ',' || c == '}' || c == ']' || c == ':';
      }
      return true;
    }

    // Walk character by character to sanitize string internals and strip
    // comments & single-quoted JSON tokens cleanly without touching Chinese
    // curly quotes inside valid double-quoted strings.
    final out = StringBuffer();
    var inDouble = false;
    var inSingle = false;
    var escaped = false;

    for (var i = 0; i < text.length; i++) {
      final ch = text[i];

      if (inDouble) {
        if (escaped) {
          // Ensure only valid JSON escape characters follow `\`.
          if (_isValidJsonEscapeChar(ch)) {
            out.write('\\');
            out.write(ch);
          } else {
            out.write('\\\\');
            out.write(ch);
          }
          escaped = false;
          continue;
        }
        if (ch == '\\') {
          escaped = true;
          continue;
        }
        if (ch == '"') {
          if (looksLikeStringCloser(i)) {
            inDouble = false;
            out.write(ch);
          } else {
            // Unescaped ASCII quote inside a string value (e.g. "患者称"胸痛"")
            out.write(r'\"');
          }
          continue;
        }
        if (ch == '\n') {
          out.write(r'\n');
          continue;
        }
        if (ch == '\r') {
          continue;
        }
        if (ch == '\t') {
          out.write(r'\t');
          continue;
        }
        out.write(ch);
        continue;
      }

      if (inSingle) {
        if (escaped) {
          if (ch == "'") {
            out.write("'");
          } else if (_isValidJsonEscapeChar(ch)) {
            out.write('\\');
            out.write(ch);
          } else {
            out.write(ch);
          }
          escaped = false;
          continue;
        }
        if (ch == '\\') {
          escaped = true;
          continue;
        }
        if (ch == "'" || ch == '’') {
          inSingle = false;
          out.write('"');
          continue;
        }
        if (ch == '"') {
          out.write(r'\"');
          continue;
        }
        if (ch == '\n') {
          out.write(r'\n');
          continue;
        }
        if (ch == '\r') continue;
        if (ch == '\t') {
          out.write(r'\t');
          continue;
        }
        out.write(ch);
        continue;
      }

      // Outside any string.
      if (ch == '/' && i + 1 < text.length && text[i + 1] == '/') {
        // Skip single-line comment until newline.
        while (i < text.length && text[i] != '\n') {
          i++;
        }
        continue;
      }
      if (ch == '"' || ch == '“' || ch == '”') {
        inDouble = true;
        out.write('"');
        continue;
      }
      if (ch == "'" || ch == '‘' || ch == '’') {
        inSingle = true;
        out.write('"');
        continue;
      }
      out.write(ch);
    }

    if (escaped) {
      out.write(r'\\');
    }
    if (inDouble || inSingle) {
      out.write('"');
    }

    var repaired = out.toString();
    // Quote simple unquoted keys like `{title: "foo"}` -> `{"title": "foo"}`.
    repaired = repaired.replaceAllMapped(
      RegExp(r'([{,]\s*)([A-Za-z_][A-Za-z0-9_]*)(\s*:)'),
      (m) => '${m[1]}"${m[2]}"${m[3]}',
    );
    // Normalize Python literals `True`/`False`/`None` outside strings.
    repaired = repaired
        .replaceAllMapped(
          RegExp(r'(:\s*)True(\s*[,}\]])'),
          (m) => '${m[1]}true${m[2]}',
        )
        .replaceAllMapped(
          RegExp(r'(:\s*)False(\s*[,}\]])'),
          (m) => '${m[1]}false${m[2]}',
        )
        .replaceAllMapped(
          RegExp(r'(:\s*)None(\s*[,}\]])'),
          (m) => '${m[1]}null${m[2]}',
        );
    // Remove trailing commas before `}` or `]` (repeat for nested structures).
    for (var pass = 0; pass < 3; pass++) {
      final next = repaired.replaceAllMapped(
        RegExp(r',\s*([}\]])'),
        (m) => m[1]!,
      );
      if (next == repaired) break;
      repaired = next;
    }
    return repaired;
  }

  /// Degrades non-JSON or malformed small-model knowledge extraction output
  /// into a valid `knowledge_points` map so useful points are still rendered
  /// instead of crashing or showing an empty error screen.
  static Map<String, dynamic>? parseOrDegradeKnowledgeExtraction(
    String raw, {
    required int defaultPage,
    String fallbackTitlePrefix = '知识点',
  }) {
    final decoded = tryDecodeObject(raw);
    if (decoded != null) {
      final rawList = _extractKnowledgePointList(decoded);
      if (rawList.isNotEmpty) {
        final normalized = _normalizeKnowledgePointItems(
          rawList,
          defaultPage: defaultPage,
          fallbackTitlePrefix: fallbackTitlePrefix,
        );
        if (normalized.isNotEmpty) {
          return {
            'knowledge_points': normalized,
            'relations': decoded['relations'] is List
                ? decoded['relations']
                : const <Object?>[],
            'tables': decoded['tables'] is List
                ? decoded['tables']
                : const <Object?>[],
            'figures': decoded['figures'] is List
                ? decoded['figures']
                : const <Object?>[],
          };
        }
      }
    }

    // Object-level JSON salvage: when outer JSON is truncated mid-array or has a
    // malformed tail, recover every complete `{...}` knowledge-point object intact.
    final salvaged = _salvageKnowledgePointObjects(
      raw,
      defaultPage: defaultPage,
      fallbackTitlePrefix: fallbackTitlePrefix,
    );
    if (salvaged.isNotEmpty) {
      return {
        'knowledge_points': salvaged,
        'relations': const <Object?>[],
        'tables': const <Object?>[],
        'figures': const <Object?>[],
      };
    }

    // Text degradation fallback: extract bullet points, numbered items, or
    // Markdown headings from plain-text output so nothing useful is lost.
    var cleanText = _stripFences(ThinkTagStreamFilter.stripThinkBlocks(raw));
    // 兜底：若模型把整段 JSON 或要点意外包进了未闭合 `<think>` 块，尝试剥离标签本身后挽救
    if (cleanText.length < 8 && raw.trim().length >= 16) {
      final rawWithoutTags = _stripFences(
        raw
            .replaceAll(RegExp(r'</?think>', caseSensitive: false), '')
            .replaceAll('<|im_end|>', '')
            .replaceAll('<|endoftext|>', '')
            .trim(),
      );
      if (rawWithoutTags.length >= 8) {
        final rescuedFromThink = _salvageKnowledgePointObjects(
          rawWithoutTags,
          defaultPage: defaultPage,
          fallbackTitlePrefix: fallbackTitlePrefix,
        );
        if (rescuedFromThink.isNotEmpty) {
          return {
            'knowledge_points': rescuedFromThink,
            'relations': const <Object?>[],
            'tables': const <Object?>[],
            'figures': const <Object?>[],
          };
        }
        cleanText = rawWithoutTags;
      }
    }
    if (cleanText.length < 8) return null;

    final degradedPoints = _extractPointsFromPlainText(
      cleanText,
      defaultPage: defaultPage,
      fallbackTitlePrefix: fallbackTitlePrefix,
    );
    if (degradedPoints.isEmpty) return null;

    return {
      'knowledge_points': degradedPoints,
      'relations': const <Object?>[],
      'tables': const <Object?>[],
      'figures': const <Object?>[],
      '_degraded': true,
    };
  }

  static const _kpListKeys = [
    'knowledge_points',
    'knowledgePoints',
    'key_points',
    'keyPoints',
    'points',
    'items',
    'keypoints',
    '知识点',
    '要点',
    '核心知识点',
  ];

  static List<Object?> _extractKnowledgePointList(
    Map<String, dynamic> decoded, {
    int depth = 0,
  }) {
    if (depth > 4) return const [];
    for (final k in _kpListKeys) {
      final v = decoded[k];
      if (v is List && v.isNotEmpty) {
        return v;
      }
    }
    // Check nested maps (`data`, `result`, `chapter`, etc.) or arrays of section objects.
    final collected = <Object?>[];
    for (final value in decoded.values) {
      if (value is Map) {
        final nested = _extractKnowledgePointList(
          Map<String, dynamic>.from(value),
          depth: depth + 1,
        );
        if (nested.isNotEmpty) collected.addAll(nested);
      } else if (value is List) {
        for (final elem in value) {
          if (elem is Map) {
            final map = Map<String, dynamic>.from(elem);
            if (_looksLikeKnowledgePointMap(map)) {
              collected.add(map);
            } else {
              final nested = _extractKnowledgePointList(map, depth: depth + 1);
              if (nested.isNotEmpty) collected.addAll(nested);
            }
          }
        }
      }
    }
    return collected;
  }

  static bool _looksLikeKnowledgePointMap(Map<String, dynamic> map) {
    return map.containsKey('title') ||
        map.containsKey('summary') ||
        map.containsKey('content') ||
        map.containsKey('description') ||
        map.containsKey('source_text') ||
        map.containsKey('quote') ||
        map.containsKey('核心结论') ||
        map.containsKey('标题');
  }

  static List<Map<String, dynamic>> _normalizeKnowledgePointItems(
    List<Object?> rawList, {
    required int defaultPage,
    required String fallbackTitlePrefix,
  }) {
    final normalized = <Map<String, dynamic>>[];
    for (var i = 0; i < rawList.length; i++) {
      final item = rawList[i];
      if (item is Map) {
        final map = Map<String, dynamic>.from(item);
        final title =
            '${map['title'] ?? map['name'] ?? map['concept'] ?? map['point'] ?? map['标题'] ?? ''}'
                .trim();
        final summary =
            '${map['summary'] ?? map['description'] ?? map['content'] ?? map['explanation'] ?? map['detail'] ?? map['核心结论'] ?? map['内容'] ?? ''}'
                .trim();
        final sourceText =
            '${map['source_text'] ?? map['sourceText'] ?? map['quote'] ?? map['evidence'] ?? map['原文'] ?? ''}'
                .trim();
        if (title.isEmpty && summary.isEmpty && sourceText.isEmpty) {
          continue;
        }
        final rawTags = map['tags'] ?? map['tag'] ?? map['标签'];
        final tags = rawTags is List
            ? rawTags
                  .map((e) => '$e'.trim())
                  .where((e) => e.isNotEmpty)
                  .toList()
            : (rawTags is String && rawTags.trim().isNotEmpty
                  ? rawTags
                        .split(RegExp(r'[,，、;；]'))
                        .map((e) => e.trim())
                        .where((e) => e.isNotEmpty)
                        .toList()
                  : const <String>[]);
        normalized.add({
          'key': '${map['key'] ?? 'kp${normalized.length + 1}'}',
          'title': title.isNotEmpty
              ? title
              : _deriveTitle(
                  summary.isNotEmpty ? summary : sourceText,
                  fallback: '$fallbackTitlePrefix ${normalized.length + 1}',
                ),
          'page': _parseFlexiblePage(
            map['page'] ??
                map['physicalPage'] ??
                map['physical_page'] ??
                map['页码'],
            fallback: defaultPage,
          ),
          'summary': summary.isNotEmpty ? summary : sourceText,
          'source_text': sourceText,
          'tags': tags,
        });
      } else if (item is String && item.trim().length >= 4) {
        final text = item.trim();
        normalized.add({
          'key': 'kp${normalized.length + 1}',
          'title': _deriveTitle(
            text,
            fallback: '$fallbackTitlePrefix ${normalized.length + 1}',
          ),
          'page': _extractMentionedPage(text) ?? defaultPage,
          'summary': text,
          'source_text': '',
          'tags': const <String>[],
        });
      }
    }
    return normalized;
  }

  /// Scans raw model output for individual balanced `{ ... }` objects that look
  /// like knowledge points, recovering intact items even when the outer array
  /// was cut off mid-item by a token limit or network drop.
  static List<Map<String, dynamic>> _salvageKnowledgePointObjects(
    String raw, {
    required int defaultPage,
    required String fallbackTitlePrefix,
  }) {
    final cleaned = _stripFences(ThinkTagStreamFilter.stripThinkBlocks(raw));
    if (!cleaned.contains('{')) return const [];

    final objects = <Map<String, dynamic>>[];
    var i = 0;
    while (i < cleaned.length) {
      if (cleaned[i] != '{') {
        i++;
        continue;
      }
      var depth = 0;
      var inString = false;
      var escaped = false;
      var end = -1;
      for (var j = i; j < cleaned.length; j++) {
        final ch = cleaned[j];
        if (inString) {
          if (escaped) {
            escaped = false;
          } else if (ch == '\\') {
            escaped = true;
          } else if (ch == '"') {
            inString = false;
          }
          continue;
        }
        if (ch == '"') {
          inString = true;
        } else if (ch == '{') {
          depth++;
        } else if (ch == '}') {
          depth--;
          if (depth == 0) {
            end = j;
            break;
          }
        }
      }
      if (end < 0) {
        // Outer wrapper `{` was truncated before its closing `}`; step past it
        // so intact inner `{...}` knowledge-point objects can still be salvaged.
        i++;
        continue;
      }
      final snippet = cleaned.substring(i, end + 1);
      // Skip wrapper objects containing nested arrays so we descend into leaf items.
      final hasInnerArray = snippet.contains('[');
      final parsed =
          _tryMapDecode(snippet) ?? _tryMapDecode(repairJsonText(snippet));
      if (parsed != null) {
        if (_looksLikeKnowledgePointMap(parsed) &&
            !parsed.containsKey('knowledge_points')) {
          objects.add(parsed);
          i = end + 1;
          continue;
        }
        if (hasInnerArray) {
          final inner = _extractKnowledgePointList(parsed);
          if (inner.isNotEmpty) {
            return _normalizeKnowledgePointItems(
              inner,
              defaultPage: defaultPage,
              fallbackTitlePrefix: fallbackTitlePrefix,
            );
          }
        }
      }
      i++;
    }

    if (objects.isEmpty) return const [];
    return _normalizeKnowledgePointItems(
      objects,
      defaultPage: defaultPage,
      fallbackTitlePrefix: fallbackTitlePrefix,
    );
  }

  /// Parses or gracefully degrades Feynman chapter assessment output.
  static Map<String, dynamic> parseOrDegradeAssessment(String raw) {
    final decoded = tryDecodeObject(raw);
    if (decoded != null) {
      return decoded;
    }
    final clean = _stripFences(ThinkTagStreamFilter.stripThinkBlocks(raw));
    final lower = clean.toLowerCase();
    final looksPassed = (lower.contains('pass') ||
            clean.contains('通过') ||
            clean.contains('已掌握')) &&
        !clean.contains('未通过') &&
        !clean.contains('不通过') &&
        !clean.contains('硬伤') &&
        !clean.contains('遗漏');
    final missing = <String>[];
    for (final line in clean.split('\n')) {
      final trimmed = line.trim().replaceFirst(RegExp(r'^[-*•\d.\s、]+'), '');
      if (trimmed.length >= 6 &&
          trimmed.length <= 120 &&
          (trimmed.contains('遗漏') ||
              trimmed.contains('缺少') ||
              trimmed.contains('补充') ||
              trimmed.contains('错误'))) {
        missing.add(trimmed);
        if (missing.length >= 4) break;
      }
    }
    final firstParagraph = clean
        .split('\n')
        .map((e) => e.trim())
        .firstWhere((e) => e.isNotEmpty, orElse: () => '本地模型已完成复盘核验。');
    return {
      'hardErrors': const <Object?>[],
      'missingPoints': looksPassed ? const <String>[] : missing,
      'verdict': looksPassed ? 'pass' : 'needs_work',
      'briefNote': firstParagraph.length > 140
          ? '${firstParagraph.substring(0, 140)}…'
          : firstParagraph,
    };
  }

  /// Parses or gracefully degrades quiz output (accepting JSON or plain text
  /// `1. 题干 / A. / B. / C. / D. / 答案: A` emitted by compact models).
  static Map<String, dynamic>? parseOrDegradeQuiz(
    String raw, {
    required int defaultPage,
  }) {
    final decoded = tryDecodeObject(raw);
    if (decoded != null) {
      final list = decoded['questions'] ?? decoded['items'];
      if (list is List && list.isNotEmpty) {
        return {'questions': list};
      }
    }

    // Plain-text fallback parser for numbered multiple-choice blocks.
    final clean = _stripFences(ThinkTagStreamFilter.stripThinkBlocks(raw));
    if (clean.isEmpty) return null;
    final questions = <Map<String, dynamic>>[];
    final blocks = clean.split(RegExp(r'\n(?=\s*(?:\d+[\.、\)）]|第\d+题))'));
    for (final block in blocks) {
      final lines = block
          .split('\n')
          .map((l) => l.trim())
          .where((l) => l.isNotEmpty)
          .toList();
      if (lines.length < 3) continue;
      final stem = lines.first
          .replaceFirst(RegExp(r'^(?:\d+[\.、\)）]\s*|第\d+题[:：]?\s*)'), '')
          .trim();
      if (stem.length < 4) continue;
      final options = <String>[];
      var answerIndex = 0;
      var explanation = '';
      for (final line in lines.skip(1)) {
        final optMatch = RegExp(
          r'^(?:[A-Da-d]|[（(][A-Da-d][）)])[\.、:：\s]+(.+)$',
        ).firstMatch(line);
        if (optMatch != null) {
          options.add(optMatch.group(1)!.trim());
          continue;
        }
        final ansMatch = RegExp(
          r'(?:答案|正确答案|answer)[:：\s]*([A-Da-d]|正确|错误)',
          caseSensitive: false,
        ).firstMatch(line);
        if (ansMatch != null) {
          final token = ansMatch.group(1)!.toUpperCase();
          answerIndex = switch (token) {
            'A' || '正确' => 0,
            'B' || '错误' => 1,
            'C' => 2,
            'D' => 3,
            _ => 0,
          };
          continue;
        }
        final expMatch = RegExp(r'^(?:解析|依据|说明)[:：\s]*(.+)$').firstMatch(line);
        if (expMatch != null) {
          explanation = expMatch.group(1)!.trim();
        }
      }
      if (options.length >= 2) {
        questions.add({
          'type': options.length == 2 ? 'true_false' : 'single',
          'stem': stem,
          'options': options,
          'answerIndex': answerIndex.clamp(0, options.length - 1),
          'explanation': explanation.isNotEmpty ? explanation : '请核对本章原文内容。',
          'page': defaultPage,
          'quote': '',
          'weakTag': _deriveTitle(stem, fallback: '章节考点'),
        });
      }
    }
    if (questions.isEmpty) return null;
    return {'questions': questions};
  }

  static List<Map<String, dynamic>> _extractPointsFromPlainText(
    String text, {
    required int defaultPage,
    required String fallbackTitlePrefix,
  }) {
    final result = <Map<String, dynamic>>[];
    final lines = text.split('\n');
    final bufferTitle = StringBuffer();
    final bufferBody = StringBuffer();

    void flush() {
      final title = bufferTitle.toString().trim();
      final body = bufferBody.toString().trim();
      bufferTitle.clear();
      bufferBody.clear();
      if (title.isEmpty && body.isEmpty) return;
      final effectiveSummary = body.isNotEmpty ? body : title;
      if (effectiveSummary.length < 4) return;
      final idx = result.length + 1;
      result.add({
        'key': 'kp$idx',
        'title': title.isNotEmpty
            ? _trimTitle(title)
            : _deriveTitle(effectiveSummary,
                fallback: '$fallbackTitlePrefix $idx'),
        'page': _extractMentionedPage(effectiveSummary) ?? defaultPage,
        'summary': effectiveSummary,
        'source_text': '',
        'tags': const <String>['本地模型提炼'],
      });
    }

    final bulletRe = RegExp(
      r'^(?:#{1,4}\s+|[-*•]\s+|\d+[\.、\)）]\s+|\*\*[^*]+\*\*[:：]?\s*)',
    );

    for (final rawLine in lines) {
      final line = rawLine.trim();
      if (line.isEmpty) {
        if (bufferTitle.isNotEmpty || bufferBody.isNotEmpty) flush();
        continue;
      }
      // Skip obvious JSON structural noise lines when JSON was completely broken.
      if (line == '{' ||
          line == '}' ||
          line == '[' ||
          line == ']' ||
          line == '},' ||
          line == '],' ||
          RegExp(r'^"(?:knowledge_points|tags|page)"\s*:').hasMatch(line)) {
        continue;
      }
      if (bulletRe.hasMatch(line)) {
        flush();
        final stripped = line
            .replaceFirst(RegExp(r'^(?:#{1,4}\s+|[-*•]\s+|\d+[\.、\)）]\s+)'), '')
            .replaceAll('**', '')
            .trim();
        final colonIdx = _findTitleSeparator(stripped);
        if (colonIdx > 0 && colonIdx <= 36) {
          bufferTitle.write(stripped.substring(0, colonIdx).trim());
          bufferBody.write(stripped.substring(colonIdx + 1).trim());
        } else {
          bufferTitle.write(_deriveTitle(stripped,
              fallback: '$fallbackTitlePrefix ${result.length + 1}'));
          bufferBody.write(stripped);
        }
      } else {
        if (bufferBody.isNotEmpty) bufferBody.write('\n');
        bufferBody.write(line.replaceAll('**', ''));
      }
    }
    flush();

    // If the model emitted one cohesive prose paragraph without bullets, keep it
    // as a single knowledge point so the user still sees the extracted content.
    if (result.isEmpty) {
      final compact = text.replaceAll(RegExp(r'\s+'), ' ').trim();
      if (compact.length >= 8) {
        result.add({
          'key': 'kp1',
          'title': _deriveTitle(compact, fallback: '$fallbackTitlePrefix 1'),
          'page': _extractMentionedPage(compact) ?? defaultPage,
          'summary': compact.length > 600
              ? '${compact.substring(0, 600)}…'
              : compact,
          'source_text': '',
          'tags': const <String>['本地模型提炼'],
        });
      }
    }

    return result.take(48).toList();
  }

  static int _findTitleSeparator(String text) {
    final zhColon = text.indexOf('：');
    final enColon = text.indexOf(':');
    if (zhColon > 0 && enColon > 0) {
      return zhColon < enColon ? zhColon : enColon;
    }
    return zhColon > 0 ? zhColon : enColon;
  }

  static int _parseFlexiblePage(Object? raw, {required int fallback}) {
    if (raw is int) return raw > 0 ? raw : fallback;
    if (raw is num) {
      final v = raw.round();
      return v > 0 ? v : fallback;
    }
    if (raw is String) {
      final trimmed = raw.trim();
      final direct = int.tryParse(trimmed);
      if (direct != null && direct > 0) return direct;
      final match = RegExp(r'\d{1,5}').firstMatch(trimmed);
      if (match != null) {
        final parsed = int.tryParse(match.group(0)!);
        if (parsed != null && parsed > 0) return parsed;
      }
    }
    return fallback;
  }

  static int? _extractMentionedPage(String text) {
    final m = RegExp(r'(?:第\s*(\d{1,4})\s*页|[Pp]\.?\s*(\d{1,4}))').firstMatch(text);
    if (m == null) return null;
    final raw = m.group(1) ?? m.group(2);
    final parsed = int.tryParse(raw ?? '');
    return parsed != null && parsed > 0 ? parsed : null;
  }

  static String _trimTitle(String raw) {
    final clean = raw.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (clean.length <= 36) return clean;
    return '${clean.substring(0, 36)}…';
  }

  static String _deriveTitle(String body, {required String fallback}) {
    final firstLine = body
        .split(RegExp(r'[。！？；\n]'))
        .map((s) => s.trim())
        .firstWhere((s) => s.length >= 2, orElse: () => '');
    if (firstLine.isEmpty) return fallback;
    return _trimTitle(firstLine);
  }

  static String _stripFences(String raw) {
    var text = raw.trim();
    final fenceMatch = RegExp(
      r'```(?:json|JSON)?\s*([\s\S]*?)```',
    ).firstMatch(text);
    if (fenceMatch != null && (fenceMatch.group(1)?.trim().isNotEmpty ?? false)) {
      return fenceMatch.group(1)!.trim();
    }
    if (text.startsWith('```')) {
      text = text.replaceFirst(RegExp(r'^```[a-zA-Z]*\s*'), '');
      final end = text.lastIndexOf('```');
      if (end >= 0) text = text.substring(0, end);
    }
    return text.trim();
  }

  static String? _extractBraceSlice(String text) {
    final start = text.indexOf('{');
    final end = text.lastIndexOf('}');
    if (start < 0 || end <= start) return null;
    return text.substring(start, end + 1);
  }

  static Map<String, dynamic>? _tryMapDecode(String text) {
    try {
      final value = jsonDecode(text);
      if (value is Map) return Map<String, dynamic>.from(value);
    } catch (_) {}
    return null;
  }

  static bool _isValidJsonEscapeChar(String ch) =>
      ch == '"' ||
      ch == '\\' ||
      ch == '/' ||
      ch == 'b' ||
      ch == 'f' ||
      ch == 'n' ||
      ch == 'r' ||
      ch == 't' ||
      ch == 'u';

  /// Closes unclosed `[` / `{` brackets for truncated model outputs while
  /// trimming incomplete trailing key/value fragments.
  static String _closeTruncatedJson(String input) {
    var text = input.trimRight();
    if (text.isEmpty) return text;
    // Drop dangling trailing commas or colons left by truncation.
    text = text.replaceFirst(RegExp(r'[,:\s]+$'), '');

    final stack = <String>[];
    var inString = false;
    var escaped = false;
    for (var i = 0; i < text.length; i++) {
      final ch = text[i];
      if (inString) {
        if (escaped) {
          escaped = false;
        } else if (ch == '\\') {
          escaped = true;
        } else if (ch == '"') {
          inString = false;
        }
        continue;
      }
      if (ch == '"') {
        inString = true;
      } else if (ch == '{') {
        stack.add('}');
      } else if (ch == '[') {
        stack.add(']');
      } else if (ch == '}' || ch == ']') {
        if (stack.isNotEmpty && stack.last == ch) {
          stack.removeLast();
        }
      }
    }

    final buf = StringBuffer(text);
    if (inString) buf.write('"');
    // Remove dangling key without value before closing object.
    var candidate = buf.toString();
    candidate = candidate.replaceFirst(RegExp(r',\s*"[^"]*"\s*$'), '');
    candidate = candidate.replaceFirst(RegExp(r',\s*$'), '');
    final closed = StringBuffer(candidate);
    for (var i = stack.length - 1; i >= 0; i--) {
      closed.write(stack[i]);
    }
    return closed.toString().replaceAllMapped(
      RegExp(r',\s*([}\]])'),
      (m) => m[1]!,
    );
  }
}
