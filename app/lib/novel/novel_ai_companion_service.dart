import 'dart:math' as math;

import '../ai/deepseek_client.dart';
import '../ai/local_llm/llm_model_registry.dart';
import '../ai/local_llm/llm_provider_router.dart';
import '../ai/local_llm/local_llm_output_sanitizer.dart';
import '../data/models.dart';
import '../data/pureread_db.dart';

/// 娱乐小说防剧透伴读 AI 服务：
/// - 严格物理截断上下文至 `chapterIndex <= currentChapterIndex`（绝不向模型暴露任何后续章节，杜绝剧透）；
/// - 直接复用统一 `LlmProviderRouter`（支持 DeepSeek 云端与本地 Qwen3），零重复网络层。
class NovelAiCompanionService {
  NovelAiCompanionService({required this.db, required this.router});

  final PureReadDb db;
  final LlmProviderRouter router;

  /// 构建截至当前阅读章节为止的无剧透上下文摘要（自动控长在模型安全窗口内）。
  String buildSpoilerFreeContext({
    required PureBook book,
    required int currentChapterIndex,
    String selectedQuote = '',
    int maxChars = 7500,
  }) {
    final clampedCur = math.max(1, currentChapterIndex);
    final fromIdx = math.max(1, clampedCur - 4);
    final chapters = db.listNovelChaptersRange(
      book.id,
      fromIndex: fromIdx,
      toIndex: clampedCur,
    );

    final buf = StringBuffer();
    buf.writeln('【当前阅读书目】《${book.title}》${book.author.isNotEmpty ? '（作者：${book.author}）' : ''}');
    buf.writeln('【当前阅读进度】第 $clampedCur 章（全书共 ${book.totalPages} 章）');
    if (selectedQuote.trim().isNotEmpty) {
      buf.writeln('【读者划选片段】');
      buf.writeln(selectedQuote.trim());
    }
    buf.writeln('【已读章节正文节选（严格截止至当前章，严禁剧透后续）】');

    var remaining = maxChars;
    // 优先保证当前章完整呈现，其余预算分配给前几章用于前情与人物关系回顾，最终按章节先后正序组装。
    final blocks = <({int index, String text})>[];
    for (var i = chapters.length - 1; i >= 0 && remaining > 200; i--) {
      final ch = chapters[i];
      final isCurrent = ch.chapterIndex == clampedCur;
      final budget = isCurrent
          ? math.min(remaining, (maxChars * 0.55).round())
          : math.min(remaining, (maxChars * 0.2).round());
      final slice = ch.content.length <= budget
          ? ch.content
          : '${ch.content.substring(0, budget)}…';
      final block = '--- ${ch.title} ---\n$slice\n\n';
      remaining -= block.length;
      blocks.add((index: ch.chapterIndex, text: block));
    }
    blocks.sort((a, b) => a.index.compareTo(b.index));
    for (final b in blocks) {
      buf.write(b.text);
    }
    return buf.toString().trim();
  }

  /// 发起防剧透伴读流式问答。
  Future<String> askSpoilerFree({
    required PureBook book,
    required int currentChapterIndex,
    required String question,
    required String providerModelId,
    required String cloudBaseUrl,
    required String cloudApiKey,
    required String cloudModelName,
    String selectedQuote = '',
    List<AiMessage> history = const [],
    AiCancelToken? cancelToken,
    required void Function(String partialAnswer) onPartial,
  }) async {
    final isLocal = LlmModelRegistry.isLocalId(providerModelId);
    final resolvedModelName = LlmModelRegistry.resolveCloudApiModelName(
      providerModelId,
      configuredModelName: cloudModelName,
    );
    final contextText = buildSpoilerFreeContext(
      book: book,
      currentChapterIndex: currentChapterIndex,
      selectedQuote: selectedQuote,
      maxChars: isLocal ? 2800 : 8000,
    );

    const systemPrompt =
        '你是 PureRead 的「防剧透小说伴读助手」。\n'
        '核心铁律：\n'
        '1. 你只能基于下方提供的「截至当前阅读进度」的文本回答，绝对禁止剧透当前章节之后的任何剧情、伏笔揭晓或人物最终结局；\n'
        '2. 如果读者问到后续才会揭晓的内容，礼貌提醒“该内容在当前进度之后，为防剧透暂不展开”；\n'
        '3. 回答简洁优雅、有条理，适合静心阅读时快速扫读。';

    final messages = <AiMessage>[
      ...history,
      AiMessage(
        role: 'user',
        content: '$contextText\n\n读者提问：${question.trim()}',
      ),
    ];

    final filter = ThinkTagStreamFilter();
    final visibleBuf = StringBuffer();
    final client = router.createClientFor(providerModelId);

    try {
      await client.stream(
        baseUrl: cloudBaseUrl,
        apiKey: cloudApiKey,
        model: resolvedModelName,
        systemPrompt: systemPrompt,
        messages: messages,
        temperature: 0.45,
        maxTokens: isLocal ? 768 : 1536,
        cancelToken: cancelToken,
        onDelta: (delta) {
          if (delta.content.isNotEmpty) {
            final cleaned = filter.add(delta.content);
            if (cleaned.isNotEmpty) {
              visibleBuf.write(cleaned);
              onPartial(visibleBuf.toString());
            }
          }
        },
      );
    } finally {
      client.close();
    }
    final tail = filter.flush();
    if (tail.isNotEmpty) {
      visibleBuf.write(tail);
      onPartial(visibleBuf.toString());
    }
    return ThinkTagStreamFilter.stripThinkBlocks(visibleBuf.toString()).trim();
  }
}
