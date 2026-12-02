import 'dart:math' as math;

import '../data/models.dart';
import '../data/pureread_db.dart';
import '../indexing/book_indexer.dart';

/// 单条已编号知识点在全书 / 所属章 / 所属节中的确定性坐标。
class IndexedKeyPointEntry {
  const IndexedKeyPointEntry({
    required this.book,
    required this.chapter,
    required this.section,
    required this.keyPoint,
    required this.bookOrdinal,
    required this.chapterOrdinal,
    required this.sectionOrdinal,
    required this.chapterTotal,
    required this.sectionTotal,
    required this.bookTotal,
  });

  final PureBook book;
  final TocNode chapter;
  final TocNode section;
  final ChapterKeyPoint keyPoint;

  /// 全书内 1-based 序号（按目录阅读顺序汇总）。
  final int bookOrdinal;

  /// 所属「章」内 1-based 序号（与目录页“共 N 知识点”完全一致）。
  final int chapterOrdinal;

  /// 所属「节」内 1-based 序号（与伴学面板小节卡片编号完全一致）。
  final int sectionOrdinal;

  final int chapterTotal;
  final int sectionTotal;
  final int bookTotal;

  int get physicalPage => keyPoint.page > 0 ? keyPoint.page : section.startPage;

  int get displayPage {
    final logical = book.toLogicalPage(physicalPage);
    if (book.pageOffset != 0 && logical > 0) return logical;
    return physicalPage;
  }

  String get badgeLabel => '[${book.title} P.$displayPage]';

  String get pathLabel {
    if (chapter.id == section.id) return chapter.title;
    return '${chapter.title} › ${section.title}';
  }
}

/// 书本结构化知识索引快照：统一提供章/节/子目多级层级与确定性 1-based 知识点编号。
class BookKnowledgeIndex {
  BookKnowledgeIndex._({
    required this.book,
    required this.allNodes,
    required this.chapters,
    required this.directSectionsByChapterId,
    required this.descendantsByChapterId,
    required this.sectionsByChapterId,
    required this.entriesByChapterId,
    required this.entriesByNodeId,
    required this.allEntries,
    required this.chapterByNodeId,
  });

  final PureBook book;
  final List<TocNode> allNodes;
  final List<TocNode> chapters;

  /// 每章的直接子节（如第五章下的“9 节”），若无子节则为单元素 `[chapter]`。
  final Map<String, List<TocNode>> directSectionsByChapterId;

  /// 每章下全部后代节点（包含 L2 节与 L3 子目，按目录阅读顺序排列）。
  final Map<String, List<TocNode>> descendantsByChapterId;

  /// 每章下全部最细叶子提取单元。
  final Map<String, List<TocNode>> sectionsByChapterId;

  final Map<String, List<IndexedKeyPointEntry>> entriesByChapterId;

  /// 任意目录节点（章 / 节 / 子目）下汇总的有序知识点列表。
  final Map<String, List<IndexedKeyPointEntry>> entriesByNodeId;

  final List<IndexedKeyPointEntry> allEntries;
  final Map<String, TocNode> chapterByNodeId;

  static BookKnowledgeIndex build(PureBook book, List<TocNode> rawNodes) {
    final nodes = rawNodes.where((n) => n.isSubstantive).toList(growable: false);
    final effectiveNodes = nodes.isNotEmpty ? nodes : rawNodes;
    final chapters = BookIndexer.resolveChapterGroups(effectiveNodes);

    // 构建 parent -> direct children 映射（兼容显式 parentId 与缺失 parentId 时按 level 推断）
    final byId = {for (final n in effectiveNodes) n.id: n};
    final childrenByParent = <String, List<TocNode>>{};
    final stack = <TocNode>[];
    for (final node in effectiveNodes) {
      var parentId = node.parentId.trim();
      if (parentId == node.id || (parentId.isNotEmpty && !byId.containsKey(parentId))) {
        parentId = '';
      }
      if (parentId.isEmpty) {
        while (stack.isNotEmpty && stack.last.level >= node.level) {
          stack.removeLast();
        }
        if (stack.isNotEmpty) {
          parentId = stack.last.id;
        }
      } else {
        while (stack.isNotEmpty && stack.last.id != parentId) {
          if (stack.last.level < node.level) break;
          stack.removeLast();
        }
      }
      if (parentId.isNotEmpty) {
        childrenByParent.putIfAbsent(parentId, () => []).add(node);
      }
      stack.add(node);
    }

    final directSectionsByChapterId = <String, List<TocNode>>{};
    final descendantsByChapterId = <String, List<TocNode>>{};
    final sectionsByChapterId = <String, List<TocNode>>{};
    final chapterByNodeId = <String, TocNode>{};
    final rawEntries = <({
      TocNode chapter,
      TocNode section,
      ChapterKeyPoint kp,
      int chapterOrdinal,
      int sectionOrdinal,
    })>[];
    final chapterTotals = <String, int>{};
    final sectionTotals = <String, int>{};

    void collectDescendants(TocNode parent, TocNode ownerChapter, List<TocNode> out) {
      final kids = childrenByParent[parent.id];
      if (kids == null) return;
      for (final kid in kids) {
        chapterByNodeId[kid.id] = ownerChapter;
        out.add(kid);
        collectDescendants(kid, ownerChapter, out);
      }
    }

    for (final chapter in chapters) {
      chapterByNodeId[chapter.id] = chapter;
      final directKids = childrenByParent[chapter.id];
      directSectionsByChapterId[chapter.id] =
          (directKids != null && directKids.isNotEmpty)
          ? List<TocNode>.unmodifiable(directKids)
          : List<TocNode>.unmodifiable([chapter]);

      final descendants = <TocNode>[];
      collectDescendants(chapter, chapter, descendants);
      descendantsByChapterId[chapter.id] = List<TocNode>.unmodifiable(descendants);

      final summary = BookIndexer.summarizeNodeKnowledge(chapter, effectiveNodes);
      final leafSections = summary.leafUnits;
      sectionsByChapterId[chapter.id] = leafSections;
      for (final sec in leafSections) {
        chapterByNodeId[sec.id] = chapter;
      }

      final groups = BookIndexer.collectGroupedKeyPoints(chapter, effectiveNodes);
      var chCounter = 0;
      for (final group in groups) {
        chapterByNodeId[group.section.id] = chapter;
        sectionTotals[group.section.id] = group.keyPoints.length;
        for (var sIdx = 0; sIdx < group.keyPoints.length; sIdx++) {
          chCounter++;
          rawEntries.add((
            chapter: chapter,
            section: group.section,
            kp: group.keyPoints[sIdx],
            chapterOrdinal: chCounter,
            sectionOrdinal: sIdx + 1,
          ));
        }
      }
      chapterTotals[chapter.id] = chCounter;
    }

    final totalCount = rawEntries.length;
    final allEntries = <IndexedKeyPointEntry>[];
    final entriesByChapterId = <String, List<IndexedKeyPointEntry>>{
      for (final ch in chapters) ch.id: <IndexedKeyPointEntry>[],
    };
    final entriesByNodeId = <String, List<IndexedKeyPointEntry>>{};

    for (var i = 0; i < rawEntries.length; i++) {
      final item = rawEntries[i];
      final entry = IndexedKeyPointEntry(
        book: book,
        chapter: item.chapter,
        section: item.section,
        keyPoint: item.kp,
        bookOrdinal: i + 1,
        chapterOrdinal: item.chapterOrdinal,
        sectionOrdinal: item.sectionOrdinal,
        chapterTotal: chapterTotals[item.chapter.id] ?? 0,
        sectionTotal: sectionTotals[item.section.id] ?? 0,
        bookTotal: totalCount,
      );
      allEntries.add(entry);
      entriesByChapterId.putIfAbsent(item.chapter.id, () => []).add(entry);
      entriesByNodeId.putIfAbsent(item.section.id, () => []).add(entry);
    }

    // 为所有中间层节点（如章、含 L3 子目的 L2 节）递归汇总有序知识点列表
    List<IndexedKeyPointEntry> aggregateForNode(TocNode node) {
      final existing = entriesByNodeId[node.id];
      if (existing != null && existing.isNotEmpty) return existing;
      final kids = childrenByParent[node.id];
      if (kids == null || kids.isEmpty) {
        entriesByNodeId[node.id] = const [];
        return const [];
      }
      final combined = <IndexedKeyPointEntry>[];
      for (final kid in kids) {
        combined.addAll(aggregateForNode(kid));
      }
      entriesByNodeId[node.id] = combined;
      return combined;
    }

    for (final chapter in chapters) {
      entriesByNodeId[chapter.id] = entriesByChapterId[chapter.id] ?? const [];
      for (final desc in descendantsByChapterId[chapter.id] ?? const <TocNode>[]) {
        aggregateForNode(desc);
      }
    }

    return BookKnowledgeIndex._(
      book: book,
      allNodes: effectiveNodes,
      chapters: chapters,
      directSectionsByChapterId: directSectionsByChapterId,
      descendantsByChapterId: descendantsByChapterId,
      sectionsByChapterId: sectionsByChapterId,
      entriesByChapterId: entriesByChapterId,
      entriesByNodeId: entriesByNodeId,
      allEntries: allEntries,
      chapterByNodeId: chapterByNodeId,
    );
  }

  /// 兼容旧引用：返回指定节点名下（叶节点或含子目的节）的全部知识点。
  List<IndexedKeyPointEntry> entriesForNode(String nodeId) =>
      entriesByNodeId[nodeId] ?? const [];

  int displayPageFor(int physicalPage) {
    final logical = book.toLogicalPage(physicalPage);
    if (book.pageOffset != 0 && logical > 0) return logical;
    return physicalPage;
  }

  String pageRangeLabel(TocNode node) {
    final s = displayPageFor(node.startPage);
    final e = displayPageFor(node.endPage);
    return s == e ? 'P.$s' : 'P.$s–$e';
  }
}

/// 从用户问题中解析出的结构化定位意图。
class BookLocationIntent {
  const BookLocationIntent({
    this.chapterNumber,
    this.sectionNumber,
    this.keyPointStart,
    this.keyPointEnd,
    this.fromEnd = false,
    this.lastCount,
    this.firstCount,
    this.asksKeyPointCount = false,
    this.asksKeyPointList = false,
    this.asksTocOrLocation = false,
    this.pageStart,
    this.pageEnd,
    this.explicitPhysicalPage = false,
    this.mentionsKeyPoint = false,
  });

  final int? chapterNumber;
  final int? sectionNumber;

  /// 1-based 知识点目标起止序号（支持单条如 100 或区间如 100..105）。
  final int? keyPointStart;
  final int? keyPointEnd;

  /// 是否为“倒数第 N 个知识点”。
  final bool fromEnd;

  /// 如“最后 3 个知识点”。
  final int? lastCount;

  /// 如“前 5 个知识点”。
  final int? firstCount;

  /// 如“第五章有多少个知识点”。
  final bool asksKeyPointCount;

  /// 如“第五章有哪些知识点 / 列出第五章知识点”。
  final bool asksKeyPointList;

  /// 如“目录是什么 / 第五章有哪些节 / 第五章在第几页 / 慢性肾衰竭在第几页”。
  final bool asksTocOrLocation;

  /// 目标页码（区间）。
  final int? pageStart;
  final int? pageEnd;
  final bool explicitPhysicalPage;

  final bool mentionsKeyPoint;

  bool get hasKeyPointIndexSelector =>
      keyPointStart != null || lastCount != null || firstCount != null;

  bool get hasPageSelector => pageStart != null;

  bool get hasExplicitStructure =>
      chapterNumber != null ||
      sectionNumber != null ||
      hasKeyPointIndexSelector ||
      hasPageSelector ||
      asksKeyPointCount ||
      asksKeyPointList ||
      asksTocOrLocation;
}

/// 单本书或多本书结构化定位 + 知识点召回的综合结果。
class StructuredLocatorResult {
  const StructuredLocatorResult({
    required this.intent,
    required this.structuredPromptBlock,
    required this.citations,
    required this.matchedEntries,
    required this.matchedParagraphHits,
    required this.scopedChapterIdsByBook,
    required this.numericSeedText,
    required this.hasDeterministicHit,
  });

  final BookLocationIntent intent;
  final String structuredPromptBlock;
  final List<CitationRef> citations;
  final List<IndexedKeyPointEntry> matchedEntries;
  final List<SearchHit> matchedParagraphHits;
  final Map<String, Set<String>> scopedChapterIdsByBook;
  final String numericSeedText;

  /// 为 true 表示已通过结构化定位（如精确序号、页码、目录统计、章节定位）命中明确事实。
  final bool hasDeterministicHit;

  bool get hasAnyEvidence =>
      structuredPromptBlock.trim().isNotEmpty ||
      matchedEntries.isNotEmpty ||
      matchedParagraphHits.isNotEmpty;
}

/// PureRead 原书结构化定位与知识点检索引擎：
/// 1. 精确解析“第X章 / 第Y节 / 第N个知识点 / 第N-M个 / 倒数第N个 / 前N个 / 第P页 / 目录统计”等定位指令；
/// 2. 结合 `toc_nodes` 与已提取的 `ChapterKeyPoint`，实现确定性 O(N) 定位与双通道（知识点+原文段落）检索；
/// 3. 自动将命中的知识点回溯至原书段落 `bboxes`，保证问答引用角标 `[书名 P.xx]` 点击即精准高亮跳转。
class BookLocator {
  static const _numPattern =
      r'(?:\d+|[零〇一二两三四五六七八九十百千万]+)';

  static const _kpNounPattern =
      r'(?:知识点|要点|考点|知识条目|条目|重点|核心点)';

  /// 将中文数字（如“五”“十二”“一百”“一百零八”“两百三十五”）或阿拉伯数字转为正整数。
  static int? parseFlexibleOrdinal(String? raw) {
    if (raw == null) return null;
    final s = raw.trim();
    if (s.isEmpty) return null;
    final arabic = int.tryParse(s);
    if (arabic != null && arabic > 0) return arabic;

    const digits = <String, int>{
      '零': 0,
      '〇': 0,
      '一': 1,
      '二': 2,
      '两': 2,
      '三': 3,
      '四': 4,
      '五': 5,
      '六': 6,
      '七': 7,
      '八': 8,
      '九': 9,
    };
    const units = <String, int>{
      '十': 10,
      '百': 100,
      '千': 1000,
      '万': 10000,
    };

    // 纯数字中文串（如“一零零” -> 100）
    if (s.runes.every((r) => digits.containsKey(String.fromCharCode(r)))) {
      var val = 0;
      for (final r in s.runes) {
        val = val * 10 + digits[String.fromCharCode(r)]!;
      }
      return val > 0 ? val : null;
    }

    var total = 0;
    var section = 0;
    var number = 0;
    var recognizedAny = false;

    for (final r in s.runes) {
      final ch = String.fromCharCode(r);
      if (digits.containsKey(ch)) {
        number = digits[ch]!;
        recognizedAny = true;
      } else if (units.containsKey(ch)) {
        final unit = units[ch]!;
        recognizedAny = true;
        if (unit == 10000) {
          section = (section + number) * unit;
          total += section;
          section = 0;
          number = 0;
        } else {
          final factor = (number == 0 && unit == 10 && section == 0 && total == 0)
              ? 1
              : number;
          section += factor * unit;
          number = 0;
        }
      } else {
        return null;
      }
    }

    if (!recognizedAny) return null;
    final result = total + section + number;
    return result > 0 ? result : null;
  }

  /// 解析自然语言问题中的结构化定位意图。
  static BookLocationIntent parseIntent(String rawQuestion) {
    final q = rawQuestion.trim();
    if (q.isEmpty) return const BookLocationIntent();

    int? chapterNumber;
    int? sectionNumber;
    int? keyPointStart;
    int? keyPointEnd;
    var fromEnd = false;
    int? lastCount;
    int? firstCount;
    int? pageStart;
    int? pageEnd;
    var explicitPhysicalPage = false;

    // 1. 解析章号：第五章 / 第5章 / Chapter 5 / 第五篇（若同句无章号时兜底）
    final chMatch = RegExp(
      r'第\s*(' + _numPattern + r')\s*章|chapter\s*(\d+)',
      caseSensitive: false,
    ).firstMatch(q);
    if (chMatch != null) {
      chapterNumber = parseFlexibleOrdinal(
        chMatch.group(1) ?? chMatch.group(2),
      );
    } else {
      final partMatch = RegExp(
        r'第\s*(' + _numPattern + r')\s*[篇编部单元]|(?:part|unit)\s*(\d+)',
        caseSensitive: false,
      ).firstMatch(q);
      if (partMatch != null) {
        chapterNumber = parseFlexibleOrdinal(
          partMatch.group(1) ?? partMatch.group(2),
        );
      }
    }

    // 2. 解析节号：第四节 / 第4节 / Section 4
    final secMatch = RegExp(
      r'第\s*(' + _numPattern + r')\s*节|section\s*(\d+)',
      caseSensitive: false,
    ).firstMatch(q);
    if (secMatch != null) {
      sectionNumber = parseFlexibleOrdinal(
        secMatch.group(1) ?? secMatch.group(2),
      );
    }

    // 3. 解析知识点序号定位（区间 / 倒数 / 单条 / 前N / 后N）
    final mentionsKeyPoint = RegExp(_kpNounPattern).hasMatch(q);

    // 3a. 区间：第100到105个知识点 / 第100-105条知识点 / 知识点100~105
    final kpRangeRe1 = RegExp(
      r'第\s*(' +
          _numPattern +
          r')\s*(?:到|至|~|～|\-|—|–)\s*第?\s*(' +
          _numPattern +
          r')\s*[个条项]?\s*' +
          _kpNounPattern,
    );
    final kpRangeRe2 = RegExp(
      _kpNounPattern +
          r'\s*#?\s*(' +
          _numPattern +
          r')\s*(?:到|至|~|～|\-|—|–)\s*#?\s*(' +
          _numPattern +
          r')',
    );
    final kpRangeMatch = kpRangeRe1.firstMatch(q) ?? kpRangeRe2.firstMatch(q);
    if (kpRangeMatch != null) {
      final a = parseFlexibleOrdinal(kpRangeMatch.group(1));
      final b = parseFlexibleOrdinal(kpRangeMatch.group(2));
      if (a != null && b != null) {
        keyPointStart = math.min(a, b);
        keyPointEnd = math.max(a, b);
      }
    }

    // 3b. 倒数第N个知识点 / 最后一个知识点
    if (keyPointStart == null) {
      final revMatch = RegExp(
        r'倒数\s*第\s*(' + _numPattern + r')\s*[个条项]?\s*' + _kpNounPattern,
      ).firstMatch(q);
      if (revMatch != null) {
        final n = parseFlexibleOrdinal(revMatch.group(1));
        if (n != null) {
          keyPointStart = n;
          keyPointEnd = n;
          fromEnd = true;
        }
      } else if (RegExp(r'最后\s*一?\s*[个条项]\s*' + _kpNounPattern).hasMatch(q)) {
        keyPointStart = 1;
        keyPointEnd = 1;
        fromEnd = true;
      }
    }

    // 3c. 最后N个知识点 / 前N个知识点
    if (keyPointStart == null) {
      final lastNMatch = RegExp(
        r'(?:最后|末尾|后)\s*(' + _numPattern + r')\s*[个条项]\s*' + _kpNounPattern,
      ).firstMatch(q);
      if (lastNMatch != null) {
        lastCount = parseFlexibleOrdinal(lastNMatch.group(1));
      }
      final firstNMatch = RegExp(
        r'(?:前|最前面|开头)\s*(' + _numPattern + r')\s*[个条项]\s*' + _kpNounPattern,
      ).firstMatch(q);
      if (firstNMatch != null) {
        firstCount = parseFlexibleOrdinal(firstNMatch.group(1));
      }
    }

    // 3d. 单条：第100个知识点 / 第100条要点 / 知识点100 / 知识点#100
    if (keyPointStart == null && lastCount == null && firstCount == null) {
      final kpSingleRe1 = RegExp(
        r'第\s*(' + _numPattern + r')\s*[个条项]?\s*' + _kpNounPattern,
      );
      final kpSingleRe2 = RegExp(
        _kpNounPattern + r'\s*(?:第|#|编号|序号)?\s*(' + _numPattern + r')',
      );
      final m = kpSingleRe1.firstMatch(q) ?? kpSingleRe2.firstMatch(q);
      if (m != null) {
        final idx = parseFlexibleOrdinal(m.group(1));
        if (idx != null) {
          keyPointStart = idx;
          keyPointEnd = idx;
        }
      }
    }

    // 4. 解析页码定位（区分物理页与默认逻辑页）
    explicitPhysicalPage = RegExp(r'物理\s*第?|PDF\s*第?|pdf\s*页').hasMatch(q);
    final pageRangeRe1 = RegExp(
      r'(?:物理|PDF|原书)?\s*第\s*(\d{1,5})\s*(?:到|至|~|～|\-|—|–)\s*第?\s*(\d{1,5})\s*页',
      caseSensitive: false,
    );
    final pageRangeRe2 = RegExp(
      r'(?<![a-zA-Z0-9])[Pp]\.?\s*(\d{1,5})\s*(?:到|至|~|～|\-|—|–)\s*[Pp]?\.?\s*(\d{1,5})(?![a-zA-Z0-9])',
    );
    final pageRangeMatch =
        pageRangeRe1.firstMatch(q) ?? pageRangeRe2.firstMatch(q);
    if (pageRangeMatch != null) {
      final a = int.tryParse(pageRangeMatch.group(1)!);
      final b = int.tryParse(pageRangeMatch.group(2)!);
      if (a != null && b != null && a > 0 && b > 0) {
        pageStart = math.min(a, b);
        pageEnd = math.max(a, b);
      }
    } else {
      final pageSingleRe1 = RegExp(
        r'(?:物理|PDF|原书)?\s*第\s*(\d{1,5})\s*页',
        caseSensitive: false,
      );
      final pageSingleRe2 = RegExp(
        r'(?<![a-zA-Z0-9])[Pp]\.?\s*(\d{1,5})(?![a-zA-Z0-9])',
      );
      final m = pageSingleRe1.firstMatch(q) ?? pageSingleRe2.firstMatch(q);
      if (m != null) {
        final p = int.tryParse(m.group(1)!);
        if (p != null && p > 0) {
          pageStart = p;
          pageEnd = p;
        }
      }
    }

    // 5. 统计/列表/目录定位意图
    final asksKeyPointCount =
        mentionsKeyPoint &&
        RegExp(r'多少|几个|几条|总数|共几|一共|数量|统计').hasMatch(q);
    final asksKeyPointList =
        mentionsKeyPoint &&
        !asksKeyPointCount &&
        keyPointStart == null &&
        lastCount == null &&
        firstCount == null &&
        RegExp(r'哪些|列表|全部|所有|目录|汇总|列出|概括|总结|整理|罗列').hasMatch(q);
    final asksTocOrLocation = RegExp(
      r'目录|有哪些章|有哪几章|有哪些节|有哪几节|共几章|多少章|多少节|多少页|在第几页|哪一页|页码范围|从第几页',
    ).hasMatch(q);

    return BookLocationIntent(
      chapterNumber: chapterNumber,
      sectionNumber: sectionNumber,
      keyPointStart: keyPointStart,
      keyPointEnd: keyPointEnd,
      fromEnd: fromEnd,
      lastCount: lastCount,
      firstCount: firstCount,
      asksKeyPointCount: asksKeyPointCount,
      asksKeyPointList: asksKeyPointList,
      asksTocOrLocation: asksTocOrLocation,
      pageStart: pageStart,
      pageEnd: pageEnd,
      explicitPhysicalPage: explicitPhysicalPage,
      mentionsKeyPoint: mentionsKeyPoint,
    );
  }

  /// 对追问语句结合最近一轮历史问答做轻量上下文补全：
  /// 例如上一轮问“第五章第100个知识点是什么”，本轮问“第101个呢”或“上一个是什么”时，
  /// 自动继承上一轮的章/节作用域，让连续定位丝滑可靠。
  static ({String effectiveQuestion, BookLocationIntent intent})
  resolveWithHistory(
    String cleanQuestion, {
    List<QaTurn> historyTurns = const [],
  }) {
    final currentIntent = parseIntent(cleanQuestion);
    if (historyTurns.isEmpty) {
      return (effectiveQuestion: cleanQuestion, intent: currentIntent);
    }

    // 找到最近一轮有效提问
    String? prevQuestion;
    for (var i = historyTurns.length - 1; i >= 0; i--) {
      final raw = historyTurns[i].question;
      final stripped = raw.contains('\n<!--pr_refs:')
          ? raw.substring(0, raw.lastIndexOf('\n<!--pr_refs:')).trim()
          : raw.trim();
      if (stripped.isNotEmpty) {
        prevQuestion = stripped;
        break;
      }
    }
    if (prevQuestion == null || prevQuestion.isEmpty) {
      return (effectiveQuestion: cleanQuestion, intent: currentIntent);
    }

    final prevIntent = parseIntent(prevQuestion);

    // 情况 1：本轮问“第101个呢” / “下一个呢” / “上一个知识点” / “那第5条呢”等省略章/节的序号追问
    final isShortOrdinalFollowUp =
        cleanQuestion.length <= 24 &&
        (RegExp(r'第\s*' + _numPattern + r'\s*[个条项]').hasMatch(cleanQuestion) ||
            RegExp(r'^(?:那|再看看|看看|下一个|下一条|上一个|上一条|后一个|前一个|后面那个|前面那个)').hasMatch(
              cleanQuestion,
            ));

    if (isShortOrdinalFollowUp &&
        (prevIntent.hasKeyPointIndexSelector || prevIntent.mentionsKeyPoint)) {
      int? targetIdx = currentIntent.keyPointStart;
      if (targetIdx == null) {
        final bareNum = RegExp(
          r'第\s*(' + _numPattern + r')\s*[个条项]',
        ).firstMatch(cleanQuestion);
        if (bareNum != null) {
          targetIdx = parseFlexibleOrdinal(bareNum.group(1));
        } else if (prevIntent.keyPointStart != null && !prevIntent.fromEnd) {
          if (RegExp(r'下一个|下一条|后一个|后面').hasMatch(cleanQuestion)) {
            targetIdx = prevIntent.keyPointStart! + 1;
          } else if (RegExp(r'上一个|上一条|前一个|前面').hasMatch(cleanQuestion)) {
            targetIdx = math.max(1, prevIntent.keyPointStart! - 1);
          }
        }
      }

      if (targetIdx != null) {
        final merged = BookLocationIntent(
          chapterNumber: currentIntent.chapterNumber ?? prevIntent.chapterNumber,
          sectionNumber: currentIntent.sectionNumber ?? prevIntent.sectionNumber,
          keyPointStart: targetIdx,
          keyPointEnd: currentIntent.keyPointEnd ?? targetIdx,
          fromEnd: currentIntent.fromEnd,
          lastCount: currentIntent.lastCount,
          firstCount: currentIntent.firstCount,
          asksKeyPointCount: currentIntent.asksKeyPointCount,
          asksKeyPointList: currentIntent.asksKeyPointList,
          asksTocOrLocation: currentIntent.asksTocOrLocation,
          pageStart: currentIntent.pageStart,
          pageEnd: currentIntent.pageEnd,
          explicitPhysicalPage: currentIntent.explicitPhysicalPage,
          mentionsKeyPoint: true,
        );
        return (
          effectiveQuestion: '$prevQuestion（追问：$cleanQuestion）',
          intent: merged,
        );
      }
    }

    // 情况 2：短指代追问（如“展开讲讲”“它的护理措施是什么”“具体表现呢”“这一节还有啥”）
    final hasPronounFollowUp =
        cleanQuestion.length <= 32 &&
        !currentIntent.hasExplicitStructure &&
        RegExp(
          r'^(?:它|这个|那个|该病|这种|这里|这一节|这一章|展开|详细|具体|继续|那|还有|怎么治|怎么护理|为什么)',
        ).hasMatch(cleanQuestion);
    if (hasPronounFollowUp) {
      final merged = BookLocationIntent(
        chapterNumber: prevIntent.chapterNumber,
        sectionNumber: prevIntent.sectionNumber,
        mentionsKeyPoint: currentIntent.mentionsKeyPoint,
      );
      return (
        effectiveQuestion: '$prevQuestion $cleanQuestion',
        intent: merged,
      );
    }

    return (effectiveQuestion: cleanQuestion, intent: currentIntent);
  }

  /// 在限定书本范围内执行结构化定位 + 知识点检索，生成高精度证据块与可点击溯源角标。
  static StructuredLocatorResult locateAndRecall({
    required PureReadDb db,
    required String question,
    required List<String> scopedBookIds,
    List<QaTurn> historyTurns = const [],
    int maxKeyPointHits = 6,
  }) {
    final resolved = resolveWithHistory(question, historyTurns: historyTurns);
    final intent = resolved.intent;
    final effectiveQuestion = resolved.effectiveQuestion;

    if (scopedBookIds.isEmpty) {
      return StructuredLocatorResult(
        intent: intent,
        structuredPromptBlock: '',
        citations: const [],
        matchedEntries: const [],
        matchedParagraphHits: const [],
        scopedChapterIdsByBook: const {},
        numericSeedText: '',
        hasDeterministicHit: false,
      );
    }

    final promptBuf = StringBuffer();
    final citations = <CitationRef>[];
    final citationKeys = <String>{};
    final matchedEntries = <IndexedKeyPointEntry>[];
    final matchedParaHits = <SearchHit>[];
    final scopedChapterIdsByBook = <String, Set<String>>{};
    final numericSeedBuf = StringBuffer();
    var hasDeterministicHit = false;

    void addCitationForEntry(
      IndexedKeyPointEntry entry, {
      ParagraphRecord? matchedPara,
    }) {
      final para =
          matchedPara ?? db.matchParagraphForKeyPoint(entry.book.id, entry.keyPoint);
      final physPage = para?.physicalPage ?? entry.physicalPage;
      final dispPage = para != null && para.logicalPage > 0
          ? para.logicalPage
          : entry.displayPage;
      final badge = '[${entry.book.title} P.$dispPage]';
      final key = '${entry.book.id}|$physPage|${para?.id ?? entry.keyPoint.title}';
      if (!citationKeys.add(key)) return;
      citations.add(
        CitationRef(
          badgeLabel: badge,
          bookId: entry.book.id,
          bookTitle: entry.book.title,
          pdfPath: entry.book.pdfPath,
          chapterId: entry.section.id,
          chapterTitle: entry.pathLabel,
          physicalPage: physPage,
          logicalPage: dispPage,
          paragraphId: para?.id ?? '',
          excerpt: entry.keyPoint.quote.isNotEmpty
              ? entry.keyPoint.quote
              : (para?.text ?? entry.keyPoint.summary),
          bboxes: para?.bboxes ?? const [],
        ),
      );
    }

    void addCitationForParagraph(PureBook book, ParagraphRecord para, String chapterTitle) {
      final dispPage = para.logicalPage > 0 ? para.logicalPage : para.physicalPage;
      final badge = '[${book.title} P.$dispPage]';
      final key = '${book.id}|${para.physicalPage}|${para.id}';
      if (!citationKeys.add(key)) return;
      citations.add(
        CitationRef(
          badgeLabel: badge,
          bookId: book.id,
          bookTitle: book.title,
          pdfPath: book.pdfPath,
          chapterId: para.chapterId,
          chapterTitle: chapterTitle,
          physicalPage: para.physicalPage,
          logicalPage: dispPage,
          paragraphId: para.id,
          excerpt: para.text,
          bboxes: para.bboxes,
        ),
      );
    }

    for (final bookId in scopedBookIds) {
      final book = db.getBook(bookId);
      if (book == null) continue;
      final allNodes = db.listTocNodes(bookId, substantiveOnly: false);
      final index = BookKnowledgeIndex.build(book, allNodes);

      // A. 解析目标章与目标节（数字编号优先，其次按目录标题模糊匹配）
      final targetChapter = _resolveTargetChapter(
        index,
        chapterNumber: intent.chapterNumber,
        question: effectiveQuestion,
      );
      final targetSection = _resolveTargetSection(
        index,
        chapter: targetChapter,
        sectionNumber: intent.sectionNumber,
        question: effectiveQuestion,
      );

      // 记录章节作用域（供后续原文段落检索加权/过滤，自动涵盖中间节下属全部子目）
      final effectiveTargetChapter =
          targetChapter ??
          (targetSection != null ? index.chapterByNodeId[targetSection.id] : null);
      if (targetSection != null) {
        final ids = <String>{targetSection.id};
        for (final entry in index.entriesForNode(targetSection.id)) {
          ids.add(entry.section.id);
        }
        scopedChapterIdsByBook[bookId] = ids;
      } else if (effectiveTargetChapter != null) {
        final ids = <String>{effectiveTargetChapter.id};
        for (final desc in index.descendantsByChapterId[effectiveTargetChapter.id] ?? const <TocNode>[]) {
          ids.add(desc.id);
        }
        for (final sec in index.sectionsByChapterId[effectiveTargetChapter.id] ?? const <TocNode>[]) {
          ids.add(sec.id);
        }
        scopedChapterIdsByBook[bookId] = ids;
      }

      // B. 场景 1：按知识点序号精确定位（如“第五章第100个知识点是什么”“第五章第四节第3个知识点”）
      if (intent.hasKeyPointIndexSelector) {
        final scopeInfo = _resolveKeyPointScope(
          index,
          chapter: effectiveTargetChapter,
          section: targetSection,
        );
        final pool = scopeInfo.entries;
        final scopeLabel = scopeInfo.label;

        promptBuf.writeln('【结构化定位结果 · 书册：《${book.title}》】');
        promptBuf.writeln(
          '定位范围：$scopeLabel（共提取 ${pool.length} 个知识点；全书共 ${index.chapters.length} 章、${index.allEntries.length} 个知识点）',
        );

        if (pool.isEmpty) {
          promptBuf.writeln(
            '状态：该范围内尚未提取知识点（当前知识点数为 0）。请如实告知用户先在阅读页/目录页提取该章节知识点。',
          );
          promptBuf.writeln();
          hasDeterministicHit = true;
          continue;
        }

        final targetIndices = _computeTargetIndices(
          intent,
          totalCount: pool.length,
        );

        if (targetIndices.outOfRangeMessage != null) {
          promptBuf.writeln('状态：${targetIndices.outOfRangeMessage}');
          // 附带首尾边界提示便于用户调整
          final first = pool.first;
          final last = pool.last;
          promptBuf.writeln(
            '边界参考：第 1 个为「${first.keyPoint.title}」（${first.badgeLabel}），最后一个（第 ${pool.length} 个）为「${last.keyPoint.title}」（${last.badgeLabel}）。',
          );
          promptBuf.writeln();
          addCitationForEntry(first);
          addCitationForEntry(last);
          hasDeterministicHit = true;
          continue;
        }

        final selected = targetIndices.indices
            .map((i) => pool[i])
            .toList(growable: false);
        for (final entry in selected) {
          matchedEntries.add(entry);
          final matchedPara = db.matchParagraphForKeyPoint(
            book.id,
            entry.keyPoint,
          );
          addCitationForEntry(entry, matchedPara: matchedPara);
          _writeDetailedEntry(
            promptBuf,
            entry,
            scopeOrdinal: pool.indexOf(entry) + 1,
            scopeTotal: pool.length,
            scopeLabel: scopeLabel,
            matchedPara: matchedPara,
          );
          numericSeedBuf.writeln(entry.keyPoint.title);
          numericSeedBuf.writeln(entry.keyPoint.summary);
          if (entry.keyPoint.quote.isNotEmpty) {
            numericSeedBuf.writeln(entry.keyPoint.quote);
          }
          if (matchedPara != null) {
            numericSeedBuf.writeln(matchedPara.text);
            matchedParaHits.add(
              SearchHit(
                paragraph: matchedPara,
                bookTitle: book.title,
                bookPdfPath: book.pdfPath,
                discipline: book.discipline,
                chapterTitle: entry.pathLabel,
                pageOffset: book.pageOffset,
                score: 1000.0,
                matchedTerms: [entry.keyPoint.title],
              ),
            );
          }
        }

        // 若单条定位，顺带给出相邻前一条/后一条标题，便于用户核对位置与连续追问
        if (selected.length == 1) {
          final onlyIdx = targetIndices.indices.first;
          if (onlyIdx > 0) {
            final prev = pool[onlyIdx - 1];
            promptBuf.writeln(
              '相邻参考（第 $onlyIdx 个）：「${prev.keyPoint.title}」（${prev.section.title}，${prev.badgeLabel}）',
            );
          }
          if (onlyIdx + 1 < pool.length) {
            final next = pool[onlyIdx + 1];
            promptBuf.writeln(
              '相邻参考（第 ${onlyIdx + 2} 个）：「${next.keyPoint.title}」（${next.section.title}，${next.badgeLabel}）',
            );
          }
        }
        promptBuf.writeln();
        hasDeterministicHit = true;
        continue;
      }

      // C. 场景 2：按页码精确定位（如“第350页讲了什么”“P.350有哪些知识点”“物理第366页”）
      if (intent.hasPageSelector) {
        final startNum = intent.pageStart!;
        final endNum = (intent.pageEnd ?? startNum).clamp(startNum, startNum + 4);
        final pageResult = _locateByPageRange(
          db: db,
          index: index,
          startNum: startNum,
          endNum: endNum,
          explicitPhysical: intent.explicitPhysicalPage,
        );
        if (pageResult.paragraphs.isNotEmpty || pageResult.entries.isNotEmpty) {
          promptBuf.writeln('【按页码精确定位 · 书册：《${book.title}》】');
          promptBuf.writeln(pageResult.headerNote);
          if (pageResult.entries.isNotEmpty) {
            promptBuf.writeln('该页已提取知识点（共 ${pageResult.entries.length} 条）：');
            for (final entry in pageResult.entries.take(12)) {
              matchedEntries.add(entry);
              addCitationForEntry(entry);
              promptBuf.writeln(
                '- [${entry.chapter.title} 第${entry.chapterOrdinal}条 / ${entry.section.title} 第${entry.sectionOrdinal}条] '
                '${entry.keyPoint.title}（${entry.badgeLabel}）：${entry.keyPoint.summary}',
              );
              numericSeedBuf.writeln(entry.keyPoint.summary);
            }
          }
          if (pageResult.paragraphs.isNotEmpty) {
            promptBuf.writeln('该页原书正文段落：');
            final tocById = {for (final n in index.allNodes) n.id: n.title};
            for (final para in pageResult.paragraphs.take(10)) {
              final chTitle = tocById[para.chapterId] ?? para.headingPath;
              final dispPage =
                  para.logicalPage > 0 ? para.logicalPage : para.physicalPage;
              addCitationForParagraph(book, para, chTitle);
              matchedParaHits.add(
                SearchHit(
                  paragraph: para,
                  bookTitle: book.title,
                  bookPdfPath: book.pdfPath,
                  discipline: book.discipline,
                  chapterTitle: chTitle,
                  pageOffset: book.pageOffset,
                  score: 900.0,
                  matchedTerms: const [],
                ),
              );
              promptBuf.writeln(
                '- [${book.title} P.$dispPage]（${chTitle.isEmpty ? '正文' : chTitle}）：${para.text}',
              );
              numericSeedBuf.writeln(para.text);
            }
          }
          promptBuf.writeln();
          hasDeterministicHit = true;
          continue;
        }
      }

      // D. 场景 3：章节/目录统计、位置查询、知识点列表汇总
      if (intent.asksKeyPointCount ||
          intent.asksKeyPointList ||
          intent.asksTocOrLocation) {
        _appendTocAndSummaryBlock(
          promptBuf: promptBuf,
          index: index,
          targetChapter: effectiveTargetChapter,
          targetSection: targetSection,
          includeKeyPointTitles:
              intent.asksKeyPointList ||
              (intent.mentionsKeyPoint &&
                  (effectiveTargetChapter != null || targetSection != null)),
          onAddEntry: (entry) {
            matchedEntries.add(entry);
            addCitationForEntry(entry);
            numericSeedBuf.writeln(entry.keyPoint.title);
          },
          onAddAnchorPage: (node) {
            final paras = db.listPageParagraphs(book.id, node.startPage);
            if (paras.isNotEmpty) {
              addCitationForParagraph(book, paras.first, node.title);
              matchedParaHits.add(
                SearchHit(
                  paragraph: paras.first,
                  bookTitle: book.title,
                  bookPdfPath: book.pdfPath,
                  discipline: book.discipline,
                  chapterTitle: node.title,
                  pageOffset: book.pageOffset,
                  score: 500.0,
                  matchedTerms: const [],
                ),
              );
            }
          },
        );
        hasDeterministicHit = true;
      }

      // E. 场景 4：语义/关键词问题 -> 在已提取知识点库中做高精准打分召回（支持章节限定优先）
      if (index.allEntries.isNotEmpty) {
        final kpHits = _searchKeyPoints(
          index: index,
          question: effectiveQuestion,
          scopedChapter: effectiveTargetChapter,
          scopedSection: targetSection,
          limit: maxKeyPointHits,
        );
        if (kpHits.isNotEmpty) {
          promptBuf.writeln('【已提取知识点精准召回 · 书册：《${book.title}》】');
          for (final item in kpHits) {
            final entry = item.entry;
            matchedEntries.add(entry);
            final matchedPara = db.matchParagraphForKeyPoint(
              book.id,
              entry.keyPoint,
            );
            addCitationForEntry(entry, matchedPara: matchedPara);
            promptBuf.writeln(
              '- 知识点（${entry.chapter.title} 第${entry.chapterOrdinal}/${entry.chapterTotal}个 · '
              '${entry.section.title} 第${entry.sectionOrdinal}/${entry.sectionTotal}个 · '
              '全书第${entry.bookOrdinal}个 | 角标：${entry.badgeLabel}）',
            );
            promptBuf.writeln('  标题：${entry.keyPoint.title}');
            if (entry.keyPoint.summary.isNotEmpty) {
              promptBuf.writeln('  要点摘要：${entry.keyPoint.summary}');
              numericSeedBuf.writeln(entry.keyPoint.summary);
            }
            if (entry.keyPoint.quote.isNotEmpty) {
              promptBuf.writeln('  原书引文：${entry.keyPoint.quote}');
              numericSeedBuf.writeln(entry.keyPoint.quote);
            }
          }
          promptBuf.writeln();
        } else if ((effectiveTargetChapter != null || targetSection != null) &&
            !hasDeterministicHit) {
          // 用户限定了某章/某节并问概览类问题（如“第五章第四节讲了什么”）
          final scopeInfo = _resolveKeyPointScope(
            index,
            chapter: effectiveTargetChapter,
            section: targetSection,
          );
          if (scopeInfo.entries.isNotEmpty) {
            promptBuf.writeln('【章节知识点概览 · 书册：《${book.title}》】');
            promptBuf.writeln(
              '目标范围：${scopeInfo.label}（共 ${scopeInfo.entries.length} 个知识点）',
            );
            for (final entry in scopeInfo.entries.take(12)) {
              matchedEntries.add(entry);
              addCitationForEntry(entry);
              promptBuf.writeln(
                '- 第${entry.chapterOrdinal}个（${entry.section.title} 第${entry.sectionOrdinal}个，${entry.badgeLabel}）：'
                '${entry.keyPoint.title} — ${entry.keyPoint.summary}',
              );
              numericSeedBuf.writeln(entry.keyPoint.summary);
            }
            promptBuf.writeln();
            hasDeterministicHit = true;
          }
        }
      }
    }

    return StructuredLocatorResult(
      intent: intent,
      structuredPromptBlock: promptBuf.toString().trim(),
      citations: citations,
      matchedEntries: matchedEntries,
      matchedParagraphHits: matchedParaHits,
      scopedChapterIdsByBook: scopedChapterIdsByBook,
      numericSeedText: numericSeedBuf.toString(),
      hasDeterministicHit: hasDeterministicHit,
    );
  }

  static void _writeDetailedEntry(
    StringBuffer buf,
    IndexedKeyPointEntry entry, {
    required int scopeOrdinal,
    required int scopeTotal,
    required String scopeLabel,
    required ParagraphRecord? matchedPara,
  }) {
    final pageInfo = entry.book.pageOffset != 0 &&
            entry.book.toLogicalPage(entry.physicalPage) > 0
        ? '逻辑P.${entry.displayPage}（物理P.${entry.physicalPage}）'
        : 'P.${entry.physicalPage}';
    buf.writeln(
      '■ 精准命中：$scopeLabel 第 $scopeOrdinal/$scopeTotal 个知识点',
    );
    buf.writeln('  所属位置：${entry.pathLabel}');
    buf.writeln(
      '  编号对照：所属章内第 ${entry.chapterOrdinal}/${entry.chapterTotal} 个 | '
      '所属节内第 ${entry.sectionOrdinal}/${entry.sectionTotal} 个 | '
      '全书第 ${entry.bookOrdinal}/${entry.bookTotal} 个',
    );
    buf.writeln('  对应页码：$pageInfo | 引用角标：${entry.badgeLabel}');
    buf.writeln('  知识点标题：${entry.keyPoint.title}');
    if (entry.keyPoint.summary.isNotEmpty) {
      buf.writeln('  知识点详解：${entry.keyPoint.summary}');
    }
    if (entry.keyPoint.quote.isNotEmpty) {
      buf.writeln('  原书关键引文：${entry.keyPoint.quote}');
    }
    if (entry.keyPoint.tags.isNotEmpty) {
      buf.writeln('  标签：${entry.keyPoint.tags.join('、')}');
    }
    if (matchedPara != null && matchedPara.text.trim().isNotEmpty) {
      final excerpt = matchedPara.text.trim();
      buf.writeln(
        '  对应原书正文：${excerpt.length > 500 ? '${excerpt.substring(0, 500)}…' : excerpt}',
      );
    }
  }

  static ({List<IndexedKeyPointEntry> entries, String label})
  _resolveKeyPointScope(
    BookKnowledgeIndex index, {
    required TocNode? chapter,
    required TocNode? section,
  }) {
    if (section != null) {
      final list = index.entriesForNode(section.id);
      final ch = index.chapterByNodeId[section.id];
      final label = (ch != null && ch.id != section.id)
          ? '${ch.title} › ${section.title}'
          : section.title;
      return (entries: list, label: label);
    }
    if (chapter != null) {
      final list = index.entriesByChapterId[chapter.id] ?? const [];
      return (entries: list, label: chapter.title);
    }
    return (entries: index.allEntries, label: '全书');
  }

  static ({List<int> indices, String? outOfRangeMessage}) _computeTargetIndices(
    BookLocationIntent intent, {
    required int totalCount,
  }) {
    if (totalCount <= 0) {
      return (indices: const [], outOfRangeMessage: '当前范围内没有已提取的知识点。');
    }
    if (intent.lastCount != null) {
      final n = intent.lastCount!.clamp(1, 15);
      final start = math.max(0, totalCount - n);
      return (
        indices: [for (var i = start; i < totalCount; i++) i],
        outOfRangeMessage: null,
      );
    }
    if (intent.firstCount != null) {
      final n = intent.firstCount!.clamp(1, 15);
      final end = math.min(totalCount, n);
      return (
        indices: [for (var i = 0; i < end; i++) i],
        outOfRangeMessage: null,
      );
    }
    final start1 = intent.keyPointStart!;
    final end1 = intent.keyPointEnd ?? start1;

    if (intent.fromEnd) {
      if (start1 < 1 || start1 > totalCount) {
        return (
          indices: const [],
          outOfRangeMessage: '请求的是倒数第 $start1 个知识点，但该范围共有 $totalCount 个知识点，超出有效范围。',
        );
      }
      return (indices: [totalCount - start1], outOfRangeMessage: null);
    }

    if (start1 > totalCount) {
      return (
        indices: const [],
        outOfRangeMessage: '请求的是第 $start1 个知识点，但该范围共有 $totalCount 个知识点，超出有效范围（1–$totalCount）。',
      );
    }

    final clampedEnd1 = math.min(totalCount, math.min(end1, start1 + 14));
    return (
      indices: [for (var i = start1 - 1; i < clampedEnd1; i++) i],
      outOfRangeMessage: null,
    );
  }

  static ({
    String headerNote,
    List<IndexedKeyPointEntry> entries,
    List<ParagraphRecord> paragraphs,
  }) _locateByPageRange({
    required PureReadDb db,
    required BookKnowledgeIndex index,
    required int startNum,
    required int endNum,
    required bool explicitPhysical,
  }) {
    final book = index.book;
    final offset = book.pageOffset;
    var physStart = explicitPhysical ? startNum : startNum + offset;
    var physEnd = explicitPhysical ? endNum : endNum + offset;
    var usedLogicalMapping = !explicitPhysical && offset != 0;

    List<ParagraphRecord> fetchParas(int p1, int p2) {
      final list = <ParagraphRecord>[];
      for (var p = p1; p <= p2; p++) {
        if (p < 1) continue;
        list.addAll(db.listPageParagraphs(book.id, p));
      }
      return list;
    }

    var paras = fetchParas(physStart, physEnd);
    var entries = index.allEntries
        .where((e) => e.physicalPage >= physStart && e.physicalPage <= physEnd)
        .toList(growable: false);

    // 若按逻辑页映射未命中任何内容（例如用户直接输入了物理页码），回退按物理页尝试
    if (paras.isEmpty && entries.isEmpty && usedLogicalMapping) {
      final fallbackParas = fetchParas(startNum, endNum);
      final fallbackEntries = index.allEntries
          .where((e) => e.physicalPage >= startNum && e.physicalPage <= endNum)
          .toList(growable: false);
      if (fallbackParas.isNotEmpty || fallbackEntries.isNotEmpty) {
        physStart = startNum;
        physEnd = endNum;
        paras = fallbackParas;
        entries = fallbackEntries;
        usedLogicalMapping = false;
      }
    }

    final rangeStr = startNum == endNum ? 'P.$startNum' : 'P.$startNum–$endNum';
    final physStr = physStart == physEnd
        ? '物理P.$physStart'
        : '物理P.$physStart–$physEnd';
    final headerNote = usedLogicalMapping
        ? '目标页码：$rangeStr（书本页码偏移 +$offset，对应 $physStr）'
        : '目标页码：$physStr';

    return (headerNote: headerNote, entries: entries, paragraphs: paras);
  }

  static void _appendTocAndSummaryBlock({
    required StringBuffer promptBuf,
    required BookKnowledgeIndex index,
    required TocNode? targetChapter,
    required TocNode? targetSection,
    required bool includeKeyPointTitles,
    required void Function(IndexedKeyPointEntry entry) onAddEntry,
    required void Function(TocNode node) onAddAnchorPage,
  }) {
    final book = index.book;
    promptBuf.writeln('【书本目录与知识点结构统计 · 《${book.title}》】');
    promptBuf.writeln(
      '全书概况：共 ${book.totalPages} 页（页码偏移 ${book.pageOffset >= 0 ? '+${book.pageOffset}' : '${book.pageOffset}'}），'
      '共 ${index.chapters.length} 章、${index.allEntries.length} 个已提取知识点。',
    );

    if (targetSection != null) {
      final entries = index.entriesForNode(targetSection.id);
      final parent = index.chapterByNodeId[targetSection.id];
      promptBuf.writeln(
        '目标小节：${parent != null && parent.id != targetSection.id ? '${parent.title} › ' : ''}'
        '${targetSection.title}（${index.pageRangeLabel(targetSection)}，共 ${entries.length} 个知识点）',
      );
      onAddAnchorPage(targetSection);
      if (includeKeyPointTitles && entries.isNotEmpty) {
        for (var idx = 0; idx < entries.length && idx < 30; idx++) {
          final entry = entries[idx];
          onAddEntry(entry);
          promptBuf.writeln(
            '  ${idx + 1}. ${entry.keyPoint.title}（${entry.badgeLabel}）',
          );
        }
        if (entries.length > 30) {
          promptBuf.writeln('  …（其余 ${entries.length - 30} 条已省略，可按具体序号查看）');
        }
      }
      promptBuf.writeln();
      return;
    }

    if (targetChapter != null) {
      final directSections =
          index.directSectionsByChapterId[targetChapter.id] ?? const [];
      final leafSections = index.sectionsByChapterId[targetChapter.id] ?? const [];
      final entries = index.entriesByChapterId[targetChapter.id] ?? const [];
      final secCountNote = directSections.length == leafSections.length
          ? '共 ${directSections.length} 节'
          : '共 ${directSections.length} 节（细分为 ${leafSections.length} 个子目单元）';
      promptBuf.writeln(
        '目标章节：${targetChapter.title}（${index.pageRangeLabel(targetChapter)}，'
        '$secCountNote、${entries.length} 个知识点）',
      );
      onAddAnchorPage(targetChapter);
      var runningStart = 1;
      for (var i = 0; i < directSections.length; i++) {
        final sec = directSections[i];
        final secEntries = index.entriesForNode(sec.id);
        final rangeDesc = secEntries.isEmpty
            ? '0 个知识点'
            : '${secEntries.length} 个知识点（章内第 $runningStart–${runningStart + secEntries.length - 1} 个）';
        runningStart += secEntries.length;
        promptBuf.writeln(
          '  - ${sec.title}（${index.pageRangeLabel(sec)}，$rangeDesc）',
        );
      }
      if (includeKeyPointTitles && entries.isNotEmpty) {
        promptBuf.writeln('知识点标题清单（前 30 条）：');
        for (final entry in entries.take(30)) {
          onAddEntry(entry);
          promptBuf.writeln(
            '  ${entry.chapterOrdinal}. [${entry.section.title}] ${entry.keyPoint.title}（${entry.badgeLabel}）',
          );
        }
        if (entries.length > 30) {
          promptBuf.writeln(
            '  …（本章共 ${entries.length} 条，可继续指定如“第31到50个知识点”或具体小节查看）',
          );
        }
      }
      promptBuf.writeln();
      return;
    }

    // 全书目录概览
    for (var i = 0; i < index.chapters.length; i++) {
      final ch = index.chapters[i];
      final secs = index.directSectionsByChapterId[ch.id] ?? const [];
      final kps = index.entriesByChapterId[ch.id] ?? const [];
      promptBuf.writeln(
        '  ${i + 1}. ${ch.title}（${index.pageRangeLabel(ch)}，${secs.length} 节，共 ${kps.length} 个知识点）',
      );
      if (i == 0) onAddAnchorPage(ch);
    }
    promptBuf.writeln();
  }

  /// 解析目标「章」节点：优先匹配显式章号，其次按标题关键词在问题中匹配。
  static TocNode? _resolveTargetChapter(
    BookKnowledgeIndex index, {
    required int? chapterNumber,
    required String question,
  }) {
    if (index.chapters.isEmpty) return null;

    if (chapterNumber != null) {
      // 1. 先按标题里的真实“第X章/篇/编/单元”编号匹配（避免有绪论/总论导致下标偏移）
      for (final ch in index.chapters) {
        final numInTitle = _extractLeadingChapterNumber(ch.title);
        if (numInTitle == chapterNumber) return ch;
      }
      // 2. 兜底按顺序下标匹配（1-based）
      if (chapterNumber >= 1 && chapterNumber <= index.chapters.length) {
        return index.chapters[chapterNumber - 1];
      }
    }

    // 3. 按章标题核心词在问题中匹配
    final normQ = _normKey(question);
    TocNode? best;
    var bestLen = 0;
    for (final ch in index.chapters) {
      final core = _normKey(_stripHeadingPrefix(ch.title));
      if (core.length >= 3 && normQ.contains(core) && core.length > bestLen) {
        best = ch;
        bestLen = core.length;
      }
    }
    return best;
  }

  /// 解析目标「节/子目」节点：
  /// - 显式节号（如“第五章第四节”）优先在章的直接子节（L2）匹配，再回退到章内全部后代节点；
  /// - 标题关键词（如“慢性肾衰竭”“急性肾小球肾炎”）同时覆盖 L2 节与 L3 子目，取最长最精确匹配。
  static TocNode? _resolveTargetSection(
    BookKnowledgeIndex index, {
    required TocNode? chapter,
    required int? sectionNumber,
    required String question,
  }) {
    final directCandidates = chapter != null
        ? (index.directSectionsByChapterId[chapter.id] ?? const <TocNode>[])
        : const <TocNode>[];
    final allCandidates = chapter != null
        ? (index.descendantsByChapterId[chapter.id] ?? const <TocNode>[])
        : [
            for (final ch in index.chapters)
              ...(index.descendantsByChapterId[ch.id] ?? const <TocNode>[]),
          ];
    final effectiveCandidates = allCandidates.isNotEmpty
        ? allCandidates
        : directCandidates;
    if (effectiveCandidates.isEmpty) return null;

    if (sectionNumber != null && chapter != null) {
      // 先在直接子节中按真实“第X节”匹配
      for (final sec in directCandidates) {
        if (sec.id == chapter.id) continue;
        final numInTitle = _extractLeadingSectionNumber(sec.title);
        if (numInTitle == sectionNumber) return sec;
      }
      // 再在所有后代节点中按真实“第X节”匹配
      for (final sec in effectiveCandidates) {
        final numInTitle = _extractLeadingSectionNumber(sec.title);
        if (numInTitle == sectionNumber) return sec;
      }
      // 兜底按直接子节 1-based 下标匹配
      final realDirect = directCandidates.where((s) => s.id != chapter.id).toList();
      if (sectionNumber >= 1 && sectionNumber <= realDirect.length) {
        return realDirect[sectionNumber - 1];
      }
    }

    // 按子节/子目标题核心词匹配（如“慢性肾衰竭”“肾病综合征”“血液净化治疗的护理”）
    final normQ = _normKey(question);
    TocNode? best;
    var bestScore = 0;
    for (final sec in effectiveCandidates) {
      if (chapter != null && sec.id == chapter.id) continue;
      final core = _normKey(_stripHeadingPrefix(sec.title));
      if (core.length < 3) continue;
      if (const {'概述', '总论', '绪论', '护理', '治疗', '诊断', '评估'}.contains(core)) {
        continue;
      }
      if (normQ.contains(core)) {
        final score = core.length * 10 + (chapter != null ? 5 : 0);
        if (score > bestScore) {
          bestScore = score;
          best = sec;
        }
      }
    }
    return best;
  }

  /// 在已提取知识点库中执行词项相关性检索（标题权重大于摘要/引文/章节路径）。
  static List<({IndexedKeyPointEntry entry, double score})> _searchKeyPoints({
    required BookKnowledgeIndex index,
    required String question,
    required TocNode? scopedChapter,
    required TocNode? scopedSection,
    required int limit,
  }) {
    final terms = extractSalientTerms(question);
    if (terms.isEmpty) return const [];

    List<IndexedKeyPointEntry> pool;
    if (scopedSection != null) {
      pool = index.entriesForNode(scopedSection.id);
    } else if (scopedChapter != null) {
      pool = index.entriesByChapterId[scopedChapter.id] ?? const [];
    } else {
      pool = index.allEntries;
    }
    if (pool.isEmpty) pool = index.allEntries;

    final scored = <({IndexedKeyPointEntry entry, double score})>[];
    for (final entry in pool) {
      final titleNorm = _normForSearch(entry.keyPoint.title);
      final summaryNorm = _normForSearch(entry.keyPoint.summary);
      final quoteNorm = _normForSearch(entry.keyPoint.quote);
      final pathNorm = _normForSearch(entry.pathLabel);

      var score = 0.0;
      var matchedCount = 0;
      for (final term in terms) {
        var hitThis = false;
        if (titleNorm.contains(term)) {
          score += 18.0;
          hitThis = true;
        }
        if (summaryNorm.contains(term)) {
          score += 9.0;
          hitThis = true;
        }
        if (quoteNorm.contains(term)) {
          score += 6.0;
          hitThis = true;
        }
        if (pathNorm.contains(term)) {
          score += 3.0;
          hitThis = true;
        }
        if (hitThis) matchedCount++;
      }

      final minMatched = terms.length <= 2 ? 1 : 2;
      if (matchedCount < minMatched || score < 12.0) continue;
      scored.add((entry: entry, score: score + matchedCount * 4.0));
    }

    scored.sort((a, b) => b.score.compareTo(a.score));
    return scored.take(limit).toList(growable: false);
  }

  /// 提取适合检索的关键实词（剥离结构化定位短语与问答虚词，避免淹没专业关键词）。
  static List<String> extractSalientTerms(String question) {
    var cleaned = _normForSearch(question);
    // 剥离“第X章/第Y节/第N个知识点/P.xx/第xx页”等定位前缀
    cleaned = cleaned
        .replaceAll(
          RegExp(r'第\s*' + _numPattern + r'\s*[篇编部章节页个条项]'),
          ' ',
        )
        .replaceAll(RegExp(r'[pP]\.?\s*\d{1,5}'), ' ')
        .replaceAll(
          RegExp(r'知识点|要点|考点|条目|重点|目录|倒数|最后|前面|一下|请问|告诉我|帮我查'),
          ' ',
        );

    const stopBigrams = {
      '什么', '怎么', '如何', '哪些', '为什', '是否', '可以', '应该', '需要',
      '请问', '一下', '多少', '以及', '关于', '这个', '那个', '我们', '你们', '他们',
      '进行', '主要', '包括', '特点', '原则', '标准', '指南', '书里', '原文', '依据',
      '内容', '介绍', '详细', '讲解', '说明', '总结', '概括', '归纳', '整理', '列出',
      '具体', '相关', '意思', '含义', '属于', '在第', '第几', '几页', '哪页',
      '讲了', '说了', '写了', '提到', '问题', '追问', '本书', '全书', '这本', '书中',
    };

    final terms = <String>[];
    for (final m in RegExp(r'[a-z0-9]+(?:[.\-/+][a-z0-9]+)*').allMatches(cleaned)) {
      final w = m.group(0)!;
      if (w.length >= 2 && !terms.contains(w)) {
        terms.add(w);
      }
    }
    for (final m in RegExp(r'[\u4e00-\u9fff]{2,}').allMatches(cleaned)) {
      final run = m.group(0)!;
      final runes = run.runes.toList(growable: false);
      for (var i = 0; i + 1 < runes.length; i++) {
        final bg =
            String.fromCharCode(runes[i]) + String.fromCharCode(runes[i + 1]);
        if (!stopBigrams.contains(bg) && !terms.contains(bg)) {
          terms.add(bg);
        }
      }
    }
    return terms;
  }

  static int? _extractLeadingChapterNumber(String title) {
    final m = RegExp(
      r'^(?:第\s*(' + _numPattern + r')\s*[章篇编部单元]|(?:chapter|part|unit)\s*(\d+))',
      caseSensitive: false,
    ).firstMatch(title.trim());
    if (m == null) return null;
    return parseFlexibleOrdinal(m.group(1) ?? m.group(2));
  }

  static int? _extractLeadingSectionNumber(String title) {
    final m = RegExp(
      r'^(?:第\s*(' +
          _numPattern +
          r')\s*节|section\s*(\d+)|(' +
          _numPattern +
          r')、)',
      caseSensitive: false,
    ).firstMatch(title.trim());
    if (m == null) return null;
    return parseFlexibleOrdinal(m.group(1) ?? m.group(2) ?? m.group(3));
  }

  static String _stripHeadingPrefix(String title) {
    return title
        .trim()
        .replaceFirst(
          RegExp(
            '^(?:第\\s*$_numPattern\\s*[篇编部章节]|'
            r'(?:chapter|part|unit|section)\s+[ivx\d\.]+|'
            r'\d+(?:\.\d+){1,2}|[一二三四五六七八九十]+、|（[一二三四五六七八九十]+）)\s*',
            caseSensitive: false,
          ),
          '',
        )
        .trim();
  }

  static String _normKey(String input) => input
      .toLowerCase()
      .replaceAll(RegExp(r'[\s\u3000·•—–\-_\.:：;；,，。、!！?？\(\)（）【】\[\]“”"\x27]'), '');

  static String _normForSearch(String input) => input
      .toLowerCase()
      .replaceAll('₂', '2')
      .replaceAll('₃', '3')
      .replaceAll('Ⅰ', 'i')
      .replaceAll('Ⅱ', 'ii')
      .replaceAll('Ⅲ', 'iii')
      .replaceAll('Ⅳ', 'iv')
      .replaceAll('µ', 'u')
      .replaceAll('μ', 'u');
}
