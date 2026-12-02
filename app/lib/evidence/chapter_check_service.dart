import 'dart:convert';

import '../ai/deepseek_client.dart';
import '../ai/local_llm/llm_model_registry.dart';
import '../ai/local_llm/llm_provider_router.dart';
import '../ai/local_llm/local_llm_output_sanitizer.dart';
import '../data/models.dart';
import '../data/pureread_db.dart';
import '../indexing/semantic_tagger.dart';

/// Chapter-end verification service:
/// - `[考点核验]`: generates 3–5 discipline-adaptive single-choice questions strictly
///   locked to cleaned substantive chapter paragraphs + numeric/polarity locks
///   (zero TOC/page-number/colophon junk questions).
/// - `[口述复盘]`: compares SenseVoice voice transcript (or typed recap) against
///   chapter key points & substantive source text, highlighting missing points
///   and exact source page references.
/// - Spaced review scheduling & structured Markdown `复审包` export.
class ChapterCheckService {
  ChapterCheckService({
    required this.db,
    LlmProviderRouter? router,
  }) : _router = router ?? LlmProviderRouter();

  static const _spacedIntervalsDays = [1, 3, 7, 14, 30];

  static final _junkQuestionRe = RegExp(
    r'(?:位于第\s*\d+\s*页|页码是|第几章|第几节|ISBN|出版社|目录中|本书作者|版权)',
    caseSensitive: false,
  );

  final PureReadDb db;
  final LlmProviderRouter _router;

  /// Generates 3–5 single-choice verification questions strictly grounded in
  /// cleaned substantive chapter paragraphs.
  Future<List<QuizQuestion>> generateChapterQuiz({
    required PureBook book,
    required TocNode chapter,
    required String providerModelId,
    required String cloudBaseUrl,
    required String cloudApiKey,
    required String cloudModelName,
    int count = 4,
  }) async {
    final paras = db.listParagraphsForTocNode(
      book.id,
      chapter,
      substantiveOnly: true,
    );
    if (paras.isEmpty) {
      throw StateError('本章缺少已清洗的正文段落，无法生成考点核验。');
    }

    final isLocal = LlmModelRegistry.isLocalId(providerModelId);
    final maxChars = isLocal ? 2000 : 6800;
    final contextBuf = StringBuffer();
    final combinedText = StringBuffer();
    for (final p in paras) {
      final disp = p.logicalPage > 0 ? p.logicalPage : p.physicalPage;
      final remaining = maxChars - contextBuf.length;
      if (remaining < 48) break;
      final line = '[物理P.${p.physicalPage}/逻辑P.$disp] ${p.text}\n';
      if (line.length <= remaining) {
        contextBuf.write(line);
        combinedText.writeln(p.text);
      } else {
        final allowed = (remaining - 28).clamp(24, p.text.length);
        final cut = p.text.substring(0, allowed);
        contextBuf.write('[物理P.${p.physicalPage}/逻辑P.$disp] $cut…\n');
        combinedText.writeln(cut);
        break;
      }
    }

    final numerics = SemanticTagger.extractNumericSignatures(combinedText.toString());
    final polarities = SemanticTagger.extractPolarityClauses(combinedText.toString());
    final targetCount = count.clamp(3, 5);

    final systemPrompt = '''
你是专业学科考点核验命题专家（学科：${book.discipline}）。
严格只依据提供的「已清洗本章正文」编写 $targetCount 道高质量单选题，绝对遵守以下规范：
1. 严禁出任何与目录结构、页码数字、出版信息、章节编号相关的无意义废题。
2. 结合学科特点考查核心机制、诊断阈值、剂量用法、禁忌证鉴别或临床/实务应用。
3. 严格遵守【数值签名锁】和【否定词极性锁】，所有正确选项与解析中的数值、单位、禁忌极性必须与原文 100% 一致。
4. 每题必须给出 4 个区分度清晰的选项、`answerIndex` (0-3)、简洁严谨的解析、对应的物理页码 `physicalPage` 与原书短摘录 `quote`。
5. 输出严格 JSON：
{
  "questions": [
    {
      "stem": "题干",
      "options": ["选项A", "选项B", "选项C", "选项D"],
      "answerIndex": 0,
      "explanation": "依据原书解析",
      "physicalPage": 物理页码整数,
      "quote": "原书逐字依据短句",
      "weakTag": "考点微标签"
    }
  ]
}
''';

    final userPrompt = '''
【书册: ${book.title} | 学科: ${book.discipline} | 章节: ${chapter.title}】
${numerics.isNotEmpty ? '【数值签名锁】${numerics.take(18).join('、')}\n' : ''}${polarities.isNotEmpty ? '【否定极性锁】${polarities.take(6).join('；')}\n' : ''}
已清洗本章正文：
$contextBuf
''';

    final raw = await _router.completeText(
      providerModelId: providerModelId,
      cloudBaseUrl: cloudBaseUrl,
      cloudApiKey: cloudApiKey,
      cloudModelName: cloudModelName,
      systemPrompt: systemPrompt,
      messages: [AiMessage(role: 'user', content: userPrompt)],
    );

    final parsed = LenientLlmJsonParser.parseOrDegradeQuiz(
      raw,
      defaultPage: chapter.startPage,
    );
    final rawList = (parsed?['questions'] as List?) ?? const [];
    final questions = <QuizQuestion>[];
    for (final item in rawList) {
      if (item is! Map) continue;
      final q = QuizQuestion.fromJson(Map<String, dynamic>.from(item));
      if (q.stem.length < 6 || q.options.length < 2) continue;
      if (_junkQuestionRe.hasMatch(q.stem)) continue;
      final phys = q.physicalPage.clamp(chapter.startPage, chapter.endPage);
      final logi = book.toLogicalPage(phys);
      questions.add(
        QuizQuestion(
          stem: q.stem,
          options: q.options,
          answerIndex: q.answerIndex,
          explanation: q.explanation,
          physicalPage: phys,
          logicalPage: logi > 0 ? logi : phys,
          quote: q.quote,
          weakTag: q.weakTag,
        ),
      );
    }

    if (questions.isEmpty) {
      throw StateError('本次未能解析出符合学术规范的核验题目，请切换模型后重试。');
    }
    return questions.take(5).toList(growable: false);
  }

  /// Persists completed quiz attempt, records wrong items into the review ledger,
  /// and updates chapter verification status & spaced review schedule.
  CheckRecord recordQuizSubmission({
    required PureBook book,
    required TocNode chapter,
    required List<QuizQuestion> answeredQuestions,
    required String modelId,
    required String modelLabel,
    DateTime? now,
  }) {
    final clock = now ?? DateTime.now().toUtc();
    final wrong = answeredQuestions
        .where((q) => q.isAnswered && !q.isCorrect)
        .toList(growable: false);
    final correctCount = answeredQuestions
        .where((q) => q.isAnswered && q.isCorrect)
        .length;
    final total = answeredQuestions.length;

    final record = CheckRecord(
      id: 'chk_q_${clock.microsecondsSinceEpoch}',
      bookId: book.id,
      chapterId: chapter.id,
      kind: 'quiz',
      payloadJson: jsonEncode({
        'questions': answeredQuestions.map((q) => q.toJson()).toList(),
      }),
      wrongItemsJson: jsonEncode(wrong.map((q) => q.toJson()).toList()),
      scoreCorrect: correctCount,
      scoreTotal: total,
      modelId: modelId,
      modelLabel: modelLabel,
      createdAt: clock,
    );
    db.insertCheckRecord(record);

    // Update chapter status automatically unless manually pinned, or when errors arise.
    if (wrong.isNotEmpty) {
      db.updateChapterStatus(
        chapterId: chapter.id,
        status: ChapterStatus.needsReview,
        manualOverride: false,
        nextReviewAt: clock.add(const Duration(days: 1)),
        reviewStage: 0,
      );
    } else if (total > 0) {
      final nextStage =
          (chapter.reviewStage + 1).clamp(0, _spacedIntervalsDays.length - 1);
      final intervalDays = _spacedIntervalsDays[nextStage];
      db.updateChapterStatus(
        chapterId: chapter.id,
        status: ChapterStatus.verified,
        manualOverride: false,
        nextReviewAt: clock.add(Duration(days: intervalDays)),
        reviewStage: nextStage,
      );
    }
    return record;
  }

  /// Evaluates a user's spoken (SenseVoice) or typed chapter recap against
  /// chapter key points & cleaned source text. Works both with LLM and fully offline.
  Future<OralReviewResult> evaluateOralReview({
    required PureBook book,
    required TocNode chapter,
    required String transcript,
    String? providerModelId,
    String cloudBaseUrl = '',
    String cloudApiKey = '',
    String cloudModelName = '',
    DateTime? now,
  }) async {
    final clock = now ?? DateTime.now().toUtc();
    final cleanRecap = transcript.trim();
    if (cleanRecap.isEmpty) {
      throw StateError('请先进行语音复盘或输入口述要点。');
    }

    final paras = db.listParagraphsForTocNode(
      book.id,
      chapter,
      substantiveOnly: true,
    );
    final keyPoints = chapter.keyPoints;

    OralReviewResult result;
    final canCallModel = providerModelId != null &&
        providerModelId.isNotEmpty &&
        (LlmModelRegistry.isLocalId(providerModelId) || cloudApiKey.trim().isNotEmpty);

    if (canCallModel) {
      final label = LlmModelRegistry.displayLabelFor(
        providerModelId,
        cloudModelName: cloudModelName,
      );
      final refBuf = StringBuffer();
      if (keyPoints.isNotEmpty) {
        refBuf.writeln('本章提炼核心要点：');
        for (final kp in keyPoints) {
          refBuf.writeln('- ${kp.title} [P.${kp.page}]：${kp.summary}');
        }
      }
      final isLocal = LlmModelRegistry.isLocalId(providerModelId);
      final maxRefChars = isLocal ? 1800 : 5600;
      refBuf.writeln('\n原书已清洗正文节选：');
      for (final p in paras) {
        final remaining = maxRefChars - refBuf.length;
        if (remaining < 48) break;
        final line = '[物理P.${p.physicalPage}] ${p.text}\n';
        if (line.length <= remaining) {
          refBuf.write(line);
        } else {
          final allowed = (remaining - 20).clamp(24, p.text.length);
          refBuf.write('[物理P.${p.physicalPage}] ${p.text.substring(0, allowed)}…\n');
          break;
        }
      }

      const systemPrompt = '''
你是专业学术口述复盘核验官。请将用户的口述复盘内容与本章核心要点和原书正文逐项比对，输出严格 JSON：
{
  "coveredPoints": ["用户已准确覆盖的要点"],
  "missingPoints": ["用户遗漏的关键要点（附具体内容）"],
  "corrections": [
    {"issue": "口述中数值/极性/概念偏差说明", "quote": "原书正确依据短句", "page": 物理页码整数}
  ],
  "verdict": "pass 或 needs_review",
  "briefNote": "1-2句客观克制的学术复盘小结"
}
''';
      final raw = await _router.completeText(
        providerModelId: providerModelId,
        cloudBaseUrl: cloudBaseUrl,
        cloudApiKey: cloudApiKey,
        cloudModelName: cloudModelName,
        systemPrompt: systemPrompt,
        messages: [
          AiMessage(
            role: 'user',
            content: '参考依据：\n$refBuf\n\n用户口述复盘内容：\n$cleanRecap',
          ),
        ],
      );
      final parsed = LenientLlmJsonParser.parseOrDegradeAssessment(raw);
      final covered = (parsed['coveredPoints'] is List)
          ? (parsed['coveredPoints'] as List).map((e) => '$e').toList()
          : <String>[];
      final missing = (parsed['missingPoints'] is List)
          ? (parsed['missingPoints'] as List).map((e) => '$e').toList()
          : <String>[];
      final rawCorr = (parsed['corrections'] is List)
          ? parsed['corrections'] as List
          : (parsed['hardErrors'] is List ? parsed['hardErrors'] as List : const []);
      final corrections = <({String issue, String quote, int page})>[];
      for (final c in rawCorr) {
        if (c is Map) {
          corrections.add((
            issue: '${c['issue'] ?? c['error'] ?? ''}',
            quote: '${c['quote'] ?? c['evidence'] ?? ''}',
            page: parseFlexibleInt(c['page'], fallback: chapter.startPage),
          ));
        } else if (c is String && c.trim().isNotEmpty) {
          corrections.add((issue: c.trim(), quote: '', page: chapter.startPage));
        }
      }
      final passed = '${parsed['verdict'] ?? ''}'.toLowerCase() == 'pass' &&
          corrections.isEmpty &&
          missing.isEmpty;
      result = OralReviewResult(
        transcript: cleanRecap,
        coveredPoints: covered,
        missingPoints: missing,
        corrections: corrections,
        verdictPassed: passed,
        summaryNote: '${parsed['briefNote'] ?? '已完成口述复盘对照。'}',
        modelLabel: label,
      );
    } else {
      // Deterministic offline lexical coverage fallback against chapter key points
      result = _offlineOralEvaluate(
        chapter: chapter,
        transcript: cleanRecap,
        keyPoints: keyPoints,
        paragraphs: paras,
      );
    }

    db.insertCheckRecord(
      CheckRecord(
        id: 'chk_o_${clock.microsecondsSinceEpoch}',
        bookId: book.id,
        chapterId: chapter.id,
        kind: 'oral_review',
        payloadJson: jsonEncode(result.toJson()),
        wrongItemsJson: '[]',
        scoreCorrect: result.coveredPoints.length,
        scoreTotal: result.coveredPoints.length + result.missingPoints.length,
        modelId: providerModelId ?? 'local_offline_matcher',
        modelLabel: result.modelLabel,
        createdAt: clock,
      ),
    );

    if (!result.verdictPassed) {
      db.updateChapterStatus(
        chapterId: chapter.id,
        status: ChapterStatus.needsReview,
        manualOverride: false,
        nextReviewAt: clock.add(const Duration(days: 1)),
      );
    } else {
      final nextStage =
          (chapter.reviewStage + 1).clamp(0, _spacedIntervalsDays.length - 1);
      db.updateChapterStatus(
        chapterId: chapter.id,
        status: ChapterStatus.verified,
        manualOverride: false,
        nextReviewAt: clock.add(Duration(days: _spacedIntervalsDays[nextStage])),
        reviewStage: nextStage,
      );
    }

    return result;
  }

  OralReviewResult _offlineOralEvaluate({
    required TocNode chapter,
    required String transcript,
    required List<ChapterKeyPoint> keyPoints,
    required List<ParagraphRecord> paragraphs,
  }) {
    final normRecap = transcript.toLowerCase();
    final covered = <String>[];
    final missing = <String>[];

    final targets = keyPoints.isNotEmpty
        ? keyPoints
        : paragraphs
            .take(5)
            .map(
              (p) => ChapterKeyPoint(
                title: p.text.length > 24 ? '${p.text.substring(0, 24)}…' : p.text,
                summary: p.text,
                page: p.physicalPage,
              ),
            )
            .toList();

    for (final kp in targets) {
      final keyTokens = RegExp(r'[\u4e00-\u9fff]{2}|[a-z0-9]{2,}')
          .allMatches('${kp.title} ${kp.summary}'.toLowerCase())
          .map((m) => m.group(0)!)
          .toSet();
      if (keyTokens.isEmpty) continue;
      final hits = keyTokens.where(normRecap.contains).length;
      if (hits / keyTokens.length >= 0.28 || hits >= 3) {
        covered.add('${kp.title} [P.${kp.page}]');
      } else {
        missing.add('${kp.title} [P.${kp.page}]：${kp.summary}');
      }
    }

    final passed = missing.isEmpty && covered.isNotEmpty;
    return OralReviewResult(
      transcript: transcript,
      coveredPoints: covered,
      missingPoints: missing,
      corrections: const [],
      verdictPassed: passed,
      summaryNote: passed
          ? '离线要点对照：已完整覆盖本章主要核心要点。'
          : '离线要点对照：覆盖 ${covered.length} 项，建议回看遗漏的 ${missing.length} 项原书要点。',
      modelLabel: '本地要点对照',
    );
  }

  /// Generates a clean Markdown review export packet (`复审包`) for clipboard copy.
  String buildReviewExportPacket({
    required PureBook book,
    required TocNode chapter,
  }) {
    final paras = db.listParagraphsForTocNode(book.id, chapter);
    final checks = db.listCheckRecords(book.id, chapter.id);
    final anns = db
        .listAnnotations(book.id)
        .where((a) => a.physicalPage >= chapter.startPage && a.physicalPage <= chapter.endPage)
        .toList();

    final buf = StringBuffer();
    buf.writeln('# PureRead 章节复审包');
    buf.writeln('- **书册来源**：${book.title}（${book.discipline}）');
    buf.writeln('- **章节**：${chapter.title}');
    buf.writeln(
      '- **页码范围**：物理 P.${chapter.startPage}–${chapter.endPage}'
      '${book.pageOffset != 0 ? '（逻辑 P.${book.toLogicalPage(chapter.startPage)}–${book.toLogicalPage(chapter.endPage)}）' : ''}',
    );
    buf.writeln('- **当前核验状态**：${chapter.effectiveStatus().label}');
    if (chapter.summaryModelLabel.isNotEmpty) {
      buf.writeln('- **要点提炼模型**：${chapter.summaryModelLabel}');
    }
    buf.writeln();

    if (chapter.keyPoints.isNotEmpty) {
      buf.writeln('## 一、章节核心要点骨架');
      for (var i = 0; i < chapter.keyPoints.length; i++) {
        final kp = chapter.keyPoints[i];
        buf.writeln('${i + 1}. **${kp.title}** `[P.${kp.page}]`：${kp.summary}');
        if (kp.quote.isNotEmpty) {
          buf.writeln('   > 原文依据：${kp.quote}');
        }
      }
      buf.writeln();
    }

    final wrongQuestions = <QuizQuestion>[];
    for (final c in checks.where((r) => r.kind == 'quiz')) {
      wrongQuestions.addAll(c.decodeWrongQuestions());
    }
    if (wrongQuestions.isNotEmpty) {
      buf.writeln('## 二、待复核错题清单');
      for (var i = 0; i < wrongQuestions.length; i++) {
        final q = wrongQuestions[i];
        buf.writeln('${i + 1}. ${q.stem} `[P.${q.logicalPage}]`');
        if (q.options.isNotEmpty) {
          buf.writeln('   - 正确项：${q.options[q.answerIndex]}');
        }
        buf.writeln('   - 解析：${q.explanation}');
        if (q.quote.isNotEmpty) {
          buf.writeln('   - 原文依据：${q.quote}');
        }
      }
      buf.writeln();
    }

    if (anns.isNotEmpty) {
      buf.writeln('## 三、精读批注');
      for (final a in anns) {
        buf.writeln('- `[P.${a.logicalPage > 0 ? a.logicalPage : a.physicalPage}]` ${a.note}');
        if (a.quote.isNotEmpty) {
          buf.writeln('  > ${a.quote}');
        }
      }
      buf.writeln();
    }

    buf.writeln('## 四、已清洗原书正文摘录（前 8 段）');
    for (final p in paras.take(8)) {
      final disp = p.logicalPage > 0 ? p.logicalPage : p.physicalPage;
      buf.writeln('- `[P.$disp]` ${p.text}');
    }
    return buf.toString().trim();
  }
}
