import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../data/models.dart';
import '../indexing/book_indexer.dart';
import '../state/pureread_controller.dart';
import '../theme/pureread_theme.dart';
import 'chapter_check_panel.dart';
import 'motion_primitives.dart';
import 'pdf_evidence_viewer.dart';
import 'reader_inline_ai_panel.dart';

/// 点击知识点「定位原文」后回传给阅读器的精准定位信息（含页码、匹配段落 ID、坐标框与引文）。
@immutable
class KeyPointSourceLocation {
  const KeyPointSourceLocation({
    required this.physicalPage,
    this.paragraphId = '',
    this.quote = '',
    this.bboxes = const [],
  });

  final int physicalPage;
  final String paragraphId;
  final String quote;
  final List<NormalizedBBox> bboxes;
}

/// 虚拟列表扁平项密封基类（供 `ListView.builder` O(1) 按需渲染，彻底根除数百张卡片卡顿）。
sealed class _PanelListItem {
  const _PanelListItem();
}

class _SectionHeaderItem extends _PanelListItem {
  const _SectionHeaderItem({
    required this.section,
    required this.pointCount,
    required this.markCount,
    required this.isLegacyParent,
  });

  final TocNode section;
  final int pointCount;
  final int markCount;
  final bool isLegacyParent;
}

class _KeyPointItem extends _PanelListItem {
  const _KeyPointItem({
    required this.section,
    required this.kp,
    required this.kpKey,
    required this.indexInSection,
  });

  final TocNode section;
  final ChapterKeyPoint kp;
  final String kpKey;
  final int indexInSection;
}

class _PendingHintItem extends _PanelListItem {
  const _PendingHintItem(this.pendingCount);
  final int pendingCount;
}

class _CheckPanelFooterItem extends _PanelListItem {
  const _CheckPanelFooterItem();
}

/// 解析 16 进制荧光色（如 `#FEF08A`）并按亮/暗主题自动微调透明度，保证高对比清晰可读。
Color resolveHighlightColor(String hex, {required bool isDark}) {
  final clean = hex.trim().replaceFirst('#', '');
  final parsed = int.tryParse(clean, radix: 16);
  final base = parsed == null
      ? const Color(0xFFFEF08A)
      : Color(clean.length <= 6 ? (0xFF000000 | parsed) : parsed);
  return isDark ? base.withValues(alpha: 0.34) : base.withValues(alpha: 0.92);
}

/// 将知识点文本与该字段名下的全部荧光标记合成为带多色高亮背景的 `TextSpan` 列表（纯函数，支持单元测试）。
List<InlineSpan> buildHighlightedTextSpans({
  required String text,
  required TextStyle baseStyle,
  required List<KnowledgePointMark> marks,
  required bool isDark,
}) {
  if (text.isEmpty || marks.isEmpty) {
    return [TextSpan(text: text, style: baseStyle)];
  }

  final len = text.length;
  // 为每个字符位置记录生效的荧光色（后建覆盖先建，天然支持重叠与多色并存）
  final charColors = List<String?>.filled(len, null);
  var anyPainted = false;

  for (final mark in marks) {
    if (!mark.hasHighlight) continue;
    var s = mark.startOffset;
    var e = mark.endOffset;
    final needle = mark.selectedText;

    // 校验偏移与选中文本是否吻合，否则自动通过 selectedText 重锚
    var validRange = s >= 0 && e > s && e <= len;
    if (validRange && needle.isNotEmpty) {
      if (text.substring(s, e) != needle) {
        validRange = false;
      }
    }
    if (!validRange && needle.isNotEmpty) {
      final found = text.indexOf(needle);
      if (found >= 0) {
        s = found;
        e = found + needle.length;
        validRange = true;
      }
    }
    if (!validRange) continue;

    for (var i = s; i < e; i++) {
      charColors[i] = mark.colorHex;
    }
    anyPainted = true;
  }

  if (!anyPainted) {
    return [TextSpan(text: text, style: baseStyle)];
  }

  final spans = <InlineSpan>[];
  var runStart = 0;
  var runColor = charColors[0];
  for (var i = 1; i <= len; i++) {
    final cur = i < len ? charColors[i] : null;
    if (i == len || cur != runColor) {
      final seg = text.substring(runStart, i);
      if (runColor == null) {
        spans.add(TextSpan(text: seg, style: baseStyle));
      } else {
        spans.add(
          TextSpan(
            text: seg,
            style: baseStyle.copyWith(
              backgroundColor: resolveHighlightColor(runColor, isDark: isDark),
              color: isDark ? const Color(0xFFF8FAFC) : const Color(0xFF090F1D),
            ),
          ),
        );
      }
      runStart = i;
      runColor = cur;
    }
  }
  return spans;
}

/// 高性能虚拟化阅读伴学工作台：
/// - `ListView.builder` 懒加载 + 内存缓存（0 次翻页重建、0 次重复反序列化），数百条知识点 120Hz 秒开；
/// - 内置「知识点目录」（宽栏自动并排常驻 / 窄栏一键展开 + 横向快捷小节条），点击 0 误差秒切对应小节；
/// - 知识点字体全面加深高对比度，全文本 `SelectableText.rich` 自由拖选；
/// - 划选任意字句即刻浮现工具条：4 色荧光笔持久化高亮、写批注、复制、以及直接在原阅读界面唤起「页内 AI 助教」；
/// - 每条知识点提供醒目「定位原文 · P.xx」按钮，自动匹配原书段落坐标框并在左侧 PDF 精准高亮滚入视野。
class ReaderKnowledgePanel extends StatefulWidget {
  const ReaderKnowledgePanel({
    super.key,
    required this.controller,
    required this.book,
    required this.chapter,
    required this.pdfReaderController,
    required this.isBusy,
    required this.onLocateSource,
    required this.onDistillSingle,
    required this.onDistillBatch,
    this.includeCheckPanelFooter = true,
    this.externalAiRequest,
  });

  final PureReadController controller;
  final PureBook book;
  final TocNode chapter;
  final PdfEvidenceViewerController pdfReaderController;
  final bool isBusy;
  final ValueChanged<KeyPointSourceLocation> onLocateSource;
  final void Function(TocNode target, {String? overrideModelId})
  onDistillSingle;
  final void Function(
    TocNode target, {
    String? overrideModelId,
    required bool onlyPending,
  })
  onDistillBatch;
  final bool includeCheckPanelFooter;

  /// 可选外部 AI 提问通知器（例如用户在左侧 PDF 正文划选文字点击「问 AI 助教」时直接唤起右侧页内 AI 面板）。
  final ValueNotifier<ReaderAiContext?>? externalAiRequest;

  @override
  State<ReaderKnowledgePanel> createState() => _ReaderKnowledgePanelState();
}

class _ReaderKnowledgePanelState extends State<ReaderKnowledgePanel> {
  final ScrollController _listScrollCtrl = ScrollController();
  final TextEditingController _searchCtrl = TextEditingController();

  // 内存缓存：仅当书册、章节、dataRevision 或筛选条件变化时重算，翻页 0 开销
  String _cacheBookId = '';
  String _cacheChapterId = '';
  int _cacheDataRev = -1;
  String _cacheSearch = '';
  bool _cacheMarksOnly = false;
  String? _cacheFocusedSectionId;

  List<TocNode> _allNodes = const [];
  late TocNode _freshChapter;
  bool _isLeaf = true;
  late NodeKnowledgeSummary _summary;
  List<({TocNode section, List<ChapterKeyPoint> keyPoints})> _groups = const [];
  bool _isLegacyOnly = false;
  Map<String, List<KnowledgePointMark>> _marksByKpKey = const {};
  Map<String, int> _markCountBySectionId = const {};
  List<_PanelListItem> _flatItems = const [];

  // 交互状态
  bool _showTocSidebar = false;
  bool _tocPreferenceTouched = false;
  bool _showSearchBar = false;
  bool _onlyMarked = false;
  String _searchQuery = '';
  String? _focusedSectionId;

  // 页内原界面 AI 助教状态
  bool _showInlineAi = false;
  ReaderAiContext? _aiContext;

  @override
  void initState() {
    super.initState();
    _freshChapter = widget.chapter;
    widget.externalAiRequest?.addListener(_onExternalAiRequest);
    _rebuildCache(force: true);
    _consumeExternalAiIfAny();
  }

  void _onExternalAiRequest() {
    if (!mounted) return;
    _consumeExternalAiIfAny();
  }

  void _consumeExternalAiIfAny() {
    final req = widget.externalAiRequest?.value;
    if (req == null) return;
    setState(() {
      _aiContext = req;
      _showInlineAi = true;
    });
  }

  @override
  void didUpdateWidget(covariant ReaderKnowledgePanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.externalAiRequest != widget.externalAiRequest) {
      oldWidget.externalAiRequest?.removeListener(_onExternalAiRequest);
      widget.externalAiRequest?.addListener(_onExternalAiRequest);
    }
    if (oldWidget.book.id != widget.book.id ||
        oldWidget.chapter.id != widget.chapter.id) {
      _focusedSectionId = null;
      _searchQuery = '';
      _searchCtrl.clear();
      _onlyMarked = false;
      _rebuildCache(force: true);
      if (_listScrollCtrl.hasClients) {
        _listScrollCtrl.jumpTo(0);
      }
    } else if (_cacheDataRev != widget.controller.dataRevision) {
      _rebuildCache(force: true);
    }
  }

  @override
  void dispose() {
    widget.externalAiRequest?.removeListener(_onExternalAiRequest);
    _listScrollCtrl.dispose();
    _searchCtrl.dispose();
    super.dispose();
  }

  void _rebuildCache({bool force = false}) {
    final rev = widget.controller.dataRevision;
    final cleanQuery = _searchQuery.trim().toLowerCase();
    if (!force &&
        _cacheBookId == widget.book.id &&
        _cacheChapterId == widget.chapter.id &&
        _cacheDataRev == rev &&
        _cacheSearch == cleanQuery &&
        _cacheMarksOnly == _onlyMarked &&
        _cacheFocusedSectionId == _focusedSectionId) {
      return;
    }

    final needDbReload =
        force ||
        _cacheBookId != widget.book.id ||
        _cacheChapterId != widget.chapter.id ||
        _cacheDataRev != rev;

    if (needDbReload) {
      final db = widget.controller.db;
      _allNodes = db.listTocNodes(widget.book.id, substantiveOnly: true);
      _freshChapter = db.getTocNode(widget.chapter.id) ?? widget.chapter;
      _isLeaf = BookIndexer.isLeafTocNode(_freshChapter, _allNodes);
      _summary = BookIndexer.summarizeNodeKnowledge(_freshChapter, _allNodes);
      _groups = BookIndexer.collectGroupedKeyPoints(_freshChapter, _allNodes);
      _isLegacyOnly =
          !_isLeaf &&
          _summary.extractedUnits == 0 &&
          _summary.legacyOwnKeyPointsCount > 0;

      final allMarks = db.listKnowledgePointMarks(widget.book.id);
      final byKey = <String, List<KnowledgePointMark>>{};
      final bySec = <String, int>{};
      for (final m in allMarks) {
        byKey.putIfAbsent(m.kpKey, () => []).add(m);
        if (m.chapterId.isNotEmpty) {
          bySec[m.chapterId] = (bySec[m.chapterId] ?? 0) + 1;
        }
      }
      _marksByKpKey = byKey;
      _markCountBySectionId = bySec;
    }

    // 校验 _focusedSectionId 仍然存在
    if (_focusedSectionId != null &&
        !_groups.any((g) => g.section.id == _focusedSectionId)) {
      _focusedSectionId = null;
    }

    final flat = <_PanelListItem>[];
    for (final group in _groups) {
      final sec = group.section;
      if (_focusedSectionId != null && sec.id != _focusedSectionId) {
        continue;
      }

      final matchedPoints = <({ChapterKeyPoint kp, String kpKey, int origIdx})>[];
      for (var idx = 0; idx < group.keyPoints.length; idx++) {
        final kp = group.keyPoints[idx];
        final kpKey = KnowledgePointMark.buildKpKey(kp.page, kp.title);
        final marks = _marksByKpKey[kpKey];
        if (_onlyMarked && (marks == null || marks.isEmpty)) {
          continue;
        }
        if (cleanQuery.isNotEmpty) {
          final hitTitle = kp.title.toLowerCase().contains(cleanQuery);
          final hitSummary = kp.summary.toLowerCase().contains(cleanQuery);
          final hitQuote = kp.quote.toLowerCase().contains(cleanQuery);
          final hitSec = sec.title.toLowerCase().contains(cleanQuery);
          final hitNote =
              marks != null &&
              marks.any((m) => m.note.toLowerCase().contains(cleanQuery));
          if (!hitTitle && !hitSummary && !hitQuote && !hitSec && !hitNote) {
            continue;
          }
        }
        matchedPoints.add((kp: kp, kpKey: kpKey, origIdx: idx));
      }

      if (matchedPoints.isEmpty) continue;

      if (!_isLeaf) {
        flat.add(
          _SectionHeaderItem(
            section: sec,
            pointCount: matchedPoints.length,
            markCount: _markCountBySectionId[sec.id] ?? 0,
            isLegacyParent: _isLegacyOnly && sec.id == _freshChapter.id,
          ),
        );
      }

      for (final item in matchedPoints) {
        flat.add(
          _KeyPointItem(
            section: sec,
            kp: item.kp,
            kpKey: item.kpKey,
            indexInSection: item.origIdx,
          ),
        );
      }
    }

    final hasPartialPending =
        !_isLeaf &&
        _summary.extractedUnits > 0 &&
        _summary.pendingUnits.isNotEmpty;
    if (hasPartialPending && _focusedSectionId == null && cleanQuery.isEmpty) {
      flat.add(_PendingHintItem(_summary.pendingUnits.length));
    }

    if (widget.includeCheckPanelFooter) {
      flat.add(const _CheckPanelFooterItem());
    }

    _flatItems = flat;
    _cacheBookId = widget.book.id;
    _cacheChapterId = widget.chapter.id;
    _cacheDataRev = rev;
    _cacheSearch = cleanQuery;
    _cacheMarksOnly = _onlyMarked;
    _cacheFocusedSectionId = _focusedSectionId;
  }

  String _displayPageLabel(int physicalPage) {
    final logical = widget.book.toLogicalPage(physicalPage);
    if (widget.book.pageOffset != 0 && logical > 0) {
      return 'P.$logical';
    }
    return 'P.$physicalPage';
  }

  void _locateSourceForKeyPoint(ChapterKeyPoint kp) {
    final matched = widget.controller.db.matchParagraphForKeyPoint(
      widget.book.id,
      kp,
    );
    widget.onLocateSource(
      KeyPointSourceLocation(
        physicalPage: kp.page,
        paragraphId: matched?.id ?? '',
        quote: kp.quote.isNotEmpty ? kp.quote : kp.title,
        bboxes: matched?.bboxes ?? const [],
      ),
    );
  }

  void _openInlineAi({
    required TocNode section,
    required ChapterKeyPoint kp,
    required String selectedText,
  }) {
    setState(() {
      _aiContext = ReaderAiContext(
        bookTitle: widget.book.title,
        chapterTitle: section.title,
        selectedText: selectedText.trim(),
        kpTitle: kp.title,
        physicalPage: kp.page,
        pageLabel: _displayPageLabel(kp.page),
      );
      _showInlineAi = true;
    });
  }

  void _saveHighlightMark({
    required TocNode section,
    required String kpKey,
    required String targetField,
    required int startOffset,
    required int endOffset,
    required String selectedText,
    required String colorHex,
    String note = '',
  }) {
    final cleanText = selectedText.trim();
    if (cleanText.isEmpty && note.trim().isEmpty) return;
    final now = DateTime.now().toUtc();
    final mark = KnowledgePointMark(
      id: 'kpm_${now.microsecondsSinceEpoch}',
      bookId: widget.book.id,
      chapterId: section.id,
      kpKey: kpKey,
      targetField: targetField,
      startOffset: startOffset,
      endOffset: endOffset,
      selectedText: selectedText,
      colorHex: colorHex,
      note: note.trim(),
      createdAt: now,
      updatedAt: now,
    );
    widget.controller.db.upsertKnowledgePointMark(mark);
    widget.controller.notifyDataChanged();
    setState(() => _rebuildCache(force: true));
  }

  Future<void> _openMarkNoteDialog({
    required TocNode section,
    required ChapterKeyPoint kp,
    required String kpKey,
    String targetField = 'card',
    int startOffset = -1,
    int endOffset = -1,
    String selectedText = '',
    KnowledgePointMark? editing,
  }) async {
    final previewQuote = (editing?.selectedText ?? selectedText).trim();

    final saved = await showDialog<({String note, String colorHex})>(
      context: context,
      builder: (_) => _KpMarkNoteDialog(
        title: editing != null ? '编辑知识点批注' : '添加知识点批注',
        kpTitle: kp.title,
        previewQuote: previewQuote,
        initialNote: editing?.note ?? '',
        initialColorHex: editing?.colorHex ?? KnowledgePointMark.yellowHex,
      ),
    );

    if (saved == null || !mounted) return;
    if (saved.note.isEmpty && previewQuote.isEmpty) return;

    if (editing != null) {
      final updated = editing.copyWith(
        note: saved.note,
        colorHex: saved.colorHex,
        updatedAt: DateTime.now().toUtc(),
      );
      widget.controller.db.upsertKnowledgePointMark(updated);
      widget.controller.notifyDataChanged();
      setState(() => _rebuildCache(force: true));
    } else {
      _saveHighlightMark(
        section: section,
        kpKey: kpKey,
        targetField: targetField,
        startOffset: startOffset,
        endOffset: endOffset,
        selectedText: selectedText,
        colorHex: saved.colorHex,
        note: saved.note,
      );
    }
  }

  void _updateMarkColor(KnowledgePointMark mark, String colorHex) {
    final updated = mark.copyWith(
      colorHex: colorHex,
      updatedAt: DateTime.now().toUtc(),
    );
    widget.controller.db.upsertKnowledgePointMark(updated);
    widget.controller.notifyDataChanged();
    setState(() => _rebuildCache(force: true));
  }

  void _deleteMark(KnowledgePointMark mark) {
    widget.controller.db.deleteKnowledgePointMark(mark.id);
    widget.controller.notifyDataChanged();
    setState(() => _rebuildCache(force: true));
  }

  void _selectSectionFromToc(TocNode sec, {required bool isWideTocLayout}) {
    setState(() {
      _focusedSectionId = (_focusedSectionId == sec.id) ? null : sec.id;
      if (!isWideTocLayout) {
        _showTocSidebar = false;
      }
      _rebuildCache(force: true);
    });
    if (_listScrollCtrl.hasClients) {
      _listScrollCtrl.jumpTo(0);
    }
    // 同步跳转左侧 PDF 到该小节起始页
    widget.onLocateSource(
      KeyPointSourceLocation(
        physicalPage: sec.startPage.clamp(1, 999999),
      ),
    );
  }

  void _jumpToAdjacentSection(int delta) {
    if (_groups.isEmpty) return;
    final curIdx = _focusedSectionId == null
        ? 0
        : _groups.indexWhere((g) => g.section.id == _focusedSectionId);
    final nextIdx = ((curIdx < 0 ? 0 : curIdx) + delta).clamp(
      0,
      _groups.length - 1,
    );
    final target = _groups[nextIdx].section;
    setState(() {
      _focusedSectionId = target.id;
      _rebuildCache(force: true);
    });
    if (_listScrollCtrl.hasClients) {
      _listScrollCtrl.jumpTo(0);
    }
    widget.onLocateSource(
      KeyPointSourceLocation(physicalPage: target.startPage.clamp(1, 999999)),
    );
  }

  @override
  Widget build(BuildContext context) {
    // 若数据发生外部更新（如后台提炼完一节或云同步合入），自动刷新缓存
    if (_cacheDataRev != widget.controller.dataRevision ||
        _cacheBookId != widget.book.id ||
        _cacheChapterId != widget.chapter.id) {
      _rebuildCache(force: true);
    }

    final p = PureReadPalette.of(context);
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final titleInk = isDark ? const Color(0xFFF8FAFC) : const Color(0xFF090F1D);
    final totalMarks = _marksByKpKey.values.fold<int>(
      0,
      (sum, list) => sum + list.length,
    );

    return LayoutBuilder(
      builder: (context, constraints) {
        final panelWidth = constraints.maxWidth;
        final canSideBySideToc = !_isLeaf && _groups.length > 1 && panelWidth >= 520;
        if (!_tocPreferenceTouched && canSideBySideToc) {
          _showTocSidebar = true;
        }
        final showSideToc =
            !_isLeaf && _groups.length > 1 && _showTocSidebar && canSideBySideToc;
        final showOverlayToc =
            !_isLeaf && _groups.length > 1 && _showTocSidebar && !canSideBySideToc;

        return RepaintBoundary(
          child: Container(
            color: p.canvas,
            child: Column(
              children: [
                // 1) 紧凑功能顶栏：标题 + 知识点目录按钮 + 搜/筛选 + 页内 AI 助教 + 重提菜单
                _buildPanelTopBar(
                  p,
                  titleInk: titleInk,
                  totalMarks: totalMarks,
                  hasToc: !_isLeaf && _groups.length > 1,
                ),

                // 2) 可选搜索栏
                if (_showSearchBar) _buildSearchBar(p, titleInk),

                // 3) 窄栏下的横向小节快速目录胶囊条（不占高度，一眼点跳任意小节）
                if (!_isLeaf && _groups.length > 1 && !showSideToc)
                  _buildHorizontalSectionStrip(p, isDark: isDark),

                // 4) 单节聚焦提示条（点目录秒切某节后支持一键返回全章 / 上一节 / 下一节）
                if (_focusedSectionId != null)
                  _buildFocusedSectionBanner(p, titleInk: titleInk),

                // 5) 主体区（可选左知识点目录 + 右虚拟化知识点列表 + 底部/原位页内 AI 助教）
                Expanded(
                  child: Stack(
                    children: [
                      Column(
                        children: [
                          Expanded(
                            child: Row(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                if (showSideToc) ...[
                                  SizedBox(
                                    width: 176,
                                    child: _buildTocSidebar(
                                      p,
                                      isDark: isDark,
                                      isWideTocLayout: true,
                                    ),
                                  ),
                                  VerticalDivider(
                                    width: 1,
                                    thickness: 1,
                                    color: p.border,
                                  ),
                                ],
                                Expanded(
                                  child: _buildVirtualizedKnowledgeList(
                                    p,
                                    isDark: isDark,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          // 原阅读界面内嵌 AI 精读助手（直接停靠在右侧下半区，上下可与知识点同屏对照！）
                          if (_showInlineAi)
                            SizedBox(
                              height: (constraints.maxHeight * 0.48).clamp(
                                260.0,
                                440.0,
                              ),
                              child: Padding(
                                padding: const EdgeInsets.fromLTRB(8, 4, 8, 8),
                                child: ReaderInlineAiPanel(
                                  controller: widget.controller,
                                  book: widget.book,
                                  chapter: _freshChapter,
                                  contextQuote: _aiContext,
                                  onClearContext: () =>
                                      setState(() => _aiContext = null),
                                  onClose: () =>
                                      setState(() => _showInlineAi = false),
                                  onJumpToPage: (pg) => widget.onLocateSource(
                                    KeyPointSourceLocation(physicalPage: pg),
                                  ),
                                ),
                              ),
                            ),
                        ],
                      ),

                      // 窄栏模式下点击「目录」弹出的贴边抽屉式知识点目录
                      if (showOverlayToc)
                        Positioned.fill(
                          child: Row(
                            children: [
                              Container(
                                width: (panelWidth * 0.72).clamp(210.0, 290.0),
                                decoration: BoxDecoration(
                                  color: p.surface,
                                  border: Border(
                                    right: BorderSide(color: p.borderStrong),
                                  ),
                                  boxShadow: [
                                    BoxShadow(
                                      color: Colors.black.withValues(
                                        alpha: isDark ? 0.45 : 0.16,
                                      ),
                                      blurRadius: 16,
                                      offset: const Offset(4, 0),
                                    ),
                                  ],
                                ),
                                child: _buildTocSidebar(
                                  p,
                                  isDark: isDark,
                                  isWideTocLayout: false,
                                ),
                              ),
                              Expanded(
                                child: GestureDetector(
                                  behavior: HitTestBehavior.opaque,
                                  onTap: () => setState(() {
                                    _tocPreferenceTouched = true;
                                    _showTocSidebar = false;
                                  }),
                                  child: Container(
                                    color: Colors.black.withValues(alpha: 0.18),
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _buildPanelTopBar(
    PureReadPalette p, {
    required Color titleInk,
    required int totalMarks,
    required bool hasToc,
  }) {
    final activeExtraction = widget.controller.knowledgeExtraction;
    final isDistilling = widget.controller.isDistillingNode(
      widget.book.id,
      _freshChapter.id,
      isLeaf: _isLeaf,
      leafUnits: _summary.leafUnits,
    );
    final showBatchCount =
        isDistilling &&
        activeExtraction != null &&
        activeExtraction.isBatch &&
        activeExtraction.bookId == widget.book.id;
    final availableModels = widget.controller.availableModels;

    final String subtitleText;
    if (_isLeaf) {
      subtitleText = _freshChapter.keyPoints.isEmpty
          ? '尚未提取'
          : '${_freshChapter.keyPoints.length} 条${_freshChapter.summaryModelLabel.isNotEmpty ? ' · ${_freshChapter.summaryModelLabel}' : ''}';
    } else if (_isLegacyOnly) {
      subtitleText =
          '旧版 ${_summary.legacyOwnKeyPointsCount} 条 · 共 ${_summary.totalUnits} 节';
    } else if (_summary.extractedUnits > 0) {
      subtitleText =
          '${_summary.extractedUnits}/${_summary.totalUnits} 节 · ${_summary.totalKeyPoints} 条';
    } else {
      subtitleText = '共 ${_summary.totalUnits} 节 · 待提取';
    }

    final hasPartialPending =
        !_isLeaf &&
        _summary.extractedUnits > 0 &&
        _summary.pendingUnits.isNotEmpty;

    void handleMenuSelected(String actionValue) {
      final sep = actionValue.indexOf('|');
      final mode = sep >= 0 ? actionValue.substring(0, sep) : actionValue;
      final rawModel = sep >= 0 ? actionValue.substring(sep + 1) : '';
      final overrideModel = (rawModel.isEmpty || rawModel == '__active__')
          ? null
          : rawModel;
      if (_isLeaf) {
        widget.onDistillSingle(_freshChapter, overrideModelId: overrideModel);
      } else {
        widget.onDistillBatch(
          _freshChapter,
          overrideModelId: overrideModel,
          onlyPending: mode == 'pending',
        );
      }
    }

    return Container(
      padding: const EdgeInsets.fromLTRB(12, 8, 8, 8),
      decoration: BoxDecoration(
        color: p.surface,
        border: Border(bottom: BorderSide(color: p.border)),
      ),
      child: Row(
        children: [
          if (hasToc) ...[
            Tooltip(
              message: _showTocSidebar ? '收起知识点目录' : '展开知识点目录',
              child: InkWell(
                key: const ValueKey('btn-toggle-kp-toc'),
                borderRadius: BorderRadius.circular(8),
                onTap: () => setState(() {
                  _tocPreferenceTouched = true;
                  _showTocSidebar = !_showTocSidebar;
                }),
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 5,
                  ),
                  decoration: BoxDecoration(
                    color: _showTocSidebar ? p.accent : p.surfaceSubtle,
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(
                      color: _showTocSidebar ? p.accent : p.borderStrong,
                    ),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        Icons.format_list_bulleted_rounded,
                        size: 14,
                        color: _showTocSidebar ? p.surface : titleInk,
                      ),
                      const SizedBox(width: 4),
                      Text(
                        '目录',
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w700,
                          color: _showTocSidebar ? p.surface : titleInk,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
            const SizedBox(width: 8),
          ],
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '本章知识点',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w700,
                    color: titleInk,
                  ),
                ),
                Text(
                  subtitleText,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 11, color: p.inkSecondary),
                ),
              ],
            ),
          ),
          // 仅看已做荧光/批注筛选
          IconButton(
            key: const ValueKey('btn-filter-kp-marks'),
            tooltip: _onlyMarked
                ? '显示全部知识点'
                : '仅看荧光与批注${totalMarks > 0 ? ' ($totalMarks)' : ''}',
            visualDensity: VisualDensity.compact,
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints(minWidth: 30, minHeight: 30),
            icon: Icon(
              _onlyMarked
                  ? Icons.bookmark_rounded
                  : Icons.bookmark_border_rounded,
              size: 17,
              color: _onlyMarked ? p.amberBorder : p.inkSecondary,
            ),
            onPressed: () => setState(() {
              _onlyMarked = !_onlyMarked;
              _rebuildCache(force: true);
            }),
          ),
          // 本章知识点搜索
          IconButton(
            key: const ValueKey('btn-search-kp'),
            tooltip: '检索本章知识点',
            visualDensity: VisualDensity.compact,
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints(minWidth: 30, minHeight: 30),
            icon: Icon(
              Icons.search_rounded,
              size: 17,
              color: _showSearchBar ? p.ink : p.inkSecondary,
            ),
            onPressed: () => setState(() {
              _showSearchBar = !_showSearchBar;
              if (!_showSearchBar && _searchQuery.isNotEmpty) {
                _searchQuery = '';
                _searchCtrl.clear();
                _rebuildCache(force: true);
              }
            }),
          ),
          // 原界面 AI 助教开关
          Tooltip(
            message: _showInlineAi ? '收起页内 AI 助教' : '打开页内 AI 助教',
            child: InkWell(
              key: const ValueKey('btn-toggle-inline-ai'),
              borderRadius: BorderRadius.circular(8),
              onTap: () => setState(() => _showInlineAi = !_showInlineAi),
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 5),
                decoration: BoxDecoration(
                  color: _showInlineAi ? p.reviewBg : p.surfaceSubtle,
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(
                    color: _showInlineAi ? p.amberBorder : p.borderStrong,
                  ),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      Icons.auto_awesome_rounded,
                      size: 13.5,
                      color: _showInlineAi ? p.amberInk : titleInk,
                    ),
                    const SizedBox(width: 3),
                    Text(
                      '问AI',
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w700,
                        color: _showInlineAi ? p.amberInk : titleInk,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
          const SizedBox(width: 4),
          if (isDistilling)
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                LdrsOrbit(size: 15, color: p.ink),
                if (showBatchCount) ...[
                  const SizedBox(width: 4),
                  Text(
                    '${activeExtraction.completed}/${activeExtraction.total}',
                    style: TextStyle(fontSize: 11, color: p.inkSecondary),
                  ),
                ],
              ],
            )
          else
            PopupMenuButton<String>(
              key: const ValueKey('btn-redistill-chapter'),
              tooltip: '提取或重提知识点',
              enabled: !widget.isBusy,
              onSelected: handleMenuSelected,
              itemBuilder: (_) {
                if (_isLeaf) {
                  return [
                    PopupMenuItem(
                      value: 'single|__active__',
                      child: Text(
                        _freshChapter.keyPoints.isEmpty ? '提取知识点' : '重新提取知识点',
                      ),
                    ),
                    for (final m in availableModels)
                      PopupMenuItem(
                        value: 'single|${m.id}',
                        child: Text('使用 ${m.label} 提取'),
                      ),
                  ];
                }
                return [
                  if (hasPartialPending)
                    PopupMenuItem(
                      value: 'pending|__active__',
                      child: Text('提取剩余 ${_summary.pendingUnits.length} 节'),
                    ),
                  PopupMenuItem(
                    value: 'all|__active__',
                    child: Text(
                      _summary.extractedUnits == 0
                          ? '按节提取全章 (${_summary.totalUnits} 节)'
                          : '重提全章 (${_summary.totalUnits} 节)',
                    ),
                  ),
                  for (final m in availableModels)
                    PopupMenuItem(
                      value:
                          '${hasPartialPending ? 'pending' : 'all'}|${m.id}',
                      child: Text(
                        hasPartialPending
                            ? '使用 ${m.label} 提取剩余 ${_summary.pendingUnits.length} 节'
                            : '使用 ${m.label} 提取全章 (${_summary.totalUnits} 节)',
                      ),
                    ),
                ];
              },
              child: Padding(
                padding: const EdgeInsets.all(4),
                child: Icon(
                  Icons.more_vert_rounded,
                  size: 18,
                  color: p.inkSecondary,
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildSearchBar(PureReadPalette p, Color titleInk) {
    return Container(
      padding: const EdgeInsets.fromLTRB(10, 6, 10, 6),
      decoration: BoxDecoration(
        color: p.surfaceSubtle,
        border: Border(bottom: BorderSide(color: p.border)),
      ),
      child: TextField(
        key: const ValueKey('kp-search-input'),
        controller: _searchCtrl,
        autofocus: true,
        style: TextStyle(fontSize: 12.5, color: titleInk),
        decoration: InputDecoration(
          isDense: true,
          prefixIcon: Icon(Icons.search_rounded, size: 16, color: p.inkMuted),
          suffixIcon: _searchQuery.isNotEmpty
              ? IconButton(
                  icon: Icon(Icons.close_rounded, size: 15, color: p.inkMuted),
                  onPressed: () {
                    _searchCtrl.clear();
                    setState(() {
                      _searchQuery = '';
                      _rebuildCache(force: true);
                    });
                  },
                )
              : null,
          hintText: '搜索本章知识点、数值、药物或批注…',
          hintStyle: TextStyle(fontSize: 12, color: p.inkMuted),
          filled: true,
          fillColor: p.surface,
          contentPadding: const EdgeInsets.symmetric(
            horizontal: 10,
            vertical: 7,
          ),
          border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(8),
            borderSide: BorderSide(color: p.border),
          ),
          enabledBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(8),
            borderSide: BorderSide(color: p.border),
          ),
        ),
        onChanged: (v) => setState(() {
          _searchQuery = v;
          _rebuildCache(force: true);
        }),
      ),
    );
  }

  Widget _buildHorizontalSectionStrip(
    PureReadPalette p, {
    required bool isDark,
  }) {
    final textInk = isDark ? const Color(0xFFF1F5F9) : const Color(0xFF111827);
    return Container(
      height: 38,
      decoration: BoxDecoration(
        color: p.surface.withValues(alpha: 0.92),
        border: Border(bottom: BorderSide(color: p.border)),
      ),
      child: ListenableBuilder(
        listenable: widget.pdfReaderController,
        builder: (_, _) {
          final curPhys = widget.pdfReaderController.currentPhysicalPage;
          return ListView.separated(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
            itemCount: _groups.length + 1,
            separatorBuilder: (_, _) => const SizedBox(width: 6),
            itemBuilder: (_, idx) {
              if (idx == 0) {
                final selected = _focusedSectionId == null;
                return GestureDetector(
                  onTap: () {
                    setState(() {
                      _focusedSectionId = null;
                      _rebuildCache(force: true);
                    });
                    if (_listScrollCtrl.hasClients) {
                      _listScrollCtrl.jumpTo(0);
                    }
                  },
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 9),
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      color: selected ? p.accent : p.surfaceSubtle,
                      borderRadius: BorderRadius.circular(999),
                      border: Border.all(
                        color: selected ? p.accent : p.borderStrong,
                      ),
                    ),
                    child: Text(
                      '全部 (${_groups.length}节)',
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w700,
                        color: selected ? p.surface : textInk,
                      ),
                    ),
                  ),
                );
              }
              final g = _groups[idx - 1];
              final sec = g.section;
              final endPage = sec.endPage >= sec.startPage
                  ? sec.endPage
                  : sec.startPage;
              final isReading = curPhys >= sec.startPage && curPhys <= endPage;
              final isSelected = _focusedSectionId == sec.id;
              return GestureDetector(
                onTap: () =>
                    _selectSectionFromToc(sec, isWideTocLayout: false),
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 9),
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    color: isSelected
                        ? p.accent
                        : (isReading ? p.verifiedBg : p.surfaceSubtle),
                    borderRadius: BorderRadius.circular(999),
                    border: Border.all(
                      color: isSelected
                          ? p.accent
                          : (isReading
                                ? p.verifiedInk.withValues(alpha: 0.55)
                                : p.border),
                    ),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (isReading && !isSelected) ...[
                        Container(
                          width: 6,
                          height: 6,
                          decoration: BoxDecoration(
                            color: p.verifiedInk,
                            shape: BoxShape.circle,
                          ),
                        ),
                        const SizedBox(width: 4),
                      ],
                      ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 148),
                        child: Text(
                          sec.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: isSelected || isReading
                                ? FontWeight.w700
                                : FontWeight.w500,
                            color: isSelected
                                ? p.surface
                                : (isReading ? p.verifiedInk : textInk),
                          ),
                        ),
                      ),
                      const SizedBox(width: 4),
                      Text(
                        '${g.keyPoints.length}',
                        style: TextStyle(
                          fontSize: 10.5,
                          fontWeight: FontWeight.w600,
                          color: isSelected
                              ? p.surface.withValues(alpha: 0.85)
                              : p.inkMuted,
                        ),
                      ),
                    ],
                  ),
                ),
              );
            },
          );
        },
      ),
    );
  }

  Widget _buildTocSidebar(
    PureReadPalette p, {
    required bool isDark,
    required bool isWideTocLayout,
  }) {
    final textInk = isDark ? const Color(0xFFF1F5F9) : const Color(0xFF0F172A);
    return Container(
      key: const ValueKey('kp-toc-sidebar'),
      color: p.surface,
      child: Column(
        children: [
          Container(
            padding: const EdgeInsets.fromLTRB(10, 8, 6, 8),
            decoration: BoxDecoration(
              color: p.surfaceSubtle,
              border: Border(bottom: BorderSide(color: p.border)),
            ),
            child: Row(
              children: [
                Icon(
                  Icons.toc_rounded,
                  size: 15,
                  color: p.inkSecondary,
                ),
                const SizedBox(width: 5),
                Expanded(
                  child: Text(
                    '知识点目录 (${_groups.length}节)',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w700,
                      color: textInk,
                    ),
                  ),
                ),
                if (_focusedSectionId != null)
                  InkWell(
                    onTap: () {
                      setState(() {
                        _focusedSectionId = null;
                        _rebuildCache(force: true);
                      });
                    },
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 4),
                      child: Text(
                        '全章',
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                          color: p.amberInk,
                        ),
                      ),
                    ),
                  ),
                if (!isWideTocLayout)
                  IconButton(
                    visualDensity: VisualDensity.compact,
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(
                      minWidth: 24,
                      minHeight: 24,
                    ),
                    icon: Icon(Icons.close_rounded, size: 15, color: p.inkMuted),
                    onPressed: () => setState(() {
                      _tocPreferenceTouched = true;
                      _showTocSidebar = false;
                    }),
                  ),
              ],
            ),
          ),
          Expanded(
            child: ListenableBuilder(
              listenable: widget.pdfReaderController,
              builder: (_, _) {
                final curPhys = widget.pdfReaderController.currentPhysicalPage;
                return ListView.builder(
                  padding: const EdgeInsets.symmetric(vertical: 4),
                  itemCount: _groups.length,
                  itemBuilder: (_, idx) {
                    final g = _groups[idx];
                    final sec = g.section;
                    final endPage = sec.endPage >= sec.startPage
                        ? sec.endPage
                        : sec.startPage;
                    final isReading =
                        curPhys >= sec.startPage && curPhys <= endPage;
                    final isSelected = _focusedSectionId == sec.id;
                    final markCnt = _markCountBySectionId[sec.id] ?? 0;

                    return InkWell(
                      key: ValueKey('kp-toc-item-${sec.id}'),
                      onTap: () => _selectSectionFromToc(
                        sec,
                        isWideTocLayout: isWideTocLayout,
                      ),
                      child: Container(
                        margin: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 2,
                        ),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 7,
                        ),
                        decoration: BoxDecoration(
                          color: isSelected
                              ? p.accentSoft
                              : (isReading
                                    ? p.verifiedBg.withValues(alpha: 0.72)
                                    : Colors.transparent),
                          borderRadius: BorderRadius.circular(8),
                          border: isSelected
                              ? Border.all(color: p.borderStrong)
                              : null,
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                if (isReading)
                                  Container(
                                    width: 6,
                                    height: 6,
                                    margin: const EdgeInsets.only(
                                      top: 5,
                                      right: 5,
                                    ),
                                    decoration: BoxDecoration(
                                      color: p.verifiedInk,
                                      shape: BoxShape.circle,
                                    ),
                                  ),
                                Expanded(
                                  child: Text(
                                    sec.title,
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 12,
                                      fontWeight: isSelected || isReading
                                          ? FontWeight.w700
                                          : FontWeight.w500,
                                      color: textInk,
                                      height: 1.35,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 3),
                            Row(
                              children: [
                                Text(
                                  '${_displayPageLabel(sec.startPage)} · ${g.keyPoints.length}条',
                                  style: TextStyle(
                                    fontSize: 10.5,
                                    color: p.inkMuted,
                                  ),
                                ),
                                if (markCnt > 0) ...[
                                  const SizedBox(width: 6),
                                  Container(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 4,
                                      vertical: 1,
                                    ),
                                    decoration: BoxDecoration(
                                      color: p.reviewBg,
                                      borderRadius: BorderRadius.circular(4),
                                    ),
                                    child: Text(
                                      '$markCnt记',
                                      style: TextStyle(
                                        fontSize: 9.5,
                                        fontWeight: FontWeight.w700,
                                        color: p.amberInk,
                                      ),
                                    ),
                                  ),
                                ],
                              ],
                            ),
                          ],
                        ),
                      ),
                    );
                  },
                );
              },
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildFocusedSectionBanner(
    PureReadPalette p, {
    required Color titleInk,
  }) {
    final idx = _groups.indexWhere((g) => g.section.id == _focusedSectionId);
    final secTitle = idx >= 0 ? _groups[idx].section.title : '';
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      decoration: BoxDecoration(
        color: p.reviewBg,
        border: Border(bottom: BorderSide(color: p.amberBorder.withValues(alpha: 0.45))),
      ),
      child: Row(
        children: [
          InkWell(
            onTap: () {
              setState(() {
                _focusedSectionId = null;
                _rebuildCache(force: true);
              });
            },
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.arrow_back_rounded, size: 14, color: p.amberInk),
                const SizedBox(width: 3),
                Text(
                  '全部小节',
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w700,
                    color: p.amberInk,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              secTitle,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w600,
                color: titleInk,
              ),
            ),
          ),
          IconButton(
            tooltip: '上一节',
            visualDensity: VisualDensity.compact,
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints(minWidth: 26, minHeight: 24),
            icon: Icon(Icons.chevron_left_rounded, size: 18, color: p.amberInk),
            onPressed: idx > 0 ? () => _jumpToAdjacentSection(-1) : null,
          ),
          IconButton(
            tooltip: '下一节',
            visualDensity: VisualDensity.compact,
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints(minWidth: 26, minHeight: 24),
            icon: Icon(
              Icons.chevron_right_rounded,
              size: 18,
              color: p.amberInk,
            ),
            onPressed: (idx >= 0 && idx + 1 < _groups.length)
                ? () => _jumpToAdjacentSection(1)
                : null,
          ),
        ],
      ),
    );
  }

  Widget _buildVirtualizedKnowledgeList(
    PureReadPalette p, {
    required bool isDark,
  }) {
    final hasAnyKnowledgePoints = _flatItems.any((e) => e is _KeyPointItem);
    if (!hasAnyKnowledgePoints && !widget.includeCheckPanelFooter) {
      return _buildEmptyState(p);
    }

    // 使用纯虚拟化 ListView.builder：视口外卡片零构建零排版，432+ 条知识点秒开 120Hz 丝滑滚动
    return ListView.builder(
      key: const ValueKey('kp-virtualized-list'),
      controller: _listScrollCtrl,
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 24),
      itemCount: hasAnyKnowledgePoints ? _flatItems.length : _flatItems.length + 1,
      itemBuilder: (context, index) {
        if (!hasAnyKnowledgePoints && index == 0) {
          return _buildEmptyState(p);
        }
        final item = _flatItems[hasAnyKnowledgePoints ? index : index - 1];
        return switch (item) {
          _SectionHeaderItem() => _buildSectionHeaderTile(
            p,
            item,
            isDark: isDark,
          ),
          _KeyPointItem() => RepaintBoundary(
            child: _InteractiveKeyPointCard(
              key: ValueKey('kp-card-${item.section.id}-${item.kpKey}'),
              book: widget.book,
              section: item.section,
              kp: item.kp,
              kpKey: item.kpKey,
              index: item.indexInSection,
              pageLabel: _displayPageLabel(item.kp.page),
              marks: _marksByKpKey[item.kpKey] ?? const [],
              onLocateSource: () => _locateSourceForKeyPoint(item.kp),
              onQuickHighlight: (field, start, end, text, colorHex) =>
                  _saveHighlightMark(
                    section: item.section,
                    kpKey: item.kpKey,
                    targetField: field,
                    startOffset: start,
                    endOffset: end,
                    selectedText: text,
                    colorHex: colorHex,
                  ),
              onOpenNoteDialog: (field, start, end, text, editing) =>
                  _openMarkNoteDialog(
                    section: item.section,
                    kp: item.kp,
                    kpKey: item.kpKey,
                    targetField: field,
                    startOffset: start,
                    endOffset: end,
                    selectedText: text,
                    editing: editing,
                  ),
              onUpdateMarkColor: _updateMarkColor,
              onDeleteMark: _deleteMark,
              onAskAi: (selectedText) => _openInlineAi(
                section: item.section,
                kp: item.kp,
                selectedText: selectedText,
              ),
            ),
          ),
          _PendingHintItem() => Container(
            margin: const EdgeInsets.only(top: 4, bottom: 12),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
            decoration: BoxDecoration(
              color: p.surface,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: p.border),
            ),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    '还有 ${item.pendingCount} 节未提取知识点',
                    style: TextStyle(fontSize: 12.5, color: p.inkSecondary),
                  ),
                ),
                TextButton(
                  onPressed: widget.isBusy
                      ? null
                      : () => widget.onDistillBatch(
                          _freshChapter,
                          onlyPending: true,
                        ),
                  child: Text('补提剩余 ${item.pendingCount} 节'),
                ),
              ],
            ),
          ),
          _CheckPanelFooterItem() => Padding(
            padding: const EdgeInsets.only(top: 10),
            child: ChapterCheckPanel(
              controller: widget.controller,
              book: widget.book,
              chapter: _freshChapter,
              onJumpToPage: (page, quote) {
                widget.onLocateSource(
                  KeyPointSourceLocation(physicalPage: page, quote: quote),
                );
              },
            ),
          ),
        };
      },
    );
  }

  Widget _buildEmptyState(PureReadPalette p) {
    final String msg;
    if (_onlyMarked) {
      msg = '当前筛选下暂无荧光标记或批注。拖动选中任意知识点文字，即可一键荧光高亮或添加批注。';
    } else if (_searchQuery.trim().isNotEmpty) {
      msg = '未找到包含「${_searchQuery.trim()}」的知识点或批注。';
    } else if (_isLeaf) {
      msg = '尚未提取知识点，点击右上角菜单即可开始提取。';
    } else {
      msg = '本章共 ${_summary.totalUnits} 个小节，尚未提取知识点，点击右上角菜单即可一键按节提取。';
    }
    return Container(
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: p.surface,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: p.border),
      ),
      child: Text(
        msg,
        style: TextStyle(fontSize: 13, color: p.inkSecondary, height: 1.55),
      ),
    );
  }

  Widget _buildSectionHeaderTile(
    PureReadPalette p,
    _SectionHeaderItem item, {
    required bool isDark,
  }) {
    final sec = item.section;
    final titleInk = isDark ? const Color(0xFFF8FAFC) : const Color(0xFF090F1D);
    return Container(
      margin: const EdgeInsets.only(top: 6, bottom: 8),
      padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 8),
      decoration: BoxDecoration(
        color: p.surface,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: p.borderStrong),
      ),
      child: Row(
        children: [
          Expanded(
            child: Text(
              sec.title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 13.5,
                fontWeight: FontWeight.w700,
                color: titleInk,
              ),
            ),
          ),
          const SizedBox(width: 8),
          Text(
            '${item.pointCount} 条',
            style: TextStyle(
              fontSize: 11.5,
              fontWeight: FontWeight.w600,
              color: p.inkSecondary,
            ),
          ),
          if (!item.isLegacyParent) ...[
            const SizedBox(width: 8),
            InkWell(
              borderRadius: BorderRadius.circular(6),
              onTap: () => widget.onLocateSource(
                KeyPointSourceLocation(
                  physicalPage: sec.startPage.clamp(1, 999999),
                ),
              ),
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
                decoration: BoxDecoration(
                  color: p.surfaceSubtle,
                  borderRadius: BorderRadius.circular(6),
                  border: Border.all(color: p.border),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      Icons.my_location_rounded,
                      size: 12,
                      color: p.inkSecondary,
                    ),
                    const SizedBox(width: 3),
                    Text(
                      _displayPageLabel(sec.startPage),
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w600,
                        color: titleInk,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// 单张高对比度、可自由拖选划词、支持多色荧光标记、批注、一键原文定位与原界面问 AI 的知识点卡片。
class _InteractiveKeyPointCard extends StatefulWidget {
  const _InteractiveKeyPointCard({
    super.key,
    required this.book,
    required this.section,
    required this.kp,
    required this.kpKey,
    required this.index,
    required this.pageLabel,
    required this.marks,
    required this.onLocateSource,
    required this.onQuickHighlight,
    required this.onOpenNoteDialog,
    required this.onUpdateMarkColor,
    required this.onDeleteMark,
    required this.onAskAi,
  });

  final PureBook book;
  final TocNode section;
  final ChapterKeyPoint kp;
  final String kpKey;
  final int index;
  final String pageLabel;
  final List<KnowledgePointMark> marks;
  final VoidCallback onLocateSource;
  final void Function(
    String field,
    int start,
    int end,
    String text,
    String colorHex,
  )
  onQuickHighlight;
  final void Function(
    String field,
    int start,
    int end,
    String text,
    KnowledgePointMark? editing,
  )
  onOpenNoteDialog;
  final void Function(KnowledgePointMark mark, String colorHex)
  onUpdateMarkColor;
  final ValueChanged<KnowledgePointMark> onDeleteMark;
  final ValueChanged<String> onAskAi;

  @override
  State<_InteractiveKeyPointCard> createState() =>
      _InteractiveKeyPointCardState();
}

class _InteractiveKeyPointCardState extends State<_InteractiveKeyPointCard> {
  String _activeField = '';
  int _selStart = -1;
  int _selEnd = -1;
  String _selText = '';

  bool get _hasActiveSelection =>
      _selText.trim().isNotEmpty && _selStart >= 0 && _selEnd > _selStart;

  void _clearSelectionState() {
    if (!_hasActiveSelection) return;
    setState(() {
      _activeField = '';
      _selStart = -1;
      _selEnd = -1;
      _selText = '';
    });
  }

  void _handleSelectionChanged(
    String field,
    String fullText,
    TextSelection selection,
  ) {
    if (!selection.isValid || selection.isCollapsed) {
      if (_activeField == field && _hasActiveSelection) {
        _clearSelectionState();
      }
      return;
    }
    final s = selection.start.clamp(0, fullText.length);
    final e = selection.end.clamp(0, fullText.length);
    if (e <= s) return;
    final sub = fullText.substring(s, e);
    if (sub.trim().isEmpty) return;
    if (_activeField == field && _selStart == s && _selEnd == e) return;
    setState(() {
      _activeField = field;
      _selStart = s;
      _selEnd = e;
      _selText = sub;
    });
  }

  Widget _buildCustomContextMenu(
    BuildContext context,
    EditableTextState editableTextState, {
    required String field,
    required String fullText,
  }) {
    final sel = editableTextState.textEditingValue.selection;
    final s = sel.isValid ? sel.start.clamp(0, fullText.length) : 0;
    final e = sel.isValid ? sel.end.clamp(0, fullText.length) : 0;
    final selected = e > s ? fullText.substring(s, e) : '';

    final items = <ContextMenuButtonItem>[
      if (selected.trim().isNotEmpty) ...[
        ContextMenuButtonItem(
          label: '荧光标黄',
          onPressed: () {
            ContextMenuController.removeAny();
            widget.onQuickHighlight(
              field,
              s,
              e,
              selected,
              KnowledgePointMark.yellowHex,
            );
            _clearSelectionState();
          },
        ),
        ContextMenuButtonItem(
          label: '荧光标绿',
          onPressed: () {
            ContextMenuController.removeAny();
            widget.onQuickHighlight(
              field,
              s,
              e,
              selected,
              KnowledgePointMark.greenHex,
            );
            _clearSelectionState();
          },
        ),
        ContextMenuButtonItem(
          label: '写批注',
          onPressed: () {
            ContextMenuController.removeAny();
            widget.onOpenNoteDialog(field, s, e, selected, null);
            _clearSelectionState();
          },
        ),
        ContextMenuButtonItem(
          label: '问 AI',
          onPressed: () {
            ContextMenuController.removeAny();
            widget.onAskAi(selected);
            _clearSelectionState();
          },
        ),
      ],
      ...editableTextState.contextMenuButtonItems,
    ];

    return AdaptiveTextSelectionToolbar.buttonItems(
      anchors: editableTextState.contextMenuAnchors,
      buttonItems: items,
    );
  }

  @override
  Widget build(BuildContext context) {
    final p = PureReadPalette.of(context);
    final isDark = Theme.of(context).brightness == Brightness.dark;

    // 显著加深字体对比度（彻底告别发虚浅灰）
    final titleInk = isDark ? const Color(0xFFF8FAFC) : const Color(0xFF090F1D);
    final bodyInk = isDark ? const Color(0xFFE8EEF6) : const Color(0xFF111827);
    final quoteInk = isDark ? const Color(0xFFCBD5E1) : const Color(0xFF273449);

    final titleText = '${widget.index + 1}. ${widget.kp.title}';
    final summaryText = widget.kp.summary;
    final quoteText = widget.kp.quote.isNotEmpty
        ? '原文依据：${widget.kp.quote}'
        : '';

    final titleMarks = [
      for (final m in widget.marks)
        if (m.targetField == 'title') m,
    ];
    final summaryMarks = [
      for (final m in widget.marks)
        if (m.targetField == 'summary') m,
    ];
    final quoteMarks = [
      for (final m in widget.marks)
        if (m.targetField == 'quote') m,
    ];
    final noteMarks = [
      for (final m in widget.marks)
        if (m.hasNote) m,
    ];
    final pureHighlightMarks = [
      for (final m in widget.marks)
        if (m.hasHighlight && !m.hasNote) m,
    ];

    final titleStyle = TextStyle(
      fontSize: 14.5,
      fontWeight: FontWeight.w700,
      color: titleInk,
      height: 1.45,
    );
    final bodyStyle = TextStyle(
      fontSize: 13.8,
      fontWeight: FontWeight.w400,
      color: bodyInk,
      height: 1.68,
    );
    final quoteStyle = TextStyle(
      fontSize: 12.4,
      fontWeight: FontWeight.w500,
      color: quoteInk,
      height: 1.55,
    );

    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.fromLTRB(13, 12, 13, 11),
      decoration: BoxDecoration(
        color: p.surface,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: widget.marks.isNotEmpty
              ? p.amberBorder.withValues(alpha: 0.55)
              : p.borderStrong.withValues(alpha: 0.72),
        ),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: isDark ? 0.16 : 0.035),
            blurRadius: 6,
            offset: const Offset(0, 2),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // 标题行 + 醒目「定位原文」按钮
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: SelectableText.rich(
                  TextSpan(
                    children: buildHighlightedTextSpans(
                      text: titleText,
                      baseStyle: titleStyle,
                      marks: titleMarks,
                      isDark: isDark,
                    ),
                  ),
                  onSelectionChanged: (sel, _) =>
                      _handleSelectionChanged('title', titleText, sel),
                  contextMenuBuilder: (ctx, state) => _buildCustomContextMenu(
                    ctx,
                    state,
                    field: 'title',
                    fullText: titleText,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Tooltip(
                message: '跳转到左侧原书并精准定位高亮对应段落',
                child: InkWell(
                  key: ValueKey('btn-locate-source-${widget.kpKey}'),
                  borderRadius: BorderRadius.circular(7),
                  onTap: widget.onLocateSource,
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 4,
                    ),
                    decoration: BoxDecoration(
                      color: p.reviewBg,
                      borderRadius: BorderRadius.circular(7),
                      border: Border.all(
                        color: p.amberBorder.withValues(alpha: 0.65),
                      ),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          Icons.my_location_rounded,
                          size: 12.5,
                          color: p.amberInk,
                        ),
                        const SizedBox(width: 3),
                        Text(
                          '定位原文 ${widget.pageLabel}',
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w700,
                            color: p.amberInk,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ],
          ),

          // 划词实时浮动工具栏：拖动选中任意文字即刻浮现（4色荧光笔 + 写批注 + 原界面问 AI + 复制）
          if (_hasActiveSelection) ...[
            const SizedBox(height: 8),
            Container(
              key: ValueKey('kp-selection-toolbar-${widget.kpKey}'),
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
              decoration: BoxDecoration(
                color: isDark
                    ? const Color(0xFF1F2937)
                    : const Color(0xFF0F172A),
                borderRadius: BorderRadius.circular(9),
                boxShadow: [
                  BoxShadow(
                    color: Colors.black.withValues(alpha: 0.18),
                    blurRadius: 10,
                    offset: const Offset(0, 3),
                  ),
                ],
              ),
              child: Wrap(
                spacing: 6,
                runSpacing: 6,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  for (final c in KnowledgePointMark.presetColors)
                    Tooltip(
                      message: '荧光标记（${c.label}）',
                      child: GestureDetector(
                        key: ValueKey('btn-hl-${c.hex}'),
                        onTap: () {
                          widget.onQuickHighlight(
                            _activeField,
                            _selStart,
                            _selEnd,
                            _selText,
                            c.hex,
                          );
                          _clearSelectionState();
                        },
                        child: Container(
                          width: 20,
                          height: 20,
                          decoration: BoxDecoration(
                            color: resolveHighlightColor(c.hex, isDark: false),
                            shape: BoxShape.circle,
                            border: Border.all(
                              color: Colors.white.withValues(alpha: 0.85),
                              width: 1.5,
                            ),
                          ),
                        ),
                      ),
                    ),
                  Container(
                    width: 1,
                    height: 14,
                    color: Colors.white.withValues(alpha: 0.22),
                  ),
                  _SelectionActionChip(
                    key: const ValueKey('btn-sel-note'),
                    icon: Icons.edit_note_rounded,
                    label: '批注',
                    onTap: () {
                      final f = _activeField;
                      final s = _selStart;
                      final e = _selEnd;
                      final t = _selText;
                      _clearSelectionState();
                      widget.onOpenNoteDialog(f, s, e, t, null);
                    },
                  ),
                  _SelectionActionChip(
                    key: const ValueKey('btn-sel-ask-ai'),
                    icon: Icons.auto_awesome_rounded,
                    label: '问 AI',
                    highlight: true,
                    onTap: () {
                      final t = _selText;
                      _clearSelectionState();
                      widget.onAskAi(t);
                    },
                  ),
                  _SelectionActionChip(
                    icon: Icons.copy_rounded,
                    label: '复制',
                    onTap: () {
                      Clipboard.setData(ClipboardData(text: _selText));
                      _clearSelectionState();
                      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
                        const SnackBar(
                          content: Text('已复制选中内容'),
                          duration: Duration(seconds: 1),
                        ),
                      );
                    },
                  ),
                  GestureDetector(
                    onTap: _clearSelectionState,
                    child: Icon(
                      Icons.close_rounded,
                      size: 15,
                      color: Colors.white.withValues(alpha: 0.72),
                    ),
                  ),
                ],
              ),
            ),
          ],

          const SizedBox(height: 7),

          // 高对比深色可自由拖选正文摘要
          SelectableText.rich(
            TextSpan(
              children: buildHighlightedTextSpans(
                text: summaryText,
                baseStyle: bodyStyle,
                marks: summaryMarks,
                isDark: isDark,
              ),
            ),
            onSelectionChanged: (sel, _) =>
                _handleSelectionChanged('summary', summaryText, sel),
            contextMenuBuilder: (ctx, state) => _buildCustomContextMenu(
              ctx,
              state,
              field: 'summary',
              fullText: summaryText,
            ),
          ),

          // 原文依据框（同样可自由拖选、荧光与问 AI）
          if (quoteText.isNotEmpty) ...[
            const SizedBox(height: 8),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 6),
              decoration: BoxDecoration(
                color: p.surfaceSubtle.withValues(alpha: 0.85),
                borderRadius: BorderRadius.circular(8),
                border: Border(
                  left: BorderSide(color: p.amberBorder, width: 3),
                ),
              ),
              child: SelectableText.rich(
                TextSpan(
                  children: buildHighlightedTextSpans(
                    text: quoteText,
                    baseStyle: quoteStyle,
                    marks: quoteMarks,
                    isDark: isDark,
                  ),
                ),
                onSelectionChanged: (sel, _) =>
                    _handleSelectionChanged('quote', quoteText, sel),
                contextMenuBuilder: (ctx, state) => _buildCustomContextMenu(
                  ctx,
                  state,
                  field: 'quote',
                  fullText: quoteText,
                ),
              ),
            ),
          ],

          // 已添加的批注便签列表
          if (noteMarks.isNotEmpty) ...[
            const SizedBox(height: 8),
            for (final mark in noteMarks)
              Container(
                margin: const EdgeInsets.only(bottom: 5),
                padding: const EdgeInsets.fromLTRB(9, 6, 6, 6),
                decoration: BoxDecoration(
                  color: resolveHighlightColor(
                    mark.colorHex,
                    isDark: isDark,
                  ).withValues(alpha: isDark ? 0.22 : 0.32),
                  borderRadius: BorderRadius.circular(8),
                  border: Border(
                    left: BorderSide(
                      color: resolveHighlightColor(
                        mark.colorHex,
                        isDark: false,
                      ),
                      width: 3.5,
                    ),
                  ),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          if (mark.selectedText.trim().isNotEmpty)
                            Text(
                              '“${mark.selectedText.trim()}”',
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 11.5,
                                fontWeight: FontWeight.w600,
                                color: quoteInk,
                              ),
                            ),
                          Text(
                            mark.note,
                            style: TextStyle(
                              fontSize: 12.5,
                              color: bodyInk,
                              height: 1.5,
                            ),
                          ),
                        ],
                      ),
                    ),
                    IconButton(
                      tooltip: '编辑批注',
                      visualDensity: VisualDensity.compact,
                      padding: EdgeInsets.zero,
                      constraints: const BoxConstraints(
                        minWidth: 24,
                        minHeight: 24,
                      ),
                      icon: Icon(
                        Icons.edit_outlined,
                        size: 14,
                        color: quoteInk,
                      ),
                      onPressed: () => widget.onOpenNoteDialog(
                        mark.targetField,
                        mark.startOffset,
                        mark.endOffset,
                        mark.selectedText,
                        mark,
                      ),
                    ),
                    IconButton(
                      tooltip: '删除批注',
                      visualDensity: VisualDensity.compact,
                      padding: EdgeInsets.zero,
                      constraints: const BoxConstraints(
                        minWidth: 24,
                        minHeight: 24,
                      ),
                      icon: Icon(
                        Icons.delete_outline_rounded,
                        size: 14,
                        color: p.dangerInk,
                      ),
                      onPressed: () => widget.onDeleteMark(mark),
                    ),
                  ],
                ),
              ),
          ],

          // 纯荧光高亮快捷管理胶囊（点击可加批注、换色或清除荧光）
          if (pureHighlightMarks.isNotEmpty) ...[
            const SizedBox(height: 6),
            Wrap(
              spacing: 5,
              runSpacing: 4,
              children: [
                for (final mark in pureHighlightMarks)
                  PopupMenuButton<String>(
                    tooltip: '管理此荧光标记',
                    onSelected: (act) {
                      if (act == 'note') {
                        widget.onOpenNoteDialog(
                          mark.targetField,
                          mark.startOffset,
                          mark.endOffset,
                          mark.selectedText,
                          mark,
                        );
                      } else if (act == 'delete') {
                        widget.onDeleteMark(mark);
                      } else if (act.startsWith('color:')) {
                        widget.onUpdateMarkColor(mark, act.substring(6));
                      }
                    },
                    itemBuilder: (_) => [
                      const PopupMenuItem(value: 'note', child: Text('为此荧光添加批注')),
                      for (final c in KnowledgePointMark.presetColors)
                        PopupMenuItem(
                          value: 'color:${c.hex}',
                          child: Row(
                            children: [
                              Container(
                                width: 12,
                                height: 12,
                                decoration: BoxDecoration(
                                  color: resolveHighlightColor(
                                    c.hex,
                                    isDark: false,
                                  ),
                                  shape: BoxShape.circle,
                                ),
                              ),
                              const SizedBox(width: 8),
                              Text('换为${c.label}'),
                            ],
                          ),
                        ),
                      const PopupMenuItem(value: 'delete', child: Text('取消荧光标记')),
                    ],
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 2,
                      ),
                      decoration: BoxDecoration(
                        color: resolveHighlightColor(
                          mark.colorHex,
                          isDark: isDark,
                        ).withValues(alpha: isDark ? 0.32 : 0.65),
                        borderRadius: BorderRadius.circular(5),
                        border: Border.all(color: p.border),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.border_color_rounded,
                            size: 10.5,
                            color: titleInk,
                          ),
                          const SizedBox(width: 3),
                          ConstrainedBox(
                            constraints: const BoxConstraints(maxWidth: 140),
                            child: Text(
                              mark.selectedText.trim(),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 10.5,
                                fontWeight: FontWeight.w600,
                                color: titleInk,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
              ],
            ),
          ],

          const SizedBox(height: 8),

          // 底部标签 + 卡片快捷操作（整条问 AI / 写批注）
          Row(
            children: [
              Expanded(
                child: Wrap(
                  spacing: 5,
                  runSpacing: 4,
                  children: [
                    for (final tag in widget.kp.tags.take(4))
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: p.surfaceSubtle,
                          borderRadius: BorderRadius.circular(5),
                          border: Border.all(color: p.border),
                        ),
                        child: Text(
                          tag,
                          style: TextStyle(
                            fontSize: 10.5,
                            fontWeight: FontWeight.w500,
                            color: quoteInk,
                          ),
                        ),
                      ),
                  ],
                ),
              ),
              const SizedBox(width: 6),
              InkWell(
                key: ValueKey('btn-card-note-${widget.kpKey}'),
                borderRadius: BorderRadius.circular(6),
                onTap: () => widget.onOpenNoteDialog('card', -1, -1, '', null),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 6,
                    vertical: 3,
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        Icons.edit_note_rounded,
                        size: 14,
                        color: quoteInk,
                      ),
                      const SizedBox(width: 2),
                      Text(
                        '批注',
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                          color: quoteInk,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              InkWell(
                key: ValueKey('btn-card-ask-ai-${widget.kpKey}'),
                borderRadius: BorderRadius.circular(6),
                onTap: () => widget.onAskAi(
                  '${widget.kp.title}\n${widget.kp.summary}'
                  '${widget.kp.quote.isNotEmpty ? '\n原文依据：${widget.kp.quote}' : ''}',
                ),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 6,
                    vertical: 3,
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        Icons.auto_awesome_rounded,
                        size: 13,
                        color: p.amberInk,
                      ),
                      const SizedBox(width: 2),
                      Text(
                        '问AI',
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w700,
                          color: p.amberInk,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _SelectionActionChip extends StatelessWidget {
  const _SelectionActionChip({
    super.key,
    required this.icon,
    required this.label,
    required this.onTap,
    this.highlight = false,
  });

  final IconData icon;
  final String label;
  final VoidCallback onTap;
  final bool highlight;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      borderRadius: BorderRadius.circular(6),
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
        decoration: BoxDecoration(
          color: highlight
              ? const Color(0xFFF59E0B)
              : Colors.white.withValues(alpha: 0.14),
          borderRadius: BorderRadius.circular(6),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              icon,
              size: 13,
              color: highlight ? const Color(0xFF0F172A) : Colors.white,
            ),
            const SizedBox(width: 3),
            Text(
              label,
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w700,
                color: highlight ? const Color(0xFF0F172A) : Colors.white,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _KpMarkNoteDialog extends StatefulWidget {
  const _KpMarkNoteDialog({
    required this.title,
    required this.kpTitle,
    required this.previewQuote,
    required this.initialNote,
    required this.initialColorHex,
  });

  final String title;
  final String kpTitle;
  final String previewQuote;
  final String initialNote;
  final String initialColorHex;

  @override
  State<_KpMarkNoteDialog> createState() => _KpMarkNoteDialogState();
}

class _KpMarkNoteDialogState extends State<_KpMarkNoteDialog> {
  late final TextEditingController _noteCtrl;
  late String _chosenColor;

  @override
  void initState() {
    super.initState();
    _noteCtrl = TextEditingController(text: widget.initialNote);
    _chosenColor = widget.initialColorHex;
  }

  @override
  void dispose() {
    _noteCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final p = PureReadPalette.of(context);
    return AlertDialog(
      title: Text(
        widget.title,
        style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
      ),
      content: SizedBox(
        width: 420,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              widget.kpTitle,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w600,
                color: p.ink,
              ),
            ),
            if (widget.previewQuote.isNotEmpty) ...[
              const SizedBox(height: 8),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.symmetric(
                  horizontal: 9,
                  vertical: 6,
                ),
                decoration: BoxDecoration(
                  color: resolveHighlightColor(
                    _chosenColor,
                    isDark: Theme.of(context).brightness == Brightness.dark,
                  ).withValues(alpha: 0.48),
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: p.border),
                ),
                child: Text(
                  '“${widget.previewQuote}”',
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12,
                    color: p.ink,
                    height: 1.45,
                  ),
                ),
              ),
            ],
            const SizedBox(height: 10),
            Row(
              children: [
                Text(
                  '荧光色：',
                  style: TextStyle(fontSize: 12, color: p.inkSecondary),
                ),
                const SizedBox(width: 6),
                for (final c in KnowledgePointMark.presetColors)
                  Padding(
                    padding: const EdgeInsets.only(right: 8),
                    child: GestureDetector(
                      onTap: () => setState(() => _chosenColor = c.hex),
                      child: Tooltip(
                        message: c.label,
                        child: Container(
                          width: 22,
                          height: 22,
                          decoration: BoxDecoration(
                            color: resolveHighlightColor(
                              c.hex,
                              isDark: false,
                            ),
                            shape: BoxShape.circle,
                            border: Border.all(
                              color: _chosenColor == c.hex
                                  ? p.ink
                                  : p.borderStrong,
                              width: _chosenColor == c.hex ? 2.2 : 1,
                            ),
                          ),
                          child: _chosenColor == c.hex
                              ? const Icon(
                                  Icons.check_rounded,
                                  size: 13,
                                  color: Color(0xFF0F172A),
                                )
                              : null,
                        ),
                      ),
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 10),
            TextField(
              key: const ValueKey('kp-mark-note-input'),
              controller: _noteCtrl,
              autofocus: true,
              minLines: 3,
              maxLines: 6,
              decoration: const InputDecoration(
                hintText: '写下你的理解、记忆口诀、易错提醒或批注…',
                border: OutlineInputBorder(),
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          key: const ValueKey('btn-save-kp-mark-note'),
          onPressed: () {
            Navigator.of(context).pop((
              note: _noteCtrl.text.trim(),
              colorHex: _chosenColor,
            ));
          },
          child: const Text('保存'),
        ),
      ],
    );
  }
}
