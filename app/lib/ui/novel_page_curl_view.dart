import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import '../data/models.dart';

/// 翻页方向状态。
enum _PageTurnDirection { none, next, prev }

/// 外部程序触发真实物理翻书动画的控制器（供键盘方向键或外部按钮调用）。
class NovelPageTurnController {
  VoidCallback? _onTriggerNext;
  VoidCallback? _onTriggerPrev;

  void _attach({required VoidCallback onNext, required VoidCallback onPrev}) {
    _onTriggerNext = onNext;
    _onTriggerPrev = onPrev;
  }

  void _detach() {
    _onTriggerNext = null;
    _onTriggerPrev = null;
  }

  void turnNext() => _onTriggerNext?.call();
  void turnPrev() => _onTriggerPrev?.call();
}

/// 不可变单帧卷页渲染状态（通过 [ValueNotifier] 局部刷新，拖拽期间零正文子树重建）。
@immutable
class _CurlFrameState {
  const _CurlFrameState({
    this.direction = _PageTurnDirection.none,
    this.progress = 0.0,
    this.touchY = 0.75,
    this.fromTopCorner = false,
  });

  final _PageTurnDirection direction;

  /// `0.0` = 静止未翻，`1.0` = 完整翻过。
  final double progress;

  /// 归一化触点纵坐标（`0.0..1.0`），控制真实卷角倾角。
  final double touchY;

  /// 是否从右上角起手翻折。
  final bool fromTopCorner;

  bool get isActive =>
      direction != _PageTurnDirection.none && progress > 0.0005;

  static const idle = _CurlFrameState();
}

/// 真实物理仿真翻书 & 平移翻页视图：
/// - 采用单一底层 [Listener] 指针状态机，彻底消除 Tap 与 HorizontalDrag 的手势竞技场冲突，
///   轻触中间（28%~72%）100% 稳定唤出/收起菜单，绝不卡着无响应；
/// - 仿真模式（[NovelPageTurnMode.paged]）采用精确 2D 折线镜面反射 + 书脊刚体约束几何，
///   支持手指任意位置真实跟手卷页、背面纸张隐约透字、柱面弯曲高光、纸页投影及松手惯性结算；
/// - 支持点按左右侧平滑自动演绎完整物理翻页，快速连点自动无阻塞衔接，绝不卡死。
class NovelPageTurnView extends StatefulWidget {
  const NovelPageTurnView({
    super.key,
    required this.mode,
    required this.paperBg,
    required this.isDark,
    required this.hasPrevPage,
    required this.hasNextPage,
    required this.overlayVisible,
    required this.currentPageBuilder,
    required this.prevPageBuilder,
    required this.nextPageBuilder,
    required this.onCommitNextPage,
    required this.onCommitPrevPage,
    required this.onCenterTap,
    required this.onDismissOverlay,
    required this.onBoundaryReached,
    this.controller,
  });

  final NovelPageTurnMode mode;
  final Color paperBg;
  final bool isDark;
  final bool hasPrevPage;
  final bool hasNextPage;
  final bool overlayVisible;
  final WidgetBuilder currentPageBuilder;
  final WidgetBuilder prevPageBuilder;
  final WidgetBuilder nextPageBuilder;
  final VoidCallback onCommitNextPage;
  final VoidCallback onCommitPrevPage;
  final VoidCallback onCenterTap;
  final VoidCallback onDismissOverlay;
  final void Function(String side) onBoundaryReached;
  final NovelPageTurnController? controller;

  @override
  State<NovelPageTurnView> createState() => _NovelPageTurnViewState();
}

class _NovelPageTurnViewState extends State<NovelPageTurnView>
    with SingleTickerProviderStateMixin {
  late final AnimationController _animCtrl;
  final ValueNotifier<_CurlFrameState> _frame = ValueNotifier<_CurlFrameState>(
    _CurlFrameState.idle,
  );

  // 动画起止参数
  double _animFromProgress = 0.0;
  double _animToProgress = 0.0;
  double _animFromTouchY = 0.75;
  double _animToTouchY = 0.75;
  bool _animCommitOnFinish = false;
  _PageTurnDirection _animDirection = _PageTurnDirection.none;
  bool _animFromTop = false;

  // 统一原始指针状态机（彻底避免 GestureArena 吞掉中央点击）
  int? _activePointer;
  Offset _downPos = Offset.zero;
  Offset _lastPos = Offset.zero;
  Duration _lastTime = Duration.zero;
  double _velocityX = 0.0;
  bool _isDragging = false;
  bool _dragFromTop = false;
  bool _boundaryNotifiedInGesture = false;
  _PageTurnDirection _dragDir = _PageTurnDirection.none;
  Size _viewportSize = Size.zero;

  static const double _dragStartSlop = 12.0;

  @override
  void initState() {
    super.initState();
    _animCtrl =
        AnimationController(
            vsync: this,
            duration: const Duration(milliseconds: 360),
          )
          ..addListener(_onAnimTick)
          ..addStatusListener(_onAnimStatus);
    widget.controller?._attach(
      onNext: () => _triggerProgrammaticTurn(_PageTurnDirection.next),
      onPrev: () => _triggerProgrammaticTurn(_PageTurnDirection.prev),
    );
  }

  @override
  void didUpdateWidget(NovelPageTurnView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller?._detach();
      widget.controller?._attach(
        onNext: () => _triggerProgrammaticTurn(_PageTurnDirection.next),
        onPrev: () => _triggerProgrammaticTurn(_PageTurnDirection.prev),
      );
    }
  }

  @override
  void dispose() {
    widget.controller?._detach();
    _animCtrl.removeListener(_onAnimTick);
    _animCtrl.removeStatusListener(_onAnimStatus);
    _animCtrl.dispose();
    _frame.dispose();
    super.dispose();
  }

  void _onAnimTick() {
    if (_animDirection == _PageTurnDirection.none) return;
    final t = Curves.easeOutCubic.transform(_animCtrl.value);
    final prog = (_animFromProgress + (_animToProgress - _animFromProgress) * t)
        .clamp(0.0, 1.0);
    final ty = (_animFromTouchY + (_animToTouchY - _animFromTouchY) * t).clamp(
      0.08,
      0.92,
    );
    _frame.value = _CurlFrameState(
      direction: _animDirection,
      progress: prog,
      touchY: ty,
      fromTopCorner: _animFromTop,
    );
  }

  void _onAnimStatus(AnimationStatus status) {
    if (status != AnimationStatus.completed) return;
    _finishAnimationImmediate();
  }

  /// 立即结算当前正在进行的翻页动画（确保快速连点绝不卡死、不丢翻页）。
  void _finishAnimationImmediate() {
    final dir = _animDirection;
    final shouldCommit = _animCommitOnFinish;
    _animCtrl.stop();
    _animDirection = _PageTurnDirection.none;
    _animCommitOnFinish = false;
    _frame.value = _CurlFrameState.idle;
    if (shouldCommit) {
      if (dir == _PageTurnDirection.next) {
        widget.onCommitNextPage();
      } else if (dir == _PageTurnDirection.prev) {
        widget.onCommitPrevPage();
      }
    }
  }

  void _startAnimation({
    required _PageTurnDirection direction,
    required double fromProgress,
    required double toProgress,
    required double fromTouchY,
    required double toTouchY,
    required bool fromTop,
    required bool commitOnFinish,
    int? durationMs,
  }) {
    _animDirection = direction;
    _animFromProgress = fromProgress.clamp(0.0, 1.0);
    _animToProgress = toProgress.clamp(0.0, 1.0);
    _animFromTouchY = fromTouchY.clamp(0.08, 0.92);
    _animToTouchY = toTouchY.clamp(0.08, 0.92);
    _animFromTop = fromTop;
    _animCommitOnFinish = commitOnFinish;

    final dist = (_animToProgress - _animFromProgress).abs();
    final ms = durationMs ?? (160 + (dist * 210)).round().clamp(150, 380);
    _animCtrl.duration = Duration(milliseconds: ms);
    _animCtrl.forward(from: 0.0);
  }

  void _triggerProgrammaticTurn(
    _PageTurnDirection dir, {
    double tapRatioY = 0.72,
  }) {
    if (widget.overlayVisible) {
      widget.onDismissOverlay();
      return;
    }
    if (_animDirection != _PageTurnDirection.none) {
      _finishAnimationImmediate();
    }
    if (dir == _PageTurnDirection.next) {
      if (!widget.hasNextPage) {
        widget.onBoundaryReached('next');
        return;
      }
      final fromTop = tapRatioY < 0.35;
      _startAnimation(
        direction: _PageTurnDirection.next,
        fromProgress: 0.02,
        toProgress: 1.0,
        fromTouchY: tapRatioY,
        toTouchY: fromTop ? 0.24 : 0.78,
        fromTop: fromTop,
        commitOnFinish: true,
        durationMs: 340,
      );
    } else if (dir == _PageTurnDirection.prev) {
      if (!widget.hasPrevPage) {
        widget.onBoundaryReached('prev');
        return;
      }
      final fromTop = tapRatioY < 0.35;
      _startAnimation(
        direction: _PageTurnDirection.prev,
        fromProgress: 0.04,
        toProgress: 1.0,
        fromTouchY: tapRatioY,
        toTouchY: fromTop ? 0.22 : 0.80,
        fromTop: fromTop,
        commitOnFinish: true,
        durationMs: 340,
      );
    }
  }

  void _handlePointerDown(PointerDownEvent event) {
    if (_activePointer != null) return;
    // 若上一次自动动画尚未收尾，立即优雅结算，绝不阻塞新交互
    if (_animDirection != _PageTurnDirection.none) {
      _finishAnimationImmediate();
    }
    _activePointer = event.pointer;
    _downPos = event.localPosition;
    _lastPos = event.localPosition;
    _lastTime = event.timeStamp;
    _velocityX = 0.0;
    _isDragging = false;
    _dragDir = _PageTurnDirection.none;
    _boundaryNotifiedInGesture = false;
    final h = math.max(1.0, _viewportSize.height);
    _dragFromTop = (event.localPosition.dy / h) < 0.35;
  }

  void _handlePointerMove(PointerMoveEvent event) {
    if (event.pointer != _activePointer) return;
    final w = math.max(1.0, _viewportSize.width);
    final h = math.max(1.0, _viewportSize.height);

    final dtMs = (event.timeStamp - _lastTime).inMicroseconds / 1000.0;
    if (dtMs > 0.5) {
      final instantVx =
          (event.localPosition.dx - _lastPos.dx) / (dtMs / 1000.0);
      _velocityX = _velocityX * 0.55 + instantVx * 0.45;
    }
    _lastPos = event.localPosition;
    _lastTime = event.timeStamp;

    // 菜单处于展开状态时，不启动拖拽翻页，避免和菜单交互打架
    if (widget.overlayVisible) return;

    final dx = event.localPosition.dx - _downPos.dx;
    final dy = event.localPosition.dy - _downPos.dy;

    if (!_isDragging) {
      if (dx.abs() >= _dragStartSlop && dx.abs() >= dy.abs() * 0.82) {
        final desired = dx < 0
            ? _PageTurnDirection.next
            : _PageTurnDirection.prev;
        if (desired == _PageTurnDirection.next && !widget.hasNextPage) {
          if (!_boundaryNotifiedInGesture) {
            _boundaryNotifiedInGesture = true;
            widget.onBoundaryReached('next');
          }
          return;
        }
        if (desired == _PageTurnDirection.prev && !widget.hasPrevPage) {
          if (!_boundaryNotifiedInGesture) {
            _boundaryNotifiedInGesture = true;
            widget.onBoundaryReached('prev');
          }
          return;
        }
        _isDragging = true;
        _dragDir = desired;
      } else {
        return;
      }
    }

    // 实时跟手映射翻页进度（带自然阻尼，拖过 90% 屏宽即可完整翻过）
    final rawRatio = _dragDir == _PageTurnDirection.next
        ? (-dx / (w * 0.86))
        : (dx / (w * 0.86));
    final progress = rawRatio.clamp(0.0, 1.0);
    final normY = (event.localPosition.dy / h).clamp(0.08, 0.92);

    _frame.value = _CurlFrameState(
      direction: _dragDir,
      progress: progress,
      touchY: normY,
      fromTopCorner: _dragFromTop,
    );
  }

  void _handlePointerUp(PointerUpEvent event) {
    if (event.pointer != _activePointer) return;
    _activePointer = null;
    final w = math.max(1.0, _viewportSize.width);
    final h = math.max(1.0, _viewportSize.height);

    if (!_isDragging) {
      // 未进入拖拽态，即使用户指尖有数像素轻抖也 100% 识别为有效点击
      if (_boundaryNotifiedInGesture) return;
      if (widget.overlayVisible) {
        widget.onDismissOverlay();
        return;
      }
      final rx = (_downPos.dx / w).clamp(0.0, 1.0);
      final ry = (_downPos.dy / h).clamp(0.08, 0.92);
      if (rx < 0.28) {
        _triggerProgrammaticTurn(_PageTurnDirection.prev, tapRatioY: ry);
      } else if (rx > 0.72) {
        _triggerProgrammaticTurn(_PageTurnDirection.next, tapRatioY: ry);
      } else {
        widget.onCenterTap();
      }
      return;
    }

    // 结束手动拖拽，按拖过距离或甩手速度自然翻过或回弹
    final cur = _frame.value;
    final dir = _dragDir;
    _isDragging = false;
    _dragDir = _PageTurnDirection.none;

    final shouldCommit = dir == _PageTurnDirection.next
        ? (cur.progress >= 0.22 || _velocityX < -280)
        : (cur.progress >= 0.22 || _velocityX > 280);

    _startAnimation(
      direction: dir,
      fromProgress: cur.progress,
      toProgress: shouldCommit ? 1.0 : 0.0,
      fromTouchY: cur.touchY,
      toTouchY: _dragFromTop ? 0.22 : 0.78,
      fromTop: _dragFromTop,
      commitOnFinish: shouldCommit,
    );
  }

  void _handlePointerCancel(PointerCancelEvent event) {
    if (event.pointer != _activePointer) return;
    _activePointer = null;
    if (_isDragging) {
      final cur = _frame.value;
      final dir = _dragDir;
      _isDragging = false;
      _dragDir = _PageTurnDirection.none;
      _startAnimation(
        direction: dir,
        fromProgress: cur.progress,
        toProgress: 0.0,
        fromTouchY: cur.touchY,
        toTouchY: _dragFromTop ? 0.22 : 0.78,
        fromTop: _dragFromTop,
        commitOnFinish: false,
        durationMs: 180,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final size = Size(constraints.maxWidth, constraints.maxHeight);
        _viewportSize = size;

        Widget paper(WidgetBuilder builder) => RepaintBoundary(
          child: ColoredBox(
            color: widget.paperBg,
            child: SizedBox.expand(child: builder(context)),
          ),
        );
        final currentPage = paper(widget.currentPageBuilder);
        late final prevPage = paper(widget.prevPageBuilder);
        late final nextPage = paper(widget.nextPageBuilder);

        return Listener(
          key: const ValueKey('novel-paged-surface'),
          behavior: HitTestBehavior.opaque,
          onPointerDown: _handlePointerDown,
          onPointerMove: _handlePointerMove,
          onPointerUp: _handlePointerUp,
          onPointerCancel: _handlePointerCancel,
          child: ClipRect(
            child: ValueListenableBuilder<_CurlFrameState>(
              valueListenable: _frame,
              builder: (context, frame, _) {
                if (!frame.isActive || size.width < 10 || size.height < 10) {
                  return currentPage;
                }

                final isNext = frame.direction == _PageTurnDirection.next;
                final topPage = isNext ? currentPage : prevPage;
                final bottomPage = isNext ? nextPage : currentPage;

                if (widget.mode == NovelPageTurnMode.slide) {
                  return _buildSlideFrame(
                    size: size,
                    frame: frame,
                    topPage: topPage,
                    bottomPage: bottomPage,
                    isNext: isNext,
                  );
                }

                return _buildPhysicalCurlFrame(
                  size: size,
                  frame: frame,
                  topPage: topPage,
                  bottomPage: bottomPage,
                  isNext: isNext,
                );
              },
            ),
          ),
        );
      },
    );
  }

  /// 覆盖平移模式：顺滑跟手平推 + 纸边柔和落影。
  Widget _buildSlideFrame({
    required Size size,
    required _CurlFrameState frame,
    required Widget topPage,
    required Widget bottomPage,
    required bool isNext,
  }) {
    // 翻下一页：topPage(当前页) 从 0 滑到 -W；翻上一页：topPage(上一页) 从 -W 滑到 0
    final offsetX = isNext
        ? -size.width * frame.progress
        : -size.width * (1.0 - frame.progress);
    final edgeX = offsetX + size.width;
    final shadowAlpha = (1.0 - (isNext ? frame.progress : 1.0 - frame.progress))
        .clamp(0.0, 1.0);

    return Stack(
      fit: StackFit.expand,
      children: [
        bottomPage,
        if (edgeX > 0 && edgeX < size.width)
          Positioned(
            left: edgeX,
            top: 0,
            bottom: 0,
            width: 24,
            child: IgnorePointer(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    colors: [
                      Colors.black.withValues(
                        alpha: (widget.isDark ? 0.42 : 0.16) * shadowAlpha,
                      ),
                      Colors.transparent,
                    ],
                  ),
                ),
              ),
            ),
          ),
        Transform.translate(offset: Offset(offsetX, 0), child: topPage),
      ],
    );
  }

  /// 物理仿真翻书核心渲染管线：
  /// 1) 下层页面露出 + 折痕投影；
  /// 2) 被翻页正面精确多边形裁切 + 折痕曲率微暗；
  /// 3) 被翻页背面镜像透影（隐约见正面反字）+ 圆柱反光高光 + 纸角立体落影。
  Widget _buildPhysicalCurlFrame({
    required Size size,
    required _CurlFrameState frame,
    required Widget topPage,
    required Widget bottomPage,
    required bool isNext,
  }) {
    // 将“翻上一页”统一映射为同一张上层纸的翻折进度：
    // curlRatio = 0 表示上层纸完全盖平；curlRatio = 1 表示上层纸已完全掀到左书脊之外。
    final curlRatio = isNext
        ? frame.progress.clamp(0.0, 1.0)
        : (1.0 - frame.progress).clamp(0.0, 1.0);

    if (curlRatio <= 0.001) return topPage;
    if (curlRatio >= 0.999) return bottomPage;

    final geom = _PageCurlGeometry.compute(
      size: size,
      curlRatio: curlRatio,
      touchRatioY: frame.touchY,
      fromTopCorner: frame.fromTopCorner,
    );

    if (geom == null ||
        geom.liftedPoly.length < 3 ||
        geom.backPoly.length < 3) {
      return curlRatio > 0.5 ? bottomPage : topPage;
    }

    return Stack(
      fit: StackFit.expand,
      children: [
        // 1. 底层露出的目标页
        bottomPage,

        // 2. 折起的纸页投射在底层页面上的柔和阴影
        IgnorePointer(
          child: CustomPaint(
            painter: _UnderPageShadowPainter(geom: geom, isDark: widget.isDark),
          ),
        ),

        // 3. 上层页尚未被掀起的正面区域
        if (geom.frontPoly.length >= 3)
          ClipPath(clipper: _ConvexPolyClipper(geom.frontPoly), child: topPage),

        // 4. 折痕正面侧极轻微的纸面拱起暗角
        if (geom.frontPoly.length >= 3)
          IgnorePointer(
            child: CustomPaint(
              painter: _FrontCreaseShadingPainter(
                geom: geom,
                isDark: widget.isDark,
              ),
            ),
          ),

        // 5. 翻起纸页的真实背面：先裁切被掀起的纸角，再沿折痕镜面反射到背面，隐约透出正面反字
        Transform(
          transform: geom.reflectionMatrix,
          child: ClipPath(
            clipper: _ConvexPolyClipper(geom.liftedPoly),
            child: topPage,
          ),
        ),

        // 6. 背面纸张半透质感 + 圆柱曲面高光与折痕阴影 + 细微纸边描线
        IgnorePointer(
          child: CustomPaint(
            painter: _CurledBackSurfacePainter(
              geom: geom,
              paperBg: widget.paperBg,
              isDark: widget.isDark,
            ),
          ),
        ),
      ],
    );
  }
}

/// 严格闭合的 2D 折纸物理翻书几何模型（含左侧书脊装订刚体约束 + Sutherland-Hodgman 凸多边形裁剪）。
class _PageCurlGeometry {
  const _PageCurlGeometry({
    required this.anchorCorner,
    required this.pulledCorner,
    required this.midpoint,
    required this.normal,
    required this.frontPoly,
    required this.liftedPoly,
    required this.backPoly,
    required this.reflectionMatrix,
    required this.curlRatio,
  });

  final Offset anchorCorner;
  final Offset pulledCorner;
  final Offset midpoint;

  /// 由 `anchorCorner` 指向 `pulledCorner` 的单位法向量（指向正面/背面一侧）。
  final Offset normal;
  final List<Offset> frontPoly;
  final List<Offset> liftedPoly;
  final List<Offset> backPoly;
  final Matrix4 reflectionMatrix;
  final double curlRatio;

  static _PageCurlGeometry? compute({
    required Size size,
    required double curlRatio,
    required double touchRatioY,
    required bool fromTopCorner,
  }) {
    final w = size.width;
    final h = size.height;
    if (w <= 2 || h <= 2) return null;

    final anchor = Offset(w, fromTopCorner ? 0.0 : h);

    // 随翻页进度从右边缘 (+W) 平滑扫向左侧 (-W)，在 curlRatio = 1 时折痕到达左书脊 x = 0
    final rawPx = w * (1.0 - 2.0 * curlRatio);
    // 随手指纵坐标和翻页弧线生成柔和自然的纸角仰角（不夸张撕裂，也绝不呆板僵直）
    final arcLift = math.sin(curlRatio * math.pi) * math.min(54.0, h * 0.085);
    final rawPy = fromTopCorner
        ? ((touchRatioY * h * 0.42) + arcLift).clamp(2.0, h * 0.56)
        : (h - ((1.0 - touchRatioY) * h * 0.42) - arcLift).clamp(
            h * 0.44,
            h - 2.0,
          );

    var pulled = Offset(rawPx, rawPy);

    // 物理装订书脊刚体约束 1：拉起角到同侧书脊端点的距离 <= W
    final spineSame = Offset(0.0, anchor.dy);
    final vSame = pulled - spineSame;
    final dSame = vSame.distance;
    if (dSame > w && dSame > 1e-5) {
      pulled = spineSame + vSame * (w / dSame);
    }

    // 物理装订书脊刚体约束 2：拉起角到对侧书脊端点的距离 <= 对角线长度
    final spineOpp = Offset(0.0, fromTopCorner ? h : 0.0);
    final maxDiag = math.sqrt(w * w + h * h);
    final vOpp = pulled - spineOpp;
    final dOpp = vOpp.distance;
    if (dOpp > maxDiag && dOpp > 1e-5) {
      pulled = spineOpp + vOpp * (maxDiag / dOpp);
    }

    // 保证非退化折痕向量
    if (pulled.dx > w - 1.5) {
      pulled = Offset(w - 1.5, pulled.dy);
    }
    final delta = pulled - anchor;
    final dist = delta.distance;
    if (dist < 1.5 || !dist.isFinite) return null;

    final normal = delta / dist;
    final midpoint = Offset(
      (anchor.dx + pulled.dx) * 0.5,
      (anchor.dy + pulled.dy) * 0.5,
    );

    final pageRect = <Offset>[
      Offset.zero,
      Offset(w, 0.0),
      Offset(w, h),
      Offset(0.0, h),
    ];

    // 半平面判别：dot(X - M, n) >= 0 为正面保留区，<= 0 为被掀起的纸角区
    final frontPoly = _clipHalfPlane(
      pageRect,
      midpoint,
      normal,
      keepPositive: true,
    );
    final liftedPoly = _clipHalfPlane(
      pageRect,
      midpoint,
      normal,
      keepPositive: false,
    );
    if (liftedPoly.length < 3) return null;

    final nx = normal.dx;
    final ny = normal.dy;
    final dotMN = midpoint.dx * nx + midpoint.dy * ny;

    Offset reflect(Offset pt) {
      final proj = (pt.dx - midpoint.dx) * nx + (pt.dy - midpoint.dy) * ny;
      return Offset(pt.dx - 2.0 * proj * nx, pt.dy - 2.0 * proj * ny);
    }

    final backPoly = liftedPoly.map(reflect).toList(growable: false);

    final matrix = Matrix4.identity()
      ..setEntry(0, 0, 1.0 - 2.0 * nx * nx)
      ..setEntry(0, 1, -2.0 * nx * ny)
      ..setEntry(0, 3, 2.0 * dotMN * nx)
      ..setEntry(1, 0, -2.0 * nx * ny)
      ..setEntry(1, 1, 1.0 - 2.0 * ny * ny)
      ..setEntry(1, 3, 2.0 * dotMN * ny);

    return _PageCurlGeometry(
      anchorCorner: anchor,
      pulledCorner: pulled,
      midpoint: midpoint,
      normal: normal,
      frontPoly: frontPoly,
      liftedPoly: liftedPoly,
      backPoly: backPoly,
      reflectionMatrix: matrix,
      curlRatio: curlRatio,
    );
  }

  /// Sutherland-Hodgman 凸多边形半平面裁剪（绝对闭合，零奇异点）。
  static List<Offset> _clipHalfPlane(
    List<Offset> poly,
    Offset origin,
    Offset normal, {
    required bool keepPositive,
  }) {
    if (poly.isEmpty) return const [];
    final out = <Offset>[];
    final sign = keepPositive ? 1.0 : -1.0;

    double eval(Offset p) =>
        ((p.dx - origin.dx) * normal.dx + (p.dy - origin.dy) * normal.dy) *
        sign;

    var prev = poly.last;
    var prevVal = eval(prev);
    for (final curr in poly) {
      final currVal = eval(curr);
      final prevIn = prevVal >= -1e-6;
      final currIn = currVal >= -1e-6;

      if (currIn) {
        if (!prevIn) {
          final denom = prevVal - currVal;
          if (denom.abs() > 1e-7) {
            final t = (prevVal / denom).clamp(0.0, 1.0);
            out.add(
              Offset(
                prev.dx + (curr.dx - prev.dx) * t,
                prev.dy + (curr.dy - prev.dy) * t,
              ),
            );
          }
        }
        out.add(curr);
      } else if (prevIn) {
        final denom = prevVal - currVal;
        if (denom.abs() > 1e-7) {
          final t = (prevVal / denom).clamp(0.0, 1.0);
          out.add(
            Offset(
              prev.dx + (curr.dx - prev.dx) * t,
              prev.dy + (curr.dy - prev.dy) * t,
            ),
          );
        }
      }
      prev = curr;
      prevVal = currVal;
    }
    return out;
  }
}

Path _buildPolyPath(List<Offset> pts) {
  final path = Path();
  if (pts.isEmpty) return path;
  path.moveTo(pts.first.dx, pts.first.dy);
  for (var i = 1; i < pts.length; i++) {
    path.lineTo(pts[i].dx, pts[i].dy);
  }
  path.close();
  return path;
}

class _ConvexPolyClipper extends CustomClipper<Path> {
  const _ConvexPolyClipper(this.points);

  final List<Offset> points;

  @override
  Path getClip(Size size) => _buildPolyPath(points);

  @override
  bool shouldReclip(_ConvexPolyClipper oldClipper) => true;
}

/// 底层页面露出区紧贴折痕的柔和环境投影。
class _UnderPageShadowPainter extends CustomPainter {
  const _UnderPageShadowPainter({required this.geom, required this.isDark});

  final _PageCurlGeometry geom;
  final bool isDark;

  @override
  void paint(Canvas canvas, Size size) {
    final liftedPath = _buildPolyPath(geom.liftedPoly);
    final edgeFade = math.sin(geom.curlRatio * math.pi).clamp(0.18, 1.0);
    final shadowWidth = 34.0 + 18.0 * edgeFade;

    // 投影方向从折痕线 midpoint 沿 -normal（指向被掀开的底层露出区域）展开
    final start = geom.midpoint;
    final end = geom.midpoint - geom.normal * shadowWidth;

    // 使用绝对坐标线性梯度构造真实垂直于折痕的渐变投影
    final dirPaint = Paint()
      ..shader = _linearAlongAxis(
        start,
        end,
        [
          Colors.black.withValues(alpha: (isDark ? 0.54 : 0.24) * edgeFade),
          Colors.black.withValues(alpha: (isDark ? 0.18 : 0.07) * edgeFade),
          Colors.transparent,
        ],
        const [0.0, 0.44, 1.0],
      );
    canvas.save();
    canvas.clipPath(liftedPath);
    canvas.drawPaint(dirPaint);
    canvas.restore();
  }

  @override
  bool shouldRepaint(_UnderPageShadowPainter oldDelegate) => true;
}

/// 折痕正面侧的微妙纸面弯曲暗影。
class _FrontCreaseShadingPainter extends CustomPainter {
  const _FrontCreaseShadingPainter({required this.geom, required this.isDark});

  final _PageCurlGeometry geom;
  final bool isDark;

  @override
  void paint(Canvas canvas, Size size) {
    final frontPath = _buildPolyPath(geom.frontPoly);
    final fade = math.sin(geom.curlRatio * math.pi).clamp(0.15, 1.0);
    final start = geom.midpoint;
    final end = geom.midpoint + geom.normal * 16.0;

    final paint = Paint()
      ..shader = _linearAlongAxis(
        start,
        end,
        [
          Colors.black.withValues(alpha: (isDark ? 0.22 : 0.065) * fade),
          Colors.transparent,
        ],
        const [0.0, 1.0],
      );
    canvas.save();
    canvas.clipPath(frontPath);
    canvas.drawPaint(paint);
    canvas.restore();
  }

  @override
  bool shouldRepaint(_FrontCreaseShadingPainter oldDelegate) => true;
}

/// 翻起纸页背面质感：半透纸色背衬（透出微弱反字）+ 真实柱面弯曲高光 + 纸边细线。
class _CurledBackSurfacePainter extends CustomPainter {
  const _CurledBackSurfacePainter({
    required this.geom,
    required this.paperBg,
    required this.isDark,
  });

  final _PageCurlGeometry geom;
  final Color paperBg;
  final bool isDark;

  @override
  void paint(Canvas canvas, Size size) {
    final backPath = _buildPolyPath(geom.backPoly);

    // 计算背面多边形沿 normal 方向的最大延伸宽度，让柱面光影随卷起宽度自然缩放
    var maxSpan = 28.0;
    for (final pt in geom.backPoly) {
      final d =
          (pt.dx - geom.midpoint.dx) * geom.normal.dx +
          (pt.dy - geom.midpoint.dy) * geom.normal.dy;
      if (d > maxSpan) maxSpan = d;
    }

    final start = geom.midpoint;
    final end = geom.midpoint + geom.normal * maxSpan;

    // 纸背基础半透层：略微偏沉一点的纸色，让底层镜像文字隐约透出
    final backTone = Color.lerp(
      paperBg,
      isDark ? Colors.black : const Color(0xFFD6CEBE),
      isDark ? 0.16 : 0.10,
    )!;

    canvas.save();
    canvas.clipPath(backPath);

    // 1. 纸张半透背衬（留 14%~16% 透光率可见背面反字）
    canvas.drawPaint(
      Paint()..color = backTone.withValues(alpha: isDark ? 0.87 : 0.85),
    );

    // 2. 圆柱曲面弯曲高光 + 折缝暗影
    final specularHighlight = isDark
        ? Colors.white.withValues(alpha: 0.11)
        : Colors.white.withValues(alpha: 0.62);
    final creaseShade = isDark
        ? Colors.black.withValues(alpha: 0.42)
        : const Color(0xFF4A4236).withValues(alpha: 0.18);
    final farEdgeShade = isDark
        ? Colors.black.withValues(alpha: 0.24)
        : const Color(0xFF4A4236).withValues(alpha: 0.08);

    canvas.drawPaint(
      Paint()
        ..shader = _linearAlongAxis(
          start,
          end,
          [creaseShade, specularHighlight, Colors.transparent, farEdgeShade],
          const [0.0, 0.18, 0.56, 1.0],
        ),
    );

    canvas.restore();

    // 3. 精细纸张裁切边缘描线
    canvas.drawPath(
      backPath,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 0.75
        ..color = isDark
            ? Colors.white.withValues(alpha: 0.09)
            : const Color(0xFF5A5144).withValues(alpha: 0.18),
    );
  }

  @override
  bool shouldRepaint(_CurledBackSurfacePainter oldDelegate) => true;
}

/// 直接以绝对画布两点构造精确线性渐变（避免 `Rect.fromPoints` 丢失角度方向）。
ui.Shader _linearAlongAxis(
  Offset from,
  Offset to,
  List<Color> colors,
  List<double> stops,
) {
  return ui.Gradient.linear(from, to, colors, stops);
}
