import 'dart:io' show Platform;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';

import '../theme/pureread_theme.dart';

/// Runtime loader and cache for the GPU GLSL Liquid Glass refraction shader.
/// Safe across Android Impeller (real optical refraction + RGB dispersion) and
/// non-Impeller backends (graceful optical specular fallback without frosted fog).
abstract final class LiquidGlassShaderEngine {
  static ui.FragmentProgram? _program;
  static bool _loading = false;
  static bool _failed = false;

  static ui.FragmentProgram? get program => _program;

  static bool get _isDesktopPlatform =>
      !kIsWeb && (Platform.isWindows || Platform.isLinux || Platform.isMacOS);

  static bool get canUseBackdropShader =>
      !_isDesktopPlatform &&
      _program != null &&
      ui.ImageFilter.isShaderFilterSupported;

  static Future<void> warmUp() async {
    if (_program != null || _loading || _failed) return;
    if (_isDesktopPlatform || !ui.ImageFilter.isShaderFilterSupported) return;
    _loading = true;
    try {
      _program = await ui.FragmentProgram.fromAsset('shaders/liquid_glass.frag');
    } catch (_) {
      _failed = true;
    } finally {
      _loading = false;
    }
  }
}

/// Visual prominence levels for optical Liquid Glass surfaces.
enum LiquidGlassTier {
  /// Subtle elevated glass card (list cards, content containers).
  subtle,

  /// Standard clear crystal glass (search pod, control bars, segmented pills).
  standard,

  /// Prominent floating crystal panel (navigation drawer, modals, dialogs).
  prominent,
}

/// Authentic Optical Liquid Glass container:
/// - Crystal-clear refractive bevel (real GLSL shader on Impeller, zero murky frosted blur)
/// - Crisp 45° Fresnel specular rim highlight + cool bottom chromatic reflection
/// - Subtle top curved caustic glint + airy tinted depth shadow
class LiquidGlassSurface extends StatelessWidget {
  const LiquidGlassSurface({
    super.key,
    required this.child,
    this.borderRadius = const BorderRadius.all(Radius.circular(20)),
    this.padding,
    this.margin,
    this.tier = LiquidGlassTier.standard,
    this.highlightSpot,
    this.enableShaderRefraction = false,
    this.tintOverride,
    this.width,
    this.height,
  });

  final Widget child;
  final BorderRadius borderRadius;
  final EdgeInsetsGeometry? padding;
  final EdgeInsetsGeometry? margin;
  final LiquidGlassTier tier;

  /// Optional normalized touch/focus point (`0..1`, `0..1`) that shifts the
  /// specular caustic glare smoothly at 120Hz.
  final Offset? highlightSpot;

  /// Enables GPU refraction shader on Impeller when true.
  final bool enableShaderRefraction;
  final Color? tintOverride;
  final double? width;
  final double? height;

  @override
  Widget build(BuildContext context) {
    final p = PureReadPalette.of(context);
    final isDark = Theme.of(context).brightness == Brightness.dark;

    final (
      double fillAlpha,
      double refract,
      double aberration,
      double shadowBlur,
      double shadowOffsetY,
    ) = switch (tier) {
      LiquidGlassTier.subtle => (
        isDark ? 0.56 : 0.72,
        0.022,
        0.0028,
        14.0,
        4.0,
      ),
      LiquidGlassTier.standard => (
        isDark ? 0.44 : 0.62,
        0.036,
        0.0046,
        22.0,
        8.0,
      ),
      LiquidGlassTier.prominent => (
        isDark ? 0.36 : 0.52,
        0.052,
        0.0068,
        34.0,
        14.0,
      ),
    };

    final useShader =
        enableShaderRefraction && LiquidGlassShaderEngine.canUseBackdropShader;

    Widget content = padding != null
        ? Padding(padding: padding!, child: child)
        : child;

    Widget body;
    if (useShader) {
      body = LayoutBuilder(
        builder: (context, constraints) {
          final radius = borderRadius.topLeft.x;
          final refSide = constraints.hasBoundedWidth && constraints.hasBoundedHeight
              ? (constraints.maxWidth < constraints.maxHeight
                    ? constraints.maxWidth
                    : constraints.maxHeight)
              : 64.0;
          final normRadius = refSide > 0 ? (radius / refSide).clamp(0.05, 0.5) : 0.25;
          final shader = LiquidGlassShaderEngine.program!.fragmentShader();
          // Index 0 & 1 are reserved for u_size auto-populated by Impeller.
          shader.setFloat(2, normRadius);
          shader.setFloat(3, refract);
          shader.setFloat(4, aberration);
          shader.setFloat(5, isDark ? 1.0 : 0.0);
          shader.setFloat(6, fillAlpha);

          return ClipRRect(
            borderRadius: borderRadius,
            child: BackdropFilter(
              filter: ui.ImageFilter.shader(shader),
              child: CustomPaint(
                foregroundPainter: _LiquidSpecularRimPainter(
                  borderRadius: borderRadius,
                  palette: p,
                  isDark: isDark,
                  tier: tier,
                  highlightSpot: highlightSpot,
                ),
                child: tintOverride != null
                    ? ColoredBox(color: tintOverride!, child: content)
                    : content,
              ),
            ),
          );
        },
      );
    } else {
      // Pure optical vector glass fallback (clear crystalline specular sheen, zero murky fog).
      final baseFill = tintOverride ??
          (isDark
              ? p.glassFill.withValues(alpha: fillAlpha + 0.16)
              : p.glassFill.withValues(alpha: fillAlpha + 0.12));
      body = ClipRRect(
        borderRadius: borderRadius,
        child: CustomPaint(
          painter: _LiquidOpticalFillPainter(
            borderRadius: borderRadius,
            baseFill: baseFill,
            palette: p,
            isDark: isDark,
            tier: tier,
            highlightSpot: highlightSpot,
          ),
          foregroundPainter: _LiquidSpecularRimPainter(
            borderRadius: borderRadius,
            palette: p,
            isDark: isDark,
            tier: tier,
            highlightSpot: highlightSpot,
          ),
          child: content,
        ),
      );
    }

    return Container(
      width: width,
      height: height,
      margin: margin,
      decoration: BoxDecoration(
        borderRadius: borderRadius,
        boxShadow: [
          BoxShadow(
            color: p.glassShadow.withValues(alpha: isDark ? 0.42 : 0.11),
            blurRadius: shadowBlur,
            spreadRadius: -2,
            offset: Offset(0, shadowOffsetY),
          ),
          BoxShadow(
            color: p.glassRimCool.withValues(alpha: isDark ? 0.08 : 0.14),
            blurRadius: shadowBlur * 0.45,
            offset: const Offset(0, 1),
          ),
        ],
      ),
      child: body,
    );
  }
}

class _LiquidOpticalFillPainter extends CustomPainter {
  const _LiquidOpticalFillPainter({
    required this.borderRadius,
    required this.baseFill,
    required this.palette,
    required this.isDark,
    required this.tier,
    this.highlightSpot,
  });

  final BorderRadius borderRadius;
  final Color baseFill;
  final PureReadPalette palette;
  final bool isDark;
  final LiquidGlassTier tier;
  final Offset? highlightSpot;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    final rrect = borderRadius.toRRect(rect);

    // Base transparent crystal body gradient (top brighter skylight -> bottom cool refraction)
    final bodyGrad = LinearGradient(
      begin: Alignment.topLeft,
      end: Alignment.bottomRight,
      colors: isDark
          ? [
              Color.lerp(baseFill, const Color(0xFF28344A), 0.28)!,
              baseFill,
              Color.lerp(baseFill, const Color(0xFF0E1726), 0.34)!,
            ]
          : [
              Colors.white.withValues(
                alpha: (baseFill.a + 0.14).clamp(0.0, 0.94),
              ),
              baseFill,
              Color.lerp(baseFill, palette.ambientA, 0.22)!,
            ],
      stops: const [0.0, 0.52, 1.0],
    );
    canvas.drawRRect(rrect, Paint()..shader = bodyGrad.createShader(rect));

    // Curved top caustic reflection band (distinguishes optical glass from flat/frosted surfaces)
    final causticRect = Rect.fromLTWH(
      -size.width * 0.12,
      -size.height * 0.42,
      size.width * 1.24,
      size.height * 0.78,
    );
    final causticPaint = Paint()
      ..shader = RadialGradient(
        center: Alignment(
          ((highlightSpot?.dx ?? 0.28) - 0.5) * 1.2,
          -0.25,
        ),
        radius: 0.95,
        colors: [
          Colors.white.withValues(
            alpha: isDark
                ? (tier == LiquidGlassTier.prominent ? 0.11 : 0.07)
                : (tier == LiquidGlassTier.prominent ? 0.48 : 0.34),
          ),
          Colors.white.withValues(alpha: 0.0),
        ],
      ).createShader(causticRect);
    canvas.drawOval(causticRect, causticPaint);

    // Subtle cool prism reflection hugging bottom-right inner bevel
    final prismRect = Rect.fromLTWH(
      size.width * 0.25,
      size.height * 0.55,
      size.width * 0.85,
      size.height * 0.65,
    );
    canvas.drawOval(
      prismRect,
      Paint()
        ..shader = RadialGradient(
          colors: [
            palette.glassRimCool.withValues(alpha: isDark ? 0.12 : 0.16),
            palette.glassRimCool.withValues(alpha: 0.0),
          ],
        ).createShader(prismRect),
    );
  }

  @override
  bool shouldRepaint(_LiquidOpticalFillPainter old) =>
      old.baseFill != baseFill ||
      old.isDark != isDark ||
      old.tier != tier ||
      old.highlightSpot != highlightSpot ||
      old.borderRadius != borderRadius;
}

class _LiquidSpecularRimPainter extends CustomPainter {
  const _LiquidSpecularRimPainter({
    required this.borderRadius,
    required this.palette,
    required this.isDark,
    required this.tier,
    this.highlightSpot,
  });

  final BorderRadius borderRadius;
  final PureReadPalette palette;
  final bool isDark;
  final LiquidGlassTier tier;
  final Offset? highlightSpot;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final rect = Offset.zero & size;

    // 1. Hairline outer optical definition contour
    final outerRRect = borderRadius.toRRect(rect.deflate(0.35));
    final outerPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 0.7
      ..color = isDark
          ? Colors.white.withValues(alpha: 0.10)
          : const Color(0xFF0F172A).withValues(alpha: 0.075);
    canvas.drawRRect(outerRRect, outerPaint);

    // 2. Primary 45° Fresnel specular rim (sharp pure-white top-left, prismatic cool bottom-right)
    final innerRRect = borderRadius.toRRect(rect.deflate(1.0));
    final strokeW = tier == LiquidGlassTier.prominent ? 1.5 : 1.15;
    final rimGrad = LinearGradient(
      begin: Alignment.topLeft,
      end: Alignment.bottomRight,
      colors: isDark
          ? [
              Colors.white.withValues(alpha: 0.42),
              Colors.white.withValues(alpha: 0.09),
              palette.glassRimCool.withValues(alpha: 0.06),
              palette.glassRimCool.withValues(alpha: 0.28),
            ]
          : [
              Colors.white.withValues(alpha: 0.96),
              Colors.white.withValues(alpha: 0.34),
              palette.glassRimCool.withValues(alpha: 0.18),
              palette.glassRimCool.withValues(alpha: 0.56),
            ],
      stops: const [0.0, 0.34, 0.68, 1.0],
    );
    canvas.drawRRect(
      innerRRect,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = strokeW
        ..shader = rimGrad.createShader(rect),
    );

    // 3. Interactive touch/focus glare flare along the rim when active
    if (highlightSpot != null) {
      final center = Offset(
        highlightSpot!.dx.clamp(0.0, 1.0) * size.width,
        highlightSpot!.dy.clamp(0.0, 1.0) * size.height,
      );
      final spotRadius = size.shortestSide * 0.72;
      final spotPaint = Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = strokeW + 0.6
        ..shader = RadialGradient(
          colors: [
            Colors.white.withValues(alpha: isDark ? 0.55 : 0.92),
            Colors.white.withValues(alpha: 0.0),
          ],
        ).createShader(Rect.fromCircle(center: center, radius: spotRadius));
      canvas.drawRRect(innerRRect, spotPaint);
    }
  }

  @override
  bool shouldRepaint(_LiquidSpecularRimPainter old) =>
      old.isDark != isDark ||
      old.tier != tier ||
      old.highlightSpot != highlightSpot ||
      old.borderRadius != borderRadius;
}

/// Restrained crystalline ambient light field so transparent Liquid Glass
/// surfaces reveal genuine refraction & depth without distracting from reading.
/// Zero idle tickers — shifts only when driven by drawer/navigation parallax.
class LiquidAmbientBackdrop extends StatelessWidget {
  const LiquidAmbientBackdrop({
    super.key,
    required this.child,
    this.parallax = 0.0,
  });

  final Widget child;
  final double parallax;

  @override
  Widget build(BuildContext context) {
    final p = PureReadPalette.of(context);
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return Stack(
      fit: StackFit.expand,
      children: [
        RepaintBoundary(
          child: CustomPaint(
            painter: _AmbientLightFieldPainter(
              palette: p,
              isDark: isDark,
              parallax: parallax,
            ),
          ),
        ),
        child,
      ],
    );
  }
}

class _AmbientLightFieldPainter extends CustomPainter {
  const _AmbientLightFieldPainter({
    required this.palette,
    required this.isDark,
    required this.parallax,
  });

  final PureReadPalette palette;
  final bool isDark;
  final double parallax;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    canvas.drawRect(rect, Paint()..color = palette.canvas);

    final shiftX = parallax * size.width * 0.08;
    final shiftY = parallax * size.height * 0.04;

    void drawOrb(Offset relCenter, double relRadius, Color color, double alpha) {
      final center = Offset(
        relCenter.dx * size.width + shiftX,
        relCenter.dy * size.height + shiftY,
      );
      final r = size.longestSide * relRadius;
      final paint = Paint()
        ..shader = RadialGradient(
          colors: [
            color.withValues(alpha: alpha),
            color.withValues(alpha: alpha * 0.35),
            color.withValues(alpha: 0.0),
          ],
          stops: const [0.0, 0.45, 1.0],
        ).createShader(Rect.fromCircle(center: center, radius: r));
      canvas.drawCircle(center, r, paint);
    }

    if (isDark) {
      drawOrb(const Offset(0.14, 0.10), 0.56, palette.ambientA, 0.24);
      drawOrb(const Offset(0.92, 0.32), 0.52, palette.ambientB, 0.18);
      drawOrb(const Offset(0.24, 0.88), 0.58, palette.ambientC, 0.16);
    } else {
      drawOrb(const Offset(0.12, 0.08), 0.58, palette.ambientA, 0.56);
      drawOrb(const Offset(0.92, 0.26), 0.50, palette.ambientB, 0.42);
      drawOrb(const Offset(0.20, 0.88), 0.54, palette.ambientC, 0.44);
    }
  }

  @override
  bool shouldRepaint(_AmbientLightFieldPainter old) =>
      old.isDark != isDark ||
      old.parallax != parallax ||
      old.palette.canvas != palette.canvas;
}

/// Tactile obsidian-crystal primary pill button with specular rim & inner glint.
class LiquidPrimaryButton extends StatelessWidget {
  const LiquidPrimaryButton({
    super.key,
    required this.child,
    required this.onPressed,
    this.padding = const EdgeInsets.symmetric(horizontal: 18, vertical: 11),
    this.borderRadius = const BorderRadius.all(Radius.circular(14)),
    this.minHeight = 40,
  });

  final Widget child;
  final VoidCallback? onPressed;
  final EdgeInsetsGeometry padding;
  final BorderRadius borderRadius;
  final double minHeight;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final disabled = onPressed == null;

    return Opacity(
      opacity: disabled ? 0.55 : 1.0,
      child: Container(
        constraints: BoxConstraints(minHeight: minHeight),
        decoration: BoxDecoration(
          borderRadius: borderRadius,
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: isDark
                ? const [Color(0xFFF8FAFC), Color(0xFFDCE6F4)]
                : const [Color(0xFF1E293B), Color(0xFF0B1120)],
          ),
          border: Border.all(
            color: isDark
                ? Colors.white.withValues(alpha: 0.85)
                : Colors.white.withValues(alpha: 0.24),
            width: 1,
          ),
          boxShadow: [
            BoxShadow(
              color: (isDark ? const Color(0xFF93C5FD) : const Color(0xFF0F172A))
                  .withValues(alpha: isDark ? 0.16 : 0.22),
              blurRadius: 16,
              offset: const Offset(0, 6),
            ),
          ],
        ),
        child: Padding(
          padding: padding,
          child: DefaultTextStyle.merge(
            style: TextStyle(
              color: isDark ? const Color(0xFF0B1120) : Colors.white,
              fontWeight: FontWeight.w600,
              fontSize: 13.5,
            ),
            child: IconTheme.merge(
              data: IconThemeData(
                color: isDark ? const Color(0xFF0B1120) : Colors.white,
                size: 16,
              ),
              child: Center(widthFactor: 1, child: child),
            ),
          ),
        ),
      ),
    );
  }
}

/// 透明玻璃小圆圈按钮（晶莹正圆液态玻璃按钮）：
/// - 复刻通透光学玻璃圆球质感：半透明乳白渐变 + 顶部内弧光 + 45° 锐利白边高光 + 极轻柔弥散阴影
/// - 零 Material 暗灰涟漪、零黑影，按压仅轻柔弹性缩放与亮度微调
/// - 用于主工作台右上角「+ / 文库 / 设置」以及文库/设置页统一圆形返回与工具按钮
class LiquidGlassCircleButton extends StatefulWidget {
  const LiquidGlassCircleButton({
    super.key,
    required this.icon,
    required this.onTap,
    required this.semanticLabel,
    this.tooltip,
    this.size = 40,
    this.iconSize,
    this.iconColor,
    this.badgeDot = false,
    this.badgeColor,
    this.active = false,
  });

  final IconData icon;
  final VoidCallback? onTap;
  final String semanticLabel;
  final String? tooltip;
  final double size;
  final double? iconSize;
  final Color? iconColor;
  final bool badgeDot;
  final Color? badgeColor;
  final bool active;

  @override
  State<LiquidGlassCircleButton> createState() =>
      _LiquidGlassCircleButtonState();
}

class _LiquidGlassCircleButtonState extends State<LiquidGlassCircleButton> {
  bool _pressed = false;

  void _setPressed(bool value) {
    if (_pressed == value) return;
    setState(() => _pressed = value);
  }

  @override
  Widget build(BuildContext context) {
    final p = PureReadPalette.of(context);
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final enabled = widget.onTap != null;
    final resolvedIconSize = widget.iconSize ?? (widget.size * 0.48).clamp(15.0, 21.0);
    final resolvedIconColor = widget.iconColor ?? p.ink;

    Widget button = GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTapDown: enabled ? (_) => _setPressed(true) : null,
      onTapUp: enabled ? (_) => _setPressed(false) : null,
      onTapCancel: enabled ? () => _setPressed(false) : null,
      onTap: enabled ? widget.onTap : null,
      child: Semantics(
        button: true,
        enabled: enabled,
        label: widget.semanticLabel,
        child: AnimatedScale(
          scale: _pressed ? 0.91 : 1.0,
          duration: const Duration(milliseconds: 115),
          curve: Curves.easeOutCubic,
          child: AnimatedOpacity(
            opacity: enabled ? (_pressed ? 0.84 : 1.0) : 0.45,
            duration: const Duration(milliseconds: 115),
            child: Stack(
              clipBehavior: Clip.none,
              children: [
                Container(
                  width: widget.size,
                  height: widget.size,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    boxShadow: [
                      BoxShadow(
                        color: isDark
                            ? Colors.black.withValues(alpha: 0.34)
                            : const Color(0xFF64748B).withValues(alpha: 0.11),
                        blurRadius: 14,
                        spreadRadius: -1,
                        offset: const Offset(0, 4),
                      ),
                      BoxShadow(
                        color: isDark
                            ? p.glassRimCool.withValues(alpha: 0.08)
                            : Colors.white.withValues(alpha: 0.72),
                        blurRadius: 4,
                        offset: const Offset(0, -1),
                      ),
                    ],
                  ),
                  child: CustomPaint(
                    painter: _LiquidCircleGlassPainter(
                      palette: p,
                      isDark: isDark,
                      pressed: _pressed,
                      active: widget.active,
                    ),
                    child: Center(
                      child: Icon(
                        widget.icon,
                        size: resolvedIconSize,
                        color: resolvedIconColor,
                      ),
                    ),
                  ),
                ),
                if (widget.badgeDot)
                  Positioned(
                    right: 2,
                    top: 2,
                    child: Container(
                      width: 8,
                      height: 8,
                      decoration: BoxDecoration(
                        color: widget.badgeColor ?? p.verifiedInk,
                        shape: BoxShape.circle,
                        border: Border.all(
                          color: isDark ? p.canvas : Colors.white,
                          width: 1.5,
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );

    final tip = widget.tooltip ?? widget.semanticLabel;
    if (tip.isNotEmpty) {
      button = Tooltip(message: tip, child: button);
    }
    return button;
  }
}

class _LiquidCircleGlassPainter extends CustomPainter {
  const _LiquidCircleGlassPainter({
    required this.palette,
    required this.isDark,
    required this.pressed,
    required this.active,
  });

  final PureReadPalette palette;
  final bool isDark;
  final bool pressed;
  final bool active;

  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height / 2);
    final radius = size.shortestSide / 2;
    final rect = Offset.zero & size;

    // 1. 通透玻璃球体底色渐变
    final fillGrad = LinearGradient(
      begin: Alignment.topLeft,
      end: Alignment.bottomRight,
      colors: isDark
          ? [
              Colors.white.withValues(alpha: pressed ? 0.22 : (active ? 0.20 : 0.15)),
              Colors.white.withValues(alpha: pressed ? 0.12 : 0.07),
              palette.glassRimCool.withValues(alpha: active ? 0.20 : 0.11),
            ]
          : [
              Colors.white.withValues(alpha: pressed ? 0.96 : 0.90),
              Colors.white.withValues(alpha: pressed ? 0.80 : 0.64),
              const Color(0xFFEAF2FF).withValues(alpha: pressed ? 0.84 : 0.68),
            ],
      stops: const [0.0, 0.56, 1.0],
    );
    canvas.drawCircle(center, radius, Paint()..shader = fillGrad.createShader(rect));

    // 2. 顶部内弧面光学反光（赋予透明玻璃小圆圈水润晶体厚度）
    final glintCenter = Offset(size.width * 0.36, size.height * 0.24);
    final glintRect = Rect.fromCircle(center: glintCenter, radius: radius * 0.88);
    canvas.drawCircle(
      center,
      radius - 0.6,
      Paint()
        ..shader = RadialGradient(
          center: const Alignment(-0.28, -0.52),
          radius: 0.82,
          colors: [
            Colors.white.withValues(alpha: isDark ? 0.16 : 0.68),
            Colors.white.withValues(alpha: 0.0),
          ],
        ).createShader(glintRect),
    );

    // 3. 极细外轮廓（防止在极浅背景上边缘融化）
    canvas.drawCircle(
      center,
      radius - 0.35,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 0.65
        ..color = isDark
            ? Colors.white.withValues(alpha: active ? 0.26 : 0.14)
            : const Color(0xFF0F172A).withValues(alpha: active ? 0.14 : 0.065),
    );

    // 4. 45° Fresnel 纯白高光环边
    final rimGrad = LinearGradient(
      begin: Alignment.topLeft,
      end: Alignment.bottomRight,
      colors: isDark
          ? [
              Colors.white.withValues(alpha: 0.42),
              Colors.white.withValues(alpha: 0.10),
              palette.glassRimCool.withValues(alpha: 0.30),
            ]
          : [
              Colors.white.withValues(alpha: 0.98),
              Colors.white.withValues(alpha: 0.46),
              Colors.white.withValues(alpha: 0.86),
            ],
      stops: const [0.0, 0.50, 1.0],
    );
    canvas.drawCircle(
      center,
      radius - 1.0,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.25
        ..shader = rimGrad.createShader(rect),
    );
  }

  @override
  bool shouldRepaint(_LiquidCircleGlassPainter old) =>
      old.isDark != isDark ||
      old.pressed != pressed ||
      old.active != active;
}

/// 与透明玻璃小圆圈同源的轻透明玻璃小胶囊（用于项目名称指示、轻量次级标签等）。
class LiquidGlassPillButton extends StatefulWidget {
  const LiquidGlassPillButton({
    super.key,
    required this.child,
    required this.onTap,
    this.height = 36,
    this.padding = const EdgeInsets.symmetric(horizontal: 12),
    this.semanticLabel,
  });

  final Widget child;
  final VoidCallback? onTap;
  final double height;
  final EdgeInsetsGeometry padding;
  final String? semanticLabel;

  @override
  State<LiquidGlassPillButton> createState() => _LiquidGlassPillButtonState();
}

class _LiquidGlassPillButtonState extends State<LiquidGlassPillButton> {
  bool _pressed = false;

  void _setPressed(bool value) {
    if (_pressed == value) return;
    setState(() => _pressed = value);
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final enabled = widget.onTap != null;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTapDown: enabled ? (_) => _setPressed(true) : null,
      onTapUp: enabled ? (_) => _setPressed(false) : null,
      onTapCancel: enabled ? () => _setPressed(false) : null,
      onTap: enabled ? widget.onTap : null,
      child: Semantics(
        button: enabled,
        label: widget.semanticLabel,
        child: AnimatedScale(
          scale: _pressed ? 0.95 : 1.0,
          duration: const Duration(milliseconds: 110),
          curve: Curves.easeOutCubic,
          child: Container(
            height: widget.height,
            padding: widget.padding,
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(999),
              gradient: LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: isDark
                    ? [
                        Colors.white.withValues(alpha: _pressed ? 0.20 : 0.14),
                        Colors.white.withValues(alpha: _pressed ? 0.11 : 0.07),
                      ]
                    : [
                        Colors.white.withValues(alpha: _pressed ? 0.94 : 0.86),
                        const Color(0xFFEAF2FF).withValues(alpha: _pressed ? 0.80 : 0.64),
                      ],
              ),
              border: Border.all(
                color: isDark
                    ? Colors.white.withValues(alpha: 0.22)
                    : Colors.white.withValues(alpha: 0.96),
                width: 1.15,
              ),
              boxShadow: [
                BoxShadow(
                  color: isDark
                      ? Colors.black.withValues(alpha: 0.28)
                      : const Color(0xFF64748B).withValues(alpha: 0.09),
                  blurRadius: 12,
                  spreadRadius: -1,
                  offset: const Offset(0, 4),
                ),
              ],
            ),
            child: Center(widthFactor: 1, child: widget.child),
          ),
        ),
      ),
    );
  }
}
