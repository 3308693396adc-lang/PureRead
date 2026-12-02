import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../theme/pureread_theme.dart';

/// 通用桌面端可拖拽分栏组件：
/// - 基于 [LayoutBuilder] 精确计算左右实际像素宽度，严格守住 [minLeftWidth] / [minRightWidth]
///   与 [minRatio]..[maxRatio]，在任何窗口尺寸下均不发生 RenderFlex 溢出；
/// - 视觉上保持极简克制（1px [PureReadPalette.border] 细线 + 居中 3x28px 圆角小抓手胶囊），
///   实际热区 12px，悬停/拖拽高亮为 [PureReadPalette.inkSecondary]；
/// - 支持流畅跟手水平拖拽与双击分界线平滑复位至 [defaultRatio]。
class ResizableSplitPane extends StatefulWidget {
  const ResizableSplitPane({
    super.key,
    required this.left,
    required this.right,
    required this.initialRatio,
    required this.defaultRatio,
    this.minLeftWidth = 300,
    this.minRightWidth = 280,
    this.minRatio = 0.25,
    this.maxRatio = 0.78,
    this.onRatioChanged,
    this.onRatioChangeEnd,
    this.dividerKey,
  });

  static const double dividerHitWidth = 12.0;

  final Widget left;
  final Widget right;
  final double initialRatio;
  final double defaultRatio;
  final double minLeftWidth;
  final double minRightWidth;
  final double minRatio;
  final double maxRatio;
  final ValueChanged<double>? onRatioChanged;
  final ValueChanged<double>? onRatioChangeEnd;
  final Key? dividerKey;

  @override
  State<ResizableSplitPane> createState() => _ResizableSplitPaneState();
}

class _ResizableSplitPaneState extends State<ResizableSplitPane>
    with SingleTickerProviderStateMixin {
  late double _ratio;
  bool _hovered = false;
  bool _dragging = false;

  double? _dragStartGlobalX;
  double? _dragStartLeftWidth;
  double _lastContentWidth = 0;

  late final AnimationController _resetController;
  Animation<double>? _resetAnimation;
  double? _pendingResetTarget;

  double get _safeMinRatio => widget.minRatio.clamp(0.05, 0.95);
  double get _safeMaxRatio => widget.maxRatio.clamp(_safeMinRatio, 0.95);

  double _clampBaseRatio(double value) {
    if (!value.isFinite) return widget.defaultRatio.clamp(_safeMinRatio, _safeMaxRatio);
    return value.clamp(_safeMinRatio, _safeMaxRatio);
  }

  @override
  void initState() {
    super.initState();
    _ratio = _clampBaseRatio(widget.initialRatio);
    _resetController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 220),
    )..addListener(_onResetTick)
     ..addStatusListener(_onResetStatus);
  }

  @override
  void didUpdateWidget(covariant ResizableSplitPane oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!_dragging &&
        !_resetController.isAnimating &&
        (oldWidget.initialRatio - widget.initialRatio).abs() > 1e-6) {
      _ratio = _clampBaseRatio(widget.initialRatio);
    }
  }

  @override
  void dispose() {
    _resetController.removeListener(_onResetTick);
    _resetController.removeStatusListener(_onResetStatus);
    _resetController.dispose();
    super.dispose();
  }

  void _onResetTick() {
    final anim = _resetAnimation;
    if (anim == null) return;
    final next = _clampBaseRatio(anim.value);
    if ((next - _ratio).abs() > 1e-6) {
      setState(() => _ratio = next);
      widget.onRatioChanged?.call(next);
    }
  }

  void _onResetStatus(AnimationStatus status) {
    if (status == AnimationStatus.completed && _pendingResetTarget != null) {
      final target = _pendingResetTarget!;
      _pendingResetTarget = null;
      if ((_ratio - target).abs() > 1e-6) {
        setState(() => _ratio = target);
        widget.onRatioChanged?.call(target);
      }
      widget.onRatioChangeEnd?.call(target);
    }
  }

  /// 计算当前内容总宽下的合法左栏像素宽度区间，保证左右都不低于各自最小宽度，
  /// 极端窄屏时按最小宽度比例安全缩放，绝不发生 RenderFlex 溢出。
  ({double minLeft, double maxLeft, double leftWidth}) _computeLayout(
    double contentWidth,
  ) {
    if (contentWidth <= 0) {
      return (minLeft: 0, maxLeft: 0, leftWidth: 0);
    }

    final minLeftReq = math.max(0.0, widget.minLeftWidth);
    final minRightReq = math.max(0.0, widget.minRightWidth);

    if (contentWidth < minLeftReq + minRightReq) {
      final sum = minLeftReq + minRightReq;
      final proportional = sum > 0
          ? contentWidth * (minLeftReq / sum)
          : contentWidth * 0.5;
      final clamped = proportional.clamp(0.0, contentWidth);
      return (minLeft: clamped, maxLeft: clamped, leftWidth: clamped);
    }

    final minLeftFromPx = minLeftReq;
    final maxLeftFromPx = contentWidth - minRightReq;
    final minLeftFromRatio = contentWidth * _safeMinRatio;
    final maxLeftFromRatio = contentWidth * _safeMaxRatio;

    var effectiveMin = math.max(minLeftFromPx, minLeftFromRatio);
    var effectiveMax = math.min(maxLeftFromPx, maxLeftFromRatio);
    if (effectiveMin > effectiveMax) {
      effectiveMin = minLeftFromPx;
      effectiveMax = maxLeftFromPx;
    }

    final leftWidth = (contentWidth * _ratio).clamp(effectiveMin, effectiveMax);
    return (minLeft: effectiveMin, maxLeft: effectiveMax, leftWidth: leftWidth);
  }

  void _handleDragStart(DragStartDetails details, double currentLeftWidth) {
    if (_resetController.isAnimating) {
      _resetController.stop();
      _pendingResetTarget = null;
    }
    setState(() {
      _dragging = true;
      _dragStartGlobalX = details.globalPosition.dx;
      _dragStartLeftWidth = currentLeftWidth;
    });
  }

  void _handleDragUpdate(DragUpdateDetails details, double contentWidth) {
    if (!_dragging || contentWidth <= 0) return;
    final startX = _dragStartGlobalX;
    final startLeft = _dragStartLeftWidth;
    if (startX == null || startLeft == null) return;

    final bounds = _computeLayout(contentWidth);
    final dx = details.globalPosition.dx - startX;
    final targetLeft = (startLeft + dx).clamp(bounds.minLeft, bounds.maxLeft);
    final nextRatio = _clampBaseRatio(targetLeft / contentWidth);

    if ((nextRatio - _ratio).abs() > 1e-5) {
      setState(() => _ratio = nextRatio);
      widget.onRatioChanged?.call(nextRatio);
    }
  }

  void _handleDragEnd() {
    if (!_dragging) return;
    final finalRatio = _ratio;
    setState(() {
      _dragging = false;
      _dragStartGlobalX = null;
      _dragStartLeftWidth = null;
    });
    widget.onRatioChangeEnd?.call(finalRatio);
  }

  void _handleDoubleTap() {
    if (_dragging) return;
    final baseTarget = _clampBaseRatio(widget.defaultRatio);
    var target = baseTarget;
    if (_lastContentWidth > 0) {
      final bounds = _computeLayout(_lastContentWidth);
      final targetPx = (_lastContentWidth * baseTarget).clamp(
        bounds.minLeft,
        bounds.maxLeft,
      );
      target = _clampBaseRatio(targetPx / _lastContentWidth);
    }

    if ((target - _ratio).abs() < 1e-4) {
      setState(() => _ratio = target);
      widget.onRatioChanged?.call(target);
      widget.onRatioChangeEnd?.call(target);
      return;
    }

    _resetController.stop();
    _pendingResetTarget = target;
    _resetAnimation = Tween<double>(begin: _ratio, end: target).animate(
      CurvedAnimation(parent: _resetController, curve: Curves.easeOutCubic),
    );
    _resetController.forward(from: 0);
  }

  @override
  Widget build(BuildContext context) {
    final p = PureReadPalette.of(context);
    final isActive = _hovered || _dragging;

    return LayoutBuilder(
      builder: (context, constraints) {
        final hasBoundedWidth =
            constraints.hasBoundedWidth && constraints.maxWidth.isFinite;
        if (!hasBoundedWidth ||
            constraints.maxWidth <= ResizableSplitPane.dividerHitWidth) {
          return Row(
            children: [
              Expanded(child: widget.left),
              Expanded(child: widget.right),
            ],
          );
        }

        final contentWidth =
            constraints.maxWidth - ResizableSplitPane.dividerHitWidth;
        _lastContentWidth = contentWidth;
        final layout = _computeLayout(contentWidth);
        final hasBoundedHeight =
            constraints.hasBoundedHeight && constraints.maxHeight.isFinite;

        final divider = MouseRegion(
          cursor: SystemMouseCursors.resizeColumn,
          onEnter: (_) {
            if (!_hovered) setState(() => _hovered = true);
          },
          onExit: (_) {
            if (_hovered) setState(() => _hovered = false);
          },
          child: GestureDetector(
            key: widget.dividerKey,
            behavior: HitTestBehavior.translucent,
            onHorizontalDragStart: (d) => _handleDragStart(d, layout.leftWidth),
            onHorizontalDragUpdate: (d) => _handleDragUpdate(d, contentWidth),
            onHorizontalDragEnd: (_) => _handleDragEnd(),
            onHorizontalDragCancel: _handleDragEnd,
            onDoubleTap: _handleDoubleTap,
            child: SizedBox(
              width: ResizableSplitPane.dividerHitWidth,
              height: hasBoundedHeight ? constraints.maxHeight : null,
              child: Stack(
                alignment: Alignment.center,
                children: [
                  Positioned(
                    top: 0,
                    bottom: 0,
                    child: AnimatedContainer(
                      duration: const Duration(milliseconds: 140),
                      width: 1,
                      color: isActive
                          ? p.inkSecondary.withValues(alpha: 0.48)
                          : p.border,
                    ),
                  ),
                  AnimatedContainer(
                    duration: const Duration(milliseconds: 140),
                    width: 3,
                    height: _dragging ? 34 : 28,
                    decoration: BoxDecoration(
                      color: isActive
                          ? p.inkSecondary
                          : p.borderStrong.withValues(alpha: 0.85),
                      borderRadius: BorderRadius.circular(999),
                    ),
                  ),
                ],
              ),
            ),
          ),
        );

        return Row(
          crossAxisAlignment: hasBoundedHeight
              ? CrossAxisAlignment.stretch
              : CrossAxisAlignment.center,
          children: [
            SizedBox(width: layout.leftWidth, child: widget.left),
            divider,
            Expanded(child: widget.right),
          ],
        );
      },
    );
  }
}
