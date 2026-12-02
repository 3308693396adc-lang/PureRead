import 'package:flutter/foundation.dart';

/// 页面分类类型，用于区分正文与各类非正文页（特别是印刷目录页）。
enum PageKind {
  body,
  blank,
  cover,
  copyright,
  preface,
  toc,
  backMatter,
}

@immutable
class PageCleanDecision {
  const PageCleanDecision({
    required this.physicalPage,
    required this.isSubstantive,
    this.reason = '',
    this.kind = PageKind.body,
  });

  final int physicalPage;
  final bool isSubstantive;
  final String reason;
  final PageKind kind;
}

/// 智能非正文废页与印刷目录页识别器。
/// 采用两阶段分析策略：
/// 1) 独立评估每页的空白、版权/CIP、印刷目录页、编委/序言、封面特征，
///    彻底避免“前言/编委跨页且字数>220 导致后续目录页被误判为正文”的问题；
/// 2) 当在前置区域识别出连续印刷目录页区间时，将目录页之前的页面自动归为前置非正文，
///    确保封面、扉页、版权、编委、前言、目录页绝不污染正文章节与检索索引。
abstract final class FrontMatterCleaner {
  static final _copyrightRe = RegExp(
    r'(ISBN\s*[\d\-X]{9,}|CIP\s*数据|图书在版编目|版权所有|翻印必究|出版发行|印刷厂|开本[:：\s]|印张[:：\s]|字数[:：\s]|责任编辑|策划编辑|发行部|all\s+rights\s+reserved|copyright\s*©)',
    caseSensitive: false,
  );

  /// 目录页主标题（兼容字间空格、全角空格、中英文常见叫法）
  static final _tocHeadingCoreRe = RegExp(
    r'^(?:总\s*目\s*录|简\s*明\s*目\s*录|详\s*细\s*目\s*录|目\s*录|目\s*次|contents|table\s+of\s+contents|brief\s+contents)$',
    caseSensitive: false,
  );

  /// 序言/前言/编委/编写说明等前置非正文标题
  static final _prefaceHeadingCoreRe = RegExp(
    r'^(?:前\s*言|序\s*言|序|自\s*序|再\s*版\s*前\s*言|第[一二三四五六七八九十\d]+版前\s*言|编\s*写\s*说\s*明|使\s*用\s*说\s*明|出\s*版\s*说\s*明|内\s*容\s*提\s*要|内\s*容\s*简\s*介|致\s*谢|鸣\s*谢|编\s*委\s*会|编\s*写\s*委\s*员\s*会|编\s*写\s*人\s*员|编\s*者\s*名\s*单|参\s*编\s*人\s*员|主\s*编\s*简\s*介|主\s*审\s*简\s*介|作\s*者\s*简\s*介|preface|foreword|acknowledg(?:e)?ments|editorial\s+board|contributors|list\s+of\s+contributors)$',
    caseSensitive: false,
  );

  /// 编委会名单常见机构/职称关键词
  static final _editorialEntityRe = RegExp(
    r'(?:大学|学院|医院|研究所|医学院|护理学院|主编|副主编|主审|编委|审稿|学术顾问|教授|主任护师|主任医师|副主任)',
  );

  /// 带引导符的目录条目（容忍 OCR 混入的 ；;：:，, 等标点与断续空格点，兼容双栏长行）
  static final _tocDotLeaderEntryRe = RegExp(
    r'^.{2,160}?'
    r'(?:[\.\u2026\u00b7\u2022\u2027\u2500\u2014\u2013\u2015_\-~]{3,}|(?:\.\s*){3,}|\u2026{2,})'
    r'(?:[\s\u3000;；:：,，、\u0027"`~\-\u2014\u2013_\.\u2026\u00b7\u2022\u2027。]*)'
    r'(\d{1,4}|[ivxlcdm]{1,6})\s*$',
    caseSensitive: false,
  );

  /// 纯引导符+页码（常见于目录长标题折行后的末行）
  static final _tocLeaderOnlyPageRe = RegExp(
    r'^(?:[\.\u2026\u00b7\u2022\u2027\u2500\u2014\u2013\u2015_\-~]{3,}|(?:\.\s*){3,}|\u2026{2,})'
    r'(?:[\s\u3000;；:：,，、\u0027"`~\-\u2014\u2013_\.\u2026\u00b7\u2022\u2027。]*)'
    r'\d{1,4}\s*$',
  );

  /// 无引导符但以多空格/Tab/中文+空格衔接尾部页码的目录行
  static final _tocSpacedEntryRe = RegExp(
    r'^(?:第\s*[一二三四五六七八九十百千万零〇两\d]+\s*[篇编部章节]|'
    r'(?:chapter|part|unit|section|appendix)\s+[ivx\d]+|'
    r'\d+(?:\.\d+){1,2}\s+\S|'
    r'附\s*录|参\s*考\s*文\s*献|索\s*引|中\s*英\s*文\s*名\s*词|'
    r'[\u4e00-\u9fffA-Za-z][^\n。；！？]{1,46}?)'
    r'(?:\s{2,}|\t+|(?<=[\u4e00-\u9fff\)）])\s+)'
    r'\d{1,4}\s*$',
    caseSensitive: false,
  );

  /// 目录页中常见的结构化条目前缀（含折行无页码行或篇标题）
  static final _tocStructPrefixRe = RegExp(
    r'^(?:第\s*[一二三四五六七八九十百千万零〇两\d]+\s*[篇编部章节]|'
    r'(?:chapter|part|unit|section|appendix)\s+[ivx\d]+|'
    r'\d+\.\d+(?:\.\d+)?\s+\S|'
    r'附\s*录|参\s*考\s*文\s*献|中\s*英\s*文\s*名\s*词)',
    caseSensitive: false,
  );

  /// 剥离行首/行尾的页码、竖线、版心装饰方块（■▪□●◆◇）及点线，用于判断目录/序言页眉
  static final _edgePageDecorStartRe = RegExp(
    r'^[\s\u3000\|｜\[\(·•\-—–~■▪□●◆◇]*(?:\d{1,4}|[ivxlcdm]{1,6})[\s\u3000\|｜\]\)\.·•\-—–~■▪□●◆◇]+',
    caseSensitive: false,
  );
  static final _edgePageDecorEndRe = RegExp(
    r'[\s\u3000\|｜\[\(\.·•\-—–~■▪□●◆◇]+(?:\d{1,4}|[ivxlcdm]{1,6})[\s\u3000\|｜\]\)\.·•\-—–~■▪□●◆◇]*$',
    caseSensitive: false,
  );

  /// 纯页码或装饰符号行（兼容 `12 | ■`、`■ I 685` 等教材版心页眉/页脚）
  static final _purePageNumLineRe = RegExp(
    r'^[\s\u3000\-—–·•\|｜\[\(■▪□●◆◇]*(?:(?:\d{1,4}|[ivxlcdm]{1,6}|第\s*\d{1,4}\s*页|page\s*\d{1,4})[\s\u3000\-—–·•\|｜\]\)■▪□●◆◇]*)+$',
    caseSensitive: false,
  );

  /// 正文明确章节开头（如 `第一章 绪论`、`第一篇 ...`、`Chapter 1`）
  static final _bodyChapterStartRe = RegExp(
    r'^(?:第\s*[一二三四五六七八九十百零〇\d]+\s*[篇编部章]|chapter\s+\d+|unit\s+\d+)(?:\s|$|[:：\-—])',
    caseSensitive: false,
  );

  /// 判断单行是否为“目录 / 目 录 / Contents”标题或目录页眉（兼容 `目 录 2`、`| 3 | 目 录`）。
  static bool isTocHeaderLine(String rawLine) {
    final trimmed = rawLine.trim();
    if (trimmed.isEmpty || trimmed.length > 36) return false;
    if (_tocHeadingCoreRe.hasMatch(trimmed)) return true;
    var stripped = trimmed
        .replaceFirst(_edgePageDecorStartRe, '')
        .replaceFirst(_edgePageDecorEndRe, '')
        .replaceAll(RegExp(r'[\|｜·•\-—–~()（）\[\]■▪□●◆◇]'), ' ')
        .trim();
    if (stripped.isEmpty) return false;
    return _tocHeadingCoreRe.hasMatch(stripped);
  }

  /// 判断单行是否为前言/序言/编委标题或页眉。
  static bool isPrefaceHeaderLine(String rawLine) {
    final trimmed = rawLine.trim();
    if (trimmed.isEmpty || trimmed.length > 40) return false;
    if (_prefaceHeadingCoreRe.hasMatch(trimmed)) return true;
    final stripped = trimmed
        .replaceFirst(_edgePageDecorStartRe, '')
        .replaceFirst(_edgePageDecorEndRe, '')
        .replaceAll(RegExp(r'[\|｜·•\-—–~()（）\[\]]'), ' ')
        .trim();
    if (stripped.isEmpty) return false;
    return _prefaceHeadingCoreRe.hasMatch(stripped);
  }

  /// 判断某页的文本行是否高度符合印刷目录页特征。
  /// [inTocRun] 表示上一页已确认是目录页，此时对目录尾页（可能仅剩 2-3 条）适当放宽门槛。
  static bool isLikelyTocPage(List<String> lines, {bool inTocRun = false}) {
    if (lines.isEmpty) return false;

    final hasExplicitHeader =
        lines.take(4).any(isTocHeaderLine) ||
        (lines.length >= 2 && isTocHeaderLine(lines.last));

    var dotLeaderLines = 0;
    var leaderOnlyPageLines = 0;
    var spacedEntryLines = 0;
    var structPrefixLines = 0;
    var proseLines = 0;
    var proseChars = 0;
    var totalChars = 0;
    var contentLineCount = 0;

    for (final line in lines) {
      final compact = line.replaceAll(RegExp(r'\s+'), '');
      totalChars += compact.length;
      if (_purePageNumLineRe.hasMatch(line) || isTocHeaderLine(line)) {
        continue;
      }
      contentLineCount++;

      final isDotEntry = _tocDotLeaderEntryRe.hasMatch(line);
      final isLeaderOnly = !isDotEntry && _tocLeaderOnlyPageRe.hasMatch(line);
      final isSpacedEntry =
          !isDotEntry &&
          !isLeaderOnly &&
          !line.contains('。') &&
          !line.contains('；') &&
          _tocSpacedEntryRe.hasMatch(line);
      final hasStructPrefix = _tocStructPrefixRe.hasMatch(line);

      if (isDotEntry) dotLeaderLines++;
      if (isLeaderOnly) leaderOnlyPageLines++;
      if (isSpacedEntry) spacedEntryLines++;
      if (hasStructPrefix) structPrefixLines++;

      // 判定是否为正文叙述长句（用于排除夹杂少量列表的正文页）
      if (!isDotEntry &&
          !isLeaderOnly &&
          compact.length >= 42 &&
          (line.contains('。') ||
              line.contains('，') && line.contains('；') ||
              RegExp(r'[，。；！？]').allMatches(line).length >= 3)) {
        proseLines++;
        proseChars += compact.length;
      }
    }

    final totalTocHits = dotLeaderLines + leaderOnlyPageLines + spacedEntryLines;
    final proseRatio = totalChars > 0 ? proseChars / totalChars : 0.0;

    // 强反证：若正文叙述占比过高且点线目录行极少，说明是正文页而非目录页
    if (proseLines >= 3 && proseRatio >= 0.45 && dotLeaderLines < 3) {
      return false;
    }

    // 规则 1：页面有明确「目录 / Contents」标题，且存在目录特征行（兼容末页仅 1 条带引导符条目）
    if (hasExplicitHeader) {
      if (totalTocHits >= 2 || structPrefixLines >= 2) return true;
      if (proseLines == 0 &&
          contentLineCount >= 1 &&
          contentLineCount <= 3 &&
          (dotLeaderLines >= 1 || leaderOnlyPageLines >= 1)) {
        return true;
      }
      if (contentLineCount >= 2 &&
          contentLineCount <= 45 &&
          proseLines == 0 &&
          (totalTocHits >= 1 || structPrefixLines >= 1)) {
        return true;
      }
    }

    // 规则 2：无标题但存在高密度引导符目录行（常见于跨多页目录的第 2..N 页）
    if (dotLeaderLines >= 3) return true;
    if (dotLeaderLines + leaderOnlyPageLines >= 4) return true;

    // 规则 3：无引导符（纯空格对齐）的现代排版目录页
    if (contentLineCount >= 5 &&
        totalTocHits >= 4 &&
        totalTocHits / contentLineCount >= 0.45) {
      return true;
    }
    if (contentLineCount >= 4 &&
        structPrefixLines >= 3 &&
        totalTocHits >= 3 &&
        totalTocHits / contentLineCount >= 0.40) {
      return true;
    }

    // 规则 4：紧跟在已确认目录页后的延续页（允许目录最后一页仅剩 1 条带引导符收尾条目）
    if (inTocRun && proseLines <= 1 && proseRatio < 0.25) {
      if (proseLines == 0 &&
          contentLineCount >= 1 &&
          contentLineCount <= 3 &&
          (dotLeaderLines >= 1 || leaderOnlyPageLines >= 1)) {
        return true;
      }
      if (dotLeaderLines >= 2 || dotLeaderLines + leaderOnlyPageLines >= 2) {
        return true;
      }
      if (contentLineCount >= 2 &&
          totalTocHits >= 2 &&
          totalTocHits / contentLineCount >= 0.35) {
        return true;
      }
      if (structPrefixLines >= 2 &&
          contentLineCount <= 12 &&
          totalTocHits >= 1) {
        return true;
      }
    }

    return false;
  }

  /// 检测文档中所有印刷目录页的 1-based 物理页码列表。
  static List<int> detectTocPages(
    List<String> pageTexts, {
    List<PageCleanDecision>? decisions,
  }) {
    final resolved = decisions ?? classifyPages(pageTexts);
    return [
      for (final d in resolved)
        if (d.kind == PageKind.toc) d.physicalPage,
    ];
  }

  /// 对整本 PDF 的每一页进行正文 / 非正文分类。
  /// [pageTexts] 为 0-indexed（下标 `i` 对应物理页码 `i + 1`）。
  static List<PageCleanDecision> classifyPages(List<String> pageTexts) {
    final total = pageTexts.length;
    if (total == 0) return const [];

    // 前置页最大探测上限：长教材最多扫前 25%（上限 55 页），短文档覆盖前部。
    final frontZoneLimit = total <= 10
        ? (total - 1).clamp(1, 8)
        : (total * 0.25).ceil().clamp(12, 55);
    final backZoneStart = total > 10 ? total - 4 : total + 1;

    final pageLines = <List<String>>[];
    final compactLens = <int>[];
    for (var i = 0; i < total; i++) {
      final raw = pageTexts[i].replaceAll('\r\n', '\n').replaceAll('\r', '\n');
      final lines = raw
          .split('\n')
          .map((l) => l.trim())
          .where((l) => l.isNotEmpty)
          .toList(growable: false);
      pageLines.add(lines);
      compactLens.add(raw.replaceAll(RegExp(r'\s+'), '').length);
    }

    // ---- 第一遍：识别空白页、版权页、印刷目录页、显式前言/编委页 ----
    final kinds = List<PageKind>.filled(total, PageKind.body);
    final reasons = List<String>.filled(total, '');

    // 1.1 先定位前置区域内的连续印刷目录页（支持跨多页目录）
    var inTocRun = false;
    var tocRunGap = 0;
    final tocScanLimit = (frontZoneLimit + 10).clamp(1, total);
    for (var i = 0; i < tocScanLimit; i++) {
      final lines = pageLines[i];
      final compactLen = compactLens[i];
      final hasDotLeaderLine = lines.any(_tocDotLeaderEntryRe.hasMatch);
      if ((!hasDotLeaderLine && compactLen < 12) ||
          (lines.length <= 2 && lines.every(_purePageNumLineRe.hasMatch))) {
        if (inTocRun) {
          // 目录页之间偶发空白页，允许短暂跨越 1 页
          tocRunGap++;
          if (tocRunGap > 1) inTocRun = false;
        }
        continue;
      }

      if (isLikelyTocPage(lines, inTocRun: inTocRun)) {
        kinds[i] = PageKind.toc;
        reasons[i] = '目录页';
        inTocRun = true;
        tocRunGap = 0;
      } else if (inTocRun) {
        // 一旦遇到非目录页（正文开始），立即结束目录连续段
        inTocRun = false;
      }
    }

    // 找出前置印刷目录页区间的起止下标（仅限书的前半部分，排除极少数书尾目录）
    int? firstFrontTocIdx;
    int? lastFrontTocIdx;
    for (var i = 0; i < tocScanLimit; i++) {
      if (kinds[i] == PageKind.toc) {
        firstFrontTocIdx ??= i;
        lastFrontTocIdx = i;
      }
    }
    // 若仅在全书很后面出现孤立误判或短书全部被判成目录，则不视作前置目录锚点
    if (firstFrontTocIdx != null &&
        total >= 6 &&
        firstFrontTocIdx > (total * 0.5).floor()) {
      firstFrontTocIdx = null;
      lastFrontTocIdx = null;
    }

    // 1.2 分类其余页面（空白、版权、编委、前言、封面）
    var inPrefaceRun = false;
    var seenPostCoverMatter = false;
    for (var i = 0; i < total; i++) {
      if (kinds[i] == PageKind.toc) {
        inPrefaceRun = false;
        seenPostCoverMatter = true;
        continue;
      }
      final pageNo = i + 1;
      final lines = pageLines[i];
      final trimmed = pageTexts[i].trim();
      final compactLen = compactLens[i];

      // 空白或仅页码页
      final hasDotLeaderLine = lines.any(_tocDotLeaderEntryRe.hasMatch);
      if ((!hasDotLeaderLine && compactLen < 12) ||
          (lines.length <= 2 && lines.every(_purePageNumLineRe.hasMatch))) {
        kinds[i] = PageKind.blank;
        reasons[i] = '空白页 / 无正文内容';
        continue;
      }

      // 版权 / CIP 页（前部或尾页）
      final copyrightHits = _copyrightRe.allMatches(trimmed).length;
      if ((pageNo <= frontZoneLimit || pageNo >= backZoneStart) &&
          (copyrightHits >= 2 || (copyrightHits >= 1 && compactLen < 700))) {
        kinds[i] = PageKind.copyright;
        reasons[i] = '版权页 / 出版信息';
        inPrefaceRun = false;
        seenPostCoverMatter = true;
        continue;
      }

      // 若已明确识别出前置目录区间，且当前页位于首个目录页之前：
      // 书本物理排布中目录之前绝无正文，必然为封面/扉页/版权/编委/前言！
      if (firstFrontTocIdx != null && i < firstFrontTocIdx) {
        if (lines.take(4).any(isPrefaceHeaderLine)) {
          kinds[i] = PageKind.preface;
          reasons[i] = '序言 / 前言 / 致谢 / 编委';
          seenPostCoverMatter = true;
        } else if (_looksLikeEditorialBoard(lines)) {
          kinds[i] = PageKind.preface;
          reasons[i] = '编委会 / 编者名单';
          seenPostCoverMatter = true;
        } else if (!seenPostCoverMatter &&
            pageNo <= 3 &&
            compactLen < 220 &&
            lines.length <= 12) {
          kinds[i] = PageKind.cover;
          reasons[i] = '封面 / 扉页';
        } else {
          kinds[i] = PageKind.preface;
          reasons[i] = '前置说明 / 序言 / 编委';
          seenPostCoverMatter = true;
        }
        continue;
      }

      // 显式前言/序言/编委页（无目录锚点或位于目录后的致谢/后记）
      final inFrontZone =
          pageNo <= frontZoneLimit &&
          (lastFrontTocIdx == null || i < lastFrontTocIdx);
      final inBackZone = pageNo >= backZoneStart;
      final hasPrefaceHead = lines.take(4).any(isPrefaceHeaderLine);
      if (hasPrefaceHead && (inFrontZone || inBackZone)) {
        kinds[i] = PageKind.preface;
        reasons[i] = '序言 / 前言 / 致谢 / 编委';
        inPrefaceRun = inFrontZone;
        if (inFrontZone) seenPostCoverMatter = true;
        continue;
      }

      // 编委会名单页（无目录锚点时兜底识别多页编委）
      if (inFrontZone && _looksLikeEditorialBoard(lines)) {
        kinds[i] = PageKind.preface;
        reasons[i] = '编委会 / 编者名单';
        inPrefaceRun = true;
        seenPostCoverMatter = true;
        continue;
      }

      // 封面 / 扉页（仅当整书 >= 3 页、位于前 3 页且尚未进入版权/前言/目录，无正文叙述句）
      if (total >= 3 &&
          !seenPostCoverMatter &&
          pageNo <= 3 &&
          (lastFrontTocIdx == null || i < lastFrontTocIdx) &&
          compactLen < 180 &&
          lines.length <= 10) {
        final hasLongSentence = lines.any((l) => l.length > 48);
        final hasProsePeriod = lines.any((l) => l.contains('。'));
        final hasChapterStart = lines
            .take(4)
            .any((l) => _bodyChapterStartRe.hasMatch(l));
        if (!hasLongSentence && !hasProsePeriod && !hasChapterStart) {
          kinds[i] = PageKind.cover;
          reasons[i] = '封面 / 扉页';
          continue;
        }
      }

      // 前言/序言跨页延续（仅在前置区且尚未出现明确正文章节开头时）
      if (inPrefaceRun && inFrontZone) {
        final startsBodyChapter = lines
            .take(5)
            .any((l) => _bodyChapterStartRe.hasMatch(l));
        if (!startsBodyChapter && _looksLikePrefaceContinuation(lines)) {
          kinds[i] = PageKind.preface;
          reasons[i] = '序言 / 前言续页';
          continue;
        }
        inPrefaceRun = false;
      }
    }

    final decisions = <PageCleanDecision>[
      for (var i = 0; i < total; i++)
        PageCleanDecision(
          physicalPage: i + 1,
          isSubstantive: kinds[i] == PageKind.body,
          reason: reasons[i],
          kind: kinds[i],
        ),
    ];

    // 安全兜底：绝不把整本有文字的文档全部标记为非正文
    if (decisions.every((d) => !d.isSubstantive)) {
      return [
        for (var i = 0; i < total; i++)
          PageCleanDecision(
            physicalPage: i + 1,
            isSubstantive: pageTexts[i].trim().isNotEmpty,
            reason: pageTexts[i].trim().isEmpty ? '空白页' : '',
            kind: pageTexts[i].trim().isEmpty ? PageKind.blank : PageKind.body,
          ),
      ];
    }

    return decisions;
  }

  /// 判定一页是否为编委会/编者名单页（大量院校/医院/职称短行，无大段叙述正文）。
  static bool _looksLikeEditorialBoard(List<String> lines) {
    if (lines.length < 4) return false;
    var entityHits = 0;
    var proseLines = 0;
    for (final line in lines) {
      if (_editorialEntityRe.hasMatch(line)) entityHits++;
      if (line.length >= 45 && line.contains('。')) proseLines++;
    }
    return entityHits >= 4 && proseLines == 0;
  }

  /// 判定一页是否属于前言/序言的续页（如落款日期、编者署名，或带前言页眉）。
  static bool _looksLikePrefaceContinuation(List<String> lines) {
    if (lines.isEmpty) return false;
    if (lines.take(2).any(isPrefaceHeaderLine)) return true;
    final tail = lines.reversed.take(4).join(' ');
    final hasSignOff = RegExp(
      r'(?:编\s*者|主\s*编|编\s*委\s*会|写于|谨识|\d{4}\s*年\s*\d{1,2}\s*月)',
    ).hasMatch(tail);
    if (hasSignOff) return true;
    return false;
  }

  /// 判断目录标题是否属于非正文的前置废页（如封面、版权、目录、前言、编委）。
  /// 注意：专业教材的“附录”“参考文献”“索引”保留为合法目录结构条目。
  static bool isNonSubstantiveHeading(String title) {
    final t = title.trim();
    if (t.isEmpty) return true;
    if (isTocHeaderLine(t) || isPrefaceHeaderLine(t)) return true;
    return RegExp(
      r'^(?:封面|封底|扉页|书名页|版权页|出版页|内容提要|内容简介|出版说明|编写说明|使用说明|作者简介|主编简介|编委会|编者名单|致谢|鸣谢|cover|title\s+page|copyright|colophon)$',
      caseSensitive: false,
    ).hasMatch(t);
  }
}
