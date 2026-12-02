import '../data/models.dart';
import 'front_matter_cleaner.dart';

/// PDF 内置书签（Outline）原始节点。
class RawOutlineItem {
  const RawOutlineItem({
    required this.title,
    required this.pageNumber,
    this.children = const [],
  });

  final String title;
  final int? pageNumber;
  final List<RawOutlineItem> children;
}

/// 目录提取来源，用于诊断与测试校验。
enum TocSource {
  outline,
  printedToc,
  bodyHeadings,
  fallback,
}

/// 目录解析结果：包含规范化后的多级目录节点列表与推断出的页码偏移量。
///
/// 页码偏移量权威定义（与 `PureBook.pageOffset` 一致）：
/// `logicalPage = physicalPage - inferredPageOffset`
/// 即 `inferredPageOffset = physicalPage - logicalPage`。
/// 例如正文第 1 页位于 PDF 物理第 18 页时，`inferredPageOffset = 17`。
class TocParseResult {
  const TocParseResult({
    required this.nodes,
    required this.inferredPageOffset,
    this.source = TocSource.fallback,
  });

  final List<TocNode> nodes;
  final int inferredPageOffset;
  final TocSource source;
}

class _PrintedTocEntry {
  const _PrintedTocEntry({
    required this.title,
    required this.printedPage,
    required this.tier,
    this.isBackMatter = false,
  });

  final String title;
  final int printedPage;
  final int tier;
  final bool isBackMatter;

  _PrintedTocEntry copyWith({
    String? title,
    int? printedPage,
    int? tier,
    bool? isBackMatter,
  }) {
    return _PrintedTocEntry(
      title: title ?? this.title,
      printedPage: printedPage ?? this.printedPage,
      tier: tier ?? this.tier,
      isBackMatter: isBackMatter ?? this.isBackMatter,
    );
  }
}

class _RunningHeaderProfile {
  const _RunningHeaderProfile({
    required this.keyPageCounts,
    required this.keyFirstPage,
  });

  /// 归一化页眉/页脚键 -> 在多少个不同页面顶部/底部出现过
  final Map<String, int> keyPageCounts;

  /// 归一化页眉/页脚键 -> 首次出现的物理页码
  final Map<String, int> keyFirstPage;
}

/// 多级书本目录提取引擎 + 稳健页码偏移推断。
/// 提取优先级：
/// 1) PDF 内置 Outline（多层嵌套保留、脏标题清洗、去重、越界修正、残缺降级）；
/// 2) 印刷目录页（跨多页、单/双栏、OCR 脏引导符、无点线空格对齐、断行续接、多段择优）
///    + 正文标题锚点与页眉页脚印刷页码联合多数投票推断偏移量；
/// 3) 正文启发式标题扫描（严格隔离非正文/目录页 + 强力页眉/页脚过滤 + 正文引用过滤 + 低级标题防爆）；
/// 4) 单一正文兜底节点。
abstract final class TocParser {
  // ---- 标题层级识别正则 ----
  static final _partTierRe = RegExp(
    r'^(?:第\s*[一二三四五六七八九十百千万零〇两\d]+\s*[篇编部]|(?:上|中|下)\s*篇|part\s+[ivx\d]+)(?:[\s:：\-—\.]|$)',
    caseSensitive: false,
  );
  static final _chapterTierRe = RegExp(
    r'^(?:第\s*[一二三四五六七八九十百千万零〇两\d]+\s*章|chapter\s+\d+|unit\s+\d+|模\s*块\s*[一二三四五六七八九十\d]+|专\s*题\s*[一二三四五六七八九十\d]+)(?:[\s:：\-—\.]|$|[\u4e00-\u9fff])',
    caseSensitive: false,
  );
  static final _backMatterTierRe = RegExp(
    r'^(?:附\s*录(?:\s*[一二三四五六七八九十\dA-Za-z]+)?|appendix(?:\s+[a-z\d]+)?|参\s*考\s*文\s*献|references|中\s*英\s*文\s*名\s*词\s*对\s*照(?:\s*索\s*引)?|缩\s*略\s*语\s*表|索\s*引|index)(?:[\s:：\-—\.]|$|[\u4e00-\u9fff])',
    caseSensitive: false,
  );
  static final _sectionTierRe = RegExp(
    r'^(?:第\s*[一二三四五六七八九十百千万零〇两\d]+\s*节|section\s+\d+(?:\.\d+)?|\d+\.\d+(?!\.\d)\s+\S)',
    caseSensitive: false,
  );
  static final _subSectionTierRe = RegExp(
    r'^(?:\d+\.\d+\.\d+\s+\S|[一二三四五六七八九十]+、\s*\S{1,40}|（[一二三四五六七八九十]+）\s*\S{1,40}|附\s*[:：]\s*\S{1,40})',
  );

  /// 孤立纯章节编号行（常见于正文大标题换行排版：`第一章\n绪论`）
  static final _bareHeadingPrefixRe = RegExp(
    r'^(?:第\s*[一二三四五六七八九十百千万零〇两\d]+\s*[篇编部章节]|chapter\s+\d+|part\s+[ivx\d]+|unit\s+\d+|section\s+\d+(?:\.\d+)?)$',
    caseSensitive: false,
  );

  // ---- 引导符 & 目录行解析正则 ----
  /// 引导符+页码（容忍点、省略号、中圆点、短横、下划线及混入其中的 OCR 杂质 `；;：:，,、'`）
  static final _leaderAndPageRe = RegExp(
    r'^(?<title>.+?)\s*'
    r'(?:[\.\u2026\u00b7\u2022\u2027\u2500\u2014\u2013\u2015_\-~]{2,}|(?:\.\s*){3,}|\u2026{2,})'
    r'(?:[\s\u3000;；:：,，、\u0027"`~\-\u2014\u2013_\.\u2026\u00b7\u2022\u2027。]*)'
    r'(?<page>\d{1,4}|[ivxlcdm]{1,6})\s*$',
    caseSensitive: false,
  );

  /// 纯引导符+页码行（折行目录末行）
  static final _leaderOnlyPageRe = RegExp(
    r'^(?:[\.\u2026\u00b7\u2022\u2027\u2500\u2014\u2013\u2015_\-~]{2,}|(?:\.\s*){3,}|\u2026{2,})'
    r'(?:[\s\u3000;；:：,，、\u0027"`~\-\u2014\u2013_\.\u2026\u00b7\u2022\u2027。]*)'
    r'(?<page>\d{1,4}|[ivxlcdm]{1,6})\s*$',
    caseSensitive: false,
  );

  /// 无引导符但以空白分隔尾部页码的目录行
  static final _spacedTocEntryRe = RegExp(
    r'^(?<title>.+?)(?:\s{2,}|\t+|(?<=[\u4e00-\u9fff\)）])\s+)(?<page>\d{1,4})\s*$',
  );

  /// 同行双栏目录拆分正则（匹配一行内的多个“条目 + 引导符/宽空格 + 页码”段）
  static final _twoColWithLeaderRe = RegExp(
    r'^(?<left>.+?'
    r'(?:[\.\u2026\u00b7\u2022\u2027\u2500\u2014\u2013\u2015_\-~]{2,}|(?:\.\s*){3,}|\u2026{2,})'
    r'[\s\u3000;；:：,，、\u0027"`~\-\u2014\u2013_\.\u2026\u00b7\u2022\u2027。]*\d{1,4})'
    r'(?:\s{2,}|\t+)'
    r'(?<right>.+?'
    r'(?:(?:[\.\u2026\u00b7\u2022\u2027\u2500\u2014\u2013\u2015_\-~]{2,}|(?:\.\s*){3,}|\u2026{2,})'
    r'[\s\u3000;；:：,，、\u0027"`~\-\u2014\u2013_\.\u2026\u00b7\u2022\u2027。]*|\s{2,}|\t+|(?<=[\u4e00-\u9fff\)）])\s+)\d{1,4})\s*$',
  );
  static final _twoColSpacedRe = RegExp(
    r'^(?<left>(?:第\s*[一二三四五六七八九十百千万零〇两\d]+\s*[篇编部章节]|chapter\s+\d+|section\s+\d+|\d+\.\d+\s+\S|附\s*录|参\s*考\s*文\s*献|[^\n\d]{2,28})\s+\d{1,4})'
    r'(?:\s{3,}|\t+)'
    r'(?<right>(?:第\s*[一二三四五六七八九十百千万零〇两\d]+\s*[篇编部章节]|chapter\s+\d+|section\s+\d+|\d+\.\d+\s+\S|附\s*录|参\s*考\s*文\s*献|[^\n\d]{2,28})\s+\d{1,4})\s*$',
    caseSensitive: false,
  );

  /// 清理标题中残余的引导符和尾部页码（适用于 Outline 脏书签或残留点线）
  static final _dirtyTrailingLeaderRe = RegExp(
    r'[\s\u3000]*'
    r'(?:[\.\u2026\u00b7\u2022\u2027\u2500\u2014\u2013\u2015_\-~]{3,}|(?:\.\s*){3,}|\u2026{2,})'
    r'[\s\u3000;；:：,，、\u0027"`~\-\u2014\u2013_\.\u2026\u00b7\u2022\u2027。]*'
    r'(?:\d{1,4}|[ivxlcdm]{1,6})?\s*$',
    caseSensitive: false,
  );

  /// 任何行内出现明显目录点线特征（用于正文扫描拒绝漏网目录行）
  static final _containsDotLeaderRe = RegExp(
    r'(?:\.{4,}|\u2026{2,}|·{4,}|•{4,}|(?:\.\s*){4,})',
  );

  // ---- 页眉/页脚与印刷页码提取正则 ----
  static final _purePageNumberRe = RegExp(
    r'^[\s\u3000\-—–·•\|｜\[\(■▪□●◆◇]*(?:(?<num>\d{1,4})|[ivxlcdm]{1,6}|第\s*(?<zhNum>\d{1,4})\s*页|page\s*(?<enNum>\d{1,4}))[\s\u3000\-—–·•\|｜\]\)■▪□●◆◇]*$',
    caseSensitive: false,
  );

  /// 偶数页典型页眉：`| 4 | 第一章 绪 论`、`4 第一章 绪 论`、`4 · 绪论`
  static final _leadingPageHeaderRe = RegExp(
    r'^[\s\u3000\|｜\[\(]*?(?<num>\d{1,4})[\s\u3000]*[\|｜\]\)·•\-—–]*[\s\u3000]+(?<rest>[^\d\s].{1,42})$',
  );

  /// 奇数页典型页眉：`第一章绪 论 3`、`第一章 绪 论 5`、`绪论 | 7 |`、`Chapter 1 Intro 12`
  static final _trailingPageHeaderRe = RegExp(
    r'^(?<head>.{2,44}?)(?:[\s\u3000]+[\|｜·•\-—–]*[\s\u3000]*|[\s\u3000]*[\|｜][\s\u3000]*)(?<num>\d{1,4})[\s\u3000\|｜\)\]]*$',
  );

  /// 尾部数字前不应被当作页码误杀的技术/医学前缀（如 `维生素B 12`、`Type 2`、`Stage 3`、`第 3`）
  static final _safeTrailingNumContextRe = RegExp(
    r'(?:维生素\s*[A-Za-z]|vitamin\s*[A-Za-z]|type|stage|grade|class|phase|level|covid|sars|icd|dsm|version|ver\.|no\.|表|图|fig\.|table|第)\s*$',
    caseSensitive: false,
  );

  /// 正文交叉引用检测（如 `见第三章`、`详见第5节`、`在第一章中`、`第一章介绍了...`）
  static final _bodyCrossRefRe = RegExp(
    r'(?:详见|参见|参阅|见第|参考第|参照第|如第.{1,6}所述|在第.{1,8}[中里内]|由第.{1,8}可知|第\s*[一二三四五六七八九十百\d]+\s*[篇编部章节](?:中|里|内|已|将|曾|的|介绍|讨论|阐述|所述|详见|主要))',
  );

  static final _zhHeadingNumPrefixRe = RegExp(
    r'^第\s*([一二三四五六七八九十百千万零〇两\d]+)\s*([篇编部章节])\s*(.*)$',
  );

  /// 构建全书多级目录并推断页码偏移。
  static TocParseResult build({
    required String bookId,
    required List<RawOutlineItem> outline,
    required List<String> pageTexts,
    required List<PageCleanDecision> cleanDecisions,
  }) {
    final totalPages = pageTexts.length;
    if (totalPages == 0) {
      return const TocParseResult(
        nodes: [],
        inferredPageOffset: 0,
        source: TocSource.fallback,
      );
    }

    // 统一规范化决策表长度，防止调用方传入长度不一致
    final decisions = cleanDecisions.length == totalPages
        ? cleanDecisions
        : FrontMatterCleaner.classifyPages(pageTexts);

    final firstSubstantivePage = decisions
        .firstWhere(
          (d) => d.isSubstantive,
          orElse: () =>
              const PageCleanDecision(physicalPage: 1, isSubstantive: true),
        )
        .physicalPage;

    // 收集印刷目录页（结合 decisions 与独立检测，双保险）
    final tocPageSet = _resolveTocPageSet(pageTexts, decisions);

    // 预构建全书正文页眉/页脚印刷页码投票分布（多阶段复用）
    final headerFooterOffsetVotes = _collectHeaderFooterOffsetVotes(
      pageTexts: pageTexts,
      cleanDecisions: decisions,
      tocPageSet: tocPageSet,
    );

    // 1. 尝试解析 PDF 内置 Outline
    final fromOutline = _fromOutline(
      bookId: bookId,
      outline: outline,
      totalPages: totalPages,
      cleanDecisions: decisions,
    );
    final substantiveOutlineCount =
        fromOutline.where((n) => n.isSubstantive).length;

    // 如果 Outline 残缺（如厚书仅有 <= 1 条有效书签），尝试与印刷目录页比较择优
    TocParseResult? printedResult;
    final outlineLooksIncomplete =
        substantiveOutlineCount == 0 ||
        (totalPages >= 20 && substantiveOutlineCount <= 1);
    if (outlineLooksIncomplete && tocPageSet.isNotEmpty) {
      printedResult = _fromPrintedToc(
        bookId: bookId,
        pageTexts: pageTexts,
        cleanDecisions: decisions,
        tocPages: tocPageSet.toList()..sort(),
        firstSubstantivePage: firstSubstantivePage,
        headerFooterOffsetVotes: headerFooterOffsetVotes,
      );
    }

    if (fromOutline.isNotEmpty && substantiveOutlineCount > 0) {
      // 仅当 Outline 明显残缺且印刷目录页提取出更丰富的多级目录时才让位给印刷目录
      if (outlineLooksIncomplete &&
          printedResult != null &&
          printedResult.nodes.length >= 3) {
        return printedResult;
      }
      final offset = _inferOffsetForPhysicalNodes(
        nodes: fromOutline,
        firstSubstantivePage: firstSubstantivePage,
        totalPages: totalPages,
        headerFooterOffsetVotes: headerFooterOffsetVotes,
      );
      return TocParseResult(
        nodes: fromOutline,
        inferredPageOffset: offset,
        source: TocSource.outline,
      );
    }

    // 2. 解析印刷目录页（TOC Pages）
    printedResult ??= tocPageSet.isEmpty
        ? null
        : _fromPrintedToc(
            bookId: bookId,
            pageTexts: pageTexts,
            cleanDecisions: decisions,
            tocPages: tocPageSet.toList()..sort(),
            firstSubstantivePage: firstSubstantivePage,
            headerFooterOffsetVotes: headerFooterOffsetVotes,
          );
    if (printedResult != null && printedResult.nodes.isNotEmpty) {
      return printedResult;
    }

    // 3. 正文启发式标题扫描（严格跳过非正文/目录页，强力过滤页眉/页脚）
    final scanned = _fromBodyHeadings(
      bookId: bookId,
      pageTexts: pageTexts,
      cleanDecisions: decisions,
      tocPageSet: tocPageSet,
    );
    if (scanned.isNotEmpty) {
      final offset = _inferOffsetForPhysicalNodes(
        nodes: scanned,
        firstSubstantivePage: firstSubstantivePage,
        totalPages: totalPages,
        headerFooterOffsetVotes: headerFooterOffsetVotes,
      );
      return TocParseResult(
        nodes: scanned,
        inferredPageOffset: offset,
        source: TocSource.bodyHeadings,
      );
    }

    // 4. 最终兜底：单一全文正文节点
    final lastSubstantive = decisions
        .lastWhere(
          (d) => d.isSubstantive,
          orElse: () => PageCleanDecision(
            physicalPage: totalPages,
            isSubstantive: true,
          ),
        )
        .physicalPage;
    final fallbackNodes = [
      TocNode(
        id: '${bookId}_ch_1',
        bookId: bookId,
        parentId: '',
        title: '全文正文',
        level: 1,
        startPage: firstSubstantivePage,
        endPage: lastSubstantive.clamp(firstSubstantivePage, totalPages),
        sortOrder: 0,
        isSubstantive: true,
      ),
    ];
    final fallbackOffset = _inferOffsetForPhysicalNodes(
      nodes: fallbackNodes,
      firstSubstantivePage: firstSubstantivePage,
      totalPages: totalPages,
      headerFooterOffsetVotes: headerFooterOffsetVotes,
    );
    return TocParseResult(
      nodes: fallbackNodes,
      inferredPageOffset: fallbackOffset,
      source: TocSource.fallback,
    );
  }

  /// 汇总印刷目录页集合（合并 `cleanDecisions` 标记与目录页特征检测结果）。
  static Set<int> _resolveTocPageSet(
    List<String> pageTexts,
    List<PageCleanDecision> decisions,
  ) {
    final set = <int>{};
    for (final d in decisions) {
      if (d.kind == PageKind.toc || d.reason.contains('目录')) {
        set.add(d.physicalPage);
      }
    }
    if (set.isNotEmpty) return set;

    // 兜底：若调用方手工构造了 cleanDecisions 且未填 kind/reason，则直接用 FrontMatterCleaner 识别
    final total = pageTexts.length;
    final limit = total <= 10
        ? total
        : (total * 0.28).ceil().clamp(12, 60).clamp(1, total);
    var inTocRun = false;
    for (var i = 0; i < limit; i++) {
      final lines = _splitLines(pageTexts[i]);
      if (FrontMatterCleaner.isLikelyTocPage(lines, inTocRun: inTocRun)) {
        set.add(i + 1);
        inTocRun = true;
      } else if (inTocRun && lines.length >= 3) {
        inTocRun = false;
      }
    }
    return set;
  }

  // ===========================================================================
  // 阶段 1：PDF 内置 Outline 解析与校验
  // ===========================================================================

  static List<TocNode> _fromOutline({
    required String bookId,
    required List<RawOutlineItem> outline,
    required int totalPages,
    required List<PageCleanDecision> cleanDecisions,
  }) {
    if (outline.isEmpty) return const [];

    // 预先找出某个子树下第一个合法物理页码（处理父书签 pageNumber 为 null 的情况）
    int? findFirstValidPage(RawOutlineItem item) {
      if (item.pageNumber != null && item.pageNumber! > 0) {
        return item.pageNumber!.clamp(1, totalPages);
      }
      for (final child in item.children) {
        final found = findFirstValidPage(child);
        if (found != null) return found;
      }
      return null;
    }

    final rawFlat = <({
      String id,
      String parentId,
      String title,
      int rawLevel,
      int startPage,
      bool isSubstantive,
    })>[];

    var seq = 0;
    var lastValidPage = 1;
    final seenAtParent = <String>{};

    void walk(List<RawOutlineItem> items, String parentId, int level) {
      for (final item in items) {
        final cleanedTitle = _cleanTitle(item.title, stripTrailingPage: true);
        if (cleanedTitle.isEmpty) {
          // 空标题节点跳过自身，但保留其子节点避免丢失整棵子树
          if (item.children.isNotEmpty) {
            walk(item.children, parentId, level);
          }
          continue;
        }

        final resolvedPage =
            findFirstValidPage(item) ?? lastValidPage.clamp(1, totalPages);
        final page = resolvedPage.clamp(1, totalPages);
        lastValidPage = page;

        // 同父节点同页同归一化标题去重
        final dedupKey = '$parentId|$page|${_normalizeCompareKey(cleanedTitle)}';
        if (!seenAtParent.add(dedupKey)) {
          if (item.children.isNotEmpty) {
            walk(item.children, parentId, level);
          }
          continue;
        }

        seq++;
        final id = '${bookId}_toc_$seq';
        final decision = cleanDecisions[page - 1];
        final isNonSubHeading = FrontMatterCleaner.isNonSubstantiveHeading(
          cleanedTitle,
        );
        // 保护扫描教材常见的“篇扉页/章扉页”（整页仅数个大字而被判为 blank/cover，但书签明确指向正式篇/章/节）
        final isExplicitBodyHeading =
            _classifyHeadingTier(cleanedTitle) != null &&
            decision.kind != PageKind.toc &&
            decision.kind != PageKind.copyright &&
            decision.kind != PageKind.preface;
        final substantive =
            !isNonSubHeading &&
            (decision.isSubstantive || isExplicitBodyHeading);

        rawFlat.add((
          id: id,
          parentId: parentId,
          title: cleanedTitle,
          rawLevel: level,
          startPage: page,
          isSubstantive: substantive,
        ));

        if (item.children.isNotEmpty) {
          walk(item.children, id, level + 1);
        }
      }
    }

    walk(outline, '', 1);
    if (rawFlat.isEmpty) return const [];

    // 压缩稀疏层级到连续 1..N
    final presentLevels = rawFlat.map((e) => e.rawLevel).toSet().toList()
      ..sort();
    final levelMap = {
      for (var i = 0; i < presentLevels.length; i++) presentLevels[i]: i + 1,
    };

    final result = <TocNode>[];
    for (var i = 0; i < rawFlat.length; i++) {
      final cur = rawFlat[i];
      final curLevel = levelMap[cur.rawLevel]!;
      var endPage = totalPages;
      for (var j = i + 1; j < rawFlat.length; j++) {
        final nextLevel = levelMap[rawFlat[j].rawLevel]!;
        if (nextLevel <= curLevel) {
          endPage = (rawFlat[j].startPage - 1).clamp(cur.startPage, totalPages);
          break;
        }
      }
      result.add(
        TocNode(
          id: cur.id,
          bookId: bookId,
          parentId: cur.parentId,
          title: cur.title,
          level: curLevel,
          startPage: cur.startPage,
          endPage: endPage,
          sortOrder: i,
          isSubstantive: cur.isSubstantive,
        ),
      );
    }
    return result;
  }

  // ===========================================================================
  // 阶段 2：印刷目录页（Printed TOC Pages）高精度解析
  // ===========================================================================

  static TocParseResult? _fromPrintedToc({
    required String bookId,
    required List<String> pageTexts,
    required List<PageCleanDecision> cleanDecisions,
    required List<int> tocPages,
    required int firstSubstantivePage,
    required Map<int, double> headerFooterOffsetVotes,
  }) {
    if (tocPages.isEmpty) return null;
    final totalPages = pageTexts.length;
    final tocPageSet = tocPages.toSet();

    // 1. 逐页提取逻辑阅读顺序的行流（自动支持单栏与同行双栏拆栏）
    final orderedLines = <String>[];
    for (final pageNo in tocPages) {
      if (pageNo < 1 || pageNo > totalPages) continue;
      final rawLines = _splitLines(pageTexts[pageNo - 1]);
      final filtered = <String>[];
      for (var idx = 0; idx < rawLines.length; idx++) {
        final line = rawLines[idx];
        // 跳过目录页的页眉/页脚（如 `目 录`、`目 录 2`、`12 | ■`、`Contents`、纯页码行）
        if (FrontMatterCleaner.isTocHeaderLine(line)) continue;
        if ((filtered.isEmpty || idx == rawLines.length - 1) &&
            _purePageNumberRe.hasMatch(line)) {
          continue;
        }
        filtered.add(line);
      }
      orderedLines.addAll(_linearizeTocPageColumns(filtered));
    }

    if (orderedLines.isEmpty) return null;

    // 2. 状态机解析条目（支持点线/OCR杂质引导符、纯空格页码、折行标题、无页码篇分组）
    final parsedEntries = _parsePrintedTocLines(
      orderedLines,
      totalPages: totalPages,
    );
    if (parsedEntries.length < 2) return null;

    // 3. 若存在“简明目录 + 详细目录”回绕，选择最完整的一段
    final bestSegment = _selectBestPrintedTocSegment(parsedEntries);

    // 4. 单调性校验与异常页码修复
    final cleanedEntries = _sanitizePrintedTocEntries(
      bestSegment,
      totalPages: totalPages,
    );
    if (cleanedEntries.length < 2) return null;

    // 5. 多证据融合多数投票推断页码偏移（印刷页码 -> PDF 物理页码）
    final inferredOffset = _inferOffsetForPrintedToc(
      entries: cleanedEntries,
      pageTexts: pageTexts,
      cleanDecisions: cleanDecisions,
      tocPageSet: tocPageSet,
      firstSubstantivePage: firstSubstantivePage,
      headerFooterOffsetVotes: headerFooterOffsetVotes,
    );

    // 6. 将印刷页码映射到物理页码，并规范化层级、父子关系与起止页
    final nodes = _buildNodesFromPrintedToc(
      bookId: bookId,
      entries: cleanedEntries,
      pageOffset: inferredOffset,
      totalPages: totalPages,
      firstSubstantivePage: firstSubstantivePage,
    );
    if (nodes.isEmpty) return null;

    return TocParseResult(
      nodes: nodes,
      inferredPageOffset: inferredOffset,
      source: TocSource.printedToc,
    );
  }

  /// 对单页目录进行双栏检测与阅读顺序线性化：
  /// 若检测到多行包含左右双栏条目，先输出左栏全部，再输出右栏全部。
  static List<String> _linearizeTocPageColumns(List<String> lines) {
    final splits = <({String left, String? right})>[];
    var twoColCount = 0;

    for (final line in lines) {
      final split = _splitTwoColumnLine(line);
      if (split != null) {
        twoColCount++;
        splits.add((left: split.left, right: split.right));
      } else {
        splits.add((left: line, right: null));
      }
    }

    final isTwoColumnPage =
        twoColCount >= 2 || (twoColCount == 1 && lines.length <= 4);
    if (!isTwoColumnPage) return lines;

    final leftCol = <String>[];
    final rightCol = <String>[];
    for (final item in splits) {
      if (item.left.isNotEmpty) leftCol.add(item.left);
      if (item.right != null && item.right!.isNotEmpty) {
        rightCol.add(item.right!);
      }
    }
    return [...leftCol, ...rightCol];
  }

  static ({String left, String right})? _splitTwoColumnLine(String line) {
    final m1 = _twoColWithLeaderRe.firstMatch(line);
    if (m1 != null) {
      final left = m1.namedGroup('left')!.trim();
      final right = m1.namedGroup('right')!.trim();
      if (left.length >= 4 && right.length >= 4) {
        return (left: left, right: right);
      }
    }
    final m2 = _twoColSpacedRe.firstMatch(line);
    if (m2 != null) {
      final left = m2.namedGroup('left')!.trim();
      final right = m2.namedGroup('right')!.trim();
      if (left.length >= 4 && right.length >= 4) {
        return (left: left, right: right);
      }
    }
    return null;
  }

  /// 状态机解析印刷目录行列表。
  static List<_PrintedTocEntry> _parsePrintedTocLines(
    List<String> lines, {
    required int totalPages,
  }) {
    final entries = <_PrintedTocEntry>[];
    final pendingParts = <String>[];
    final deferredGroupTitles = <({String title, int tier})>[];
    final maxPlausiblePrintedPage = totalPages + 40;

    void flushDeferredGroupsWithPage(int page) {
      for (final grp in deferredGroupTitles) {
        entries.add(
          _PrintedTocEntry(
            title: grp.title,
            printedPage: page,
            tier: grp.tier,
          ),
        );
      }
      deferredGroupTitles.clear();
    }

    String joinPending(String? tail) {
      final parts = <String>[
        ...pendingParts,
        if (tail != null && tail.trim().isNotEmpty) tail.trim(),
      ];
      if (parts.isEmpty) return '';
      final buf = StringBuffer(parts.first);
      for (var i = 1; i < parts.length; i++) {
        final prev = buf.toString();
        final cur = parts[i];
        final prevEndsCjk = RegExp(r'[\u4e00-\u9fff）\)]$').hasMatch(prev);
        final curStartsCjk = RegExp(r'^[\u4e00-\u9fff（\(]').hasMatch(cur);
        if (!prevEndsCjk || !curStartsCjk) {
          buf.write(' ');
        }
        buf.write(cur);
      }
      return buf.toString();
    }

    void emitEntry(String rawTitle, String pageToken) {
      final cleaned = _cleanTitle(rawTitle, stripTrailingPage: true);
      if (cleaned.isEmpty) return;

      // 罗马数字页码属于前置废页（如 前言 ... i / 目录 ... iv），跳过不入正文目录
      final arabicPage = int.tryParse(pageToken);
      if (arabicPage == null) {
        deferredGroupTitles.clear();
        return;
      }
      if (arabicPage <= 0 || arabicPage > maxPlausiblePrintedPage) return;

      if (FrontMatterCleaner.isNonSubstantiveHeading(cleaned)) {
        deferredGroupTitles.clear();
        return;
      }

      // 过滤疑似正文长句误入
      if (cleaned.length > 68 || cleaned.contains('。')) return;

      flushDeferredGroupsWithPage(arabicPage);

      final classified = _classifyHeadingTier(cleaned);
      final tier = classified?.tier ?? 3;
      final isBackMatter = classified?.isBackMatter ?? false;

      entries.add(
        _PrintedTocEntry(
          title: cleaned,
          printedPage: arabicPage,
          tier: tier,
          isBackMatter: isBackMatter,
        ),
      );
    }

    for (final rawLine in lines) {
      final line = rawLine.trim();
      if (line.isEmpty) continue;

      // Case 1：纯引导符 + 页码行（如 `............ 48`），与 pendingParts 合并
      final leaderOnly = _leaderOnlyPageRe.firstMatch(line);
      if (leaderOnly != null) {
        if (pendingParts.isNotEmpty) {
          emitEntry(joinPending(null), leaderOnly.namedGroup('page')!);
          pendingParts.clear();
        }
        continue;
      }

      // Case 2：纯阿拉伯数字行，且当前存在待配对标题
      final pureNum = RegExp(r'^(\d{1,4})$').firstMatch(line);
      if (pureNum != null) {
        final numVal = int.parse(pureNum.group(1)!);
        if (pendingParts.isNotEmpty &&
            numVal >= 1 &&
            numVal <= maxPlausiblePrintedPage) {
          emitEntry(joinPending(null), pureNum.group(1)!);
          pendingParts.clear();
        }
        continue;
      }

      // Case 3：带引导符+页码的完整目录行（兼容 OCR 杂质 `...；... 149`）
      final leaderMatch = _leaderAndPageRe.firstMatch(line);
      if (leaderMatch != null) {
        final lineTitle = leaderMatch.namedGroup('title')!.trim();
        final pageToken = leaderMatch.namedGroup('page')!;
        final lineStartsNewHeading = _classifyHeadingTier(
          _cleanTitle(lineTitle),
        ) != null;

        if (pendingParts.isNotEmpty && lineStartsNewHeading) {
          // 之前缓冲的若是无页码顶层分组（如 `第一篇 总论`），作为父级保留
          final pendingTitle = _cleanTitle(joinPending(null));
          final pendingClass = _classifyHeadingTier(pendingTitle);
          if (pendingClass != null &&
              pendingClass.tier <= 2 &&
              !FrontMatterCleaner.isNonSubstantiveHeading(pendingTitle)) {
            deferredGroupTitles.add((
              title: pendingTitle,
              tier: pendingClass.tier,
            ));
          }
          pendingParts.clear();
          emitEntry(lineTitle, pageToken);
        } else {
          final merged = joinPending(lineTitle);
          pendingParts.clear();
          emitEntry(merged, pageToken);
        }
        continue;
      }

      // Case 4：无引导符、空格/Tab 对齐页码的完整目录行
      final spacedMatch = !line.contains('。') && !line.contains('；')
          ? _spacedTocEntryRe.firstMatch(line)
          : null;
      if (spacedMatch != null) {
        final lineTitle = spacedMatch.namedGroup('title')!.trim();
        final pageToken = spacedMatch.namedGroup('page')!;
        final pageVal = int.tryParse(pageToken);
        final looksValidSpaced =
            pageVal != null &&
            pageVal >= 1 &&
            pageVal <= maxPlausiblePrintedPage &&
            !_safeTrailingNumContextRe.hasMatch(lineTitle) &&
            !_purePageNumberRe.hasMatch(lineTitle);
        if (looksValidSpaced) {
          final lineStartsNewHeading =
              _classifyHeadingTier(_cleanTitle(lineTitle)) != null;
          if (pendingParts.isNotEmpty && lineStartsNewHeading) {
            final pendingTitle = _cleanTitle(joinPending(null));
            final pendingClass = _classifyHeadingTier(pendingTitle);
            if (pendingClass != null &&
                pendingClass.tier <= 2 &&
                !FrontMatterCleaner.isNonSubstantiveHeading(pendingTitle)) {
              deferredGroupTitles.add((
                title: pendingTitle,
                tier: pendingClass.tier,
              ));
            }
            pendingParts.clear();
            emitEntry(lineTitle, pageToken);
          } else {
            final merged = joinPending(lineTitle);
            pendingParts.clear();
            emitEntry(merged, pageToken);
          }
          continue;
        }
      }

      // Case 5：当前行无页码（可能是长标题前半段，或无页码的 `第一篇` 分组行）
      if (line.length > 64 || line.contains('。')) {
        pendingParts.clear();
        continue;
      }
      final cleanedCandidate = _cleanTitle(line);
      final candidateClass = _classifyHeadingTier(cleanedCandidate);

      if (pendingParts.isNotEmpty) {
        if (candidateClass != null && candidateClass.tier <= 3) {
          // 遇到新的结构化标题开头，将旧缓冲如果是高层篇/章暂存为无页码分组
          final oldTitle = _cleanTitle(joinPending(null));
          final oldClass = _classifyHeadingTier(oldTitle);
          if (oldClass != null &&
              oldClass.tier <= 2 &&
              !FrontMatterCleaner.isNonSubstantiveHeading(oldTitle)) {
            deferredGroupTitles.add((title: oldTitle, tier: oldClass.tier));
          }
          pendingParts
            ..clear()
            ..add(line);
        } else if (pendingParts.length < 3 &&
            joinPending(line).length <= 72) {
          pendingParts.add(line);
        } else {
          pendingParts
            ..clear()
            ..add(line);
        }
      } else {
        if (!FrontMatterCleaner.isNonSubstantiveHeading(cleanedCandidate)) {
          pendingParts.add(line);
        }
      }
    }

    // 校正未带编号条目的默认层级：若全书所有条目都没有显式编号，统一为 tier 2
    final hasAnyExplicitStructural = entries.any(
      (e) => _classifyHeadingTier(e.title) != null,
    );
    if (!hasAnyExplicitStructural) {
      return [
        for (final e in entries) e.copyWith(tier: 2),
      ];
    }

    return entries;
  }

  /// 处理“简明目录 + 详细目录”连续出现造成的页码大回绕：拆段并选取最完整的一段。
  static List<_PrintedTocEntry> _selectBestPrintedTocSegment(
    List<_PrintedTocEntry> entries,
  ) {
    if (entries.length < 6) return entries;

    final segments = <List<_PrintedTocEntry>>[];
    var current = <_PrintedTocEntry>[entries.first];
    var peakPage = entries.first.printedPage;

    for (var i = 1; i < entries.length; i++) {
      final cur = entries[i];
      // 若前段页码已推进到较后位置，且当前突然回落到开篇（<= 5）并呈现从头再来的结构
      final isMajorReset =
          peakPage >= 25 &&
          cur.printedPage <= 5 &&
          current.length >= 3 &&
          (i + 2 < entries.length &&
              entries[i + 1].printedPage >= cur.printedPage &&
              entries[i + 1].printedPage < peakPage);
      if (isMajorReset) {
        segments.add(current);
        current = [cur];
        peakPage = cur.printedPage;
      } else {
        current.add(cur);
        if (cur.printedPage > peakPage) peakPage = cur.printedPage;
      }
    }
    segments.add(current);

    if (segments.length == 1) return entries;

    // 选择条目最丰富、层级更多样的段（详细目录总是远优于简明目录）
    segments.sort((a, b) {
      final scoreA = a.length * 10 + a.map((e) => e.tier).toSet().length * 5;
      final scoreB = b.length * 10 + b.map((e) => e.tier).toSet().length * 5;
      return scoreB.compareTo(scoreA);
    });
    return segments.first;
  }

  /// 对印刷目录条目的页码做单调性清理与去重，剔除 OCR 错读单点噪点。
  static List<_PrintedTocEntry> _sanitizePrintedTocEntries(
    List<_PrintedTocEntry> entries, {
    required int totalPages,
  }) {
    final out = <_PrintedTocEntry>[];
    final seen = <String>{};

    for (var i = 0; i < entries.length; i++) {
      var cur = entries[i];
      if (cur.title.isEmpty || cur.printedPage <= 0) continue;

      final key = '${cur.printedPage}|${_normalizeCompareKey(cur.title)}';
      if (!seen.add(key)) continue;

      if (out.isNotEmpty) {
        final prevPage = out.last.printedPage;
        if (cur.printedPage < prevPage) {
          final nextPage = i + 1 < entries.length
              ? entries[i + 1].printedPage
              : totalPages;
          // 常见 OCR 漏数字（如 149 读成 14）或局部微倒退：
          if (prevPage - cur.printedPage <= 2) {
            cur = cur.copyWith(printedPage: prevPage);
          } else if (nextPage >= prevPage) {
            // 前后连续递增而当前单点大幅倒退：若标题本身合法则夹紧到前页，避免破坏树结构
            final clamped = prevPage;
            cur = cur.copyWith(printedPage: clamped);
          } else {
            // 明显错乱行直接跳过
            continue;
          }
        }
      }

      out.add(cur);
    }

    return out;
  }

  /// 多证据多数投票推断印刷目录页码偏移（`physicalPage = printedPage + offset`）。
  static int _inferOffsetForPrintedToc({
    required List<_PrintedTocEntry> entries,
    required List<String> pageTexts,
    required List<PageCleanDecision> cleanDecisions,
    required Set<int> tocPageSet,
    required int firstSubstantivePage,
    required Map<int, double> headerFooterOffsetVotes,
  }) {
    final totalPages = pageTexts.length;
    final votes = <int, double>{};

    // 融入证据源 B（正文页眉/页脚印刷页码投票，每页权重 1.0）
    headerFooterOffsetVotes.forEach((off, score) {
      votes[off] = (votes[off] ?? 0) + score;
    });

    // 准备正文页的归一化文本缓存，跳过目录页和非正文页
    final substantivePages = <int>[];
    final normPageText = <int, String>{};
    final normBodyLines = <int, List<String>>{};
    for (var i = 0; i < totalPages; i++) {
      final pageNo = i + 1;
      if (!cleanDecisions[i].isSubstantive || tocPageSet.contains(pageNo)) {
        continue;
      }
      substantivePages.add(pageNo);
      final lines = _splitLines(pageTexts[i]);
      normBodyLines[pageNo] = [
        for (final l in lines) _normalizeCompareKey(l),
      ];
      normPageText[pageNo] = _normalizeCompareKey(pageTexts[i]);
    }

    // 证据源 A：均匀采样最多 36 个目录条目，在正文页中查找标题锚点投票
    final sampleEntries = _sampleEvenly(entries, 36);
    var anchorHits = 0;
    final minOff = -5;
    final maxOff = (totalPages - 1).clamp(0, 80);

    for (final entry in sampleEntries) {
      final fullKey = _normalizeCompareKey(entry.title);
      final coreKey = _stripHeadingPrefixKey(entry.title);
      if (fullKey.length < 3 && coreKey.length < 3) continue;

      final matchedOffsets = <({int offset, double weight})>[];
      for (final pageNo in substantivePages) {
        final candOffset = pageNo - entry.printedPage;
        if (candOffset < minOff || candOffset > maxOff) continue;

        final pageLines = normBodyLines[pageNo]!;
        var hitLine = false;
        var hitHeaderOnly = false;
        for (var li = 0; li < pageLines.length; li++) {
          final lk = pageLines[li];
          if (lk.isEmpty) continue;
          final matched =
              (fullKey.length >= 4 && lk.contains(fullKey)) ||
              (coreKey.length >= 4 && lk.contains(coreKey) && lk.length <= coreKey.length + 14);
          if (matched) {
            if (li < 2) {
              hitHeaderOnly = true;
            } else {
              hitLine = true;
              break;
            }
          }
        }

        if (hitLine) {
          matchedOffsets.add((offset: candOffset, weight: 4.0));
        } else if (hitHeaderOnly) {
          matchedOffsets.add((offset: candOffset, weight: 1.5));
        } else if (fullKey.length >= 6 &&
            normPageText[pageNo]!.contains(fullKey)) {
          matchedOffsets.add((offset: candOffset, weight: 2.0));
        }
      }

      // 避免高频通用词（如“概述”）在几十页乱投票：仅当候选命中数较少（<= 6 页）时采纳
      if (matchedOffsets.isNotEmpty && matchedOffsets.length <= 6) {
        anchorHits++;
        final perHitDecay = matchedOffsets.length == 1 ? 1.0 : 0.6;
        for (final hit in matchedOffsets) {
          votes[hit.offset] =
              (votes[hit.offset] ?? 0) + hit.weight * perHitDecay;
        }
      }
    }

    // 根据覆盖合法性校验候选偏移：淘汰会导致大量目录条目越界（<1 或 >totalPages）的候选
    final fallbackOffset = _computeFallbackPrintedOffset(
      entries: entries,
      firstSubstantivePage: firstSubstantivePage,
      totalPages: totalPages,
    );

    if (votes.isEmpty) return fallbackOffset;

    int? bestOffset;
    var bestScore = -1.0;

    for (final kv in votes.entries) {
      final off = kv.key;
      final rawScore = kv.value;
      var inBounds = 0;
      for (final e in entries) {
        final phys = e.printedPage + off;
        if (phys >= 1 && phys <= totalPages) inBounds++;
      }
      final coverage = inBounds / entries.length;
      if (coverage < 0.75) continue;

      // 优先选择票数最高且与首正文页锚点更贴合的候选
      final anchorBonus = off == fallbackOffset ? 0.5 : 0.0;
      final nonNegativeBonus = off >= 0 ? 0.25 : 0.0;
      final totalScore = rawScore * coverage + anchorBonus + nonNegativeBonus;
      if (totalScore > bestScore) {
        bestScore = totalScore;
        bestOffset = off;
      }
    }

    if (bestOffset != null && (anchorHits >= 1 || bestScore >= 2.0)) {
      return bestOffset;
    }
    return fallbackOffset;
  }

  static int _computeFallbackPrintedOffset({
    required List<_PrintedTocEntry> entries,
    required int firstSubstantivePage,
    required int totalPages,
  }) {
    final firstPrinted = entries.first.printedPage;
    // 若目录首条为印刷第 1 页且首个正文页为物理第 P 页，则偏移为 P - 1
    final raw = firstSubstantivePage - firstPrinted;
    return raw.clamp(0, (totalPages - 1).clamp(0, totalPages));
  }

  static List<TocNode> _buildNodesFromPrintedToc({
    required String bookId,
    required List<_PrintedTocEntry> entries,
    required int pageOffset,
    required int totalPages,
    required int firstSubstantivePage,
  }) {
    // 收集正文结构层级并压缩到连续 1..N（附录/参考文献/索引固定为 level 1）
    final bodyTiers = entries
        .where((e) => !e.isBackMatter)
        .map((e) => e.tier)
        .toSet()
        .toList()
      ..sort();
    final tierToLevel = {
      for (var i = 0; i < bodyTiers.length; i++) bodyTiers[i]: i + 1,
    };

    final stack = <({String id, int level})>[];
    final flat = <({
      String id,
      String parentId,
      String title,
      int level,
      int startPage,
    })>[];

    var prevPhysPage = 1;
    for (var i = 0; i < entries.length; i++) {
      final entry = entries[i];
      final level = entry.isBackMatter ? 1 : (tierToLevel[entry.tier] ?? 1);
      var physPage = (entry.printedPage + pageOffset).clamp(1, totalPages);
      if (i == 0 && physPage < firstSubstantivePage && pageOffset > 0) {
        physPage = physPage.clamp(1, totalPages);
      }
      if (physPage < prevPhysPage) {
        physPage = prevPhysPage;
      }
      prevPhysPage = physPage;

      while (stack.isNotEmpty && stack.last.level >= level) {
        stack.removeLast();
      }
      final parentId = stack.isEmpty ? '' : stack.last.id;
      final id = '${bookId}_ch_${i + 1}';
      stack.add((id: id, level: level));
      flat.add((
        id: id,
        parentId: parentId,
        title: entry.title,
        level: level,
        startPage: physPage,
      ));
    }

    final nodes = <TocNode>[];
    for (var i = 0; i < flat.length; i++) {
      final cur = flat[i];
      var endPage = totalPages;
      for (var j = i + 1; j < flat.length; j++) {
        if (flat[j].level <= cur.level) {
          endPage = (flat[j].startPage - 1).clamp(cur.startPage, totalPages);
          break;
        }
      }
      nodes.add(
        TocNode(
          id: cur.id,
          bookId: bookId,
          parentId: cur.parentId,
          title: cur.title,
          level: cur.level,
          startPage: cur.startPage,
          endPage: endPage,
          sortOrder: i,
          isSubstantive: true,
        ),
      );
    }
    return nodes;
  }

  // ===========================================================================
  // 阶段 3：正文启发式标题扫描（强力页眉/页脚过滤 + 交叉引用防御）
  // ===========================================================================

  static List<TocNode> _fromBodyHeadings({
    required String bookId,
    required List<String> pageTexts,
    required List<PageCleanDecision> cleanDecisions,
    required Set<int> tocPageSet,
  }) {
    final totalPages = pageTexts.length;

    // 1. 构建全书页眉/页脚画像（识别跨页重复顶部/底部标题行）
    final headerProfile = _profileRunningHeadersAndFooters(
      pageTexts: pageTexts,
      cleanDecisions: cleanDecisions,
      tocPageSet: tocPageSet,
    );

    final rawHits = <({String title, int tier, int page, bool isBackMatter})>[];
    final seenRunningKeyAsHeading = <String>{};

    for (var i = 0; i < totalPages; i++) {
      final pageNo = i + 1;
      if (!cleanDecisions[i].isSubstantive || tocPageSet.contains(pageNo)) {
        continue;
      }

      final lines = _splitLines(pageTexts[i]);
      if (lines.isEmpty) continue;

      // 二次防线：若正文区混入漏网的局部目录页（含大量引导点线行），直接跳过整页
      if (FrontMatterCleaner.isLikelyTocPage(lines)) continue;

      final scanLimit = lines.length.clamp(0, 40);
      final seenOnThisPage = <String>{};

      for (var li = 0; li < scanLimit; li++) {
        final rawLine = lines[li];
        final isTopZone = li < 3;
        final isBottomZone = lines.length > 3 && li >= lines.length - 2;

        // 防线 A：过滤纯页码行与页眉/页脚行
        if (_purePageNumberRe.hasMatch(rawLine)) continue;
        if (_isRunningHeaderOrFooterLine(
          line: rawLine,
          isTopZone: isTopZone,
          isBottomZone: isBottomZone,
          pageNo: pageNo,
          totalPages: totalPages,
          profile: headerProfile,
          seenRunningKeyAsHeading: seenRunningKeyAsHeading,
        )) {
          continue;
        }

        // 防线 B：过滤任何残留的目录点线行（如 `第四节心律失常........；........ 149`）
        if (_containsDotLeaderRe.hasMatch(rawLine) ||
            _leaderAndPageRe.hasMatch(rawLine)) {
          continue;
        }

        // 防线 C：过滤非页眉区但也误附带尾部页码的脏页眉行（如 `第一章绪 论 3`）
        if (_hasSuspiciousTrailingPageNumber(rawLine, totalPages)) {
          continue;
        }

        // 防线 D：处理大标题跨行（例如一行仅有 `第一章`，下一行是 `绪论`）
        var candidateLine = rawLine;
        var consumedNext = false;
        if (_bareHeadingPrefixRe.hasMatch(rawLine) && li + 1 < lines.length) {
          final nextLine = lines[li + 1];
          if (nextLine.length >= 2 &&
              nextLine.length <= 34 &&
              !_purePageNumberRe.hasMatch(nextLine) &&
              !_containsDotLeaderRe.hasMatch(nextLine) &&
              !_hasTerminalSentencePunctuation(nextLine) &&
              _classifyHeadingTier(_cleanTitle(nextLine)) == null &&
              !_hasSuspiciousTrailingPageNumber(nextLine, totalPages)) {
            candidateLine = '$rawLine $nextLine';
            consumedNext = true;
          }
        }

        if (candidateLine.length > 48) continue;

        // 防线 E：过滤正文交叉引用与叙述句
        if (_hasTerminalSentencePunctuation(candidateLine)) continue;
        if (_bodyCrossRefRe.hasMatch(candidateLine)) continue;
        if (candidateLine.contains('。') ||
            candidateLine.contains('；') ||
            RegExp(r'[，,]').allMatches(candidateLine).length >= 2) {
          continue;
        }

        final cleaned = _cleanTitle(candidateLine);
        if (cleaned.length < 2 || cleaned.length > 46) continue;
        if (FrontMatterCleaner.isNonSubstantiveHeading(cleaned)) continue;

        final classified = _classifyHeadingTier(cleaned);
        if (classified == null) continue;

        // 归一化去重：同页重复、相邻页重复同标题（漏网页眉）全部剔除
        final normKey = _normalizeCompareKey(cleaned);
        if (!seenOnThisPage.add(normKey)) continue;

        final isRecentDuplicate = rawHits.reversed.take(4).any((prev) {
          final prevKey = _normalizeCompareKey(prev.title);
          return prevKey == normKey && prev.tier == classified.tier;
        });
        if (isRecentDuplicate) continue;

        // 记录该页首大标题的归一化键，后续页面顶部再出现相同键必判为页眉
        final runKey = _normalizeRunningHeaderKey(rawLine);
        if (runKey.isNotEmpty) {
          seenRunningKeyAsHeading.add(runKey);
        }

        rawHits.add((
          title: cleaned,
          tier: classified.tier,
          page: pageNo,
          isBackMatter: classified.isBackMatter,
        ));

        if (consumedNext) li++;
      }
    }

    if (rawHits.isEmpty) return const [];

    // 防线 F：当教材已识别出足够的高级章节（篇/章/节/X.Y）时，剔除每病重复出现的 `一、` 四级小标题，防止章节爆炸
    final structuralCount = rawHits.where((h) => h.tier <= 3).length;
    final filteredHits = structuralCount >= 2
        ? rawHits.where((h) => h.tier <= 3).toList(growable: false)
        : rawHits;

    if (filteredHits.isEmpty) return const [];

    // 压缩层级到 1..N（附录/参考文献/索引固定为 level 1）
    final bodyTiers = filteredHits
        .where((h) => !h.isBackMatter)
        .map((h) => h.tier)
        .toSet()
        .toList()
      ..sort();
    final tierToLevel = {
      for (var i = 0; i < bodyTiers.length; i++) bodyTiers[i]: i + 1,
    };

    final stack = <({String id, int level})>[];
    final flat = <({
      String id,
      String parentId,
      String title,
      int level,
      int startPage,
    })>[];

    for (var i = 0; i < filteredHits.length; i++) {
      final hit = filteredHits[i];
      final level = hit.isBackMatter ? 1 : (tierToLevel[hit.tier] ?? 1);
      while (stack.isNotEmpty && stack.last.level >= level) {
        stack.removeLast();
      }
      final parentId = stack.isEmpty ? '' : stack.last.id;
      final id = '${bookId}_ch_${i + 1}';
      stack.add((id: id, level: level));
      flat.add((
        id: id,
        parentId: parentId,
        title: hit.title,
        level: level,
        startPage: hit.page,
      ));
    }

    final result = <TocNode>[];
    for (var i = 0; i < flat.length; i++) {
      final cur = flat[i];
      var endPage = totalPages;
      for (var j = i + 1; j < flat.length; j++) {
        if (flat[j].level <= cur.level) {
          endPage = (flat[j].startPage - 1).clamp(cur.startPage, totalPages);
          break;
        }
      }
      result.add(
        TocNode(
          id: cur.id,
          bookId: bookId,
          parentId: cur.parentId,
          title: cur.title,
          level: cur.level,
          startPage: cur.startPage,
          endPage: endPage,
          sortOrder: i,
          isSubstantive: true,
        ),
      );
    }
    return result;
  }

  /// 扫描全书正文页的顶部前 3 行和底部后 2 行，建立页眉/页脚重复频次画像。
  static _RunningHeaderProfile _profileRunningHeadersAndFooters({
    required List<String> pageTexts,
    required List<PageCleanDecision> cleanDecisions,
    required Set<int> tocPageSet,
  }) {
    final keyPageCounts = <String, int>{};
    final keyFirstPage = <String, int>{};

    for (var i = 0; i < pageTexts.length; i++) {
      final pageNo = i + 1;
      if (!cleanDecisions[i].isSubstantive || tocPageSet.contains(pageNo)) {
        continue;
      }
      final lines = _splitLines(pageTexts[i]);
      if (lines.isEmpty) continue;

      final pageKeys = <String>{};
      final topEnd = lines.length < 3 ? lines.length : 3;
      for (var li = 0; li < topEnd; li++) {
        final key = _normalizeRunningHeaderKey(lines[li]);
        if (key.length >= 2 && key.length <= 40) pageKeys.add(key);
      }
      if (lines.length > 3) {
        final botStart = (lines.length - 2).clamp(topEnd, lines.length);
        for (var li = botStart; li < lines.length; li++) {
          final key = _normalizeRunningHeaderKey(lines[li]);
          if (key.length >= 2 && key.length <= 40) pageKeys.add(key);
        }
      }

      for (final k in pageKeys) {
        keyPageCounts[k] = (keyPageCounts[k] ?? 0) + 1;
        keyFirstPage.putIfAbsent(k, () => pageNo);
      }
    }

    return _RunningHeaderProfile(
      keyPageCounts: keyPageCounts,
      keyFirstPage: keyFirstPage,
    );
  }

  /// 判断单行是否为页眉或页脚行。
  static bool _isRunningHeaderOrFooterLine({
    required String line,
    required bool isTopZone,
    required bool isBottomZone,
    required int pageNo,
    required int totalPages,
    required _RunningHeaderProfile profile,
    required Set<String> seenRunningKeyAsHeading,
  }) {
    if (!isTopZone && !isBottomZone) return false;

    // 1. 顶部/底部带行首页码（如 `| 4 | 第一章 绪 论`、`4 第一章 绪论`）
    final leadMatch = _leadingPageHeaderRe.firstMatch(line);
    if (leadMatch != null) {
      final numVal = int.tryParse(leadMatch.namedGroup('num')!);
      if (numVal != null && numVal >= 1 && numVal <= totalPages + 30) {
        return true;
      }
    }

    // 2. 顶部/底部带行尾页码（如 `第一章绪 论 3`、`第一章 绪 论 5`、`绪论 7`）
    if (_hasSuspiciousTrailingPageNumber(line, totalPages)) {
      return true;
    }

    // 3. 顶部/底部含明显页眉竖线装饰（如 `| 第一章 绪论 |`）
    if (RegExp(r'^[\|｜]|[\|｜]$').hasMatch(line.trim())) {
      return true;
    }

    // 4. 跨页重复检测：同一个归一化键在 >= 2 个正文页顶部/底部出现
    final runKey = _normalizeRunningHeaderKey(line);
    if (runKey.isEmpty) return false;
    final freq = profile.keyPageCounts[runKey] ?? 0;
    if (freq >= 2) {
      // 若已经在之前页面作为大标题收录过，或不是首次出现，则必为重复页眉
      if (seenRunningKeyAsHeading.contains(runKey)) return true;
      if (isBottomZone) return true;
      final firstPage = profile.keyFirstPage[runKey];
      if (firstPage != null && pageNo > firstPage) return true;
      // 如果全书出现次数极多（如每页顶部的书名页眉），且不是合法章节编号，直接过滤
      if (freq >= 3 && _classifyHeadingTier(_cleanTitle(line)) == null) {
        return true;
      }
    }

    return false;
  }

  /// 检测是否带有疑似页眉尾部页码（如 `第一章绪 论 3`、`第二章 呼吸系统 29`），
  /// 同时保护 `维生素B 12`、`2型糖尿病` 等合法标题。
  static bool _hasSuspiciousTrailingPageNumber(String line, int totalPages) {
    final m = _trailingPageHeaderRe.firstMatch(line.trim());
    if (m == null) return false;
    final head = m.namedGroup('head')!.trim();
    final numVal = int.tryParse(m.namedGroup('num')!);
    if (numVal == null || numVal <= 0 || numVal > totalPages + 30) {
      return false;
    }
    if (_safeTrailingNumContextRe.hasMatch(head)) return false;

    // 标题以章节编号开头，或末尾前是汉字/竖线/括号并隔空格紧跟页码，高度符合奇数页页眉特征
    final looksLikeHeadingWithPage =
        _classifyHeadingTier(_cleanTitle(head)) != null ||
        RegExp(r'[\u4e00-\u9fff\|｜]$').hasMatch(head);
    return looksLikeHeadingWithPage;
  }

  // ===========================================================================
  // 证据源 B：全书页眉/页脚印刷页码 -> 物理页码差值多数投票
  // ===========================================================================

  /// 扫描正文页顶部/底部区域，提取印刷页码并与物理页码做差投票。
  static Map<int, double> _collectHeaderFooterOffsetVotes({
    required List<String> pageTexts,
    required List<PageCleanDecision> cleanDecisions,
    required Set<int> tocPageSet,
  }) {
    final totalPages = pageTexts.length;
    final substantiveIdx = <int>[];
    for (var i = 0; i < totalPages; i++) {
      if (cleanDecisions[i].isSubstantive && !tocPageSet.contains(i + 1)) {
        substantiveIdx.add(i);
      }
    }
    if (substantiveIdx.isEmpty) return const {};

    // 对超长书均匀采样最多 120 页（保证大书毫秒级速度同时样本高度充分）
    final sampled = _sampleEvenly(substantiveIdx, 120);
    final votes = <int, double>{};
    int? prevPage;
    int? prevOffset;

    for (final idx in sampled) {
      final physicalPage = idx + 1;
      final printedPage = _extractPrintedPageNumberFromEdge(
        pageTexts[idx],
        totalPages: totalPages,
      );
      if (printedPage == null) continue;

      final candOffset = physicalPage - printedPage;
      if (candOffset < -10 || candOffset >= totalPages) continue;

      var weight = 1.0;
      // 相邻页偏移量严格一致时给予连贯性奖励（强力压制偶发孤立数字）
      if (prevPage != null &&
          physicalPage - prevPage <= 2 &&
          prevOffset == candOffset) {
        weight += 0.6;
      }
      votes[candOffset] = (votes[candOffset] ?? 0) + weight;
      prevPage = physicalPage;
      prevOffset = candOffset;
    }

    return votes;
  }

  /// 从单页顶部前 2 行或底部后 2 行提取疑似印刷页码。
  static int? _extractPrintedPageNumberFromEdge(
    String pageText, {
    required int totalPages,
  }) {
    final lines = _splitLines(pageText);
    if (lines.isEmpty) return null;

    final edgeLines = <String>[
      ...lines.take(2),
      if (lines.length > 2) ...lines.reversed.take(2),
    ];

    for (final line in edgeLines) {
      // 1. 纯页码行（`4`、`- 4 -`、`第 4 页`、`Page 4`）
      final pure = _purePageNumberRe.firstMatch(line);
      if (pure != null) {
        final raw =
            pure.namedGroup('num') ??
            pure.namedGroup('zhNum') ??
            pure.namedGroup('enNum');
        final val = raw == null ? null : int.tryParse(raw);
        if (val != null && val >= 1 && val <= totalPages + 20) return val;
      }

      // 2. 偶数页页眉：`| 4 | 第一章 绪 论` 或 `4 第一章 绪 论`
      final lead = _leadingPageHeaderRe.firstMatch(line);
      if (lead != null) {
        final val = int.tryParse(lead.namedGroup('num')!);
        final rest = lead.namedGroup('rest')!.trim();
        // 避免误把 `1. 临床表现`、`3. 护理诊断` 当成页码！
        final looksLikeNumberedBodyItem = RegExp(
          r'^\d+\s*[\.、\)）]',
        ).hasMatch(line.trim());
        if (!looksLikeNumberedBodyItem &&
            val != null &&
            val >= 1 &&
            val <= totalPages + 20 &&
            rest.length <= 36 &&
            !rest.contains('。')) {
          return val;
        }
      }

      // 3. 奇数页页眉：`第一章绪 论 3`、`第一章 绪 论 5`
      if (_hasSuspiciousTrailingPageNumber(line, totalPages)) {
        final trail = _trailingPageHeaderRe.firstMatch(line.trim());
        final val = trail == null
            ? null
            : int.tryParse(trail.namedGroup('num')!);
        if (val != null && val >= 1 && val <= totalPages + 20) return val;
      }
    }
    return null;
  }

  /// 针对已知物理页码的目录节点（Outline 或正文扫描），结合页眉/页脚投票推断页码偏移。
  static int _inferOffsetForPhysicalNodes({
    required List<TocNode> nodes,
    required int firstSubstantivePage,
    required int totalPages,
    required Map<int, double> headerFooterOffsetVotes,
  }) {
    final firstSubstantiveChapter =
        nodes.where((n) => n.isSubstantive).firstOrNull;
    final anchor = firstSubstantiveChapter?.startPage ?? firstSubstantivePage;
    final fallbackOffset = anchor > 1 ? anchor - 1 : 0;

    if (headerFooterOffsetVotes.isEmpty) return fallbackOffset;

    var totalVoteWeight = 0.0;
    int? bestOffset;
    var bestWeight = -1.0;
    for (final kv in headerFooterOffsetVotes.entries) {
      totalVoteWeight += kv.value;
      if (kv.value > bestWeight) {
        bestWeight = kv.value;
        bestOffset = kv.key;
      }
    }

    // 要求页眉/页脚投票具备明确多数共识（>= 2.5 分且占比 >= 45%），防止单点噪点带偏
    if (bestOffset != null &&
        bestWeight >= 2.5 &&
        bestWeight / totalVoteWeight >= 0.45 &&
        bestOffset < totalPages) {
      return bestOffset;
    }

    return fallbackOffset;
  }

  // ===========================================================================
  // 公共文本清洗、层级分类与辅助工具
  // ===========================================================================

  /// 清洗并规整目录标题文本：
  /// - 去除零宽字符、控制符、多余空白；
  /// - 可选剥离残留点线引导符与尾部页码；
  /// - 规整 `第X[篇编部章节]` 格式与单汉字分散对齐空格（如 `绪 论` -> `绪论`），保留正常英文空格。
  static String _cleanTitle(String raw, {bool stripTrailingPage = false}) {
    var s = raw
        .replaceAll(RegExp(r'[\r\n\t\u00a0\u3000]+'), ' ')
        .replaceAll(RegExp(r'[\u200b-\u200f\ufeff]'), '')
        .trim();
    if (s.isEmpty) return '';

    if (stripTrailingPage) {
      s = s.replaceFirst(_dirtyTrailingLeaderRe, '').trim();
    }

    // OCR 常将中文子目编号「一、」误识别为破折号/短横「—、」「–、」「-、」（如 `—、肠结核`），
    // 在剥离首部标点前先精准还原为规范中文编号「一、」
    s = s.replaceFirstMapped(
      RegExp(r'^[—–\-－]+\s*、\s*(?=[\u4e00-\u9fffA-Za-z])'),
      (_) => '一、',
    );

    // 去除首尾残余孤立引导标点与版心装饰符
    s = s
        .replaceFirst(RegExp(r'^[\.\u2026·•—–\-_:：;；、\|｜■▪□●◆◇]+'), '')
        .replaceFirst(RegExp(r'[\.\u2026·•—–\-_;；\|｜■▪□●◆◇]+$'), '')
        .replaceAll(RegExp(r'\s{2,}'), ' ')
        .trim();
    if (s.isEmpty) return '';

    // 规范化 `第 一 章  绪 论` / `第四节心律失常` -> `第一章 绪论` / `第四节 心律失常`
    final zhMatch = _zhHeadingNumPrefixRe.firstMatch(s);
    if (zhMatch != null) {
      final numPart = zhMatch.group(1)!.replaceAll(RegExp(r'\s+'), '');
      final unit = zhMatch.group(2)!;
      var rest = zhMatch.group(3)!.trim();
      rest = rest.replaceFirst(RegExp(r'^[:：\-—·\s]+'), '').trim();
      rest = _collapseSpacedCjkWords(rest);
      return rest.isEmpty ? '第$numPart$unit' : '第$numPart$unit $rest';
    }

    // 规范化 `附 录`、`参 考 文 献` 等分散对齐标题
    s = _collapseSpacedCjkWords(s);
    return s.replaceAll(RegExp(r'\s{2,}'), ' ').trim();
  }

  /// 仅收拢中文“单字分散对齐”产生的多余空格（如 `绪 论` -> `绪论`、`参 考 文 献` -> `参考文献`），
  /// 严格使用汉字边界前后瞻，绝不吞并相邻多字词的首字，也不破坏英文单词间空格。
  static String _collapseSpacedCjkWords(String input) {
    if (!input.contains(' ')) return input;
    return input.replaceAllMapped(
      RegExp(r'(?<![\u4e00-\u9fff])[\u4e00-\u9fff](?: +[\u4e00-\u9fff])+(?![\u4e00-\u9fff])'),
      (m) => m.group(0)!.replaceAll(RegExp(r' +'), ''),
    );
  }

  /// 判定标题层级（1: 篇/编/部, 2: 章/Chapter/附录/参考文献/索引, 3: 节/Section/X.Y, 4: X.Y.Z/一、）。
  static ({int tier, bool isBackMatter})? _classifyHeadingTier(String title) {
    if (title.isEmpty) return null;
    if (_backMatterTierRe.hasMatch(title)) {
      return (tier: 2, isBackMatter: true);
    }
    if (_partTierRe.hasMatch(title)) {
      return (tier: 1, isBackMatter: false);
    }
    if (_chapterTierRe.hasMatch(title)) {
      return (tier: 2, isBackMatter: false);
    }
    if (_sectionTierRe.hasMatch(title)) {
      return (tier: 3, isBackMatter: false);
    }
    if (_subSectionTierRe.hasMatch(title)) {
      return (tier: 4, isBackMatter: false);
    }
    return null;
  }

  static bool _hasTerminalSentencePunctuation(String line) {
    final t = line.trim();
    if (t.isEmpty) return false;
    return RegExp(r'[。；，、？！\.\?!;,：:]$').hasMatch(t);
  }

  static String _normalizeCompareKey(String input) {
    return input
        .toLowerCase()
        .replaceAll(RegExp(r'[\s\u3000\|｜·•—–\-_\.\u2026:：;；,，。、\(\)（）\[\]【】]'), '');
  }

  static String _stripHeadingPrefixKey(String title) {
    var rest = title;
    rest = rest.replaceFirst(
      RegExp(
        r'^(?:第\s*[一二三四五六七八九十百千万零〇两\d]+\s*[篇编部章节]|(?:chapter|part|unit|section)\s+[ivx\d\.]+|\d+(?:\.\d+){1,2})\s*',
        caseSensitive: false,
      ),
      '',
    );
    return _normalizeCompareKey(rest);
  }

  static String _normalizeRunningHeaderKey(String line) {
    var s = line.trim();
    s = s.replaceFirst(
      RegExp(r'^[\s\u3000\|｜\[\(·•\-—–]*\d{1,4}[\s\u3000\|｜\]\)\.·•\-—–]+'),
      '',
    );
    s = s.replaceFirst(
      RegExp(r'[\s\u3000\|｜\[\(\.·•\-—–]+\d{1,4}[\s\u3000\|｜\]\)\.·•\-—–]*$'),
      '',
    );
    return _normalizeCompareKey(s);
  }

  static List<String> _splitLines(String text) {
    if (text.trim().isEmpty) return const [];
    return text
        .replaceAll('\r\n', '\n')
        .replaceAll('\r', '\n')
        .split('\n')
        .map((l) => l.trim())
        .where((l) => l.isNotEmpty)
        .toList(growable: false);
  }

  static List<T> _sampleEvenly<T>(List<T> items, int maxCount) {
    if (items.length <= maxCount) return items;
    final step = items.length / maxCount;
    return [
      for (var i = 0; i < maxCount; i++) items[(i * step).floor()],
    ];
  }

  /// 为给定物理页码解析最深层级的匹配目录节点。
  static TocNode? matchChapterForPage(List<TocNode> nodes, int physicalPage) {
    TocNode? best;
    for (final node in nodes) {
      if (!node.isSubstantive) continue;
      if (physicalPage >= node.startPage && physicalPage <= node.endPage) {
        if (best == null || node.level >= best.level) {
          best = node;
        }
      }
    }
    return best;
  }
}
