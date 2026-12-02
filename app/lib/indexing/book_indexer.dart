import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:pdfrx/pdfrx.dart';

import '../ai/deepseek_client.dart';
import '../ai/local_llm/llm_model_registry.dart';
import '../ai/local_llm/llm_provider_router.dart';
import '../ai/local_llm/local_llm_output_sanitizer.dart';
import '../ai/local_llm/local_llm_runtime_manager.dart';
import '../data/models.dart';
import '../data/pureread_db.dart';
import 'front_matter_cleaner.dart';
import 'semantic_tagger.dart';
import 'toc_parser.dart';

class IndexingProgress {
  const IndexingProgress({
    required this.stage,
    required this.progress,
    this.detail = '',
  });

  final String stage;
  final double progress;
  final String detail;
}

class ExtractedPageData {
  const ExtractedPageData({
    required this.physicalPage,
    required this.fullText,
    required this.paragraphs,
  });

  final int physicalPage;
  final String fullText;
  final List<({String text, List<NormalizedBBox> bboxes})> paragraphs;
}

/// 节点（篇 / 章 / 节）或全书的知识点提取覆盖汇总。
/// - [extractedUnits] / [totalUnits] 按最细有效提取单元（小节，或无子节的章）统计；
/// - [totalKeyPoints] 为全部叶节点（小节）已提取知识点条数之和；
/// - [legacyOwnKeyPointsCount] 向后兼容旧版本仅在父章上提取的数据：当子节均未提取
///   但父节点自身保留有旧版 `keyPoints` 时暴露其条数，避免旧数据凭空消失。
typedef NodeKnowledgeSummary = ({
  int extractedUnits,
  int totalUnits,
  int totalKeyPoints,
  int legacyOwnKeyPointsCount,
  List<TocNode> leafUnits,
  List<TocNode> pendingUnits,
});

/// 内部规范化目录树结构（兼容显式 `parentId` 与缺失 `parentId` 时按 `level` 推断）。
class _TocHierarchy {
  const _TocHierarchy({
    required this.orderedNodes,
    required this.byId,
    required this.indexById,
    required this.childrenByParent,
    required this.roots,
  });

  final List<TocNode> orderedNodes;
  final Map<String, TocNode> byId;
  final Map<String, int> indexById;
  final Map<String, List<TocNode>> childrenByParent;
  final List<TocNode> roots;
}

/// High-speed PDF book indexing & chapter distillation pipeline.
/// - Extracts per-paragraph text & normalized PDFium bounding boxes
/// - Cleans cover / copyright / preface / TOC / blank pages automatically
/// - Parses multi-level TOC + physical/logical page offset
/// - Commits everything atomically into SQLite FTS5
/// - Distills chapter key-point skeletons on demand using DeepSeek or local Qwen
class BookIndexer {
  BookIndexer({
    required this.db,
    required this.booksStorageDir,
    LlmProviderRouter? router,
  }) : _router = router ?? LlmProviderRouter();

  final PureReadDb db;
  final Directory booksStorageDir;
  final LlmProviderRouter _router;

  /// Imports a local PDF file into PureRead storage and builds its full FTS5 index.
  Future<PureBook> importAndIndexPdf({
    required File sourcePdf,
    required String categoryId,
    String? titleOverride,
    String discipline = '临床医学 / 通用专业',
    int? manualPageOffset,
    void Function(IndexingProgress progress)? onProgress,
  }) async {
    if (!await sourcePdf.exists()) {
      throw FileSystemException('PDF 文件不存在', sourcePdf.path);
    }

    onProgress?.call(
      const IndexingProgress(stage: '校验原书 PDF', progress: 0.05),
    );
    final bytes = await sourcePdf.readAsBytes();
    final digest = sha256.convert(bytes).toString();
    final bookId = 'bk_${digest.substring(0, 16)}';

    await booksStorageDir.create(recursive: true);
    final targetPdfPath = p.join(booksStorageDir.path, '$bookId.pdf');
    final targetFile = File(targetPdfPath);
    if (!await targetFile.exists() || await targetFile.length() != bytes.length) {
      await targetFile.writeAsBytes(bytes, flush: true);
    }

    final title = (titleOverride != null && titleOverride.trim().isNotEmpty)
        ? titleOverride.trim()
        : p.basenameWithoutExtension(sourcePdf.path);

    final extracted = await _extractPdfDocument(
      targetPdfPath,
      onProgress: onProgress,
    );

    return indexExtractedPages(
      bookId: bookId,
      categoryId: categoryId,
      title: title,
      discipline: discipline,
      pdfPath: targetPdfPath,
      pdfSha256: digest,
      pdfBytes: bytes.length,
      outline: extracted.outline,
      pages: extracted.pages,
      manualPageOffset: manualPageOffset,
      onProgress: onProgress,
    );
  }

  /// Pure deterministic indexing stage (also directly unit-testable without native PDFium).
  PureBook indexExtractedPages({
    required String bookId,
    required String categoryId,
    required String title,
    String author = '',
    String discipline = '临床医学 / 通用专业',
    required String pdfPath,
    String pdfSha256 = '',
    int pdfBytes = 0,
    required List<RawOutlineItem> outline,
    required List<ExtractedPageData> pages,
    int? manualPageOffset,
    void Function(IndexingProgress progress)? onProgress,
  }) {
    onProgress?.call(
      const IndexingProgress(
        stage: '清洗非正文废页与解析多级目录',
        progress: 0.72,
      ),
    );

    final pageTexts = pages.map((p) => p.fullText).toList(growable: false);
    final cleanDecisions = FrontMatterCleaner.classifyPages(pageTexts);
    final tocResult = TocParser.build(
      bookId: bookId,
      outline: outline,
      pageTexts: pageTexts,
      cleanDecisions: cleanDecisions,
    );

    final effectiveOffset = manualPageOffset ?? tocResult.inferredPageOffset;
    final tocById = {for (final n in tocResult.nodes) n.id: n};

    String buildHeadingPath(TocNode? node) {
      if (node == null) return '';
      final chain = <String>[];
      TocNode? cur = node;
      var guard = 0;
      while (cur != null && guard < 8) {
        chain.insert(0, cur.title);
        cur = cur.parentId.isEmpty ? null : tocById[cur.parentId];
        guard++;
      }
      return chain.join(' › ');
    }

    onProgress?.call(
      const IndexingProgress(
        stage: '写入 SQLite FTS5 全文倒排索引与坐标',
        progress: 0.86,
      ),
    );

    final paragraphRecords = <ParagraphRecord>[];
    var substantivePageCount = 0;
    var skippedPageCount = 0;

    for (var i = 0; i < pages.length; i++) {
      final page = pages[i];
      final decision = cleanDecisions[i];
      if (decision.isSubstantive) {
        substantivePageCount++;
      } else {
        skippedPageCount++;
      }
      final chapter = TocParser.matchChapterForPage(
        tocResult.nodes,
        page.physicalPage,
      );
      final headingPath = buildHeadingPath(chapter);
      final logicalPage = page.physicalPage - effectiveOffset;

      for (var pIdx = 0; pIdx < page.paragraphs.length; pIdx++) {
        final seg = page.paragraphs[pIdx];
        final cleanText = seg.text.trim();
        if (cleanText.isEmpty) continue;
        final tags = decision.isSubstantive
            ? SemanticTagger.tagParagraph(cleanText)
            : const <String>[];
        paragraphRecords.add(
          ParagraphRecord(
            id: '${bookId}_p${page.physicalPage}_$pIdx',
            bookId: bookId,
            chapterId: chapter?.id ?? '',
            physicalPage: page.physicalPage,
            logicalPage: logicalPage,
            paraIndex: pIdx,
            text: cleanText,
            bboxes: seg.bboxes,
            tags: tags,
            isSubstantive: decision.isSubstantive,
            headingPath: headingPath,
          ),
        );
      }
    }

    final now = DateTime.now().toUtc();
    final existing = db.getBook(bookId);
    final book = PureBook(
      id: bookId,
      categoryId: categoryId,
      title: title,
      author: author,
      discipline: discipline,
      pdfPath: pdfPath,
      pdfSha256: pdfSha256,
      pdfBytes: pdfBytes,
      totalPages: pages.length,
      pageOffset: effectiveOffset,
      substantivePages: substantivePageCount,
      skippedPages: skippedPageCount,
      indexedAt: now,
      createdAt: existing?.createdAt ?? now,
      updatedAt: now,
    );

    db.replaceBookIndex(
      book: book,
      tocNodes: tocResult.nodes,
      paragraphs: paragraphRecords,
    );

    onProgress?.call(
      IndexingProgress(
        stage: '建库完成',
        progress: 1.0,
        detail:
            '正文 $substantivePageCount 页 · 隔离废页 $skippedPageCount 页 · 索引段落 ${paragraphRecords.length} 条',
      ),
    );

    return book;
  }

  /// 为已导入书籍重新提取目录与页码偏移，并保留已有的章节学习状态与要点提炼。
  /// - 若原书 PDF 文件存在，重新读取 PDF Outline 与全部页面文本/坐标并重建索引；
  /// - 若原书 PDF 文件不可用（如离线测试环境），则基于数据库已有段落按页重组文本后重新解析目录。
  Future<PureBook> reextractBookToc(
    String bookId, {
    int? manualPageOffset,
    void Function(IndexingProgress progress)? onProgress,
  }) async {
    final existing = db.getBook(bookId);
    if (existing == null) {
      throw StateError('未找到待重新提取目录的书籍记录 ($bookId)。');
    }

    final pdfFile = File(existing.pdfPath);
    if (existing.pdfPath.isNotEmpty && await pdfFile.exists()) {
      onProgress?.call(
        const IndexingProgress(stage: '重新读取原书 PDF 结构', progress: 0.08),
      );
      final extracted = await _extractPdfDocument(
        existing.pdfPath,
        onProgress: onProgress,
      );
      return reextractTocFromPages(
        existingBook: existing,
        outline: extracted.outline,
        pages: extracted.pages,
        manualPageOffset: manualPageOffset,
        onProgress: onProgress,
      );
    }

    // 兜底：无原 PDF 文件时，从数据库已有段落重建页面文本再重新解析目录
    final existingParas = db.listBookParagraphs(bookId, substantiveOnly: false);
    if (existingParas.isEmpty) {
      throw StateError('无法重新提取目录：原书 PDF 文件不存在且缺少已索引文本。');
    }
    final byPage = <int, List<ParagraphRecord>>{};
    var maxPage = existing.totalPages;
    for (final para in existingParas) {
      byPage.putIfAbsent(para.physicalPage, () => []).add(para);
      if (para.physicalPage > maxPage) maxPage = para.physicalPage;
    }

    final pages = <ExtractedPageData>[
      for (var pageNo = 1; pageNo <= maxPage; pageNo++)
        ExtractedPageData(
          physicalPage: pageNo,
          fullText: (byPage[pageNo] ?? const [])
              .map((r) => r.text)
              .join('\n'),
          paragraphs: [
            for (final r in (byPage[pageNo] ?? const []))
              (text: r.text, bboxes: r.bboxes),
          ],
        ),
    ];

    return reextractTocFromPages(
      existingBook: existing,
      outline: const [],
      pages: pages,
      manualPageOffset: manualPageOffset,
      onProgress: onProgress,
    );
  }

  /// 基于已有页面数据与书签重新提取目录（纯同步，支持单元测试直接调用），
  /// 并按归一化标题尽可能保留旧目录中的核验状态与要点提炼结果。
  PureBook reextractTocFromPages({
    required PureBook existingBook,
    required List<RawOutlineItem> outline,
    required List<ExtractedPageData> pages,
    int? manualPageOffset,
    void Function(IndexingProgress progress)? onProgress,
  }) {
    final oldNodes = db.listTocNodes(existingBook.id, substantiveOnly: false);
    final oldById = {for (final n in oldNodes) n.id: n};

    String buildNormPathKey(TocNode node, Map<String, TocNode> byId) {
      final chain = <String>[];
      TocNode? cur = node;
      var guard = 0;
      while (cur != null && guard < 8) {
        final k = _normalizeNodeMatchKey(cur.title);
        if (k.isNotEmpty) chain.insert(0, k);
        cur = cur.parentId.isEmpty ? null : byId[cur.parentId];
        guard++;
      }
      return chain.join('>');
    }

    String buildParentSelfKey(TocNode node, Map<String, TocNode> byId) {
      final selfKey = _normalizeNodeMatchKey(node.title);
      if (selfKey.isEmpty) return '';
      final parent = node.parentId.isEmpty ? null : byId[node.parentId];
      final parentKey = parent == null ? '' : _normalizeNodeMatchKey(parent.title);
      return '$parentKey|$selfKey';
    }

    bool hasBetterProgress(TocNode candidate, TocNode? existing) {
      if (existing == null) return true;
      final candHasStatus = candidate.status != ChapterStatus.unstudied ||
          candidate.manualStatusOverride ||
          candidate.reviewStage > 0;
      final oldHasStatus = existing.status != ChapterStatus.unstudied ||
          existing.manualStatusOverride ||
          existing.reviewStage > 0;
      if (candHasStatus && !oldHasStatus) return true;
      if (candidate.keyPoints.isNotEmpty && existing.keyPoints.isEmpty) {
        return true;
      }
      return false;
    }

    final oldByPath = <String, TocNode>{};
    final oldByParentSelf = <String, TocNode>{};
    final oldTitleCounts = <String, int>{};
    final oldByUniqueTitle = <String, TocNode>{};

    for (final node in oldNodes) {
      final selfKey = _normalizeNodeMatchKey(node.title);
      if (selfKey.isEmpty) continue;
      oldTitleCounts[selfKey] = (oldTitleCounts[selfKey] ?? 0) + 1;
      oldByUniqueTitle[selfKey] = node;

      final pathKey = buildNormPathKey(node, oldById);
      if (pathKey.isNotEmpty && hasBetterProgress(node, oldByPath[pathKey])) {
        oldByPath[pathKey] = node;
      }

      final parentSelfKey = buildParentSelfKey(node, oldById);
      if (parentSelfKey.isNotEmpty &&
          hasBetterProgress(node, oldByParentSelf[parentSelfKey])) {
        oldByParentSelf[parentSelfKey] = node;
      }
    }

    final rebuilt = indexExtractedPages(
      bookId: existingBook.id,
      categoryId: existingBook.categoryId,
      title: existingBook.title,
      author: existingBook.author,
      discipline: existingBook.discipline,
      pdfPath: existingBook.pdfPath,
      pdfSha256: existingBook.pdfSha256,
      pdfBytes: existingBook.pdfBytes,
      outline: outline,
      pages: pages,
      manualPageOffset: manualPageOffset,
      onProgress: onProgress,
    );

    // 同步更新该书批注的逻辑页码
    db.updateBookPageOffset(rebuilt.id, rebuilt.pageOffset);

    // 迁移章节学习状态与要点骨架：
    // 1) 优先按完整祖先路径键精确匹配；
    // 2) 次选按「父标题 + 自身标题」组合键匹配；
    // 3) 仅当旧目录与新目录中该纯标题均全局唯一时才回退纯标题匹配；
    //    并限制每个旧节点最多迁移一次，杜绝同名小节（如多章「第一节 概述」）互相串染。
    if (oldNodes.isNotEmpty) {
      final newNodes = db.listTocNodes(rebuilt.id, substantiveOnly: false);
      final newById = {for (final n in newNodes) n.id: n};
      final newTitleCounts = <String, int>{};
      for (final node in newNodes) {
        final selfKey = _normalizeNodeMatchKey(node.title);
        if (selfKey.isNotEmpty) {
          newTitleCounts[selfKey] = (newTitleCounts[selfKey] ?? 0) + 1;
        }
      }

      final matchedPairs = <({TocNode target, TocNode source})>[];
      final usedOldIds = <String>{};
      final matchedNewIds = <String>{};

      // 第一轮：完整路径键 / 父子组合键精确匹配
      for (final node in newNodes) {
        final pathKey = buildNormPathKey(node, newById);
        TocNode? matched = oldByPath[pathKey];
        if (matched == null || usedOldIds.contains(matched.id)) {
          final parentSelfKey = buildParentSelfKey(node, newById);
          final cand = oldByParentSelf[parentSelfKey];
          if (cand != null && !usedOldIds.contains(cand.id)) {
            matched = cand;
          } else {
            matched = null;
          }
        }
        if (matched != null) {
          usedOldIds.add(matched.id);
          matchedNewIds.add(node.id);
          matchedPairs.add((target: node, source: matched));
        }
      }

      // 第二轮：仅对旧目录与新目录均全局唯一的纯标题进行回退匹配（兼容重提后补出上层“篇”结构）
      for (final node in newNodes) {
        if (matchedNewIds.contains(node.id)) continue;
        final selfKey = _normalizeNodeMatchKey(node.title);
        if (selfKey.isEmpty) continue;
        if (oldTitleCounts[selfKey] == 1 && newTitleCounts[selfKey] == 1) {
          final cand = oldByUniqueTitle[selfKey];
          if (cand != null && !usedOldIds.contains(cand.id)) {
            usedOldIds.add(cand.id);
            matchedNewIds.add(node.id);
            matchedPairs.add((target: node, source: cand));
          }
        }
      }

      for (final pair in matchedPairs) {
        final node = pair.target;
        final matched = pair.source;
        if (matched.status != ChapterStatus.unstudied ||
            matched.manualStatusOverride ||
            matched.nextReviewAt != null ||
            matched.reviewStage > 0) {
          db.updateChapterStatus(
            chapterId: node.id,
            status: matched.status,
            manualOverride: matched.manualStatusOverride,
            nextReviewAt: matched.nextReviewAt,
            reviewStage: matched.reviewStage,
          );
        }
        if (matched.keyPoints.isNotEmpty) {
          db.updateChapterSummary(
            chapterId: node.id,
            keyPoints: matched.keyPoints,
            modelId: matched.summaryModelId,
            modelLabel: matched.summaryModelLabel,
          );
        }
      }
    }

    return db.getBook(rebuilt.id) ?? rebuilt;
  }

  static String _normalizeNodeMatchKey(String title) {
    return title
        .toLowerCase()
        .replaceAll(RegExp(r'[\s\u3000\|｜·•—–\-_\.\u2026:：;；,，。、\(\)（）]'), '');
  }

  /// Extracts per-page paragraphs and PDFium normalized bounding boxes using `pdfrx`.
  Future<({List<RawOutlineItem> outline, List<ExtractedPageData> pages})>
  _extractPdfDocument(
    String pdfPath, {
    void Function(IndexingProgress progress)? onProgress,
  }) async {
    final doc = await PdfDocument.openFile(pdfPath);
    try {
      final rawOutlineNodes = await doc.loadOutline();
      List<RawOutlineItem> convertOutline(List<PdfOutlineNode> nodes) {
        return nodes
            .map(
              (n) => RawOutlineItem(
                title: n.title,
                pageNumber: n.dest?.pageNumber,
                children: convertOutline(n.children),
              ),
            )
            .toList(growable: false);
      }

      final outline = convertOutline(rawOutlineNodes);
      final pages = <ExtractedPageData>[];
      final total = doc.pages.length;

      for (var i = 0; i < total; i++) {
        final pdfPage = doc.pages[i];
        final pageText = await pdfPage.loadText();
        final fullText = pageText?.fullText ?? '';
        final w = pdfPage.width > 0 ? pdfPage.width : 1.0;
        final h = pdfPage.height > 0 ? pdfPage.height : 1.0;

        final paragraphs = pageText == null
            ? const <({String text, List<NormalizedBBox> bboxes})>[]
            : _groupFragmentsIntoParagraphs(
                pageText: pageText,
                pageWidth: w,
                pageHeight: h,
              );

        pages.add(
          ExtractedPageData(
            physicalPage: i + 1,
            fullText: fullText,
            paragraphs: paragraphs,
          ),
        );

        if (i % 8 == 0 || i == total - 1) {
          onProgress?.call(
            IndexingProgress(
              stage: '解析原书文本与坐标',
              progress: 0.1 + 0.6 * ((i + 1) / total.clamp(1, 100000)),
              detail: '第 ${i + 1} / $total 页',
            ),
          );
          // Yield to event loop so desktop/mobile 120Hz UI stays fluid
          await Future<void>.delayed(Duration.zero);
        }
      }

      return (outline: outline, pages: pages);
    } finally {
      await doc.dispose();
    }
  }

  List<({String text, List<NormalizedBBox> bboxes})>
  _groupFragmentsIntoParagraphs({
    required PdfPageRawText pageText,
    required double pageWidth,
    required double pageHeight,
  }) {
    final fullText = pageText.fullText;
    final charRects = pageText.charRects;
    if (fullText.trim().isEmpty) return const [];
    if (charRects.length != fullText.length) {
      return fullText
          .split(RegExp(r'\n{2,}'))
          .map((s) => s.trim())
          .where((s) => s.isNotEmpty)
          .map((s) => (text: s, bboxes: const <NormalizedBBox>[]))
          .toList(growable: false);
    }

    NormalizedBBox toNorm(PdfRect rect) {
      final left = (rect.left / pageWidth).clamp(0.0, 1.0);
      final right = (rect.right / pageWidth).clamp(0.0, 1.0);
      final top = ((pageHeight - rect.top) / pageHeight).clamp(0.0, 1.0);
      final bottom = ((pageHeight - rect.bottom) / pageHeight).clamp(0.0, 1.0);
      return NormalizedBBox(
        left: left < right ? left : right,
        top: top < bottom ? top : bottom,
        right: right > left ? right : left,
        bottom: bottom > top ? bottom : top,
      );
    }

    // Group contiguous non-empty lines with exact bounding boxes from PDFium charRects
    final lines = <({String text, NormalizedBBox box})>[];
    var lineStart = 0;
    for (var idx = 0; idx <= fullText.length; idx++) {
      final atEnd = idx == fullText.length;
      if (!atEnd && fullText.codeUnitAt(idx) != 10) continue;
      final rawLine = fullText.substring(lineStart, idx).trim();
      if (rawLine.isNotEmpty) {
        double minL = 1.0, minT = 1.0, maxR = 0.0, maxB = 0.0;
        var hasRect = false;
        for (var c = lineStart; c < idx; c++) {
          if (fullText[c].trim().isEmpty) continue;
          final r = toNorm(charRects[c]);
          if (r.width <= 0 && r.height <= 0) continue;
          if (!hasRect) {
            minL = r.left;
            minT = r.top;
            maxR = r.right;
            maxB = r.bottom;
            hasRect = true;
          } else {
            if (r.left < minL) minL = r.left;
            if (r.top < minT) minT = r.top;
            if (r.right > maxR) maxR = r.right;
            if (r.bottom > maxB) maxB = r.bottom;
          }
        }
        lines.add((
          text: rawLine,
          box: hasRect
              ? NormalizedBBox(left: minL, top: minT, right: maxR, bottom: maxB)
              : const NormalizedBBox(left: 0.05, top: 0.05, right: 0.95, bottom: 0.1),
        ));
      }
      lineStart = idx + 1;
    }

    final results = <({String text, List<NormalizedBBox> bboxes})>[];
    final buf = StringBuffer();
    final boxes = <NormalizedBBox>[];
    double? lastBottom;

    void flush() {
      final text = buf.toString().replaceAll(RegExp(r'[ \t]{2,}'), ' ').trim();
      buf.clear();
      if (text.isNotEmpty) {
        results.add((text: text, bboxes: _mergeLineBoxes(boxes)));
      }
      boxes.clear();
    }

    for (final line in lines) {
      final verticalGap = lastBottom != null ? (line.box.top - lastBottom) : 0.0;
      if (buf.length >= 220 && verticalGap > 0.022) {
        flush();
      } else if (buf.length >= 620) {
        flush();
      }
      if (buf.isNotEmpty) buf.write('\n');
      buf.write(line.text);
      boxes.add(line.box);
      lastBottom = line.box.bottom;
    }
    flush();
    return results;
  }

  /// Merges adjacent horizontal fragments on the same visual line into compact
  /// normalized line bounding boxes (reduces DB size and gives crisp amber highlights).
  List<NormalizedBBox> _mergeLineBoxes(List<NormalizedBBox> input) {
    if (input.isEmpty) return const [];
    final merged = <NormalizedBBox>[];
    for (final box in input) {
      if (box.width <= 0 || box.height <= 0) continue;
      if (merged.isEmpty) {
        merged.add(box);
        continue;
      }
      final prev = merged.last;
      final sameLine = (box.top - prev.top).abs() < 0.012 &&
          (box.bottom - prev.bottom).abs() < 0.014;
      if (sameLine) {
        merged[merged.length - 1] = NormalizedBBox(
          left: box.left < prev.left ? box.left : prev.left,
          top: box.top < prev.top ? box.top : prev.top,
          right: box.right > prev.right ? box.right : prev.right,
          bottom: box.bottom > prev.bottom ? box.bottom : prev.bottom,
        );
      } else {
        merged.add(box);
      }
    }
    return merged.take(18).toList(growable: false);
  }

  static final RegExp _partHeadingRe = RegExp(
    r'^(?:第\s*[一二三四五六七八九十百千万零〇两\d]+\s*[篇编部]|(?:上|中|下)\s*篇|part\s+[ivx\d]+)(?:[\s:：\-—\.]|$)',
    caseSensitive: false,
  );

  // ===========================================================================
  // 层级目录解析与知识点提取单元规划（纯函数，供 UI 与单元测试直接调用）
  // ===========================================================================

  /// 构建兼容「纯章」「章 -> 节」「篇 -> 章 -> 节」及缺失 `parentId` 时按 `level` 推断的目录树。
  static _TocHierarchy _buildTocHierarchy(
    List<TocNode> allNodes, {
    List<TocNode>? extraEnsureNodes,
  }) {
    if (allNodes.isEmpty && (extraEnsureNodes == null || extraEnsureNodes.isEmpty)) {
      return const _TocHierarchy(
        orderedNodes: [],
        byId: {},
        indexById: {},
        childrenByParent: {},
        roots: [],
      );
    }

    final hasSubstantive = allNodes.any((n) => n.isSubstantive);
    final ordered = <TocNode>[];
    final seenIds = <String>{};

    for (final n in allNodes) {
      if (hasSubstantive && !n.isSubstantive) continue;
      if (seenIds.add(n.id)) {
        ordered.add(n);
      }
    }
    if (extraEnsureNodes != null) {
      for (final n in extraEnsureNodes) {
        if (seenIds.add(n.id)) {
          ordered.add(n);
        }
      }
    }

    final byId = <String, TocNode>{for (final n in ordered) n.id: n};
    final indexById = <String, int>{
      for (var i = 0; i < ordered.length; i++) ordered[i].id: i,
    };
    final childrenByParent = <String, List<TocNode>>{};
    final parentByChild = <String, String>{};
    final roots = <TocNode>[];
    final levelStack = <({String id, int level})>[];

    bool createsCycle(String childId, String candidateParentId) {
      var cur = candidateParentId;
      var guard = 0;
      while (cur.isNotEmpty && guard < ordered.length + 2) {
        if (cur == childId) return true;
        cur = parentByChild[cur] ?? '';
        guard++;
      }
      return false;
    }

    for (final node in ordered) {
      var effectiveParent = '';
      if (node.parentId.isNotEmpty &&
          node.parentId != node.id &&
          byId.containsKey(node.parentId) &&
          !createsCycle(node.id, node.parentId)) {
        effectiveParent = node.parentId;
      } else {
        while (levelStack.isNotEmpty && levelStack.last.level >= node.level) {
          levelStack.removeLast();
        }
        if (levelStack.isNotEmpty && !createsCycle(node.id, levelStack.last.id)) {
          effectiveParent = levelStack.last.id;
        }
      }

      if (effectiveParent.isEmpty) {
        roots.add(node);
      } else {
        parentByChild[node.id] = effectiveParent;
        childrenByParent.putIfAbsent(effectiveParent, () => []).add(node);
      }

      while (levelStack.isNotEmpty && levelStack.last.level >= node.level) {
        levelStack.removeLast();
      }
      levelStack.add((id: node.id, level: node.level));
    }

    return _TocHierarchy(
      orderedNodes: ordered,
      byId: byId,
      indexById: indexById,
      childrenByParent: childrenByParent,
      roots: roots,
    );
  }

  /// 递归按目录顺序收集 [node] 下属的全部最细有效子节点（叶节点）；
  /// 若 [node] 自身无子节点，则返回 `[node]`。
  static List<TocNode> _collectLeafUnitsForNode(
    TocNode node,
    _TocHierarchy hierarchy,
  ) {
    final resolved = hierarchy.byId[node.id] ?? node;
    final directChildren = hierarchy.childrenByParent[resolved.id];
    if (directChildren == null || directChildren.isEmpty) {
      return [resolved];
    }
    final leaves = <TocNode>[];
    final visited = <String>{resolved.id};

    void dfs(TocNode current) {
      final kids = hierarchy.childrenByParent[current.id];
      if (kids == null || kids.isEmpty) {
        leaves.add(current);
        return;
      }
      var descended = false;
      for (final kid in kids) {
        if (visited.add(kid.id)) {
          descended = true;
          dfs(kid);
        }
      }
      if (!descended) {
        leaves.add(current);
      }
    }

    for (final kid in directChildren) {
      if (visited.add(kid.id)) {
        dfs(kid);
      }
    }
    return leaves.isEmpty ? [resolved] : leaves;
  }

  /// 统计非叶节点 [node] 子树中“名下全部叶节点均未提取，但旧版父节点自身存有 keyPoints”的
  /// 旧版遗留知识点节点列表（按目录顺序且避免祖先与后代重复计入）。
  static List<TocNode> _collectLegacyOwnKeyPointNodes(
    TocNode node,
    _TocHierarchy hierarchy, {
    Set<String>? visited,
  }) {
    final guard = visited ?? <String>{};
    final resolved = hierarchy.byId[node.id] ?? node;
    if (!guard.add(resolved.id)) return const [];

    final directChildren = hierarchy.childrenByParent[resolved.id];
    if (directChildren == null || directChildren.isEmpty) {
      return const [];
    }

    final subtreeLeaves = _collectLeafUnitsForNode(resolved, hierarchy);
    final anyLeafExtracted = subtreeLeaves.any((u) => u.keyPoints.isNotEmpty);
    if (!anyLeafExtracted) {
      // 子树中所有最细小节均未提取：优先向下检查各中间父章的旧版数据；若中间无旧版数据则兜底采用当前节点自身
      final childLegacy = <TocNode>[];
      for (final kid in directChildren) {
        childLegacy.addAll(
          _collectLegacyOwnKeyPointNodes(kid, hierarchy, visited: guard),
        );
      }
      if (childLegacy.isNotEmpty) {
        return childLegacy;
      }
      return resolved.keyPoints.isNotEmpty ? [resolved] : const [];
    }

    // 若部分子节已提取（例如「篇」下第 1 章已按节提完、第 2 章仅保留旧版整章数据），
    // 仅对“子节全未提”的分支检查旧版数据，避免与已提取子节重复叠加。
    final branchLegacy = <TocNode>[];
    for (final kid in directChildren) {
      final kidKids = hierarchy.childrenByParent[kid.id];
      if (kidKids == null || kidKids.isEmpty) continue;
      branchLegacy.addAll(
        _collectLegacyOwnKeyPointNodes(kid, hierarchy, visited: guard),
      );
    }
    return branchLegacy;
  }

  /// 判断 [node] 在目录树 [allNodes] 中是否为叶节点（即下属无子节点）。
  static bool isLeafTocNode(TocNode node, List<TocNode> allNodes) {
    final hierarchy = _buildTocHierarchy(allNodes);
    final kids = hierarchy.childrenByParent[node.id];
    return kids == null || kids.isEmpty;
  }

  /// 解析全书“章级”分组列表（供批量提取面板按章勾选展示，复用统一树解析）：
  /// - 若存在「篇 -> 章 -> 节」三层结构，返回各「篇」下属的「章」及顶层独立章；
  /// - 若为常规「章 -> 节」或平级目录，直接返回顶层各「章」。
  static List<TocNode> resolveChapterGroups(List<TocNode> allNodes) {
    final hierarchy = _buildTocHierarchy(allNodes);
    if (hierarchy.roots.isEmpty) return const [];
    final hasParts = hierarchy.roots.any((r) {
      final kids = hierarchy.childrenByParent[r.id];
      return kids != null &&
          kids.isNotEmpty &&
          _partHeadingRe.hasMatch(r.title.trim());
    });
    if (!hasParts) {
      return List<TocNode>.unmodifiable(hierarchy.roots);
    }
    final result = <TocNode>[];
    for (final root in hierarchy.roots) {
      final kids = hierarchy.childrenByParent[root.id];
      if (kids != null &&
          kids.isNotEmpty &&
          _partHeadingRe.hasMatch(root.title.trim())) {
        result.addAll(kids);
      } else {
        result.add(root);
      }
    }
    return List<TocNode>.unmodifiable(result);
  }

  /// 权威解析待提取的目录单元列表（自动将「篇/章」展开为最细有效「小节」）：
  /// - 给定全书所有正文目录节点 [allNodes] 与可选的选中范围 [selectedRoots]；
  /// - 若 [selectedRoots] 为 `null`，覆盖全书全部目录；若传入空列表 `[]`，返回空列表；
  /// - 对每个目标节点：若有子节点，则自动递归展开为其全部最细有效子节点（小节）；
  ///   若无子节点，则提取单元为该节点本身；
  /// - 返回按原书目录顺序去重排列的最终提取单元列表。
  static List<TocNode> resolveExtractionUnits(
    List<TocNode> allNodes, {
    List<TocNode>? selectedRoots,
  }) {
    if (selectedRoots != null && selectedRoots.isEmpty) {
      return const [];
    }
    if (allNodes.isEmpty) {
      if (selectedRoots == null) return const [];
      final seen = <String>{};
      return [
        for (final n in selectedRoots)
          if (seen.add(n.id)) n,
      ];
    }

    final hierarchy = _buildTocHierarchy(
      allNodes,
      extraEnsureNodes: selectedRoots,
    );
    final targets = selectedRoots ?? hierarchy.roots;
    final collected = <TocNode>[];
    final seenIds = <String>{};

    for (final target in targets) {
      final leaves = _collectLeafUnitsForNode(target, hierarchy);
      for (final leaf in leaves) {
        if (seenIds.add(leaf.id)) {
          collected.add(leaf);
        }
      }
    }

    // 严格按原书目录原始顺序稳定排列
    final fallbackOrder = <String, int>{
      for (var i = 0; i < collected.length; i++) collected[i].id: i,
    };
    collected.sort((a, b) {
      final ia = hierarchy.indexById[a.id];
      final ib = hierarchy.indexById[b.id];
      if (ia != null && ib != null) return ia.compareTo(ib);
      if (ia != null) return -1;
      if (ib != null) return 1;
      return (fallbackOrder[a.id] ?? 0).compareTo(fallbackOrder[b.id] ?? 0);
    });
    return List<TocNode>.unmodifiable(collected);
  }

  /// 汇总单个目录节点（可能是篇、章或节）的知识点覆盖进度与条数：
  /// - 叶节点：`totalUnits = 1`，`extractedUnits = 0/1`，`totalKeyPoints = node.keyPoints.length`；
  /// - 非叶节点（章/篇）：统计所有最细后代子节 `leafUnits` 的完成数、待提列表与知识点之和；
  /// - 旧数据兼容：若子节全为空但旧版本曾在章节点自身存过知识点，通过 `legacyOwnKeyPointsCount` 暴露。
  static NodeKnowledgeSummary summarizeNodeKnowledge(
    TocNode node,
    List<TocNode> allNodes,
  ) {
    final hierarchy = _buildTocHierarchy(allNodes, extraEnsureNodes: [node]);
    final resolved = hierarchy.byId[node.id] ?? node;
    final directChildren = hierarchy.childrenByParent[resolved.id];

    if (directChildren == null || directChildren.isEmpty) {
      final hasKp = resolved.keyPoints.isNotEmpty;
      return (
        extractedUnits: hasKp ? 1 : 0,
        totalUnits: 1,
        totalKeyPoints: resolved.keyPoints.length,
        legacyOwnKeyPointsCount: 0,
        leafUnits: List<TocNode>.unmodifiable([resolved]),
        pendingUnits: hasKp
            ? const <TocNode>[]
            : List<TocNode>.unmodifiable([resolved]),
      );
    }

    final leafUnits = _collectLeafUnitsForNode(resolved, hierarchy);
    var extractedUnits = 0;
    var totalKeyPoints = 0;
    final pendingUnits = <TocNode>[];

    for (final leaf in leafUnits) {
      if (leaf.keyPoints.isNotEmpty) {
        extractedUnits++;
        totalKeyPoints += leaf.keyPoints.length;
      } else {
        pendingUnits.add(leaf);
      }
    }

    final legacyNodes = _collectLegacyOwnKeyPointNodes(resolved, hierarchy);
    final legacyOwnKeyPointsCount = legacyNodes.fold<int>(
      0,
      (sum, n) => sum + n.keyPoints.length,
    );

    return (
      extractedUnits: extractedUnits,
      totalUnits: leafUnits.length,
      totalKeyPoints: totalKeyPoints,
      legacyOwnKeyPointsCount: legacyOwnKeyPointsCount,
      leafUnits: List<TocNode>.unmodifiable(leafUnits),
      pendingUnits: List<TocNode>.unmodifiable(pendingUnits),
    );
  }

  /// 汇总整本书按最细有效提取单元（小节，或无子节的章）计算的知识点提取进度与总数。
  static NodeKnowledgeSummary summarizeBookKnowledge(List<TocNode> allNodes) {
    final hierarchy = _buildTocHierarchy(allNodes);
    final leafUnits = resolveExtractionUnits(allNodes);
    var extractedUnits = 0;
    var totalKeyPoints = 0;
    final pendingUnits = <TocNode>[];

    for (final leaf in leafUnits) {
      if (leaf.keyPoints.isNotEmpty) {
        extractedUnits++;
        totalKeyPoints += leaf.keyPoints.length;
      } else {
        pendingUnits.add(leaf);
      }
    }

    final visitedLegacy = <String>{};
    var legacyOwnKeyPointsCount = 0;
    for (final root in hierarchy.roots) {
      final legacyNodes = _collectLegacyOwnKeyPointNodes(
        root,
        hierarchy,
        visited: visitedLegacy,
      );
      for (final n in legacyNodes) {
        legacyOwnKeyPointsCount += n.keyPoints.length;
      }
    }

    return (
      extractedUnits: extractedUnits,
      totalUnits: leafUnits.length,
      totalKeyPoints: totalKeyPoints,
      legacyOwnKeyPointsCount: legacyOwnKeyPointsCount,
      leafUnits: leafUnits,
      pendingUnits: List<TocNode>.unmodifiable(pendingUnits),
    );
  }

  /// 按目录顺序聚合展示指定节点（篇 / 章 / 节）下已提取的知识点分组列表：
  /// - 叶节点：若已提取则返回 `[(section: node, keyPoints: node.keyPoints)]`；
  /// - 非叶节点（章/篇）：按目录顺序聚合所有已提取的最细子节分组；
  /// - 向后兼容：若所有子节均未提取但旧版父章（或篇下旧版章）自身保留有 `keyPoints`，兜底返回对应分组。
  static List<({TocNode section, List<ChapterKeyPoint> keyPoints})>
  collectGroupedKeyPoints(TocNode node, List<TocNode> allNodes) {
    final hierarchy = _buildTocHierarchy(allNodes, extraEnsureNodes: [node]);
    final resolved = hierarchy.byId[node.id] ?? node;
    final directChildren = hierarchy.childrenByParent[resolved.id];

    if (directChildren == null || directChildren.isEmpty) {
      if (resolved.keyPoints.isEmpty) return const [];
      return [(section: resolved, keyPoints: resolved.keyPoints)];
    }

    final leafUnits = _collectLeafUnitsForNode(resolved, hierarchy);
    final groups = <({TocNode section, List<ChapterKeyPoint> keyPoints})>[];
    for (final leaf in leafUnits) {
      if (leaf.keyPoints.isNotEmpty) {
        groups.add((section: leaf, keyPoints: leaf.keyPoints));
      }
    }
    if (groups.isNotEmpty) {
      return List.unmodifiable(groups);
    }

    // 兜底兼容旧版仅在父章/篇节点上提取的数据
    final legacyNodes = _collectLegacyOwnKeyPointNodes(resolved, hierarchy);
    return List.unmodifiable([
      for (final legacy in legacyNodes)
        if (legacy.keyPoints.isNotEmpty)
          (section: legacy, keyPoints: legacy.keyPoints),
    ]);
  }

  // ===========================================================================
  // 正文分块、自然密度引导与精准去重
  // ===========================================================================

  /// 为单个分块从段落列表中按预算组装正文上下文：
  /// - 当正文未超出预算时 100% 完整保留，零采样丢失；
  /// - 仅在极端超长块超出 [maxBodyChars] 时，按多桶跨桶轮询（round-robin）均匀覆盖首、中、尾全页段，
  ///   优先纳入含剂量/禁忌/表格语义标签的高密度段，避免旧版硬切 8 桶及只从头塞满导致丢弃后半段的问题。
  static ({String contextText, String combinedRaw}) _selectChapterContext(
    List<ParagraphRecord> paras, {
    required int maxBodyChars,
  }) {
    if (paras.isEmpty || maxBodyChars <= 0) {
      return (contextText: '', combinedRaw: '');
    }

    String formatLine(ParagraphRecord para, {int? maxTextChars}) {
      final logical = para.logicalPage > 0 ? para.logicalPage : para.physicalPage;
      final raw = para.text.trim();
      final body = (maxTextChars != null && raw.length > maxTextChars)
          ? '${raw.substring(0, maxTextChars)}…'
          : raw;
      return '[P.${para.physicalPage}/书P.$logical] $body\n';
    }

    final totalLen = paras.fold<int>(
      0,
      (sum, p) => sum + p.text.trim().length + 20,
    );

    final selected = <ParagraphRecord>[];
    if (totalLen <= maxBodyChars) {
      selected.addAll(paras);
    } else {
      // 动态决定温和均匀分桶数（随预算和段落数伸缩，彻底取消硬切 8 桶限制）
      final desiredBuckets = (maxBodyChars / 320).floor().clamp(10, 32);
      final bucketCount = paras.length < desiredBuckets
          ? paras.length
          : desiredBuckets;

      // 每个桶内部按信息密度（语义标签 + 适中段长 + 桶首过渡段）预排优先级
      final bucketQueues = <List<int>>[];
      for (var b = 0; b < bucketCount; b++) {
        final start = (b * paras.length) ~/ bucketCount;
        final end = ((b + 1) * paras.length) ~/ bucketCount;
        if (start >= end) continue;
        final ranked = <int>[for (var idx = start; idx < end; idx++) idx];
        ranked.sort((ia, ib) {
          int scoreOf(int idx) {
            final p = paras[idx];
            var score = p.tags.length * 5;
            if (p.text.length >= 60 && p.text.length <= 600) score += 2;
            if (idx == start) score += 1;
            return score;
          }

          final diff = scoreOf(ib).compareTo(scoreOf(ia));
          return diff != 0 ? diff : ia.compareTo(ib);
        });
        bucketQueues.add(ranked);
      }

      // 跨桶轮询抽取，确保首、中、尾全范围均衡铺满预算而不只堆积在开头几页
      final chosenIndices = <int>{};
      var estimatedLen = 0;
      var round = 0;
      var progressed = true;
      while (progressed && estimatedLen < maxBodyChars) {
        progressed = false;
        for (final queue in bucketQueues) {
          if (round >= queue.length) continue;
          progressed = true;
          final idx = queue[round];
          if (chosenIndices.add(idx)) {
            final est = paras[idx].text.trim().length + 20;
            estimatedLen += est;
            if (estimatedLen >= maxBodyChars + 260) {
              break;
            }
          }
        }
        round++;
      }

      final orderedIndices = chosenIndices.toList()..sort();
      for (final idx in orderedIndices) {
        selected.add(paras[idx]);
      }
    }

    final contextBuf = StringBuffer();
    final combinedText = StringBuffer();
    for (final para in selected) {
      final remaining = maxBodyChars - contextBuf.length;
      if (remaining < 48) break;
      final line = formatLine(para);
      if (line.length <= remaining) {
        contextBuf.write(line);
        combinedText.writeln(para.text.trim());
      } else {
        final allowedBody = (remaining - 24).clamp(24, para.text.trim().length);
        contextBuf.write(formatLine(para, maxTextChars: allowedBody));
        final trimmed = para.text.trim();
        combinedText.writeln(
          trimmed.length > allowedBody
              ? trimmed.substring(0, allowedBody)
              : trimmed,
        );
        break;
      }
    }
    return (
      contextText: contextBuf.toString().trim(),
      combinedRaw: combinedText.toString().trim(),
    );
  }

  static bool _isFatalBatchError(Object error) {
    final msg = '$error'.toLowerCase();
    return msg.contains('api key') ||
        msg.contains('密钥') ||
        msg.contains('401') ||
        msg.contains('insufficient') ||
        msg.contains('余额不足') ||
        msg.contains('402') ||
        msg.contains('尚未下载') ||
        msg.contains('无效的本地模型') ||
        msg.contains('扫描图片版');
  }

  static bool _isRetryableAiError(Object error) {
    if (error is AiRequestCancelled) return false;
    if (_isFatalBatchError(error)) return false;
    if (error is TimeoutException ||
        error is SocketException ||
        error is HttpException ||
        error is HandshakeException) {
      return true;
    }
    final msg = '$error'.toLowerCase();
    return msg.contains('429') ||
        msg.contains('限流') ||
        msg.contains('频繁') ||
        msg.contains('繁忙') ||
        msg.contains('500') ||
        msg.contains('502') ||
        msg.contains('503') ||
        msg.contains('504') ||
        msg.contains('timeout') ||
        msg.contains('超时') ||
        msg.contains('中断') ||
        msg.contains('connection') ||
        msg.contains('socket');
  }

  static bool _looksLikeJsonModeUnsupportedError(Object error) {
    if (_isFatalBatchError(error)) return false;
    final msg = '$error'.toLowerCase();
    return msg.contains('response_format') ||
        msg.contains('json_object') ||
        msg.contains('json mode') ||
        msg.contains('400');
  }

  /// 为单个章/节加载正文段落（含多层兜底，确保小节跨页、扉页、微偏或旧库缺段都能稳定拿到原文）。
  Future<List<ParagraphRecord>> _loadNodeParagraphsWithFallback({
    required PureBook book,
    required TocNode chapter,
  }) async {
    var paras = db.listParagraphsForTocNode(
      book.id,
      chapter,
      substantiveOnly: true,
    );

    // 兜底 1：若该节少量页面被前处理误标为非正文，放宽读取非空段落
    if (paras.isEmpty) {
      paras = db
          .listParagraphsForTocNode(book.id, chapter, substantiveOnly: false)
          .where((p) => p.text.replaceAll(RegExp(r'\s+'), '').length >= 4)
          .toList(growable: false);
    }

    final minPage = chapter.startPage <= chapter.endPage
        ? chapter.startPage
        : chapter.endPage;
    final maxPage = chapter.endPage >= chapter.startPage
        ? chapter.endPage
        : chapter.startPage;

    // 兜底 2：若小节起止页落在插图页/章扉页或页码偏移 1 页，向相邻页温和探测
    if (paras.isEmpty) {
      final allParas = db.listBookParagraphs(book.id, substantiveOnly: false);
      final probeStart = (minPage - 1).clamp(1, 999999);
      final probeEnd = maxPage + 1;
      paras = allParas
          .where(
            (p) =>
                p.physicalPage >= probeStart &&
                p.physicalPage <= probeEnd &&
                p.text.replaceAll(RegExp(r'\s+'), '').length >= 6,
          )
          .toList(growable: false);

      // 兜底 3：若数据库缺少该页文字但原书 PDF 存在，现场按需读取对应页码文本层
      if (paras.isEmpty &&
          book.pdfPath.isNotEmpty &&
          await File(book.pdfPath).exists()) {
        paras = await _extractLivePdfParagraphsForRange(
          book: book,
          chapter: chapter,
          startPage: minPage,
          endPage: maxPage + 1,
        );
      }

      if (paras.isEmpty) {
        if (allParas.isEmpty) {
          throw StateError('本书为扫描图片版 PDF（未提取到可选文字层），暂无法提炼知识点。');
        }
        throw StateError(
          '本节页码范围（P.$minPage–$maxPage）未提取到正文文字，可能为纯插图页或页码偏移未校准，请先重新提取目录或校准页码偏移。',
        );
      }
    }

    return paras;
  }

  /// 当数据库未索引某几页文本但本地 PDF 存在时，按需从 PDFium 实时提取该页码区间文本。
  Future<List<ParagraphRecord>> _extractLivePdfParagraphsForRange({
    required PureBook book,
    required TocNode chapter,
    required int startPage,
    required int endPage,
  }) async {
    PdfDocument? doc;
    try {
      doc = await PdfDocument.openFile(book.pdfPath);
      final total = doc.pages.length;
      if (total == 0) return const [];
      final from = startPage.clamp(1, total);
      final to = endPage.clamp(from, (from + 12).clamp(from, total));
      final out = <ParagraphRecord>[];
      for (var pageNo = from; pageNo <= to; pageNo++) {
        final pageText = await doc.pages[pageNo - 1].loadText();
        final full = (pageText?.fullText ?? '').trim();
        if (full.replaceAll(RegExp(r'\s+'), '').length < 6) continue;
        final parts = full
            .split(RegExp(r'\n{2,}'))
            .map((s) => s.trim())
            .where((s) => s.isNotEmpty)
            .toList(growable: false);
        for (var idx = 0; idx < parts.length; idx++) {
          out.add(
            ParagraphRecord(
              id: '${book.id}_live_p${pageNo}_$idx',
              bookId: book.id,
              chapterId: chapter.id,
              physicalPage: pageNo,
              logicalPage: book.toLogicalPage(pageNo),
              paraIndex: idx,
              text: parts[idx],
              tags: SemanticTagger.tagParagraph(parts[idx]),
              isSubstantive: true,
              headingPath: chapter.title,
            ),
          );
        }
      }
      return out;
    } catch (_) {
      return const [];
    } finally {
      await doc?.dispose();
    }
  }

  /// 将正文段落切分为连续精读分块（云端与本地离线模型共用）：
  /// - 当传入 [maxPagesPerChunk] 时，优先按自然物理页边界顺序打包，绝不无故撕裂同一页文本，
  ///   同时确保每块既不超过 [chunkMaxChars] 字也不超过 [maxPagesPerChunk] 页；
  /// - 仅当极端超长节点超出 `maxChunks` 块预算时，才均分为 `maxChunks` 段并在每段内执行温和均匀采样。
  static List<
    ({String contextText, String combinedRaw, int startPage, int endPage})
  >
  buildContextChunks(
    List<ParagraphRecord> paras, {
    int singleChunkLimit = 16000,
    int chunkMaxChars = 15000,
    int maxChunks = 12,
    int? maxPagesPerChunk,
  }) {
    final cleanParas = paras
        .where((p) => p.text.trim().isNotEmpty)
        .toList(growable: false);
    if (cleanParas.isEmpty) return const [];

    String formatLine(ParagraphRecord para) {
      final logical = para.logicalPage > 0 ? para.logicalPage : para.physicalPage;
      return '[P.${para.physicalPage}/书P.$logical] ${para.text.trim()}\n';
    }

    ({String contextText, String combinedRaw, int startPage, int endPage})
    packFull(List<ParagraphRecord> group) {
      final ctxBuf = StringBuffer();
      final rawBuf = StringBuffer();
      for (final p in group) {
        final trimmed = p.text.trim();
        if (trimmed.isEmpty) continue;
        ctxBuf.write(formatLine(p));
        rawBuf.writeln(trimmed);
      }
      return (
        contextText: ctxBuf.toString().trim(),
        combinedRaw: rawBuf.toString().trim(),
        startPage: group.first.physicalPage,
        endPage: group.last.physicalPage,
      );
    }

    final totalBodyChars = cleanParas.fold<int>(
      0,
      (sum, p) => sum + p.text.trim().length,
    );
    final distinctPages = <int>{for (final p in cleanParas) p.physicalPage};
    final withinSinglePageCap =
        maxPagesPerChunk == null || distinctPages.length <= maxPagesPerChunk;
    if (totalBodyChars <= singleChunkLimit && withinSinglePageCap) {
      final packed = packFull(cleanParas);
      return packed.contextText.isEmpty ? const [] : [packed];
    }

    // 顺序连续打包，每块目标 <= chunkMaxChars 字（若设定 maxPagesPerChunk 则优先按物理页边界切分）
    final rawChunks = <List<ParagraphRecord>>[];
    if (maxPagesPerChunk != null && maxPagesPerChunk >= 1) {
      // 按连续物理页分组，避免把同一页拆散到相邻两块
      final pageGroups = <({int page, List<ParagraphRecord> paras, int chars})>[];
      for (final para in cleanParas) {
        final len = para.text.trim().length;
        if (pageGroups.isNotEmpty && pageGroups.last.page == para.physicalPage) {
          pageGroups.last.paras.add(para);
          pageGroups[pageGroups.length - 1] = (
            page: para.physicalPage,
            paras: pageGroups.last.paras,
            chars: pageGroups.last.chars + len,
          );
        } else {
          pageGroups.add((page: para.physicalPage, paras: [para], chars: len));
        }
      }

      var current = <ParagraphRecord>[];
      var currentChars = 0;
      var currentPages = 0;
      for (final pg in pageGroups) {
        final exceedsChars =
            current.isNotEmpty && (currentChars + pg.chars > chunkMaxChars);
        final exceedsPages =
            current.isNotEmpty && (currentPages >= maxPagesPerChunk);
        if (exceedsChars || exceedsPages) {
          rawChunks.add(current);
          current = <ParagraphRecord>[];
          currentChars = 0;
          currentPages = 0;
        }
        // 单页自身超过 chunkMaxChars 时按段落继续保护性切分，其余情况整页原子加入
        if (pg.chars > chunkMaxChars && pg.paras.length > 1) {
          for (final para in pg.paras) {
            final pLen = para.text.trim().length;
            if (current.isNotEmpty && currentChars + pLen > chunkMaxChars) {
              rawChunks.add(current);
              current = <ParagraphRecord>[];
              currentChars = 0;
              currentPages = 0;
            }
            current.add(para);
            currentChars += pLen;
          }
          currentPages = 1;
        } else {
          current.addAll(pg.paras);
          currentChars += pg.chars;
          currentPages++;
        }
      }
      if (current.isNotEmpty) {
        rawChunks.add(current);
      }
    } else {
      var current = <ParagraphRecord>[];
      var currentBodyChars = 0;
      for (final para in cleanParas) {
        final bodyLen = para.text.trim().length;
        if (current.isNotEmpty && currentBodyChars + bodyLen > chunkMaxChars) {
          rawChunks.add(current);
          current = <ParagraphRecord>[];
          currentBodyChars = 0;
        }
        current.add(para);
        currentBodyChars += bodyLen;
      }
      if (current.isNotEmpty) {
        rawChunks.add(current);
      }
    }

    if (rawChunks.isEmpty) return const [];

    final grouped = <List<ParagraphRecord>>[];
    if (rawChunks.length <= maxChunks) {
      grouped.addAll(rawChunks);
    } else {
      // 极端超大节点：均匀切分至 maxChunks 段并在每段内温和采样
      for (var c = 0; c < maxChunks; c++) {
        final from = (c * cleanParas.length) ~/ maxChunks;
        final to = ((c + 1) * cleanParas.length) ~/ maxChunks;
        if (from < to) {
          grouped.add(cleanParas.sublist(from, to));
        }
      }
    }

    final chunks =
        <({String contextText, String combinedRaw, int startPage, int endPage})>[];
    for (final group in grouped) {
      final groupBodyChars = group.fold<int>(
        0,
        (sum, p) => sum + p.text.trim().length,
      );
      if (groupBodyChars <= chunkMaxChars + 800) {
        final packed = packFull(group);
        if (packed.contextText.isNotEmpty) {
          chunks.add(packed);
        }
      } else {
        // 预留页码前缀字符开销，保证正文有效字符预算贴近 chunkMaxChars
        final prefixAllowance = (group.length * 18).clamp(180, 2400);
        final sel = _selectChapterContext(
          group,
          maxBodyChars: chunkMaxChars + prefixAllowance,
        );
        if (sel.contextText.isNotEmpty) {
          chunks.add((
            contextText: sel.contextText,
            combinedRaw: sel.combinedRaw,
            startPage: group.first.physicalPage,
            endPage: group.last.physicalPage,
          ));
        }
      }
    }
    return chunks;
  }

  /// 云端逐页精读分块入口：
  /// - 缩小单块预算至约 3–4 页（`singleChunkLimit = 5200`、`chunkMaxChars = 4600`、`maxPagesPerChunk = 4`），
  ///   彻底杜绝大模型一次性吞 10+ 页时只提炼前 1–2 页便早停、丢失中后部正文的顽疾；
  /// - `maxChunks = 36` 支持 20–140 页超长章节 100% 连续无抽样通读。
  static List<
    ({String contextText, String combinedRaw, int startPage, int endPage})
  >
  buildCloudContextChunks(
    List<ParagraphRecord> paras, {
    int singleChunkLimit = 5200,
    int chunkMaxChars = 4600,
    int maxPagesPerChunk = 4,
    int maxChunks = 36,
  }) => buildContextChunks(
    paras,
    singleChunkLimit: singleChunkLimit,
    chunkMaxChars: chunkMaxChars,
    maxPagesPerChunk: maxPagesPerChunk,
    maxChunks: maxChunks,
  );

  /// 识别指定分块页码区间内“具有实质教学正文但尚未被本轮提炼覆盖”的物理页码列表，
  /// 用于触发精准漏页补提（自动跳过低字数过渡页与章末纯思考题页）。
  static List<int> findUncoveredSubstantivePages(
    List<ParagraphRecord> chunkParas,
    List<ChapterKeyPoint> extractedPoints, {
    int minSubstantiveChars = 240,
  }) {
    if (chunkParas.isEmpty) return const [];
    final textByPage = <int, StringBuffer>{};
    for (final p in chunkParas) {
      final trimmed = p.text.trim();
      if (trimmed.isEmpty) continue;
      textByPage.putIfAbsent(p.physicalPage, StringBuffer.new).writeln(trimmed);
    }

    final substantivePages = <int>[];
    final sortedPages = textByPage.keys.toList()..sort();
    for (final pageNo in sortedPages) {
      final full = textByPage[pageNo]!.toString().trim();
      final compactLen = full.replaceAll(RegExp(r'\s+'), '').length;
      if (compactLen < minSubstantiveChars) continue;
      // 跳过章末纯思考题页（开头或前部显式标注“思考题”且篇幅较短）
      final head = full.length > 220 ? full.substring(0, 220) : full;
      final looksPureExercises =
          (head.contains('思考题') || head.contains('学习思考')) &&
          compactLen < 1400;
      if (looksPureExercises) continue;
      substantivePages.add(pageNo);
    }

    if (substantivePages.length < 2) return const [];
    final covered = <int>{for (final kp in extractedPoints) kp.page};
    return [
      for (final p in substantivePages)
        if (!covered.contains(p)) p,
    ];
  }

  /// 根据正文实际字数、跨越页数与分块状态生成自然动态密度引导提示，
  /// 彻底取消固定条数（如凑 8 条）的刻板限制。
  static String buildDensityGuidance({
    required int charCount,
    required int pageSpan,
    required int chunkIndex,
    required int totalChunks,
    bool isLocal = false,
  }) {
    final safeSpan = pageSpan.clamp(1, 99999);
    if (isLocal) {
      if (totalChunks > 1) {
        return '当前为本节连续精读的第 ${chunkIndex + 1}/$totalChunks 段（本段约 $charCount 字，跨 $safeSpan 页）。'
            '请完全根据本段原文的实际有效知识密度自然提炼，有多少实质考点提多少，'
            '严禁为凑固定条数而拆水，也严禁漏掉关键数值、剂量、禁忌或核心结论。';
      }
      if (charCount < 900) {
        return '本节正文较精炼（约 $charCount 字，跨 $safeSpan 页）。'
            '请按实际干货自然提炼（通常 1–4 条即可，内容极少可仅提 1–2 条），'
            '严禁为了凑固定条数而强行拆分注水。';
      }
      return '本节正文约 $charCount 字（跨 $safeSpan 页）。'
          '请完全根据原文实际内容与独立考点自然提炼，条数由干货密度决定，'
          '严禁凑固定条数，也严禁省略重要定义、机制、数值、剂量或禁忌条件。';
    }

    if (totalChunks > 1) {
      return '本节点正文较长，已按原文顺序连续切分为 $totalChunks 个完整精读分块，'
          '当前为第 ${chunkIndex + 1}/$totalChunks 块（本块约 $charCount 字，跨 $safeSpan 页）。'
          '请完全依据本块原文的实际篇幅与有效知识密度独立自然提炼全部核心考点：'
          '短段精炼、长段详尽，严禁为了凑固定条数（例如凑 8 条）而强行拆分注水，'
          '也严禁为了省事而省略任何病因、机制、分型、诊断要点、药物剂量、禁忌或护理/实务措施。';
    }

    if (charCount < 1200) {
      return '本节正文较短（约 $charCount 字，跨 $safeSpan 页，多为导言、概述或简要定义）。'
          '请完全按原文实际有效干货自然提炼（通常 2–5 条即可，若实质考点更少可仅提 1–2 条），'
          '有多少干货提多少，严禁为了凑固定条数（例如凑 8 条）而把同一概念强行拆分注水。';
    }
    if (charCount < 5000) {
      return '本节正文篇幅中等（约 $charCount 字，跨 $safeSpan 页）。'
          '请完整梳理文中所有独立实质知识点并按主题自然划分（经验参考通常约 4–10 条，'
          '实际条数完全取决于原文独立考点数量），严禁凑固定条数注水，也严禁遗漏关键考点。';
    }
    if (charCount < 14000) {
      return '本节正文内容充实（约 $charCount 字，跨 $safeSpan 页）。'
          '请系统、完整覆盖原文中的全部独立核心模块（病因/诱因、发病或作用机制、分类分型、'
          '临床表现、辅助检查、诊断与鉴别要点、治疗/处置原则、药物精确剂量与用法、禁忌证、'
          '并发症及护理/实务措施等），按实际独立主题自然展开（充实小节通常包含 10–20 条甚至更多独立知识点），'
          '务必确保无遗漏，严禁为压低条数而把多个重要考点粗暴揉成一条，也严禁凑固定条数注水。';
    }
    return '本节正文篇幅长、信息密度高（约 $charCount 字，跨 $safeSpan 页）。'
        '请逐段系统覆盖全部独立核心模块、关键机制、分型标准、指标阈值、药物剂量、禁忌与实务要点，'
        '按实际主题自然充分展开（通常 12–25 条甚至更多），切勿因控制数量而省略重要考点，也切勿注水凑数。';
  }

  Future<String> _completeTextWithRetry({
    required String providerModelId,
    required String cloudBaseUrl,
    required String cloudApiKey,
    required String cloudModelName,
    required String systemPrompt,
    required List<AiMessage> messages,
    AiCancelToken? cancelToken,
    LocalLlmInferenceOptions? localOptions,
    int? maxTokens,
    double? temperature,
    bool jsonMode = false,
    int maxAttempts = 3,
  }) async {
    final isLocal = LlmModelRegistry.isLocalId(providerModelId);
    final attempts = isLocal ? 1 : maxAttempts.clamp(1, 4);
    Object? lastError;

    for (var attempt = 0; attempt < attempts; attempt++) {
      if (cancelToken?.isCancelled == true) {
        throw const AiRequestCancelled();
      }
      try {
        return await _router.completeText(
          providerModelId: providerModelId,
          cloudBaseUrl: cloudBaseUrl,
          cloudApiKey: cloudApiKey,
          cloudModelName: cloudModelName,
          systemPrompt: systemPrompt,
          messages: messages,
          cancelToken: cancelToken,
          localOptions: localOptions,
          maxTokens: maxTokens,
          temperature: temperature,
          jsonMode: jsonMode,
        );
      } catch (err) {
        lastError = err;
        if (cancelToken?.isCancelled == true ||
            attempt + 1 >= attempts ||
            !_isRetryableAiError(err)) {
          rethrow;
        }
        // 指数退避等待，躲过手机端网络瞬时抖动或云端服务端瞬时拥堵/限流
        final waitMs = 1200 * (attempt + 1);
        await Future<void>.delayed(Duration(milliseconds: waitMs));
      }
    }
    throw lastError ?? StateError('云端模型请求失败，请稍后重试。');
  }

  static String _normalizeKeyPointText(String s) => s
      .toLowerCase()
      .replaceAll(RegExp(r'[\s\u3000·•—–\-_\.:：;；,，。、!！?？\(\)（）【】\[\]“”"\x27]'), '');

  /// 判断两条知识点摘要是否存在高度内容重叠（用于精准识别跨分块重复，同时保护不同页同名通用标题）。
  static bool _summariesHighlyOverlap(String a, String b) {
    final na = _normalizeKeyPointText(a);
    final nb = _normalizeKeyPointText(b);
    if (na.isEmpty || nb.isEmpty) return false;
    if (na == nb) return true;

    final shorter = na.length <= nb.length ? na : nb;
    final longer = na.length <= nb.length ? nb : na;
    if (shorter.length >= 12 && longer.contains(shorter)) {
      return true;
    }

    if (shorter.length < 6) return false;
    Set<String> bigrams(String text) {
      final out = <String>{};
      for (var i = 0; i + 1 < text.length; i++) {
        out.add(text.substring(i, i + 2));
      }
      return out;
    }

    final setA = bigrams(na);
    final setB = bigrams(nb);
    if (setA.isEmpty || setB.isEmpty) return false;
    var intersection = 0;
    final small = setA.length <= setB.length ? setA : setB;
    final large = setA.length <= setB.length ? setB : setA;
    for (final gram in small) {
      if (large.contains(gram)) intersection++;
    }
    final overlapCoeff = intersection / small.length;
    final jaccard = intersection / (setA.length + setB.length - intersection);
    return overlapCoeff >= 0.65 || jaccard >= 0.50;
  }

  /// 对分段提炼结果执行精准去重并按 `page` 升序稳定排序（严格保留同页内原有顺序）：
  /// - 仅在标题归一化完全相同 **且**（页码差 `<= 1` 页 或 摘要高度重叠）时去重合并，保留更详尽版本；
  /// - 绝不误删出现在不同页码、不同主题下的通用同名标题（如多个疾病各自的“护理措施”）。
  static List<ChapterKeyPoint> deduplicateKeyPoints(
    List<ChapterKeyPoint> input,
  ) {
    if (input.length <= 1) return List<ChapterKeyPoint>.unmodifiable(input);

    final kept = <({int order, String normTitle, ChapterKeyPoint kp})>[];

    ChapterKeyPoint mergeBetter(ChapterKeyPoint a, ChapterKeyPoint b) {
      final bIsMoreDetailed =
          b.summary.length > a.summary.length ||
          (b.summary.length == a.summary.length &&
              b.quote.length > a.quote.length);
      final primary = bIsMoreDetailed ? b : a;
      final secondary = bIsMoreDetailed ? a : b;
      final mergedQuote = primary.quote.isNotEmpty
          ? primary.quote
          : secondary.quote;
      final mergedTags = <String>[
        ...primary.tags,
        for (final t in secondary.tags)
          if (!primary.tags.contains(t)) t,
      ];
      return ChapterKeyPoint(
        title: primary.title,
        summary: primary.summary,
        page: primary.page,
        quote: mergedQuote,
        tags: mergedTags,
      );
    }

    for (var i = 0; i < input.length; i++) {
      final kp = input[i];
      final key = _normalizeKeyPointText(kp.title);
      var mergedIdx = -1;
      if (key.isNotEmpty) {
        for (var j = 0; j < kept.length; j++) {
          final existing = kept[j];
          if (existing.normTitle != key) continue;
          final pageClose = (existing.kp.page - kp.page).abs() <= 1;
          if (pageClose ||
              _summariesHighlyOverlap(existing.kp.summary, kp.summary)) {
            mergedIdx = j;
            break;
          }
        }
      }
      if (mergedIdx >= 0) {
        final existing = kept[mergedIdx];
        kept[mergedIdx] = (
          order: existing.order,
          normTitle: existing.normTitle,
          kp: mergeBetter(existing.kp, kp),
        );
      } else {
        kept.add((order: i, normTitle: key, kp: kp));
      }
    }

    // 显式引入原始顺序索引，100% 保证按 page 升序稳定排序
    kept.sort((a, b) {
      final pageCmp = a.kp.page.compareTo(b.kp.page);
      if (pageCmp != 0) return pageCmp;
      return a.order.compareTo(b.order);
    });
    return List<ChapterKeyPoint>.unmodifiable([for (final e in kept) e.kp]);
  }

  static List<ChapterKeyPoint> _deduplicateKeyPoints(
    List<ChapterKeyPoint> input,
  ) => deduplicateKeyPoints(input);

  /// Distills structured core knowledge points for a single chapter or subsection
  /// using the chosen model (DeepSeek or local Qwen3-0.6B / Qwen3-4B), persists
  /// the model badge, and gracefully repairs/degrades malformed outputs.
  Future<List<ChapterKeyPoint>> distillChapterKeyPoints({
    required PureBook book,
    required TocNode chapter,
    required String providerModelId,
    required String cloudBaseUrl,
    required String cloudApiKey,
    required String cloudModelName,
    AiCancelToken? cancelToken,
  }) async {
    final isLocal = LlmModelRegistry.isLocalId(providerModelId);
    if (!isLocal && cloudApiKey.trim().isEmpty) {
      throw StateError('未检测到云端 API Key，请先在设置中保存 API Key 后重试。');
    }

    final paras = await _loadNodeParagraphsWithFallback(
      book: book,
      chapter: chapter,
    );

    final minPage = chapter.startPage <= chapter.endPage
        ? chapter.startPage
        : chapter.endPage;
    final maxPage = chapter.endPage >= chapter.startPage
        ? chapter.endPage
        : chapter.startPage;
    final actualMinPage = paras.first.physicalPage < minPage
        ? paras.first.physicalPage
        : minPage;
    final actualMaxPage = paras.last.physicalPage > maxPage
        ? paras.last.physicalPage
        : maxPage;

    int normalizePhysicalPage(int rawPage) {
      if (rawPage >= actualMinPage && rawPage <= actualMaxPage) return rawPage;
      // 若模型误填了书本印刷逻辑页码，自动通过偏移量换算回物理页码
      if (book.pageOffset != 0) {
        final shifted = rawPage + book.pageOffset;
        if (shifted >= actualMinPage && shifted <= actualMaxPage) {
          return shifted;
        }
      }
      return rawPage.clamp(actualMinPage, actualMaxPage);
    }

    List<ChapterKeyPoint> parsePointsFromRaw(
      String raw, {
      required int defaultPage,
    }) {
      final parsed = LenientLlmJsonParser.parseOrDegradeKnowledgeExtraction(
        raw,
        defaultPage: defaultPage,
        fallbackTitlePrefix: '核心知识点',
      );
      final rawList = (parsed?['knowledge_points'] as List?) ?? const [];
      return rawList
          .whereType<Map>()
          .map((m) => ChapterKeyPoint.fromJson(Map<String, dynamic>.from(m)))
          .where((kp) => kp.title.isNotEmpty || kp.summary.isNotEmpty)
          .map(
            (kp) => ChapterKeyPoint(
              title: kp.title,
              summary: kp.summary,
              page: normalizePhysicalPage(kp.page),
              quote: kp.quote,
              tags: kp.tags,
            ),
          )
          .toList(growable: false);
    }

    final List<ChapterKeyPoint> finalKeyPoints;

    if (isLocal) {
      // 本地离线模型（4096 上下文）：支持将较长小节自动连续切分为最多 3 块（每块 ~2200 字）分块提炼并合并去重
      final localChunks = buildContextChunks(
        paras,
        singleChunkLimit: 2200,
        chunkMaxChars: 2200,
        maxChunks: 3,
      );
      if (localChunks.isEmpty) {
        throw StateError('本节正文内容为空，无法提炼知识点。');
      }

      const localSystemPrompt = '''
你是教材精读分析助手。仅依据提供的原书正文自然提炼核心知识点，禁止编造书外数据。
完全根据原文实际篇幅与有效知识密度决定条数：严禁为了凑固定条数（如凑 8 条）而把同一概念强行拆分注水，也严禁为了省事而省略重要考点。
严格输出合法 JSON 对象，`page` 必须是纯阿拉伯数字整数：
{
  "knowledge_points": [
    {
      "title": "精准具体的知识点标题",
      "summary": "核心结论（保留精确数值、剂量与禁忌条件）",
      "page": 1,
      "source_text": "原书依据短句",
      "tags": ["标签"]
    }
  ]
}
''';

      final aggregated = <ChapterKeyPoint>[];
      Object? chunkError;

      for (var idx = 0; idx < localChunks.length; idx++) {
        if (cancelToken?.isCancelled == true) {
          throw const AiRequestCancelled();
        }
        final chunk = localChunks[idx];
        final numerics = SemanticTagger.extractNumericSignatures(
          chunk.combinedRaw,
        );
        final polarities = SemanticTagger.extractPolarityClauses(
          chunk.combinedRaw,
        );
        final numericLockText = numerics.isNotEmpty
            ? '【数值锁定】${numerics.take(12).join('、')}\n'
            : '';
        final polarityLockText = polarities.isNotEmpty
            ? '【禁忌/否定锁定】${polarities.take(4).join('；')}\n'
            : '';
        final chunkPageSpan = (chunk.endPage - chunk.startPage + 1).clamp(
          1,
          99999,
        );
        final guidance = buildDensityGuidance(
          charCount: chunk.combinedRaw.length,
          pageSpan: chunkPageSpan,
          chunkIndex: idx,
          totalChunks: localChunks.length,
          isLocal: true,
        );
        final partHint = localChunks.length > 1
            ? '（第 ${idx + 1}/${localChunks.length} 段，物理页码 P.${chunk.startPage}–${chunk.endPage}）'
            : '';
        final userPrompt = '''
【书册: ${book.title} | 学科: ${book.discipline} | 目录节点: ${chapter.title} | 物理页码: ${chunk.startPage}-${chunk.endPage}】$partHint
$numericLockText$polarityLockText原书正文：
${chunk.contextText}

$guidance
请严格以 JSON 对象输出上述正文中的全部核心知识点。
''';
        try {
          final raw = await _completeTextWithRetry(
            providerModelId: providerModelId,
            cloudBaseUrl: cloudBaseUrl,
            cloudApiKey: cloudApiKey,
            cloudModelName: cloudModelName,
            systemPrompt: localSystemPrompt,
            messages: [AiMessage(role: 'user', content: userPrompt)],
            cancelToken: cancelToken,
            localOptions: const LocalLlmInferenceOptions(
              contextSize: 4096,
              maxTokens: 1280,
              temperature: 0.25,
              topP: 0.85,
              topK: 20,
              repeatPenalty: 1.05,
            ),
          );
          final pts = parsePointsFromRaw(raw, defaultPage: chunk.startPage);
          aggregated.addAll(pts);
        } catch (err) {
          if (cancelToken?.isCancelled == true || _isFatalBatchError(err)) {
            rethrow;
          }
          chunkError = err;
          if (localChunks.length == 1) rethrow;
        }
      }

      if (aggregated.isEmpty && chunkError != null) {
        throw chunkError;
      }
      finalKeyPoints = _deduplicateKeyPoints(aggregated);
    } else {
      // 云端逐页精读小块：每块最多 ~4,600 字且不超过 4 页（支持最高 36 块全书无抽样通读），
      // 彻底解决旧版 15,000 字大块导致模型只提炼前 1-2 页便早停、丢失中后部正文的问题。
      final chunks = buildCloudContextChunks(paras);
      if (chunks.isEmpty) {
        throw StateError('本节正文内容为空，无法提炼知识点。');
      }

      // 查找紧随本节之后的同级/上级目录节点，在 Prompt 中显式声明边界防止串节
      String nextSiblingTitle = '';
      final bookNodes = db.listTocNodes(book.id, substantiveOnly: true);
      final selfNodeIdx = bookNodes.indexWhere((n) => n.id == chapter.id);
      if (selfNodeIdx >= 0) {
        for (var k = selfNodeIdx + 1; k < bookNodes.length; k++) {
          if (bookNodes[k].level <= chapter.level) {
            nextSiblingTitle = bookNodes[k].title;
            break;
          }
        }
      }
      final boundaryGuardText = nextSiblingTitle.isNotEmpty
          ? '【小节边界声明】仅提炼归属于本节「${chapter.title}」的知识点；若页首残留上一节尾部或页尾出现下一节「$nextSiblingTitle」内容，请严格忽略，严禁串节。\n'
          : '【小节边界声明】仅提炼归属于本节「${chapter.title}」的知识点，若页首或页尾残留其他小节内容请严格忽略。\n';

      const cloudSystemPrompt = '''
你是专业教材与学术指南逐页深度精读引擎。你的任务是对提供的原书正文进行逐页、系统、扎实、可直接用于深度学习与考前复习的知识点提炼。
严格遵守以下规则：
1. 严格逐页覆盖，绝不早停跳页：必须按物理页码顺序通读本块列出的每一页实质正文（包含文字、表格、分期标准、药物用法、禁忌与护理/实务措施），严禁只提炼前 1–2 页就草率结束，也严禁为了凑固定条数（如凑 8 条）而把同一概念拆水。
2. 全面深度覆盖：梳理原文中的全部独立核心模块——概念定义、病因/诱因、发病或作用机制、分类分期、临床表现与特征体征、辅助检查（首选检查/金标准/关键阈值）、诊断与鉴别要点、治疗/处置原则与首选药物（精确剂量、用法、滴速、疗程、不良反应、禁忌证）、并发症、完整护理/实务措施（体位、饮食/限制量、氧疗、病情观察、危象抢救、健康指导）及操作技术前后护理。
3. 绝对忠于原文并修复明显 OCR 错字：严禁编造书外数据，严禁擅自更改原文数值、单位、时间窗、比例和肯定/否定极性；若 PDF 文字层存在明显 OCR 错别字（如“暧气”应为“嗳气”、“嗜铭”应为“嗜铬”、“紫瘢”应为“紫癜”），应在 title 与 summary 中结合医学规范准确还原。
4. 结构规范与精准命名：`title` 必须精准具体并带疾病/症状/操作对象前缀（杜绝泛泛写“临床表现”“护理措施”“注意事项”）；`summary` 充实严谨（建议 100–280 字，信息密集表格或综合护理措施可更详尽），用清晰分点或因果结构讲透；`source_text` 摘录原书对应页最关键的逐字依据短句（20–80 字）；`page` 必须是对应正文前缀 `[P.xx/...]` 中的物理页码纯整数（不要带 P. 前缀）；`tags` 给出 2–3 个精准考点标签。
5. 只输出严格合法的 JSON 对象，不要包含额外寒暄或解释文字：
{
  "knowledge_points": [
    {
      "title": "精准具体的知识点名称",
      "summary": "高信息密度、结构完整的核心结论（保留全部精确数值、阈值、剂量、禁忌与适用条件）",
      "page": 1,
      "source_text": "原书逐字依据短句",
      "tags": ["核心机制", "诊断标准"]
    }
  ]
}
''';

      Future<List<ChapterKeyPoint>> requestChunkPoints({
        required String prompt,
        required int defaultPage,
      }) async {
        String raw;
        try {
          raw = await _completeTextWithRetry(
            providerModelId: providerModelId,
            cloudBaseUrl: cloudBaseUrl,
            cloudApiKey: cloudApiKey,
            cloudModelName: cloudModelName,
            systemPrompt: cloudSystemPrompt,
            messages: [AiMessage(role: 'user', content: prompt)],
            cancelToken: cancelToken,
            maxTokens: 8192,
            temperature: 0.2,
            jsonMode: true,
          );
        } catch (err) {
          // 部分推理模型或自定义兼容接口不支持 response_format=json_object，自动降级纯文本 JSON 约束重试
          if (cancelToken?.isCancelled == true ||
              !_looksLikeJsonModeUnsupportedError(err)) {
            rethrow;
          }
          raw = await _completeTextWithRetry(
            providerModelId: providerModelId,
            cloudBaseUrl: cloudBaseUrl,
            cloudApiKey: cloudApiKey,
            cloudModelName: cloudModelName,
            systemPrompt: cloudSystemPrompt,
            messages: [AiMessage(role: 'user', content: prompt)],
            cancelToken: cancelToken,
            maxTokens: 8192,
            temperature: 0.2,
            jsonMode: false,
            maxAttempts: 2,
          );
        }
        var pts = parsePointsFromRaw(raw, defaultPage: defaultPage);
        // 补救重试：若首次返回格式异常导致未解析出知识点，以简洁强约束 JSON 指令补救一次
        if (pts.isEmpty && cancelToken?.isCancelled != true) {
          raw = await _completeTextWithRetry(
            providerModelId: providerModelId,
            cloudBaseUrl: cloudBaseUrl,
            cloudApiKey: cloudApiKey,
            cloudModelName: cloudModelName,
            systemPrompt:
                '仅输出合法 JSON 对象 `{"knowledge_points":[{"title":"...","summary":"...","page":1,"source_text":"...","tags":["..."]}]}`，逐页按原文实际干货自然提炼，严禁凑固定条数，禁止输出任何非 JSON 文本。',
            messages: [AiMessage(role: 'user', content: prompt)],
            cancelToken: cancelToken,
            maxTokens: 8192,
            temperature: 0.1,
            jsonMode: false,
            maxAttempts: 2,
          );
          pts = parsePointsFromRaw(raw, defaultPage: defaultPage);
        }
        return pts;
      }

      final aggregated = <ChapterKeyPoint>[];
      final failedChunkNumbers = <int>[];
      Object? lastChunkError;

      for (var idx = 0; idx < chunks.length; idx++) {
        if (cancelToken?.isCancelled == true) {
          throw const AiRequestCancelled();
        }
        final chunk = chunks[idx];
        final chunkParas = paras
            .where(
              (p) =>
                  p.physicalPage >= chunk.startPage &&
                  p.physicalPage <= chunk.endPage &&
                  p.text.trim().isNotEmpty,
            )
            .toList(growable: false);
        final chunkPageList = <int>{
          for (final p in chunkParas) p.physicalPage,
        }.toList()..sort();
        final pageChecklist = chunkPageList.isNotEmpty
            ? '【本块逐页清单（共 ${chunkPageList.length} 页，须逐页审读不得漏页）】${chunkPageList.map((p) => 'P.$p').join('、')}\n'
            : '';

        final numerics = SemanticTagger.extractNumericSignatures(
          chunk.combinedRaw,
        );
        final polarities = SemanticTagger.extractPolarityClauses(
          chunk.combinedRaw,
        );
        final numericLockText = numerics.isNotEmpty
            ? '【数值锁定（必须 100% 精确保留）】${numerics.take(28).join('、')}\n'
            : '';
        final polarityLockText = polarities.isNotEmpty
            ? '【禁忌/否定极性锁定（严禁反转）】${polarities.take(10).join('；')}\n'
            : '';

        final chunkChars = chunk.combinedRaw.length;
        final chunkPageSpan = (chunk.endPage - chunk.startPage + 1).clamp(
          1,
          99999,
        );
        final densityGuidance = buildDensityGuidance(
          charCount: chunkChars,
          pageSpan: chunkPageSpan,
          chunkIndex: idx,
          totalChunks: chunks.length,
          isLocal: false,
        );

        final partHint = chunks.length > 1
            ? '（本节按逐页精读策略切分为 ${chunks.length} 块，当前为第 ${idx + 1}/${chunks.length} 块，物理页码 P.${chunk.startPage}–${chunk.endPage}）'
            : '';
        final userPrompt = '''
【书册: ${book.title} | 学科: ${book.discipline} | 目录节点: ${chapter.title} | 物理页码: ${chunk.startPage}-${chunk.endPage}】$partHint
$boundaryGuardText$pageChecklist$numericLockText$polarityLockText原书正文：
${chunk.contextText}

$densityGuidance
请按上述物理页码顺序逐页精读，严格以 JSON 对象输出上述正文的全部独立核心知识点。
''';

        try {
          var pts = await requestChunkPoints(
            prompt: userPrompt,
            defaultPage: chunk.startPage,
          );
          if (pts.isEmpty) {
            failedChunkNumbers.add(idx + 1);
            lastChunkError = StateError(
              '第 ${idx + 1}/${chunks.length} 块（P.${chunk.startPage}–${chunk.endPage}）未解析出有效知识点',
            );
            continue;
          }

          // 块级漏页自检 + 精准漏页自动补提（专治模型只提炼首 1–2 页便早停的顽疾）
          if (cancelToken?.isCancelled != true && chunkParas.isNotEmpty) {
            final missingPages = findUncoveredSubstantivePages(chunkParas, pts);
            if (missingPages.isNotEmpty) {
              final missingSet = missingPages.toSet();
              final missingParas = chunkParas
                  .where((p) => missingSet.contains(p.physicalPage))
                  .toList(growable: false);
              if (missingParas.isNotEmpty) {
                final missingBuf = StringBuffer();
                final missingRawBuf = StringBuffer();
                for (final mp in missingParas) {
                  final logical = mp.logicalPage > 0
                      ? mp.logicalPage
                      : mp.physicalPage;
                  final body = mp.text.trim();
                  missingBuf.writeln('[P.${mp.physicalPage}/书P.$logical] $body');
                  missingRawBuf.writeln(body);
                }
                final missingRaw = missingRawBuf.toString().trim();
                final missNums = SemanticTagger.extractNumericSignatures(
                  missingRaw,
                );
                final missPols = SemanticTagger.extractPolarityClauses(
                  missingRaw,
                );
                final missNumLock = missNums.isNotEmpty
                    ? '【数值锁定】${missNums.take(24).join('、')}\n'
                    : '';
                final missPolLock = missPols.isNotEmpty
                    ? '【禁忌/否定锁定】${missPols.take(8).join('；')}\n'
                    : '';
                final supplementPrompt = '''
【书册: ${book.title} | 学科: ${book.discipline} | 目录节点: ${chapter.title} | 漏页精准补提】
$boundaryGuardText【亟待补提的漏页清单】以下实质正文页面在首轮提炼中被遗漏，请逐页完整补提其核心知识点：${missingPages.map((p) => 'P.$p').join('、')}。
$missNumLock$missPolLock待补提原书正文：
${missingBuf.toString().trim()}

请严格以 JSON 对象输出上述漏页中的全部独立核心知识点，`page` 必须准确填写对应物理页码整数。
''';
                try {
                  final extraPts = await requestChunkPoints(
                    prompt: supplementPrompt,
                    defaultPage: missingPages.first,
                  );
                  if (extraPts.isNotEmpty) {
                    pts = [...pts, ...extraPts];
                  }
                } catch (err) {
                  if (cancelToken?.isCancelled == true ||
                      _isFatalBatchError(err)) {
                    rethrow;
                  }
                  // 漏页补提偶发波动不破坏已成功的主块结果
                }
              }
            }
          }

          aggregated.addAll(pts);
        } catch (err) {
          if (cancelToken?.isCancelled == true || _isFatalBatchError(err)) {
            rethrow;
          }
          lastChunkError = err;
          failedChunkNumbers.add(idx + 1);
          if (chunks.length == 1) rethrow;
        }
      }

      // 严禁多块静默丢块导致“界面显示绿色已完成，实则丢失大段正文”的假完成灾难！
      if (failedChunkNumbers.isNotEmpty) {
        if (chunks.length == 1 && lastChunkError != null) {
          throw lastChunkError;
        }
        final detail = lastChunkError == null
            ? '模型返回为空'
            : _friendlyErrorMessage(lastChunkError, apiKey: cloudApiKey);
        throw StateError(
          '本节共 ${chunks.length} 个逐页精读分块，其中第 ${failedChunkNumbers.join('、')} 块提炼失败（$detail）。'
          '为避免遗漏正文已阻止残缺落库，请重新提炼本节。',
        );
      }
      finalKeyPoints = _deduplicateKeyPoints(aggregated);
    }

    if (finalKeyPoints.isEmpty) {
      throw StateError('未能从模型响应中解析出有效知识点，请重试或检查模型配置。');
    }

    if (cancelToken?.isCancelled == true) {
      throw const AiRequestCancelled();
    }

    final label = LlmModelRegistry.displayLabelFor(
      providerModelId,
      cloudModelName: cloudModelName,
    );
    db.updateChapterSummary(
      chapterId: chapter.id,
      keyPoints: finalKeyPoints,
      modelId: providerModelId,
      modelLabel: label,
    );
    return finalKeyPoints;
  }

  /// 按目录顺序批量提取多个目录单元（通常是各小节，或无子节的章）的知识点：
  /// - 每完成一节立即落库，支持随时取消与断点续提（[skipExisting]）；
  /// - 可选开启 [expandSubsections] 自动将传入的「篇/章」展开为最细有效「小节」队列，
  ///   只提取最细子节而绝不对父章重复调 AI 浪费 token（父章进度与内容由聚合统计自动呈现）；
  /// - 遇单节偶发波动自动退避重试；遇确定性全局配置/文件错误立即早停并透出具体原因。
  Future<({int succeeded, int failed, bool cancelled, String? lastError})>
  distillChaptersBatch({
    required PureBook book,
    required List<TocNode> chapters,
    required String providerModelId,
    required String cloudBaseUrl,
    required String cloudApiKey,
    required String cloudModelName,
    AiCancelToken? cancelToken,
    bool skipExisting = false,
    bool expandSubsections = false,
    void Function(int completed, int total, TocNode current)? onChapterStart,
    void Function(int completed, int total, TocNode chapter)? onChapterDone,
    void Function(int completed, int total, TocNode chapter)? onChapterSkipped,
    void Function(int completed, int total, TocNode chapter, String error)?
    onChapterError,
  }) async {
    var succeeded = 0;
    var failed = 0;
    String? lastError;
    final isLocal = LlmModelRegistry.isLocalId(providerModelId);

    // 解析最终逐节提取队列（保持去重且按目录顺序）
    final List<TocNode> resolvedQueue;
    if (expandSubsections) {
      final allNodes = db.listTocNodes(book.id, substantiveOnly: true);
      resolvedQueue = resolveExtractionUnits(
        allNodes,
        selectedRoots: chapters,
      );
    } else {
      final seen = <String>{};
      resolvedQueue = [
        for (final ch in chapters)
          if (seen.add(ch.id)) ch,
      ];
    }

    if (resolvedQueue.isEmpty) {
      return (
        succeeded: 0,
        failed: 0,
        cancelled: cancelToken?.isCancelled == true,
        lastError: null,
      );
    }

    // 断点续提模式：预先过滤掉数据库中已有知识点的节，避免浪费 token 与进度条空跳
    final queue = <TocNode>[];
    final skippedNodes = <TocNode>[];
    for (final ch in resolvedQueue) {
      if (skipExisting) {
        final latest = db.getTocNode(ch.id) ?? ch;
        if (latest.keyPoints.isNotEmpty) {
          skippedNodes.add(latest);
          continue;
        }
      }
      queue.add(ch);
    }

    if (queue.isEmpty) {
      for (var s = 0; s < skippedNodes.length; s++) {
        onChapterSkipped?.call(s + 1, skippedNodes.length, skippedNodes[s]);
      }
      return (
        succeeded: 0,
        failed: 0,
        cancelled: cancelToken?.isCancelled == true,
        lastError: null,
      );
    }

    for (var i = 0; i < queue.length; i++) {
      if (cancelToken?.isCancelled == true) {
        return (
          succeeded: succeeded,
          failed: failed,
          cancelled: true,
          lastError: lastError,
        );
      }
      final ch = queue[i];
      if (skipExisting) {
        final latest = db.getTocNode(ch.id) ?? ch;
        if (latest.keyPoints.isNotEmpty) {
          onChapterSkipped?.call(i + 1, queue.length, latest);
          continue;
        }
      }
      onChapterStart?.call(i, queue.length, ch);

      var chapterOk = false;
      Object? chapterErr;
      for (var attempt = 0; attempt < 2 && !chapterOk; attempt++) {
        try {
          await distillChapterKeyPoints(
            book: book,
            chapter: ch,
            providerModelId: providerModelId,
            cloudBaseUrl: cloudBaseUrl,
            cloudApiKey: cloudApiKey,
            cloudModelName: cloudModelName,
            cancelToken: cancelToken,
          );
          chapterOk = true;
        } catch (err) {
          if (cancelToken?.isCancelled == true) {
            return (
              succeeded: succeeded,
              failed: failed,
              cancelled: true,
              lastError: lastError,
            );
          }
          chapterErr = err;
          if (_isFatalBatchError(err)) {
            break;
          }
          if (attempt == 0 && !isLocal) {
            await Future<void>.delayed(const Duration(milliseconds: 1000));
          }
        }
      }

      if (chapterOk) {
        succeeded++;
        onChapterDone?.call(i + 1, queue.length, ch);
        if (!isLocal && i + 1 < queue.length) {
          await Future<void>.delayed(const Duration(milliseconds: 250));
        }
      } else {
        failed++;
        final friendly = _friendlyErrorMessage(chapterErr, apiKey: cloudApiKey);
        lastError = friendly;
        onChapterError?.call(i + 1, queue.length, ch, friendly);
        if (chapterErr != null && _isFatalBatchError(chapterErr)) {
          failed += (queue.length - 1 - i);
          break;
        }
      }
    }

    return (
      succeeded: succeeded,
      failed: failed,
      cancelled: cancelToken?.isCancelled == true,
      lastError: lastError,
    );
  }

  static String _friendlyErrorMessage(Object? error, {String? apiKey}) {
    if (error == null) return '未知错误';
    if (error is TimeoutException ||
        error is SocketException ||
        error is HandshakeException ||
        error is HttpException) {
      return publicAiFailure(error, apiKey: apiKey);
    }
    if (error is StateError) {
      return error.message;
    }
    return '$error';
  }
}
