import 'dart:async';

import 'package:flutter/material.dart';

import '../data/models.dart';
import '../state/pureread_controller.dart';
import '../theme/pureread_theme.dart';
import 'entertainment_library_view.dart';
import 'library_page.dart';
import 'liquid_glass.dart';
import 'motion_primitives.dart';
import 'novel_reader_page.dart';
import 'pdf_evidence_viewer.dart';
import 'search_workbench_page.dart';
import 'settings_sync_page.dart';

/// PureRead 极简双库顶层导航壳层：
/// - 主页默认直接呈现上次退出时所在的阅读库（专业知识阅读库 / 娱乐阅读库），单机本地记忆不跨端干扰；
/// - AI 助手收归主页右上角「透明玻璃小圆圈」，随呼随用，按返回键即刻回到刚才所在的阅读库；
/// - 内置全局 [PopScope] 拦截 Android 系统返回键与边缘侧滑：在 AI 工作台回退至阅读库，在专业库内逐级回退
///   （沉浸阅读 -> 原文精读 -> 书籍目录 -> 分类书架 -> 专业库首页），防止误退 App。
class PureReadShell extends StatefulWidget {
  const PureReadShell({super.key, required this.controller});

  final PureReadController controller;

  @override
  State<PureReadShell> createState() => _PureReadShellState();
}

class _PureReadShellState extends State<PureReadShell> {
  final LibraryBackDispatcher _libraryBackDispatcher = LibraryBackDispatcher();
  StreamSubscription<KnowledgeExtractionEvent>? _extractionEventSub;

  String? _jumpBookId;
  String? _jumpChapterId;
  int? _jumpPage;
  bool _enteredLibraryFromAi = false;

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_onChanged);
    _extractionEventSub = widget.controller.extractionEvents.listen(
      _onExtractionEvent,
    );
    widget.controller.onMobilePdfPreviewRequested = _showMobilePdfDrawer;
  }

  @override
  void dispose() {
    unawaited(_extractionEventSub?.cancel());
    widget.controller.removeListener(_onChanged);
    if (widget.controller.onMobilePdfPreviewRequested == _showMobilePdfDrawer) {
      widget.controller.onMobilePdfPreviewRequested = null;
    }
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

  void _switchSpace(LibrarySpace space) {
    FocusScope.of(context).unfocus();
    setState(() {
      _enteredLibraryFromAi = false;
      _jumpBookId = null;
      _jumpChapterId = null;
      _jumpPage = null;
    });
    unawaited(widget.controller.setActiveLibrarySpace(space));
  }

  void _openAiWorkbench() {
    FocusScope.of(context).unfocus();
    widget.controller.openAiWorkbench();
  }

  void _returnToLibraryHome() {
    FocusScope.of(context).unfocus();
    setState(() {
      _enteredLibraryFromAi = false;
      _jumpBookId = null;
      _jumpChapterId = null;
      _jumpPage = null;
    });
    widget.controller.openLibraryHome();
  }

  void _openBookInProfessionalLibrary(String bookId) {
    FocusScope.of(context).unfocus();
    setState(() {
      _enteredLibraryFromAi = false;
      _jumpBookId = bookId;
      _jumpChapterId = null;
      _jumpPage = null;
    });
    widget.controller.openLibraryHome(space: LibrarySpace.professional);
  }

  void _openChapterFromAi(String bookId, String chapterId, int page) {
    FocusScope.of(context).unfocus();
    setState(() {
      _jumpBookId = bookId;
      _jumpChapterId = chapterId;
      _jumpPage = page;
      _enteredLibraryFromAi = true;
    });
    widget.controller.openLibraryHome(space: LibrarySpace.professional);
  }

  void _returnFromProfessionalJumpToAi() {
    setState(() {
      _enteredLibraryFromAi = false;
      _jumpBookId = null;
      _jumpChapterId = null;
      _jumpPage = null;
    });
    widget.controller.openAiWorkbench();
  }

  void _openNovelReader(PureBook book, {int? initialChapterIndex}) {
    FocusScope.of(context).unfocus();
    Navigator.of(context).push(
      LiquidPageRoute<void>(
        builder: (_) => NovelReaderPage(
          controller: widget.controller,
          bookId: book.id,
          initialChapterIndex: initialChapterIndex,
        ),
      ),
    );
  }

  void _openEntertainmentPdf(PureBook book) {
    FocusScope.of(context).unfocus();
    final targetPage = book.lastReadPage < 1 ? 1 : book.lastReadPage;
    Navigator.of(context).push(
      LiquidPageRoute<void>(
        builder: (routeCtx) => Scaffold(
          backgroundColor: PureReadPalette.of(routeCtx).canvas,
          body: SafeArea(
            child: PdfEvidenceViewer(
              controller: widget.controller,
              target: PdfJumpTarget(
                bookId: book.id,
                bookTitle: book.title,
                pdfPath: book.pdfPath,
                physicalPage: targetPage,
                logicalPage: book.toLogicalPage(targetPage),
                pageOffset: book.pageOffset,
                chapterId: book.lastReadChapterId,
              ),
              onClose: () => Navigator.of(routeCtx).pop(),
              onPageChanged: (page) {
                widget.controller.recordReadingProgress(
                  bookId: book.id,
                  physicalPage: page,
                  triggerAutoSync: true,
                );
              },
            ),
          ),
        ),
      ),
    );
  }

  void _handleSystemBack() {
    if (widget.controller.isOnAiWorkbench) {
      _returnToLibraryHome();
      return;
    }
    if (widget.controller.activeLibrarySpace == LibrarySpace.professional) {
      final handled = _libraryBackDispatcher.dispatchBack();
      if (!handled && _enteredLibraryFromAi) {
        _returnFromProfessionalJumpToAi();
      }
    }
  }

  void _openSettings() {
    FocusScope.of(context).unfocus();
    Navigator.of(context).push(
      LiquidPageRoute<void>(
        builder: (_) => SettingsSyncPage(controller: widget.controller),
      ),
    );
  }

  void _showMobilePdfDrawer(PdfJumpTarget target) {
    if (!mounted) return;
    final p = PureReadPalette.of(context);
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (ctx) {
        final height = MediaQuery.of(ctx).size.height * 0.88;
        return Padding(
          padding: const EdgeInsets.only(top: 10),
          child: LiquidGlassSurface(
            key: const ValueKey('mobile-pdf-preview-drawer'),
            height: height,
            tier: LiquidGlassTier.prominent,
            enableShaderRefraction: false,
            borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
            tintOverride: p.surface.withValues(alpha: 0.96),
            child: Column(
              children: [
                Container(
                  margin: const EdgeInsets.symmetric(vertical: 7),
                  width: 38,
                  height: 4,
                  decoration: BoxDecoration(
                    color: p.borderStrong,
                    borderRadius: BorderRadius.circular(999),
                  ),
                ),
                Expanded(
                  child: PdfEvidenceViewer(
                    controller: widget.controller,
                    target: target,
                    compactHeader: true,
                    onClose: () => Navigator.of(ctx).pop(),
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final p = PureReadPalette.of(context);
    final isAi = widget.controller.isOnAiWorkbench;
    final space = widget.controller.activeLibrarySpace;
    final canPopApp =
        !isAi &&
        (space == LibrarySpace.entertainment ||
            !_libraryBackDispatcher.canNavigateBack);

    final Widget activeChild;
    if (isAi) {
      activeChild = SearchWorkbenchPage(
        key: const ValueKey('page-search'),
        controller: widget.controller,
        showBackButton: true,
        onOpenLibrary: _returnToLibraryHome,
        onOpenBookInLibrary: _openBookInProfessionalLibrary,
        onOpenSettings: _openSettings,
        onOpenChapterInLibrary: _openChapterFromAi,
      );
    } else if (space == LibrarySpace.entertainment) {
      activeChild = EntertainmentLibraryView(
        key: const ValueKey('page-entertainment-library'),
        controller: widget.controller,
        onSwitchSpace: _switchSpace,
        onOpenAi: _openAiWorkbench,
        onOpenSettings: _openSettings,
        onOpenNovelBook: _openNovelReader,
        onOpenPdfBook: _openEntertainmentPdf,
      );
    } else {
      activeChild = LibraryPage(
        key: const ValueKey('page-library'),
        controller: widget.controller,
        initialBookId: _jumpBookId,
        initialChapterId: _jumpChapterId,
        initialPage: _jumpPage,
        enteredFromExternalJump: _enteredLibraryFromAi,
        onReturnToPreviousView: _enteredLibraryFromAi
            ? _returnFromProfessionalJumpToAi
            : null,
        onSwitchSpace: _switchSpace,
        onOpenAi: _openAiWorkbench,
        onOpenSettings: _openSettings,
        manageSystemBack: false,
        backDispatcher: _libraryBackDispatcher,
      );
    }

    return PopScope(
      canPop: canPopApp,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        _handleSystemBack();
      },
      child: Scaffold(
        backgroundColor: p.canvas,
        body: LiquidAmbientBackdrop(
          child: SafeArea(
            child: AnimatedSwitcher(
              duration: const Duration(milliseconds: 220),
              reverseDuration: const Duration(milliseconds: 160),
              switchInCurve: Curves.easeOutCubic,
              switchOutCurve: Curves.easeInCubic,
              transitionBuilder: (child, animation) =>
                  FadeTransition(opacity: animation, child: child),
              child: activeChild,
            ),
          ),
        ),
      ),
    );
  }
}
