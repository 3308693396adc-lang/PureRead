import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../ai/deepseek_client.dart';
import '../data/models.dart';
import '../novel/novel_paginator.dart';
import '../novel/novel_toc_recognizer.dart';
import '../state/pureread_controller.dart';
import '../theme/pureread_theme.dart';
import 'liquid_glass.dart';
import 'novel_page_curl_view.dart';

/// 纸面阅读器调色板（极简纯正纸感，零花哨装饰）。
class _NovelPaperPalette {
  const _NovelPaperPalette({
    required this.bg,
    required this.ink,
    required this.muted,
    required this.isDark,
  });

  final Color bg;
  final Color ink;
  final Color muted;
  final bool isDark;

  static _NovelPaperPalette resolve(
    NovelReaderTheme theme,
    Brightness systemBrightness,
  ) {
    final effective = switch (theme) {
      NovelReaderTheme.system =>
        systemBrightness == Brightness.dark
            ? NovelReaderTheme.deepNight
            : NovelReaderTheme.paperWhite,
      _ => theme,
    };
    return switch (effective) {
      NovelReaderTheme.paperWhite => const _NovelPaperPalette(
        bg: Color(0xFFFAF9F6),
        ink: Color(0xFF1F2329),
        muted: Color(0xFF7B828E),
        isDark: false,
      ),
      NovelReaderTheme.warmPaper => const _NovelPaperPalette(
        bg: Color(0xFFF3ECD8),
        ink: Color(0xFF33291E),
        muted: Color(0xFF83735E),
        isDark: false,
      ),
      NovelReaderTheme.deepNight => const _NovelPaperPalette(
        bg: Color(0xFF12151B),
        ink: Color(0xFFC9D1DC),
        muted: Color(0xFF727C8C),
        isDark: true,
      ),
      NovelReaderTheme.system => const _NovelPaperPalette(
        bg: Color(0xFFFAF9F6),
        ink: Color(0xFF1F2329),
        muted: Color(0xFF7B828E),
        isDark: false,
      ),
    };
  }
}

/// Pure 极简流式小说沉浸阅读器：
/// - 默认全屏零遮挡纯净纸面，轻点中央呼出透明液态玻璃顶栏与底栏；
/// - 支持左右精确分页翻页（点按/滑动/键盘方向键）与上下流畅滚动两种模式；
/// - 内置完整整本目录抽屉（支持搜索、卷章两级展示、正序/倒序与一键重新识别目录）；
/// - 顶栏右上角透明玻璃小圆圈一键唤起「防剧透 AI 伴读」（严格只读当前章及之前正文）。
class NovelReaderPage extends StatefulWidget {
  const NovelReaderPage({
    super.key,
    required this.controller,
    required this.bookId,
    this.initialChapterIndex,
    this.onClose,
  });

  final PureReadController controller;
  final String bookId;
  final int? initialChapterIndex;
  final VoidCallback? onClose;

  @override
  State<NovelReaderPage> createState() => _NovelReaderPageState();
}

class _NovelReaderPageState extends State<NovelReaderPage> {
  final FocusNode _keyboardFocus = FocusNode();
  final ScrollController _scrollCtrl = ScrollController();
  final NovelPageTurnController _pageTurnCtrl = NovelPageTurnController();
  final NovelPaginationCache _paginationCache = NovelPaginationCache(
    maxEntries: 12,
  );
  final Map<int, NovelChapter> _chapterCache = <int, NovelChapter>{};

  PureBook? _book;
  List<TocNode> _tocNodes = const [];
  NovelChapter? _chapter;
  int _chapterIndex = 1;
  int _totalChapters = 1;
  double _inChapterProgress = 0.0;
  bool _loading = true;
  String? _loadError;

  bool _overlayVisible = false;
  String _activeBottomPanel = ''; // '' | 'typography' | 'theme'

  List<NovelPageSlice> _pagedSlices = const [];
  List<NovelPageSlice>? _prevChapterSlices;
  List<NovelPageSlice>? _nextChapterSlices;
  int _currentPageInChapter = 0;
  bool _pendingJumpToLastPage = false;
  String? _paginationLayoutKey;
  int? _paginatingChapter;
  int _paginationTicket = 0;
  final Map<int, int> _chapterPageCounts = {};
  final List<int> _pagesBeforeChapter = [0];
  List<int> _wordsBeforeChapter = const [0];
  NovelChapter? _scrollParagraphChapter;
  List<String> _scrollParagraphs = const [];
  bool _closing = false;

  // 滚动模式防冲突短按检测
  int? _scrollTapPointer;
  Offset _scrollTapDownPos = Offset.zero;
  bool _scrollTapMoved = false;

  // 监听控制器最小变更快照（防止后台同步/保存进度回流导致整页卡顿重建）
  late NovelReaderPrefs _lastObservedPrefs;
  String _lastObservedBookTitle = '';

  Timer? _progressDebounce;

  @override
  void initState() {
    super.initState();
    _lastObservedPrefs = widget.controller.novelReaderPrefs;
    _scrollCtrl.addListener(_onScrollChanged);
    widget.controller.addListener(_onControllerChanged);
    unawaited(_initLoad());
  }

  @override
  void dispose() {
    _paginationTicket++;
    _progressDebounce?.cancel();
    if (!_closing) _flushProgressQuietly();
    widget.controller.removeListener(_onControllerChanged);
    _scrollCtrl.removeListener(_onScrollChanged);
    _scrollCtrl.dispose();
    _keyboardFocus.dispose();
    super.dispose();
  }

  void _onControllerChanged() {
    if (!mounted || _closing) return;
    final nextPrefs = widget.controller.novelReaderPrefs;
    final prefsChanged = nextPrefs != _lastObservedPrefs;
    if (prefsChanged) {
      if (nextPrefs.pageTurnMode == NovelPageTurnMode.scroll) {
        _cancelPagination();
        _scheduleRestoreScrollPosition(_inChapterProgress);
      }
      _lastObservedPrefs = nextPrefs;
      setState(() {});
      return;
    }
    // 仅在书名变更等实质元数据变化时轻量同步，绝不因进度写入或后台同步心跳触发整页重建
    final fresh = widget.controller.db.getBook(widget.bookId);
    if (fresh != null && fresh.title != _lastObservedBookTitle) {
      _lastObservedBookTitle = fresh.title;
      setState(() {
        _book = fresh;
      });
    }
  }

  NovelChapter? _getChapterCached(String bookId, int chapterIndex) {
    if (chapterIndex < 1 || chapterIndex > _totalChapters) return null;
    final cached = _chapterCache[chapterIndex];
    if (cached != null) return cached;
    final loaded = widget.controller.db.getNovelChapter(bookId, chapterIndex);
    if (loaded != null) {
      _chapterCache[chapterIndex] = loaded;
      // 保留最多 12 章正文在内存，防止占用过多内存
      if (_chapterCache.length > 12) {
        final farthestKey = _chapterCache.keys.reduce(
          (a, b) =>
              (a - _chapterIndex).abs() >= (b - _chapterIndex).abs() ? a : b,
        );
        _chapterCache.remove(farthestKey);
      }
    }
    return loaded;
  }

  Future<void> _initLoad() async {
    setState(() {
      _loading = true;
      _loadError = null;
    });
    try {
      var book = widget.controller.db.getBook(widget.bookId);
      if (book == null) {
        if (mounted) {
          setState(() {
            _loading = false;
            _loadError = '未找到该书籍';
          });
        }
        return;
      }

      if (!widget.controller.db.hasNovelChapters(book.id)) {
        final ok = await widget.controller.novelImporter
            .ensureNovelChaptersLoaded(book.id);
        if (!ok) {
          if (mounted) {
            setState(() {
              _book = book;
              _loading = false;
              _loadError = '本地原书文件尚未同步就绪，请先在设置中同步或重新导入原文件';
            });
          }
          return;
        }
        book = widget.controller.db.getBook(widget.bookId) ?? book;
      }

      final wordOffsets = _loadWordOffsets(book.id);
      final total = math.max(1, wordOffsets.length - 1);
      final targetIdx = (widget.initialChapterIndex ?? book.lastReadPage).clamp(
        1,
        total,
      );
      final ch = widget.controller.db.getNovelChapter(book.id, targetIdx);
      final tocs = widget.controller.db.listTocNodes(book.id);

      if (!mounted) return;
      _chapterCache.clear();
      if (ch != null) _chapterCache[targetIdx] = ch;
      _lastObservedBookTitle = book.title;

      setState(() {
        _book = book;
        _tocNodes = tocs;
        _totalChapters = total;
        _wordsBeforeChapter = wordOffsets;
        _chapterIndex = targetIdx;
        _chapter = ch;
        _inChapterProgress = widget.initialChapterIndex != null
            ? 0.0
            : book!.lastReadProgress.clamp(0.0, 1.0);
        _loading = false;
        _cancelPagination();
      });

      if (widget.controller.novelReaderPrefs.pageTurnMode ==
          NovelPageTurnMode.scroll) {
        _scheduleRestoreScrollPosition(_inChapterProgress);
      }
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && !_closing) _flushProgressQuietly();
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _loadError = '加载小说失败：$e';
      });
    }
  }

  void _scheduleRestoreScrollPosition(double ratio) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scrollCtrl.hasClients) return;
      final maxExtent = _scrollCtrl.position.maxScrollExtent;
      final target = (maxExtent * ratio.clamp(0.0, 1.0)).clamp(0.0, maxExtent);
      _scrollCtrl.jumpTo(target);
    });
  }

  void _onScrollChanged() {
    if (!_scrollCtrl.hasClients) return;
    final maxExtent = _scrollCtrl.position.maxScrollExtent;
    final ratio = maxExtent <= 0
        ? 0.0
        : (_scrollCtrl.offset / maxExtent).clamp(0.0, 1.0);
    if ((ratio - _inChapterProgress).abs() > 0.015) {
      _inChapterProgress = ratio;
      _scheduleSaveProgress();
      if (mounted) setState(() {});
    }
  }

  void _scheduleSaveProgress() {
    _progressDebounce?.cancel();
    _progressDebounce = Timer(
      const Duration(milliseconds: 1200),
      _flushProgressQuietly,
    );
  }

  /// 静默落盘当前章页进度并安排防抖云同步，绝不广播全局 UI 重建导致翻页掉帧。
  void _flushProgressQuietly() {
    final book = _book;
    if (book == null || _chapter == null) return;
    widget.controller.db.updateBookReadingProgress(
      bookId: book.id,
      physicalPage: _chapterIndex,
      chapterId: _chapter?.tocNodeId ?? '${book.id}_ch_$_chapterIndex',
      readProgress: _inChapterProgress.clamp(0.0, 1.0),
      updateGlobalLastActive: true,
    );
    widget.controller.cloudSync.scheduleAutoSyncIfEnabled();
  }

  void _jumpToChapter(
    int nextIndex, {
    double initialProgress = 0.0,
    bool landOnLastPage = false,
  }) {
    final book = _book;
    if (book == null) return;
    final clamped = nextIndex.clamp(1, _totalChapters);
    final ch = _getChapterCached(book.id, clamped);
    if (ch == null) return;

    setState(() {
      _chapterIndex = clamped;
      _chapter = ch;
      _inChapterProgress = landOnLastPage
          ? 1.0
          : initialProgress.clamp(0.0, 1.0);
      _pendingJumpToLastPage = landOnLastPage;
      _cancelPagination();
    });

    if (widget.controller.novelReaderPrefs.pageTurnMode ==
        NovelPageTurnMode.scroll) {
      _scheduleRestoreScrollPosition(_inChapterProgress);
    }
    _scheduleSaveProgress();
  }

  bool get _hasPrevPaged =>
      _pagedSlices.isNotEmpty &&
      (_currentPageInChapter > 0 || _chapterIndex > 1);

  bool get _hasNextPaged =>
      _pagedSlices.isNotEmpty &&
      (_currentPageInChapter + 1 < _pagedSlices.length ||
          _chapterIndex < _totalChapters);

  void _commitNextPageOrChapter() {
    if (_currentPageInChapter + 1 < _pagedSlices.length) {
      setState(() {
        _currentPageInChapter++;
        _inChapterProgress = _pagedSlices.length <= 1
            ? 1.0
            : _currentPageInChapter / (_pagedSlices.length - 1);
      });
      _scheduleSaveProgress();
    } else if (_chapterIndex < _totalChapters) {
      _jumpToChapter(_chapterIndex + 1);
    } else {
      _showHint('已读完全书');
    }
  }

  void _commitPrevPageOrChapter() {
    if (_currentPageInChapter > 0) {
      setState(() {
        _currentPageInChapter--;
        _inChapterProgress = _pagedSlices.length <= 1
            ? 0.0
            : _currentPageInChapter / (_pagedSlices.length - 1);
      });
      _scheduleSaveProgress();
    } else if (_chapterIndex > 1) {
      _jumpToChapter(_chapterIndex - 1, landOnLastPage: true);
    } else {
      _showHint('已是第一页');
    }
  }

  void _nextPageOrChapter() {
    if (_overlayVisible) {
      setState(() {
        _overlayVisible = false;
        _activeBottomPanel = '';
      });
      return;
    }
    final mode = widget.controller.novelReaderPrefs.pageTurnMode;
    if (mode == NovelPageTurnMode.scroll) {
      if (_scrollCtrl.hasClients) {
        final step = _scrollCtrl.position.viewportDimension * 0.85;
        final nextOffset = _scrollCtrl.offset + step;
        if (nextOffset < _scrollCtrl.position.maxScrollExtent - 8) {
          unawaited(
            _scrollCtrl.animateTo(
              nextOffset.clamp(0.0, _scrollCtrl.position.maxScrollExtent),
              duration: const Duration(milliseconds: 220),
              curve: Curves.easeOutCubic,
            ),
          );
          return;
        }
      }
      if (_chapterIndex < _totalChapters) {
        _jumpToChapter(_chapterIndex + 1);
      } else {
        _showHint('已是最后一章');
      }
      return;
    }
    _pageTurnCtrl.turnNext();
  }

  void _prevPageOrChapter() {
    if (_overlayVisible) {
      setState(() {
        _overlayVisible = false;
        _activeBottomPanel = '';
      });
      return;
    }
    final mode = widget.controller.novelReaderPrefs.pageTurnMode;
    if (mode == NovelPageTurnMode.scroll) {
      if (_scrollCtrl.hasClients && _scrollCtrl.offset > 8) {
        final step = _scrollCtrl.position.viewportDimension * 0.85;
        unawaited(
          _scrollCtrl.animateTo(
            (_scrollCtrl.offset - step).clamp(
              0.0,
              _scrollCtrl.position.maxScrollExtent,
            ),
            duration: const Duration(milliseconds: 220),
            curve: Curves.easeOutCubic,
          ),
        );
        return;
      }
      if (_chapterIndex > 1) {
        _jumpToChapter(_chapterIndex - 1);
      } else {
        _showHint('已是第一章');
      }
      return;
    }
    _pageTurnCtrl.turnPrev();
  }

  void _toggleOverlay() {
    setState(() {
      _overlayVisible = !_overlayVisible;
      if (!_overlayVisible) _activeBottomPanel = '';
    });
  }

  void _dismissOverlay() {
    if (!_overlayVisible) return;
    setState(() {
      _overlayVisible = false;
      _activeBottomPanel = '';
    });
  }

  void _showHint(String msg) {
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger == null) return;
    messenger
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          duration: const Duration(milliseconds: 1400),
          content: Text(msg),
        ),
      );
  }

  void _handleClose() {
    if (_closing) return;
    final navigator = Navigator.of(context);
    final onClose = widget.onClose;
    if (onClose == null && !navigator.canPop()) return;
    _closing = true;
    _paginationTicket++;
    _progressDebounce?.cancel();
    _flushProgressQuietly();
    if (onClose != null) {
      onClose();
    } else {
      // maybePop 遵守 PopScope 的拦截。菜单按钮已明确请求退出。
      navigator.pop();
    }
    widget.controller.notifyDataChanged(triggerCloudAutoSync: false);
  }

  List<int> _loadWordOffsets(String bookId) {
    final offsets = [0];
    for (final chapter in widget.controller.db.listNovelChapterHeaders(
      bookId,
    )) {
      final words = chapter.wordCount > 0
          ? chapter.wordCount
          : math.max(1, chapter.endOffset - chapter.startOffset);
      offsets.add(offsets.last + words);
    }
    return offsets;
  }

  void _cancelPagination() {
    _paginationTicket++;
    _paginatingChapter = null;
    _pagedSlices = const [];
    _currentPageInChapter = 0;
    _prevChapterSlices = null;
    _nextChapterSlices = null;
  }

  void _recordChapterPages(int index, int count) {
    _chapterPageCounts[index] = count;
    while (_chapterPageCounts.containsKey(_pagesBeforeChapter.length)) {
      _pagesBeforeChapter.add(
        _pagesBeforeChapter.last +
            _chapterPageCounts[_pagesBeforeChapter.length]!,
      );
    }
  }

  void _ensurePaginated(
    Size viewport,
    NovelReaderPrefs prefs,
    TextStyle style,
    TextScaler textScaler,
  ) {
    final chapter = _chapter;
    if (chapter == null || _closing) return;
    final scale = textScaler.scale(prefs.fontSize);
    String cacheKey(int index) => NovelPaginationCache.buildKey(
      bookId: chapter.bookId,
      chapterIndex: index,
      viewport: viewport,
      prefs: prefs,
      textScaleFactor: scale,
    );
    final layoutKey = cacheKey(0);
    if (_paginationLayoutKey != layoutKey) {
      _paginationLayoutKey = layoutKey;
      _chapterPageCounts.clear();
      _pagesBeforeChapter
        ..clear()
        ..add(0);
      _cancelPagination();
    }

    final index = chapter.chapterIndex;
    if (_paginatingChapter == index) return;
    _paginatingChapter = index;
    final ticket = ++_paginationTicket;
    bool isCurrent() => mounted && ticket == _paginationTicket;

    void showPages(List<NovelPageSlice> slices) {
      _pagedSlices = slices;
      _currentPageInChapter = _pendingJumpToLastPage
          ? slices.length - 1
          : (_inChapterProgress * (slices.length - 1)).round();
      _pendingJumpToLastPage = false;
    }

    final cached = _paginationCache.get(cacheKey(index));
    if (cached != null) {
      _recordChapterPages(index, cached.length);
      showPages(cached);
    }
    _prevChapterSlices = _paginationCache.get(cacheKey(index - 1));
    _nextChapterSlices = _paginationCache.get(cacheKey(index + 1));

    Future<List<NovelPageSlice>?> loadPages(NovelChapter target) async {
      final key = cacheKey(target.chapterIndex);
      final cached = _paginationCache.get(key);
      if (cached != null) {
        _recordChapterPages(target.chapterIndex, cached.length);
        return cached;
      }
      final slices = await NovelPaginator.paginateChapterInBatches(
        chapter: target,
        style: style,
        viewport: viewport,
        textScaler: textScaler,
        isCurrent: isCurrent,
      );
      if (!isCurrent() || slices == null) return null;
      _paginationCache.put(key, slices);
      _recordChapterPages(target.chapterIndex, slices.length);
      return slices;
    }

    Future<void> finishPagination() async {
      if (cached == null) {
        final slices = await loadPages(chapter);
        if (!isCurrent() || slices == null) return;
        setState(() => showPages(slices));
      }

      for (final neighbor in [index + 1, index - 1]) {
        final target = _getChapterCached(chapter.bookId, neighbor);
        if (target == null) continue;
        final slices = await loadPages(target);
        if (!isCurrent() || slices == null) return;
        setState(() {
          if (neighbor < index) {
            _prevChapterSlices = slices;
          } else {
            _nextChapterSlices = slices;
          }
        });
      }

      // 跳章或恢复进度时，精确页码取决于前面所有章节的分页。
      // 仅保留页数，页正文仍受 LRU 容量限制。
      while (_pagesBeforeChapter.length < index) {
        final target = _getChapterCached(
          chapter.bookId,
          _pagesBeforeChapter.length,
        );
        if (target == null) break;
        final slices = await loadPages(target);
        if (!isCurrent() || slices == null) return;
      }
      if (isCurrent() && _pagesBeforeChapter.length >= index) {
        setState(() {});
      }
    }

    // 分页完成后再更新纸面，绘制及触摸回调只读取已就绪的页面。
    unawaited(
      Future<void>.delayed(Duration.zero, () async {
        if (isCurrent()) await finishPagination();
      }),
    );
  }

  Future<void> _addQuickBookmark() async {
    final book = _book;
    final ch = _chapter;
    if (book == null || ch == null) return;
    final now = DateTime.now().toUtc();
    final preview = ch.content.replaceAll('\n', ' ').trim();
    final snippet = preview.length > 60
        ? '${preview.substring(0, 60)}…'
        : preview;
    widget.controller.db.upsertAnnotation(
      BookAnnotation(
        id: 'bm_${book.id}_${ch.chapterIndex}_${now.millisecondsSinceEpoch}',
        bookId: book.id,
        chapterId: ch.tocNodeId,
        physicalPage: ch.chapterIndex,
        logicalPage: ch.chapterIndex,
        quote: snippet,
        note: '书签 · ${ch.title}',
        createdAt: now,
        updatedAt: now,
      ),
    );
    widget.controller.notifyDataChanged();
    _showHint('已添加书签：${ch.title}');
  }

  Future<void> _openTocSheet() async {
    final book = _book;
    if (book == null) return;
    setState(() {
      _overlayVisible = false;
      _activeBottomPanel = '';
    });
    final selectedChapterIdx = await showModalBottomSheet<int>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (_) => _NovelTocDrawerSheet(
        controller: widget.controller,
        book: book,
        tocNodes: _tocNodes,
        currentChapterIndex: _chapterIndex,
        onTocRebuilt: (updatedBook, updatedTocs) {
          if (!mounted) return;
          final wordOffsets = _loadWordOffsets(updatedBook.id);
          final total = math.max(1, wordOffsets.length - 1);
          final safeIdx = _chapterIndex.clamp(1, total);
          final nextCh = widget.controller.db.getNovelChapter(
            updatedBook.id,
            safeIdx,
          );
          _chapterCache.clear();
          _paginationCache.clear();
          if (nextCh != null) _chapterCache[safeIdx] = nextCh;
          setState(() {
            _book = updatedBook;
            _tocNodes = updatedTocs;
            _totalChapters = total;
            _wordsBeforeChapter = wordOffsets;
            _chapterIndex = safeIdx;
            _chapter = nextCh;
            _paginationLayoutKey = null;
            _cancelPagination();
          });
        },
      ),
    );
    if (selectedChapterIdx != null && mounted) {
      _jumpToChapter(selectedChapterIdx);
    }
  }

  Future<void> _openAiCompanion({String selectedQuote = ''}) async {
    final book = _book;
    if (book == null) return;
    setState(() {
      _overlayVisible = false;
      _activeBottomPanel = '';
    });
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (_) => _NovelAiCompanionSheet(
        controller: widget.controller,
        book: book,
        currentChapterIndex: _chapterIndex,
        currentChapterTitle: _chapter?.title ?? '第 $_chapterIndex 章',
        initialQuote: selectedQuote,
      ),
    );
  }

  KeyEventResult _handleKeyEvent(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.arrowRight ||
        key == LogicalKeyboardKey.pageDown ||
        key == LogicalKeyboardKey.space) {
      _nextPageOrChapter();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowLeft ||
        key == LogicalKeyboardKey.pageUp) {
      _prevPageOrChapter();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.escape) {
      if (_overlayVisible) {
        setState(() {
          _overlayVisible = false;
          _activeBottomPanel = '';
        });
      } else {
        _handleClose();
      }
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    final prefs = widget.controller.novelReaderPrefs;
    final paper = _NovelPaperPalette.resolve(
      prefs.theme,
      Theme.of(context).brightness,
    );
    final glassP = PureReadPalette.of(context);
    final book = _book;
    final ch = _chapter;

    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        if (_overlayVisible) {
          setState(() {
            _overlayVisible = false;
            _activeBottomPanel = '';
          });
          return;
        }
        _handleClose();
      },
      child: Focus(
        focusNode: _keyboardFocus,
        autofocus: true,
        onKeyEvent: _handleKeyEvent,
        child: Scaffold(
          key: ValueKey('novel-reader-${widget.bookId}'),
          backgroundColor: paper.bg,
          body: SafeArea(
            child: Stack(
              children: [
                // 1. 纯净纸面正文层
                Positioned.fill(
                  child: _loading
                      ? Center(
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              CircularProgressIndicator(
                                strokeWidth: 2.2,
                                color: paper.muted,
                              ),
                              const SizedBox(height: 12),
                              Text(
                                '正在打开小说…',
                                style: TextStyle(
                                  fontSize: 13,
                                  color: paper.muted,
                                ),
                              ),
                            ],
                          ),
                        )
                      : _loadError != null
                      ? _buildErrorView(paper)
                      : prefs.pageTurnMode == NovelPageTurnMode.scroll
                      ? Column(
                          children: [
                            Expanded(child: _buildScrollBody(paper, prefs)),
                            _buildFooterStatus(
                              paper,
                              _overallPercent(
                                _chapterIndex,
                                _inChapterProgress,
                              ),
                            ),
                          ],
                        )
                      : _buildPagedBody(paper, prefs),
                ),

                // 2. 顶部极简透明液态玻璃浮层
                if (_overlayVisible)
                  Positioned(
                    top: 10,
                    left: 14,
                    right: 14,
                    child: _buildTopOverlayBar(glassP, book, ch),
                  ),

                // 3. 底部极简透明液态玻璃控制舱
                if (_overlayVisible && book != null)
                  Positioned(
                    left: 14,
                    right: 14,
                    bottom: _footerHeight + 4,
                    child: _buildBottomOverlayDock(glassP, prefs),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildErrorView(_NovelPaperPalette paper) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(28),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.menu_book_outlined, size: 42, color: paper.muted),
            const SizedBox(height: 12),
            Text(
              _loadError ?? '无法打开该书',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 14, color: paper.ink),
            ),
            const SizedBox(height: 16),
            OutlinedButton.icon(
              onPressed: _handleClose,
              icon: const Icon(Icons.arrow_back_ios_new_rounded, size: 15),
              label: const Text('返回书架'),
            ),
          ],
        ),
      ),
    );
  }

  double _overallPercent(int chapterIndex, double chapterProgress) {
    if (chapterIndex >= _wordsBeforeChapter.length) return 0.0;
    final start = _wordsBeforeChapter[chapterIndex - 1];
    final words = _wordsBeforeChapter[chapterIndex] - start;
    return 100 * (start + words * chapterProgress) / _wordsBeforeChapter.last;
  }

  double get _footerHeight => MediaQuery.textScalerOf(context).scale(11) + 14;

  Widget _buildPaperSheet({
    required _NovelPaperPalette paper,
    required TextStyle textStyle,
    required double horizontalInset,
    required double verticalPad,
    required NovelPageSlice? slice,
    required bool isCurrentPage,
  }) {
    final chapter = slice?.chapterIndex ?? _chapterIndex;
    final pageNumber = slice == null || chapter > _pagesBeforeChapter.length
        ? null
        : _pagesBeforeChapter[chapter - 1] + slice.pageIndexInChapter + 1;
    final chapterProgress = slice == null
        ? _inChapterProgress
        : slice.totalPagesInChapter > 1
        ? slice.pageIndexInChapter / (slice.totalPagesInChapter - 1)
        : chapter == _totalChapters
        ? 1.0
        : 0.0;

    return ColoredBox(
      color: paper.bg,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(
            child: slice == null && isCurrentPage
                ? const Center(child: CircularProgressIndicator(strokeWidth: 2))
                : Padding(
                    padding: EdgeInsets.symmetric(
                      horizontal: horizontalInset,
                      vertical: verticalPad,
                    ),
                    child: Align(
                      alignment: Alignment.topLeft,
                      child: Text(
                        slice?.text ?? '',
                        key: isCurrentPage
                            ? const ValueKey('novel-page-text')
                            : null,
                        style: textStyle,
                      ),
                    ),
                  ),
          ),
          _buildFooterStatus(
            paper,
            _overallPercent(chapter, chapterProgress),
            pageNumber: pageNumber,
            isCurrent: isCurrentPage,
          ),
        ],
      ),
    );
  }

  Widget _buildPagedBody(_NovelPaperPalette paper, NovelReaderPrefs prefs) {
    final textScaler = MediaQuery.textScalerOf(context);
    return LayoutBuilder(
      builder: (context, constraints) {
        final maxReadableWidth = math.min(
          constraints.maxWidth - prefs.horizontalPadding * 2,
          740.0,
        );
        final horizontalInset = math.max(
          prefs.horizontalPadding,
          (constraints.maxWidth - maxReadableWidth) / 2,
        );
        const verticalPad = 18.0;
        final textViewport = Size(
          math.max(1, constraints.maxWidth - horizontalInset * 2),
          math.max(1, constraints.maxHeight - verticalPad * 2 - _footerHeight),
        );
        final textStyle = DefaultTextStyle.of(context).style.copyWith(
          fontSize: prefs.fontSize,
          height: prefs.lineHeight,
          color: paper.ink,
          letterSpacing: 0.25,
        );
        _ensurePaginated(textViewport, prefs, textStyle, textScaler);

        final safeIdx = _pagedSlices.isEmpty
            ? 0
            : _currentPageInChapter.clamp(0, _pagedSlices.length - 1);
        final currentSlice = _pagedSlices.isEmpty
            ? null
            : _pagedSlices[safeIdx];

        final NovelPageSlice? prevSlice;
        if (safeIdx > 0) {
          prevSlice = _pagedSlices[safeIdx - 1];
        } else if (_prevChapterSlices != null &&
            _prevChapterSlices!.isNotEmpty) {
          prevSlice = _prevChapterSlices!.last;
        } else {
          prevSlice = null;
        }

        final NovelPageSlice? nextSlice;
        if (safeIdx + 1 < _pagedSlices.length) {
          nextSlice = _pagedSlices[safeIdx + 1];
        } else if (_nextChapterSlices != null &&
            _nextChapterSlices!.isNotEmpty) {
          nextSlice = _nextChapterSlices!.first;
        } else {
          nextSlice = null;
        }

        return NovelPageTurnView(
          controller: _pageTurnCtrl,
          mode: prefs.pageTurnMode,
          paperBg: paper.bg,
          isDark: paper.isDark,
          hasPrevPage: _hasPrevPaged,
          hasNextPage: _hasNextPaged,
          overlayVisible: _overlayVisible,
          onCommitNextPage: _commitNextPageOrChapter,
          onCommitPrevPage: _commitPrevPageOrChapter,
          onCenterTap: _toggleOverlay,
          onDismissOverlay: _dismissOverlay,
          onBoundaryReached: (side) {
            if (_pagedSlices.isNotEmpty) {
              _showHint(side == 'prev' ? '已是第一页' : '已读完全书');
            }
          },
          currentPageBuilder: (_) => _buildPaperSheet(
            paper: paper,
            textStyle: textStyle,
            horizontalInset: horizontalInset,
            verticalPad: verticalPad,
            slice: currentSlice,
            isCurrentPage: true,
          ),
          prevPageBuilder: (_) => _buildPaperSheet(
            paper: paper,
            textStyle: textStyle,
            horizontalInset: horizontalInset,
            verticalPad: verticalPad,
            slice: prevSlice,
            isCurrentPage: false,
          ),
          nextPageBuilder: (_) => _buildPaperSheet(
            paper: paper,
            textStyle: textStyle,
            horizontalInset: horizontalInset,
            verticalPad: verticalPad,
            slice: nextSlice,
            isCurrentPage: false,
          ),
        );
      },
    );
  }

  Future<void> _showParagraphActions(String paragraph) async {
    final action = await showModalBottomSheet<String>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.auto_awesome_outlined, size: 19),
              title: const Text('AI 伴读（防剧透）'),
              onTap: () => Navigator.of(ctx).pop('ai'),
            ),
            ListTile(
              leading: const Icon(Icons.copy_rounded, size: 19),
              title: const Text('复制本段'),
              onTap: () => Navigator.of(ctx).pop('copy'),
            ),
          ],
        ),
      ),
    );
    if (!mounted || action == null) return;
    if (action == 'ai') {
      await _openAiCompanion(selectedQuote: paragraph);
    } else if (action == 'copy') {
      await Clipboard.setData(ClipboardData(text: paragraph));
      _showHint('已复制段落');
    }
  }

  Widget _buildScrollBody(_NovelPaperPalette paper, NovelReaderPrefs prefs) {
    final ch = _chapter;
    if (ch == null) return const SizedBox.shrink();
    if (!identical(_scrollParagraphChapter, ch)) {
      _scrollParagraphChapter = ch;
      _scrollParagraphs = ch.content
          .split('\n')
          .map((s) => s.trim())
          .where((s) => s.isNotEmpty)
          .toList(growable: false);
    }
    final paragraphs = _scrollParagraphs;

    return Listener(
      key: const ValueKey('novel-scroll-surface'),
      behavior: HitTestBehavior.translucent,
      onPointerDown: (e) {
        _scrollTapPointer = e.pointer;
        _scrollTapDownPos = e.localPosition;
        _scrollTapMoved = false;
      },
      onPointerMove: (e) {
        if (e.pointer != _scrollTapPointer) return;
        if ((e.localPosition - _scrollTapDownPos).distance > 12.0) {
          _scrollTapMoved = true;
        }
      },
      onPointerUp: (e) {
        if (e.pointer != _scrollTapPointer) return;
        _scrollTapPointer = null;
        if (!_scrollTapMoved) {
          _toggleOverlay();
        }
      },
      onPointerCancel: (e) {
        if (e.pointer == _scrollTapPointer) {
          _scrollTapPointer = null;
          _scrollTapMoved = false;
        }
      },
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 740),
          child: ListView.builder(
            controller: _scrollCtrl,
            padding: EdgeInsets.fromLTRB(
              prefs.horizontalPadding,
              22,
              prefs.horizontalPadding,
              32,
            ),
            itemCount: paragraphs.length + 2,
            itemBuilder: (context, idx) {
              if (idx == 0) {
                return Padding(
                  padding: const EdgeInsets.only(bottom: 20),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      if (ch.volumeTitle.isNotEmpty)
                        Padding(
                          padding: const EdgeInsets.only(bottom: 4),
                          child: Text(
                            ch.volumeTitle,
                            style: TextStyle(
                              fontSize: 12.5,
                              color: paper.muted,
                              letterSpacing: 0.4,
                            ),
                          ),
                        ),
                      Text(
                        ch.title,
                        style: TextStyle(
                          fontSize: prefs.fontSize + 4,
                          fontWeight: FontWeight.w700,
                          color: paper.ink,
                          height: 1.35,
                        ),
                      ),
                    ],
                  ),
                );
              }
              if (idx == paragraphs.length + 1) {
                return Padding(
                  padding: const EdgeInsets.only(top: 24, bottom: 20),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      OutlinedButton.icon(
                        onPressed: _chapterIndex > 1
                            ? () => _jumpToChapter(_chapterIndex - 1)
                            : null,
                        icon: const Icon(Icons.chevron_left_rounded, size: 18),
                        label: const Text('上一章'),
                      ),
                      FilledButton.icon(
                        onPressed: _chapterIndex < _totalChapters
                            ? () => _jumpToChapter(_chapterIndex + 1)
                            : null,
                        icon: const Icon(Icons.chevron_right_rounded, size: 18),
                        label: Text(
                          _chapterIndex < _totalChapters ? '下一章' : '已完结',
                        ),
                      ),
                    ],
                  ),
                );
              }
              final para = paragraphs[idx - 1];
              if (idx == 1 && para == ch.title.trim()) {
                return const SizedBox.shrink();
              }
              return GestureDetector(
                onLongPress: () => unawaited(_showParagraphActions(para)),
                child: Padding(
                  padding: EdgeInsets.only(bottom: prefs.paragraphSpacing),
                  child: Text(
                    '\u3000\u3000$para',
                    style: TextStyle(
                      fontSize: prefs.fontSize,
                      height: prefs.lineHeight,
                      color: paper.ink,
                      letterSpacing: 0.25,
                    ),
                  ),
                ),
              );
            },
          ),
        ),
      ),
    );
  }

  Widget _buildFooterStatus(
    _NovelPaperPalette paper,
    double overallPct, {
    int? pageNumber,
    bool isCurrent = true,
  }) {
    final pageIndicator = pageNumber == null ? '' : '第 $pageNumber 页 · ';
    return SizedBox(
      height: _footerHeight,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 20),
        child: Align(
          alignment: Alignment.centerRight,
          child: Text(
            '$pageIndicator${overallPct.toStringAsFixed(1)}%',
            key: isCurrent ? const ValueKey('novel-reader-progress') : null,
            style: TextStyle(
              fontSize: 11,
              color: paper.muted,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildTopOverlayBar(
    PureReadPalette p,
    PureBook? book,
    NovelChapter? ch,
  ) {
    return LiquidGlassSurface(
      key: const ValueKey('novel-reader-topbar'),
      tier: LiquidGlassTier.prominent,
      borderRadius: BorderRadius.circular(22),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      child: Row(
        children: [
          LiquidGlassCircleButton(
            key: const ValueKey('btn-novel-back'),
            size: 36,
            iconSize: 15,
            icon: Icons.arrow_back_ios_new_rounded,
            semanticLabel: '返回书架',
            tooltip: '返回书架',
            onTap: _handleClose,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  book?.title ?? '',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 14.5,
                    fontWeight: FontWeight.w600,
                    color: p.ink,
                  ),
                ),
                if (ch != null)
                  Text(
                    ch.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 11, color: p.inkMuted),
                  ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          LiquidGlassCircleButton(
            key: const ValueKey('btn-novel-bookmark'),
            size: 36,
            iconSize: 17,
            icon: Icons.bookmark_add_outlined,
            semanticLabel: '添加书签',
            tooltip: '添加书签',
            onTap: _addQuickBookmark,
          ),
          const SizedBox(width: 8),
          LiquidGlassCircleButton(
            key: const ValueKey('btn-novel-ai'),
            size: 36,
            iconSize: 17,
            icon: Icons.auto_awesome_outlined,
            semanticLabel: 'AI 伴读',
            tooltip: '防剧透 AI 伴读',
            onTap: () => unawaited(_openAiCompanion()),
          ),
        ],
      ),
    );
  }

  Widget _buildBottomOverlayDock(PureReadPalette p, NovelReaderPrefs prefs) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (_activeBottomPanel == 'typography')
          Padding(
            padding: const EdgeInsets.only(bottom: 10),
            child: _buildTypographyPanel(p, prefs),
          ),
        if (_activeBottomPanel == 'theme')
          Padding(
            padding: const EdgeInsets.only(bottom: 10),
            child: _buildThemePanel(p, prefs),
          ),
        LiquidGlassSurface(
          key: const ValueKey('novel-reader-bottom-dock'),
          tier: LiquidGlassTier.prominent,
          borderRadius: BorderRadius.circular(24),
          padding: const EdgeInsets.fromLTRB(14, 10, 14, 10),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              // 章节快进条
              Row(
                children: [
                  TextButton(
                    key: const ValueKey('btn-novel-prev-chapter'),
                    onPressed: _chapterIndex > 1
                        ? () => _jumpToChapter(_chapterIndex - 1)
                        : null,
                    style: TextButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                    ),
                    child: const Text('上一章', style: TextStyle(fontSize: 12.5)),
                  ),
                  Expanded(
                    child: Slider(
                      value: _chapterIndex.toDouble().clamp(
                        1.0,
                        math.max(1, _totalChapters).toDouble(),
                      ),
                      min: 1,
                      max: math.max(1, _totalChapters).toDouble(),
                      divisions: _totalChapters > 1 ? _totalChapters - 1 : null,
                      onChanged: _totalChapters > 1
                          ? (v) => _jumpToChapter(v.round())
                          : null,
                    ),
                  ),
                  TextButton(
                    key: const ValueKey('btn-novel-next-chapter'),
                    onPressed: _chapterIndex < _totalChapters
                        ? () => _jumpToChapter(_chapterIndex + 1)
                        : null,
                    style: TextButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                    ),
                    child: const Text('下一章', style: TextStyle(fontSize: 12.5)),
                  ),
                ],
              ),
              const SizedBox(height: 2),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceAround,
                children: [
                  _DockActionButton(
                    key: const ValueKey('btn-novel-toc'),
                    icon: Icons.format_list_bulleted_rounded,
                    label: '目录 ($_totalChapters)',
                    active: false,
                    onTap: _openTocSheet,
                  ),
                  _DockActionButton(
                    key: const ValueKey('btn-novel-typography'),
                    icon: Icons.text_fields_rounded,
                    label: '排版',
                    active: _activeBottomPanel == 'typography',
                    onTap: () => setState(() {
                      _activeBottomPanel = _activeBottomPanel == 'typography'
                          ? ''
                          : 'typography';
                    }),
                  ),
                  _DockActionButton(
                    key: const ValueKey('btn-novel-theme'),
                    icon: Icons.palette_outlined,
                    label: '纸色',
                    active: _activeBottomPanel == 'theme',
                    onTap: () => setState(() {
                      _activeBottomPanel = _activeBottomPanel == 'theme'
                          ? ''
                          : 'theme';
                    }),
                  ),
                  _DockActionButton(
                    key: const ValueKey('btn-novel-ai-dock'),
                    icon: Icons.auto_awesome_outlined,
                    label: '伴读',
                    active: false,
                    onTap: () => unawaited(_openAiCompanion()),
                  ),
                ],
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildTypographyPanel(PureReadPalette p, NovelReaderPrefs prefs) {
    return LiquidGlassSurface(
      key: const ValueKey('novel-typography-panel'),
      tier: LiquidGlassTier.prominent,
      borderRadius: BorderRadius.circular(20),
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Text('字号', style: TextStyle(fontSize: 12.5, color: p.inkMuted)),
              const SizedBox(width: 14),
              OutlinedButton(
                onPressed: prefs.fontSize > 13
                    ? () => unawaited(
                        widget.controller.updateNovelReaderPrefs(
                          prefs.copyWith(fontSize: prefs.fontSize - 1),
                        ),
                      )
                    : null,
                style: OutlinedButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  minimumSize: const Size(44, 32),
                ),
                child: const Text('A-'),
              ),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 14),
                child: Text(
                  '${prefs.fontSize.round()}',
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                    color: p.ink,
                  ),
                ),
              ),
              OutlinedButton(
                onPressed: prefs.fontSize < 28
                    ? () => unawaited(
                        widget.controller.updateNovelReaderPrefs(
                          prefs.copyWith(fontSize: prefs.fontSize + 1),
                        ),
                      )
                    : null,
                style: OutlinedButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  minimumSize: const Size(44, 32),
                ),
                child: const Text('A+'),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              Text('翻页', style: TextStyle(fontSize: 12.5, color: p.inkMuted)),
              const SizedBox(width: 14),
              Expanded(
                child: SegmentedButton<NovelPageTurnMode>(
                  key: const ValueKey('novel-page-turn-mode-selector'),
                  showSelectedIcon: false,
                  style: ButtonStyle(
                    visualDensity: VisualDensity.compact,
                    padding: WidgetStateProperty.all(
                      const EdgeInsets.symmetric(horizontal: 8),
                    ),
                    textStyle: WidgetStateProperty.all(
                      const TextStyle(fontSize: 12),
                    ),
                  ),
                  segments: const [
                    ButtonSegment(
                      value: NovelPageTurnMode.paged,
                      label: Text('仿真翻书'),
                    ),
                    ButtonSegment(
                      value: NovelPageTurnMode.slide,
                      label: Text('覆盖平移'),
                    ),
                    ButtonSegment(
                      value: NovelPageTurnMode.scroll,
                      label: Text('上下滚动'),
                    ),
                  ],
                  selected: {prefs.pageTurnMode},
                  onSelectionChanged: (set) {
                    if (set.isEmpty) return;
                    unawaited(
                      widget.controller.updateNovelReaderPrefs(
                        prefs.copyWith(pageTurnMode: set.first),
                      ),
                    );
                  },
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              Text('行距', style: TextStyle(fontSize: 12.5, color: p.inkMuted)),
              Expanded(
                child: Slider(
                  value: prefs.lineHeight,
                  min: 1.35,
                  max: 2.3,
                  divisions: 19,
                  label: prefs.lineHeight.toStringAsFixed(2),
                  onChanged: (v) => unawaited(
                    widget.controller.updateNovelReaderPrefs(
                      prefs.copyWith(lineHeight: v),
                    ),
                  ),
                ),
              ),
              Text(
                prefs.lineHeight.toStringAsFixed(2),
                style: TextStyle(fontSize: 12, color: p.inkMuted),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildThemePanel(PureReadPalette p, NovelReaderPrefs prefs) {
    final swatches = <(NovelReaderTheme, Color, Color)>[
      (NovelReaderTheme.system, p.surface, p.ink),
      (
        NovelReaderTheme.paperWhite,
        const Color(0xFFFAF9F6),
        const Color(0xFF1F2329),
      ),
      (
        NovelReaderTheme.warmPaper,
        const Color(0xFFF3ECD8),
        const Color(0xFF33291E),
      ),
      (
        NovelReaderTheme.deepNight,
        const Color(0xFF12151B),
        const Color(0xFFC9D1DC),
      ),
    ];

    return LiquidGlassSurface(
      key: const ValueKey('novel-theme-panel'),
      tier: LiquidGlassTier.prominent,
      borderRadius: BorderRadius.circular(20),
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceAround,
        children: [
          for (final item in swatches)
            GestureDetector(
              key: ValueKey('novel-theme-${item.$1.code}'),
              onTap: () => unawaited(
                widget.controller.updateNovelReaderPrefs(
                  prefs.copyWith(theme: item.$1),
                ),
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    width: 34,
                    height: 34,
                    decoration: BoxDecoration(
                      color: item.$2,
                      shape: BoxShape.circle,
                      border: Border.all(
                        color: prefs.theme == item.$1
                            ? p.accent
                            : p.borderStrong,
                        width: prefs.theme == item.$1 ? 2.2 : 1.0,
                      ),
                    ),
                    child: Center(
                      child: Text(
                        '文',
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          color: item.$3,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(height: 5),
                  Text(
                    item.$1.label,
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: prefs.theme == item.$1
                          ? FontWeight.w600
                          : FontWeight.w400,
                      color: prefs.theme == item.$1 ? p.ink : p.inkMuted,
                    ),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

class _DockActionButton extends StatelessWidget {
  const _DockActionButton({
    super.key,
    required this.icon,
    required this.label,
    required this.active,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final bool active;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final p = PureReadPalette.of(context);
    final color = active ? p.accent : p.ink;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 19, color: color),
            const SizedBox(height: 3),
            Text(
              label,
              style: TextStyle(
                fontSize: 11,
                fontWeight: active ? FontWeight.w600 : FontWeight.w500,
                color: color,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 整本小说目录抽屉：支持卷/章多级展示、实时章节搜索、正序/倒序、定位当前章及一键重新识别目录。
class _NovelTocDrawerSheet extends StatefulWidget {
  const _NovelTocDrawerSheet({
    required this.controller,
    required this.book,
    required this.tocNodes,
    required this.currentChapterIndex,
    required this.onTocRebuilt,
  });

  final PureReadController controller;
  final PureBook book;
  final List<TocNode> tocNodes;
  final int currentChapterIndex;
  final void Function(PureBook updatedBook, List<TocNode> updatedTocs)
  onTocRebuilt;

  @override
  State<_NovelTocDrawerSheet> createState() => _NovelTocDrawerSheetState();
}

class _NovelTocDrawerSheetState extends State<_NovelTocDrawerSheet> {
  final TextEditingController _searchCtrl = TextEditingController();
  final ScrollController _listCtrl = ScrollController();

  late List<TocNode> _nodes;
  String _query = '';
  bool _reversed = false;
  bool _rebuilding = false;

  @override
  void initState() {
    super.initState();
    _nodes = widget.tocNodes;
    WidgetsBinding.instance.addPostFrameCallback((_) => _scrollToCurrent());
  }

  @override
  void dispose() {
    _searchCtrl.dispose();
    _listCtrl.dispose();
    super.dispose();
  }

  void _scrollToCurrent() {
    if (!mounted || !_listCtrl.hasClients || _nodes.isEmpty) return;
    final idx = _nodes.indexWhere(
      (n) =>
          !n.id.contains('_vol_') && n.startPage == widget.currentChapterIndex,
    );
    if (idx <= 0) return;
    final offset = (idx * 46.0 - 120.0).clamp(
      0.0,
      _listCtrl.position.maxScrollExtent,
    );
    _listCtrl.jumpTo(offset);
  }

  Future<void> _openRebuildTocDialog() async {
    final choice = await showDialog<({NovelTocRuleMode mode, String? regex})>(
      context: context,
      builder: (_) => const _RebuildNovelTocDialog(),
    );
    if (choice == null || !mounted) return;
    setState(() => _rebuilding = true);
    try {
      final res = await widget.controller.rebuildNovelToc(
        bookId: widget.book.id,
        mode: choice.mode,
        customRegexPattern: choice.regex,
      );
      final freshTocs = widget.controller.db.listTocNodes(widget.book.id);
      if (!mounted) return;
      setState(() {
        _nodes = freshTocs;
        _rebuilding = false;
      });
      widget.onTocRebuilt(res.book, freshTocs);
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(
          content: Text(
            '目录已重新识别（${res.tocStrategyLabel} · 共 ${res.chapterCount} 章）',
          ),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      setState(() => _rebuilding = false);
      ScaffoldMessenger.maybeOf(context)
          ?.showSnackBar(SnackBar(content: Text('重新识别目录失败：$e')));
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = PureReadPalette.of(context);
    final height = MediaQuery.of(context).size.height * 0.82;
    final q = _query.trim().toLowerCase();
    var display = _nodes.where((n) {
      if (q.isEmpty) return true;
      return n.title.toLowerCase().contains(q);
    }).toList();
    if (_reversed) {
      display = display.reversed.toList();
    }

    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: LiquidGlassSurface(
        key: const ValueKey('novel-toc-drawer'),
        height: height,
        tier: LiquidGlassTier.prominent,
        borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
        tintOverride: p.surface.withValues(alpha: 0.96),
        child: Column(
          children: [
            Container(
              margin: const EdgeInsets.symmetric(vertical: 8),
              width: 38,
              height: 4,
              decoration: BoxDecoration(
                color: p.borderStrong,
                borderRadius: BorderRadius.circular(999),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 2, 12, 8),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '目录',
                          style: TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.w600,
                            color: p.ink,
                          ),
                        ),
                        Text(
                          '共 ${_nodes.where((n) => !n.id.contains('_vol_')).length} 章',
                          style: TextStyle(fontSize: 11.5, color: p.inkMuted),
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    key: const ValueKey('btn-novel-toc-reverse'),
                    tooltip: _reversed ? '切回正序' : '倒序查看',
                    icon: Icon(
                      _reversed
                          ? Icons.arrow_upward_rounded
                          : Icons.arrow_downward_rounded,
                      size: 19,
                    ),
                    onPressed: () => setState(() => _reversed = !_reversed),
                  ),
                  IconButton(
                    key: const ValueKey('btn-novel-rebuild-toc'),
                    tooltip: '重新识别目录规则',
                    icon: _rebuilding
                        ? const SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.auto_fix_high_rounded, size: 19),
                    onPressed: _rebuilding ? null : _openRebuildTocDialog,
                  ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
              child: TextField(
                key: const ValueKey('input-novel-toc-search'),
                controller: _searchCtrl,
                onChanged: (v) => setState(() => _query = v),
                decoration: InputDecoration(
                  hintText: '搜索章节名称…',
                  prefixIcon: const Icon(Icons.search_rounded, size: 18),
                  isDense: true,
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 10,
                  ),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(14),
                    borderSide: BorderSide(color: p.border),
                  ),
                ),
              ),
            ),
            Expanded(
              child: ListView.builder(
                controller: _listCtrl,
                itemCount: display.length,
                itemBuilder: (context, idx) {
                  final node = display[idx];
                  final isVolume = node.id.contains('_vol_');
                  final isCurrent =
                      !isVolume && node.startPage == widget.currentChapterIndex;
                  if (isVolume) {
                    return Container(
                      padding: const EdgeInsets.fromLTRB(16, 14, 16, 6),
                      child: Text(
                        node.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w700,
                          color: p.accent,
                          letterSpacing: 0.3,
                        ),
                      ),
                    );
                  }
                  return InkWell(
                    key: ValueKey('novel-toc-item-${node.startPage}'),
                    onTap: () => Navigator.of(context).pop(node.startPage),
                    child: Container(
                      padding: EdgeInsets.fromLTRB(
                        node.level >= 2 ? 26 : 16,
                        11,
                        16,
                        11,
                      ),
                      decoration: BoxDecoration(
                        color: isCurrent
                            ? p.accentSoft.withValues(alpha: 0.55)
                            : Colors.transparent,
                        border: Border(
                          bottom: BorderSide(
                            color: p.border.withValues(alpha: 0.45),
                            width: 0.5,
                          ),
                        ),
                      ),
                      child: Row(
                        children: [
                          Expanded(
                            child: Text(
                              node.title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 13.5,
                                fontWeight: isCurrent
                                    ? FontWeight.w600
                                    : FontWeight.w400,
                                color: isCurrent ? p.accent : p.ink,
                              ),
                            ),
                          ),
                          if (isCurrent)
                            Padding(
                              padding: const EdgeInsets.only(left: 8),
                              child: Icon(
                                Icons.bookmark_rounded,
                                size: 15,
                                color: p.accent,
                              ),
                            ),
                        ],
                      ),
                    ),
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 独立 StatefulWidget 弹窗（遵循 PS-BUG-001：TextEditingController 由 State.dispose 安全释放）。
class _RebuildNovelTocDialog extends StatefulWidget {
  const _RebuildNovelTocDialog();

  @override
  State<_RebuildNovelTocDialog> createState() => _RebuildNovelTocDialogState();
}

class _RebuildNovelTocDialogState extends State<_RebuildNovelTocDialog> {
  NovelTocRuleMode _selectedMode = NovelTocRuleMode.auto;
  final TextEditingController _regexCtrl = TextEditingController();

  @override
  void dispose() {
    _regexCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('重新识别整本目录'),
      content: SizedBox(
        width: 360,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              for (final mode in NovelTocRuleMode.values)
                ListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(
                    _selectedMode == mode
                        ? Icons.radio_button_checked_rounded
                        : Icons.radio_button_unchecked_rounded,
                    size: 19,
                  ),
                  title: Text(
                    mode.label,
                    style: const TextStyle(fontSize: 13.5),
                  ),
                  onTap: () => setState(() => _selectedMode = mode),
                ),
              if (_selectedMode == NovelTocRuleMode.customRegex) ...[
                const SizedBox(height: 8),
                TextField(
                  controller: _regexCtrl,
                  decoration: const InputDecoration(
                    labelText: '章节标题正则（按行匹配）',
                    hintText: r'如：^第\d+章\s+.*$',
                    isDense: true,
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop((
            mode: _selectedMode,
            regex: _selectedMode == NovelTocRuleMode.customRegex
                ? _regexCtrl.text.trim()
                : null,
          )),
          child: const Text('重新识别'),
        ),
      ],
    );
  }
}

/// 防剧透小说 AI 伴读面板（复用全局模型路由，严格截断当前章之后的剧情）。
class _NovelAiCompanionSheet extends StatefulWidget {
  const _NovelAiCompanionSheet({
    required this.controller,
    required this.book,
    required this.currentChapterIndex,
    required this.currentChapterTitle,
    this.initialQuote = '',
  });

  final PureReadController controller;
  final PureBook book;
  final int currentChapterIndex;
  final String currentChapterTitle;
  final String initialQuote;

  @override
  State<_NovelAiCompanionSheet> createState() => _NovelAiCompanionSheetState();
}

class _NovelAiCompanionSheetState extends State<_NovelAiCompanionSheet> {
  final TextEditingController _inputCtrl = TextEditingController();
  final ScrollController _scrollCtrl = ScrollController();
  final List<({String role, String content, bool isError})> _messages = [];

  bool _streaming = false;
  AiCancelToken? _cancelToken;

  @override
  void initState() {
    super.initState();
    if (widget.initialQuote.trim().isNotEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          unawaited(_sendPrompt('请结合已读剧情解释这段描写或伏笔（不要剧透后续）。'));
        }
      });
    }
  }

  @override
  void dispose() {
    _cancelToken?.cancel();
    _inputCtrl.dispose();
    _scrollCtrl.dispose();
    super.dispose();
  }

  Future<void> _sendPrompt(String raw) async {
    final question = raw.trim();
    if (question.isEmpty || _streaming) return;
    _inputCtrl.clear();

    final history = _messages
        .where((m) => !m.isError)
        .map((m) => AiMessage(role: m.role, content: m.content))
        .toList(growable: false);

    setState(() {
      _messages.add((role: 'user', content: question, isError: false));
      _messages.add((role: 'assistant', content: '', isError: false));
      _streaming = true;
    });
    _scrollToBottom();

    final cancel = AiCancelToken();
    _cancelToken = cancel;

    try {
      final apiKey = (await widget.controller.secrets.read()) ?? '';
      final answer = await widget.controller.novelCompanion.askSpoilerFree(
        book: widget.book,
        currentChapterIndex: widget.currentChapterIndex,
        question: question,
        selectedQuote: widget.initialQuote,
        providerModelId: widget.controller.settings.activeModelId,
        cloudBaseUrl: widget.controller.settings.cloudBaseUrl,
        cloudApiKey: apiKey,
        cloudModelName: widget.controller.settings.cloudModelName,
        history: history,
        cancelToken: cancel,
        onPartial: (partial) {
          if (!mounted) return;
          setState(() {
            _messages[_messages.length - 1] = (
              role: 'assistant',
              content: partial,
              isError: false,
            );
          });
          _scrollToBottom();
        },
      );
      if (!mounted) return;
      setState(() {
        _messages[_messages.length - 1] = (
          role: 'assistant',
          content: answer.isEmpty ? '（未返回内容）' : answer,
          isError: false,
        );
        _streaming = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _messages[_messages.length - 1] = (
          role: 'assistant',
          content: cancel.isCancelled ? '已停止生成' : '伴读助手暂不可用：$e',
          isError: !cancel.isCancelled,
        );
        _streaming = false;
      });
    }
  }

  void _scrollToBottom() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scrollCtrl.hasClients) return;
      _scrollCtrl.jumpTo(_scrollCtrl.position.maxScrollExtent);
    });
  }

  @override
  Widget build(BuildContext context) {
    final p = PureReadPalette.of(context);
    final bottomInset = MediaQuery.of(context).viewInsets.bottom;
    final sheetHeight = MediaQuery.of(context).size.height * 0.78;

    return Padding(
      padding: EdgeInsets.only(top: 12, bottom: bottomInset),
      child: LiquidGlassSurface(
        key: const ValueKey('novel-ai-companion-sheet'),
        height: sheetHeight,
        tier: LiquidGlassTier.prominent,
        borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
        tintOverride: p.surface.withValues(alpha: 0.96),
        child: Column(
          children: [
            Container(
              margin: const EdgeInsets.symmetric(vertical: 8),
              width: 38,
              height: 4,
              decoration: BoxDecoration(
                color: p.borderStrong,
                borderRadius: BorderRadius.circular(999),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 2, 14, 10),
              child: Row(
                children: [
                  Icon(Icons.auto_awesome_outlined, size: 18, color: p.accent),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '防剧透伴读助手',
                          style: TextStyle(
                            fontSize: 15,
                            fontWeight: FontWeight.w600,
                            color: p.ink,
                          ),
                        ),
                        Text(
                          '仅基于已读进度（至 ${widget.currentChapterTitle}）',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 11, color: p.inkMuted),
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    icon: const Icon(Icons.close_rounded, size: 19),
                    onPressed: () => Navigator.of(context).pop(),
                  ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
              child: Wrap(
                spacing: 8,
                runSpacing: 6,
                children: [
                  ActionChip(
                    label: const Text('前情提要', style: TextStyle(fontSize: 12)),
                    onPressed: _streaming
                        ? null
                        : () => unawaited(
                            _sendPrompt('请用简洁条理梳理最近几章的前情提要，帮我快速接上剧情。'),
                          ),
                  ),
                  ActionChip(
                    label: const Text('人物关系', style: TextStyle(fontSize: 12)),
                    onPressed: _streaming
                        ? null
                        : () => unawaited(
                            _sendPrompt('请梳理当前已出场主要人物的身份和彼此关系（绝不剧透后续）。'),
                          ),
                  ),
                  ActionChip(
                    label: const Text('本章重点', style: TextStyle(fontSize: 12)),
                    onPressed: _streaming
                        ? null
                        : () => unawaited(_sendPrompt('总结这一章的核心剧情进展和可能埋下的线索。')),
                  ),
                ],
              ),
            ),
            Expanded(
              child: _messages.isEmpty
                  ? Center(
                      child: Padding(
                        padding: const EdgeInsets.all(24),
                        child: Text(
                          '随时询问剧情、人物或典故，助手会严格停留在你的当前阅读进度，不会剧透后续章节。',
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            fontSize: 13,
                            color: p.inkMuted,
                            height: 1.5,
                          ),
                        ),
                      ),
                    )
                  : ListView.builder(
                      controller: _scrollCtrl,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 8,
                      ),
                      itemCount: _messages.length,
                      itemBuilder: (context, idx) {
                        final msg = _messages[idx];
                        final isUser = msg.role == 'user';
                        return Align(
                          alignment: isUser
                              ? Alignment.centerRight
                              : Alignment.centerLeft,
                          child: Container(
                            margin: const EdgeInsets.only(bottom: 10),
                            padding: const EdgeInsets.symmetric(
                              horizontal: 13,
                              vertical: 10,
                            ),
                            constraints: const BoxConstraints(maxWidth: 520),
                            decoration: BoxDecoration(
                              color: isUser ? p.accentSoft : p.surfaceElevated,
                              borderRadius: BorderRadius.circular(14),
                              border: Border.all(
                                color: msg.isError ? p.dangerInk : p.border,
                                width: 0.8,
                              ),
                            ),
                            child: SelectableText(
                              msg.content.isEmpty ? '思考中…' : msg.content,
                              style: TextStyle(
                                fontSize: 13.5,
                                height: 1.55,
                                color: msg.isError ? p.dangerInk : p.ink,
                              ),
                            ),
                          ),
                        );
                      },
                    ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 6, 14, 14),
              child: Row(
                children: [
                  Expanded(
                    child: TextField(
                      key: const ValueKey('input-novel-ai-question'),
                      controller: _inputCtrl,
                      minLines: 1,
                      maxLines: 3,
                      textInputAction: TextInputAction.send,
                      onSubmitted: (v) => unawaited(_sendPrompt(v)),
                      decoration: InputDecoration(
                        hintText: '问点关于剧情或人物的问题…',
                        isDense: true,
                        contentPadding: const EdgeInsets.symmetric(
                          horizontal: 14,
                          vertical: 11,
                        ),
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(18),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  LiquidGlassCircleButton(
                    size: 40,
                    iconSize: 19,
                    icon: _streaming
                        ? Icons.stop_rounded
                        : Icons.arrow_upward_rounded,
                    semanticLabel: _streaming ? '停止' : '发送',
                    tooltip: _streaming ? '停止' : '发送',
                    onTap: () {
                      if (_streaming) {
                        _cancelToken?.cancel();
                      } else {
                        unawaited(_sendPrompt(_inputCtrl.text));
                      }
                    },
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
