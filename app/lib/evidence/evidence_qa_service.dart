import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:pdfrx/pdfrx.dart';

import '../ai/deepseek_client.dart';
import '../ai/local_llm/llm_model_registry.dart';
import '../ai/local_llm/llm_provider_router.dart';
import '../data/models.dart';
import '../data/pureread_db.dart';
import '../indexing/semantic_tagger.dart';
import 'book_locator.dart';

/// 提问引用附件类型：书本、文档文件、图片。
enum QaAttachmentKind {
  book('book', '书本'),
  file('file', '文件'),
  image('image', '图片');

  const QaAttachmentKind(this.code, this.label);

  final String code;
  final String label;

  static QaAttachmentKind fromCode(String? code) {
    for (final kind in values) {
      if (kind.code == code) return kind;
    }
    return QaAttachmentKind.file;
  }
}

/// 工作台输入框中可挂载的单个引用项（书本 / 文件 / 图片）。
@immutable
class QaAttachment {
  const QaAttachment({
    required this.id,
    required this.kind,
    required this.title,
    this.subtitle = '',
    this.bookId,
    this.filePath,
    this.extractedText = '',
    this.imageDataUrl,
    this.previewBytes,
  });

  final String id;
  final QaAttachmentKind kind;
  final String title;
  final String subtitle;
  final String? bookId;
  final String? filePath;
  final String extractedText;
  final String? imageDataUrl;
  final Uint8List? previewBytes;

  bool get hasReadableText => extractedText.trim().isNotEmpty;
  bool get hasImageData =>
      imageDataUrl != null && imageDataUrl!.trim().isNotEmpty;

  factory QaAttachment.book(PureBook book) => QaAttachment(
    id: 'book:${book.id}',
    kind: QaAttachmentKind.book,
    title: book.title,
    subtitle: book.totalPages > 0 ? '${book.totalPages} 页' : book.discipline,
    bookId: book.id,
  );

  Map<String, dynamic> toMetaMap() => {
    'k': kind.code,
    't': title,
    if (subtitle.isNotEmpty) 's': subtitle,
    if (bookId != null && bookId!.isNotEmpty) 'b': bookId,
  };

  factory QaAttachment.fromMetaMap(Map<String, dynamic> map, {int index = 0}) {
    final kind = QaAttachmentKind.fromCode('${map['k'] ?? ''}');
    final title = '${map['t'] ?? ''}'.trim();
    final subtitle = '${map['s'] ?? ''}'.trim();
    final bookId = '${map['b'] ?? ''}'.trim();
    return QaAttachment(
      id: bookId.isNotEmpty ? 'book:$bookId' : 'ref_${kind.code}_$index',
      kind: kind,
      title: title.isEmpty ? kind.label : title,
      subtitle: subtitle,
      bookId: bookId.isEmpty ? null : bookId,
    );
  }
}

/// 零 Schema 侵入地把轻量引用标签编码/解码到 [QaTurn.question] 尾部，
/// 确保无需改动共享数据表结构即可在重启后完整展示提问消息气泡里的引用标签。
abstract final class QaAttachmentCodec {
  static const _prefix = '\n<!--pr_refs:';
  static const _suffix = '-->';

  static String encodeQuestionWithRefs(
    String cleanQuestion,
    List<QaAttachment> attachments,
  ) {
    final trimmed = cleanQuestion.trim();
    if (attachments.isEmpty) return trimmed;
    final meta = attachments.map((a) => a.toMetaMap()).toList(growable: false);
    return '$trimmed$_prefix${jsonEncode(meta)}$_suffix';
  }

  static ({String question, List<QaAttachment> refs}) decodeQuestion(
    String rawQuestion,
  ) {
    final start = rawQuestion.lastIndexOf(_prefix);
    if (start < 0 || !rawQuestion.endsWith(_suffix)) {
      return (question: rawQuestion, refs: const []);
    }
    final jsonPart = rawQuestion.substring(
      start + _prefix.length,
      rawQuestion.length - _suffix.length,
    );
    try {
      final decoded = jsonDecode(jsonPart);
      if (decoded is! List) {
        return (question: rawQuestion, refs: const []);
      }
      final refs = <QaAttachment>[];
      for (var i = 0; i < decoded.length; i++) {
        final item = decoded[i];
        if (item is Map) {
          refs.add(
            QaAttachment.fromMetaMap(
              Map<String, dynamic>.from(item),
              index: i,
            ),
          );
        }
      }
      return (question: rawQuestion.substring(0, start).trimRight(), refs: refs);
    } catch (_) {
      return (question: rawQuestion, refs: const []);
    }
  }
}

/// 文件与图片附件读取工具：将 txt / md / pdf / csv / json 等文档提取为结构化文本，
/// 将 png / jpg / jpeg / webp 图片转为多模态 Data URL 与缩略图字节。
abstract final class QaAttachmentLoader {
  static const List<String> supportedFileExtensions = [
    'txt',
    'md',
    'pdf',
    'csv',
    'json',
    'log',
    'xml',
    'yaml',
    'yml',
  ];

  static const List<String> supportedImageExtensions = [
    'png',
    'jpg',
    'jpeg',
    'webp',
  ];

  static const int defaultMaxFileChars = 12000;
  static const int defaultMaxPdfPages = 20;
  static const int defaultMaxImageBytes = 8 * 1024 * 1024;

  static Future<QaAttachment> loadFile(
    String filePath, {
    int maxChars = defaultMaxFileChars,
    int maxPdfPages = defaultMaxPdfPages,
    Future<String> Function(String pdfPath)? pdfTextExtractor,
  }) async {
    final file = File(filePath);
    if (!await file.exists()) {
      throw FileSystemException('引用的文件不存在', filePath);
    }
    final fileName = p.basename(filePath);
    final ext = p.extension(filePath).replaceFirst('.', '').toLowerCase();
    final extBadge = ext.isEmpty ? 'FILE' : ext.toUpperCase();

    var extracted = '';
    var truncated = false;
    var scanOnlyPdf = false;

    if (ext == 'pdf') {
      final rawText = pdfTextExtractor != null
          ? await pdfTextExtractor(filePath)
          : await _extractPdfTextWithPdfrx(
              filePath,
              maxPages: maxPdfPages,
              maxChars: maxChars + 512,
            );
      extracted = _normalizeExtractedText(rawText);
      if (extracted.isEmpty) {
        scanOnlyPdf = true;
      }
    } else {
      final bytes = await file.readAsBytes();
      if (bytes.length > 10 * 1024 * 1024) {
        throw ArgumentError('文件「$fileName」超过 10 MB，暂不支持直接作为文本附件引用');
      }
      final rawText = utf8.decode(bytes, allowMalformed: true);
      extracted = _normalizeExtractedText(rawText);
    }

    if (extracted.length > maxChars) {
      extracted =
          '${extracted.substring(0, maxChars)}\n…（文档较长，已自动节选前 $maxChars 字）';
      truncated = true;
    }

    final charCount = extracted.length;
    final subtitle = scanOnlyPdf
        ? 'PDF · 未检测到可选文字层'
        : (charCount == 0
              ? '$extBadge · 空文件'
              : '$extBadge · ${_formatCharCount(charCount)}${truncated ? '+' : ''}');

    return QaAttachment(
      id: 'file:$filePath',
      kind: QaAttachmentKind.file,
      title: fileName,
      subtitle: subtitle,
      filePath: filePath,
      extractedText: extracted,
    );
  }

  static Future<QaAttachment> loadImage(
    String filePath, {
    int maxBytes = defaultMaxImageBytes,
  }) async {
    final file = File(filePath);
    if (!await file.exists()) {
      throw FileSystemException('引用的图片不存在', filePath);
    }
    final fileName = p.basename(filePath);
    final bytes = await file.readAsBytes();
    final dataUrl = buildImageDataUrlFromBytes(
      bytes,
      fileName: fileName,
      maxRawBytes: maxBytes,
    );
    final ext = p.extension(filePath).replaceFirst('.', '').toUpperCase();
    final badge = ext.isEmpty ? 'IMG' : ext;
    return QaAttachment(
      id: 'image:$filePath',
      kind: QaAttachmentKind.image,
      title: fileName,
      subtitle: '$badge · ${_formatByteSize(bytes.length)}',
      filePath: filePath,
      imageDataUrl: dataUrl,
      previewBytes: bytes,
    );
  }

  static Future<String> _extractPdfTextWithPdfrx(
    String filePath, {
    required int maxPages,
    required int maxChars,
  }) async {
    final doc = await PdfDocument.openFile(filePath);
    try {
      final buf = StringBuffer();
      final total = doc.pages.length;
      final limit = total < maxPages ? total : maxPages;
      for (var i = 0; i < limit; i++) {
        final pageText = await doc.pages[i].loadText();
        final text = (pageText?.fullText ?? '').trim();
        if (text.isNotEmpty) {
          buf.writeln('[第 ${i + 1} 页]');
          buf.writeln(text);
          buf.writeln();
        }
        if (buf.length >= maxChars) break;
      }
      if (total > limit) {
        buf.writeln('（该 PDF 共 $total 页，已提取前 $limit 页正文）');
      }
      return buf.toString();
    } finally {
      await doc.dispose();
    }
  }

  static String _normalizeExtractedText(String raw) {
    return raw
        .replaceAll('\u0000', '')
        .replaceAll('\r\n', '\n')
        .replaceAll('\r', '\n')
        .replaceAll(RegExp(r'\n{3,}'), '\n\n')
        .trim();
  }

  static String _formatCharCount(int count) {
    if (count >= 1000) {
      return '${(count / 1000.0).toStringAsFixed(1)}k 字';
    }
    return '$count 字';
  }

  static String _formatByteSize(int bytes) {
    if (bytes >= 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    if (bytes >= 1024) {
      return '${(bytes / 1024).round()} KB';
    }
    return '$bytes B';
  }
}

/// 严格零幻觉证据问答服务（支持限定书本范围、引用文档与多模态图片优雅降级）。
class EvidenceQaService {
  EvidenceQaService({
    required this.db,
    LlmProviderRouter? router,
  }) : _router = router ?? LlmProviderRouter();

  static const noEvidenceStatement = '当前文库未检索到原文依据';

  static const defaultGeneralSystemPrompt =
      '你是 PureRead 助手。请用清晰、自然、准确的中文直接回答用户问题，无需多余寒暄，不要虚构具体书页引用。';

  final PureReadDb db;
  final LlmProviderRouter _router;

  /// 会话内存缓存：保留当前运行期提问的完整引用附件（含图片缩略图字节）。
  final Map<String, List<QaAttachment>> _turnAttachmentsCache = {};

  /// 返回某条历史问答关联的引用附件列表（优先取内存完整对象，重启后从元数据还原）。
  List<QaAttachment> attachmentsForTurn(QaTurn turn) {
    final cached = _turnAttachmentsCache[turn.id];
    if (cached != null && cached.isNotEmpty) return cached;
    return QaAttachmentCodec.decodeQuestion(turn.question).refs;
  }

  /// 为指定问题构建「结构化目录/知识点定位 + 原书正文四维元数据证据包」与数值/否定词极性锁。
  /// 支持通过 [bookId] 或 [bookIds] 限定并均衡加权检索书本范围，并支持结合 [historyTurns] 解析连续追问。
  ({
    List<SearchHit> hits,
    List<CitationRef> citations,
    String evidencePromptBlock,
    List<String> numericLock,
    List<String> polarityLock,
  }) prepareEvidencePacket(
    String question, {
    String? bookId,
    List<String> bookIds = const [],
    List<QaTurn> historyTurns = const [],
    int topK = 6,
  }) {
    final scopedBookIds = <String>[];
    if (bookId != null && bookId.trim().isNotEmpty) {
      scopedBookIds.add(bookId.trim());
    }
    for (final id in bookIds) {
      final clean = id.trim();
      if (clean.isNotEmpty && !scopedBookIds.contains(clean)) {
        scopedBookIds.add(clean);
      }
    }

    // 1. 优先执行结构化定位（章/节/知识点序号/页码/目录统计）与已提取知识点精准召回
    final locator = scopedBookIds.isNotEmpty
        ? BookLocator.locateAndRecall(
            db: db,
            question: question,
            scopedBookIds: scopedBookIds,
            historyTurns: historyTurns,
            maxKeyPointHits: topK,
          )
        : null;

    // 若已命中精确序号定位或按页码定位，避免混入无关 FTS5 噪声片段干扰结论
    final skipBroadFts =
        locator != null &&
        locator.hasDeterministicHit &&
        (locator.intent.hasKeyPointIndexSelector ||
            locator.intent.hasPageSelector);

    final effectiveQuery = locator != null
        ? BookLocator.resolveWithHistory(
            question,
            historyTurns: historyTurns,
          ).effectiveQuestion
        : question;

    var ftsHits = skipBroadFts
        ? const <SearchHit>[]
        : _recallScopedHits(
            effectiveQuery,
            scopedBookIds: scopedBookIds,
            scopedChapterIdsByBook:
                locator?.scopedChapterIdsByBook ?? const {},
            topK: topK,
          );

    // 当用户显式引用了书本且提出概括型问题导致关键词召回与结构化定位皆为空时，
    // 从已引用书本抽取开篇实质段落作为原书依据，避免“引用书本却无法总结”。
    if (ftsHits.isEmpty &&
        (locator == null || !locator.hasAnyEvidence) &&
        scopedBookIds.isNotEmpty &&
        _isBroadBookOverviewQuestion(question)) {
      ftsHits = _fallbackOverviewHitsForBooks(scopedBookIds, topK: topK);
    }

    // 合并命中段落（结构化精准定位命中的原书段落优先，去重）
    final mergedHits = <SearchHit>[];
    final seenParaIds = <String>{};
    if (locator != null) {
      for (final h in locator.matchedParagraphHits) {
        if (seenParaIds.add(h.paragraph.id)) {
          mergedHits.add(h);
        }
      }
    }
    for (final h in ftsHits) {
      if (seenParaIds.add(h.paragraph.id)) {
        mergedHits.add(h);
      }
    }

    final hasStructuredBlock =
        locator != null && locator.structuredPromptBlock.isNotEmpty;

    if (!hasStructuredBlock && mergedHits.isEmpty) {
      return (
        hits: const [],
        citations: const [],
        evidencePromptBlock: '',
        numericLock: const [],
        polarityLock: const [],
      );
    }

    final buf = StringBuffer();
    final combinedText = StringBuffer();
    final citations = <CitationRef>[];
    final citationKeys = <String>{};

    if (hasStructuredBlock) {
      buf.writeln(locator.structuredPromptBlock);
      buf.writeln();
      if (locator.numericSeedText.isNotEmpty) {
        combinedText.writeln(locator.numericSeedText);
      }
      for (final c in locator.citations) {
        final key = '${c.bookId}|${c.physicalPage}|${c.paragraphId}|${c.badgeLabel}';
        if (citationKeys.add(key)) {
          citations.add(c);
        }
      }
    }

    // 补充原书正文 FTS5 证据片段（排除已在结构化段落里精确展示的重复项）
    final structuredParaIds = locator == null
        ? const <String>{}
        : {for (final h in locator.matchedParagraphHits) h.paragraph.id};
    final extraParaHits = ftsHits
        .where((h) => !structuredParaIds.contains(h.paragraph.id))
        .toList(growable: false);

    if (extraParaHits.isNotEmpty) {
      if (hasStructuredBlock) {
        buf.writeln('【补充召回的原书正文段落】');
      }
      for (var i = 0; i < extraParaHits.length; i++) {
        final hit = extraParaHits[i];
        final para = hit.paragraph;
        final displayPage = hit.displayPage;
        final badge = '[${hit.bookTitle} P.$displayPage]';
        final chapterPath = para.headingPath.isNotEmpty
            ? para.headingPath
            : (hit.chapterTitle.isNotEmpty ? hit.chapterTitle : '正文');
        final pageDetail = hit.pageOffset != 0 && para.logicalPage > 0
            ? '物理P.${para.physicalPage}/逻辑P.${para.logicalPage}'
            : '物理P.${para.physicalPage}';

        buf.writeln(
          '证据 ${i + 1}：'
          '【书册来源: ${hit.bookTitle} | 学科/人群: ${hit.discipline} | 章节路径: $chapterPath | 页码: $pageDetail】',
        );
        buf.writeln('引用角标格式：$badge');
        buf.writeln('原文段落：${para.text}');
        buf.writeln();
        combinedText.writeln(para.text);

        final key = '${para.bookId}|${para.physicalPage}|${para.id}|$badge';
        if (citationKeys.add(key)) {
          citations.add(
            CitationRef(
              badgeLabel: badge,
              bookId: para.bookId,
              bookTitle: hit.bookTitle,
              pdfPath: hit.bookPdfPath,
              chapterId: para.chapterId,
              chapterTitle: hit.chapterTitle,
              physicalPage: para.physicalPage,
              logicalPage: displayPage,
              paragraphId: para.id,
              excerpt: para.text,
              bboxes: para.bboxes,
            ),
          );
        }
      }
    }

    final numerics = SemanticTagger.extractNumericSignatures(
      combinedText.toString(),
    );
    final polarities = SemanticTagger.extractPolarityClauses(
      combinedText.toString(),
    );

    return (
      hits: mergedHits,
      citations: citations,
      evidencePromptBlock: buf.toString().trim(),
      numericLock: numerics,
      polarityLock: polarities,
    );
  }

  List<SearchHit> _recallScopedHits(
    String question, {
    required List<String> scopedBookIds,
    Map<String, Set<String>> scopedChapterIdsByBook = const {},
    required int topK,
  }) {
    if (scopedBookIds.isEmpty) {
      return db.recallEvidenceForQuestion(question, limit: topK);
    }
    if (scopedBookIds.length == 1) {
      final bid = scopedBookIds.first;
      return db.recallEvidenceForQuestion(
        question,
        bookId: bid,
        chapterIds: scopedChapterIdsByBook[bid],
        limit: topK,
      );
    }
    // 多书引用：逐本召回，先保证每本有命中的书至少贡献 1 条高分证据，再按分值补齐 topK
    final perBookHits = <String, List<SearchHit>>{};
    for (final id in scopedBookIds) {
      final list = db.recallEvidenceForQuestion(
        question,
        bookId: id,
        chapterIds: scopedChapterIdsByBook[id],
        limit: topK,
      );
      if (list.isNotEmpty) {
        perBookHits[id] = list;
      }
    }
    if (perBookHits.isEmpty) return const [];

    final selected = <SearchHit>[];
    final seenIds = <String>{};
    for (final list in perBookHits.values) {
      final first = list.first;
      if (seenIds.add(first.paragraph.id)) {
        selected.add(first);
      }
    }
    final remaining = <SearchHit>[];
    for (final list in perBookHits.values) {
      for (final hit in list) {
        if (!seenIds.contains(hit.paragraph.id)) {
          remaining.add(hit);
        }
      }
    }
    remaining.sort((a, b) => b.score.compareTo(a.score));
    for (final hit in remaining) {
      if (selected.length >= topK) break;
      if (seenIds.add(hit.paragraph.id)) {
        selected.add(hit);
      }
    }
    selected.sort((a, b) => b.score.compareTo(a.score));
    return selected.take(topK).toList(growable: false);
  }

  bool _isBroadBookOverviewQuestion(String question) {
    return RegExp(
      r'总结|概括|大纲|简介|核心内容|讲了什么|主要内容|目录|要点|概述|梳理|这本书|本书|全书|分析一下|解读',
    ).hasMatch(question);
  }

  List<SearchHit> _fallbackOverviewHitsForBooks(
    List<String> scopedBookIds, {
    required int topK,
  }) {
    final hits = <SearchHit>[];
    final perBookLimit = (topK / scopedBookIds.length).ceil().clamp(1, topK);
    for (final bid in scopedBookIds) {
      final book = db.getBook(bid);
      if (book == null) continue;
      final paras = db.listBookParagraphs(bid, substantiveOnly: true);
      final tocs = {for (final n in db.listTocNodes(bid)) n.id: n.title};
      for (final para in paras.take(perBookLimit)) {
        hits.add(
          SearchHit(
            paragraph: para,
            bookTitle: book.title,
            bookPdfPath: book.pdfPath,
            discipline: book.discipline,
            chapterTitle: tocs[para.chapterId] ?? para.headingPath,
            pageOffset: book.pageOffset,
            score: 1.0,
            matchedTerms: const [],
          ),
        );
        if (hits.length >= topK) return hits;
      }
    }
    return hits;
  }

  /// 流式生成基于原书证据与引用附件（书本/文件/图片）的问答结果。
  Future<QaTurn> askWithEvidence({
    required String question,
    required String providerModelId,
    required String cloudBaseUrl,
    required String cloudApiKey,
    required String cloudModelName,
    String sessionId = '',
    String projectInstruction = '',
    List<QaTurn> historyTurns = const [],
    String? bookId,
    List<String> bookIds = const [],
    List<QaAttachment> attachments = const [],
    required void Function(String partialAnswer) onPartial,
    void Function(String notice)? onNotice,
    AiCancelToken? cancelToken,
  }) async {
    final now = DateTime.now().toUtc();
    final turnId = 'qa_${now.microsecondsSinceEpoch}';
    final modelLabel = LlmModelRegistry.displayLabelFor(
      providerModelId,
      cloudModelName: cloudModelName,
    );

    final effectiveAttachments = List<QaAttachment>.from(attachments);
    final effectiveBookIds = <String>[];
    if (bookId != null && bookId.trim().isNotEmpty) {
      effectiveBookIds.add(bookId.trim());
    }
    for (final id in bookIds) {
      final clean = id.trim();
      if (clean.isNotEmpty && !effectiveBookIds.contains(clean)) {
        effectiveBookIds.add(clean);
      }
    }
    for (final att in effectiveAttachments) {
      if (att.kind == QaAttachmentKind.book &&
          att.bookId != null &&
          att.bookId!.trim().isNotEmpty &&
          !effectiveBookIds.contains(att.bookId!.trim())) {
        effectiveBookIds.add(att.bookId!.trim());
      }
    }

    final cleanQuestion = question.trim().isNotEmpty
        ? question.trim()
        : (effectiveAttachments.isNotEmpty ? '请结合已附带的参考资料进行解析并提炼关键要点。' : '');

    final storedQuestion = QaAttachmentCodec.encodeQuestionWithRefs(
      cleanQuestion,
      effectiveAttachments,
    );

    final fileAttachments = effectiveAttachments
        .where((a) => a.kind == QaAttachmentKind.file && a.hasReadableText)
        .toList(growable: false);
    final unreadableFiles = effectiveAttachments
        .where((a) => a.kind == QaAttachmentKind.file && !a.hasReadableText)
        .toList(growable: false);
    final imageAttachments = effectiveAttachments
        .where((a) => a.kind == QaAttachmentKind.image && a.hasImageData)
        .toList(growable: false);

    final hasExplicitBooks = effectiveBookIds.isNotEmpty;
    final hasFileEvidence = fileAttachments.isNotEmpty;
    final hasImageEvidence = imageAttachments.isNotEmpty;
    final trimmedInstruction = projectInstruction.trim();

    // 默认路径：未艾特书本且未附带文件/图片时，直接用通用方式回答，不检索书库、不拒答。
    if (!hasExplicitBooks &&
        !hasFileEvidence &&
        !hasImageEvidence &&
        unreadableFiles.isEmpty) {
      final sysPrompt = trimmedInstruction.isEmpty
          ? defaultGeneralSystemPrompt
          : '$defaultGeneralSystemPrompt\n\n项目背景与回答偏好：$trimmedInstruction';
      final chatMessages = <AiMessage>[];
      final recentTurns = historyTurns.length > 4
          ? historyTurns.sublist(historyTurns.length - 4)
          : historyTurns;
      for (final prev in recentTurns) {
        final prevQ = QaAttachmentCodec.decodeQuestion(prev.question).question.trim();
        final prevA = prev.answer.trim();
        if (prevQ.isEmpty || prevA.isEmpty) continue;
        chatMessages.add(AiMessage(role: 'user', content: prevQ));
        chatMessages.add(
          AiMessage(
            role: 'assistant',
            content: prevA.length > 800 ? '${prevA.substring(0, 800)}…' : prevA,
          ),
        );
      }
      chatMessages.add(AiMessage(role: 'user', content: cleanQuestion));

      final out = StringBuffer();
      await _router.streamChat(
        providerModelId: providerModelId,
        cloudBaseUrl: cloudBaseUrl,
        cloudApiKey: cloudApiKey,
        cloudModelName: cloudModelName,
        systemPrompt: sysPrompt,
        messages: chatMessages,
        cancelToken: cancelToken,
        onDelta: (delta) {
          if (delta.content.isNotEmpty) {
            out.write(delta.content);
            onPartial(out.toString());
          }
        },
      );
      final finalText = out.toString().trim();
      final turn = QaTurn(
        id: turnId,
        sessionId: sessionId,
        question: storedQuestion,
        answer: finalText.isEmpty ? '暂时未能生成有效回复，请重试。' : finalText,
        modelId: providerModelId,
        modelLabel: modelLabel,
        hasEvidence: false,
        usedGeneralKnowledge: true,
        citations: const [],
        createdAt: now,
      );
      db.upsertQaTurn(turn);
      return turn;
    }

    // 仅在用户显式艾特/引用了书本时才执行本地文库检索；未艾特书时不扫文库。
    final packet = hasExplicitBooks
        ? prepareEvidencePacket(
            cleanQuestion,
            bookIds: effectiveBookIds,
            historyTurns: historyTurns,
          )
        : (
            hits: const <SearchHit>[],
            citations: const <CitationRef>[],
            evidencePromptBlock: '',
            numericLock: const <String>[],
            polarityLock: const <String>[],
          );

    final hasLibraryEvidence =
        packet.hits.isNotEmpty || packet.evidencePromptBlock.trim().isNotEmpty;

    if (!hasLibraryEvidence && !hasFileEvidence && !hasImageEvidence) {
      final refusalText = unreadableFiles.isNotEmpty
          ? '所附文件（${unreadableFiles.map((e) => e.title).join('、')}）未提取到可读取文字内容${hasExplicitBooks ? '，且$noEvidenceStatement' : ''}。'
          : noEvidenceStatement;
      final refused = QaTurn(
        id: turnId,
        sessionId: sessionId,
        question: storedQuestion,
        answer: refusalText,
        modelId: providerModelId,
        modelLabel: modelLabel,
        hasEvidence: false,
        usedGeneralKnowledge: false,
        citations: const [],
        createdAt: now,
      );
      if (effectiveAttachments.isNotEmpty) {
        _turnAttachmentsCache[turnId] = List.unmodifiable(effectiveAttachments);
      }
      onPartial(refusalText);
      db.upsertQaTurn(refused);
      return refused;
    }

    final fileNumericPool = fileAttachments
        .map((f) => f.extractedText)
        .join('\n');
    final combinedNumerics = {
      ...packet.numericLock,
      if (fileNumericPool.isNotEmpty)
        ...SemanticTagger.extractNumericSignatures(fileNumericPool),
    }.toList(growable: false);
    final combinedPolarities = {
      ...packet.polarityLock,
      if (fileNumericPool.isNotEmpty)
        ...SemanticTagger.extractPolarityClauses(fileNumericPool),
    }.toList(growable: false);

    final systemPrompt = _buildStrictSystemPrompt(
      numericLock: combinedNumerics,
      polarityLock: combinedPolarities,
      hasLibraryEvidence: hasLibraryEvidence,
      hasFileEvidence: hasFileEvidence,
      hasImageEvidence: hasImageEvidence,
      projectInstruction: trimmedInstruction,
    );

    final promptBuf = StringBuffer()..writeln('用户问题：$cleanQuestion');
    if (effectiveBookIds.isNotEmpty) {
      final bookNames = effectiveBookIds
          .map((id) => db.getBook(id)?.title)
          .whereType<String>()
          .toList(growable: false);
      if (bookNames.isNotEmpty) {
        promptBuf.writeln('限定参考书本：${bookNames.join('、')}');
      }
    }
    promptBuf.writeln();

    if (hasLibraryEvidence) {
      promptBuf.writeln(
        '以下为本地书库结构化定位（目录/已提取知识点）与召回的原书正文依据（均已核验，仅可依据下列资料作答）：',
      );
      promptBuf.writeln(packet.evidencePromptBlock);
      promptBuf.writeln();
    }

    if (hasFileEvidence) {
      promptBuf.writeln('以下为用户本次附带的参考文件内容：');
      for (var i = 0; i < fileAttachments.length; i++) {
        final f = fileAttachments[i];
        promptBuf.writeln('【附件文件 ${i + 1}：${f.title}】');
        promptBuf.writeln(f.extractedText);
        promptBuf.writeln();
      }
    }

    if (unreadableFiles.isNotEmpty) {
      promptBuf.writeln(
        '（注：附带文件 ${unreadableFiles.map((e) => e.title).join('、')} 未能提取到文本层。）',
      );
      promptBuf.writeln();
    }

    if (hasImageEvidence) {
      promptBuf.writeln(
        '用户同时附带了 ${imageAttachments.length} 张图片：'
        '${imageAttachments.map((e) => e.title).join('、')}。请结合图像中的可见信息严谨作答，严禁臆测图中未出现的内容。',
      );
      promptBuf.writeln();
    }

    if (hasLibraryEvidence) {
      promptBuf.writeln(
        '请直接、准确地基于上述结构化定位结果、已提取知识点与原书正文作答，并在每一条核心结论后直接附带可溯源的行内角标（严格沿用上面给出的 `[书名 P.xx]` 格式）。若依据不足，请如实说明，严禁编造。',
      );
    } else {
      promptBuf.writeln(
        '请基于上述用户附带的参考资料严谨作答，注明对应附件名称；若资料中未涵盖问题某一部分，请如实说明，严禁编造。',
      );
    }

    final userMessage = AiMessage(
      role: 'user',
      content: promptBuf.toString().trim(),
      imageDataUrls: [
        for (final img in imageAttachments)
          if (img.imageDataUrl != null) img.imageDataUrl!,
      ],
    );

    // 保留最近 3–4 轮有效对话历史，支持连续追问（例如“第101个呢”“展开讲讲这个”）
    final isLocalModel = LlmModelRegistry.isLocalId(providerModelId);
    final maxHistoryTurns = isLocalModel ? 3 : 4;
    final maxHistoryAnswerChars = isLocalModel ? 360 : 600;
    final evidenceMessages = <AiMessage>[];
    final recentTurns = historyTurns.length > maxHistoryTurns
        ? historyTurns.sublist(historyTurns.length - maxHistoryTurns)
        : historyTurns;
    for (final prev in recentTurns) {
      final prevQ = QaAttachmentCodec.decodeQuestion(prev.question).question.trim();
      final prevA = prev.answer.trim();
      if (prevQ.isEmpty || prevA.isEmpty) continue;
      evidenceMessages.add(AiMessage(role: 'user', content: prevQ));
      evidenceMessages.add(
        AiMessage(
          role: 'assistant',
          content: prevA.length > maxHistoryAnswerChars
              ? '${prevA.substring(0, maxHistoryAnswerChars)}…'
              : prevA,
        ),
      );
    }
    evidenceMessages.add(userMessage);

    final canAnswerTextOnly = hasLibraryEvidence || hasFileEvidence;
    String? visionDowngradeNotice;

    final out = StringBuffer();
    await _router.streamChat(
      providerModelId: providerModelId,
      cloudBaseUrl: cloudBaseUrl,
      cloudApiKey: cloudApiKey,
      cloudModelName: cloudModelName,
      systemPrompt: systemPrompt,
      messages: evidenceMessages,
      cancelToken: cancelToken,
      retryAsTextOnVisionUnsupported: canAnswerTextOnly,
      onVisionDowngraded: (notice) {
        visionDowngradeNotice = notice;
        onNotice?.call(notice);
        if (canAnswerTextOnly) {
          onPartial('> 提示：$notice\n\n${out.toString()}');
        }
      },
      onDelta: (delta) {
        if (delta.content.isNotEmpty) {
          out.write(delta.content);
          if (visionDowngradeNotice != null) {
            onPartial('> 提示：$visionDowngradeNotice\n\n${out.toString()}');
          } else {
            onPartial(out.toString());
          }
        }
      },
    );

    var finalText = out.toString().trim();
    var hasUsableAnswer = true;

    if (visionDowngradeNotice != null && !canAnswerTextOnly) {
      // 用户仅附图片但当前模型不支持识图：阻止纯文本模型凭空猜测，给出清晰引导说明
      final imgNames = imageAttachments.map((e) => e.title).join('、');
      finalText =
          '$visionDowngradeNotice\n\n'
          '本次附带图片（$imgNames）尚未被视觉解析；为避免模型凭空猜测，已停止纯文本臆测。'
          '你可以：\n'
          '1. 点击输入框左下角模型选择器或前往「设置」，切换支持视觉理解的云端模型后重试；\n'
          '2. 补充引用书本或文字文档，由当前模型结合文本资料继续解答。';
      hasUsableAnswer = false;
      onPartial(finalText);
    } else if (finalText.isEmpty) {
      finalText = noEvidenceStatement;
      hasUsableAnswer = false;
    } else {
      // 确保本地小模型漏掉行内角标时仍能展示可点击原书溯源角标
      if (hasLibraryEvidence) {
        final hasAnyInlineBadge = packet.citations.any(
          (c) =>
              finalText.contains(c.badgeLabel) ||
              finalText.contains('P.${c.logicalPage}') ||
              finalText.contains('P.${c.physicalPage}'),
        );
        if (!hasAnyInlineBadge &&
            finalText != noEvidenceStatement &&
            packet.citations.isNotEmpty) {
          finalText =
              '$finalText\n\n原文依据：${packet.citations.take(2).map((c) => c.badgeLabel).join(' ')}';
        }
      }
      if (visionDowngradeNotice != null) {
        finalText = '> 提示：$visionDowngradeNotice\n\n$finalText';
      }
      hasUsableAnswer = finalText != noEvidenceStatement;
    }

    final turn = QaTurn(
      id: turnId,
      sessionId: sessionId,
      question: storedQuestion,
      answer: finalText,
      modelId: providerModelId,
      modelLabel: modelLabel,
      hasEvidence: hasUsableAnswer,
      usedGeneralKnowledge: false,
      citations: packet.citations,
      createdAt: now,
    );
    if (effectiveAttachments.isNotEmpty) {
      _turnAttachmentsCache[turnId] = List.unmodifiable(effectiveAttachments);
    }
    db.upsertQaTurn(turn);
    return turn;
  }

  /// 用户明确授权后的「通用知识补充」回答。
  Future<QaTurn> askGeneralKnowledgeSupplement({
    required QaTurn originalTurn,
    required String providerModelId,
    required String cloudBaseUrl,
    required String cloudApiKey,
    required String cloudModelName,
    required void Function(String partialAnswer) onPartial,
    AiCancelToken? cancelToken,
  }) async {
    final modelLabel = LlmModelRegistry.displayLabelFor(
      providerModelId,
      cloudModelName: cloudModelName,
    );
    final decoded = QaAttachmentCodec.decodeQuestion(originalTurn.question);
    final out = StringBuffer();
    await _router.streamChat(
      providerModelId: providerModelId,
      cloudBaseUrl: cloudBaseUrl,
      cloudApiKey: cloudApiKey,
      cloudModelName: cloudModelName,
      systemPrompt: defaultGeneralSystemPrompt,
      messages: [AiMessage(role: 'user', content: decoded.question)],
      cancelToken: cancelToken,
      onDelta: (delta) {
        if (delta.content.isNotEmpty) {
          out.write(delta.content);
          onPartial(out.toString());
        }
      },
    );

    final updated = originalTurn.copyWith(
      answer: out.toString().trim(),
      modelId: providerModelId,
      modelLabel: modelLabel,
      hasEvidence: false,
      usedGeneralKnowledge: true,
    );
    db.upsertQaTurn(updated);
    return updated;
  }

  /// 使用另一模型基于相同检索范围与附带资料（书本 / 文件 / 图片）重答对比。
  Future<QaTurn> reanswerForComparison({
    required QaTurn originalTurn,
    required String alternateModelId,
    required String cloudBaseUrl,
    required String cloudApiKey,
    required String cloudModelName,
    required void Function(String partialComparison) onPartial,
    void Function(String notice)? onNotice,
    AiCancelToken? cancelToken,
  }) async {
    final altLabel = LlmModelRegistry.displayLabelFor(
      alternateModelId,
      cloudModelName: cloudModelName,
    );

    final decoded = QaAttachmentCodec.decodeQuestion(originalTurn.question);
    final originalAttachments = attachmentsForTurn(originalTurn);
    final bookIds = originalAttachments
        .where((a) => a.kind == QaAttachmentKind.book && a.bookId != null)
        .map((a) => a.bookId!)
        .toList(growable: false);
    final fileAttachments = originalAttachments
        .where((a) => a.kind == QaAttachmentKind.file && a.hasReadableText)
        .toList(growable: false);
    final unreadableFiles = originalAttachments
        .where((a) => a.kind == QaAttachmentKind.file && !a.hasReadableText)
        .toList(growable: false);
    final imageAttachments = originalAttachments
        .where((a) => a.kind == QaAttachmentKind.image && a.hasImageData)
        .toList(growable: false);

    final hasExplicitBooks = bookIds.isNotEmpty;
    final packet = hasExplicitBooks
        ? prepareEvidencePacket(decoded.question, bookIds: bookIds)
        : (
            hits: const <SearchHit>[],
            citations: const <CitationRef>[],
            evidencePromptBlock: '',
            numericLock: const <String>[],
            polarityLock: const <String>[],
          );
    final hasLibraryEvidence =
        packet.hits.isNotEmpty || packet.evidencePromptBlock.trim().isNotEmpty;
    final hasFileEvidence = fileAttachments.isNotEmpty;
    final hasImageEvidence = imageAttachments.isNotEmpty;
    final hasAnyContext =
        hasLibraryEvidence || hasFileEvidence || hasImageEvidence;

    late final String systemPrompt;
    late final AiMessage userMessage;

    if (hasAnyContext) {
      final fileNumericPool = fileAttachments
          .map((f) => f.extractedText)
          .join('\n');
      final combinedNumerics = {
        ...packet.numericLock,
        if (fileNumericPool.isNotEmpty)
          ...SemanticTagger.extractNumericSignatures(fileNumericPool),
      }.toList(growable: false);
      final combinedPolarities = {
        ...packet.polarityLock,
        if (fileNumericPool.isNotEmpty)
          ...SemanticTagger.extractPolarityClauses(fileNumericPool),
      }.toList(growable: false);

      systemPrompt = _buildStrictSystemPrompt(
        numericLock: combinedNumerics,
        polarityLock: combinedPolarities,
        hasLibraryEvidence: hasLibraryEvidence,
        hasFileEvidence: hasFileEvidence,
        hasImageEvidence: hasImageEvidence,
      );

      final promptBuf = StringBuffer()..writeln('用户问题：${decoded.question}');
      if (bookIds.isNotEmpty) {
        final bookNames = bookIds
            .map((id) => db.getBook(id)?.title)
            .whereType<String>()
            .toList(growable: false);
        if (bookNames.isNotEmpty) {
          promptBuf.writeln('限定参考书本：${bookNames.join('、')}');
        }
      }
      promptBuf.writeln();

      if (hasLibraryEvidence) {
        promptBuf.writeln(
          '以下为本地书库结构化定位（目录/已提取知识点）与召回的原书正文依据（均已核验，仅可依据下列资料作答）：',
        );
        promptBuf.writeln(packet.evidencePromptBlock);
        promptBuf.writeln();
      }
      if (hasFileEvidence) {
        promptBuf.writeln('以下为用户本次附带的参考文件内容：');
        for (var i = 0; i < fileAttachments.length; i++) {
          final f = fileAttachments[i];
          promptBuf.writeln('【附件文件 ${i + 1}：${f.title}】');
          promptBuf.writeln(f.extractedText);
          promptBuf.writeln();
        }
      }
      if (unreadableFiles.isNotEmpty) {
        promptBuf.writeln(
          '（注：附带文件 ${unreadableFiles.map((e) => e.title).join('、')} 未能提取到文本层。）',
        );
        promptBuf.writeln();
      }
      if (hasImageEvidence) {
        promptBuf.writeln(
          '用户同时附带了 ${imageAttachments.length} 张图片：'
          '${imageAttachments.map((e) => e.title).join('、')}。请结合图像中的可见信息严谨作答，严禁臆测图中未出现的内容。',
        );
        promptBuf.writeln();
      }
      if (hasLibraryEvidence) {
        promptBuf.writeln(
          '请严格基于上述原书证据与附带资料作答，并在核心论点后附带 `[书名 P.xx]` 溯源角标。',
        );
      } else {
        promptBuf.writeln(
          '请基于上述用户附带的参考资料严谨作答，注明对应附件名称；若资料中未涵盖问题某一部分，请如实说明，严禁编造。',
        );
      }

      userMessage = AiMessage(
        role: 'user',
        content: promptBuf.toString().trim(),
        imageDataUrls: [
          for (final img in imageAttachments)
            if (img.imageDataUrl != null) img.imageDataUrl!,
        ],
      );
    } else {
      systemPrompt = defaultGeneralSystemPrompt;
      userMessage = AiMessage(role: 'user', content: decoded.question);
    }

    final canAnswerTextOnly =
        !hasImageEvidence || hasLibraryEvidence || hasFileEvidence;
    String? visionDowngradeNotice;

    final out = StringBuffer();
    await _router.streamChat(
      providerModelId: alternateModelId,
      cloudBaseUrl: cloudBaseUrl,
      cloudApiKey: cloudApiKey,
      cloudModelName: cloudModelName,
      systemPrompt: systemPrompt,
      messages: [userMessage],
      cancelToken: cancelToken,
      retryAsTextOnVisionUnsupported: canAnswerTextOnly,
      onVisionDowngraded: (notice) {
        visionDowngradeNotice = notice;
        onNotice?.call(notice);
        if (canAnswerTextOnly) {
          onPartial('> 提示：$notice\n\n${out.toString()}');
        }
      },
      onDelta: (delta) {
        if (delta.content.isNotEmpty) {
          out.write(delta.content);
          if (visionDowngradeNotice != null) {
            onPartial('> 提示：$visionDowngradeNotice\n\n${out.toString()}');
          } else {
            onPartial(out.toString());
          }
        }
      },
    );

    var comparisonText = out.toString().trim();
    if (visionDowngradeNotice != null && !canAnswerTextOnly) {
      final imgNames = imageAttachments.map((e) => e.title).join('、');
      comparisonText =
          '> 提示：$visionDowngradeNotice\n\n'
          '所切换的对比模型暂不支持识图，无法解析附带图片（$imgNames），已阻止凭空猜测。';
      onPartial(comparisonText);
    } else if (visionDowngradeNotice != null && comparisonText.isNotEmpty) {
      comparisonText = '> 提示：$visionDowngradeNotice\n\n$comparisonText';
    }

    final updated = originalTurn.copyWith(
      comparisonAnswer: comparisonText,
      comparisonModelLabel: altLabel,
    );
    db.upsertQaTurn(updated);
    return updated;
  }

  static String _buildStrictSystemPrompt({
    required List<String> numericLock,
    required List<String> polarityLock,
    bool hasLibraryEvidence = true,
    bool hasFileEvidence = false,
    bool hasImageEvidence = false,
    String projectInstruction = '',
  }) {
    final sourceDesc = <String>[
      if (hasLibraryEvidence) '书库结构化定位（目录/已提取知识点）与原书正文证据',
      if (hasFileEvidence) '用户附带参考文件',
      if (hasImageEvidence) '用户附带图片',
    ].join('与');
    final buf = StringBuffer('''
你是 PureRead 专业阅读检索助手。你必须严格遵守以下学术纪律：
1. 绝对零幻觉：所有结论必须完全出自提供的「${sourceDesc.isEmpty ? '原书证据片段' : sourceDesc}」，严禁引入未在资料中出现的参数、剂量、指南年份或结论。
2. 善用结构化定位依据：${hasLibraryEvidence ? '用户消息中的「结构化定位结果」「书本目录与知识点结构统计」「按页码精确定位」「已提取知识点精准召回」均为本应用从本地书库精确查询得到的真实编号与目录数据，请直接据此作答（例如指出知识点标题、所属章节与序号对照、核心要点与原书出处），切勿以“原书无编号体系”为由拒答已明确给出的定位条目；' : ''}
3. 明确溯源：${hasLibraryEvidence ? '涉及原书或知识点依据时，每条关键结论末尾必须用证据中给出的精确 `[书名 P.xx]` 角标标注出处；' : ''}涉及用户附带文件时请注明对应文件名。
4. 若提供的资料确实无法支撑问题（或定位状态明确提示未提取/超出范围），直接如实说明，绝不编造。
5. 学术严谨风格：直接切入要点，零寒暄、零废话、零任何游戏化表述。
''');
    if (numericLock.isNotEmpty) {
      buf.writeln(
        '5. 【数值签名锁】以下数值/单位必须与原文逐字一致，严禁四舍五入、换算错位或篡改：${numericLock.take(20).join('、')}。',
      );
    }
    if (polarityLock.isNotEmpty) {
      buf.writeln(
        '6. 【否定词极性锁】以下包含禁用/慎用/除外/阴性等否定极性的语句严禁颠倒含义：${polarityLock.take(6).join('；')}。',
      );
    }
    if (projectInstruction.trim().isNotEmpty) {
      buf.writeln(
        '7. 【项目侧重】在不违背上述零幻觉和原文依据的前提下，参考用户的项目说明：${projectInstruction.trim()}',
      );
    }
    return buf.toString();
  }

  /// 提取回答文本中的行内 `[书名 P.xx]` 引用角标，并关联至可点击跳转的 [CitationRef]。
  static List<({String text, CitationRef? citation})> parseInlineCitations(
    String answer,
    List<CitationRef> citations,
  ) {
    if (answer.isEmpty || citations.isEmpty) {
      return [(text: answer, citation: null)];
    }
    final re = RegExp(r'\[([^\[\]]+?[Pp]\.?\s*(\d{1,5}))\]');
    final segments = <({String text, CitationRef? citation})>[];
    var cursor = 0;

    for (final m in re.allMatches(answer)) {
      if (m.start > cursor) {
        segments.add((text: answer.substring(cursor, m.start), citation: null));
      }
      final fullToken = m.group(0)!;
      final pageNum = int.tryParse(m.group(2) ?? '');
      CitationRef? matched;
      for (final c in citations) {
        if (c.badgeLabel == fullToken) {
          matched = c;
          break;
        }
      }
      matched ??= citations.where((c) {
        if (pageNum == null) return false;
        return c.logicalPage == pageNum || c.physicalPage == pageNum;
      }).firstOrNull;
      matched ??= citations.first;

      segments.add((text: fullToken, citation: matched));
      cursor = m.end;
    }

    if (cursor < answer.length) {
      segments.add((text: answer.substring(cursor), citation: null));
    }
    return segments;
  }
}
