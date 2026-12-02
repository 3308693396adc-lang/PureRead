import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/physics.dart';
import 'package:pdfrx/pdfrx.dart';

import '../data/models.dart';
import '../state/pureread_controller.dart';
import '../theme/pureread_theme.dart';
import 'motion_primitives.dart';

/// 专为长篇 PDF 自然阅读调校的超低阻力丝滑滚动物理：
/// - Flutter 默认 `BouncingScrollPhysics` 的 `drag=0.135` 阻尼过大，手指一松几乎急刹；
///   这里改用更轻盈的自由滑行阻尼（`flingDrag=0.56` + 轻缓收尾减速 `constantDeceleration=140.0`）
///   与更高的甩动速度上限（`16000 px/s`），同力度单次滑行距离提升约 2.5 倍，轻触即停；
/// - 页面适应屏宽（横向无滚动余量）时自动锁定横向微漂移，竖向快滑稳如纸卷不左右晃动；
/// - 到达书首/书尾边界时自动平滑切入弹簧回弹，触感自然柔和。
class PureReadPdfScrollPhysics extends BouncingScrollPhysics {
  const PureReadPdfScrollPhysics({
    super.parent,
    this.flingDrag = 0.56,
    this.constantDeceleration = 140.0,
    this.maxFlingVelocityOverride = 16000.0,
  }) : super(decelerationRate: ScrollDecelerationRate.normal);

  /// 每秒速度保留比例（数值越大惯性滑行越远，默认 0.56，远高于 Flutter Bouncing 默认的 0.135）。
  final double flingDrag;

  /// 低速收尾恒定减速度（px/s²），避免极低速长时间缓慢蠕动，停靠利落自然。
  final double constantDeceleration;

  /// 最大甩动初速上限（px/s），支持一甩飞掠数十页厚教材。
  final double maxFlingVelocityOverride;

  @override
  PureReadPdfScrollPhysics applyTo(ScrollPhysics? ancestor) {
    return PureReadPdfScrollPhysics(
      parent: buildParent(ancestor),
      flingDrag: flingDrag,
      constantDeceleration: constantDeceleration,
      maxFlingVelocityOverride: maxFlingVelocityOverride,
    );
  }

  @override
  double get maxFlingVelocity => maxFlingVelocityOverride;

  @override
  double get minFlingVelocity => 35.0;

  bool _isLockedHorizontalAxis(ScrollMetrics position) {
    return position.axis == Axis.horizontal &&
        (position.maxScrollExtent - position.minScrollExtent).abs() < 1.0;
  }

  @override
  bool shouldAcceptUserOffset(ScrollMetrics position) {
    if (_isLockedHorizontalAxis(position)) return false;
    return super.shouldAcceptUserOffset(position);
  }

  @override
  double applyBoundaryConditions(ScrollMetrics position, double value) {
    if (_isLockedHorizontalAxis(position)) {
      if (value < position.minScrollExtent) {
        return value - position.minScrollExtent;
      }
      if (value > position.maxScrollExtent) {
        return value - position.maxScrollExtent;
      }
      return 0.0;
    }
    return super.applyBoundaryConditions(position, value);
  }

  @override
  Simulation? createBallisticSimulation(
    ScrollMetrics position,
    double velocity,
  ) {
    if (_isLockedHorizontalAxis(position) && !position.outOfRange) {
      return null;
    }
    final tolerance = toleranceFor(position);
    if (velocity.abs() >= tolerance.velocity || position.outOfRange) {
      return _LowFrictionBouncingSimulation(
        position: position.pixels,
        velocity: velocity,
        leadingExtent: position.minScrollExtent,
        trailingExtent: math.max(
          position.minScrollExtent,
          position.maxScrollExtent,
        ),
        spring: spring,
        drag: flingDrag,
        constantDeceleration: constantDeceleration,
        tolerance: tolerance,
      );
    }
    return null;
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is PureReadPdfScrollPhysics &&
          other.parent == parent &&
          other.flingDrag == flingDrag &&
          other.constantDeceleration == constantDeceleration &&
          other.maxFlingVelocityOverride == maxFlingVelocityOverride);

  @override
  int get hashCode => Object.hash(
    parent,
    flingDrag,
    constantDeceleration,
    maxFlingVelocityOverride,
  );
}

class _LowFrictionBouncingSimulation extends Simulation {
  _LowFrictionBouncingSimulation({
    required double position,
    required double velocity,
    required this.leadingExtent,
    required this.trailingExtent,
    required this.spring,
    required double drag,
    required double constantDeceleration,
    super.tolerance,
  }) {
    if (position < leadingExtent) {
      _springSimulation = _underscrollSimulation(position, velocity);
      _springTime = double.negativeInfinity;
    } else if (position > trailingExtent) {
      _springSimulation = _overscrollSimulation(position, velocity);
      _springTime = double.negativeInfinity;
    } else if (velocity.abs() < tolerance.velocity) {
      _springSimulation = ScrollSpringSimulation(
        spring,
        position,
        position.clamp(leadingExtent, trailingExtent),
        0.0,
        tolerance: tolerance,
      );
      _springTime = double.negativeInfinity;
    } else {
      _frictionSimulation = FrictionSimulation(
        drag,
        position,
        velocity,
        constantDeceleration: constantDeceleration,
        tolerance: tolerance,
      );
      final finalX = _frictionSimulation!.finalX;
      if (velocity > 0.0 && finalX > trailingExtent) {
        final hitTime = _frictionSimulation!.timeAtX(trailingExtent);
        if (hitTime.isFinite && hitTime >= 0.0) {
          _springTime = hitTime;
          _springSimulation = _overscrollSimulation(
            trailingExtent,
            math.min(_frictionSimulation!.dx(hitTime), _maxSpringVelocity),
          );
        } else {
          _springTime = double.infinity;
        }
      } else if (velocity < 0.0 && finalX < leadingExtent) {
        final hitTime = _frictionSimulation!.timeAtX(leadingExtent);
        if (hitTime.isFinite && hitTime >= 0.0) {
          _springTime = hitTime;
          _springSimulation = _underscrollSimulation(
            leadingExtent,
            math.max(_frictionSimulation!.dx(hitTime), -_maxSpringVelocity),
          );
        } else {
          _springTime = double.infinity;
        }
      } else {
        _springTime = double.infinity;
      }
    }
  }

  static const double _maxSpringVelocity = 4500.0;

  final double leadingExtent;
  final double trailingExtent;
  final SpringDescription spring;

  FrictionSimulation? _frictionSimulation;
  late Simulation _springSimulation;
  late double _springTime;
  double _timeOffset = 0.0;

  Simulation _underscrollSimulation(double x, double dx) =>
      ScrollSpringSimulation(spring, x, leadingExtent, dx, tolerance: tolerance);

  Simulation _overscrollSimulation(double x, double dx) =>
      ScrollSpringSimulation(spring, x, trailingExtent, dx, tolerance: tolerance);

  Simulation _selectSimulation(double time) {
    if (_frictionSimulation == null || time > _springTime) {
      _timeOffset = _springTime.isFinite ? _springTime : 0.0;
      return _springSimulation..tolerance = tolerance;
    }
    _timeOffset = 0.0;
    return _frictionSimulation!..tolerance = tolerance;
  }

  @override
  double x(double time) => _selectSimulation(time).x(time - _timeOffset);

  @override
  double dx(double time) => _selectSimulation(time).dx(time - _timeOffset);

  @override
  bool isDone(double time) => _selectSimulation(time).isDone(time - _timeOffset);
}

/// PDF 阅读器受控句柄：供外层单行阅读顶栏同步当前页码、切换页内查找/批注抽屉、
/// 触发快速跳页与新增批注弹窗，彻底消除阅读页顶部多层工具栏堆叠。
class PdfEvidenceViewerController extends ChangeNotifier {
  PdfEvidenceViewerController({int initialPhysicalPage = 1, int totalPages = 0})
    : _currentPhysicalPage = initialPhysicalPage.clamp(1, 999999),
      _totalPages = totalPages < 0 ? 0 : totalPages;

  int _currentPhysicalPage;
  int _totalPages;
  bool _showFindBar = false;
  bool _showAnnotations = false;

  void Function(int physicalPage)? _jumpHandler;
  VoidCallback? _addAnnotationHandler;
  bool _pendingAddAnnotation = false;

  int get currentPhysicalPage => _currentPhysicalPage;
  int get totalPages => _totalPages;
  bool get showFindBar => _showFindBar;
  bool get showAnnotations => _showAnnotations;

  void updatePageInfo(int physicalPage, {int? totalPages}) {
    final clamped = physicalPage.clamp(1, 999999);
    final nextTotal = totalPages != null && totalPages >= 0
        ? totalPages
        : _totalPages;
    if (_currentPhysicalPage == clamped && _totalPages == nextTotal) return;
    _currentPhysicalPage = clamped;
    _totalPages = nextTotal;
    notifyListeners();
  }

  void toggleFindBar() {
    _showFindBar = !_showFindBar;
    notifyListeners();
  }

  void setFindBarVisible(bool visible) {
    if (_showFindBar == visible) return;
    _showFindBar = visible;
    notifyListeners();
  }

  void toggleAnnotations() {
    _showAnnotations = !_showAnnotations;
    notifyListeners();
  }

  void setAnnotationsVisible(bool visible) {
    if (_showAnnotations == visible) return;
    _showAnnotations = visible;
    notifyListeners();
  }

  void jumpToPhysicalPage(int physicalPage) {
    final maxPage = _totalPages > 0 ? _totalPages : 999999;
    final clamped = physicalPage.clamp(1, maxPage);
    if (_jumpHandler != null) {
      _jumpHandler!(clamped);
    } else {
      updatePageInfo(clamped);
    }
  }

  void openAddAnnotation() {
    if (_addAnnotationHandler != null) {
      _pendingAddAnnotation = false;
      _addAnnotationHandler!.call();
    } else {
      // 当阅读器尚未挂载（如从要点/复盘 Tab 切回原文）时暂存请求，挂载后首帧自动弹出
      _pendingAddAnnotation = true;
    }
  }

  void _attach({
    required void Function(int physicalPage) onJump,
    required VoidCallback onAddAnnotation,
  }) {
    _jumpHandler = onJump;
    _addAnnotationHandler = onAddAnnotation;
    if (_pendingAddAnnotation) {
      _pendingAddAnnotation = false;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _addAnnotationHandler?.call();
      });
    }
  }

  void _detach() {
    _jumpHandler = null;
    _addAnnotationHandler = null;
  }
}

/// 原生 PDFium (`pdfrx`) 精读原文阅读器：
/// - 瞬时跳转目标物理页并高亮引用段落区域
/// - 页内关键词查找与快速跳转
/// - 物理/逻辑双页码胶囊（点击支持快速跳页）
/// - 锚定当前页的学术批注增删查
/// - 支持 `compactHeader`（移动端预览抽屉紧凑单行头）与 `embeddedInReader`（融入文库阅读单行顶栏 + 沉浸阅读）
class PdfEvidenceViewer extends StatefulWidget {
  const PdfEvidenceViewer({
    super.key,
    required this.controller,
    required this.target,
    this.onClose,
    this.showHeader = true,
    this.compactHeader = false,
    this.embeddedInReader = false,
    this.immersive = false,
    this.readerController,
    this.onPageChanged,
    this.onCanvasTap,
    this.onAskAiSelection,
  });

  final PureReadController controller;
  final PdfJumpTarget target;
  final VoidCallback? onClose;

  /// 是否显示自身头部工具栏（当 `embeddedInReader == true` 时强制由外层单行顶栏统一托管）。
  final bool showHeader;

  /// 紧凑单行头模式（适用于移动端底部 PDF 预览抽屉，高度 38px，省略双行标题）。
  final bool compactHeader;

  /// 是否嵌入文库精读工作台；为 true 时彻底隐藏内部重复工具栏，只渲染 PDF 正文与按需呼出的查找/批注条。
  final bool embeddedInReader;

  /// 沉浸式阅读态：隐藏工具栏及引用提示条，最大化原书扫描页可视面积。
  final bool immersive;

  /// 可选外部控制器，便于外层单行阅读顶栏实时显示页码并触发搜索/批注/跳页。
  final PdfEvidenceViewerController? readerController;

  /// 当前物理页码变化回调。
  final ValueChanged<int>? onPageChanged;

  /// 轻点正文画布时的回调（常用于一键切换沉浸式全屏阅读）。
  final VoidCallback? onCanvasTap;

  /// 用户在 PDF 正文划选文字后点击「问 AI 助教」的回调（携带选中文字与当前物理页码）。
  final void Function(String selectedText, int physicalPage)? onAskAiSelection;

  /// PDF 阅读器超低阻力丝滑滚动物理参数（公开便于单元测试验证配置完整性）。
  static const ScrollPhysics smoothScrollPhysics = PureReadPdfScrollPhysics();

  /// 处理 `pdfrx` 原生 `onGeneralTap`：
  /// - 仅响应单指轻点，放行双击缩放/长按选词/右键菜单；
  /// - 若当前已有文本选区或点在已选文字上，绝不误切沉浸模式，直接返回 `false` 交给 `pdfrx` 清除选区；
  /// - 无选区触发沉浸回调后同样返回 `false`，不吞掉底层常规事件处理。
  static bool handleSmoothPdfTap({
    required PdfViewerGeneralTapType tapType,
    required PdfViewerPart tapOn,
    required bool hasSelectedText,
    required VoidCallback onCanvasTap,
  }) {
    if (tapType != PdfViewerGeneralTapType.tap) return false;
    if (hasSelectedText || tapOn == PdfViewerPart.selectedText) {
      return false;
    }
    onCanvasTap();
    return false;
  }

  /// 构造零阻力、跟手顺滑的 [PdfViewerParams]（超低阻尼惯性滑行 + 大屏预缓存 + 轻量化阴影）。
  static PdfViewerParams buildSmoothViewerParams({
    required Color backgroundColor,
    VoidCallback? onCanvasTap,
    PdfViewerReadyCallback? onViewerReady,
    PdfPageChangedCallback? onPageChanged,
    PdfPageOverlaysBuilder? pageOverlaysBuilder,
    PdfViewerOverlaysBuilder? viewerOverlayBuilder,
    PdfViewerContextMenuUpdateMenuItemsFunction? customizeContextMenuItems,
  }) {
    return PdfViewerParams(
      backgroundColor: backgroundColor,
      scrollPhysics: smoothScrollPhysics,
      scrollPhysicsScale: const ClampingScrollPhysics(),
      interactionEndFrictionCoefficient: 0.00015,
      interactionDelegateProvider:
          const PdfViewerScrollInteractionDelegateProviderPhysics(
            panFriction: 14.0,
            zoomFriction: 14.0,
          ),
      scrollByMouseWheel: 0.55,
      verticalCacheExtent: 3.0,
      maxImageBytesCachedOnMemory: 160 * 1024 * 1024,
      pageDropShadow: const BoxShadow(
        color: Color(0x1E000000),
        blurRadius: 2,
        spreadRadius: 0,
        offset: Offset(0, 1),
      ),
      scaleInertiaMaxExcursion: 0.25,
      customizeContextMenuItems: customizeContextMenuItems,
      onGeneralTap: onCanvasTap == null
          ? null
          : (context, controller, details) {
              final hasSelectedText =
                  controller.isReady &&
                  controller.textSelectionDelegate.hasSelectedText;
              return handleSmoothPdfTap(
                tapType: details.type,
                tapOn: details.tapOn,
                hasSelectedText: hasSelectedText,
                onCanvasTap: onCanvasTap,
              );
            },
      onViewerReady: onViewerReady,
      onPageChanged: onPageChanged,
      pageOverlaysBuilder: pageOverlaysBuilder,
      viewerOverlayBuilder: viewerOverlayBuilder,
    );
  }

  @override
  State<PdfEvidenceViewer> createState() => _PdfEvidenceViewerState();
}

class _PdfEvidenceViewerState extends State<PdfEvidenceViewer> {
  final PdfViewerController _pdfCtrl = PdfViewerController();
  final TextEditingController _findCtrl = TextEditingController();

  PdfEvidenceViewerController? _ownedReaderCtrl;
  PdfEvidenceViewerController get _readerCtrl =>
      widget.readerController ?? _ownedReaderCtrl!;

  String _findQuery = '';
  bool _pdfReady = false;
  bool _highlightDismissed = false;
  bool _cachedFileExists = false;
  String _cachedPdfPath = '';
  bool _lastShowFindBar = false;
  bool _lastShowAnnotations = false;

  void _refreshFileExistsCache(String pdfPath) {
    _cachedPdfPath = pdfPath;
    _cachedFileExists = pdfPath.isNotEmpty && File(pdfPath).existsSync();
  }

  @override
  void initState() {
    super.initState();
    _refreshFileExistsCache(widget.target.pdfPath);
    final book = widget.controller.db.getBook(widget.target.bookId);
    final initPage = widget.target.physicalPage.clamp(1, 999999);
    if (widget.readerController == null) {
      _ownedReaderCtrl = PdfEvidenceViewerController(
        initialPhysicalPage: initPage,
        totalPages: book?.totalPages ?? 0,
      );
    } else {
      widget.readerController!.updatePageInfo(
        initPage,
        totalPages: book?.totalPages,
      );
    }
    _lastShowFindBar = _readerCtrl.showFindBar;
    _lastShowAnnotations = _readerCtrl.showAnnotations;
    _attachReaderController(_readerCtrl);
  }

  void _attachReaderController(PdfEvidenceViewerController ctrl) {
    ctrl.addListener(_onReaderControllerChanged);
    ctrl._attach(
      onJump: _handleJumpRequest,
      onAddAnnotation: () {
        final book = widget.controller.db.getBook(widget.target.bookId);
        _addAnnotationDialog(book);
      },
    );
  }

  void _detachReaderController(PdfEvidenceViewerController ctrl) {
    ctrl.removeListener(_onReaderControllerChanged);
    ctrl._detach();
  }

  void _onReaderControllerChanged() {
    if (!mounted) return;
    final findChanged = _lastShowFindBar != _readerCtrl.showFindBar;
    final annChanged = _lastShowAnnotations != _readerCtrl.showAnnotations;
    _lastShowFindBar = _readerCtrl.showFindBar;
    _lastShowAnnotations = _readerCtrl.showAnnotations;
    // 在原生 PDFium 嵌入阅读模式且未展开内部顶栏/批注抽屉时，
    // 滑动翻页仅由外层顶栏 ListenableBuilder 局部更新页码，绝不整树重建 PdfViewer，彻底消除快速滑行卡顿。
    if (widget.embeddedInReader &&
        _cachedFileExists &&
        !findChanged &&
        !annChanged &&
        !_readerCtrl.showAnnotations) {
      return;
    }
    setState(() {});
  }

  @override
  void didUpdateWidget(PdfEvidenceViewer oldWidget) {
    super.didUpdateWidget(oldWidget);

    if (oldWidget.readerController != widget.readerController) {
      final oldCtrl = oldWidget.readerController ?? _ownedReaderCtrl;
      if (oldCtrl != null) _detachReaderController(oldCtrl);
      if (widget.readerController == null) {
        _ownedReaderCtrl ??= PdfEvidenceViewerController(
          initialPhysicalPage: widget.target.physicalPage.clamp(1, 999999),
        );
      } else {
        _ownedReaderCtrl?.dispose();
        _ownedReaderCtrl = null;
      }
      _lastShowFindBar = _readerCtrl.showFindBar;
      _lastShowAnnotations = _readerCtrl.showAnnotations;
      _attachReaderController(_readerCtrl);
    }

    final highlightChanged =
        oldWidget.target.highlightText != widget.target.highlightText ||
        oldWidget.target.paragraphId != widget.target.paragraphId ||
        oldWidget.target.highlightBBoxes.length !=
            widget.target.highlightBBoxes.length;
    if (highlightChanged) {
      _highlightDismissed = false;
    }

    if (_cachedPdfPath != widget.target.pdfPath) {
      _refreshFileExistsCache(widget.target.pdfPath);
    }

    final book = widget.controller.db.getBook(widget.target.bookId);
    if (oldWidget.target.pdfPath != widget.target.pdfPath) {
      _pdfReady = false;
      final nextPage = widget.target.physicalPage.clamp(1, 999999);
      _readerCtrl.updatePageInfo(nextPage, totalPages: book?.totalPages);
    } else if (oldWidget.target.physicalPage != widget.target.physicalPage ||
        highlightChanged) {
      final nextPage = widget.target.physicalPage.clamp(1, 999999);
      _readerCtrl.updatePageInfo(nextPage, totalPages: book?.totalPages);
      if (_pdfReady) {
        _jumpPdfEngineToPage(
          nextPage,
          anchor: _anchorForHighlight(widget.target.highlightBBoxes),
        );
      }
    }
  }

  PdfPageAnchor _anchorForHighlight(List<NormalizedBBox> boxes) {
    if (boxes.isEmpty) return PdfPageAnchor.top;
    final top = boxes.first.top;
    if (top < 0.34) return PdfPageAnchor.top;
    if (top < 0.68) return PdfPageAnchor.center;
    return PdfPageAnchor.bottom;
  }

  void _handleJumpRequest(int physicalPage) {
    final maxPage = _readerCtrl.totalPages > 0 ? _readerCtrl.totalPages : 999999;
    final clamped = physicalPage.clamp(1, maxPage);
    _readerCtrl.updatePageInfo(clamped);
    widget.onPageChanged?.call(clamped);
    if (_pdfReady) {
      _jumpPdfEngineToPage(clamped);
    }
  }

  void _jumpPdfEngineToPage(int page, {PdfPageAnchor anchor = PdfPageAnchor.top}) {
    if (!_pdfCtrl.isReady) return;
    final clamped = page.clamp(1, _pdfCtrl.pageCount.clamp(1, 999999));
    _pdfCtrl.goToPage(pageNumber: clamped, anchor: anchor);
  }

  @override
  void dispose() {
    _detachReaderController(_readerCtrl);
    _ownedReaderCtrl?.dispose();
    _findCtrl.dispose();
    super.dispose();
  }

  Future<void> _openJumpPageDialog(PureBook? book) async {
    final offset = book?.pageOffset ?? widget.target.pageOffset;
    final currentPhysical = _readerCtrl.currentPhysicalPage;
    final total = _readerCtrl.totalPages > 0
        ? _readerCtrl.totalPages
        : (book?.totalPages ?? 0);
    final targetPhysical = await showDialog<int>(
      context: context,
      builder: (_) => _PdfJumpPageDialog(
        currentPhysicalPage: currentPhysical,
        pageOffset: offset,
        totalPages: total,
      ),
    );
    if (targetPhysical != null && mounted) {
      _handleJumpRequest(targetPhysical);
    }
  }

  Future<void> _addAnnotationDialog(PureBook? book) async {
    final currentPhysical = _readerCtrl.currentPhysicalPage;
    final result = await showDialog<({String quote, String note})>(
      context: context,
      builder: (_) => _PdfAddAnnotationDialog(
        physicalPage: currentPhysical,
        initialQuote: widget.target.highlightText,
      ),
    );
    if (result != null && result.note.isNotEmpty && mounted) {
      final now = DateTime.now().toUtc();
      final offset = book?.pageOffset ?? widget.target.pageOffset;
      widget.controller.db.upsertAnnotation(
        BookAnnotation(
          id: 'ann_${now.microsecondsSinceEpoch}',
          bookId: widget.target.bookId,
          chapterId: widget.target.chapterId,
          physicalPage: currentPhysical,
          logicalPage: currentPhysical - offset,
          paragraphId: widget.target.paragraphId,
          quote: result.quote,
          note: result.note,
          bboxes: widget.target.highlightBBoxes,
          createdAt: now,
          updatedAt: now,
        ),
      );
      widget.controller.notifyDataChanged();
      _readerCtrl.setAnnotationsVisible(true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = PureReadPalette.of(context);
    final shouldShowHeader =
        widget.showHeader && !widget.embeddedInReader && !widget.immersive;
    final showAnnDrawer = !widget.immersive && _readerCtrl.showAnnotations;
    final currentPhysical = _readerCtrl.currentPhysicalPage;
    final fileExists = _cachedFileExists;

    final PureBook? book = (shouldShowHeader || showAnnDrawer)
        ? widget.controller.db.getBook(widget.target.bookId)
        : null;
    final offset = book?.pageOffset ?? widget.target.pageOffset;
    final logicalPage = currentPhysical - offset;
    final pageLabel = offset != 0 && logicalPage > 0
        ? (widget.compactHeader
              ? 'P.$logicalPage'
              : 'P.$logicalPage ($currentPhysical)')
        : 'P.$currentPhysical';
    final annotations = (shouldShowHeader || showAnnDrawer)
        ? widget.controller.db.listAnnotations(
            widget.target.bookId,
            physicalPage: currentPhysical,
          )
        : const <BookAnnotation>[];

    final shouldShowHighlight =
        !widget.immersive &&
        !_highlightDismissed &&
        widget.target.highlightText.isNotEmpty;

    return Container(
      key: ValueKey('pdf-evidence-viewer-${widget.target.bookId}'),
      color: p.surface,
      child: Column(
        children: [
          if (shouldShowHeader)
            _buildHeader(
              p,
              book: book,
              pageLabel: pageLabel,
              annotationCount: annotations.length,
            ),
          if (!widget.immersive && _readerCtrl.showFindBar)
            _buildFindBar(p),
          if (shouldShowHighlight)
            Container(
              width: double.infinity,
              padding: const EdgeInsets.fromLTRB(12, 6, 6, 6),
              decoration: BoxDecoration(
                color: p.reviewBg,
                border: Border(
                  bottom: BorderSide(
                    color: p.amberBorder.withValues(alpha: 0.35),
                  ),
                ),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  Icon(Icons.highlight_rounded, size: 14, color: p.amberInk),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      widget.target.highlightText,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12,
                        color: p.amberInk,
                        height: 1.35,
                      ),
                    ),
                  ),
                  IconButton(
                    tooltip: '收起摘录提示',
                    visualDensity: VisualDensity.compact,
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(
                      minWidth: 26,
                      minHeight: 26,
                    ),
                    icon: Icon(
                      Icons.close_rounded,
                      size: 15,
                      color: p.amberInk,
                    ),
                    onPressed: () =>
                        setState(() => _highlightDismissed = true),
                  ),
                ],
              ),
            ),
          Expanded(
            child: fileExists
                ? _buildNativePdfiumViewer(p)
                : GestureDetector(
                    behavior: HitTestBehavior.translucent,
                    onTap: widget.onCanvasTap,
                    child: _buildTextFallbackEvidenceView(p),
                  ),
          ),
          if (!widget.immersive && _readerCtrl.showAnnotations)
            _buildAnnotationsDrawer(p, annotations),
        ],
      ),
    );
  }

  Widget _buildHeader(
    PureReadPalette p, {
    required PureBook? book,
    required String pageLabel,
    required int annotationCount,
  }) {
    final compact = widget.compactHeader;
    final headerTitle = compact && widget.target.chapterTitle.isNotEmpty
        ? '${widget.target.bookTitle} · ${widget.target.chapterTitle}'
        : widget.target.bookTitle;

    return Container(
      key: const ValueKey('pdf-viewer-header'),
      height: compact ? 38 : 44,
      padding: EdgeInsets.symmetric(horizontal: compact ? 10 : 12),
      decoration: BoxDecoration(
        color: p.surface,
        border: Border(bottom: BorderSide(color: p.border)),
      ),
      child: Row(
        children: [
          if (!compact) ...[
            Icon(Icons.menu_book_outlined, size: 15, color: p.inkSecondary),
            const SizedBox(width: 8),
          ],
          Expanded(
            child: compact
                ? Text(
                    headerTitle,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w600,
                      color: p.ink,
                    ),
                  )
                : Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        widget.target.bookTitle,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w600,
                          color: p.ink,
                        ),
                      ),
                      if (widget.target.chapterTitle.isNotEmpty)
                        Text(
                          widget.target.chapterTitle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 10.5, color: p.inkMuted),
                        ),
                    ],
                  ),
          ),
          const SizedBox(width: 6),
          SpringTactileSurface(
            borderRadius: BorderRadius.circular(6),
            pressedScale: 0.94,
            onTap: () => _openJumpPageDialog(book),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
              decoration: BoxDecoration(
                color: p.surfaceSubtle,
                borderRadius: BorderRadius.circular(6),
              ),
              child: Text(
                pageLabel,
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w600,
                  color: p.inkSecondary,
                ),
              ),
            ),
          ),
          const SizedBox(width: 2),
          IconButton(
            tooltip: '页内检索',
            visualDensity: VisualDensity.compact,
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints(minWidth: 30, minHeight: 30),
            icon: Icon(
              Icons.search_rounded,
              size: 17,
              color: _readerCtrl.showFindBar ? p.ink : p.inkMuted,
            ),
            onPressed: _readerCtrl.toggleFindBar,
          ),
          IconButton(
            tooltip: '精读批注 ($annotationCount)',
            visualDensity: VisualDensity.compact,
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints(minWidth: 30, minHeight: 30),
            icon: Icon(
              _readerCtrl.showAnnotations
                  ? Icons.bookmark_rounded
                  : Icons.bookmark_border_rounded,
              size: 17,
              color: _readerCtrl.showAnnotations ? p.amberBorder : p.inkMuted,
            ),
            onPressed: _readerCtrl.toggleAnnotations,
          ),
          IconButton(
            tooltip: '添加本页批注',
            visualDensity: VisualDensity.compact,
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints(minWidth: 30, minHeight: 30),
            icon: Icon(Icons.edit_note_rounded, size: 18, color: p.inkMuted),
            onPressed: () => _addAnnotationDialog(book),
          ),
          if (widget.onClose != null)
            IconButton(
              tooltip: '关闭预览',
              visualDensity: VisualDensity.compact,
              padding: EdgeInsets.zero,
              constraints: const BoxConstraints(minWidth: 30, minHeight: 30),
              icon: Icon(Icons.close_rounded, size: 17, color: p.inkMuted),
              onPressed: widget.onClose,
            ),
        ],
      ),
    );
  }

  Widget _buildFindBar(PureReadPalette p) {
    return Container(
      key: const ValueKey('pdf-find-bar'),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: p.surfaceSubtle,
        border: Border(bottom: BorderSide(color: p.border)),
      ),
      child: Row(
        children: [
          Expanded(
            child: TextField(
              controller: _findCtrl,
              autofocus: true,
              decoration: const InputDecoration(
                isDense: true,
                hintText: '书内查找…',
                contentPadding: EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 7,
                ),
              ),
              onChanged: (v) => setState(() => _findQuery = v.trim()),
            ),
          ),
          if (_findQuery.isNotEmpty) ...[
            const SizedBox(width: 6),
            _InBookFindJumpChip(
              controller: widget.controller,
              bookId: widget.target.bookId,
              query: _findQuery,
              onJump: _handleJumpRequest,
            ),
          ],
          const SizedBox(width: 4),
          IconButton(
            tooltip: '关闭查找',
            visualDensity: VisualDensity.compact,
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
            icon: Icon(Icons.close_rounded, size: 16, color: p.inkMuted),
            onPressed: () => _readerCtrl.setFindBarVisible(false),
          ),
        ],
      ),
    );
  }

  Widget _buildNativePdfiumViewer(PureReadPalette p) {
    return RepaintBoundary(
      child: PdfViewer.file(
      widget.target.pdfPath,
      key: ValueKey('pdfrx-${widget.target.pdfPath}'),
      controller: _pdfCtrl,
      initialPageNumber: _readerCtrl.currentPhysicalPage.clamp(1, 999999),
      params: PdfEvidenceViewer.buildSmoothViewerParams(
        backgroundColor: p.canvas,
        onCanvasTap: widget.onCanvasTap,
        customizeContextMenuItems: widget.onAskAiSelection == null
            ? null
            : (params, items) {
                if (params.contextMenuFor != PdfViewerPart.selectedText) return;
                items.insert(
                  0,
                  ContextMenuButtonItem(
                    label: '问 AI 助教',
                    onPressed: () {
                      params.dismissContextMenu();
                      params.textSelectionDelegate.getSelectedText().then((t) {
                        final clean = t.trim();
                        if (clean.isNotEmpty && mounted) {
                          widget.onAskAiSelection?.call(
                            clean,
                            _readerCtrl.currentPhysicalPage,
                          );
                        }
                      });
                    },
                  ),
                );
              },
        onViewerReady: (document, controller) {
          _pdfReady = true;
          final pageCount = document.pages.length;
          final clamped = _readerCtrl.currentPhysicalPage.clamp(
            1,
            pageCount.clamp(1, 999999),
          );
          if (mounted) {
            _readerCtrl.updatePageInfo(clamped, totalPages: pageCount);
          }
          controller.goToPage(
            pageNumber: clamped,
            anchor: _anchorForHighlight(widget.target.highlightBBoxes),
          );
        },
        onPageChanged: (pageNumber) {
          if (pageNumber != null &&
              pageNumber != _readerCtrl.currentPhysicalPage &&
              mounted) {
            _readerCtrl.updatePageInfo(pageNumber);
            widget.onPageChanged?.call(pageNumber);
          }
        },
        viewerOverlayBuilder: (context, size, handleLinkTap) => [
          PdfViewerScrollThumb(
            controller: _pdfCtrl,
            orientation: ScrollbarOrientation.right,
            margin: 4,
            thumbSize: const Size(26, 36),
            thumbBuilder: (ctx, thumbSize, pageNumber, controller) {
              final palette = PureReadPalette.of(ctx);
              final dispPage = pageNumber == null
                  ? ''
                  : (widget.target.pageOffset != 0 &&
                            pageNumber - widget.target.pageOffset > 0
                        ? '${pageNumber - widget.target.pageOffset}'
                        : '$pageNumber');
              return Container(
                decoration: BoxDecoration(
                  color: palette.surface.withValues(alpha: 0.86),
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(
                    color: palette.borderStrong.withValues(alpha: 0.7),
                    width: 0.8,
                  ),
                  boxShadow: [
                    BoxShadow(
                      color: Colors.black.withValues(alpha: 0.10),
                      blurRadius: 4,
                      offset: const Offset(0, 1),
                    ),
                  ],
                ),
                alignment: Alignment.center,
                child: Text(
                  dispPage,
                  maxLines: 1,
                  overflow: TextOverflow.clip,
                  style: TextStyle(
                    fontSize: 9.5,
                    fontWeight: FontWeight.w600,
                    color: palette.inkSecondary,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              );
            },
          ),
        ],
        pageOverlaysBuilder: (context, pageRect, page) {
          if (page.pageNumber != widget.target.physicalPage) {
            return const [];
          }
          final boxes = widget.target.highlightBBoxes;
          if (boxes.isEmpty) {
            return [
              Positioned(
                left: 0,
                top: 0,
                right: 0,
                child: Container(height: 3, color: p.amberBorder),
              ),
            ];
          }
          return [
            for (final box in boxes)
              Positioned(
                left: box.left * pageRect.width,
                top: box.top * pageRect.height,
                width: (box.width * pageRect.width).clamp(8.0, pageRect.width),
                height: (box.height * pageRect.height).clamp(
                  10.0,
                  pageRect.height,
                ),
                child: IgnorePointer(
                  child: Container(
                    decoration: BoxDecoration(
                      color: p.amberHighlight,
                      borderRadius: BorderRadius.circular(3),
                      border: Border.all(
                        color: p.amberBorder.withValues(alpha: 0.72),
                        width: 1,
                      ),
                    ),
                  ),
                ),
              ),
          ];
        },
      ),
      ),
    );
  }

  /// 当原书 PDF 尚未传输或处于无头测试环境时，优雅回退为已清洗的结构化段落预览。
  Widget _buildTextFallbackEvidenceView(PureReadPalette p) {
    final currentPhysical = _readerCtrl.currentPhysicalPage;
    final paras = widget.controller.db
        .listBookParagraphs(widget.target.bookId)
        .where((e) => e.physicalPage == currentPhysical)
        .toList();
    return ListView(
      padding: const EdgeInsets.all(14),
      children: [
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
          decoration: BoxDecoration(
            color: p.surfaceSubtle,
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: p.border),
          ),
          child: Row(
            children: [
              Icon(Icons.description_outlined, size: 17, color: p.inkSecondary),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  '原书结构化段落预览（物理 P.$currentPhysical）',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: p.inkSecondary,
                  ),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 12),
        if (paras.isEmpty)
          Text(
            widget.target.highlightText.isNotEmpty
                ? widget.target.highlightText
                : '本页暂无已索引正文段落。',
            style: TextStyle(fontSize: 14, color: p.ink, height: 1.65),
          )
        else
          for (final para in paras)
            Container(
              margin: const EdgeInsets.only(bottom: 10),
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: para.id == widget.target.paragraphId
                    ? p.amberHighlight.withValues(alpha: 0.25)
                    : p.surface,
                borderRadius: BorderRadius.circular(10),
                border: Border.all(
                  color: para.id == widget.target.paragraphId
                      ? p.amberBorder
                      : p.border,
                ),
              ),
              child: Text(
                para.text,
                style: TextStyle(fontSize: 14, color: p.ink, height: 1.65),
              ),
            ),
      ],
    );
  }

  Widget _buildAnnotationsDrawer(
    PureReadPalette p,
    List<BookAnnotation> annotations,
  ) {
    return Container(
      key: const ValueKey('pdf-annotations-drawer'),
      constraints: const BoxConstraints(maxHeight: 200),
      decoration: BoxDecoration(
        color: p.surfaceSubtle,
        border: Border(top: BorderSide(color: p.border)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
            child: Row(
              children: [
                Text(
                  '本页批注 (${annotations.length})',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: p.inkSecondary,
                  ),
                ),
                const Spacer(),
                TextButton.icon(
                  onPressed: () => _addAnnotationDialog(
                    widget.controller.db.getBook(widget.target.bookId),
                  ),
                  icon: const Icon(Icons.add_rounded, size: 15),
                  label: const Text('新增'),
                ),
                IconButton(
                  tooltip: '收起批注',
                  visualDensity: VisualDensity.compact,
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(
                    minWidth: 28,
                    minHeight: 28,
                  ),
                  icon: Icon(Icons.close_rounded, size: 16, color: p.inkMuted),
                  onPressed: () => _readerCtrl.setAnnotationsVisible(false),
                ),
              ],
            ),
          ),
          Expanded(
            child: annotations.isEmpty
                ? Center(
                    child: Text(
                      '本页尚无批注，点击上方「新增」记录精读批注。',
                      style: TextStyle(fontSize: 12, color: p.inkMuted),
                    ),
                  )
                : ListView.builder(
                    padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
                    itemCount: annotations.length,
                    itemBuilder: (ctx, idx) {
                      final a = annotations[idx];
                      return Container(
                        margin: const EdgeInsets.only(bottom: 6),
                        padding: const EdgeInsets.all(10),
                        decoration: BoxDecoration(
                          color: p.surface,
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(color: p.border),
                        ),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  if (a.quote.isNotEmpty)
                                    Text(
                                      '“${a.quote}”',
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 11.5,
                                        color: p.inkMuted,
                                      ),
                                    ),
                                  Text(
                                    a.note,
                                    style: TextStyle(
                                      fontSize: 12.5,
                                      color: p.ink,
                                      height: 1.45,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            IconButton(
                              icon: Icon(
                                Icons.delete_outline_rounded,
                                size: 16,
                                color: p.inkMuted,
                              ),
                              onPressed: () {
                                widget.controller.db.deleteAnnotation(a.id);
                                widget.controller.notifyDataChanged();
                                setState(() {});
                              },
                            ),
                          ],
                        ),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }
}

class _PdfJumpPageDialog extends StatefulWidget {
  const _PdfJumpPageDialog({
    required this.currentPhysicalPage,
    required this.pageOffset,
    required this.totalPages,
  });

  final int currentPhysicalPage;
  final int pageOffset;
  final int totalPages;

  @override
  State<_PdfJumpPageDialog> createState() => _PdfJumpPageDialogState();
}

class _PdfJumpPageDialogState extends State<_PdfJumpPageDialog> {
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
      title: const Text('快速跳转页码'),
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
              key: const ValueKey('input-jump-page'),
              controller: _ctrl,
              autofocus: true,
              keyboardType: TextInputType.number,
              decoration: InputDecoration(
                labelText: _inputIsLogical ? '书本印刷页码' : 'PDF 物理页码',
                helperText: widget.totalPages > 0
                    ? '共 ${widget.totalPages} 页'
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

class _PdfAddAnnotationDialog extends StatefulWidget {
  const _PdfAddAnnotationDialog({
    required this.physicalPage,
    required this.initialQuote,
  });

  final int physicalPage;
  final String initialQuote;

  @override
  State<_PdfAddAnnotationDialog> createState() =>
      _PdfAddAnnotationDialogState();
}

class _PdfAddAnnotationDialogState extends State<_PdfAddAnnotationDialog> {
  late final TextEditingController _quoteCtrl;
  late final TextEditingController _noteCtrl;

  @override
  void initState() {
    super.initState();
    _quoteCtrl = TextEditingController(text: widget.initialQuote);
    _noteCtrl = TextEditingController();
  }

  @override
  void dispose() {
    _quoteCtrl.dispose();
    _noteCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text('新增批注 · P.${widget.physicalPage}'),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 420),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: _quoteCtrl,
              maxLines: 2,
              decoration: const InputDecoration(labelText: '摘录（可选）'),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _noteCtrl,
              maxLines: 4,
              autofocus: true,
              decoration: const InputDecoration(
                labelText: '批注',
                hintText: '输入批注内容…',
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
          onPressed: () => Navigator.of(context).pop((
            quote: _quoteCtrl.text.trim(),
            note: _noteCtrl.text.trim(),
          )),
          child: const Text('保存'),
        ),
      ],
    );
  }
}

class _InBookFindJumpChip extends StatelessWidget {
  const _InBookFindJumpChip({
    required this.controller,
    required this.bookId,
    required this.query,
    required this.onJump,
  });

  final PureReadController controller;
  final String bookId;
  final String query;
  final ValueChanged<int> onJump;

  @override
  Widget build(BuildContext context) {
    final p = PureReadPalette.of(context);
    final res = controller.db.searchParagraphs(query, bookId: bookId, limit: 8);
    if (res.hits.isEmpty) {
      return Text('0 处', style: TextStyle(fontSize: 12, color: p.inkMuted));
    }
    return SpringTactileSurface(
      onTap: () => onJump(res.hits.first.paragraph.physicalPage),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(
          color: p.ink,
          borderRadius: BorderRadius.circular(8),
        ),
        child: Text(
          '跳至 P.${res.hits.first.displayPage} (${res.hits.length}处)',
          style: TextStyle(
            fontSize: 11.5,
            fontWeight: FontWeight.w600,
            color: p.surface,
          ),
        ),
      ),
    );
  }
}
