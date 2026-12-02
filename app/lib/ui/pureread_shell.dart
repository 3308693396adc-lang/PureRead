import 'dart:async';

import 'package:flutter/material.dart';

import '../data/models.dart';
import '../state/pureread_controller.dart';
import '../theme/pureread_theme.dart';
import 'library_page.dart';
import 'liquid_glass.dart';
import 'motion_primitives.dart';
import 'pdf_evidence_viewer.dart';
import 'search_workbench_page.dart';
import 'settings_sync_page.dart';

/// PureRead 极简顶层导航壳层：
/// - 彻底移除左侧侧滑菜单栏，改由主工作台右上角三个「透明玻璃小圆圈」（对话项目 +、文库、设置）直达各核心页面；
/// - 内置全局 [PopScope] 拦截 Android 系统返回键与边缘侧滑：在文库内逐级回退
///   （沉浸阅读 -> 原文精读 -> 书籍目录 -> 分类书架 -> 文库分类 -> 返回主工作台），防止误退 App。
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
  bool _enteredLibraryFromSearch = false;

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

  void _openLibrary() {
    FocusScope.of(context).unfocus();
    setState(() {
      _enteredLibraryFromSearch = false;
      _jumpBookId = null;
      _jumpChapterId = null;
      _jumpPage = null;
    });
    widget.controller.setTopNavIndex(1);
  }

  void _openBookInLibrary(String bookId) {
    FocusScope.of(context).unfocus();
    setState(() {
      _enteredLibraryFromSearch = false;
      _jumpBookId = bookId;
      _jumpChapterId = null;
      _jumpPage = null;
    });
    widget.controller.setTopNavIndex(1);
  }

  void _returnFromLibraryToSearch() {
    setState(() {
      _enteredLibraryFromSearch = false;
      _jumpBookId = null;
      _jumpChapterId = null;
      _jumpPage = null;
    });
    widget.controller.setTopNavIndex(0);
  }

  void _handleSystemBack() {
    if (widget.controller.topNavIndex == 1) {
      final handled = _libraryBackDispatcher.dispatchBack();
      if (!handled) {
        _returnFromLibraryToSearch();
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
    final navIdx = widget.controller.topNavIndex;
    final canPopApp = navIdx == 0;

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
            child: LiquidViewSwitcher(
              child: navIdx == 0
                  ? SearchWorkbenchPage(
                      key: const ValueKey('page-search'),
                      controller: widget.controller,
                      onOpenLibrary: _openLibrary,
                      onOpenBookInLibrary: _openBookInLibrary,
                      onOpenSettings: _openSettings,
                      onOpenChapterInLibrary: (bookId, chapterId, page) {
                        setState(() {
                          _jumpBookId = bookId;
                          _jumpChapterId = chapterId;
                          _jumpPage = page;
                          _enteredLibraryFromSearch = true;
                        });
                        widget.controller.setTopNavIndex(1);
                      },
                    )
                  : LibraryPage(
                      key: const ValueKey('page-library'),
                      controller: widget.controller,
                      initialBookId: _jumpBookId,
                      initialChapterId: _jumpChapterId,
                      initialPage: _jumpPage,
                      enteredFromExternalJump: _enteredLibraryFromSearch,
                      onReturnToPreviousView: _returnFromLibraryToSearch,
                      onOpenSettings: _openSettings,
                      manageSystemBack: false,
                      backDispatcher: _libraryBackDispatcher,
                    ),
            ),
          ),
        ),
      ),
    );
  }
}
