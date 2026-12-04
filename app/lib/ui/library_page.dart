import 'dart:async';
import 'dart:io';
import 'dart:ui' show PointerDeviceKind;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;

import '../data/models.dart';
import '../indexing/book_indexer.dart';
import '../state/pureread_controller.dart';
import '../sync/cloud/cloud_drive_models.dart';
import '../sync/prpak_codec.dart';
import '../theme/pureread_theme.dart';
import 'chapter_check_panel.dart';
import 'library_space_switcher.dart';
import 'liquid_glass.dart';
import 'motion_primitives.dart';
import 'pdf_evidence_viewer.dart';
import 'reader_inline_ai_panel.dart';
import 'reader_knowledge_panel.dart';
import 'resizable_split_pane.dart';

/// 目录折叠树展示项（支持按 `parentId` 优先、无 `parentId` 时按 `level` 兜底归属）。
class TocTreeItem {
  const TocTreeItem({
    required this.node,
    required this.depth,
    required this.children,
  });

  final TocNode node;
  final int depth;
  final List<TocTreeItem> children;

  bool get hasChildren => children.isNotEmpty;
}

/// 轻量文库回退调度器：供 [PureReadShell] 在不使用 GlobalKey 的前提下，
/// 安全触发当前挂载中的 [LibraryPage] 执行逐级回退，并查询是否存在子层级。
class LibraryBackDispatcher {
  bool Function()? _handler;
  bool Function()? _canBackQuery;

  void attach(
    bool Function() handler, {
    bool Function()? canBackQuery,
  }) {
    _handler = handler;
    _canBackQuery = canBackQuery;
  }

  void detach(bool Function() handler) {
    if (_handler == handler) {
      _handler = null;
      _canBackQuery = null;
    }
  }

  bool get canNavigateBack => _canBackQuery?.call() ?? false;

  bool dispatchBack() => _handler?.call() ?? false;
}

/// 四级专业文库工作台：
/// - 分类首页：打开文库先看到全部书籍分类（文件夹视图），支持一键新建/编辑/删除分类，点进分类查看该分类下的书
/// - 分类书架页：展示当前分类下的全部书籍，支持导入 PDF、导入归档及将书本移动到其他分类
/// - 书籍目录与知识点页：清晰呈现「① 提取目录 → ② 提取知识点」两步主流程，支持按目录单章或批量提取知识点并速览
/// - 原文精读页：紧凑单行顶栏 + 0px 沉浸全屏阅读 + 知识点与复盘对照
class LibraryPage extends StatefulWidget {
  const LibraryPage({
    super.key,
    required this.controller,
    this.initialBookId,
    this.initialChapterId,
    this.initialPage,
    this.onReturnToPreviousView,
    this.onOpenSettings,
    this.onSwitchSpace,
    this.onOpenAi,
    this.enteredFromExternalJump = false,
    this.manageSystemBack = true,
    this.backDispatcher,
  });

  final PureReadController controller;
  final String? initialBookId;
  final String? initialChapterId;
  final int? initialPage;

  /// 在书架根页点击返回，或从主工作台直跳阅读页点击返回时触发。
  final VoidCallback? onReturnToPreviousView;

  /// 可选跳转至设置页（用于在文库一键触发网盘同步但尚未配置网盘时直达配置，及主页右上角设置小圆圈）。
  final VoidCallback? onOpenSettings;

  /// 当作为双阅读库主页承载时传入：顶栏左侧展示「专业 / 娱乐」液态玻璃切换胶囊。
  final ValueChanged<LibrarySpace>? onSwitchSpace;

  /// 当作为双阅读库主页承载时传入：顶栏右上角展示「AI 助手」透明玻璃小圆圈。
  final VoidCallback? onOpenAi;

  /// 是否由检索工作台直接跳转进入某本书/章节；为 true 时在阅读页点击返回可直接回到原视图。
  final bool enteredFromExternalJump;

  /// 是否由本组件自身挂接 [PopScope]；当外层 [PureReadShell] 统一拦截系统返回键时应传 false。
  final bool manageSystemBack;

  /// 可选外部回退调度器，供 [PureReadShell] 在拦截系统返回键时通知文库逐级回退。
  final LibraryBackDispatcher? backDispatcher;

  @override
  State<LibraryPage> createState() => LibraryPageState();
}

class LibraryPageState extends State<LibraryPage> {
  /// 当前进入的文库分类 ID（null 表示处于文库一级「分类列表页」）。
  String? _selectedCategoryId;
  String? _selectedBookId;
  String? _selectedChapterId;
  int _activePhysicalPage = 1;
  String _activeQuote = '';
  String _activeParagraphId = '';
  List<NormalizedBBox> _activeHighlightBBoxes = const [];

  StreamSubscription<KnowledgeExtractionEvent>? _extractionEventSub;
  StreamSubscription<({String bookId, int page, String chapterId})>?
  _remoteJumpSub;
  Timer? _readProgressDebounceTimer;
  ({String bookId, int page, String chapterId})? _pendingReadProgress;
  bool _applyingRemoteJump = false;
  String _level4MobileTab = 'pdf'; // 'pdf' | 'points' | 'check'
  bool _immersiveReader = false;

  /// 目录树展开状态：默认仅展示「章」而收起「节」，展开后才显示下属「节」。
  String? _tocTreeBookId;
  final Set<String> _expandedTocIds = <String>{};

  static final RegExp _partHeadingRe = RegExp(
    r'^(?:第\s*[一二三四五六七八九十百千万零〇两\d]+\s*[篇编部]|(?:上|中|下)\s*篇|part\s+[ivx\d]+)(?:[\s:：\-—\.]|$)',
    caseSensitive: false,
  );

  /// 用户从外部直跳进阅读页后，若主动点击「全书目录」进入文库内部浏览，则转为常规逐级回退。
  bool _browsedIntoLibrary = false;

  late final PdfEvidenceViewerController _pdfReaderCtrl;
  final ValueNotifier<ReaderAiContext?> _readerAiRequest =
      ValueNotifier<ReaderAiContext?>(null);

  /// 当前是否处于文库内部子层级或沉浸状态。
  bool get canNavigateBack =>
      _immersiveReader ||
      _selectedChapterId != null ||
      _selectedBookId != null ||
      _selectedCategoryId != null;

  /// 当前是否处于章节阅读视图。
  bool get isReadingChapter =>
      _selectedBookId != null && _selectedChapterId != null;

  /// 当前是否处于沉浸式全屏阅读模式。
  bool get isImmersiveReader => _immersiveReader;

  bool get _isBusy => widget.controller.isLibraryTaskBusy;

  @override
  void initState() {
    super.initState();
    _pdfReaderCtrl = PdfEvidenceViewerController(
      initialPhysicalPage: widget.initialPage ?? 1,
    );
    _pdfReaderCtrl.addListener(_onPdfReaderChanged);
    widget.backDispatcher?.attach(
      handleBack,
      canBackQuery: () => canNavigateBack,
    );
    _applyInitialJump();
    widget.controller.addListener(_onChanged);
    _extractionEventSub = widget.controller.extractionEvents.listen(
      _onExtractionEvent,
    );
    _remoteJumpSub = widget.controller.remoteReadingJumpEvents.listen(
      _onRemoteReadingJump,
    );
  }

  @override
  void didUpdateWidget(LibraryPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.backDispatcher != widget.backDispatcher) {
      oldWidget.backDispatcher?.detach(handleBack);
      widget.backDispatcher?.attach(
      handleBack,
      canBackQuery: () => canNavigateBack,
    );
    }
    if (oldWidget.initialBookId != widget.initialBookId ||
        oldWidget.initialChapterId != widget.initialChapterId ||
        oldWidget.initialPage != widget.initialPage ||
        oldWidget.enteredFromExternalJump != widget.enteredFromExternalJump) {
      _applyInitialJump();
    }
  }

  void _applyInitialJump() {
    if (widget.initialBookId != null && widget.initialBookId!.isNotEmpty) {
      final book = widget.controller.db.getBook(widget.initialBookId!);
      if (book != null) {
        _selectedCategoryId = book.categoryId.isNotEmpty ? book.categoryId : null;
        _selectedBookId = book.id;
        _selectedChapterId =
            (widget.initialChapterId != null &&
                widget.initialChapterId!.isNotEmpty)
            ? widget.initialChapterId
            : null;
        _activePhysicalPage = (widget.initialPage ?? 1).clamp(1, 999999);
        _activeQuote = '';
        _level4MobileTab = 'pdf';
        _immersiveReader = false;
        _browsedIntoLibrary = false;
        _pdfReaderCtrl.setFindBarVisible(false);
        _pdfReaderCtrl.setAnnotationsVisible(false);
        _pdfReaderCtrl.updatePageInfo(
          _activePhysicalPage,
          totalPages: book.totalPages,
        );
      }
    }
  }

  @override
  void dispose() {
    // 返回主页或切页绝不取消后台知识点提炼，任务生命周期由 PureReadController 全局持有。
    widget.controller.removeListener(_onChanged);
    _flushPendingReadProgress(duringDispose: true);
    _readProgressDebounceTimer?.cancel();
    unawaited(_remoteJumpSub?.cancel());
    unawaited(_extractionEventSub?.cancel());
    widget.backDispatcher?.detach(handleBack);
    _pdfReaderCtrl.removeListener(_onPdfReaderChanged);
    _pdfReaderCtrl.dispose();
    _readerAiRequest.dispose();
    super.dispose();
  }

  void _onExtractionEvent(KnowledgeExtractionEvent event) {
    if (!mounted || !event.tryConsume()) return;
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger == null) return;
    SnackBarAction? retryAction;
    if (event.canRetrySingle) {
      retryAction = SnackBarAction(
        label: '重试',
        onPressed: () {
          final book = widget.controller.db.getBook(event.retryBookId!);
          final chapter = widget.controller.db.getTocNode(
            event.retryChapterId!,
          );
          if (book != null && chapter != null) {
            unawaited(
              widget.controller.startSingleChapterExtraction(
                book: book,
                chapter: chapter,
                overrideModelId: event.retryOverrideModelId,
              ),
            );
          }
        },
      );
    }
    messenger.showSnackBar(
      SnackBar(
        duration: Duration(seconds: event.durationSeconds),
        content: Text(event.message),
        action: retryAction,
      ),
    );
  }

  void _onChanged() {
    if (mounted) setState(() {});
  }

  /// 通用下拉刷新：刷新内置 Tailscale 节点状态，并触发快轨元数据云同步（大文件走后台慢轨，绝不阻塞刷新转圈）。
  Future<void> _handlePullToRefresh() async {
    void showRefreshSnack(
      String text, {
      Duration duration = const Duration(seconds: 2),
    }) {
      if (!mounted) return;
      final messenger = ScaffoldMessenger.maybeOf(context);
      if (messenger == null) return;
      messenger
        ..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(duration: duration, content: Text(text)));
    }

    widget.controller.tsnet.refreshStatus();
    final mgr = widget.controller.cloudSync;
    if (mgr.isActiveProviderConfigured) {
      if (mgr.isSyncing) {
        widget.controller.notifyDataChanged();
        showRefreshSnack(
          '后台同步进行中，书库已刷新',
          duration: const Duration(milliseconds: 1500),
        );
        return;
      }
      try {
        final report = await mgr
            .syncNow(
              mode: CloudSyncMode.bidirectional,
              waitForPdfTransfers: false,
            )
            .timeout(const Duration(seconds: 12));
        widget.controller.notifyDataChanged();
        showRefreshSnack('同步完成：${report.toConciseSummary()}');
        return;
      } on TimeoutException {
        mgr.cancelSync();
        widget.controller.notifyDataChanged();
        showRefreshSnack('云同步连接超时，已结束刷新（请检查网络或 PureCloud 状态）');
        return;
      } catch (err) {
        showRefreshSnack('同步失败：${_cleanErrorText(err)}');
        return;
      }
    }
    widget.controller.notifyDataChanged();
    showRefreshSnack(
      '已刷新',
      duration: const Duration(milliseconds: 1400),
    );
  }

  Widget _wrapPullToRefresh(
    PureReadPalette p, {
    required Key refreshKey,
    required Widget child,
  }) {
    return ScrollConfiguration(
      behavior: ScrollConfiguration.of(context).copyWith(
        dragDevices: const {
          PointerDeviceKind.touch,
          PointerDeviceKind.mouse,
          PointerDeviceKind.trackpad,
          PointerDeviceKind.stylus,
          PointerDeviceKind.unknown,
        },
      ),
      child: RefreshIndicator(
        key: refreshKey,
        color: p.ink,
        backgroundColor: p.surface,
        onRefresh: _handlePullToRefresh,
        child: child,
      ),
    );
  }

  void _onPdfReaderChanged() {
    if (!mounted) return;
    if (_activePhysicalPage != _pdfReaderCtrl.currentPhysicalPage) {
      _activePhysicalPage = _pdfReaderCtrl.currentPhysicalPage;
      if (!_applyingRemoteJump &&
          _selectedBookId != null &&
          _selectedBookId!.isNotEmpty) {
        _scheduleReadingProgressSave(
          bookId: _selectedBookId!,
          physicalPage: _activePhysicalPage,
          chapterId: _selectedChapterId ?? '',
        );
      }
    }
    // 页码/工具条高亮由阅读顶栏的 ListenableBuilder 局部刷新，避免滑动翻页触发整树重建。
  }

  void _scheduleReadingProgressSave({
    required String bookId,
    required int physicalPage,
    required String chapterId,
  }) {
    _pendingReadProgress = (
      bookId: bookId,
      page: physicalPage,
      chapterId: chapterId,
    );
    _readProgressDebounceTimer?.cancel();
    // 1.2s 防抖写入 books 阅读进度列与全局最近阅读元信息，并驱动自动云同步
    _readProgressDebounceTimer = Timer(
      const Duration(milliseconds: 1200),
      _flushPendingReadProgress,
    );
  }

  void _flushPendingReadProgress({bool duringDispose = false}) {
    _readProgressDebounceTimer?.cancel();
    _readProgressDebounceTimer = null;
    final pending = _pendingReadProgress;
    if (pending == null) return;
    _pendingReadProgress = null;

    var resolvedChapterId = pending.chapterId;
    if (resolvedChapterId.isNotEmpty) {
      final curNode = widget.controller.db.getTocNode(resolvedChapterId);
      if (curNode != null &&
          (pending.page < curNode.startPage || pending.page > curNode.endPage)) {
        resolvedChapterId = '';
      }
    }
    if (duringDispose) {
      // 在组件 unmount 阶段仅静默持久化数据库与安排防抖同步，禁止同步触发 notifyListeners 干扰树卸载
      widget.controller.db.updateBookReadingProgress(
        bookId: pending.bookId,
        physicalPage: pending.page,
        chapterId: resolvedChapterId,
        updateGlobalLastActive: true,
      );
      widget.controller.cloudSync.scheduleAutoSyncIfEnabled();
      return;
    }
    widget.controller.recordReadingProgress(
      bookId: pending.bookId,
      physicalPage: pending.page,
      chapterId: resolvedChapterId,
    );
  }

  void _onRemoteReadingJump(
    ({String bookId, int page, String chapterId}) event,
  ) {
    if (!mounted) return;
    if (_selectedBookId != event.bookId || !isReadingChapter) return;
    if (_pdfReaderCtrl.currentPhysicalPage == event.page) return;

    _readProgressDebounceTimer?.cancel();
    _pendingReadProgress = null;
    _applyingRemoteJump = true;
    try {
      setState(() {
        _activePhysicalPage = event.page;
        if (event.chapterId.isNotEmpty &&
            widget.controller.db.getTocNode(event.chapterId) != null) {
          _selectedChapterId = event.chapterId;
        }
      });
      _pdfReaderCtrl.jumpToPhysicalPage(event.page);
    } finally {
      _applyingRemoteJump = false;
    }
  }

  /// 执行逐级回退逻辑；返回 true 表示已在文库内消费该回退动作，返回 false 表示已在书架根页应回到主工作台。
  bool handleBack() {
    _flushPendingReadProgress();
    if (_immersiveReader) {
      setState(() => _immersiveReader = false);
      return true;
    }

    if (isReadingChapter &&
        (_pdfReaderCtrl.showFindBar || _pdfReaderCtrl.showAnnotations)) {
      _pdfReaderCtrl.setFindBarVisible(false);
      _pdfReaderCtrl.setAnnotationsVisible(false);
      return true;
    }

    if (widget.enteredFromExternalJump &&
        !_browsedIntoLibrary &&
        widget.onReturnToPreviousView != null) {
      setState(() {
        _immersiveReader = false;
        _activeQuote = '';
      });
      widget.onReturnToPreviousView!.call();
      return true;
    }

    // 原文阅读 -> 书籍目录
    if (_selectedChapterId != null) {
      setState(() {
        _selectedChapterId = null;
        _immersiveReader = false;
        _activeQuote = '';
        _activeParagraphId = '';
        _activeHighlightBBoxes = const [];
      });
      _pdfReaderCtrl.setFindBarVisible(false);
      _pdfReaderCtrl.setAnnotationsVisible(false);
      return true;
    }

    // 书籍目录 -> 分类书架
    if (_selectedBookId != null) {
      setState(() {
        _selectedBookId = null;
        _immersiveReader = false;
      });
      return true;
    }

    // 分类书架 -> 文库分类页
    if (_selectedCategoryId != null) {
      setState(() {
        _selectedCategoryId = null;
        _immersiveReader = false;
      });
      return true;
    }

    return false;
  }

  void _handleTopBarBack() {
    final consumed = handleBack();
    if (!consumed) {
      widget.onReturnToPreviousView?.call();
    }
  }

  void _openBookTocFromReader() {
    setState(() {
      _browsedIntoLibrary = true;
      _selectedChapterId = null;
      _immersiveReader = false;
      _activeQuote = '';
      _activeParagraphId = '';
      _activeHighlightBBoxes = const [];
    });
    _pdfReaderCtrl.setFindBarVisible(false);
    _pdfReaderCtrl.setAnnotationsVisible(false);
  }

  void _toggleImmersiveReader() {
    setState(() {
      _immersiveReader = !_immersiveReader;
      if (_immersiveReader) {
        _pdfReaderCtrl.setFindBarVisible(false);
        _pdfReaderCtrl.setAnnotationsVisible(false);
      }
    });
  }

  void _exitImmersiveReader() {
    if (!_immersiveReader) return;
    setState(() => _immersiveReader = false);
  }

  /// 统一页码偏移格式化：严格与 `logicalPage = physicalPage - pageOffset` 保持同号。
  static String formatPageOffset(int offset) {
    if (offset > 0) return '+$offset';
    return '$offset';
  }

  static String _displayPageLabel(PureBook book, int physicalPage) {
    final logical = book.toLogicalPage(physicalPage);
    return (book.pageOffset != 0 && logical > 0)
        ? 'P.$logical'
        : 'P.$physicalPage';
  }

  /// 提取本书用于知识点提取与统计的「章级」目标列表：
  /// 统一复用 [BookIndexer.resolveChapterGroups]，确保全书统计与批量提取逻辑一致。
  static List<TocNode> resolveChapterTargets(List<TocNode> nodes) =>
      BookIndexer.resolveChapterGroups(nodes);

  static bool _hasSubsections(
    List<TocNode> nodes,
    List<TocNode> chapterTargets,
    NodeKnowledgeSummary bookSummary,
  ) {
    if (bookSummary.totalUnits > chapterTargets.length) return true;
    return chapterTargets.any((c) => !BookIndexer.isLeafTocNode(c, nodes));
  }

  static String _cleanErrorText(Object error) =>
      PureReadController.cleanTaskErrorText(error);

  LibraryCategory _ensureFallbackCategory(List<LibraryCategory> categories) {
    if (_selectedCategoryId != null) {
      final matched = categories
          .where((c) => c.id == _selectedCategoryId)
          .firstOrNull;
      if (matched != null) return matched;
    }
    if (categories.isNotEmpty) return categories.first;
    final fallback = LibraryCategory(
      id: 'cat_default',
      name: '专业文库',
      discipline: '通用专业',
      createdAt: DateTime.now().toUtc(),
    );
    widget.controller.db.upsertCategory(fallback);
    return fallback;
  }

  Future<LibraryCategory?> _createCategoryDialog({
    bool enterAfterCreate = false,
  }) async {
    final result = await showDialog<({String name, String discipline})>(
      context: context,
      builder: (_) => const _CategoryEditorDialog(),
    );
    if (result != null && result.name.isNotEmpty && mounted) {
      final existing = widget.controller.db.listCategories(
        space: LibrarySpace.professional,
      );
      final nextOrder = existing.isEmpty
          ? 0
          : existing
                    .map((c) => c.sortOrder)
                    .reduce((a, b) => a > b ? a : b) +
                1;
      final now = DateTime.now().toUtc();
      final cat = LibraryCategory(
        id: 'cat_${now.microsecondsSinceEpoch}',
        name: result.name,
        discipline: result.discipline.isEmpty ? '通用学术' : result.discipline,
        librarySpace: LibrarySpace.professional,
        sortOrder: nextOrder,
        createdAt: now,
      );
      widget.controller.db.upsertCategory(cat);
      if (enterAfterCreate) {
        setState(() {
          _selectedCategoryId = cat.id;
          _selectedBookId = null;
          _selectedChapterId = null;
        });
      }
      widget.controller.notifyDataChanged();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('已创建分类「${cat.name}」')),
        );
      }
      return cat;
    }
    return null;
  }

  Future<void> _editCategoryDialog(LibraryCategory category) async {
    final result = await showDialog<({String name, String discipline})>(
      context: context,
      builder: (_) => _CategoryEditorDialog(
        initialName: category.name,
        initialDiscipline: category.discipline,
        isEditing: true,
      ),
    );
    if (result != null && result.name.isNotEmpty && mounted) {
      final updated = LibraryCategory(
        id: category.id,
        name: result.name,
        discipline: result.discipline.isEmpty ? '通用学术' : result.discipline,
        sortOrder: category.sortOrder,
        createdAt: category.createdAt,
      );
      widget.controller.db.upsertCategory(updated);
      widget.controller.notifyDataChanged();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('已更新分类「${updated.name}」')),
        );
      }
    }
  }

  Future<void> _confirmDeleteCategory(
    LibraryCategory category,
    int bookCount,
  ) async {
    final categories = widget.controller.db.listCategories(
      space: LibrarySpace.professional,
    );
    if (categories.length <= 1) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('至少需保留一个文库分类')),
      );
      return;
    }
    final fallbackTarget = categories.firstWhere(
      (c) => c.id != category.id && c.id == 'cat_default',
      orElse: () => categories.firstWhere((c) => c.id != category.id),
    );
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('删除分类'),
        content: Text(
          bookCount > 0
              ? '确定删除分类「${category.name}」吗？其中的 $bookCount 本书会自动移至「${fallbackTarget.name}」，不会丢失数据。'
              : '确定删除空分类「${category.name}」吗？',
          style: const TextStyle(fontSize: 13.5, height: 1.5),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (ok == true && mounted) {
      final deleted = widget.controller.db.deleteCategory(category.id);
      if (deleted) {
        if (_selectedCategoryId == category.id) {
          setState(() {
            _selectedCategoryId = null;
            _selectedBookId = null;
            _selectedChapterId = null;
          });
        }
        widget.controller.notifyDataChanged();
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('已删除分类「${category.name}」')),
          );
        }
      }
    }
  }

  Future<void> _importPdfFromCategoryRoot(
    List<LibraryCategory> categories,
  ) async {
    if (categories.length <= 1) {
      await _importPdfBook(_ensureFallbackCategory(categories));
      return;
    }
    final picked = await _showCategoryPickerSheet(
      title: '导入到哪个分类',
      categories: categories,
    );
    if (picked == null || !mounted) return;
    await _importPdfBook(picked);
  }

  Future<void> _moveBookCategorySheet(PureBook book) async {
    final categories = widget.controller.db.listCategories(
      space: LibrarySpace.professional,
    );
    final picked = await _showCategoryPickerSheet(
      title: '移动《${book.title}》到分类',
      categories: categories,
      currentCategoryId: book.categoryId,
      allowCreateNew: true,
    );
    if (picked == null || !mounted) return;
    if (picked.id == book.categoryId) return;
    widget.controller.db.updateBookCategory(book.id, picked.id);
    widget.controller.notifyDataChanged();
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('已将《${book.title}》移至「${picked.name}」')),
      );
    }
  }

  Future<LibraryCategory?> _showCategoryPickerSheet({
    required String title,
    required List<LibraryCategory> categories,
    String? currentCategoryId,
    bool allowCreateNew = false,
  }) async {
    final p = PureReadPalette.of(context);
    final counts = widget.controller.db.countBooksByCategory(
      space: LibrarySpace.professional,
    );
    final selected = await showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      barrierColor: Colors.black.withValues(alpha: 0.22),
      builder: (sheetCtx) => SafeArea(
        top: false,
        child: Center(
          widthFactor: 1,
          heightFactor: 1,
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxWidth: 440,
              maxHeight: MediaQuery.of(sheetCtx).size.height * 0.72,
            ),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
              child: LiquidGlassSurface(
                key: const ValueKey('category-picker-sheet'),
                tier: LiquidGlassTier.prominent,
                enableShaderRefraction: false,
                borderRadius: BorderRadius.circular(24),
                tintOverride: p.surface.withValues(alpha: 0.96),
                padding: const EdgeInsets.fromLTRB(16, 10, 16, 16),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Center(
                      child: Container(
                        width: 36,
                        height: 4,
                        margin: const EdgeInsets.only(bottom: 10),
                        decoration: BoxDecoration(
                          color: p.borderStrong,
                          borderRadius: BorderRadius.circular(999),
                        ),
                      ),
                    ),
                    Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 15.5,
                        fontWeight: FontWeight.w600,
                        color: p.ink,
                      ),
                    ),
                    const SizedBox(height: 10),
                    Flexible(
                      child: ListView.separated(
                        shrinkWrap: true,
                        itemCount: categories.length,
                        separatorBuilder: (_, _) => const SizedBox(height: 6),
                        itemBuilder: (_, idx) {
                          final cat = categories[idx];
                          final isCurrent = cat.id == currentCategoryId;
                          final count = counts[cat.id] ?? 0;
                          return Material(
                            color: isCurrent
                                ? p.accentSoft.withValues(alpha: 0.72)
                                : p.surfaceSubtle.withValues(alpha: 0.5),
                            borderRadius: BorderRadius.circular(12),
                            child: InkWell(
                              key: ValueKey('pick-category-${cat.id}'),
                              borderRadius: BorderRadius.circular(12),
                              splashColor: Colors.transparent,
                              onTap: () => Navigator.of(sheetCtx).pop(cat.id),
                              child: Padding(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 12,
                                  vertical: 10,
                                ),
                                child: Row(
                                  children: [
                                    Icon(
                                      isCurrent
                                          ? Icons.folder_rounded
                                          : Icons.folder_outlined,
                                      size: 18,
                                      color: isCurrent ? p.ink : p.inkSecondary,
                                    ),
                                    const SizedBox(width: 10),
                                    Expanded(
                                      child: Text(
                                        cat.name,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: 13.5,
                                          fontWeight: isCurrent
                                              ? FontWeight.w600
                                              : FontWeight.w500,
                                          color: p.ink,
                                        ),
                                      ),
                                    ),
                                    Text(
                                      '$count 本',
                                      style: TextStyle(
                                        fontSize: 11.5,
                                        color: p.inkMuted,
                                      ),
                                    ),
                                    if (isCurrent) ...[
                                      const SizedBox(width: 6),
                                      Icon(
                                        Icons.check_rounded,
                                        size: 16,
                                        color: p.ink,
                                      ),
                                    ],
                                  ],
                                ),
                              ),
                            ),
                          );
                        },
                      ),
                    ),
                    if (allowCreateNew) ...[
                      const SizedBox(height: 10),
                      OutlinedButton.icon(
                        key: const ValueKey('btn-picker-new-category'),
                        onPressed: () => Navigator.of(sheetCtx).pop('__new__'),
                        icon: const Icon(
                          Icons.create_new_folder_outlined,
                          size: 17,
                        ),
                        label: const Text('新建分类并移入'),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
    if (selected == null || !mounted) return null;
    if (selected == '__new__') {
      return _createCategoryDialog();
    }
    return widget.controller.db
        .listCategories()
        .where((c) => c.id == selected)
        .firstOrNull;
  }

  Future<void> _importPdfBook(LibraryCategory category) async {
    if (_isBusy) return;
    final res = await FilePicker.platform.pickFiles(
      type: FileType.custom,
      allowedExtensions: const ['pdf'],
    );
    final path = res?.files.single.path;
    if (path == null || path.isEmpty) return;

    try {
      final book = await widget.controller.importPdfBook(
        sourcePdf: File(path),
        categoryId: category.id,
        discipline: category.discipline,
      );
      if (mounted) {
        setState(() {
          _selectedCategoryId = category.id;
          _selectedBookId = book.id;
        });
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('《${book.title}》导入完成，可继续提取知识点'),
          ),
        );
      }
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('导入失败：$error')));
      }
    }
  }

  Future<void> _reextractBookToc(PureBook book) async {
    if (_isBusy) return;
    try {
      final updated = await widget.controller.reextractBookToc(book.id);
      final count = widget.controller.db
          .listTocNodes(updated.id, substantiveOnly: true)
          .length;
      if (mounted) {
        setState(() {
          _selectedBookId = updated.id;
          _tocTreeBookId = null;
          _expandedTocIds.clear();
        });
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              '目录已提取：共 $count 条章节，页码偏移 ${formatPageOffset(updated.pageOffset)}，现在可提取知识点',
            ),
          ),
        );
      }
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('提取目录失败：$error')));
      }
    }
  }

  Future<void> _importPrpak() async {
    final res = await FilePicker.platform.pickFiles(type: FileType.any);
    final path = res?.files.single.path;
    if (path == null || path.isEmpty) return;
    try {
      final book = await widget.controller.importBookPrpak(File(path));
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('已导入归档包：《${book.title}》')),
        );
      }
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('导入归档失败：$error')));
      }
    }
  }

  Future<void> _exportPrpak(PureBook book) async {
    final savePath = await FilePicker.platform.saveFile(
      dialogTitle: '导出离线归档包 (.prpak)',
      fileName: '${book.title}${PrpakCodec.fileExtension}',
    );
    if (savePath == null || savePath.isEmpty) return;
    final target = savePath.endsWith(PrpakCodec.fileExtension)
        ? File(savePath)
        : File('$savePath${PrpakCodec.fileExtension}');
    try {
      await widget.controller.exportBookPrpak(book.id, target);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('已导出归档包：${p.basename(target.path)}')),
        );
      }
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('导出失败：$error')));
      }
    }
  }

  Future<void> _renameBookDialog(PureBook book) async {
    final result = await showDialog<String>(
      context: context,
      builder: (_) => _BookRenameDialog(initialTitle: book.title),
    );
    if (result == null || !mounted) return;
    final trimmed = result.trim();
    if (trimmed.isEmpty || trimmed == book.title) return;
    try {
      widget.controller.renameBook(book.id, trimmed);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('已重命名为《$trimmed》')),
        );
      }
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('重命名失败：${_cleanErrorText(error)}')),
        );
      }
    }
  }

  Future<void> _confirmDeleteBook(PureBook book) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('删除书籍'),
        content: Text(
          '确定删除《${book.title}》及其目录、知识点和批注记录吗？此操作不可恢复。',
          style: const TextStyle(fontSize: 13.5, height: 1.5),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (ok == true && mounted) {
      if (_selectedBookId == book.id) {
        setState(() {
          _selectedBookId = null;
          _selectedChapterId = null;
        });
      }
      widget.controller.deleteBookAndCleanup(book.id);
    }
  }

  Future<void> _editPageOffsetDialog(PureBook book) async {
    final parsed = await showDialog<int>(
      context: context,
      builder: (_) => _PageOffsetDialog(initialOffset: book.pageOffset),
    );
    if (parsed != null && mounted) {
      widget.controller.db.updateBookPageOffset(book.id, parsed);
      widget.controller.notifyDataChanged();
    }
  }

  Future<void> _openReaderJumpPageDialog(PureBook book) async {
    final targetPhysical = await showDialog<int>(
      context: context,
      builder: (_) => _ReaderJumpPageDialog(
        currentPhysicalPage: _pdfReaderCtrl.currentPhysicalPage,
        pageOffset: book.pageOffset,
        totalPages: book.totalPages,
      ),
    );
    if (targetPhysical != null && mounted) {
      final maxPage = book.totalPages > 0 ? book.totalPages : 999999;
      final clamped = targetPhysical.clamp(1, maxPage);
      setState(() => _activePhysicalPage = clamped);
      _pdfReaderCtrl.jumpToPhysicalPage(clamped);
    }
  }

  Future<void> _distillChapter(
    PureBook book,
    TocNode chapter, {
    String? overrideModelId,
  }) async {
    if (_isBusy) return;
    final modelId = overrideModelId ?? widget.controller.activeModel?.id;
    if (modelId == null || modelId.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('请先在设置中配置 DeepSeek Key 或下载本地 Qwen 模型')),
      );
      return;
    }
    unawaited(
      widget.controller.startSingleChapterExtraction(
        book: book,
        chapter: chapter,
        overrideModelId: overrideModelId,
      ),
    );
  }

  /// 智能提取单个目录节点：
  /// - 叶节点（小节或无子节纯章）：单节直接提取；
  /// - 包含子节的章/篇：自动展开为其下最细小节队列，一键按节批量提取（不再只提父章而漏掉子节）。
  Future<void> _distillNodeOrSubsections(
    PureBook book,
    TocNode node, {
    String? overrideModelId,
    bool onlyPending = false,
  }) async {
    if (_isBusy) return;
    final allNodes = widget.controller.db.listTocNodes(
      book.id,
      substantiveOnly: true,
    );
    final fresh = widget.controller.db.getTocNode(node.id) ?? node;
    if (BookIndexer.isLeafTocNode(fresh, allNodes)) {
      await _distillChapter(book, fresh, overrideModelId: overrideModelId);
      return;
    }

    final modelId = overrideModelId ?? widget.controller.activeModel?.id;
    if (modelId == null || modelId.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('请先在设置中配置 DeepSeek Key 或下载本地 Qwen 模型')),
      );
      return;
    }

    final summary = BookIndexer.summarizeNodeKnowledge(fresh, allNodes);
    final targetUnits = (onlyPending && summary.pendingUnits.isNotEmpty)
        ? summary.pendingUnits
        : summary.leafUnits;
    if (targetUnits.isEmpty) return;

    await _runBatchKnowledgeExtraction(
      book: book,
      chapters: targetUnits,
      modelId: modelId,
      unitWord: '节',
    );
  }

  /// 打开「提取知识点」简洁面板（必须在目录提取之后）：
  /// 按章勾选，自动展开为最细小节队列批量深度提炼，支持断点续提与模型透明切换。
  Future<void> _openBatchKnowledgeSheet(PureBook book) async {
    final nodes = widget.controller.db.listTocNodes(
      book.id,
      substantiveOnly: true,
    );
    if (nodes.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('请先提取目录，再基于目录提取知识点')),
      );
      return;
    }
    final availableModels = widget.controller.availableModels;
    final activeModel = widget.controller.activeModel;
    if (activeModel == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('请先在设置中配置 AI 模型（云端或本地 Qwen）')),
      );
      return;
    }

    final chapterTargets = BookIndexer.resolveChapterGroups(nodes);
    final bookSummary = BookIndexer.summarizeBookKnowledge(nodes);
    final hasSubsections = _hasSubsections(nodes, chapterTargets, bookSummary);
    final unitWord = hasSubsections ? '节' : '章';

    final summaryByChapterId = <String, NodeKnowledgeSummary>{
      for (final ch in chapterTargets)
        ch.id: BookIndexer.summarizeNodeKnowledge(ch, nodes),
    };
    final isLeafByChapterId = <String, bool>{
      for (final ch in chapterTargets)
        ch.id: BookIndexer.isLeafTocNode(ch, nodes),
    };

    final pendingChapterIds = chapterTargets
        .where((c) => summaryByChapterId[c.id]!.pendingUnits.isNotEmpty)
        .map((c) => c.id)
        .toSet();
    final allUnitsAlreadyExtracted = pendingChapterIds.isEmpty;
    final initialSelected = allUnitsAlreadyExtracted
        ? chapterTargets.map((c) => c.id).toSet()
        : Set<String>.from(pendingChapterIds);

    final p = PureReadPalette.of(context);
    final selection = await showModalBottomSheet<
      ({List<TocNode> units, String modelId})
    >(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      barrierColor: Colors.black.withValues(alpha: 0.22),
      builder: (sheetCtx) {
        final selectedIds = Set<String>.from(initialSelected);
        var chosenModelId = activeModel.id;
        var reextractExisting = allUnitsAlreadyExtracted;

        return StatefulBuilder(
          builder: (ctx, setSheetState) {
            final allSelected =
                chapterTargets.isNotEmpty &&
                selectedIds.length == chapterTargets.length;
            final chosenChapters = chapterTargets
                .where((c) => selectedIds.contains(c.id))
                .toList(growable: false);
            final allSelectedUnits = BookIndexer.resolveExtractionUnits(
              nodes,
              selectedRoots: chosenChapters,
            );
            final extractedInSelectedCount = allSelectedUnits
                .where((u) => u.keyPoints.isNotEmpty)
                .length;
            final targetUnits = reextractExisting
                ? allSelectedUnits
                : allSelectedUnits
                      .where((u) => u.keyPoints.isEmpty)
                      .toList(growable: false);

            final String actionLabel;
            if (targetUnits.isEmpty) {
              actionLabel = selectedIds.isEmpty
                  ? '请先选择要提取的章节'
                  : '所选均已提取（可开启上方重提）';
            } else if (hasSubsections) {
              actionLabel =
                  '开始提取（共 ${selectedIds.length} 章 · ${targetUnits.length} 节）';
            } else {
              actionLabel = '开始提取（已选 ${targetUnits.length} 章）';
            }

            return SafeArea(
              top: false,
              child: Center(
                widthFactor: 1,
                heightFactor: 1,
                child: ConstrainedBox(
                  constraints: BoxConstraints(
                    maxWidth: 460,
                    maxHeight: MediaQuery.of(ctx).size.height * 0.80,
                  ),
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
                    child: LiquidGlassSurface(
                      key: const ValueKey('knowledge-extract-sheet'),
                      tier: LiquidGlassTier.prominent,
                      enableShaderRefraction: false,
                      borderRadius: BorderRadius.circular(24),
                      tintOverride: p.surface.withValues(alpha: 0.96),
                      padding: const EdgeInsets.fromLTRB(16, 10, 16, 16),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Center(
                            child: Container(
                              width: 36,
                              height: 4,
                              margin: const EdgeInsets.only(bottom: 10),
                              decoration: BoxDecoration(
                                color: p.borderStrong,
                                borderRadius: BorderRadius.circular(999),
                              ),
                            ),
                          ),
                          Row(
                            children: [
                              Expanded(
                                child: Text(
                                  '提取知识点',
                                  style: TextStyle(
                                    fontSize: 16,
                                    fontWeight: FontWeight.w600,
                                    color: p.ink,
                                  ),
                                ),
                              ),
                              TextButton(
                                key: const ValueKey('btn-kp-select-toggle'),
                                style: TextButton.styleFrom(
                                  visualDensity: VisualDensity.compact,
                                ),
                                onPressed: () {
                                  setSheetState(() {
                                    if (allSelected) {
                                      selectedIds.clear();
                                    } else {
                                      selectedIds
                                        ..clear()
                                        ..addAll(
                                          chapterTargets.map((e) => e.id),
                                        );
                                    }
                                  });
                                },
                                child: Text(allSelected ? '清空选择' : '全选'),
                              ),
                            ],
                          ),
                          Text(
                            hasSubsections
                                ? '勾选章后自动按全部小节逐节深度提炼（共 ${bookSummary.totalUnits} 节），支持断点续提与随时停止。'
                                : '基于已提取的目录逐章提炼核心知识点，支持断点续提与随时停止。',
                            style: TextStyle(fontSize: 12, color: p.inkMuted),
                          ),
                          if (availableModels.length > 1) ...[
                            const SizedBox(height: 10),
                            SingleChildScrollView(
                              scrollDirection: Axis.horizontal,
                              child: Row(
                                children: [
                                  for (final m in availableModels) ...[
                                    ChoiceChip(
                                      label: Text(
                                        m.label,
                                        style: const TextStyle(fontSize: 12),
                                      ),
                                      selected: chosenModelId == m.id,
                                      onSelected: (_) => setSheetState(
                                        () => chosenModelId = m.id,
                                      ),
                                    ),
                                    const SizedBox(width: 6),
                                  ],
                                ],
                              ),
                            ),
                          ] else ...[
                            const SizedBox(height: 6),
                            Text(
                              '当前模型：${activeModel.label}',
                              style: TextStyle(
                                fontSize: 11.5,
                                color: p.inkSecondary,
                              ),
                            ),
                          ],
                          const SizedBox(height: 10),
                          Flexible(
                            child: ListView.separated(
                              shrinkWrap: true,
                              itemCount: chapterTargets.length,
                              separatorBuilder: (_, _) =>
                                  const SizedBox(height: 6),
                              itemBuilder: (_, idx) {
                                final ch = chapterTargets[idx];
                                final checked = selectedIds.contains(ch.id);
                                final summary = summaryByChapterId[ch.id]!;
                                final isChapterWithSubsections =
                                    summary.totalUnits > 1 ||
                                    !isLeafByChapterId[ch.id]!;

                                final String statusLabel;
                                final Color statusColor;
                                if (isChapterWithSubsections) {
                                  if (summary.extractedUnits ==
                                          summary.totalUnits &&
                                      summary.totalUnits > 0) {
                                    statusLabel =
                                        '全部 ${summary.totalUnits} 节已提（共 ${summary.totalKeyPoints} 条）';
                                    statusColor = p.verifiedInk;
                                  } else if (summary.extractedUnits > 0) {
                                    statusLabel =
                                        '已提 ${summary.extractedUnits}/${summary.totalUnits} 节 · 共 ${summary.totalKeyPoints} 条';
                                    statusColor = p.amberInk;
                                  } else if (summary.legacyOwnKeyPointsCount >
                                      0) {
                                    statusLabel =
                                        '共 ${summary.totalUnits} 节 · 旧版 ${summary.legacyOwnKeyPointsCount} 条（可按节重提）';
                                    statusColor = p.amberInk;
                                  } else {
                                    statusLabel =
                                        '共 ${summary.totalUnits} 节 · 未提取';
                                    statusColor = p.inkMuted;
                                  }
                                } else {
                                  if (summary.totalKeyPoints > 0) {
                                    statusLabel =
                                        '已有 ${summary.totalKeyPoints} 条';
                                    statusColor = p.verifiedInk;
                                  } else {
                                    statusLabel = '未提取';
                                    statusColor = p.inkMuted;
                                  }
                                }

                                return Material(
                                  color: checked
                                      ? p.accentSoft.withValues(alpha: 0.72)
                                      : p.surfaceSubtle.withValues(alpha: 0.5),
                                  borderRadius: BorderRadius.circular(12),
                                  child: InkWell(
                                    key: ValueKey('kp-pick-ch-${ch.id}'),
                                    borderRadius: BorderRadius.circular(12),
                                    splashColor: Colors.transparent,
                                    onTap: () {
                                      setSheetState(() {
                                        if (!selectedIds.remove(ch.id)) {
                                          selectedIds.add(ch.id);
                                        }
                                      });
                                    },
                                    child: Padding(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 12,
                                        vertical: 9,
                                      ),
                                      child: Row(
                                        children: [
                                          Icon(
                                            checked
                                                ? Icons.check_circle_rounded
                                                : Icons
                                                      .radio_button_unchecked_rounded,
                                            size: 18,
                                            color: checked ? p.ink : p.inkMuted,
                                          ),
                                          const SizedBox(width: 10),
                                          Expanded(
                                            child: Column(
                                              crossAxisAlignment:
                                                  CrossAxisAlignment.start,
                                              children: [
                                                Text(
                                                  ch.title,
                                                  maxLines: 1,
                                                  overflow:
                                                      TextOverflow.ellipsis,
                                                  style: TextStyle(
                                                    fontSize: 13.5,
                                                    fontWeight: FontWeight.w500,
                                                    color: p.ink,
                                                  ),
                                                ),
                                                const SizedBox(height: 2),
                                                Text(
                                                  statusLabel,
                                                  maxLines: 1,
                                                  overflow:
                                                      TextOverflow.ellipsis,
                                                  style: TextStyle(
                                                    fontSize: 11.5,
                                                    color: statusColor,
                                                  ),
                                                ),
                                              ],
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ),
                                );
                              },
                            ),
                          ),
                          if (bookSummary.extractedUnits > 0) ...[
                            const SizedBox(height: 10),
                            Material(
                              color: p.surfaceSubtle.withValues(alpha: 0.6),
                              borderRadius: BorderRadius.circular(11),
                              child: InkWell(
                                key: const ValueKey(
                                  'toggle-kp-reextract-existing',
                                ),
                                borderRadius: BorderRadius.circular(11),
                                splashColor: Colors.transparent,
                                onTap: () => setSheetState(
                                  () => reextractExisting = !reextractExisting,
                                ),
                                child: Padding(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 12,
                                    vertical: 8,
                                  ),
                                  child: Row(
                                    children: [
                                      Icon(
                                        reextractExisting
                                            ? Icons.check_box_rounded
                                            : Icons
                                                  .check_box_outline_blank_rounded,
                                        size: 18,
                                        color: reextractExisting
                                            ? p.ink
                                            : p.inkMuted,
                                      ),
                                      const SizedBox(width: 8),
                                      Expanded(
                                        child: Column(
                                          crossAxisAlignment:
                                              CrossAxisAlignment.start,
                                          children: [
                                            Text(
                                              '重新提取已提内容',
                                              style: TextStyle(
                                                fontSize: 12.5,
                                                fontWeight: FontWeight.w500,
                                                color: p.ink,
                                              ),
                                            ),
                                            Text(
                                              reextractExisting
                                                  ? '将覆盖重提所选中的全部 ${allSelectedUnits.length} $unitWord'
                                                  : (extractedInSelectedCount >
                                                            0
                                                        ? '断点续提：自动跳过已提的 $extractedInSelectedCount $unitWord'
                                                        : '断点续提：仅提取尚未提炼的 $unitWord'),
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: TextStyle(
                                                fontSize: 11,
                                                color: p.inkMuted,
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                          ],
                          const SizedBox(height: 12),
                          FilledButton(
                            key: const ValueKey('btn-start-extract-knowledge'),
                            onPressed: targetUnits.isEmpty
                                ? null
                                : () {
                                    Navigator.of(ctx).pop((
                                      units: targetUnits,
                                      modelId: chosenModelId,
                                    ));
                                  },
                            style: FilledButton.styleFrom(
                              minimumSize: const Size(double.infinity, 42),
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(13),
                              ),
                            ),
                            child: Text(
                              actionLabel,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(fontSize: 13.5),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            );
          },
        );
      },
    );

    if (selection == null || selection.units.isEmpty || !mounted) return;
    // 同步记住用户在批量面板选用的模型，确保后续单章/小节点击「提知识点」保持一致
    if (selection.modelId != widget.controller.activeModel?.id) {
      await widget.controller.selectModel(selection.modelId);
    }
    if (!mounted) return;
    await _runBatchKnowledgeExtraction(
      book: book,
      chapters: selection.units,
      modelId: selection.modelId,
      unitWord: unitWord,
    );
  }

  Future<void> _runBatchKnowledgeExtraction({
    required PureBook book,
    required List<TocNode> chapters,
    required String modelId,
    String? unitWord,
    bool skipExisting = false,
  }) async {
    if (chapters.isEmpty || _isBusy) return;
    unawaited(
      widget.controller.startBatchKnowledgeExtraction(
        book: book,
        chapters: chapters,
        modelId: modelId,
        unitWord: unitWord,
        skipExisting: skipExisting,
      ),
    );
  }

  /// 渲染单条知识点卡片（供目录页章节速览弹窗复用，采用加深高对比度字体与可复制选中排版）。
  Widget _buildKeyPointTile(
    PureReadPalette p, {
    required PureBook book,
    required ChapterKeyPoint kp,
    required int index,
    required VoidCallback onJumpToPage,
    EdgeInsetsGeometry margin = const EdgeInsets.only(bottom: 8),
  }) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final titleInk = isDark ? const Color(0xFFF8FAFC) : const Color(0xFF090F1D);
    final bodyInk = isDark ? const Color(0xFFE8EEF6) : const Color(0xFF111827);
    final quoteInk = isDark ? const Color(0xFFCBD5E1) : const Color(0xFF273449);
    final pageText = _displayPageLabel(book, kp.page);
    return Container(
      margin: margin,
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: p.surface,
        borderRadius: BorderRadius.circular(11),
        border: Border.all(color: p.borderStrong.withValues(alpha: 0.72)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: SelectableText(
                  '${index + 1}. ${kp.title}',
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w700,
                    color: titleInk,
                    height: 1.45,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              GestureDetector(
                onTap: onJumpToPage,
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 7,
                    vertical: 3,
                  ),
                  decoration: BoxDecoration(
                    color: p.reviewBg,
                    borderRadius: BorderRadius.circular(6),
                    border: Border.all(
                      color: p.amberBorder.withValues(alpha: 0.6),
                    ),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        Icons.my_location_rounded,
                        size: 11.5,
                        color: p.amberInk,
                      ),
                      const SizedBox(width: 3),
                      Text(
                        '定位原文 ',
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w700,
                          color: p.amberInk,
                        ),
                      ),
                      Text(
                        '[$pageText]',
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
          const SizedBox(height: 6),
          SelectableText(
            kp.summary,
            style: TextStyle(
              fontSize: 13.5,
              color: bodyInk,
              height: 1.65,
            ),
          ),
          if (kp.quote.isNotEmpty) ...[
            const SizedBox(height: 7),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
              decoration: BoxDecoration(
                color: p.surfaceSubtle.withValues(alpha: 0.85),
                borderRadius: BorderRadius.circular(7),
                border: Border(
                  left: BorderSide(color: p.amberBorder, width: 2.5),
                ),
              ),
              child: SelectableText(
                '原文依据：${kp.quote}',
                style: TextStyle(
                  fontSize: 12,
                  color: quoteInk,
                  height: 1.5,
                ),
              ),
            ),
          ],
          if (kp.tags.isNotEmpty) ...[
            const SizedBox(height: 6),
            Wrap(
              spacing: 5,
              runSpacing: 4,
              children: [
                for (final tag in kp.tags.take(4))
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 1.5,
                    ),
                    decoration: BoxDecoration(
                      color: p.surfaceSubtle,
                      borderRadius: BorderRadius.circular(5),
                      border: Border.all(color: p.border),
                    ),
                    child: Text(
                      tag,
                      style: TextStyle(fontSize: 10.5, color: quoteInk),
                    ),
                  ),
              ],
            ),
          ],
        ],
      ),
    );
  }

  /// 在目录页直接速览某章/节已提取的知识点：
  /// - 叶节点：展示该节全部知识点并支持选择模型重提；
  /// - 包含子节的章：按小节分组聚合展示，支持一键补提剩余小节或重提全章，并兼容旧版父章数据。
  Future<void> _openChapterKnowledgeSheet(
    PureBook book,
    TocNode chapter,
  ) async {
    final p = PureReadPalette.of(context);
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      barrierColor: Colors.black.withValues(alpha: 0.22),
      builder: (sheetCtx) {
        final allNodes = widget.controller.db.listTocNodes(
          book.id,
          substantiveOnly: true,
        );
        final fresh = widget.controller.db.getTocNode(chapter.id) ?? chapter;
        final isLeaf = BookIndexer.isLeafTocNode(fresh, allNodes);
        final summary = BookIndexer.summarizeNodeKnowledge(fresh, allNodes);
        final groups = BookIndexer.collectGroupedKeyPoints(fresh, allNodes);
        final isLegacyOnly =
            !isLeaf &&
            summary.extractedUnits == 0 &&
            summary.legacyOwnKeyPointsCount > 0;
        final availableModels = widget.controller.availableModels;

        final String subtitleText;
        if (isLeaf) {
          subtitleText =
              '${fresh.keyPoints.length} 个知识点${fresh.summaryModelLabel.isNotEmpty ? ' · ${fresh.summaryModelLabel}' : ''}';
        } else if (isLegacyOnly) {
          subtitleText =
              '旧版整章汇总 · 共 ${summary.legacyOwnKeyPointsCount} 条（下含 ${summary.totalUnits} 节可按节提取）';
        } else {
          subtitleText =
              '已提取 ${summary.extractedUnits}/${summary.totalUnits} 节 · 共 ${summary.totalKeyPoints} 个知识点';
        }

        void triggerAction(String actionValue) {
          Navigator.of(sheetCtx).pop();
          final sep = actionValue.indexOf('|');
          final mode = sep >= 0 ? actionValue.substring(0, sep) : actionValue;
          final rawModel = sep >= 0 ? actionValue.substring(sep + 1) : '';
          final overrideModel =
              (rawModel.isEmpty || rawModel == '__active__') ? null : rawModel;
          if (isLeaf) {
            _distillChapter(book, fresh, overrideModelId: overrideModel);
          } else {
            _distillNodeOrSubsections(
              book,
              fresh,
              overrideModelId: overrideModel,
              onlyPending: mode == 'pending',
            );
          }
        }

        Widget buildHeaderAction() {
          if (isLeaf) {
            if (availableModels.length <= 1) {
              return TextButton(
                key: const ValueKey('btn-sheet-redistill'),
                onPressed: _isBusy
                    ? null
                    : () => triggerAction('single|__active__'),
                child: const Text('重新提取'),
              );
            }
            return PopupMenuButton<String>(
              key: const ValueKey('btn-sheet-redistill'),
              enabled: !_isBusy,
              onSelected: triggerAction,
              itemBuilder: (_) => [
                const PopupMenuItem(
                  value: 'single|__active__',
                  child: Text('重新提取本节'),
                ),
                for (final m in availableModels)
                  PopupMenuItem(
                    value: 'single|${m.id}',
                    child: Text('使用 ${m.label} 提取'),
                  ),
              ],
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      '重新提取',
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: _isBusy ? p.inkMuted : p.ink,
                      ),
                    ),
                    Icon(
                      Icons.arrow_drop_down_rounded,
                      size: 18,
                      color: _isBusy ? p.inkMuted : p.inkSecondary,
                    ),
                  ],
                ),
              ),
            );
          }

          final hasPartialPending =
              summary.extractedUnits > 0 && summary.pendingUnits.isNotEmpty;
          return PopupMenuButton<String>(
            key: const ValueKey('btn-sheet-redistill'),
            enabled: !_isBusy,
            onSelected: triggerAction,
            itemBuilder: (_) => [
              if (hasPartialPending)
                PopupMenuItem(
                  value: 'pending|__active__',
                  child: Text('补提剩余 ${summary.pendingUnits.length} 节'),
                ),
              PopupMenuItem(
                value: 'all|__active__',
                child: Text(
                  summary.extractedUnits == 0
                      ? '按节提取全章 (${summary.totalUnits} 节)'
                      : '重提全章 (${summary.totalUnits} 节)',
                ),
              ),
              for (final m in availableModels)
                PopupMenuItem(
                  value: '${hasPartialPending ? 'pending' : 'all'}|${m.id}',
                  child: Text(
                    hasPartialPending
                        ? '用 ${m.label} 补提剩余 ${summary.pendingUnits.length} 节'
                        : '用 ${m.label} 提取全章 (${summary.totalUnits} 节)',
                  ),
                ),
            ],
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    summary.pendingUnits.isEmpty
                        ? '重提全章'
                        : (summary.extractedUnits == 0 ? '按节提取' : '更多操作'),
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      color: _isBusy ? p.inkMuted : p.ink,
                    ),
                  ),
                  Icon(
                    Icons.arrow_drop_down_rounded,
                    size: 18,
                    color: _isBusy ? p.inkMuted : p.inkSecondary,
                  ),
                ],
              ),
            ),
          );
        }

        return SafeArea(
          top: false,
          child: Center(
            widthFactor: 1,
            heightFactor: 1,
            child: ConstrainedBox(
              constraints: BoxConstraints(
                maxWidth: 540,
                maxHeight: MediaQuery.of(sheetCtx).size.height * 0.80,
              ),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
                child: LiquidGlassSurface(
                  key: ValueKey('chapter-kp-sheet-${fresh.id}'),
                  tier: LiquidGlassTier.prominent,
                  enableShaderRefraction: false,
                  borderRadius: BorderRadius.circular(24),
                  tintOverride: p.surface.withValues(alpha: 0.96),
                  padding: const EdgeInsets.fromLTRB(16, 10, 16, 16),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Center(
                        child: Container(
                          width: 36,
                          height: 4,
                          margin: const EdgeInsets.only(bottom: 10),
                          decoration: BoxDecoration(
                            color: p.borderStrong,
                            borderRadius: BorderRadius.circular(999),
                          ),
                        ),
                      ),
                      Row(
                        children: [
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  fresh.title,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 15.5,
                                    fontWeight: FontWeight.w600,
                                    color: p.ink,
                                  ),
                                ),
                                Text(
                                  subtitleText,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 11.5,
                                    color: p.inkMuted,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(width: 6),
                          buildHeaderAction(),
                        ],
                      ),
                      if (!isLeaf && isLegacyOnly) ...[
                        const SizedBox(height: 10),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 9,
                          ),
                          decoration: BoxDecoration(
                            color: p.reviewBg,
                            borderRadius: BorderRadius.circular(12),
                            border: Border.all(color: p.amberBorder),
                          ),
                          child: Row(
                            children: [
                              Expanded(
                                child: Text(
                                  '当前为旧版整章摘要，推荐按小节深度提炼以覆盖全部 ${summary.totalUnits} 节细节。',
                                  style: TextStyle(
                                    fontSize: 12,
                                    color: p.amberInk,
                                    height: 1.4,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 10),
                              FilledButton(
                                key: const ValueKey(
                                  'btn-sheet-extract-by-section',
                                ),
                                style: FilledButton.styleFrom(
                                  visualDensity: VisualDensity.compact,
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 10,
                                    vertical: 6,
                                  ),
                                  minimumSize: const Size(0, 32),
                                ),
                                onPressed: _isBusy
                                    ? null
                                    : () => triggerAction('all|__active__'),
                                child: Text(
                                  '按节提取 (${summary.totalUnits} 节)',
                                  style: const TextStyle(fontSize: 12),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ] else if (!isLeaf &&
                          summary.extractedUnits > 0 &&
                          summary.pendingUnits.isNotEmpty) ...[
                        const SizedBox(height: 10),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 8,
                          ),
                          decoration: BoxDecoration(
                            color: p.surfaceSubtle,
                            borderRadius: BorderRadius.circular(12),
                            border: Border.all(color: p.border),
                          ),
                          child: Row(
                            children: [
                              Expanded(
                                child: Text(
                                  '本章还有 ${summary.pendingUnits.length} 节尚未提取知识点',
                                  style: TextStyle(
                                    fontSize: 12,
                                    color: p.inkSecondary,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 8),
                              FilledButton(
                                key: const ValueKey('btn-sheet-extract-pending'),
                                style: FilledButton.styleFrom(
                                  visualDensity: VisualDensity.compact,
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 10,
                                    vertical: 6,
                                  ),
                                  minimumSize: const Size(0, 30),
                                ),
                                onPressed: _isBusy
                                    ? null
                                    : () => triggerAction('pending|__active__'),
                                child: Text(
                                  '补提剩余 ${summary.pendingUnits.length} 节',
                                  style: const TextStyle(fontSize: 12),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                      const SizedBox(height: 10),
                      Flexible(
                        child: isLeaf
                            ? ListView.builder(
                                shrinkWrap: true,
                                itemCount: fresh.keyPoints.length,
                                itemBuilder: (_, idx) {
                                  final kp = fresh.keyPoints[idx];
                                  return _buildKeyPointTile(
                                    p,
                                    book: book,
                                    kp: kp,
                                    index: idx,
                                    onJumpToPage: () {
                                      Navigator.of(sheetCtx).pop();
                                      _openTocChapter(
                                        book,
                                        fresh,
                                        jumpPage: kp.page,
                                        highlightQuote: kp.quote,
                                      );
                                    },
                                  );
                                },
                              )
                            : ListView(
                                shrinkWrap: true,
                                children: [
                                  for (var gIdx = 0; gIdx < groups.length; gIdx++) ...[
                                    if (gIdx > 0) const SizedBox(height: 6),
                                    _buildSectionGroupHeader(
                                      p,
                                      section: groups[gIdx].section,
                                      pointCount: groups[gIdx].keyPoints.length,
                                      isLegacyParent:
                                          isLegacyOnly &&
                                          groups[gIdx].section.id == fresh.id,
                                      onOpenSection: () {
                                        Navigator.of(sheetCtx).pop();
                                        _openTocChapter(
                                          book,
                                          groups[gIdx].section,
                                        );
                                      },
                                    ),
                                    const SizedBox(height: 6),
                                    for (
                                      var idx = 0;
                                      idx < groups[gIdx].keyPoints.length;
                                      idx++
                                    )
                                      _buildKeyPointTile(
                                        p,
                                        book: book,
                                        kp: groups[gIdx].keyPoints[idx],
                                        index: idx,
                                        onJumpToPage: () {
                                          final sec = groups[gIdx].section;
                                          final kp =
                                              groups[gIdx].keyPoints[idx];
                                          Navigator.of(sheetCtx).pop();
                                          _openTocChapter(
                                            book,
                                            sec,
                                            jumpPage: kp.page,
                                            highlightQuote: kp.quote,
                                          );
                                        },
                                      ),
                                  ],
                                  if (!isLegacyOnly &&
                                      summary.pendingUnits.isNotEmpty) ...[
                                    const SizedBox(height: 8),
                                    Text(
                                      '待提取小节 (${summary.pendingUnits.length})',
                                      style: TextStyle(
                                        fontSize: 12,
                                        fontWeight: FontWeight.w600,
                                        color: p.inkMuted,
                                      ),
                                    ),
                                    const SizedBox(height: 6),
                                    for (final pending in summary.pendingUnits)
                                      Container(
                                        margin: const EdgeInsets.only(bottom: 6),
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 10,
                                          vertical: 7,
                                        ),
                                        decoration: BoxDecoration(
                                          color: p.surfaceSubtle.withValues(
                                            alpha: 0.5,
                                          ),
                                          borderRadius: BorderRadius.circular(
                                            10,
                                          ),
                                          border: Border.all(color: p.border),
                                        ),
                                        child: Row(
                                          children: [
                                            Expanded(
                                              child: Text(
                                                pending.title,
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                                style: TextStyle(
                                                  fontSize: 12.5,
                                                  color: p.inkSecondary,
                                                ),
                                              ),
                                            ),
                                            const SizedBox(width: 8),
                                            TextButton(
                                              style: TextButton.styleFrom(
                                                visualDensity:
                                                    VisualDensity.compact,
                                                padding:
                                                    const EdgeInsets.symmetric(
                                                      horizontal: 8,
                                                    ),
                                                minimumSize: const Size(0, 26),
                                              ),
                                              onPressed: _isBusy
                                                  ? null
                                                  : () {
                                                      Navigator.of(
                                                        sheetCtx,
                                                      ).pop();
                                                      _distillChapter(
                                                        book,
                                                        pending,
                                                      );
                                                    },
                                              child: const Text(
                                                '提本节',
                                                style: TextStyle(fontSize: 11.5),
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),
                                  ],
                                ],
                              ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  /// 章节分组标题条（供按小节聚合展示的速览弹窗与阅读页右侧面板复用）。
  Widget _buildSectionGroupHeader(
    PureReadPalette p, {
    required TocNode section,
    required int pointCount,
    bool isCurrentReading = false,
    bool isLegacyParent = false,
    VoidCallback? onOpenSection,
  }) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
      decoration: BoxDecoration(
        color: isCurrentReading
            ? p.accentSoft.withValues(alpha: 0.72)
            : p.surfaceSubtle.withValues(alpha: 0.85),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
          color: isCurrentReading ? p.borderStrong : p.border,
        ),
      ),
      child: Row(
        children: [
          Expanded(
            child: InkWell(
              onTap: onOpenSection,
              borderRadius: BorderRadius.circular(6),
              child: Row(
                children: [
                  Flexible(
                    child: Text(
                      isLegacyParent ? '旧版整章汇总' : section.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                        color: p.ink,
                      ),
                    ),
                  ),
                  if (isCurrentReading) ...[
                    const SizedBox(width: 6),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 5,
                        vertical: 1,
                      ),
                      decoration: BoxDecoration(
                        color: p.verifiedBg,
                        borderRadius: BorderRadius.circular(4),
                      ),
                      child: Text(
                        '当前阅读',
                        style: TextStyle(
                          fontSize: 10,
                          fontWeight: FontWeight.w600,
                          color: p.verifiedInk,
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
          const SizedBox(width: 8),
          Text(
            '$pointCount 条',
            style: TextStyle(
              fontSize: 11,
              fontWeight: FontWeight.w600,
              color: p.inkMuted,
            ),
          ),
          if (onOpenSection != null) ...[
            const SizedBox(width: 2),
            Icon(Icons.chevron_right_rounded, size: 16, color: p.inkMuted),
          ],
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final p = PureReadPalette.of(context);
    final categories = widget.controller.db.listCategories(
      space: LibrarySpace.professional,
    );
    if (_selectedCategoryId != null &&
        !categories.any((c) => c.id == _selectedCategoryId)) {
      _selectedCategoryId = null;
    }
    final activeCategory = _selectedCategoryId == null
        ? null
        : categories.where((c) => c.id == _selectedCategoryId).firstOrNull;
    final activeBook = _selectedBookId == null
        ? null
        : widget.controller.db.getBook(_selectedBookId!);
    final activeChapter = _selectedChapterId == null
        ? null
        : widget.controller.db.getTocNode(_selectedChapterId!);

    final Widget body;
    if (activeBook != null && activeChapter != null) {
      body = _buildReaderWorkbench(p, activeBook, activeChapter);
    } else {
      body = Column(
        children: [
          if (activeBook != null)
            _buildBookTocTopBar(p, activeBook)
          else if (activeCategory != null)
            _buildBookshelfTopBar(p, activeCategory)
          else
            _buildCategoriesTopBar(p, categories),
          if (widget.controller.indexingProgress != null)
            _buildIndexingProgressBanner(p),
          if (widget.controller.knowledgeExtraction != null)
            _buildKnowledgeBatchBanner(p),
          Expanded(
            child: activeBook != null
                ? _buildBookTocBody(p, activeBook)
                : (activeCategory != null
                      ? _buildBookshelfBody(p, activeCategory)
                      : _buildCategoriesBody(p, categories)),
          ),
        ],
      );
    }

    if (!widget.manageSystemBack) return body;

    return PopScope(
      canPop: !canNavigateBack,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        handleBack();
      },
      child: body,
    );
  }

  Widget _buildIndexingProgressBanner(PureReadPalette p) {
    final indexing = widget.controller.indexingProgress!;
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 4, 12, 4),
      child: LiquidGlassSurface(
        tier: LiquidGlassTier.standard,
        enableShaderRefraction: false,
        borderRadius: BorderRadius.circular(14),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
        child: Row(
          children: [
            LiquidGooeyLoader(size: 15, color: p.ink),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '${indexing.stage}  ${indexing.detail}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: p.ink,
                    ),
                  ),
                  const SizedBox(height: 5),
                  ClipRRect(
                    borderRadius: BorderRadius.circular(999),
                    child: LinearProgressIndicator(
                      value: indexing.progress.clamp(0.0, 1.0),
                      minHeight: 3,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildKnowledgeBatchBanner(PureReadPalette p) {
    final prog = widget.controller.knowledgeExtraction!;
    final isSameBook = _selectedBookId == prog.bookId;
    final bookPrefix = !isSameBook && prog.bookTitle.isNotEmpty
        ? '《${prog.bookTitle}》 · '
        : '';
    final String progressText;
    if (prog.cancelling) {
      progressText = '$bookPrefix正在停止后台提炼…';
    } else if (!prog.isBatch) {
      progressText =
          '$bookPrefix正在提取知识点${prog.currentTitle.isNotEmpty ? ' · ${prog.currentTitle}' : ''}';
    } else if (prog.completed >= prog.total && prog.total > 0) {
      progressText =
          '$bookPrefix已完成 ${prog.completed}/${prog.total} ${prog.unitWord}';
    } else {
      progressText =
          '$bookPrefix正在提取第 ${prog.currentIndex}/${prog.total} ${prog.unitWord}${prog.currentTitle.isNotEmpty ? ' · ${prog.currentTitle}' : ''}';
    }

    void jumpToExtractingBook() {
      if (isSameBook && _selectedChapterId == null) return;
      final targetBook = widget.controller.db.getBook(prog.bookId);
      if (targetBook == null) return;
      setState(() {
        _selectedCategoryId = targetBook.categoryId.isNotEmpty
            ? targetBook.categoryId
            : _selectedCategoryId;
        _selectedBookId = targetBook.id;
        _selectedChapterId = null;
        _immersiveReader = false;
      });
    }

    return Padding(
      key: const ValueKey('knowledge-batch-progress-banner'),
      padding: const EdgeInsets.fromLTRB(12, 4, 12, 4),
      child: LiquidGlassSurface(
        tier: LiquidGlassTier.standard,
        enableShaderRefraction: false,
        borderRadius: BorderRadius.circular(14),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
        child: Row(
          children: [
            Expanded(
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: !isSameBook ? jumpToExtractingBook : null,
                child: Row(
                  children: [
                    LdrsOrbit(size: 15, color: p.ink),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            progressText,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                              color: p.ink,
                            ),
                          ),
                          const SizedBox(height: 5),
                          ClipRRect(
                            borderRadius: BorderRadius.circular(999),
                            child: LinearProgressIndicator(
                              value: prog.isBatch ? prog.ratio : null,
                              minHeight: 3,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(width: 8),
            TextButton(
              key: const ValueKey('btn-stop-batch-knowledge'),
              style: TextButton.styleFrom(
                visualDensity: VisualDensity.compact,
                padding: const EdgeInsets.symmetric(horizontal: 8),
                minimumSize: const Size(0, 28),
              ),
              onPressed: prog.cancelling
                  ? null
                  : () => widget.controller.cancelKnowledgeExtraction(),
              child: Text(
                prog.cancelling ? '停止中' : '停止',
                style: TextStyle(
                  fontSize: 12,
                  color: prog.cancelling ? p.inkMuted : p.dangerInk,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 统一透明玻璃小圆圈返回按钮。
  Widget _buildBackButton(
    PureReadPalette p, {
    double size = 38,
    String tooltip = '返回',
  }) {
    return LiquidGlassCircleButton(
      key: const ValueKey('btn-library-back'),
      size: size,
      iconSize: size <= 34 ? 14 : 16,
      icon: Icons.arrow_back_ios_new_rounded,
      semanticLabel: tooltip,
      tooltip: tooltip,
      onTap: _handleTopBarBack,
    );
  }

  /// 文库一级分类首页单行顶栏：
  /// - 作为双阅读库主页时：左侧液态玻璃「专业 / 娱乐」切换胶囊，右上角透明玻璃小圆圈（更多、AI 助手、设置）；
  /// - 作为子视图独立挂载时：保留传统 [←] 文库 + 新建分类 + 更多操作。
  Widget _buildCategoriesTopBar(
    PureReadPalette p,
    List<LibraryCategory> categories,
  ) {
    final isHomeMode = widget.onSwitchSpace != null;
    if (isHomeMode) {
      final tsOnline = widget.controller.tsnet.isOnline;
      return Container(
        key: const ValueKey('library-topbar'),
        height: 54,
        padding: const EdgeInsets.symmetric(horizontal: 14),
        child: Row(
          children: [
            LibrarySpaceSwitcher(
              activeSpace: LibrarySpace.professional,
              onChanged: widget.onSwitchSpace!,
            ),
            const Spacer(),
            PopupMenuButton<String>(
              key: const ValueKey('btn-library-more'),
              tooltip: '导入与更多',
              onSelected: (action) {
                if (action == 'import_pdf') {
                  _importPdfFromCategoryRoot(categories);
                }
                if (action == 'import_prpak') _importPrpak();
                if (action == 'new_category') _createCategoryDialog();
              },
              itemBuilder: (_) => const [
                PopupMenuItem(
                  value: 'import_pdf',
                  child: Row(
                    children: [
                      Icon(Icons.upload_file_rounded, size: 17),
                      SizedBox(width: 8),
                      Text('导入 PDF'),
                    ],
                  ),
                ),
                PopupMenuItem(
                  value: 'import_prpak',
                  child: Row(
                    children: [
                      Icon(Icons.archive_outlined, size: 17),
                      SizedBox(width: 8),
                      Text('导入归档 (.prpak)'),
                    ],
                  ),
                ),
                PopupMenuItem(
                  value: 'new_category',
                  child: Row(
                    children: [
                      Icon(Icons.create_new_folder_outlined, size: 17),
                      SizedBox(width: 8),
                      Text('新建分类'),
                    ],
                  ),
                ),
              ],
              child: IgnorePointer(
                child: LiquidGlassCircleButton(
                  size: 38,
                  iconSize: 20,
                  icon: Icons.add_rounded,
                  semanticLabel: '导入与新建',
                  tooltip: '',
                  onTap: () {},
                ),
              ),
            ),
            if (widget.onOpenAi != null) ...[
              const SizedBox(width: 9),
              LiquidGlassCircleButton(
                key: const ValueKey('btn-open-ai'),
                size: 38,
                iconSize: 18,
                icon: Icons.auto_awesome_outlined,
                semanticLabel: 'AI 助手',
                tooltip: 'AI 助手',
                onTap: widget.onOpenAi!,
              ),
            ],
            if (widget.onOpenSettings != null) ...[
              const SizedBox(width: 9),
              LiquidGlassCircleButton(
                key: const ValueKey('btn-open-settings'),
                size: 38,
                iconSize: 18,
                icon: Icons.settings_outlined,
                semanticLabel: '设置',
                tooltip: '设置',
                badgeDot: tsOnline,
                onTap: widget.onOpenSettings!,
              ),
            ],
          ],
        ),
      );
    }

    final totalBooks = widget.controller.db
        .listBooks(space: LibrarySpace.professional)
        .length;
    return Container(
      key: const ValueKey('library-topbar'),
      height: 54,
      padding: const EdgeInsets.symmetric(horizontal: 14),
      child: Row(
        children: [
          if (widget.onReturnToPreviousView != null) ...[
            _buildBackButton(p, tooltip: '返回对话'),
            const SizedBox(width: 10),
          ],
          Expanded(
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '文库',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 16.5,
                    fontWeight: FontWeight.w600,
                    color: p.ink,
                    height: 1.15,
                  ),
                ),
                Text(
                  '共 ${categories.length} 个分类 · $totalBooks 本书',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 11,
                    color: p.inkMuted,
                    height: 1.2,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 6),
          FilledButton.icon(
            key: const ValueKey('btn-new-category'),
            onPressed: _isBusy ? null : () => _createCategoryDialog(),
            style: FilledButton.styleFrom(
              visualDensity: VisualDensity.compact,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
              minimumSize: const Size(0, 36),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(999),
              ),
            ),
            icon: const Icon(Icons.create_new_folder_outlined, size: 15),
            label: const Text('新建分类', style: TextStyle(fontSize: 12.5)),
          ),
          const SizedBox(width: 8),
          PopupMenuButton<String>(
            key: const ValueKey('btn-library-more'),
            tooltip: '更多',
            onSelected: (action) {
              if (action == 'import_pdf') {
                _importPdfFromCategoryRoot(categories);
              }
              if (action == 'import_prpak') _importPrpak();
            },
            itemBuilder: (_) => const [
              PopupMenuItem(
                value: 'import_pdf',
                child: Row(
                  children: [
                    Icon(Icons.upload_file_rounded, size: 17),
                    SizedBox(width: 8),
                    Text('导入 PDF'),
                  ],
                ),
              ),
              PopupMenuItem(
                value: 'import_prpak',
                child: Row(
                  children: [
                    Icon(Icons.archive_outlined, size: 17),
                    SizedBox(width: 8),
                    Text('导入归档 (.prpak)'),
                  ],
                ),
              ),
            ],
            child: IgnorePointer(
              child: LiquidGlassCircleButton(
                size: 38,
                iconSize: 19,
                icon: Icons.more_horiz_rounded,
                semanticLabel: '更多操作',
                tooltip: '',
                onTap: () {},
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// 分类书架页单行顶栏：[←] 分类名 / 共 N 本书   [导入 PDF] [···]
  Widget _buildBookshelfTopBar(
    PureReadPalette p,
    LibraryCategory activeCategory,
  ) {
    final allCount = widget.controller.db
        .listBooks(categoryId: activeCategory.id)
        .length;

    return Container(
      key: const ValueKey('library-topbar'),
      height: 54,
      padding: const EdgeInsets.symmetric(horizontal: 14),
      child: Row(
        children: [
          _buildBackButton(p, tooltip: '返回分类'),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  activeCategory.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 16.5,
                    fontWeight: FontWeight.w600,
                    color: p.ink,
                    height: 1.15,
                  ),
                ),
                Text(
                  '共 $allCount 本书${activeCategory.discipline.isNotEmpty ? ' · ${activeCategory.discipline}' : ''}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 11,
                    color: p.inkMuted,
                    height: 1.2,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 6),
          FilledButton.icon(
            key: const ValueKey('btn-import-pdf-book'),
            onPressed: _isBusy ? null : () => _importPdfBook(activeCategory),
            style: FilledButton.styleFrom(
              visualDensity: VisualDensity.compact,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
              minimumSize: const Size(0, 36),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(999),
              ),
            ),
            icon: const Icon(Icons.upload_file_rounded, size: 15),
            label: const Text('导入 PDF', style: TextStyle(fontSize: 12.5)),
          ),
          const SizedBox(width: 8),
          PopupMenuButton<String>(
            key: const ValueKey('btn-library-more'),
            tooltip: '更多',
            onSelected: (action) {
              if (action == 'import_prpak') _importPrpak();
              if (action == 'edit_category') {
                _editCategoryDialog(activeCategory);
              }
              if (action == 'new_category') {
                _createCategoryDialog(enterAfterCreate: true);
              }
            },
            itemBuilder: (_) => const [
              PopupMenuItem(
                value: 'import_prpak',
                child: Row(
                  children: [
                    Icon(Icons.archive_outlined, size: 17),
                    SizedBox(width: 8),
                    Text('导入归档 (.prpak)'),
                  ],
                ),
              ),
              PopupMenuItem(
                value: 'edit_category',
                child: Row(
                  children: [
                    Icon(Icons.drive_file_rename_outline_rounded, size: 17),
                    SizedBox(width: 8),
                    Text('重命名分类'),
                  ],
                ),
              ),
              PopupMenuItem(
                value: 'new_category',
                child: Row(
                  children: [
                    Icon(Icons.create_new_folder_outlined, size: 17),
                    SizedBox(width: 8),
                    Text('新建分类'),
                  ],
                ),
              ),
            ],
            child: IgnorePointer(
              child: LiquidGlassCircleButton(
                size: 38,
                iconSize: 19,
                icon: Icons.more_horiz_rounded,
                semanticLabel: '更多操作',
                tooltip: '',
                onTap: () {},
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// 书籍目录与知识点页单行顶栏：[←] 书名 / 页数·章数   [···]
  Widget _buildBookTocTopBar(PureReadPalette p, PureBook book) {
    final nodes = widget.controller.db.listTocNodes(
      book.id,
      substantiveOnly: true,
    );
    final chapterTargets = BookIndexer.resolveChapterGroups(nodes);
    final bookSummary = BookIndexer.summarizeBookKnowledge(nodes);
    final hasSubsections = _hasSubsections(nodes, chapterTargets, bookSummary);
    return Container(
      key: const ValueKey('library-topbar'),
      height: 54,
      padding: const EdgeInsets.symmetric(horizontal: 14),
      child: Row(
        children: [
          _buildBackButton(p, tooltip: '返回书架'),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  book.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 15.5,
                    fontWeight: FontWeight.w600,
                    color: p.ink,
                    height: 1.15,
                  ),
                ),
                Text(
                  '共 ${book.totalPages} 页 · ${chapterTargets.length} 章${hasSubsections ? ' ${bookSummary.totalUnits} 节' : ''}${book.pageOffset != 0 ? ' · 偏移 ${formatPageOffset(book.pageOffset)}' : ''}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 11,
                    color: p.inkMuted,
                    height: 1.2,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 6),
          PopupMenuButton<String>(
            key: const ValueKey('btn-toc-more'),
            tooltip: '书籍工具',
            onSelected: (action) {
              if (action == 'rename') _renameBookDialog(book);
              if (action == 'offset') _editPageOffsetDialog(book);
              if (action == 'export') _exportPrpak(book);
              if (action == 'delete') _confirmDeleteBook(book);
            },
            itemBuilder: (_) => [
              const PopupMenuItem(
                value: 'rename',
                child: Row(
                  children: [
                    Icon(Icons.drive_file_rename_outline_rounded, size: 17),
                    SizedBox(width: 8),
                    Text('重命名书籍'),
                  ],
                ),
              ),
              PopupMenuItem(
                value: 'offset',
                child: Row(
                  children: [
                    const Icon(Icons.tune_rounded, size: 17),
                    const SizedBox(width: 8),
                    Text('页码偏移 (${formatPageOffset(book.pageOffset)})'),
                  ],
                ),
              ),
              const PopupMenuItem(
                value: 'export',
                child: Row(
                  children: [
                    Icon(Icons.ios_share_rounded, size: 17),
                    SizedBox(width: 8),
                    Text('导出归档'),
                  ],
                ),
              ),
              const PopupMenuItem(
                value: 'delete',
                child: Row(
                  children: [
                    Icon(Icons.delete_outline_rounded, size: 17),
                    SizedBox(width: 8),
                    Text('删除书籍'),
                  ],
                ),
              ),
            ],
            child: IgnorePointer(
              child: LiquidGlassCircleButton(
                size: 38,
                iconSize: 19,
                icon: Icons.more_horiz_rounded,
                semanticLabel: '书籍工具',
                tooltip: '',
                onTap: () {},
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildCategoriesBody(
    PureReadPalette p,
    List<LibraryCategory> categories,
  ) {
    final bookCounts = widget.controller.db.countBooksByCategory(
      space: LibrarySpace.professional,
    );
    final totalBooks = widget.controller.db
        .listBooks(space: LibrarySpace.professional)
        .length;
    final canDelete = categories.length > 1;
    final isHomeMode = widget.onSwitchSpace != null;

    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 920),
        child: _wrapPullToRefresh(
          p,
          refreshKey: const ValueKey('pureread-categories-refresh'),
          child: ListView(
            key: const ValueKey('library-level1-categories'),
            physics: const AlwaysScrollableScrollPhysics(
              parent: BouncingScrollPhysics(),
            ),
            padding: const EdgeInsets.fromLTRB(14, 6, 14, 24),
            children: [
            if (isHomeMode)
              Padding(
                padding: const EdgeInsets.only(bottom: 10, left: 2, right: 2),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        '专业知识库 · 共 ${categories.length} 个分类 · $totalBooks 本书',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 12, color: p.inkMuted),
                      ),
                    ),
                    const SizedBox(width: 8),
                    FilledButton.icon(
                      key: const ValueKey('btn-new-category'),
                      onPressed: _isBusy ? null : () => _createCategoryDialog(),
                      style: FilledButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 11,
                          vertical: 6,
                        ),
                        minimumSize: const Size(0, 32),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(999),
                        ),
                      ),
                      icon: const Icon(
                        Icons.create_new_folder_outlined,
                        size: 14,
                      ),
                      label: const Text('新建分类', style: TextStyle(fontSize: 12)),
                    ),
                  ],
                ),
              ),
            if (categories.isEmpty)
              LiquidGlassSurface(
                tier: LiquidGlassTier.subtle,
                enableShaderRefraction: false,
                borderRadius: BorderRadius.circular(18),
                padding: const EdgeInsets.symmetric(
                  horizontal: 20,
                  vertical: 28,
                ),
                child: Column(
                  children: [
                    Icon(
                      Icons.folder_outlined,
                      size: 30,
                      color: p.inkMuted,
                    ),
                    const SizedBox(height: 10),
                    Text(
                      '暂无分类，点击右上角「新建分类」创建。',
                      textAlign: TextAlign.center,
                      style: TextStyle(fontSize: 13.5, color: p.inkMuted),
                    ),
                  ],
                ),
              )
            else
              for (final cat in categories) ...[
                _buildCategoryCard(
                  p,
                  cat,
                  bookCount: bookCounts[cat.id] ?? 0,
                  canDelete: canDelete,
                ),
                const SizedBox(height: 10),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildCategoryCard(
    PureReadPalette p,
    LibraryCategory cat, {
    required int bookCount,
    required bool canDelete,
  }) {
    return SpringTactileSurface(
      key: ValueKey('category-card-${cat.id}'),
      borderRadius: BorderRadius.circular(18),
      onTap: () => setState(() => _selectedCategoryId = cat.id),
      child: LiquidGlassSurface(
        tier: LiquidGlassTier.standard,
        enableShaderRefraction: false,
        borderRadius: BorderRadius.circular(18),
        padding: const EdgeInsets.fromLTRB(14, 13, 8, 13),
        child: Row(
          children: [
            Container(
              width: 42,
              height: 42,
              decoration: BoxDecoration(
                color: p.surfaceSubtle,
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: p.border),
              ),
              child: Icon(
                bookCount > 0 ? Icons.folder_rounded : Icons.folder_outlined,
                size: 22,
                color: p.inkSecondary,
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    cat.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 15.5,
                      fontWeight: FontWeight.w600,
                      color: p.ink,
                    ),
                  ),
                  const SizedBox(height: 5),
                  Wrap(
                    spacing: 8,
                    runSpacing: 4,
                    children: [
                      _metaChip(p, '$bookCount 本书', highlighted: bookCount > 0),
                      if (cat.discipline.isNotEmpty)
                        _metaChip(p, cat.discipline),
                    ],
                  ),
                ],
              ),
            ),
            PopupMenuButton<String>(
              key: ValueKey('btn-category-more-${cat.id}'),
              tooltip: '分类操作',
              onSelected: (action) {
                if (action == 'import') _importPdfBook(cat);
                if (action == 'rename') _editCategoryDialog(cat);
                if (action == 'delete') _confirmDeleteCategory(cat, bookCount);
              },
              itemBuilder: (_) => [
                const PopupMenuItem(value: 'import', child: Text('导入 PDF')),
                const PopupMenuItem(value: 'rename', child: Text('重命名分类')),
                if (canDelete)
                  const PopupMenuItem(value: 'delete', child: Text('删除分类')),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildBookshelfBody(
    PureReadPalette p,
    LibraryCategory activeCategory,
  ) {
    final books = widget.controller.db.listBooks(categoryId: activeCategory.id);

    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 920),
        child: _wrapPullToRefresh(
          p,
          refreshKey: const ValueKey('pureread-bookshelf-refresh'),
          child: ListView(
            key: const ValueKey('library-level2-books'),
            physics: const AlwaysScrollableScrollPhysics(
              parent: BouncingScrollPhysics(),
            ),
            padding: const EdgeInsets.fromLTRB(14, 6, 14, 24),
            children: [
            if (books.isEmpty)
              LiquidGlassSurface(
                tier: LiquidGlassTier.subtle,
                enableShaderRefraction: false,
                borderRadius: BorderRadius.circular(18),
                padding: const EdgeInsets.symmetric(
                  horizontal: 20,
                  vertical: 28,
                ),
                child: Column(
                  children: [
                    Icon(
                      Icons.auto_stories_outlined,
                      size: 30,
                      color: p.inkMuted,
                    ),
                    const SizedBox(height: 10),
                    Text(
                      '「${activeCategory.name}」暂无书籍，点击右上角「导入 PDF」添加，或将其他分类中的书移入。',
                      textAlign: TextAlign.center,
                      style: TextStyle(fontSize: 13.5, color: p.inkMuted),
                    ),
                  ],
                ),
              )
            else
              for (final book in books) ...[
                _buildBookCard(p, book),
                const SizedBox(height: 10),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildBookCard(PureReadPalette p, PureBook book) {
    final tocs = widget.controller.db.listTocNodes(
      book.id,
      substantiveOnly: true,
    );
    final chapterTargets = BookIndexer.resolveChapterGroups(tocs);
    final bookSummary = BookIndexer.summarizeBookKnowledge(tocs);
    final hasSubsections = _hasSubsections(tocs, chapterTargets, bookSummary);
    final unitWord = hasSubsections ? '节' : '章';

    final String kpChipLabel;
    final bool kpHighlighted;
    if (bookSummary.extractedUnits > 0) {
      kpChipLabel =
          '知识点 ${bookSummary.extractedUnits}/${bookSummary.totalUnits} $unitWord';
      kpHighlighted = true;
    } else if (bookSummary.legacyOwnKeyPointsCount > 0) {
      kpChipLabel =
          '旧版知识点 ${bookSummary.legacyOwnKeyPointsCount} 条（可按节重提）';
      kpHighlighted = true;
    } else {
      kpChipLabel = '未提取知识点';
      kpHighlighted = false;
    }

    return SpringTactileSurface(
      key: ValueKey('book-card-${book.id}'),
      borderRadius: BorderRadius.circular(18),
      onTap: () => setState(() => _selectedBookId = book.id),
      child: LiquidGlassSurface(
        tier: LiquidGlassTier.standard,
        enableShaderRefraction: false,
        borderRadius: BorderRadius.circular(18),
        padding: const EdgeInsets.fromLTRB(16, 14, 10, 14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    book.title,
                    style: TextStyle(
                      fontSize: 15.5,
                      fontWeight: FontWeight.w600,
                      color: p.ink,
                    ),
                  ),
                ),
                PopupMenuButton<String>(
                  key: ValueKey('btn-book-more-${book.id}'),
                  tooltip: '书籍操作',
                  onSelected: (action) {
                    if (action == 'reextract') _reextractBookToc(book);
                    if (action == 'knowledge') {
                      setState(() => _selectedBookId = book.id);
                      WidgetsBinding.instance.addPostFrameCallback((_) {
                        if (mounted) _openBatchKnowledgeSheet(book);
                      });
                    }
                    if (action == 'rename') _renameBookDialog(book);
                    if (action == 'move_category') _moveBookCategorySheet(book);
                    if (action == 'offset') _editPageOffsetDialog(book);
                    if (action == 'export') _exportPrpak(book);
                    if (action == 'delete') _confirmDeleteBook(book);
                  },
                  itemBuilder: (_) => const [
                    PopupMenuItem(value: 'reextract', child: Text('提取目录')),
                    PopupMenuItem(value: 'knowledge', child: Text('提取知识点')),
                    PopupMenuItem(value: 'rename', child: Text('重命名')),
                    PopupMenuItem(value: 'move_category', child: Text('移动分类')),
                    PopupMenuItem(value: 'offset', child: Text('页码偏移')),
                    PopupMenuItem(value: 'export', child: Text('导出归档')),
                    PopupMenuItem(value: 'delete', child: Text('删除')),
                  ],
                ),
              ],
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 6,
              children: [
                _metaChip(p, '正文 ${book.substantivePages} 页'),
                _metaChip(
                  p,
                  tocs.isEmpty
                      ? '待提取目录'
                      : (hasSubsections
                            ? '目录 ${chapterTargets.length} 章 · ${bookSummary.totalUnits} 节'
                            : '目录 ${chapterTargets.length} 章'),
                ),
                _metaChip(p, kpChipLabel, highlighted: kpHighlighted),
                if (widget.controller.isDistillingBook(book.id))
                  Container(
                    key: ValueKey('book-card-distilling-${book.id}'),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 3,
                    ),
                    decoration: BoxDecoration(
                      color: p.accentSoft.withValues(alpha: 0.78),
                      borderRadius: BorderRadius.circular(7),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        LdrsOrbit(size: 11, color: p.ink),
                        const SizedBox(width: 5),
                        Text(
                          '后台提炼中',
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w600,
                            color: p.ink,
                          ),
                        ),
                      ],
                    ),
                  ),
                if (book.pageOffset != 0)
                  _metaChip(p, '偏移 ${formatPageOffset(book.pageOffset)}'),
              ],
            ),
          ],
        ),
      ),
    );
  }

  /// 将扁平目录列表组装为父子可折叠树：
  /// 1) 优先使用有效的 `parentId` 构树；
  /// 2) 当 `parentId` 缺失或失效时，自动按 `level` 向上回溯最近的更高级节点作为父节点；
  /// 3) 带防环与孤立节点兜底保护，确保全书零节点遗漏。
  static List<TocTreeItem> buildTocTree(List<TocNode> nodes) {
    if (nodes.isEmpty) return const [];
    final byId = <String, TocNode>{for (final n in nodes) n.id: n};
    final childrenByParent = <String, List<TocNode>>{};
    final rootNodes = <TocNode>[];
    final levelStack = <({String id, int level})>[];

    for (final node in nodes) {
      String effectiveParent = '';
      if (node.parentId.isNotEmpty &&
          node.parentId != node.id &&
          byId.containsKey(node.parentId)) {
        effectiveParent = node.parentId;
      } else {
        while (levelStack.isNotEmpty && levelStack.last.level >= node.level) {
          levelStack.removeLast();
        }
        if (levelStack.isNotEmpty) {
          effectiveParent = levelStack.last.id;
        }
      }

      if (effectiveParent.isEmpty) {
        rootNodes.add(node);
      } else {
        childrenByParent.putIfAbsent(effectiveParent, () => []).add(node);
      }

      while (levelStack.isNotEmpty && levelStack.last.level >= node.level) {
        levelStack.removeLast();
      }
      levelStack.add((id: node.id, level: node.level));
    }

    final visited = <String>{};

    TocTreeItem buildSubtree(TocNode node, int depth) {
      visited.add(node.id);
      final rawChildren = childrenByParent[node.id] ?? const <TocNode>[];
      final childItems = <TocTreeItem>[];
      for (final child in rawChildren) {
        if (visited.contains(child.id)) continue;
        childItems.add(buildSubtree(child, depth + 1));
      }
      return TocTreeItem(node: node, depth: depth, children: childItems);
    }

    final result = <TocTreeItem>[
      for (final root in rootNodes)
        if (!visited.contains(root.id)) buildSubtree(root, 0),
    ];

    for (final node in nodes) {
      if (!visited.contains(node.id)) {
        result.add(buildSubtree(node, 0));
      }
    }
    return result;
  }

  /// 初始化某本书的默认展开集合：
  /// - 常规「章 -> 节」两层结构：默认全部收起，直接看「章」，点击展开才看见「节」；
  /// - 教材「篇 -> 章 -> 节」三层结构：仅默认展开顶层「篇」以便直接看见「章」，而「章」下属的「节」全部默认收起。
  void _ensureTocTreeInitialized(String bookId, List<TocTreeItem> roots) {
    if (_tocTreeBookId == bookId) return;
    _tocTreeBookId = bookId;
    _expandedTocIds.clear();
    for (final root in roots) {
      if (root.hasChildren && _partHeadingRe.hasMatch(root.node.title.trim())) {
        _expandedTocIds.add(root.node.id);
      }
    }
  }

  List<String> _collectCollapsibleIds(List<TocTreeItem> items) {
    final ids = <String>[];
    void visit(List<TocTreeItem> list) {
      for (final item in list) {
        if (item.hasChildren) {
          ids.add(item.node.id);
          visit(item.children);
        }
      }
    }

    visit(items);
    return ids;
  }

  List<TocTreeItem> _flattenVisibleTocItems(List<TocTreeItem> roots) {
    final visible = <TocTreeItem>[];
    void visit(List<TocTreeItem> list) {
      for (final item in list) {
        visible.add(item);
        if (item.hasChildren && _expandedTocIds.contains(item.node.id)) {
          visit(item.children);
        }
      }
    }

    visit(roots);
    return visible;
  }

  void _toggleTocNodeExpanded(String nodeId) {
    setState(() {
      if (!_expandedTocIds.remove(nodeId)) {
        _expandedTocIds.add(nodeId);
      }
    });
  }

  void _openTocChapter(
    PureBook book,
    TocNode node, {
    int? jumpPage,
    String highlightQuote = '',
  }) {
    final targetPage = (jumpPage ?? node.startPage).clamp(1, 999999);
    widget.controller.recordReadingProgress(
      bookId: book.id,
      physicalPage: targetPage,
      chapterId: node.id,
    );
    _pdfReaderCtrl.setFindBarVisible(false);
    _pdfReaderCtrl.setAnnotationsVisible(false);
    _pdfReaderCtrl.updatePageInfo(targetPage, totalPages: book.totalPages);
    ParagraphRecord? matchedPara;
    if (highlightQuote.trim().isNotEmpty) {
      matchedPara = widget.controller.db.matchParagraphForKeyPoint(
        book.id,
        ChapterKeyPoint(
          title: node.title,
          summary: '',
          page: targetPage,
          quote: highlightQuote,
        ),
      );
    }
    setState(() {
      _selectedChapterId = node.id;
      _activePhysicalPage = targetPage;
      _activeParagraphId = matchedPara?.id ?? '';
      _activeQuote = highlightQuote;
      _activeHighlightBBoxes = matchedPara?.bboxes ?? const [];
      _level4MobileTab = 'pdf';
      _immersiveReader = false;
    });
  }

  Widget _buildBookTocBody(PureReadPalette p, PureBook book) {
    final nodes = widget.controller.db.listTocNodes(
      book.id,
      substantiveOnly: true,
    );
    final hasToc = nodes.isNotEmpty;
    final chapterTargets = BookIndexer.resolveChapterGroups(nodes);
    final bookSummary = BookIndexer.summarizeBookKnowledge(nodes);
    final hasSubsections = _hasSubsections(nodes, chapterTargets, bookSummary);
    final unitWord = hasSubsections ? '节' : '章';

    final String kpStepSublabel;
    if (!hasToc) {
      kpStepSublabel = '请先提取目录';
    } else if (bookSummary.extractedUnits > 0) {
      kpStepSublabel =
          '已提取 ${bookSummary.extractedUnits}/${bookSummary.totalUnits} $unitWord';
    } else if (bookSummary.legacyOwnKeyPointsCount > 0) {
      kpStepSublabel = '待按节提取（共 ${bookSummary.totalUnits} $unitWord）';
    } else {
      kpStepSublabel = hasSubsections
          ? '一键按节深度提炼（共 ${bookSummary.totalUnits} 节）'
          : '按目录逐章提炼';
    }

    final treeRoots = buildTocTree(nodes);
    _ensureTocTreeInitialized(book.id, treeRoots);
    final collapsibleIds = _collectCollapsibleIds(treeRoots);
    final defaultExpandedPartIds = <String>{
      for (final root in treeRoots)
        if (root.hasChildren && _partHeadingRe.hasMatch(root.node.title.trim()))
          root.node.id,
    };
    final hasSubChapterSections = collapsibleIds.any(
      (id) => !defaultExpandedPartIds.contains(id),
    );
    final visibleItems = _flattenVisibleTocItems(treeRoots);
    final allExpanded =
        collapsibleIds.isNotEmpty &&
        collapsibleIds.every(_expandedTocIds.contains);
    final collapseActionLabel = hasSubChapterSections ? '收起节' : '收起全部';

    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 920),
        child: _wrapPullToRefresh(
          p,
          refreshKey: const ValueKey('pureread-toc-refresh'),
          child: ListView(
            key: const ValueKey('library-level3-toc'),
            physics: const AlwaysScrollableScrollPhysics(
              parent: BouncingScrollPhysics(),
            ),
            padding: const EdgeInsets.fromLTRB(14, 6, 14, 24),
            children: [
            // 核心两步工作流卡：① 提取目录 → ② 提取知识点
            LiquidGlassSurface(
              key: const ValueKey('toc-knowledge-workflow-bar'),
              tier: LiquidGlassTier.standard,
              enableShaderRefraction: false,
              borderRadius: BorderRadius.circular(18),
              padding: const EdgeInsets.all(10),
              child: Row(
                children: [
                  Expanded(
                    child: _buildWorkflowStepButton(
                      p,
                      key: const ValueKey('btn-reextract-toc'),
                      stepNumber: '1',
                      label: '提取目录',
                      sublabel: hasToc
                          ? (hasSubsections
                                ? '已提取 ${chapterTargets.length} 章 · ${bookSummary.totalUnits} 节'
                                : '已提取 ${chapterTargets.length} 章')
                          : '点击解析目录',
                      done: hasToc,
                      primary: !hasToc,
                      enabled: !_isBusy,
                      onTap: () => _reextractBookToc(book),
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 6),
                    child: Icon(
                      Icons.arrow_forward_rounded,
                      size: 15,
                      color: p.inkMuted,
                    ),
                  ),
                  Expanded(
                    child: _buildWorkflowStepButton(
                      p,
                      key: const ValueKey('btn-extract-knowledge'),
                      stepNumber: '2',
                      label: '提取知识点',
                      sublabel: kpStepSublabel,
                      done:
                          hasToc &&
                          bookSummary.totalUnits > 0 &&
                          bookSummary.extractedUnits == bookSummary.totalUnits,
                      primary: hasToc,
                      enabled: hasToc && !_isBusy,
                      onTap: () => _openBatchKnowledgeSheet(book),
                    ),
                  ),
                ],
              ),
            ),

            if (visibleItems.isNotEmpty) ...[
              const SizedBox(height: 10),
              Row(
                children: [
                  Text(
                    '目录章节',
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w600,
                      color: p.inkSecondary,
                    ),
                  ),
                  const Spacer(),
                  if (collapsibleIds.isNotEmpty)
                    TextButton.icon(
                      key: const ValueKey('btn-toc-toggle-all'),
                      style: TextButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 4,
                        ),
                        minimumSize: const Size(0, 28),
                      ),
                      onPressed: () {
                        setState(() {
                          if (allExpanded) {
                            _expandedTocIds.clear();
                            if (hasSubChapterSections) {
                              _expandedTocIds.addAll(defaultExpandedPartIds);
                            }
                          } else {
                            _expandedTocIds.addAll(collapsibleIds);
                          }
                        });
                      },
                      icon: Icon(
                        allExpanded
                            ? Icons.unfold_less_rounded
                            : Icons.unfold_more_rounded,
                        size: 15,
                        color: p.inkSecondary,
                      ),
                      label: Text(
                        allExpanded ? collapseActionLabel : '展开全部',
                        style: TextStyle(fontSize: 12, color: p.inkSecondary),
                      ),
                    ),
                ],
              ),
              const SizedBox(height: 4),
            ] else
              const SizedBox(height: 12),

            if (visibleItems.isEmpty)
              LiquidGlassSurface(
                tier: LiquidGlassTier.subtle,
                enableShaderRefraction: false,
                borderRadius: BorderRadius.circular(16),
                padding: const EdgeInsets.all(20),
                child: Text(
                  '尚未识别出目录章节，请先点击上方「1. 提取目录」。',
                  style: TextStyle(fontSize: 13, color: p.inkMuted),
                ),
              )
            else
              for (final item in visibleItems) ...[
                _buildTocNodeRow(
                  p,
                  book,
                  item,
                  nodes,
                  isExpanded: _expandedTocIds.contains(item.node.id),
                ),
                const SizedBox(height: 8),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildWorkflowStepButton(
    PureReadPalette p, {
    required Key key,
    required String stepNumber,
    required String label,
    required String sublabel,
    required bool done,
    required bool primary,
    required bool enabled,
    required VoidCallback onTap,
  }) {
    final bg = primary && enabled
        ? p.ink
        : p.surfaceSubtle.withValues(alpha: enabled ? 0.85 : 0.45);
    final fg = primary && enabled ? p.surface : p.ink;
    final subFg = primary && enabled
        ? p.surface.withValues(alpha: 0.78)
        : p.inkMuted;

    return SpringTactileSurface(
      key: key,
      borderRadius: BorderRadius.circular(13),
      pressedScale: 0.96,
      enabled: enabled,
      onTap: onTap,
      child: Opacity(
        opacity: enabled ? 1.0 : 0.55,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 9),
          decoration: BoxDecoration(
            color: bg,
            borderRadius: BorderRadius.circular(13),
            border: Border.all(
              color: primary && enabled
                  ? p.ink
                  : (done ? p.verifiedInk.withValues(alpha: 0.35) : p.border),
            ),
          ),
          child: Row(
            children: [
              Container(
                width: 22,
                height: 22,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: done
                      ? (primary && enabled
                            ? p.surface.withValues(alpha: 0.20)
                            : p.verifiedBg)
                      : (primary && enabled
                            ? p.surface.withValues(alpha: 0.18)
                            : p.surface),
                ),
                alignment: Alignment.center,
                child: done
                    ? Icon(
                        Icons.check_rounded,
                        size: 14,
                        color: primary && enabled ? p.surface : p.verifiedInk,
                      )
                    : Text(
                        stepNumber,
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w700,
                          color: fg,
                        ),
                      ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: fg,
                      ),
                    ),
                    Text(
                      sublabel,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 10.5, color: subFg),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildTocNodeRow(
    PureReadPalette p,
    PureBook book,
    TocTreeItem item,
    List<TocNode> allNodes, {
    required bool isExpanded,
  }) {
    final node = item.node;
    final status = node.effectiveStatus();
    final indent = (item.depth * 18.0).clamp(0.0, 54.0);
    final summary = BookIndexer.summarizeNodeKnowledge(node, allNodes);
    final isLeaf = BookIndexer.isLeafTocNode(node, allNodes);
    final logicalStart = book.toLogicalPage(node.startPage);
    final logicalEnd = book.toLogicalPage(node.endPage);
    final pageSpan = book.pageOffset != 0 && logicalStart > 0
        ? 'P.$logicalStart–$logicalEnd'
        : 'P.${node.startPage}–${node.endPage}';
    final childUnit = _partHeadingRe.hasMatch(node.title.trim()) ? '章' : '节';
    final isPartNode =
        item.hasChildren && _partHeadingRe.hasMatch(node.title.trim());

    final isDistilling = widget.controller.isDistillingNode(
      book.id,
      node.id,
      isLeaf: isLeaf,
      leafUnits: summary.leafUnits,
    );

    final contentBody = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          node.title,
          style: TextStyle(
            fontSize: item.depth == 0 ? 14.5 : 13.5,
            fontWeight: item.depth == 0 || item.hasChildren
                ? FontWeight.w600
                : FontWeight.w500,
            color: p.ink,
          ),
        ),
        const SizedBox(height: 4),
        Wrap(
          spacing: 8,
          runSpacing: 4,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Text(
              pageSpan,
              style: TextStyle(fontSize: 11.5, color: p.inkMuted),
            ),
            if (item.hasChildren)
              GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () => _toggleTocNodeExpanded(node.id),
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 6,
                    vertical: 1.5,
                  ),
                  decoration: BoxDecoration(
                    color: p.surfaceSubtle,
                    borderRadius: BorderRadius.circular(5),
                  ),
                  child: Text(
                    '${item.children.length} $childUnit',
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w500,
                      color: p.inkSecondary,
                    ),
                  ),
                ),
              ),
            if (isPartNode && summary.extractedUnits > 0)
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 6,
                  vertical: 1.5,
                ),
                decoration: BoxDecoration(
                  color: p.verifiedBg,
                  borderRadius: BorderRadius.circular(5),
                ),
                child: Text(
                  '已提 ${summary.extractedUnits}/${summary.totalUnits} 节',
                  style: TextStyle(
                    fontSize: 10.5,
                    fontWeight: FontWeight.w600,
                    color: p.verifiedInk,
                  ),
                ),
              ),
            if (status != ChapterStatus.unstudied) _statusBadge(p, status),
          ],
        ),
      ],
    );

    // 右侧直接给出清晰的知识点操作（按叶节点 / 含子节父章精确区分，避免假完成与漏小节）
    Widget? trailingAction;
    if (isDistilling) {
      final distillingText = !isLeaf && summary.totalUnits > 1
          ? '提取中 ${summary.extractedUnits}/${summary.totalUnits}'
          : '提取中';
      trailingAction = Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          LdrsOrbit(size: 14, color: p.inkSecondary),
          const SizedBox(width: 5),
          Text(distillingText, style: TextStyle(fontSize: 11, color: p.inkMuted)),
        ],
      );
    } else if (isLeaf) {
      if (node.keyPoints.isNotEmpty) {
        trailingAction = SpringTactileSurface(
          key: ValueKey('btn-view-kp-${node.id}'),
          borderRadius: BorderRadius.circular(999),
          pressedScale: 0.94,
          onTap: () => _openChapterKnowledgeSheet(book, node),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
            decoration: BoxDecoration(
              color: p.verifiedBg,
              borderRadius: BorderRadius.circular(999),
              border: Border.all(color: p.verifiedInk.withValues(alpha: 0.25)),
            ),
            child: Text(
              '${node.keyPoints.length} 知识点',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w600,
                color: p.verifiedInk,
              ),
            ),
          ),
        );
      } else {
        trailingAction = SpringTactileSurface(
          key: ValueKey('btn-distill-kp-${node.id}'),
          borderRadius: BorderRadius.circular(999),
          pressedScale: 0.94,
          enabled: !_isBusy,
          onTap: () => _distillChapter(book, node),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
            decoration: BoxDecoration(
              color: p.surfaceSubtle.withValues(alpha: 0.85),
              borderRadius: BorderRadius.circular(999),
              border: Border.all(color: p.border),
            ),
            child: Text(
              '提知识点',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w500,
                color: p.inkSecondary,
              ),
            ),
          ),
        );
      }
    } else if (!isPartNode) {
      if (summary.extractedUnits == summary.totalUnits &&
          summary.totalUnits > 0) {
        trailingAction = SpringTactileSurface(
          key: ValueKey('btn-view-kp-${node.id}'),
          borderRadius: BorderRadius.circular(999),
          pressedScale: 0.94,
          onTap: () => _openChapterKnowledgeSheet(book, node),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
            decoration: BoxDecoration(
              color: p.verifiedBg,
              borderRadius: BorderRadius.circular(999),
              border: Border.all(color: p.verifiedInk.withValues(alpha: 0.25)),
            ),
            child: Text(
              '共 ${summary.totalKeyPoints} 知识点',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w600,
                color: p.verifiedInk,
              ),
            ),
          ),
        );
      } else if (summary.extractedUnits > 0) {
        trailingAction = SpringTactileSurface(
          key: ValueKey('btn-view-kp-${node.id}'),
          borderRadius: BorderRadius.circular(999),
          pressedScale: 0.94,
          onTap: () => _openChapterKnowledgeSheet(book, node),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
            decoration: BoxDecoration(
              color: p.reviewBg,
              borderRadius: BorderRadius.circular(999),
              border: Border.all(color: p.amberBorder),
            ),
            child: Text(
              '已提 ${summary.extractedUnits}/${summary.totalUnits} 节',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w600,
                color: p.amberInk,
              ),
            ),
          ),
        );
      } else if (summary.legacyOwnKeyPointsCount > 0) {
        trailingAction = SpringTactileSurface(
          key: ValueKey('btn-view-kp-${node.id}'),
          borderRadius: BorderRadius.circular(999),
          pressedScale: 0.94,
          onTap: () => _openChapterKnowledgeSheet(book, node),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
            decoration: BoxDecoration(
              color: p.reviewBg,
              borderRadius: BorderRadius.circular(999),
              border: Border.all(color: p.amberBorder),
            ),
            child: Text(
              '旧版 ${summary.legacyOwnKeyPointsCount} 条 · 按节提',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w600,
                color: p.amberInk,
              ),
            ),
          ),
        );
      } else {
        trailingAction = SpringTactileSurface(
          key: ValueKey('btn-distill-kp-${node.id}'),
          borderRadius: BorderRadius.circular(999),
          pressedScale: 0.94,
          enabled: !_isBusy,
          onTap: () => _distillNodeOrSubsections(
            book,
            node,
            onlyPending: true,
          ),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
            decoration: BoxDecoration(
              color: p.surfaceSubtle.withValues(alpha: 0.85),
              borderRadius: BorderRadius.circular(999),
              border: Border.all(color: p.border),
            ),
            child: Text(
              '提整章 (${summary.totalUnits} 节)',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w500,
                color: p.inkSecondary,
              ),
            ),
          ),
        );
      }
    }

    if (trailingAction != null) {
      trailingAction = ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 152),
        child: trailingAction,
      );
    }

    if (item.hasChildren) {
      return Padding(
        padding: EdgeInsets.only(left: indent),
        child: LiquidGlassSurface(
          tier: LiquidGlassTier.subtle,
          enableShaderRefraction: false,
          borderRadius: BorderRadius.circular(16),
          padding: const EdgeInsets.fromLTRB(6, 8, 12, 8),
          child: Row(
            children: [
              Tooltip(
                message: isExpanded ? '收起子$childUnit' : '展开子$childUnit',
                child: GestureDetector(
                  key: ValueKey('toc-toggle-${node.id}'),
                  behavior: HitTestBehavior.opaque,
                  onTap: () => _toggleTocNodeExpanded(node.id),
                  child: Semantics(
                    button: true,
                    label: isExpanded ? '收起子$childUnit' : '展开子$childUnit',
                    child: SizedBox(
                      width: 34,
                      height: 36,
                      child: Center(
                        child: AnimatedRotation(
                          turns: isExpanded ? 0.25 : 0.0,
                          duration: const Duration(milliseconds: 170),
                          curve: Curves.easeOutCubic,
                          child: Icon(
                            Icons.chevron_right_rounded,
                            size: 20,
                            color: p.inkSecondary,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 2),
              Expanded(
                child: SpringTactileSurface(
                  key: ValueKey('toc-node-${node.id}'),
                  borderRadius: BorderRadius.circular(12),
                  onTap: () => _openTocChapter(book, node),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 4,
                      vertical: 3,
                    ),
                    child: contentBody,
                  ),
                ),
              ),
              if (trailingAction != null) ...[
                const SizedBox(width: 6),
                trailingAction,
              ],
            ],
          ),
        ),
      );
    }

    return Padding(
      padding: EdgeInsets.only(left: indent),
      child: SpringTactileSurface(
        key: ValueKey('toc-node-${node.id}'),
        borderRadius: BorderRadius.circular(16),
        onTap: () => _openTocChapter(book, node),
        child: LiquidGlassSurface(
          tier: LiquidGlassTier.subtle,
          enableShaderRefraction: false,
          borderRadius: BorderRadius.circular(16),
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
          child: Row(
            children: [
              if (item.depth > 0) ...[
                Container(
                  width: 5,
                  height: 5,
                  margin: const EdgeInsets.only(right: 10),
                  decoration: BoxDecoration(
                    color: p.inkMuted.withValues(alpha: 0.5),
                    shape: BoxShape.circle,
                  ),
                ),
              ],
              Expanded(child: contentBody),
              if (trailingAction != null) ...[
                const SizedBox(width: 6),
                trailingAction,
              ],
            ],
          ),
        ),
      ),
    );
  }

  /// 原文精读工作台：唯一紧凑单行顶栏 + 一键 0px 沉浸全屏阅读。
  Widget _buildReaderWorkbench(
    PureReadPalette p,
    PureBook book,
    TocNode chapter,
  ) {
    final pdfTarget = PdfJumpTarget(
      bookId: book.id,
      bookTitle: book.title,
      pdfPath: book.pdfPath,
      physicalPage: _activePhysicalPage,
      logicalPage: book.toLogicalPage(_activePhysicalPage),
      pageOffset: book.pageOffset,
      chapterId: chapter.id,
      chapterTitle: chapter.title,
      paragraphId: _activeParagraphId,
      highlightText: _activeQuote,
      highlightBBoxes: _activeHighlightBBoxes,
    );

    void handleLocateSource(
      KeyPointSourceLocation loc, {
      bool switchMobileToPdf = false,
    }) {
      setState(() {
        _activePhysicalPage = loc.physicalPage;
        _activeParagraphId = loc.paragraphId;
        _activeQuote = loc.quote;
        _activeHighlightBBoxes = loc.bboxes;
        if (switchMobileToPdf) {
          _level4MobileTab = 'pdf';
        }
      });
      _pdfReaderCtrl.jumpToPhysicalPage(loc.physicalPage);
    }

    void handlePdfAskAi(
      String selectedText,
      int physicalPage, {
      bool switchMobileToPoints = false,
    }) {
      _readerAiRequest.value = ReaderAiContext(
        bookTitle: book.title,
        chapterTitle: chapter.title,
        selectedText: selectedText,
        kpTitle: '原书正文选段',
        physicalPage: physicalPage,
        pageLabel: _displayPageLabel(book, physicalPage),
      );
      if (switchMobileToPoints) {
        setState(() => _level4MobileTab = 'points');
      }
    }

    return LayoutBuilder(
      builder: (context, constraints) {
        final isWide = constraints.maxWidth >= 900;

        Widget buildReaderContent() {
          if (isWide) {
            if (_immersiveReader) {
              return PdfEvidenceViewer(
                controller: widget.controller,
                target: pdfTarget,
                embeddedInReader: true,
                immersive: true,
                readerController: _pdfReaderCtrl,
                onPageChanged: (pg) => _activePhysicalPage = pg,
                onCanvasTap: _exitImmersiveReader,
              );
            }
            return ResizableSplitPane(
              key: const ValueKey('library-level4-study-wide'),
              dividerKey: const ValueKey('reader-split-divider'),
              initialRatio: widget.controller.settings.readerSplitRatio,
              defaultRatio: PureReadSettings.defaultReaderSplitRatio,
              minLeftWidth: 320,
              minRightWidth: 300,
              onRatioChangeEnd: (r) => widget.controller.setReaderSplitRatio(r),
              left: PdfEvidenceViewer(
                controller: widget.controller,
                target: pdfTarget,
                embeddedInReader: true,
                immersive: false,
                readerController: _pdfReaderCtrl,
                onPageChanged: (pg) => _activePhysicalPage = pg,
                onAskAiSelection: (txt, pg) => handlePdfAskAi(txt, pg),
              ),
              right: ReaderKnowledgePanel(
                controller: widget.controller,
                book: book,
                chapter: chapter,
                pdfReaderController: _pdfReaderCtrl,
                isBusy: _isBusy,
                includeCheckPanelFooter: true,
                externalAiRequest: _readerAiRequest,
                onLocateSource: (loc) => handleLocateSource(loc),
                onDistillSingle: (target, {overrideModelId}) => _distillChapter(
                  book,
                  target,
                  overrideModelId: overrideModelId,
                ),
                onDistillBatch:
                    (target, {overrideModelId, required onlyPending}) =>
                        _distillNodeOrSubsections(
                          book,
                          target,
                          overrideModelId: overrideModelId,
                          onlyPending: onlyPending,
                        ),
              ),
            );
          }

          return KeyedSubtree(
            key: const ValueKey('library-level4-study-compact'),
            child: switch (_level4MobileTab) {
              'pdf' => PdfEvidenceViewer(
                controller: widget.controller,
                target: pdfTarget,
                embeddedInReader: true,
                immersive: _immersiveReader,
                readerController: _pdfReaderCtrl,
                onPageChanged: (pg) => _activePhysicalPage = pg,
                onCanvasTap: _toggleImmersiveReader,
                onAskAiSelection: (txt, pg) =>
                    handlePdfAskAi(txt, pg, switchMobileToPoints: true),
              ),
              'points' => ReaderKnowledgePanel(
                controller: widget.controller,
                book: book,
                chapter: chapter,
                pdfReaderController: _pdfReaderCtrl,
                isBusy: _isBusy,
                includeCheckPanelFooter: false,
                externalAiRequest: _readerAiRequest,
                onLocateSource: (loc) =>
                    handleLocateSource(loc, switchMobileToPdf: true),
                onDistillSingle: (target, {overrideModelId}) => _distillChapter(
                  book,
                  target,
                  overrideModelId: overrideModelId,
                ),
                onDistillBatch:
                    (target, {overrideModelId, required onlyPending}) =>
                        _distillNodeOrSubsections(
                          book,
                          target,
                          overrideModelId: overrideModelId,
                          onlyPending: onlyPending,
                        ),
              ),
              _ => ListView(
                padding: const EdgeInsets.fromLTRB(12, 8, 12, 20),
                children: [
                  ChapterCheckPanel(
                    controller: widget.controller,
                    book: book,
                    chapter: chapter,
                    onJumpToPage: (page, quote) {
                      handleLocateSource(
                        KeyPointSourceLocation(
                          physicalPage: page,
                          quote: quote,
                        ),
                        switchMobileToPdf: true,
                      );
                    },
                  ),
                ],
              ),
            },
          );
        }

        return Stack(
          children: [
            Column(
              children: [
                ClipRect(
                  child: AnimatedSize(
                    duration: const Duration(milliseconds: 200),
                    curve: Curves.easeOutCubic,
                    child: _immersiveReader
                        ? const SizedBox(
                            key: ValueKey('reader-topbar-hidden'),
                            width: double.infinity,
                            height: 0,
                          )
                        : ListenableBuilder(
                            listenable: _pdfReaderCtrl,
                            builder: (_, _) {
                              final curPhys = _pdfReaderCtrl.currentPhysicalPage;
                              final logi = book.toLogicalPage(curPhys);
                              final compactLabel =
                                  book.pageOffset != 0 && logi > 0
                                  ? 'P.$logi'
                                  : 'P.$curPhys';
                              final wideLabel =
                                  book.pageOffset != 0 && logi > 0
                                  ? 'P.$logi ($curPhys)'
                                  : 'P.$curPhys';
                              final annCount = widget.controller.db
                                  .listAnnotations(
                                    book.id,
                                    physicalPage: curPhys,
                                  )
                                  .length;
                              return isWide
                                  ? _buildWideReaderTopBar(
                                      p,
                                      book: book,
                                      chapter: chapter,
                                      pageLabel: wideLabel,
                                      annotationCount: annCount,
                                    )
                                  : _buildCompactReaderTopBar(
                                      p,
                                      maxWidth: constraints.maxWidth,
                                      book: book,
                                      chapter: chapter,
                                      pageLabel: compactLabel,
                                      annotationCount: annCount,
                                    );
                            },
                          ),
                  ),
                ),
                if (!_immersiveReader &&
                    widget.controller.knowledgeExtraction != null)
                  _buildKnowledgeBatchBanner(p),
                Expanded(child: buildReaderContent()),
              ],
            ),
            if (_immersiveReader)
              Positioned(
                top: 8,
                right: 10,
                child: ListenableBuilder(
                  listenable: _pdfReaderCtrl,
                  builder: (_, _) {
                    final curPhys = _pdfReaderCtrl.currentPhysicalPage;
                    final logi = book.toLogicalPage(curPhys);
                    final compactLabel = book.pageOffset != 0 && logi > 0
                        ? 'P.$logi'
                        : 'P.$curPhys';
                    return SpringTactileSurface(
                      key: const ValueKey('btn-exit-immersive'),
                      borderRadius: BorderRadius.circular(999),
                      pressedScale: 0.92,
                      onTap: _exitImmersiveReader,
                      child: Semantics(
                        button: true,
                        label: '退出沉浸阅读',
                        child: LiquidGlassSurface(
                          tier: LiquidGlassTier.standard,
                          enableShaderRefraction: false,
                          borderRadius: BorderRadius.circular(999),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 5,
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text(
                                compactLabel,
                                style: TextStyle(
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.w600,
                                  color: p.inkSecondary,
                                ),
                              ),
                              const SizedBox(width: 5),
                              Icon(
                                Icons.fullscreen_exit_rounded,
                                size: 16,
                                color: p.ink,
                              ),
                            ],
                          ),
                        ),
                      ),
                    );
                  },
                ),
              ),
          ],
        );
      },
    );
  }

  /// 移动端/窄屏极致紧凑单行阅读顶栏（固定 46px，零溢出）。
  Widget _buildCompactReaderTopBar(
    PureReadPalette p, {
    required double maxWidth,
    required PureBook book,
    required TocNode chapter,
    required String pageLabel,
    required int annotationCount,
  }) {
    final isPdfTab = _level4MobileTab == 'pdf';
    final showInlineFind = isPdfTab && maxWidth >= 350;
    final showPageBadge = isPdfTab && maxWidth >= 320;

    return Container(
      key: const ValueKey('reader-compact-topbar'),
      height: 46,
      padding: const EdgeInsets.symmetric(horizontal: 10),
      decoration: BoxDecoration(
        color: p.surface.withValues(alpha: 0.92),
        border: Border(bottom: BorderSide(color: p.border)),
      ),
      child: Row(
        children: [
          _buildBackButton(
            p,
            size: 32,
            tooltip: widget.enteredFromExternalJump && !_browsedIntoLibrary
                ? '返回上一视图'
                : '返回目录',
          ),
          const SizedBox(width: 6),
          _buildMiniReaderModeSwitch(p),
          const SizedBox(width: 6),
          if (isPdfTab) ...[
            const Spacer(),
            if (showPageBadge)
              SpringTactileSurface(
                key: const ValueKey('btn-reader-page-jump'),
                borderRadius: BorderRadius.circular(7),
                pressedScale: 0.94,
                onTap: () => _openReaderJumpPageDialog(book),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 64),
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 4,
                    ),
                    decoration: BoxDecoration(
                      color: p.surfaceSubtle,
                      borderRadius: BorderRadius.circular(7),
                      border: Border.all(color: p.border),
                    ),
                    child: Text(
                      pageLabel,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w600,
                        color: p.inkSecondary,
                      ),
                    ),
                  ),
                ),
              ),
            if (showInlineFind)
              _compactIconAction(
                p,
                key: const ValueKey('btn-reader-find'),
                icon: Icons.search_rounded,
                tooltip: '页内查找',
                active: _pdfReaderCtrl.showFindBar,
                onTap: _pdfReaderCtrl.toggleFindBar,
              ),
            _compactIconAction(
              p,
              key: const ValueKey('btn-reader-immersive'),
              icon: Icons.fullscreen_rounded,
              tooltip: '沉浸阅读',
              onTap: _toggleImmersiveReader,
            ),
          ] else ...[
            Expanded(
              child: Text(
                chapter.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w500,
                  color: p.inkSecondary,
                ),
              ),
            ),
          ],
          PopupMenuButton<String>(
            key: const ValueKey('btn-reader-more'),
            tooltip: '阅读工具',
            padding: EdgeInsets.zero,
            onSelected: (action) {
              switch (action) {
                case 'toc':
                  _openBookTocFromReader();
                case 'find':
                  if (_level4MobileTab != 'pdf') {
                    setState(() => _level4MobileTab = 'pdf');
                    _pdfReaderCtrl.setFindBarVisible(true);
                  } else {
                    _pdfReaderCtrl.toggleFindBar();
                  }
                case 'jump':
                  _openReaderJumpPageDialog(book);
                case 'annotations':
                  if (_level4MobileTab != 'pdf') {
                    setState(() => _level4MobileTab = 'pdf');
                    _pdfReaderCtrl.setAnnotationsVisible(true);
                  } else {
                    _pdfReaderCtrl.toggleAnnotations();
                  }
                case 'add_note':
                  if (_level4MobileTab != 'pdf') {
                    setState(() => _level4MobileTab = 'pdf');
                    WidgetsBinding.instance.addPostFrameCallback((_) {
                      if (mounted) _pdfReaderCtrl.openAddAnnotation();
                    });
                  } else {
                    _pdfReaderCtrl.openAddAnnotation();
                  }
                case 'offset':
                  _editPageOffsetDialog(book);
              }
            },
            itemBuilder: (_) => [
              const PopupMenuItem(
                value: 'toc',
                child: Row(
                  children: [
                    Icon(Icons.format_list_bulleted_rounded, size: 17),
                    SizedBox(width: 8),
                    Text('全书目录'),
                  ],
                ),
              ),
              if (!showInlineFind)
                const PopupMenuItem(
                  value: 'find',
                  child: Row(
                    children: [
                      Icon(Icons.search_rounded, size: 17),
                      SizedBox(width: 8),
                      Text('页内查找'),
                    ],
                  ),
                ),
              if (!showPageBadge)
                PopupMenuItem(
                  value: 'jump',
                  child: Row(
                    children: [
                      const Icon(Icons.find_in_page_outlined, size: 17),
                      const SizedBox(width: 8),
                      Text('跳转页码 ($pageLabel)'),
                    ],
                  ),
                ),
              PopupMenuItem(
                value: 'annotations',
                child: Row(
                  children: [
                    const Icon(Icons.bookmark_border_rounded, size: 17),
                    const SizedBox(width: 8),
                    Text('本页批注 ($annotationCount)'),
                  ],
                ),
              ),
              const PopupMenuItem(
                value: 'add_note',
                child: Row(
                  children: [
                    Icon(Icons.edit_note_rounded, size: 17),
                    SizedBox(width: 8),
                    Text('新增批注'),
                  ],
                ),
              ),
              PopupMenuItem(
                value: 'offset',
                child: Row(
                  children: [
                    const Icon(Icons.tune_rounded, size: 17),
                    const SizedBox(width: 8),
                    Text('校准页码 (${formatPageOffset(book.pageOffset)})'),
                  ],
                ),
              ),
            ],
            child: SizedBox(
              width: 30,
              height: 30,
              child: Center(
                child: Icon(
                  Icons.more_horiz_rounded,
                  size: 18,
                  color: p.inkSecondary,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// 桌面/宽屏单行阅读顶栏（48px）。
  Widget _buildWideReaderTopBar(
    PureReadPalette p, {
    required PureBook book,
    required TocNode chapter,
    required String pageLabel,
    required int annotationCount,
  }) {
    return Container(
      key: const ValueKey('reader-compact-topbar'),
      height: 48,
      padding: const EdgeInsets.symmetric(horizontal: 12),
      decoration: BoxDecoration(
        color: p.surface.withValues(alpha: 0.94),
        border: Border(bottom: BorderSide(color: p.border)),
      ),
      child: Row(
        children: [
          _buildBackButton(
            p,
            size: 34,
            tooltip: widget.enteredFromExternalJump && !_browsedIntoLibrary
                ? '返回上一视图'
                : '返回目录',
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              '${book.title} · ${chapter.title}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 13.5,
                fontWeight: FontWeight.w600,
                color: p.ink,
              ),
            ),
          ),
          const SizedBox(width: 8),
          SpringTactileSurface(
            key: const ValueKey('btn-reader-page-jump'),
            borderRadius: BorderRadius.circular(7),
            pressedScale: 0.94,
            onTap: () => _openReaderJumpPageDialog(book),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
              decoration: BoxDecoration(
                color: p.surfaceSubtle,
                borderRadius: BorderRadius.circular(7),
                border: Border.all(color: p.border),
              ),
              child: Text(
                pageLabel,
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w600,
                  color: p.inkSecondary,
                ),
              ),
            ),
          ),
          const SizedBox(width: 4),
          _compactIconAction(
            p,
            key: const ValueKey('btn-reader-toc'),
            icon: Icons.format_list_bulleted_rounded,
            tooltip: '查看目录',
            size: 32,
            onTap: _openBookTocFromReader,
          ),
          _compactIconAction(
            p,
            key: const ValueKey('btn-reader-find'),
            icon: Icons.search_rounded,
            tooltip: '页内查找',
            size: 32,
            active: _pdfReaderCtrl.showFindBar,
            onTap: _pdfReaderCtrl.toggleFindBar,
          ),
          _compactIconAction(
            p,
            key: const ValueKey('btn-reader-annotations'),
            icon: _pdfReaderCtrl.showAnnotations
                ? Icons.bookmark_rounded
                : Icons.bookmark_border_rounded,
            tooltip: '精读批注 ($annotationCount)',
            size: 32,
            active: _pdfReaderCtrl.showAnnotations,
            onTap: _pdfReaderCtrl.toggleAnnotations,
          ),
          _compactIconAction(
            p,
            key: const ValueKey('btn-reader-add-note'),
            icon: Icons.edit_note_rounded,
            tooltip: '新增批注',
            size: 32,
            onTap: _pdfReaderCtrl.openAddAnnotation,
          ),
          _compactIconAction(
            p,
            key: const ValueKey('btn-reader-immersive'),
            icon: Icons.fullscreen_rounded,
            tooltip: '沉浸阅读',
            size: 32,
            onTap: _toggleImmersiveReader,
          ),
        ],
      ),
    );
  }

  /// 嵌在移动端阅读顶栏内的紧凑三段切换胶囊：原文 | 知识点 | 复盘。
  Widget _buildMiniReaderModeSwitch(PureReadPalette p) {
    const tabs = [
      (value: 'pdf', label: '原文', width: 36.0, key: ValueKey('study-tab-pdf')),
      (
        value: 'points',
        label: '知识点',
        width: 46.0,
        key: ValueKey('study-tab-points'),
      ),
      (
        value: 'check',
        label: '复盘',
        width: 36.0,
        key: ValueKey('study-tab-check'),
      ),
    ];
    return Container(
      height: 30,
      padding: const EdgeInsets.all(2),
      decoration: BoxDecoration(
        color: p.surfaceSubtle,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: p.border),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (final item in tabs)
            GestureDetector(
              key: item.key,
              behavior: HitTestBehavior.opaque,
              onTap: () => setState(() => _level4MobileTab = item.value),
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 160),
                curve: Curves.easeOutCubic,
                width: item.width,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: _level4MobileTab == item.value
                      ? p.surface
                      : Colors.transparent,
                  borderRadius: BorderRadius.circular(7.5),
                  boxShadow: _level4MobileTab == item.value
                      ? [
                          BoxShadow(
                            color: p.glassShadow.withValues(alpha: 0.08),
                            blurRadius: 4,
                            offset: const Offset(0, 1),
                          ),
                        ]
                      : null,
                ),
                child: Text(
                  item.label,
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: _level4MobileTab == item.value
                        ? FontWeight.w600
                        : FontWeight.w500,
                    color: _level4MobileTab == item.value
                        ? p.ink
                        : p.inkMuted,
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _compactIconAction(
    PureReadPalette p, {
    Key? key,
    required IconData icon,
    required String tooltip,
    required VoidCallback onTap,
    bool active = false,
    double size = 28,
  }) {
    return Tooltip(
      message: tooltip,
      child: InkWell(
        key: key,
        borderRadius: BorderRadius.circular(8),
        splashColor: Colors.transparent,
        highlightColor: p.ink.withValues(alpha: 0.06),
        hoverColor: Colors.transparent,
        focusColor: Colors.transparent,
        onTap: onTap,
        child: SizedBox(
          width: size,
          height: size,
          child: Center(
            child: Icon(
              icon,
              size: 17,
              color: active ? p.ink : p.inkSecondary,
            ),
          ),
        ),
      ),
    );
  }

  Widget _statusBadge(PureReadPalette p, ChapterStatus status) {
    final (bg, fg) = switch (status) {
      ChapterStatus.unstudied => (p.surfaceSubtle, p.inkMuted),
      ChapterStatus.needsReview => (p.reviewBg, p.reviewInk),
      ChapterStatus.verified => (p.verifiedBg, p.verifiedInk),
      ChapterStatus.dueReview => (p.dueBg, p.dueInk),
    };
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(
        status.label,
        style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w600, color: fg),
      ),
    );
  }

  Widget _metaChip(
    PureReadPalette p,
    String label, {
    bool highlighted = false,
  }) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2.5),
      decoration: BoxDecoration(
        color: highlighted ? p.verifiedBg : p.surfaceSubtle,
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(
        label,
        style: TextStyle(
          fontSize: 11.5,
          fontWeight: highlighted ? FontWeight.w600 : FontWeight.w400,
          color: highlighted ? p.verifiedInk : p.inkMuted,
        ),
      ),
    );
  }
}

class _CategoryEditorDialog extends StatefulWidget {
  const _CategoryEditorDialog({
    this.initialName = '',
    this.initialDiscipline = '',
    this.isEditing = false,
  });

  final String initialName;
  final String initialDiscipline;
  final bool isEditing;

  @override
  State<_CategoryEditorDialog> createState() => _CategoryEditorDialogState();
}

class _CategoryEditorDialogState extends State<_CategoryEditorDialog> {
  late final TextEditingController _nameCtrl;
  late final TextEditingController _discCtrl;

  @override
  void initState() {
    super.initState();
    _nameCtrl = TextEditingController(text: widget.initialName);
    _discCtrl = TextEditingController(text: widget.initialDiscipline);
    _nameCtrl.addListener(_onChanged);
  }

  void _onChanged() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _nameCtrl.removeListener(_onChanged);
    _nameCtrl.dispose();
    _discCtrl.dispose();
    super.dispose();
  }

  void _submit() {
    final name = _nameCtrl.text.trim();
    if (name.isEmpty) return;
    Navigator.of(context).pop((
      name: name,
      discipline: _discCtrl.text.trim(),
    ));
  }

  @override
  Widget build(BuildContext context) {
    final canSubmit = _nameCtrl.text.trim().isNotEmpty;
    return AlertDialog(
      key: const ValueKey('category-editor-dialog'),
      title: Text(widget.isEditing ? '编辑分类' : '新建分类'),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 360),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              key: const ValueKey('input-category-name'),
              controller: _nameCtrl,
              autofocus: true,
              textInputAction: TextInputAction.next,
              decoration: const InputDecoration(
                labelText: '分类名称',
                hintText: '例如：临床医学、法学、计算机',
              ),
              onSubmitted: (_) => _submit(),
            ),
            const SizedBox(height: 12),
            TextField(
              key: const ValueKey('input-category-discipline'),
              controller: _discCtrl,
              textInputAction: TextInputAction.done,
              decoration: const InputDecoration(
                labelText: '所属领域（可选）',
                hintText: '留空默认通用学术',
              ),
              onSubmitted: (_) => _submit(),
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
          key: const ValueKey('btn-confirm-category'),
          onPressed: canSubmit ? _submit : null,
          child: Text(widget.isEditing ? '保存' : '创建'),
        ),
      ],
    );
  }
}

class _PageOffsetDialog extends StatefulWidget {
  const _PageOffsetDialog({required this.initialOffset});

  final int initialOffset;

  @override
  State<_PageOffsetDialog> createState() => _PageOffsetDialogState();
}

class _PageOffsetDialogState extends State<_PageOffsetDialog> {
  late final TextEditingController _ctrl;

  @override
  void initState() {
    super.initState();
    _ctrl = TextEditingController(text: '${widget.initialOffset}');
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('校准页码偏移'),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 360),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              '显示页码 = PDF 物理页码 - 偏移量。\n例如正文第 1 页位于 PDF 第 18 页，则偏移量设为 17（展示为 +17）。',
              style: TextStyle(fontSize: 12.5, height: 1.5),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _ctrl,
              keyboardType: const TextInputType.numberWithOptions(signed: true),
              decoration: const InputDecoration(labelText: '页码偏移量'),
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
          onPressed: () =>
              Navigator.of(context).pop(int.tryParse(_ctrl.text.trim())),
          child: const Text('应用'),
        ),
      ],
    );
  }
}

class _ReaderJumpPageDialog extends StatefulWidget {
  const _ReaderJumpPageDialog({
    required this.currentPhysicalPage,
    required this.pageOffset,
    required this.totalPages,
  });

  final int currentPhysicalPage;
  final int pageOffset;
  final int totalPages;

  @override
  State<_ReaderJumpPageDialog> createState() => _ReaderJumpPageDialogState();
}

class _ReaderJumpPageDialogState extends State<_ReaderJumpPageDialog> {
  late bool _inputIsLogical;
  late final TextEditingController _ctrl;

  @override
  void initState() {
    super.initState();
    final logical = widget.currentPhysicalPage - widget.pageOffset;
    _inputIsLogical = widget.pageOffset != 0 && logical > 0;
    _ctrl = TextEditingController(
      text: '${_inputIsLogical ? logical : widget.currentPhysicalPage}',
    );
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  void _submit() {
    final parsed = int.tryParse(_ctrl.text.trim());
    if (parsed == null) {
      Navigator.of(context).pop();
      return;
    }
    final targetPhysical = _inputIsLogical
        ? (parsed + widget.pageOffset)
        : parsed;
    Navigator.of(context).pop(targetPhysical);
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('跳转页码'),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 320),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (widget.pageOffset != 0) ...[
              Wrap(
                spacing: 8,
                runSpacing: 6,
                children: [
                  ChoiceChip(
                    label: const Text('书本页码', style: TextStyle(fontSize: 12)),
                    selected: _inputIsLogical,
                    onSelected: (_) => setState(() => _inputIsLogical = true),
                  ),
                  ChoiceChip(
                    label: const Text('PDF 物理页', style: TextStyle(fontSize: 12)),
                    selected: !_inputIsLogical,
                    onSelected: (_) => setState(() => _inputIsLogical = false),
                  ),
                ],
              ),
              const SizedBox(height: 10),
            ],
            TextField(
              key: const ValueKey('input-reader-jump-page'),
              controller: _ctrl,
              autofocus: true,
              keyboardType: TextInputType.number,
              decoration: InputDecoration(
                labelText: _inputIsLogical ? '书本印刷页码' : 'PDF 物理页码',
                helperText: widget.totalPages > 0
                    ? '全书共 ${widget.totalPages} 页${widget.pageOffset != 0 ? ' · 偏移 ${LibraryPageState.formatPageOffset(widget.pageOffset)}' : ''}'
                    : null,
              ),
              onSubmitted: (_) => _submit(),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(onPressed: _submit, child: const Text('跳转')),
      ],
    );
  }
}

class _BookRenameDialog extends StatefulWidget {
  const _BookRenameDialog({required this.initialTitle});

  final String initialTitle;

  @override
  State<_BookRenameDialog> createState() => _BookRenameDialogState();
}

class _BookRenameDialogState extends State<_BookRenameDialog> {
  late final TextEditingController _titleCtrl;

  @override
  void initState() {
    super.initState();
    _titleCtrl = TextEditingController(text: widget.initialTitle);
    _titleCtrl.addListener(_onChanged);
  }

  void _onChanged() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _titleCtrl.removeListener(_onChanged);
    _titleCtrl.dispose();
    super.dispose();
  }

  void _submit() {
    final trimmed = _titleCtrl.text.trim();
    if (trimmed.isEmpty) return;
    Navigator.of(context).pop(trimmed);
  }

  @override
  Widget build(BuildContext context) {
    final canSubmit = _titleCtrl.text.trim().isNotEmpty;
    return AlertDialog(
      key: const ValueKey('book-rename-dialog'),
      title: const Text('重命名书籍'),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 360),
        child: TextField(
          key: const ValueKey('input-book-title'),
          controller: _titleCtrl,
          autofocus: true,
          textInputAction: TextInputAction.done,
          decoration: const InputDecoration(
            labelText: '书籍名称',
            hintText: '请输入新的书籍名称',
          ),
          onSubmitted: (_) => _submit(),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          key: const ValueKey('btn-confirm-rename-book'),
          onPressed: canSubmit ? _submit : null,
          child: const Text('保存'),
        ),
      ],
    );
  }
}
