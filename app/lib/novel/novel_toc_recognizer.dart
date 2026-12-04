import 'dart:math' as math;

import '../data/models.dart';

/// 整本小说目录识别模式（支持自动高精度识别与手动按规则重识别）。
enum NovelTocRuleMode {
  auto('auto', '智能识别（推荐）'),
  standard('standard', '标准卷章回（第X章 / Chapter）'),
  numeric('numeric', '数字序号（001 / 1. / 一、）'),
  markdown('markdown', 'Markdown 标题（# / ##）'),
  customRegex('custom', '自定义正则');

  const NovelTocRuleMode(this.code, this.label);
  final String code;
  final String label;

  static NovelTocRuleMode fromCode(String? code) {
    for (final m in values) {
      if (m.code == code) return m;
    }
    return NovelTocRuleMode.auto;
  }
}

/// 识别出的单章小说结构（含所属卷名、层级、清洗后正文与原文字符偏移）。
class RecognizedNovelChapter {
  const RecognizedNovelChapter({
    required this.chapterIndex,
    required this.title,
    this.volumeTitle = '',
    required this.content,
    required this.startOffset,
    required this.endOffset,
    this.imagePaths = const [],
  });

  final int chapterIndex;
  final String title;
  final String volumeTitle;
  final String content;
  final int startOffset;
  final int endOffset;
  final List<String> imagePaths;

  int get wordCount => NovelTocRecognizer.countReadableChars(content);
}

/// 整本小说目录识别完整输出（可直接落库到 `toc_nodes` 与 `novel_chapters`）。
class NovelTocRecognitionResult {
  const NovelTocRecognitionResult({
    required this.chapters,
    required this.tocNodes,
    required this.strategyLabel,
    this.inferredTitle = '',
    this.inferredAuthor = '',
  });

  final List<RecognizedNovelChapter> chapters;
  final List<TocNode> tocNodes;
  final String strategyLabel;
  final String inferredTitle;
  final String inferredAuthor;
}

class _RawHeadingHit {
  const _RawHeadingHit({
    required this.lineIndex,
    required this.charOffset,
    required this.lineEndOffset,
    required this.title,
    required this.isVolume,
    this.sequenceNumber,
  });

  final int lineIndex;
  final int charOffset;
  final int lineEndOffset;
  final String title;
  final bool isVolume;
  final int? sequenceNumber;
}

/// 整本小说高精度目录识别引擎：
/// - 支持分卷（第X卷 / 卷一 / 第一部 / Volume / Book / 正文卷 / 番外卷）与分章二级树；
/// - 覆盖全部主流中英文下载小说格式（第X章/回/节/集/话/幕/折/篇、楔子/序章/尾声/番外、
///   Chapter/Prologue/Epilogue、001 标题、1. 标题、一、标题、Markdown 标题、自定义正则）；
/// - 内置抗噪防误杀（行长过滤、对话引文过滤、交叉引用过滤）；
/// - 内置「开头自带目录列表页」簇检测，自动过滤下载 TXT 开篇粘贴的百行空目录清单；
/// - 对完全无标题的纯流水长文本，按自然段智能切分兜底，确保 100% 有目录、不卡顿。
abstract final class NovelTocRecognizer {
  static const String _zhNumChars = r'零〇一二三四五六七八九十百千万两兩壹贰叁肆伍陆柒捌玖拾佰仟\d';
  static const String _decorPrefix =
      r'[\s\u3000\uFEFF]*(?:[【\[（(〔『「《☆★◆◇●○■□※=#*\-—~·•、]+[\s\u3000]*)?';

  /// 分卷 / 分部（Level 1）
  static final RegExp _volumeRe = RegExp(
    '^$_decorPrefix'
    '(?:'
    r'第\s*['
    '$_zhNumChars'
    r']{1,8}\s*[卷部篇辑]'
    r'|卷\s*['
    '$_zhNumChars'
    r']{1,6}(?:[\s\u3000:：\-—\.、·]|$)'
    r'|(?:上|中|下|前|后|正|外|番外|特别|VIP|vip)\s*[卷部篇](?:[\s\u3000:：\-—\.、·]|$)'
    r'|(?:正文卷|作品相关|番外卷|VIP卷|卷首语|设定集)'
    r'|(?:volume|vol\.?|book|part)\s*(?:\d{1,4}|[ivxlcdm]{1,6}|one|two|three|four|five|six|seven|eight|nine|ten)(?:[\s:：\-—\.]|$)'
    r')',
    caseSensitive: false,
  );

  /// 标准中英文章节标题（最高可信度）
  static final RegExp _standardChapterRe = RegExp(
    '^$_decorPrefix'
    '(?:'
    r'第\s*['
    '$_zhNumChars'
    r']{1,10}\s*[章回节集话幕折场讲则篇](?:[\s\u3000:：\-—\.、·\]】）)〕』」》]|$|[\u4e00-\u9fffA-Za-z0-9“"‘\x27《（(【])'
    r'|(?:chapter|chap\.?|ch\.?|episode|ep\.?|act|scene)\s*(?:\d{1,5}|[ivxlcdm]{1,7}|one|two|three|four|five|six|seven|eight|nine|ten)(?:[\s:：\-—\.\)]|$)'
    r'|(?:楔\s*子|序\s*章|序\s*幕|序\s*言|引\s*子|前\s*言|自\s*序|导\s*读|尾\s*声|终\s*章|大\s*结\s*局|最\s*终\s*章|后\s*记|完\s*本\s*感\s*言|作\s*者\s*的\s*话|内\s*容\s*简\s*介|作\s*品\s*简\s*介|prologue|epilogue|interlude|afterword|preface)(?:[\s\u3000:：\-—\.、·\]】）)]|$)'
    r'|(?:番\s*外|外\s*传|特\s*典)(?:\s*['
    '$_zhNumChars'
    r']{0,6})(?:[\s\u3000:：\-—\.、·\]】）)]|$|[\u4e00-\u9fff])'
    r')',
    caseSensitive: false,
  );

  /// 数字序号型章节（如 `001 重生`、`1. 初见`、`12、暗流`、`【001】序幕`、`001章 标题`）
  static final RegExp _numericChapterRe = RegExp(
    r'^[\s\u3000]*(?:'
    r'(?<num1>\d{1,5})(?:\s*章)?[\.、:：\-\s\u3000]+(?<rest1>\S.{0,45})'
    r'|[【\[（(](?<num2>\d{1,5})[】\]）)][\s\u3000:：\-—\.、]*(?<rest2>.{0,45})'
    r'|\b(?<num3>\d{1,5})\s*$'
    r')$',
  );

  /// 中文序号型章节（如 `一、风起`、`十二 破局`、`（三）暗夜`）
  static final RegExp _zhNumericChapterRe = RegExp(
    r'^[\s\u3000]*(?:'
    r'(?<znum1>[一二三四五六七八九十百千零〇两]{1,6})[、\.．:：\s\u3000]+(?<zrest1>\S.{0,40})'
    r'|[（(【\[](?<znum2>[一二三四五六七八九十百千零〇两]{1,6})[）)】\]][\s\u3000:：\-—\.、]*(?<zrest2>.{0,40})'
    r')$',
  );

  /// Markdown 标题
  static final RegExp _markdownHeadingRe = RegExp(
    r'^\s*(#{1,3})\s+(.+?)\s*#*\s*$',
  );

  /// 对话/叙述句误杀保护（含引号起止且带句末标点、或明显交叉引用）
  static final RegExp _dialogueSentenceRe = RegExp(
    r'^[\s\u3000]*[“"‘\x27「『].+[。！？!?][”"’\x27」』]\s*$',
  );
  static final RegExp _crossRefRe = RegExp(
    r'^(?:详见|参见|见第|在第|从第|到第|上一|下一|如第|把第|看第|读第)',
  );

  /// 常见下载 TXT 开头的元数据提取（书名 / 作者）
  static final RegExp _metaTitleRe = RegExp(
    r'^[\s\u3000]*(?:书名|書名|作品名|小说名|title)\s*[:：]\s*[《<【]?\s*(.+?)\s*[》>】]?\s*$',
    caseSensitive: false,
  );
  static final RegExp _metaAuthorRe = RegExp(
    r'^[\s\u3000]*(?:作者|著|author)\s*[:：]\s*(.+?)\s*$',
    caseSensitive: false,
  );

  /// 对整本纯文本运行高精度目录识别并输出 `TocNode` 目录树与 `RecognizedNovelChapter` 章节列表。
  static NovelTocRecognitionResult recognize({
    required String bookId,
    required String fullText,
    NovelTocRuleMode mode = NovelTocRuleMode.auto,
    String? customRegexPattern,
    int fallbackChunkChars = 5000,
  }) {
    final normalized = fullText.replaceAll('\r\n', '\n').replaceAll('\r', '\n');
    if (normalized.trim().isEmpty) {
      final node = _makeChapterTocNode(
        bookId: bookId,
        chapterIndex: 1,
        title: '正文',
        sortOrder: 0,
      );
      return NovelTocRecognitionResult(
        chapters: const [
          RecognizedNovelChapter(
            chapterIndex: 1,
            title: '正文',
            content: '',
            startOffset: 0,
            endOffset: 0,
          ),
        ],
        tocNodes: [node],
        strategyLabel: '空文本兜底',
      );
    }

    // 预扫描所有行及精确字符偏移（一次性 O(n)，百万字仅需 ~25ms）
    final lines = <String>[];
    final lineStarts = <int>[];
    final lineEnds = <int>[];
    var pos = 0;
    final totalLen = normalized.length;
    while (pos <= totalLen) {
      final nl = normalized.indexOf('\n', pos);
      if (nl < 0) {
        lines.add(normalized.substring(pos));
        lineStarts.add(pos);
        lineEnds.add(totalLen);
        break;
      }
      lines.add(normalized.substring(pos, nl));
      lineStarts.add(pos);
      lineEnds.add(nl);
      pos = nl + 1;
    }

    final meta = _extractHeaderMeta(lines);

    // 1. 自定义正则模式
    if (mode == NovelTocRuleMode.customRegex &&
        customRegexPattern != null &&
        customRegexPattern.trim().isNotEmpty) {
      final customRe = RegExp(customRegexPattern.trim(), caseSensitive: false);
      final hits = _scanCustomRegex(lines, lineStarts, lineEnds, customRe);
      if (hits.isNotEmpty) {
        final stripped = _stripLeadingTocListingCluster(normalized, hits);
        return _materializeChapters(
          bookId: bookId,
          fullText: normalized,
          hits: stripped.hits,
          skipPreamble: stripped.strippedCluster,
          strategyLabel: '自定义正则识别',
          inferredTitle: meta.title,
          inferredAuthor: meta.author,
        );
      }
    }

    // 2. Markdown 标题优先模式
    if (mode == NovelTocRuleMode.markdown) {
      final mdHits = _scanMarkdownHeadings(lines, lineStarts, lineEnds);
      if (mdHits.isNotEmpty) {
        return _materializeChapters(
          bookId: bookId,
          fullText: normalized,
          hits: mdHits,
          strategyLabel: 'Markdown 标题目录',
          inferredTitle: meta.title,
          inferredAuthor: meta.author,
        );
      }
    }

    // 3. 标准卷 + 章识别（自动模式和标准模式首选）
    if (mode == NovelTocRuleMode.auto || mode == NovelTocRuleMode.standard) {
      final stdHits = _scanStandardHeadings(lines, lineStarts, lineEnds);
      final strippedStd = _stripLeadingTocListingCluster(normalized, stdHits);
      final chapterCount = strippedStd.hits.where((h) => !h.isVolume).length;
      if (chapterCount >= 2 ||
          (chapterCount == 1 && normalized.length < 30000) ||
          (mode == NovelTocRuleMode.standard && strippedStd.hits.isNotEmpty)) {
        return _materializeChapters(
          bookId: bookId,
          fullText: normalized,
          hits: strippedStd.hits,
          skipPreamble: strippedStd.strippedCluster,
          strategyLabel: '智能卷章识别',
          inferredTitle: meta.title,
          inferredAuthor: meta.author,
        );
      }
    }

    // 4. 自动模式下检测 Markdown 标题（如果用户把 .md 改名成 .txt 也能自动识别）
    if (mode == NovelTocRuleMode.auto) {
      final mdHits = _scanMarkdownHeadings(lines, lineStarts, lineEnds);
      if (mdHits.length >= 2) {
        return _materializeChapters(
          bookId: bookId,
          fullText: normalized,
          hits: mdHits,
          strategyLabel: 'Markdown 标题目录',
          inferredTitle: meta.title,
          inferredAuthor: meta.author,
        );
      }
    }

    // 5. 数字/中文序号序列识别（经过连续递增与正文长度双重防误杀校验）
    if (mode == NovelTocRuleMode.auto || mode == NovelTocRuleMode.numeric) {
      final numHits = _scanNumericSequenceHeadings(
        lines,
        lineStarts,
        lineEnds,
        normalized,
        strictValidation: mode == NovelTocRuleMode.auto,
      );
      final strippedNum = _stripLeadingTocListingCluster(normalized, numHits);
      if (strippedNum.hits.length >= 2) {
        return _materializeChapters(
          bookId: bookId,
          fullText: normalized,
          hits: strippedNum.hits,
          skipPreamble: strippedNum.strippedCluster,
          strategyLabel: '智能序号目录识别',
          inferredTitle: meta.title,
          inferredAuthor: meta.author,
        );
      }
    }

    // 6. 无标题超长纯文本自然段智能分章兜底（确保任意整本小说均有清晰目录且流畅翻页）
    return _buildFallbackLengthChapters(
      bookId: bookId,
      fullText: normalized,
      chunkChars: fallbackChunkChars,
      inferredTitle: meta.title,
      inferredAuthor: meta.author,
    );
  }

  /// 将外部已解析的有序章节（如 EPUB / MOBI / FB2）构建为统一 `TocNode` 树与 `RecognizedNovelChapter`。
  static NovelTocRecognitionResult buildFromStructuredSections({
    required String bookId,
    required List<
      ({
        String title,
        String volumeTitle,
        String content,
        List<String> imagePaths,
      })
    >
    sections,
    required String strategyLabel,
    String inferredTitle = '',
    String inferredAuthor = '',
  }) {
    final chapters = <RecognizedNovelChapter>[];
    final tocNodes = <TocNode>[];
    var sortOrder = 0;
    var offsetCursor = 0;
    String activeVolume = '';
    String activeVolumeId = '';
    var volumeIndex = 0;
    var volumeStartChapter = 1;
    final volumeEndById = <String, int>{};

    for (var i = 0; i < sections.length; i++) {
      final sec = sections[i];
      final chIndex = i + 1;
      final cleanContent = _cleanChapterBody(sec.content);
      final start = offsetCursor;
      final end = start + cleanContent.length;
      offsetCursor = end + 1;

      final vol = sec.volumeTitle.trim();
      var parentId = '';
      var level = 1;
      if (vol.isNotEmpty) {
        if (vol != activeVolume) {
          activeVolume = vol;
          volumeIndex++;
          activeVolumeId = '${bookId}_vol_$volumeIndex';
          volumeStartChapter = chIndex;
          tocNodes.add(
            TocNode(
              id: activeVolumeId,
              bookId: bookId,
              parentId: '',
              title: vol,
              level: 1,
              startPage: volumeStartChapter,
              endPage: chIndex,
              sortOrder: sortOrder++,
              isSubstantive: true,
            ),
          );
        }
        parentId = activeVolumeId;
        level = 2;
        volumeEndById[activeVolumeId] = chIndex;
      }

      final tocId = '${bookId}_ch_$chIndex';
      final title = sec.title.trim().isEmpty ? '第 $chIndex 章' : sec.title.trim();
      tocNodes.add(
        TocNode(
          id: tocId,
          bookId: bookId,
          parentId: parentId,
          title: title,
          level: level,
          startPage: chIndex,
          endPage: chIndex,
          sortOrder: sortOrder++,
          isSubstantive: true,
        ),
      );
      chapters.add(
        RecognizedNovelChapter(
          chapterIndex: chIndex,
          title: title,
          volumeTitle: vol,
          content: cleanContent,
          startOffset: start,
          endOffset: end,
          imagePaths: sec.imagePaths,
        ),
      );
    }

    // 回填每个卷节点的 endPage 为该卷最后一章序号
    final finalizedNodes = tocNodes
        .map((n) {
          final volEnd = volumeEndById[n.id];
          if (volEnd != null && volEnd != n.endPage) {
            return TocNode(
              id: n.id,
              bookId: n.bookId,
              parentId: n.parentId,
              title: n.title,
              level: n.level,
              startPage: n.startPage,
              endPage: volEnd,
              sortOrder: n.sortOrder,
              isSubstantive: n.isSubstantive,
            );
          }
          return n;
        })
        .toList(growable: false);

    return NovelTocRecognitionResult(
      chapters: chapters,
      tocNodes: finalizedNodes,
      strategyLabel: strategyLabel,
      inferredTitle: inferredTitle,
      inferredAuthor: inferredAuthor,
    );
  }

  /// 统计可读字数（中文字 + 英文单词/数字，不含空白）。
  static int countReadableChars(String text) {
    var count = 0;
    for (final rune in text.runes) {
      if (rune > 0x20 && rune != 0x3000 && rune != 0xFEFF) {
        count++;
      }
    }
    return count;
  }

  static ({String title, String author}) _extractHeaderMeta(List<String> lines) {
    var title = '';
    var author = '';
    final limit = math.min(lines.length, 40);
    for (var i = 0; i < limit; i++) {
      final line = lines[i].trim();
      if (line.isEmpty) continue;
      if (title.isEmpty) {
        final mt = _metaTitleRe.firstMatch(line);
        if (mt != null) {
          final val = mt.group(1)!.trim();
          if (val.isNotEmpty && val.length <= 60) title = val;
        }
      }
      if (author.isEmpty) {
        final ma = _metaAuthorRe.firstMatch(line);
        if (ma != null) {
          final val = ma.group(1)!.trim();
          if (val.isNotEmpty && val.length <= 40) author = val;
        }
      }
      if (title.isNotEmpty && author.isNotEmpty) break;
    }
    return (title: title, author: author);
  }

  static bool _isNoiseHeadingLine(String trimmed) {
    if (trimmed.isEmpty || trimmed.length > 68) return true;
    if (_dialogueSentenceRe.hasMatch(trimmed)) return true;
    if (_crossRefRe.hasMatch(trimmed)) return true;
    // 含超过 2 个句号/逗号且较长，几乎必然是正文叙述句而非章节标题
    final punctCount = RegExp(r'[，。！？；,;!?\.]').allMatches(trimmed).length;
    if (trimmed.length > 26 && punctCount >= 2) return true;
    if (trimmed.endsWith('，') ||
        trimmed.endsWith('。') ||
        trimmed.endsWith('；') ||
        trimmed.endsWith(',')) {
      if (trimmed.length > 18) return true;
    }
    return false;
  }

  static String _cleanHeadingTitle(String raw) {
    var s = raw.trim();
    // 清理首尾装饰性符号（保留合理括号内标题，如 `第一章 陨落的天才（上）`）
    s = s.replaceAll(RegExp(r'^[\s\u3000\uFEFF☆★◆◇●○■□※=#*\-—~·•]+'), '');
    s = s.replaceAll(RegExp(r'[\s\u3000☆★◆◇●○■□※=#*\-—~·•]+$'), '');
    s = s.replaceAll(RegExp(r'[\s\u3000]{2,}'), ' ');
    return s.trim();
  }

  static List<_RawHeadingHit> _scanStandardHeadings(
    List<String> lines,
    List<int> lineStarts,
    List<int> lineEnds,
  ) {
    final hits = <_RawHeadingHit>[];
    for (var i = 0; i < lines.length; i++) {
      final trimmed = lines[i].trim();
      if (_isNoiseHeadingLine(trimmed)) continue;

      final isVol = _volumeRe.hasMatch(trimmed);
      final isCh = _standardChapterRe.hasMatch(trimmed);
      if (!isVol && !isCh) continue;

      // 既含“第X卷”又含“第Y章”在同一行（如 `第一卷 第一章 初遇`），按章节处理以免吞掉章节
      final treatAsVolume = isVol && !isCh;
      final clean = _cleanHeadingTitle(trimmed);
      if (clean.isEmpty) continue;

      hits.add(
        _RawHeadingHit(
          lineIndex: i,
          charOffset: lineStarts[i],
          lineEndOffset: lineEnds[i],
          title: clean,
          isVolume: treatAsVolume,
        ),
      );
    }
    return hits;
  }

  static List<_RawHeadingHit> _scanMarkdownHeadings(
    List<String> lines,
    List<int> lineStarts,
    List<int> lineEnds,
  ) {
    final hits = <_RawHeadingHit>[];
    var inFence = false;
    var hasH1 = false;
    var hasH2 = false;
    final raw = <({int level, int idx, String title})>[];

    for (var i = 0; i < lines.length; i++) {
      final t = lines[i].trim();
      if (t.startsWith('```') || t.startsWith('~~~')) {
        inFence = !inFence;
        continue;
      }
      if (inFence) continue;
      final m = _markdownHeadingRe.firstMatch(lines[i]);
      if (m == null) continue;
      final level = m.group(1)!.length;
      final title = _cleanHeadingTitle(m.group(2)!);
      if (title.isEmpty || title.length > 80) continue;
      if (level == 1) hasH1 = true;
      if (level == 2) hasH2 = true;
      raw.add((level: level, idx: i, title: title));
    }

    var h1Count = 0;
    var h2Count = 0;
    for (final item in raw) {
      if (item.level == 1) h1Count++;
      if (item.level >= 2) h2Count++;
    }
    for (final item in raw) {
      // 同时存在 # 与 ##/### 时，若 # 不多于子级标题，将 # 视为卷、##/### 视为章
      final isVol = hasH1 && hasH2 && item.level == 1 && h1Count <= h2Count;
      hits.add(
        _RawHeadingHit(
          lineIndex: item.idx,
          charOffset: lineStarts[item.idx],
          lineEndOffset: lineEnds[item.idx],
          title: item.title,
          isVolume: isVol,
        ),
      );
    }
    return hits;
  }

  static List<_RawHeadingHit> _scanCustomRegex(
    List<String> lines,
    List<int> lineStarts,
    List<int> lineEnds,
    RegExp customRe,
  ) {
    final hits = <_RawHeadingHit>[];
    for (var i = 0; i < lines.length; i++) {
      final trimmed = lines[i].trim();
      if (trimmed.isEmpty || trimmed.length > 80) continue;
      if (!customRe.hasMatch(trimmed)) continue;
      final clean = _cleanHeadingTitle(trimmed);
      if (clean.isEmpty) continue;
      hits.add(
        _RawHeadingHit(
          lineIndex: i,
          charOffset: lineStarts[i],
          lineEndOffset: lineEnds[i],
          title: clean,
          isVolume: false,
        ),
      );
    }
    return hits;
  }

  static List<_RawHeadingHit> _scanNumericSequenceHeadings(
    List<String> lines,
    List<int> lineStarts,
    List<int> lineEnds,
    String fullText, {
    required bool strictValidation,
  }) {
    final arabicHits = <_RawHeadingHit>[];
    final zhHits = <_RawHeadingHit>[];

    for (var i = 0; i < lines.length; i++) {
      final trimmed = lines[i].trim();
      if (_isNoiseHeadingLine(trimmed)) continue;

      final am = _numericChapterRe.firstMatch(trimmed);
      if (am != null) {
        final rawNum = am.namedGroup('num1') ??
            am.namedGroup('num2') ??
            am.namedGroup('num3') ??
            '';
        final numVal = int.tryParse(rawNum);
        if (numVal != null && numVal >= 0 && numVal <= 20000) {
          arabicHits.add(
            _RawHeadingHit(
              lineIndex: i,
              charOffset: lineStarts[i],
              lineEndOffset: lineEnds[i],
              title: _cleanHeadingTitle(trimmed),
              isVolume: false,
              sequenceNumber: numVal,
            ),
          );
          continue;
        }
      }

      final zm = _zhNumericChapterRe.firstMatch(trimmed);
      if (zm != null) {
        final rawZh = zm.namedGroup('znum1') ?? zm.namedGroup('znum2') ?? '';
        final numVal = _parseChineseNumeral(rawZh);
        if (numVal != null && numVal >= 1 && numVal <= 5000) {
          zhHits.add(
            _RawHeadingHit(
              lineIndex: i,
              charOffset: lineStarts[i],
              lineEndOffset: lineEnds[i],
              title: _cleanHeadingTitle(trimmed),
              isVolume: false,
              sequenceNumber: numVal,
            ),
          );
        }
      }
    }

    final best = arabicHits.length >= zhHits.length ? arabicHits : zhHits;
    if (best.length < 2) return const [];
    if (!strictValidation) return best;

    // 严格序列验证：避免正文普通编号列表误判为小说章节
    if (best.length < 3) return const [];
    var monotonicPairs = 0;
    var totalBodyChars = 0;
    for (var i = 0; i < best.length - 1; i++) {
      final a = best[i].sequenceNumber ?? 0;
      final b = best[i + 1].sequenceNumber ?? 0;
      if (b > a && b - a <= 5) {
        monotonicPairs++;
      }
      final gap = best[i + 1].charOffset - best[i].lineEndOffset;
      if (gap > 0) totalBodyChars += gap;
    }
    final avgBody = totalBodyChars / (best.length - 1);
    final monotonicRatio = monotonicPairs / (best.length - 1);
    if (monotonicRatio < 0.55 || avgBody < 35) {
      return const [];
    }
    return best;
  }

  /// 检测并剔除下载整本 TXT 开头常见的「纯目录清单页」：
  /// 若文件前段出现连续 >= 4 个标题且相邻标题间正文有效字数极短（< 28 字），
  /// 且后面还存在真实正文里的同类章节，则直接丢弃开篇空目录簇，绝不生成上百个空章。
  static ({List<_RawHeadingHit> hits, bool strippedCluster})
  _stripLeadingTocListingCluster(
    String fullText,
    List<_RawHeadingHit> hits,
  ) {
    if (hits.length < 6) {
      return (hits: hits, strippedCluster: false);
    }

    // 仅扫描开篇前 160 条候选中的空簇
    final scanEnd = math.min(hits.length - 1, 160);
    var firstRealChapterIdx = -1;
    var runStart = -1;
    var runEmptyCount = 0;

    for (var i = 0; i < scanEnd; i++) {
      final cur = hits[i];
      final next = hits[i + 1];
      if (cur.isVolume) continue;
      final bodySlice = fullText
          .substring(
            math.min(cur.lineEndOffset, fullText.length),
            math.min(next.charOffset, fullText.length),
          )
          .trim();
      final bodyLen = countReadableChars(bodySlice);
      if (bodyLen < 28) {
        if (runStart < 0) runStart = i;
        runEmptyCount++;
      } else {
        if (runEmptyCount >= 4 && runStart <= 12) {
          // 当前索引 i 本身是第一个正文非空章节，空目录簇截止到 i - 1
          firstRealChapterIdx = i;
          break;
        }
        runStart = -1;
        runEmptyCount = 0;
      }
    }

    if (firstRealChapterIdx > 0) {
      // 如果第一个真实正文前紧贴一个卷标题，同样保留该卷标题
      var cutStart = firstRealChapterIdx;
      if (cutStart > 0 && hits[cutStart - 1].isVolume) {
        cutStart--;
      }
      final remaining = hits.sublist(cutStart);
      final remainingChapters = remaining.where((h) => !h.isVolume).length;
      if (remainingChapters >= 2) {
        return (hits: remaining, strippedCluster: true);
      }
    }
    return (hits: hits, strippedCluster: false);
  }

  static NovelTocRecognitionResult _materializeChapters({
    required String bookId,
    required String fullText,
    required List<_RawHeadingHit> hits,
    bool skipPreamble = false,
    required String strategyLabel,
    required String inferredTitle,
    required String inferredAuthor,
  }) {
    final chapters = <RecognizedNovelChapter>[];
    final tocNodes = <TocNode>[];
    var chapterIndex = 0;
    var sortOrder = 0;
    var volumeIndex = 0;
    var activeVolumeTitle = '';
    var activeVolumeId = '';
    final volumeEndMap = <String, int>{};

    // 保留第一章前的有效开篇正文（如简介/楔子，>= 40 字）；若已剔除开头目录列表则跳过该列表段
    if (hits.isNotEmpty && !skipPreamble) {
      final preambleRaw = fullText.substring(0, hits.first.charOffset);
      final preambleClean = _cleanChapterBody(preambleRaw);
      if (countReadableChars(preambleClean) >= 40) {
        chapterIndex++;
        final nodeId = '${bookId}_ch_$chapterIndex';
        tocNodes.add(
          _makeChapterTocNode(
            bookId: bookId,
            chapterIndex: chapterIndex,
            title: '简介与开篇',
            sortOrder: sortOrder++,
            nodeId: nodeId,
          ),
        );
        chapters.add(
          RecognizedNovelChapter(
            chapterIndex: chapterIndex,
            title: '简介与开篇',
            content: preambleClean,
            startOffset: 0,
            endOffset: hits.first.charOffset,
          ),
        );
      }
    }

    for (var i = 0; i < hits.length; i++) {
      final hit = hits[i];
      final nextOffset = i + 1 < hits.length
          ? hits[i + 1].charOffset
          : fullText.length;
      final bodyStart = math.min(hit.lineEndOffset, nextOffset);
      final rawBody = fullText.substring(bodyStart, nextOffset);
      final cleanBody = _cleanChapterBody(rawBody);

      if (hit.isVolume) {
        // 如果卷标题后面紧跟一大段正文（没有直接跟下一章），把卷本身也作为可读章节，避免丢字；
        // 否则仅建立一级卷容器节点，挂接后续章节为子节点。
        volumeIndex++;
        activeVolumeTitle = hit.title;
        activeVolumeId = '${bookId}_vol_$volumeIndex';
        final nextChapterNumber = chapterIndex + 1;

        tocNodes.add(
          TocNode(
            id: activeVolumeId,
            bookId: bookId,
            parentId: '',
            title: activeVolumeTitle,
            level: 1,
            startPage: nextChapterNumber,
            endPage: nextChapterNumber,
            sortOrder: sortOrder++,
            isSubstantive: true,
          ),
        );

        if (countReadableChars(cleanBody) >= 40) {
          chapterIndex++;
          final chId = '${bookId}_ch_$chapterIndex';
          tocNodes.add(
            TocNode(
              id: chId,
              bookId: bookId,
              parentId: activeVolumeId,
              title: '${hit.title} · 卷首',
              level: 2,
              startPage: chapterIndex,
              endPage: chapterIndex,
              sortOrder: sortOrder++,
              isSubstantive: true,
            ),
          );
          chapters.add(
            RecognizedNovelChapter(
              chapterIndex: chapterIndex,
              title: '${hit.title} · 卷首',
              volumeTitle: activeVolumeTitle,
              content: cleanBody,
              startOffset: hit.charOffset,
              endOffset: nextOffset,
            ),
          );
          volumeEndMap[activeVolumeId] = chapterIndex;
        }
        continue;
      }

      chapterIndex++;
      final nodeId = '${bookId}_ch_$chapterIndex';
      final hasParentVolume = activeVolumeId.isNotEmpty;
      tocNodes.add(
        TocNode(
          id: nodeId,
          bookId: bookId,
          parentId: hasParentVolume ? activeVolumeId : '',
          title: hit.title,
          level: hasParentVolume ? 2 : 1,
          startPage: chapterIndex,
          endPage: chapterIndex,
          sortOrder: sortOrder++,
          isSubstantive: true,
        ),
      );
      chapters.add(
        RecognizedNovelChapter(
          chapterIndex: chapterIndex,
          title: hit.title,
          volumeTitle: activeVolumeTitle,
          content: cleanBody,
          startOffset: hit.charOffset,
          endOffset: nextOffset,
        ),
      );
      if (hasParentVolume) {
        volumeEndMap[activeVolumeId] = chapterIndex;
      }
    }

    if (chapters.isEmpty) {
      return _buildFallbackLengthChapters(
        bookId: bookId,
        fullText: fullText,
        chunkChars: 5000,
        inferredTitle: inferredTitle,
        inferredAuthor: inferredAuthor,
      );
    }

    // 修正每个卷节点的 startPage/endPage，剔除末尾空卷
    final finalizedNodes = <TocNode>[];
    for (final node in tocNodes) {
      if (node.parentId.isEmpty && node.id.contains('_vol_')) {
        final volEnd = volumeEndMap[node.id];
        if (volEnd == null) continue;
        final clampedStart = node.startPage.clamp(1, chapters.length);
        final clampedEnd = volEnd.clamp(clampedStart, chapters.length);
        finalizedNodes.add(
          TocNode(
            id: node.id,
            bookId: node.bookId,
            parentId: '',
            title: node.title,
            level: 1,
            startPage: clampedStart,
            endPage: clampedEnd,
            sortOrder: finalizedNodes.length,
            isSubstantive: true,
          ),
        );
      } else {
        finalizedNodes.add(
          TocNode(
            id: node.id,
            bookId: node.bookId,
            parentId: node.parentId,
            title: node.title,
            level: node.level,
            startPage: node.startPage,
            endPage: node.endPage,
            sortOrder: finalizedNodes.length,
            isSubstantive: true,
          ),
        );
      }
    }

    return NovelTocRecognitionResult(
      chapters: chapters,
      tocNodes: finalizedNodes,
      strategyLabel: strategyLabel,
      inferredTitle: inferredTitle,
      inferredAuthor: inferredAuthor,
    );
  }

  /// 纯流水长文本自然段智能分节兜底。
  static NovelTocRecognitionResult _buildFallbackLengthChapters({
    required String bookId,
    required String fullText,
    required int chunkChars,
    required String inferredTitle,
    required String inferredAuthor,
  }) {
    final cleanedAll = _cleanChapterBody(fullText);
    if (cleanedAll.length <= chunkChars * 1.4) {
      final node = _makeChapterTocNode(
        bookId: bookId,
        chapterIndex: 1,
        title: '全文',
        sortOrder: 0,
      );
      return NovelTocRecognitionResult(
        chapters: [
          RecognizedNovelChapter(
            chapterIndex: 1,
            title: '全文',
            content: cleanedAll,
            startOffset: 0,
            endOffset: cleanedAll.length,
          ),
        ],
        tocNodes: [node],
        strategyLabel: '单章全文',
        inferredTitle: inferredTitle,
        inferredAuthor: inferredAuthor,
      );
    }

    final paragraphs = cleanedAll.split('\n');
    final chapters = <RecognizedNovelChapter>[];
    final tocNodes = <TocNode>[];
    final buf = StringBuffer();
    var startOffset = 0;
    var cursor = 0;
    var chIdx = 0;

    void flushChunk() {
      final text = buf.toString().trim();
      if (text.isEmpty) return;
      chIdx++;
      final title = '第 $chIdx 节';
      tocNodes.add(
        _makeChapterTocNode(
          bookId: bookId,
          chapterIndex: chIdx,
          title: title,
          sortOrder: chIdx - 1,
        ),
      );
      chapters.add(
        RecognizedNovelChapter(
          chapterIndex: chIdx,
          title: title,
          content: text,
          startOffset: startOffset,
          endOffset: cursor,
        ),
      );
      buf.clear();
      startOffset = cursor;
    }

    for (final para in paragraphs) {
      if (buf.isNotEmpty) buf.write('\n');
      buf.write(para);
      cursor += para.length + 1;
      if (buf.length >= chunkChars) {
        flushChunk();
      }
    }
    flushChunk();

    return NovelTocRecognitionResult(
      chapters: chapters,
      tocNodes: tocNodes,
      strategyLabel: '智能分段目录',
      inferredTitle: inferredTitle,
      inferredAuthor: inferredAuthor,
    );
  }

  static TocNode _makeChapterTocNode({
    required String bookId,
    required int chapterIndex,
    required String title,
    required int sortOrder,
    String? nodeId,
  }) => TocNode(
    id: nodeId ?? '${bookId}_ch_$chapterIndex',
    bookId: bookId,
    parentId: '',
    title: title,
    level: 1,
    startPage: chapterIndex,
    endPage: chapterIndex,
    sortOrder: sortOrder,
    isSubstantive: true,
  );

  static String _cleanChapterBody(String raw) {
    final lines = raw.split('\n');
    final out = <String>[];
    var emptyRun = 0;
    for (final line in lines) {
      final trimmed = line.trim();
      if (trimmed.isEmpty) {
        emptyRun++;
        if (emptyRun <= 1 && out.isNotEmpty) {
          out.add('');
        }
      } else {
        emptyRun = 0;
        out.add(trimmed);
      }
    }
    while (out.isNotEmpty && out.last.isEmpty) {
      out.removeLast();
    }
    return out.join('\n');
  }

  /// 极简中文数字解析（供序号连续性验证，覆盖 `一` ~ `九千九百九十九`）。
  static int? _parseChineseNumeral(String input) {
    const digits = {
      '零': 0,
      '〇': 0,
      '一': 1,
      '二': 2,
      '两': 2,
      '兩': 2,
      '三': 3,
      '四': 4,
      '五': 5,
      '六': 6,
      '七': 7,
      '八': 8,
      '九': 9,
    };
    const units = {'十': 10, '百': 100, '千': 1000};
    var total = 0;
    var current = 0;
    var seenAny = false;
    for (final rune in input.runes) {
      final ch = String.fromCharCode(rune);
      if (digits.containsKey(ch)) {
        current = digits[ch]!;
        seenAny = true;
      } else if (units.containsKey(ch)) {
        final unit = units[ch]!;
        if (current == 0) current = 1;
        total += current * unit;
        current = 0;
        seenAny = true;
      } else {
        return null;
      }
    }
    if (!seenAny) return null;
    return total + current;
  }
}
