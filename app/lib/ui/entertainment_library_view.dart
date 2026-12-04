import 'dart:async';
import 'dart:io';
import 'dart:ui' show PointerDeviceKind;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import '../data/models.dart';
import '../data/pureread_db.dart';
import '../novel/novel_toc_recognizer.dart';
import '../state/pureread_controller.dart';
import '../sync/cloud/cloud_drive_models.dart';
import '../theme/pureread_theme.dart';
import 'library_space_switcher.dart';
import 'liquid_glass.dart';
import 'motion_primitives.dart';

/// 娱乐阅读库主页：
/// - 延续 Pure 极简液态玻璃风格：左侧双库切换胶囊，右上角透明玻璃小圆圈（导入 +、AI 助手、设置）；
/// - 零冗余层级：直接平铺书架 + 顶部轻量书单芯片 + 「继续阅读」轻条，点击封面秒进上次阅读位置；
/// - 完整覆盖 TXT / EPUB / MOBI / AZW3 / FB2 / MD / HTML / PDF 常见小说格式并自动识别整本目录；
/// - 严格遵守主页零同步转圈/零常驻同步状态胶囊规范。
class EntertainmentLibraryView extends StatefulWidget {
  const EntertainmentLibraryView({
    super.key,
    required this.controller,
    required this.onSwitchSpace,
    required this.onOpenAi,
    required this.onOpenSettings,
    required this.onOpenNovelBook,
    required this.onOpenPdfBook,
    this.filePickerOverride,
    this.coverPickerOverride,
  });

  final PureReadController controller;
  final ValueChanged<LibrarySpace> onSwitchSpace;
  final VoidCallback onOpenAi;
  final VoidCallback onOpenSettings;
  final void Function(PureBook book, {int? initialChapterIndex}) onOpenNovelBook;
  final void Function(PureBook book) onOpenPdfBook;
  final Future<List<String>> Function()? filePickerOverride;
  final Future<String?> Function()? coverPickerOverride;

  @override
  State<EntertainmentLibraryView> createState() =>
      _EntertainmentLibraryViewState();
}

class _EntertainmentLibraryViewState extends State<EntertainmentLibraryView> {
  /// null 表示「全部」娱乐小说；非空则按对应书单过滤。
  String? _selectedCategoryId;

  bool get _isBusy => widget.controller.isLibraryTaskBusy;

  @override
  void initState() {
    super.initState();
    widget.controller.db.ensureEntertainmentDefaultCategory();
    widget.controller.addListener(_onChanged);
  }

  @override
  void dispose() {
    widget.controller.removeListener(_onChanged);
    super.dispose();
  }

  void _onChanged() {
    if (mounted) setState(() {});
  }

  Future<void> _importNovels() async {
    if (_isBusy) return;
    List<String> paths;
    if (widget.filePickerOverride != null) {
      paths = await widget.filePickerOverride!();
    } else {
      final result = await FilePicker.platform.pickFiles(
        allowMultiple: true,
        type: FileType.custom,
        allowedExtensions: BookFormat.allNovelFileExtensions,
        dialogTitle: '导入小说（支持 TXT / EPUB / MOBI / AZW3 / FB2 / MD / HTML / PDF）',
      );
      if (result == null || result.files.isEmpty) return;
      paths = result.files
          .map((f) => f.path)
          .whereType<String>()
          .where((p) => p.trim().isNotEmpty)
          .toList(growable: false);
    }
    if (paths.isEmpty || !mounted) return;

    final defaultCat = widget.controller.db.ensureEntertainmentDefaultCategory();
    final targetCatId = _selectedCategoryId ?? defaultCat.id;

    var importedCount = 0;
    String lastSummary = '';
    for (final filePath in paths) {
      if (!mounted) break;
      try {
        final res = await widget.controller.importNovelBook(
          sourceFile: File(filePath),
          categoryId: targetCatId,
          librarySpace: LibrarySpace.entertainment,
        );
        importedCount++;
        lastSummary =
            '《${res.book.title}》· ${res.tocStrategyLabel}（${res.chapterCount} 章）';
      } catch (e) {
        if (!mounted) break;
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(
          SnackBar(content: Text('导入失败：$e')),
        );
      }
    }

    if (importedCount > 0 && mounted) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(
          content: Text(
            importedCount == 1
                ? '已导入 $lastSummary'
                : '已成功导入 $importedCount 本小说并完成目录识别',
          ),
        ),
      );
    }
  }

  Future<void> _createShelfDialog() async {
    final name = await showDialog<String>(
      context: context,
      builder: (_) => const _SimpleNameDialog(
        title: '新建书单',
        hintText: '例如：玄幻、推理、睡前轻读',
        confirmLabel: '创建',
      ),
    );
    if (name == null || name.trim().isEmpty || !mounted) return;
    final now = DateTime.now().toUtc();
    final id = 'cat_ent_${now.millisecondsSinceEpoch}';
    final existing = widget.controller.db.listCategories(
      space: LibrarySpace.entertainment,
    );
    widget.controller.db.upsertCategory(
      LibraryCategory(
        id: id,
        name: name.trim(),
        discipline: '娱乐阅读',
        librarySpace: LibrarySpace.entertainment,
        sortOrder: existing.length,
        createdAt: now,
      ),
    );
    widget.controller.notifyDataChanged();
    setState(() => _selectedCategoryId = id);
  }

  Future<void> _renameBookDialog(PureBook book) async {
    final next = await showDialog<String>(
      context: context,
      builder: (_) => _SimpleNameDialog(
        title: '重命名书籍',
        initialValue: book.title,
        hintText: '输入新书名',
        confirmLabel: '保存',
      ),
    );
    if (next == null || next.trim().isEmpty || !mounted) return;
    widget.controller.db.renameBook(book.id, next.trim());
    widget.controller.notifyDataChanged();
  }

  Future<void> _moveBookSheet(PureBook book) async {
    final entCats = widget.controller.db.listCategories(
      space: LibrarySpace.entertainment,
    );
    final proCats = widget.controller.db.listCategories(
      space: LibrarySpace.professional,
    );
    final picked = await showModalBottomSheet<String>(
      context: context,
      builder: (ctx) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            const ListTile(
              title: Text(
                '移动到书单 / 知识库',
                style: TextStyle(fontWeight: FontWeight.w600),
              ),
            ),
            for (final c in entCats)
              ListTile(
                leading: const Icon(Icons.auto_stories_outlined, size: 19),
                title: Text(c.name),
                trailing: c.id == book.categoryId
                    ? const Icon(Icons.check_rounded, size: 18)
                    : null,
                onTap: () => Navigator.of(ctx).pop(c.id),
              ),
            if (book.isPdf && proCats.isNotEmpty) ...[
              const Divider(height: 1),
              for (final c in proCats)
                ListTile(
                  leading: const Icon(Icons.menu_book_outlined, size: 19),
                  title: Text('专业库 · ${c.name}'),
                  onTap: () => Navigator.of(ctx).pop(c.id),
                ),
            ],
          ],
        ),
      ),
    );
    if (picked == null || picked == book.categoryId || !mounted) return;
    widget.controller.db.updateBookCategory(book.id, picked);
    widget.controller.notifyDataChanged();
  }

  Future<void> _rebuildTocForBook(PureBook book) async {
    if (book.isPdf) {
      await widget.controller.reextractBookToc(book.id);
      return;
    }
    try {
      final res = await widget.controller.rebuildNovelToc(
        bookId: book.id,
        mode: NovelTocRuleMode.auto,
      );
      if (!mounted) return;
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(
          content: Text(
            '《${book.title}》目录已重新识别（${res.tocStrategyLabel} · ${res.chapterCount} 章）',
          ),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(content: Text('重新识别目录失败：$e')),
      );
    }
  }

  Future<void> _confirmDeleteBook(PureBook book) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('移除小说'),
        content: Text('确定从娱乐书架移除《${book.title}》？'),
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
    if (ok != true || !mounted) return;
    widget.controller.deleteBookAndCleanup(book.id);
  }

  void _openBook(PureBook book) {
    if (book.isPdf) {
      widget.onOpenPdfBook(book);
    } else {
      widget.onOpenNovelBook(book);
    }
  }

  void _showSnack(String message, {Duration duration = const Duration(seconds: 2)}) {
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger == null) return;
    messenger
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(duration: duration, content: Text(message)));
  }

  Future<void> _pickAndSetCover(PureBook book) async {
    String? pickedPath;
    if (widget.coverPickerOverride != null) {
      pickedPath = await widget.coverPickerOverride!();
    } else {
      final result = await FilePicker.platform.pickFiles(
        allowMultiple: false,
        type: FileType.image,
        dialogTitle: '为《${book.title}》选择封面图片',
      );
      if (result == null || result.files.isEmpty) return;
      pickedPath = result.files.first.path;
    }
    if (pickedPath == null || pickedPath.trim().isEmpty || !mounted) return;
    try {
      await widget.controller.setBookCoverImage(
        bookId: book.id,
        sourceImage: File(pickedPath.trim()),
      );
      if (!mounted) return;
      _showSnack(
        '已更新《${book.title}》封面',
        duration: const Duration(milliseconds: 1600),
      );
    } catch (e) {
      if (!mounted) return;
      _showSnack(
        '设置封面失败：${PureReadController.cleanTaskErrorText(e)}',
      );
    }
  }

  Future<void> _clearCover(PureBook book) async {
    try {
      await widget.controller.clearBookCoverImage(book.id);
      if (!mounted) return;
      _showSnack(
        '已恢复《${book.title}》默认封面',
        duration: const Duration(milliseconds: 1500),
      );
    } catch (e) {
      if (!mounted) return;
      _showSnack('恢复封面失败：$e');
    }
  }

  Future<void> _handleRefresh() async {
    widget.controller.tsnet.refreshStatus();
    final mgr = widget.controller.cloudSync;
    if (mgr.isActiveProviderConfigured) {
      if (mgr.isSyncing) {
        widget.controller.notifyDataChanged();
        if (mounted) {
          _showSnack(
            '后台同步进行中，书架已刷新',
            duration: const Duration(milliseconds: 1400),
          );
        }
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
        if (mounted) {
          _showSnack('同步完成：${report.toConciseSummary()}');
        }
        return;
      } on TimeoutException {
        mgr.cancelSync();
        widget.controller.notifyDataChanged();
        if (mounted) {
          _showSnack('云同步连接超时，已结束刷新（请检查网络或 PureCloud 状态）');
        }
        return;
      } catch (err) {
        if (mounted) {
          _showSnack(
            '同步失败：${PureReadController.cleanTaskErrorText(err)}',
          );
        }
        return;
      }
    }
    widget.controller.notifyDataChanged();
    if (mounted) {
      _showSnack(
        '已刷新',
        duration: const Duration(milliseconds: 1200),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = PureReadPalette.of(context);
    final categories = widget.controller.db.listCategories(
      space: LibrarySpace.entertainment,
    );
    if (_selectedCategoryId != null &&
        !categories.any((c) => c.id == _selectedCategoryId)) {
      _selectedCategoryId = null;
    }
    final allBooks = widget.controller.db.listBooks(
      space: LibrarySpace.entertainment,
    );
    final visibleBooks = _selectedCategoryId == null
        ? allBooks
        : allBooks
              .where((b) => b.categoryId == _selectedCategoryId)
              .toList(growable: false);

    // 最近正在追读的一本书（已读过或最近打开过）
    PureBook? recentReading;
    for (final b in allBooks) {
      if (b.lastReadAt != null) {
        recentReading = b;
        break;
      }
    }

    return Column(
      key: const ValueKey('entertainment-library-root'),
      children: [
        _buildTopBar(p),
        if (widget.controller.indexingProgress != null)
          _buildImportProgressBanner(p),
        if (allBooks.isNotEmpty)
          _buildShelfFilterRow(p, categories, allBooks, recentReading),
        Expanded(
          child: ScrollConfiguration(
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
              key: const ValueKey('entertainment-bookshelf-refresh'),
              color: p.ink,
              backgroundColor: p.surface,
              onRefresh: _handleRefresh,
              child: visibleBooks.isEmpty
                  ? _buildEmptyState(p)
                  : _buildBookshelfGrid(p, visibleBooks),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildTopBar(PureReadPalette p) {
    final tsOnline = widget.controller.tsnet.isOnline;
    return Container(
      key: const ValueKey('entertainment-topbar'),
      height: 54,
      padding: const EdgeInsets.symmetric(horizontal: 14),
      child: Row(
        children: [
          LibrarySpaceSwitcher(
            activeSpace: LibrarySpace.entertainment,
            onChanged: widget.onSwitchSpace,
          ),
          const Spacer(),
          LiquidGlassCircleButton(
            key: const ValueKey('btn-import-novel'),
            size: 38,
            iconSize: 20,
            icon: Icons.add_rounded,
            semanticLabel: '导入小说',
            tooltip: '导入小说',
            onTap: _isBusy ? () {} : () => unawaited(_importNovels()),
          ),
          const SizedBox(width: 9),
          LiquidGlassCircleButton(
            key: const ValueKey('btn-open-ai'),
            size: 38,
            iconSize: 18,
            icon: Icons.auto_awesome_outlined,
            semanticLabel: 'AI 助手',
            tooltip: 'AI 助手',
            onTap: widget.onOpenAi,
          ),
          const SizedBox(width: 9),
          LiquidGlassCircleButton(
            key: const ValueKey('btn-open-settings'),
            size: 38,
            iconSize: 18,
            icon: Icons.settings_outlined,
            semanticLabel: '设置',
            tooltip: '设置',
            badgeDot: tsOnline,
            onTap: widget.onOpenSettings,
          ),
        ],
      ),
    );
  }

  Widget _buildImportProgressBanner(PureReadPalette p) {
    final prog = widget.controller.indexingProgress!;
    return Padding(
      padding: const EdgeInsets.fromLTRB(14, 4, 14, 6),
      child: LiquidGlassSurface(
        tier: LiquidGlassTier.standard,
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
                    '${prog.stage}${prog.detail.isNotEmpty ? ' · ${prog.detail}' : ''}',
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
                      value: prog.progress.clamp(0.0, 1.0),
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

  Widget _buildShelfFilterRow(
    PureReadPalette p,
    List<LibraryCategory> categories,
    List<PureBook> allBooks,
    PureBook? recentReading,
  ) {
    return SizedBox(
      key: const ValueKey('ent-shelf-filter-row'),
      height: 40,
      child: ListView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 14),
        children: [
          _buildFilterChip(
            p,
            key: const ValueKey('ent-chip-all'),
            label: '全部 (${allBooks.length})',
            selected: _selectedCategoryId == null,
            onTap: () => setState(() => _selectedCategoryId = null),
          ),
          for (final cat in categories)
            if (cat.id != PureReadDb.defaultEntertainmentCategoryId ||
                categories.length > 1)
              Padding(
                padding: const EdgeInsets.only(left: 8),
                child: _buildFilterChip(
                  p,
                  key: ValueKey('ent-chip-${cat.id}'),
                  label: cat.name,
                  selected: _selectedCategoryId == cat.id,
                  onTap: () => setState(() => _selectedCategoryId = cat.id),
                ),
              ),
          Padding(
            padding: const EdgeInsets.only(left: 8),
            child: _buildFilterChip(
              p,
              key: const ValueKey('btn-new-ent-shelf'),
              label: '+ 书单',
              selected: false,
              onTap: _createShelfDialog,
            ),
          ),
          if (recentReading != null)
            Padding(
              padding: const EdgeInsets.only(left: 8),
              child: _buildContinueReadingChip(p, recentReading),
            ),
        ],
      ),
    );
  }

  Widget _buildContinueReadingChip(PureReadPalette p, PureBook book) {
    final pct = (book.overallProgressRatio * 100).toStringAsFixed(1);
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return Center(
      child: GestureDetector(
        key: ValueKey('ent-continue-card-${book.id}'),
        onTap: () => _openBook(book),
        child: Container(
          constraints: const BoxConstraints(maxWidth: 190),
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
          decoration: BoxDecoration(
            color: isDark
                ? Colors.white.withValues(alpha: 0.12)
                : Colors.white.withValues(alpha: 0.86),
            borderRadius: BorderRadius.circular(999),
            border: Border.all(
              color: p.accent.withValues(alpha: isDark ? 0.42 : 0.28),
              width: 0.9,
            ),
            boxShadow: [
              BoxShadow(
                color: p.glassShadow.withValues(alpha: isDark ? 0.20 : 0.06),
                blurRadius: 8,
                offset: const Offset(0, 2),
              ),
            ],
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 16,
                height: 16,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  gradient: _coverGradientFor(book.title),
                ),
                child: const Icon(
                  Icons.play_arrow_rounded,
                  size: 12,
                  color: Colors.white,
                ),
              ),
              const SizedBox(width: 5),
              Flexible(
                child: Text(
                  '继续 · ${book.title}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: p.ink,
                    height: 1.1,
                  ),
                ),
              ),
              const SizedBox(width: 5),
              Text(
                '$pct%',
                style: TextStyle(
                  fontSize: 10.5,
                  fontWeight: FontWeight.w500,
                  color: p.inkMuted,
                  height: 1.1,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildFilterChip(
    PureReadPalette p, {
    Key? key,
    required String label,
    required bool selected,
    required VoidCallback onTap,
  }) {
    return Center(
      child: GestureDetector(
        key: key,
        onTap: onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 160),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
          decoration: BoxDecoration(
            color: selected ? p.ink : p.surfaceElevated.withValues(alpha: 0.7),
            borderRadius: BorderRadius.circular(999),
            border: Border.all(
              color: selected ? p.ink : p.border,
              width: 0.8,
            ),
          ),
          child: Text(
            label,
            style: TextStyle(
              fontSize: 12,
              fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
              color: selected ? p.surface : p.ink,
              height: 1.1,
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildEmptyState(PureReadPalette p) {
    return ListView(
      physics: const AlwaysScrollableScrollPhysics(),
      children: [
        SizedBox(
          height: MediaQuery.of(context).size.height * 0.62,
          child: Center(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 32),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  LiquidGlassSurface(
                    width: 64,
                    height: 64,
                    borderRadius: BorderRadius.circular(20),
                    tier: LiquidGlassTier.standard,
                    child: Icon(
                      Icons.auto_stories_outlined,
                      size: 30,
                      color: p.inkMuted,
                    ),
                  ),
                  const SizedBox(height: 18),
                  Text(
                    '静享纯净阅读时光',
                    style: TextStyle(
                      fontSize: 16.5,
                      fontWeight: FontWeight.w600,
                      color: p.ink,
                    ),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    '支持 TXT · EPUB · MOBI · AZW3 · FB2 · MD · HTML · PDF\n导入整本小说自动识别卷章目录',
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 12.5,
                      color: p.inkMuted,
                      height: 1.55,
                    ),
                  ),
                  const SizedBox(height: 20),
                  FilledButton.icon(
                    key: const ValueKey('btn-empty-import-novel'),
                    onPressed: _isBusy ? null : _importNovels,
                    style: FilledButton.styleFrom(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 20,
                        vertical: 11,
                      ),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(999),
                      ),
                    ),
                    icon: const Icon(Icons.add_rounded, size: 18),
                    label: const Text('导入小说'),
                  ),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildBookshelfGrid(
    PureReadPalette p,
    List<PureBook> books,
  ) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth;
        final crossAxisCount = width >= 1100
            ? 6
            : width >= 840
            ? 5
            : width >= 600
            ? 4
            : 3;

        return CustomScrollView(
          physics: const AlwaysScrollableScrollPhysics(),
          slivers: [
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(14, 10, 14, 28),
              sliver: SliverGrid(
                gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                  crossAxisCount: crossAxisCount,
                  crossAxisSpacing: 14,
                  mainAxisSpacing: 18,
                  childAspectRatio: 0.62,
                ),
                delegate: SliverChildBuilderDelegate(
                  (context, index) => _buildNovelCard(p, books[index]),
                  childCount: books.length,
                ),
              ),
            ),
          ],
        );
      },
    );
  }

  Widget _buildDefaultBookCover(PureBook book) {
    return DecoratedBox(
      decoration: BoxDecoration(
        gradient: _coverGradientFor(book.title),
      ),
      child: Stack(
        children: [
          // 极简书脊微高光
          Positioned(
            left: 0,
            top: 0,
            bottom: 0,
            width: 7,
            child: DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  colors: [
                    Colors.white.withValues(alpha: 0.24),
                    Colors.transparent,
                  ],
                ),
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 24, 10, 12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  book.title,
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w600,
                    color: Colors.white,
                    height: 1.3,
                  ),
                ),
                const Spacer(),
                if (book.author.isNotEmpty)
                  Text(
                    book.author,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 10.5,
                      color: Colors.white.withValues(alpha: 0.78),
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildNovelCard(PureReadPalette p, PureBook book) {
    final hasCoverFile =
        book.coverPath.isNotEmpty && File(book.coverPath).existsSync();
    final pct = (book.overallProgressRatio * 100).round();

    return GestureDetector(
      key: ValueKey('novel-card-${book.id}'),
      onTap: () => _openBook(book),
      onLongPress: () => _showBookActions(book),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: Stack(
              children: [
                Container(
                  width: double.infinity,
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(12),
                    gradient: hasCoverFile
                        ? null
                        : _coverGradientFor(book.title),
                    boxShadow: [
                      BoxShadow(
                        color: p.glassShadow.withValues(alpha: 0.14),
                        blurRadius: 12,
                        offset: const Offset(0, 5),
                      ),
                    ],
                  ),
                  clipBehavior: Clip.antiAlias,
                  child: hasCoverFile
                      ? Stack(
                          fit: StackFit.expand,
                          children: [
                            Image.file(
                              File(book.coverPath),
                              key: ValueKey('novel-cover-img-${book.coverPath}'),
                              fit: BoxFit.cover,
                              width: double.infinity,
                              height: double.infinity,
                              errorBuilder: (_, _, _) =>
                                  _buildDefaultBookCover(book),
                            ),
                            // 底部微暗角，确保浅色封面图也能看清阅读进度条
                            Positioned(
                              left: 0,
                              right: 0,
                              bottom: 0,
                              height: 18,
                              child: IgnorePointer(
                                child: DecoratedBox(
                                  decoration: BoxDecoration(
                                    gradient: LinearGradient(
                                      begin: Alignment.topCenter,
                                      end: Alignment.bottomCenter,
                                      colors: [
                                        Colors.transparent,
                                        Colors.black.withValues(alpha: 0.34),
                                      ],
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ],
                        )
                      : _buildDefaultBookCover(book),
                ),
                // 格式微标（极克制）
                Positioned(
                  top: 6,
                  left: 6,
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 5.5,
                      vertical: 2,
                    ),
                    decoration: BoxDecoration(
                      color: Colors.black.withValues(alpha: 0.36),
                      borderRadius: BorderRadius.circular(5),
                    ),
                    child: Text(
                      book.format.badgeLabel,
                      style: const TextStyle(
                        fontSize: 9.5,
                        fontWeight: FontWeight.w600,
                        color: Colors.white,
                        letterSpacing: 0.3,
                      ),
                    ),
                  ),
                ),
                // 右上角极小更多操作点
                Positioned(
                  top: 3,
                  right: 3,
                  child: Material(
                    color: Colors.transparent,
                    child: InkWell(
                      key: ValueKey('novel-card-more-${book.id}'),
                      borderRadius: BorderRadius.circular(999),
                      onTap: () => _showBookActions(book),
                      child: Container(
                        width: 24,
                        height: 24,
                        decoration: BoxDecoration(
                          color: Colors.black.withValues(alpha: 0.28),
                          shape: BoxShape.circle,
                        ),
                        child: const Icon(
                          Icons.more_horiz_rounded,
                          size: 14,
                          color: Colors.white,
                        ),
                      ),
                    ),
                  ),
                ),
                // 底部极细阅读进度条
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: 0,
                  child: ClipRRect(
                    borderRadius: const BorderRadius.vertical(
                      bottom: Radius.circular(12),
                    ),
                    child: LinearProgressIndicator(
                      value: book.overallProgressRatio,
                      minHeight: 2.5,
                      backgroundColor: Colors.black.withValues(alpha: 0.16),
                      valueColor: const AlwaysStoppedAnimation<Color>(
                        Colors.white70,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 6),
          Text(
            book.title,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.w600,
              color: p.ink,
            ),
          ),
          const SizedBox(height: 2),
          Text(
            book.totalPages > 0
                ? (book.isReflowable
                      ? '共 ${book.totalPages} 章 · $pct%'
                      : '${book.totalPages} 页 · $pct%')
                : '未开始',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: 10.5, color: p.inkMuted),
          ),
        ],
      ),
    );
  }

  Future<void> _showBookActions(PureBook book) async {
    final action = await showModalBottomSheet<String>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              title: Text(
                book.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontWeight: FontWeight.w600),
              ),
              subtitle: Text(
                '${book.format.badgeLabel} · ${book.totalPages > 0 ? (book.isReflowable ? '${book.totalPages} 章' : '${book.totalPages} 页') : ''}',
              ),
            ),
            const Divider(height: 1),
            ListTile(
              key: const ValueKey('action-set-book-cover'),
              leading: const Icon(Icons.image_outlined, size: 19),
              title: const Text('设置封面（导入图片）'),
              onTap: () => Navigator.of(ctx).pop('set_cover'),
            ),
            if (book.coverPath.isNotEmpty)
              ListTile(
                key: const ValueKey('action-clear-book-cover'),
                leading: const Icon(Icons.hide_image_outlined, size: 19),
                title: const Text('恢复默认封面'),
                onTap: () => Navigator.of(ctx).pop('clear_cover'),
              ),
            ListTile(
              leading: const Icon(Icons.auto_fix_high_rounded, size: 19),
              title: const Text('重新识别整本目录'),
              onTap: () => Navigator.of(ctx).pop('rebuild_toc'),
            ),
            ListTile(
              leading: const Icon(Icons.drive_file_move_outline, size: 19),
              title: const Text('移动到书单'),
              onTap: () => Navigator.of(ctx).pop('move'),
            ),
            ListTile(
              leading: const Icon(Icons.edit_outlined, size: 19),
              title: const Text('重命名'),
              onTap: () => Navigator.of(ctx).pop('rename'),
            ),
            ListTile(
              leading: Icon(
                Icons.delete_outline_rounded,
                size: 19,
                color: Theme.of(ctx).colorScheme.error,
              ),
              title: Text(
                '移除小说',
                style: TextStyle(color: Theme.of(ctx).colorScheme.error),
              ),
              onTap: () => Navigator.of(ctx).pop('delete'),
            ),
          ],
        ),
      ),
    );
    if (!mounted || action == null) return;
    switch (action) {
      case 'set_cover':
        await _pickAndSetCover(book);
        break;
      case 'clear_cover':
        await _clearCover(book);
        break;
      case 'rebuild_toc':
        await _rebuildTocForBook(book);
        break;
      case 'move':
        await _moveBookSheet(book);
        break;
      case 'rename':
        await _renameBookDialog(book);
        break;
      case 'delete':
        await _confirmDeleteBook(book);
        break;
    }
  }

  static LinearGradient _coverGradientFor(String seed) {
    const palettes = [
      (Color(0xFF475569), Color(0xFF1E293B)),
      (Color(0xFF3F6258), Color(0xFF1E3A34)),
      (Color(0xFF6B5B4D), Color(0xFF3E332B)),
      (Color(0xFF4F5D75), Color(0xFF2D3142)),
      (Color(0xFF5D536B), Color(0xFF342E3F)),
      (Color(0xFF3B5A78), Color(0xFF1D3557)),
    ];
    final hash = seed.runes.fold<int>(0, (h, r) => (h * 31 + r) & 0x7FFFFFFF);
    final pair = palettes[hash % palettes.length];
    return LinearGradient(
      begin: Alignment.topLeft,
      end: Alignment.bottomRight,
      colors: [pair.$1, pair.$2],
    );
  }
}

/// 独立 StatefulWidget 名称输入弹窗（严格遵循 PS-BUG-001）。
class _SimpleNameDialog extends StatefulWidget {
  const _SimpleNameDialog({
    required this.title,
    required this.hintText,
    required this.confirmLabel,
    this.initialValue = '',
  });

  final String title;
  final String hintText;
  final String confirmLabel;
  final String initialValue;

  @override
  State<_SimpleNameDialog> createState() => _SimpleNameDialogState();
}

class _SimpleNameDialogState extends State<_SimpleNameDialog> {
  late final TextEditingController _ctrl;

  @override
  void initState() {
    super.initState();
    _ctrl = TextEditingController(text: widget.initialValue);
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(widget.title),
      content: TextField(
        controller: _ctrl,
        autofocus: true,
        decoration: InputDecoration(hintText: widget.hintText),
        onSubmitted: (v) {
          if (v.trim().isNotEmpty) Navigator.of(context).pop(v.trim());
        },
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: () {
            if (_ctrl.text.trim().isNotEmpty) {
              Navigator.of(context).pop(_ctrl.text.trim());
            }
          },
          child: Text(widget.confirmLabel),
        ),
      ],
    );
  }
}
