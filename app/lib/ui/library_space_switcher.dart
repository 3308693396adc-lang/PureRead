import 'package:flutter/material.dart';

import '../data/models.dart';
import '../theme/pureread_theme.dart';
import 'liquid_glass.dart';

/// 极简液态玻璃「专业 / 娱乐」双库切换胶囊：
/// - 总高严格锁定为 38px（与顶栏右侧 38x38 透明玻璃圆钮像素级齐平）；
/// - 内部采用严格等宽双槽位 + 统一滑块胶囊，确保选中「专业」或「娱乐」时
///   高亮胶囊的几何尺寸、留白与视觉重心 100% 一致，不再出现左右大小错觉。
class LibrarySpaceSwitcher extends StatelessWidget {
  const LibrarySpaceSwitcher({
    super.key,
    required this.activeSpace,
    required this.onChanged,
  });

  final LibrarySpace activeSpace;
  final ValueChanged<LibrarySpace> onChanged;

  static const double _pillHeight = 38.0;
  static const double _outerPad = 3.0;
  static const double _slotWidth = 74.0;
  static const double _slotGap = 2.0;

  @override
  Widget build(BuildContext context) {
    final p = PureReadPalette.of(context);
    final isDark = Theme.of(context).brightness == Brightness.dark;

    // 均匀清透的轨道底色，避免左上亮右下暗导致「专业」与「娱乐」选中块视觉大小不对称
    final trackTint = isDark
        ? Colors.white.withValues(alpha: 0.08)
        : p.surfaceSubtle.withValues(alpha: 0.72);
    final activeBg = isDark
        ? Colors.white.withValues(alpha: 0.18)
        : Colors.white.withValues(alpha: 0.96);

    const innerWidth = _slotWidth * 2 + _slotGap;
    const innerHeight = _pillHeight - _outerPad * 2;
    final isEnt = activeSpace == LibrarySpace.entertainment;

    return LiquidGlassSurface(
      key: const ValueKey('library-space-switcher'),
      tier: LiquidGlassTier.standard,
      borderRadius: BorderRadius.circular(999),
      tintOverride: trackTint,
      height: _pillHeight,
      padding: const EdgeInsets.all(_outerPad),
      child: SizedBox(
        width: innerWidth,
        height: innerHeight,
        child: Stack(
          children: [
            // 统一尺寸的高亮滑块胶囊，左右宽度 1:1 严格一致
            AnimatedAlign(
              duration: const Duration(milliseconds: 220),
              curve: Curves.easeOutCubic,
              alignment: isEnt ? Alignment.centerRight : Alignment.centerLeft,
              child: Container(
                key: const ValueKey('library-space-active-pill'),
                width: _slotWidth,
                height: innerHeight,
                decoration: BoxDecoration(
                  color: activeBg,
                  borderRadius: BorderRadius.circular(999),
                  border: Border.all(
                    color: isDark
                        ? Colors.white.withValues(alpha: 0.14)
                        : Colors.white.withValues(alpha: 0.9),
                    width: 0.8,
                  ),
                  boxShadow: [
                    BoxShadow(
                      color: p.glassShadow.withValues(
                        alpha: isDark ? 0.34 : 0.10,
                      ),
                      blurRadius: 8,
                      offset: const Offset(0, 2),
                    ),
                  ],
                ),
              ),
            ),
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                _buildTab(
                  p: p,
                  space: LibrarySpace.professional,
                  icon: Icons.menu_book_outlined,
                ),
                const SizedBox(width: _slotGap),
                _buildTab(
                  p: p,
                  space: LibrarySpace.entertainment,
                  icon: Icons.auto_stories_outlined,
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildTab({
    required PureReadPalette p,
    required LibrarySpace space,
    required IconData icon,
  }) {
    final selected = activeSpace == space;
    return GestureDetector(
      key: ValueKey('space-tab-${space.code}'),
      behavior: HitTestBehavior.opaque,
      onTap: () {
        if (!selected) onChanged(space);
      },
      child: SizedBox(
        width: _slotWidth,
        height: _pillHeight - _outerPad * 2,
        child: Center(
          child: Row(
            mainAxisSize: MainAxisSize.min,
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(
                icon,
                size: 14.5,
                color: selected ? p.ink : p.inkMuted,
              ),
              const SizedBox(width: 5),
              Text(
                space.shortLabel,
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                  color: selected ? p.ink : p.inkMuted,
                  height: 1.1,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
