import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/physics.dart';

import '../theme/pureread_theme.dart';
import 'liquid_glass.dart';

/// High-refresh-rate (120Hz–185Hz) jelly-spring tactile surface inspired by
/// Apple Liquid Glass & `liquid_glass_widgets`:
/// - Underdamped spring squash-and-stretch on press/release
/// - Zero idle tickers: stops cleanly at rest
class SpringTactileSurface extends StatefulWidget {
  const SpringTactileSurface({
    super.key,
    required this.child,
    this.onTap,
    this.onLongPress,
    this.borderRadius = const BorderRadius.all(Radius.circular(16)),
    this.pressedScale = 0.962,
    this.jellySquash = true,
    this.enabled = true,
  });

  final Widget child;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;
  final BorderRadius borderRadius;
  final double pressedScale;
  final bool jellySquash;
  final bool enabled;

  @override
  State<SpringTactileSurface> createState() => _SpringTactileSurfaceState();
}

class _SpringTactileSurfaceState extends State<SpringTactileSurface>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl;
  static const _pressSpring = SpringDescription(
    mass: 1.0,
    stiffness: 560,
    damping: 30,
  );
  static const _releaseSpring = SpringDescription(
    mass: 1.0,
    stiffness: 430,
    damping: 22,
  );

  @override
  void initState() {
    super.initState();
    _ctrl = AnimationController.unbounded(vsync: this, value: 1.0);
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  void _animateTo(double target, {required bool pressing}) {
    if (!mounted) return;
    _ctrl.animateWith(
      SpringSimulation(
        pressing ? _pressSpring : _releaseSpring,
        _ctrl.value,
        target,
        pressing ? -0.4 : 0.8,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final interactive =
        widget.enabled && (widget.onTap != null || widget.onLongPress != null);
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTapDown: interactive
          ? (_) => _animateTo(widget.pressedScale, pressing: true)
          : null,
      onTapUp: interactive ? (_) => _animateTo(1.0, pressing: false) : null,
      onTapCancel: interactive ? () => _animateTo(1.0, pressing: false) : null,
      onTap: interactive ? widget.onTap : null,
      onLongPress: interactive ? widget.onLongPress : null,
      child: AnimatedBuilder(
        animation: _ctrl,
        child: widget.child,
        builder: (context, child) {
          final v = _ctrl.value.clamp(0.90, 1.06);
          if (!widget.jellySquash) {
            return Transform.scale(scale: v, child: child);
          }
          // Subtle volume-preserving fluid droplet deformation.
          final delta = 1.0 - v;
          final sx = (1.0 - delta * 0.82).clamp(0.92, 1.05);
          final sy = (1.0 - delta * 1.18).clamp(0.90, 1.06);
          return Transform(
            alignment: Alignment.center,
            transform: Matrix4.diagonal3Values(sx, sy, 1.0),
            child: child,
          );
        },
      ),
    );
  }
}

/// Instant one-shot specular refraction ripple on pointer down; strictly zero idle frames.
class DistortionWaveBurst extends StatefulWidget {
  const DistortionWaveBurst({
    super.key,
    required this.child,
    this.borderRadius = const BorderRadius.all(Radius.circular(14)),
    this.color,
  });

  final Widget child;
  final BorderRadius borderRadius;
  final Color? color;

  @override
  State<DistortionWaveBurst> createState() => _DistortionWaveBurstState();
}

class _DistortionWaveBurstState extends State<DistortionWaveBurst>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl;
  Offset _origin = const Offset(0.5, 0.5);

  @override
  void initState() {
    super.initState();
    _ctrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 420),
    );
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  void _trigger(PointerDownEvent event) {
    final box = context.findRenderObject() as RenderBox?;
    if (box != null && box.size.width > 0 && box.size.height > 0) {
      final local = box.globalToLocal(event.position);
      _origin = Offset(
        (local.dx / box.size.width).clamp(0.0, 1.0),
        (local.dy / box.size.height).clamp(0.0, 1.0),
      );
    }
    _ctrl.forward(from: 0.0);
  }

  @override
  Widget build(BuildContext context) {
    final palette = PureReadPalette.of(context);
    final waveColor = widget.color ?? palette.glassRimCool.withValues(alpha: 0.36);
    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: _trigger,
      child: ClipRRect(
        borderRadius: widget.borderRadius,
        child: Stack(
          fit: StackFit.passthrough,
          children: [
            widget.child,
            Positioned.fill(
              child: IgnorePointer(
                child: AnimatedBuilder(
                  animation: _ctrl,
                  builder: (context, _) {
                    if (!_ctrl.isAnimating && _ctrl.value == 0.0) {
                      return const SizedBox.shrink();
                    }
                    return CustomPaint(
                      painter: _DistortionWavePainter(
                        progress: Curves.easeOutQuart.transform(_ctrl.value),
                        origin: _origin,
                        color: waveColor,
                      ),
                    );
                  },
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _DistortionWavePainter extends CustomPainter {
  const _DistortionWavePainter({
    required this.progress,
    required this.origin,
    required this.color,
  });

  final double progress;
  final Offset origin;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    if (progress <= 0 || progress >= 1) return;
    final center = Offset(origin.dx * size.width, origin.dy * size.height);
    final maxR = math.sqrt(size.width * size.width + size.height * size.height);
    final radius = maxR * progress;
    final opacity = (1.0 - progress) * (1.0 - progress) * color.a;

    // Soft caustic halo + crisp specular ring
    canvas.drawCircle(
      center,
      radius,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 6.0 * (1.0 - progress) + 1.0
        ..color = color.withValues(alpha: (opacity * 0.45).clamp(0.0, 1.0)),
    );
    canvas.drawCircle(
      center,
      radius * 0.92,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.4
        ..color = Colors.white.withValues(alpha: (opacity * 1.1).clamp(0.0, 0.7)),
    );
  }

  @override
  bool shouldRepaint(_DistortionWavePainter old) =>
      old.progress != progress || old.origin != origin || old.color != color;
}

/// Fluid 5-bar harmonic acoustic waveform inspired by `GriffinJohnston/ldrs`
/// waveform & Siri fluid ribbons for voice recording.
class LdrsWaveform extends StatefulWidget {
  const LdrsWaveform({
    super.key,
    this.size = 18,
    this.color,
    this.active = true,
  });

  final double size;
  final Color? color;
  final bool active;

  @override
  State<LdrsWaveform> createState() => _LdrsWaveformState();
}

class _LdrsWaveformState extends State<LdrsWaveform>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl;

  @override
  void initState() {
    super.initState();
    _ctrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1050),
    );
    if (widget.active) _ctrl.repeat();
  }

  @override
  void didUpdateWidget(LdrsWaveform oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.active && !_ctrl.isAnimating) {
      _ctrl.repeat();
    } else if (!widget.active && _ctrl.isAnimating) {
      _ctrl.stop();
    }
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.color ?? PureReadPalette.of(context).ink;
    return SizedBox(
      width: widget.size * 1.35,
      height: widget.size,
      child: AnimatedBuilder(
        animation: _ctrl,
        builder: (context, _) => CustomPaint(
          painter: _LdrsWaveformPainter(
            phase: _ctrl.value * math.pi * 2,
            color: c,
            active: widget.active,
          ),
        ),
      ),
    );
  }
}

class _LdrsWaveformPainter extends CustomPainter {
  const _LdrsWaveformPainter({
    required this.phase,
    required this.color,
    required this.active,
  });

  final double phase;
  final Color color;
  final bool active;

  @override
  void paint(Canvas canvas, Size size) {
    const bars = 5;
    final barW = size.width / (bars * 2 - 1);
    for (var i = 0; i < bars; i++) {
      final harmonic = active
          ? 0.24 +
                0.50 * (0.5 + 0.5 * math.sin(phase + i * 0.85)) +
                0.26 * (0.5 + 0.5 * math.sin(phase * 2.0 - i * 1.15))
          : 0.34;
      final h = (size.height * harmonic).clamp(barW, size.height);
      final x = i * barW * 2;
      final y = (size.height - h) / 2;
      final rrect = RRect.fromRectAndRadius(
        Rect.fromLTWH(x, y, barW, h),
        Radius.circular(barW / 2),
      );
      canvas.drawRRect(
        rrect,
        Paint()
          ..shader = LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [
              color,
              color.withValues(alpha: 0.65),
            ],
          ).createShader(rrect.outerRect),
      );
    }
  }

  @override
  bool shouldRepaint(_LdrsWaveformPainter old) =>
      old.phase != phase || old.color != color || old.active != active;
}

/// Open-source inspired Metaball Gooey Liquid Loader
/// (inspired by `GriffinJohnston/ldrs` Jelly & `Milad-Akarie/gooey`).
/// Two crystalline droplets oscillate, stretch an optical liquid bridge as they
/// meet, merge smoothly, and rebound elastically at 120Hz.
class LiquidGooeyLoader extends StatefulWidget {
  const LiquidGooeyLoader({
    super.key,
    this.size = 20,
    this.color,
  });

  final double size;
  final Color? color;

  @override
  State<LiquidGooeyLoader> createState() => _LiquidGooeyLoaderState();
}

class _LiquidGooeyLoaderState extends State<LiquidGooeyLoader>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl;

  @override
  void initState() {
    super.initState();
    _ctrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1350),
    )..repeat();
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.color ?? PureReadPalette.of(context).ink;
    return SizedBox(
      width: widget.size * 1.65,
      height: widget.size,
      child: AnimatedBuilder(
        animation: _ctrl,
        builder: (context, _) => CustomPaint(
          painter: _LiquidGooeyPainter(t: _ctrl.value, color: c),
        ),
      ),
    );
  }
}

class _LiquidGooeyPainter extends CustomPainter {
  const _LiquidGooeyPainter({required this.t, required this.color});

  final double t;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final cy = size.height * 0.5;
    final cx = size.width * 0.5;
    final angle = t * math.pi * 2;

    // Smooth elastic swing with slight phase lag between droplets
    final sep = math.sin(angle) * size.width * 0.28;
    final bob = math.cos(angle * 2) * size.height * 0.06;
    final p1 = Offset(cx - sep, cy + bob);
    final p2 = Offset(cx + sep, cy - bob);

    final baseR = size.height * 0.25;
    final dist = (p2 - p1).distance;
    final mergeFactor = (1.0 - (dist / (baseR * 3.4))).clamp(0.0, 1.0);

    // Droplets slightly swell when merged
    final r1 = baseR * (1.0 + mergeFactor * 0.22);
    final r2 = baseR * (0.86 + mergeFactor * 0.20);

    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.fill
      ..isAntiAlias = true;

    // Draw smooth metaball liquid bridge when droplets approach
    if (dist > 0.5 && dist < (r1 + r2) * 1.95) {
      final dir = (p2 - p1) / dist;
      final perp = Offset(-dir.dy, dir.dx);
      final bridgeAlpha = (1.0 - dist / ((r1 + r2) * 1.95)).clamp(0.0, 1.0);
      final neck = baseR * (0.28 + 0.62 * bridgeAlpha * bridgeAlpha);

      final a1 = p1 + perp * (r1 * 0.84);
      final a2 = p1 - perp * (r1 * 0.84);
      final b1 = p2 + perp * (r2 * 0.84);
      final b2 = p2 - perp * (r2 * 0.84);
      final mid = (p1 + p2) * 0.5;

      final path = Path()
        ..moveTo(a1.dx, a1.dy)
        ..quadraticBezierTo(
          mid.dx + perp.dx * neck,
          mid.dy + perp.dy * neck,
          b1.dx,
          b1.dy,
        )
        ..lineTo(b2.dx, b2.dy)
        ..quadraticBezierTo(
          mid.dx - perp.dx * neck,
          mid.dy - perp.dy * neck,
          a2.dx,
          a2.dy,
        )
        ..close();
      canvas.drawPath(path, paint);
    }

    canvas.drawCircle(p1, r1, paint);
    canvas.drawCircle(p2, r2, paint..color = color.withValues(alpha: 0.88));

    // Tiny crystal specular highlight glint on each droplet
    final glint = Paint()..color = Colors.white.withValues(alpha: 0.48);
    canvas.drawCircle(p1 + Offset(-r1 * 0.28, -r1 * 0.28), r1 * 0.24, glint);
    canvas.drawCircle(p2 + Offset(-r2 * 0.28, -r2 * 0.28), r2 * 0.22, glint);
  }

  @override
  bool shouldRepaint(_LiquidGooeyPainter old) =>
      old.t != t || old.color != color;
}

/// Open-source inspired Quantum / Trefoil fluid orbital loader
/// (inspired by `GriffinJohnston/ldrs` Quantum & Ring2).
/// Ideal for PDF indexing, library sync, and compact button loading states.
class LdrsOrbit extends StatefulWidget {
  const LdrsOrbit({super.key, this.size = 18, this.color});

  final double size;
  final Color? color;

  @override
  State<LdrsOrbit> createState() => _LdrsOrbitState();
}

class _LdrsOrbitState extends State<LdrsOrbit>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl;

  @override
  void initState() {
    super.initState();
    _ctrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1200),
    )..repeat();
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.color ?? PureReadPalette.of(context).ink;
    return SizedBox(
      width: widget.size,
      height: widget.size,
      child: AnimatedBuilder(
        animation: _ctrl,
        builder: (context, _) => CustomPaint(
          painter: _QuantumFluidOrbitPainter(progress: _ctrl.value, color: c),
        ),
      ),
    );
  }
}

class _QuantumFluidOrbitPainter extends CustomPainter {
  const _QuantumFluidOrbitPainter({
    required this.progress,
    required this.color,
  });

  final double progress;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height / 2);
    final radius = size.shortestSide * 0.38;
    final strokeW = (size.shortestSide * 0.115).clamp(1.6, 3.2);
    final rect = Rect.fromCircle(center: center, radius: radius);

    // Subtle glass track ring
    canvas.drawCircle(
      center,
      radius,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = strokeW * 0.75
        ..color = color.withValues(alpha: 0.14),
    );

    // Sweeping variable-length fluid arc with smooth harmonic acceleration
    final baseAngle = progress * math.pi * 2;
    final sweep =
        math.pi * (0.55 + 0.55 * (0.5 - 0.5 * math.cos(baseAngle * 2)));
    final startAngle = baseAngle - math.pi / 2 + math.sin(baseAngle) * 0.35;

    final arcPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeW
      ..strokeCap = StrokeCap.round
      ..shader = SweepGradient(
        startAngle: 0,
        endAngle: math.pi * 2,
        transform: GradientRotation(startAngle),
        colors: [
          color.withValues(alpha: 0.08),
          color.withValues(alpha: 0.72),
          color,
        ],
        stops: const [0.0, 0.45, 1.0],
      ).createShader(rect);
    canvas.drawArc(rect, startAngle, sweep, false, arcPaint);

    // Leading luminous droplet on the arc tip
    final tipAngle = startAngle + sweep;
    final tip = Offset(
      center.dx + math.cos(tipAngle) * radius,
      center.dy + math.sin(tipAngle) * radius,
    );
    canvas.drawCircle(tip, strokeW * 0.72, Paint()..color = color);
    canvas.drawCircle(
      tip,
      strokeW * 1.4,
      Paint()..color = color.withValues(alpha: 0.22),
    );
  }

  @override
  bool shouldRepaint(_QuantumFluidOrbitPainter old) =>
      old.progress != progress || old.color != color;
}

/// Crystalline fluid shimmer bar for streaming AI answer anticipation.
class LiquidShimmerLines extends StatefulWidget {
  const LiquidShimmerLines({super.key, this.lines = 3});

  final int lines;

  @override
  State<LiquidShimmerLines> createState() => _LiquidShimmerLinesState();
}

class _LiquidShimmerLinesState extends State<LiquidShimmerLines>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl;

  @override
  void initState() {
    super.initState();
    _ctrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1450),
    )..repeat();
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final p = PureReadPalette.of(context);
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final base = isDark
        ? Colors.white.withValues(alpha: 0.06)
        : p.ink.withValues(alpha: 0.06);
    final glint = isDark
        ? p.glassRimCool.withValues(alpha: 0.20)
        : Colors.white.withValues(alpha: 0.85);
    const widths = [1.0, 0.86, 0.62, 0.78];

    return AnimatedBuilder(
      animation: _ctrl,
      builder: (context, _) {
        final sweep = _ctrl.value * 2.4 - 0.7;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            for (var i = 0; i < widget.lines; i++) ...[
              if (i > 0) const SizedBox(height: 8),
              FractionallySizedBox(
                widthFactor: widths[i % widths.length],
                child: Container(
                  height: 10,
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(999),
                    gradient: LinearGradient(
                      begin: Alignment(sweep - 0.55 - i * 0.14, 0),
                      end: Alignment(sweep + 0.55 - i * 0.14, 0),
                      colors: [base, glint, base],
                      stops: const [0.0, 0.5, 1.0],
                    ),
                  ),
                ),
              ),
            ],
          ],
        );
      },
    );
  }
}

/// Liquid Glass segmented pill with true spring-physics sliding optical lens
/// (zero idle tickers; smooth 120Hz underdamped spring slide + velocity stretch).
class SpringSegmentedPill<T> extends StatefulWidget {
  const SpringSegmentedPill({
    super.key,
    required this.items,
    required this.selected,
    required this.onSelected,
    this.height = 40,
  });

  final List<({T value, String label, Key? key})> items;
  final T selected;
  final ValueChanged<T> onSelected;
  final double height;

  @override
  State<SpringSegmentedPill<T>> createState() => _SpringSegmentedPillState<T>();
}

class _SpringSegmentedPillState<T> extends State<SpringSegmentedPill<T>>
    with SingleTickerProviderStateMixin {
  late final AnimationController _posCtrl;
  static const _spring = SpringDescription(
    mass: 1.0,
    stiffness: 420,
    damping: 28,
  );

  int _selectedIndex() {
    for (var i = 0; i < widget.items.length; i++) {
      if (widget.items[i].value == widget.selected) return i;
    }
    return 0;
  }

  @override
  void initState() {
    super.initState();
    _posCtrl = AnimationController.unbounded(
      vsync: this,
      value: _selectedIndex().toDouble(),
    );
  }

  @override
  void didUpdateWidget(SpringSegmentedPill<T> oldWidget) {
    super.didUpdateWidget(oldWidget);
    final nextIdx = _selectedIndex().toDouble();
    if ((nextIdx - _posCtrl.value).abs() > 0.001) {
      _posCtrl.animateWith(
        SpringSimulation(_spring, _posCtrl.value, nextIdx, _posCtrl.velocity),
      );
    }
  }

  @override
  void dispose() {
    _posCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final p = PureReadPalette.of(context);
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final count = widget.items.length;
    if (count == 0) return const SizedBox.shrink();

    return LiquidGlassSurface(
      height: widget.height,
      tier: LiquidGlassTier.subtle,
      enableShaderRefraction: false,
      borderRadius: BorderRadius.circular(14),
      padding: const EdgeInsets.all(3.5),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final hasFixedW = constraints.hasBoundedWidth && constraints.maxWidth.isFinite;
          final slotWidth = hasFixedW ? constraints.maxWidth / count : 84.0;
          final totalWidth = slotWidth * count;

          return SizedBox(
            width: totalWidth,
            child: Stack(
              children: [
                AnimatedBuilder(
                  animation: _posCtrl,
                  builder: (context, _) {
                    final clamped = _posCtrl.value.clamp(0.0, (count - 1).toDouble());
                    final vel = (_posCtrl.velocity.abs() * 0.012).clamp(0.0, 0.12);
                    final lensW = slotWidth * (1.0 + vel);
                    final left = (clamped * slotWidth - (lensW - slotWidth) * 0.5)
                        .clamp(0.0, totalWidth - lensW);
                    return Positioned(
                      left: left,
                      top: 0,
                      bottom: 0,
                      width: lensW,
                      child: Container(
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(10.5),
                          gradient: LinearGradient(
                            begin: Alignment.topLeft,
                            end: Alignment.bottomRight,
                            colors: isDark
                                ? [
                                    Colors.white.withValues(alpha: 0.22),
                                    Colors.white.withValues(alpha: 0.11),
                                  ]
                                : [
                                    Colors.white.withValues(alpha: 0.96),
                                    const Color(0xFFF3F7FD),
                                  ],
                          ),
                          border: Border.all(
                            color: isDark
                                ? Colors.white.withValues(alpha: 0.28)
                                : Colors.white.withValues(alpha: 0.95),
                            width: 1,
                          ),
                          boxShadow: [
                            BoxShadow(
                              color: p.glassShadow.withValues(
                                alpha: isDark ? 0.30 : 0.08,
                              ),
                              blurRadius: 10,
                              offset: const Offset(0, 3),
                            ),
                          ],
                        ),
                      ),
                    );
                  },
                ),
                Row(
                  children: [
                    for (final item in widget.items)
                      SizedBox(
                        width: slotWidth,
                        child: GestureDetector(
                          key: item.key,
                          behavior: HitTestBehavior.opaque,
                          onTap: () => widget.onSelected(item.value),
                          child: Center(
                            child: AnimatedDefaultTextStyle(
                              duration: const Duration(milliseconds: 180),
                              style: TextStyle(
                                fontSize: 13,
                                fontWeight: item.value == widget.selected
                                    ? FontWeight.w600
                                    : FontWeight.w500,
                                color: item.value == widget.selected
                                    ? p.ink
                                    : p.inkMuted,
                              ),
                              child: Text(item.label, maxLines: 1),
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ],
            ),
          );
        },
      ),
    );
  }
}

/// Elastic spring-feel route transition (replaces harsh default page cuts).
class LiquidPageRoute<T> extends PageRouteBuilder<T> {
  LiquidPageRoute({required WidgetBuilder builder})
      : super(
          transitionDuration: const Duration(milliseconds: 380),
          reverseTransitionDuration: const Duration(milliseconds: 300),
          pageBuilder: (context, animation, secondaryAnimation) =>
              builder(context),
          transitionsBuilder: (context, animation, secondaryAnimation, child) {
            final slide = Tween<Offset>(
              begin: const Offset(0.055, 0.0),
              end: Offset.zero,
            ).animate(
              CurvedAnimation(parent: animation, curve: Curves.easeOutQuint),
            );
            final scale = Tween<double>(begin: 0.968, end: 1.0).animate(
              CurvedAnimation(parent: animation, curve: Curves.easeOutCubic),
            );
            final fade = CurvedAnimation(
              parent: animation,
              curve: const Interval(0.0, 0.72, curve: Curves.easeOut),
            );
            return FadeTransition(
              opacity: fade,
              child: SlideTransition(
                position: slide,
                child: ScaleTransition(scale: scale, child: child),
              ),
            );
          },
        );
}

/// Fluid scale + subtle vertical parallax switcher for top-level pages (`检索` <-> `文库`).
class LiquidViewSwitcher extends StatelessWidget {
  const LiquidViewSwitcher({
    super.key,
    required this.child,
  });

  final Widget child;

  @override
  Widget build(BuildContext context) {
    return AnimatedSwitcher(
      duration: const Duration(milliseconds: 340),
      reverseDuration: const Duration(milliseconds: 220),
      switchInCurve: Curves.easeOutQuint,
      switchOutCurve: Curves.easeInCubic,
      transitionBuilder: (child, animation) {
        final scale = Tween<double>(begin: 0.972, end: 1.0).animate(animation);
        final slide = Tween<Offset>(
          begin: const Offset(0, 0.018),
          end: Offset.zero,
        ).animate(animation);
        return FadeTransition(
          opacity: animation,
          child: SlideTransition(
            position: slide,
            child: ScaleTransition(scale: scale, child: child),
          ),
        );
      },
      child: child,
    );
  }
}
