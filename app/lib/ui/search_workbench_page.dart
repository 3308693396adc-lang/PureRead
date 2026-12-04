import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../ai/deepseek_client.dart';
import '../ai/local_llm/llm_model_registry.dart';
import '../ai/local_llm/llm_provider_router.dart';
import '../data/models.dart';
import '../evidence/evidence_qa_service.dart';
import '../state/pureread_controller.dart';
import '../theme/pureread_theme.dart';
import 'liquid_glass.dart';
import 'motion_primitives.dart';
import 'pdf_evidence_viewer.dart';
import 'resizable_split_pane.dart';

/// 主工作台首页（极简 AI 对话与原文检索）：
/// - 顶栏：移除左侧抽屉菜单，右上角呈现三个「透明玻璃小圆圈」（新建/对话项目 `+`、文库书本、设置）
/// - 空态：主体居中呈现软件图标与温暖克制的鼓励语（进入项目时展示项目名），无多余卡片
/// - 对话/检索态：支持 ChatGPT 风格简洁对话项目、多轮上下文、流式停止、一键复制与分屏 PDF 对照
/// - `+` 输入框引用菜单：锚定在加号上方的零暗屏极简「文件 / 图片 / 书库」纯净弹层
class SearchWorkbenchPage extends StatefulWidget {
  const SearchWorkbenchPage({
    super.key,
    required this.controller,
    required this.onOpenSettings,
    required this.onOpenChapterInLibrary,
    this.onOpenLibrary,
    this.onOpenBookInLibrary,
    this.showBackButton = false,
    this.filePickerOverride,
    this.imagePickerOverride,
  });

  final PureReadController controller;
  final VoidCallback onOpenSettings;
  final void Function(String bookId, String chapterId, int physicalPage)
  onOpenChapterInLibrary;

  /// 点击右上角书本透明玻璃圆圈或左上角返回圆圈返回文库的回调。
  final VoidCallback? onOpenLibrary;

  /// 是否在顶栏左侧展示返回当前阅读库的透明玻璃小圆圈（从双库主页右上角 AI 小圆圈进入时为 true）。
  final bool showBackButton;

  /// 点击主页后台提炼状态胶囊直达对应书本目录的回调。
  final void Function(String bookId)? onOpenBookInLibrary;

  /// 可选文件选择覆盖（便于测试，生产环境使用 `FilePicker.platform.pickFiles`）。
  final Future<List<String>> Function()? filePickerOverride;

  /// 可选图片选择覆盖（便于测试，生产环境使用 `FilePicker.platform.pickFiles`）。
  final Future<List<String>> Function()? imagePickerOverride;

  @override
  State<SearchWorkbenchPage> createState() => _SearchWorkbenchPageState();
}

class _SearchWorkbenchPageState extends State<SearchWorkbenchPage> {
  final TextEditingController _inputCtrl = TextEditingController();
  final FocusNode _focusNode = FocusNode();
  final ScrollController _chatScrollCtrl = ScrollController();
  final GlobalKey _composerSlotKey = GlobalKey(
    debugLabel: 'workbench_composer_slot',
  );
  final GlobalKey _attachBtnKey = GlobalKey(
    debugLabel: 'workbench_composer_attach_btn',
  );

  SearchResultBundle? _fastResults;
  List<QaTurn> _qaTurns = const [];
  final List<QaAttachment> _attachments = [];
  String? _lastSyncedProjectId;
  String? _mentionQuery;
  int _mentionStart = -1;
  int _mentionEnd = -1;
  bool _loadingAttachment = false;
  bool _asking = false;
  AiCancelToken? _activeCancelToken;
  String _streamingQuestion = '';
  List<QaAttachment> _streamingAttachments = const [];
  String _streamingAnswer = '';
  String? _reansweringTurnId;
  String _reansweringPartial = '';
  String? _errorMsg;
  String? _noticeMsg;

  static final RegExp _mentionTriggerRe = RegExp(r'(?:^|\s)@([^\s@]{0,24})$');

  List<String> get _selectedBookIds => _attachments
      .where((a) => a.kind == QaAttachmentKind.book && a.bookId != null)
      .map((a) => a.bookId!)
      .toList(growable: false);

  bool get _hasImageAttachment =>
      _attachments.any((a) => a.kind == QaAttachmentKind.image);

  void _openLibrary() {
    if (widget.onOpenLibrary != null) {
      widget.onOpenLibrary!();
    } else {
      widget.controller.openLibraryHome();
    }
  }

  void _scrollToBottom() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_chatScrollCtrl.hasClients) return;
      _chatScrollCtrl.animateTo(
        _chatScrollCtrl.position.maxScrollExtent,
        duration: const Duration(milliseconds: 200),
        curve: Curves.easeOutCubic,
      );
    });
  }

  /// 仿 Claude / DeepSeek 风格：按时段给出克制、温暖的一句话问候。
  String get _greetingLine {
    final hour = DateTime.now().hour;
    if (hour >= 5 && hour < 11) return '早安，今天想从哪一页开始？';
    if (hour >= 11 && hour < 14) return '翻开一页，灵感就在字里行间';
    if (hour >= 14 && hour < 18) return '静心阅读，每一步都算数';
    if (hour >= 18 && hour < 23) return '晚上好，今晚想探索什么？';
    return '夜深了，慢慢读，不着急';
  }

  @override
  void initState() {
    super.initState();
    _qaTurns = widget.controller.listActiveQaTurns();
    _syncProjectBooksIfNeeded(force: true);
    _focusNode.addListener(_onFocusChanged);
    widget.controller.addListener(_onControllerChanged);
  }

  @override
  void dispose() {
    _activeCancelToken?.cancel();
    _focusNode.removeListener(_onFocusChanged);
    widget.controller.removeListener(_onControllerChanged);
    _inputCtrl.dispose();
    _focusNode.dispose();
    _chatScrollCtrl.dispose();
    super.dispose();
  }

  void _onFocusChanged() {
    if (mounted) setState(() {});
  }

  void _syncProjectBooksIfNeeded({bool force = false}) {
    final activeProjId = widget.controller.activeProjectId;
    if (!force && activeProjId == _lastSyncedProjectId) return;
    _lastSyncedProjectId = activeProjId;
    _attachments.removeWhere((a) => a.kind == QaAttachmentKind.book);
    final proj = widget.controller.activeProject;
    if (proj != null && proj.bookIds.isNotEmpty) {
      for (final bid in proj.bookIds) {
        final book = widget.controller.db.getBook(bid);
        if (book != null) {
          _attachments.insert(0, QaAttachment.book(book));
        }
      }
    }
  }

  void _onControllerChanged() {
    if (!mounted) return;
    final booksById = {
      for (final b in widget.controller.db.listBooks()) b.id: b,
    };
    _attachments.removeWhere(
      (a) =>
          a.kind == QaAttachmentKind.book &&
          a.bookId != null &&
          !booksById.containsKey(a.bookId),
    );
    for (var i = 0; i < _attachments.length; i++) {
      final a = _attachments[i];
      if (a.kind == QaAttachmentKind.book && a.bookId != null) {
        final fresh = booksById[a.bookId!];
        if (fresh != null && fresh.title != a.title) {
          _attachments[i] = QaAttachment.book(fresh);
        }
      }
    }
    _syncProjectBooksIfNeeded();
    setState(() {
      _qaTurns = widget.controller.listActiveQaTurns();
    });
  }

  void _syncMentionFromInput() {
    final value = _inputCtrl.value;
    final text = value.text;
    final cursor = value.selection.isValid
        ? value.selection.baseOffset.clamp(0, text.length)
        : text.length;
    final prefix = text.substring(0, cursor);
    final match = _mentionTriggerRe.firstMatch(prefix);
    if (match == null) {
      _mentionQuery = null;
      _mentionStart = -1;
      _mentionEnd = -1;
      return;
    }
    final raw = match.group(0)!;
    final atOffset = match.start + (raw.startsWith('@') ? 0 : 1);
    _mentionQuery = match.group(1) ?? '';
    _mentionStart = atOffset;
    _mentionEnd = cursor;
  }

  String _stripTrailingMentionToken(String raw) {
    if (_mentionQuery == null ||
        _mentionStart < 0 ||
        _mentionEnd > raw.length ||
        _mentionStart > _mentionEnd) {
      return raw;
    }
    return raw.replaceRange(_mentionStart, _mentionEnd, '');
  }

  void _selectMentionedBook(PureBook book) {
    final targetId = 'book:${book.id}';
    final alreadyAdded = _attachments.any((a) => a.id == targetId);

    var nextText = _inputCtrl.text;
    var nextCursor = nextText.length;
    if (_mentionStart >= 0 &&
        _mentionEnd >= _mentionStart &&
        _mentionEnd <= nextText.length) {
      final before = nextText.substring(0, _mentionStart);
      final after = nextText.substring(_mentionEnd);
      if (before.endsWith(' ') && after.startsWith(' ')) {
        nextText = '$before${after.substring(1)}';
      } else {
        nextText = '$before$after';
      }
      nextCursor = before.length.clamp(0, nextText.length);
    }

    setState(() {
      if (!alreadyAdded) {
        final insertAt = _attachments.lastIndexWhere(
          (a) => a.kind == QaAttachmentKind.book,
        );
        _attachments.insert(insertAt + 1, QaAttachment.book(book));
      }
      _mentionQuery = null;
      _mentionStart = -1;
      _mentionEnd = -1;
      _errorMsg = null;
    });

    _inputCtrl.value = TextEditingValue(
      text: nextText,
      selection: TextSelection.collapsed(offset: nextCursor),
    );
    _focusNode.requestFocus();
    _runFastSearch(nextText);
  }

  void _onInputChanged(String raw) {
    _syncMentionFromInput();
    _runFastSearch(raw);
  }

  void _runFastSearch(String raw) {
    final scopedIds = _selectedBookIds;
    // 只要未艾特/引用书本，就不检索也不显示“匹配原文”（双端一致）。
    if (scopedIds.isEmpty) {
      setState(() {
        _fastResults = null;
        _errorMsg = null;
      });
      return;
    }

    final q = _stripTrailingMentionToken(raw).trim();
    if (q.characters.length < 2) {
      setState(() {
        _fastResults = null;
        _errorMsg = null;
      });
      return;
    }

    SearchResultBundle res;
    if (scopedIds.length == 1) {
      res = widget.controller.db.searchParagraphs(
        q,
        filter: SearchFilterKind.all,
        bookId: scopedIds.first,
        substantiveOnly: true,
        limit: 40,
      );
    } else {
      final merged = <SearchHit>[];
      final seen = <String>{};
      var totalMicros = 0;
      for (final bid in scopedIds) {
        final partial = widget.controller.db.searchParagraphs(
          q,
          filter: SearchFilterKind.all,
          bookId: bid,
          substantiveOnly: true,
          limit: 40,
        );
        totalMicros += partial.elapsedMicros;
        for (final hit in partial.hits) {
          if (seen.add(hit.paragraph.id)) {
            merged.add(hit);
          }
        }
      }
      merged.sort((a, b) => b.score.compareTo(a.score));
      res = SearchResultBundle(
        query: q,
        hits: merged.take(40).toList(growable: false),
        elapsedMicros: totalMicros,
      );
    }

    setState(() {
      _fastResults = res;
      _errorMsg = null;
    });
  }

  void _toggleBookAttachment(PureBook book) {
    final targetId = 'book:${book.id}';
    final existingIdx = _attachments.indexWhere((a) => a.id == targetId);
    setState(() {
      if (existingIdx >= 0) {
        _attachments.removeAt(existingIdx);
      } else {
        final insertAt = _attachments.lastIndexWhere(
          (a) => a.kind == QaAttachmentKind.book,
        );
        _attachments.insert(insertAt + 1, QaAttachment.book(book));
      }
      _errorMsg = null;
    });
    _runFastSearch(_inputCtrl.text);
  }

  void _clearBookAttachments() {
    setState(() {
      _attachments.removeWhere((a) => a.kind == QaAttachmentKind.book);
      _fastResults = null;
    });
  }

  void _removeAttachment(String id) {
    final removedWasBook = _attachments.any(
      (a) => a.id == id && a.kind == QaAttachmentKind.book,
    );
    setState(() {
      _attachments.removeWhere((a) => a.id == id);
      if (!_hasImageAttachment) {
        _noticeMsg = null;
      }
      if (_selectedBookIds.isEmpty) {
        _fastResults = null;
      }
    });
    if (removedWasBook) {
      _runFastSearch(_inputCtrl.text);
    }
  }

  Future<void> _pickFiles() async {
    setState(() {
      _errorMsg = null;
      _noticeMsg = null;
    });
    try {
      List<String> paths;
      if (widget.filePickerOverride != null) {
        paths = await widget.filePickerOverride!();
      } else {
        final result = await FilePicker.platform.pickFiles(
          type: FileType.custom,
          allowMultiple: true,
          allowedExtensions: QaAttachmentLoader.supportedFileExtensions,
        );
        if (result == null) return;
        paths = result.paths.whereType<String>().toList(growable: false);
      }
      if (paths.isEmpty) return;

      if (mounted) setState(() => _loadingAttachment = true);
      final errors = <String>[];
      for (final filePath in paths) {
        try {
          final att = await QaAttachmentLoader.loadFile(filePath);
          if (!mounted) return;
          setState(() {
            _attachments.removeWhere((a) => a.id == att.id);
            _attachments.add(att);
          });
        } catch (err) {
          errors.add('$err');
        }
      }
      if (mounted && errors.isNotEmpty) {
        setState(() => _errorMsg = errors.first);
      }
    } catch (error) {
      if (mounted) setState(() => _errorMsg = '选择文件失败：$error');
    } finally {
      if (mounted) setState(() => _loadingAttachment = false);
    }
  }

  Future<void> _pickImages() async {
    setState(() {
      _errorMsg = null;
      _noticeMsg = null;
    });
    try {
      List<String> paths;
      if (widget.imagePickerOverride != null) {
        paths = await widget.imagePickerOverride!();
      } else {
        final result = await FilePicker.platform.pickFiles(
          type: FileType.custom,
          allowMultiple: true,
          allowedExtensions: QaAttachmentLoader.supportedImageExtensions,
        );
        if (result == null) return;
        paths = result.paths.whereType<String>().toList(growable: false);
      }
      if (paths.isEmpty) return;

      if (mounted) setState(() => _loadingAttachment = true);
      final errors = <String>[];
      for (final filePath in paths) {
        try {
          final att = await QaAttachmentLoader.loadImage(filePath);
          if (!mounted) return;
          setState(() {
            _attachments.removeWhere((a) => a.id == att.id);
            _attachments.add(att);
          });
        } catch (err) {
          errors.add('$err');
        }
      }
      if (mounted && errors.isNotEmpty) {
        setState(() => _errorMsg = errors.first);
      }
    } catch (error) {
      if (mounted) setState(() => _errorMsg = '选择图片失败：$error');
    } finally {
      if (mounted) setState(() => _loadingAttachment = false);
    }
  }

  /// 极简 `+` 引用锚定菜单：
  /// - 紧贴 `+` 按钮上方展开（空间不足时自动下翻），零暗屏遮罩（`barrierColor: Colors.transparent`）
  /// - 纯净竖排 3 项（文件 / 图片 / 书库），点「书库」后原位切换为简洁勾选列表
  Future<void> _openAttachMenu() async {
    final books = widget.controller.db.listBooks(
      space: LibrarySpace.professional,
    );
    final p = PureReadPalette.of(context);
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final media = MediaQuery.of(context);
    final screenSize = media.size;
    final safePadding = media.padding;

    final overlayBox =
        Overlay.maybeOf(context)?.context.findRenderObject() as RenderBox?;
    final btnBox =
        _attachBtnKey.currentContext?.findRenderObject() as RenderBox?;
    final Rect anchorRect;
    if (btnBox != null && btnBox.hasSize) {
      final topLeft = btnBox.localToGlobal(Offset.zero, ancestor: overlayBox);
      anchorRect = topLeft & btnBox.size;
    } else {
      anchorRect = Rect.fromLTWH(
        24,
        (screenSize.height - safePadding.bottom - 64).clamp(
          safePadding.top + 40,
          screenSize.height - 40,
        ),
        32,
        32,
      );
    }

    final spaceAbove = anchorRect.top - safePadding.top - 16;
    final spaceBelow =
        screenSize.height - safePadding.bottom - anchorRect.bottom - 16;
    final preferAbove = spaceAbove >= 156 || spaceAbove >= spaceBelow;
    final maxBookPopoverHeight =
        ((preferAbove ? spaceAbove : spaceBelow).clamp(180.0, 320.0));

    await showGeneralDialog<void>(
      context: context,
      barrierDismissible: true,
      barrierLabel: '关闭引用菜单',
      barrierColor: Colors.transparent,
      transitionDuration: const Duration(milliseconds: 165),
      pageBuilder: (dialogCtx, animation, _) {
        var showingBooks = false;
        final curved = CurvedAnimation(
          parent: animation,
          curve: Curves.easeOutCubic,
          reverseCurve: Curves.easeInCubic,
        );
        return StatefulBuilder(
          builder: (ctx, setPopoverState) {
            final currentSelectedIds = _selectedBookIds.toSet();
            final selectedBookCount = currentSelectedIds.length;

            return CustomSingleChildLayout(
              delegate: _AttachPopoverLayoutDelegate(
                anchorRect: anchorRect,
                safePadding: safePadding,
                preferAbove: preferAbove,
              ),
              child: FadeTransition(
                opacity: curved,
                child: ScaleTransition(
                  scale: Tween<double>(begin: 0.94, end: 1.0).animate(curved),
                  alignment: preferAbove
                      ? Alignment.bottomLeft
                      : Alignment.topLeft,
                  child: Material(
                    type: MaterialType.transparency,
                    child: AnimatedSize(
                      duration: const Duration(milliseconds: 170),
                      curve: Curves.easeOutCubic,
                      alignment: preferAbove
                          ? Alignment.bottomLeft
                          : Alignment.topLeft,
                      child: ConstrainedBox(
                        constraints: BoxConstraints(
                          minWidth: showingBooks ? 256 : 144,
                          maxWidth: showingBooks
                              ? (screenSize.width - 24).clamp(220.0, 292.0)
                              : 156,
                          maxHeight: showingBooks ? maxBookPopoverHeight : 220,
                        ),
                        child: LiquidGlassSurface(
                          key: ValueKey(
                            showingBooks
                                ? 'book-picker-sheet'
                                : 'attach-reference-sheet',
                          ),
                          tier: LiquidGlassTier.prominent,
                          enableShaderRefraction: false,
                          borderRadius: BorderRadius.circular(18),
                          tintOverride: p.surface.withValues(
                            alpha: isDark ? 0.94 : 0.97,
                          ),
                          padding: showingBooks
                              ? const EdgeInsets.fromLTRB(10, 8, 10, 10)
                              : const EdgeInsets.all(6),
                          child: !showingBooks
                              ? Column(
                                  mainAxisSize: MainAxisSize.min,
                                  crossAxisAlignment:
                                      CrossAxisAlignment.stretch,
                                  children: [
                                    _buildPureAttachMenuItem(
                                      p,
                                      key: const ValueKey('attach-option-file'),
                                      icon: Icons.description_outlined,
                                      label: '文件',
                                      onTap: () {
                                        Navigator.of(ctx).pop();
                                        _pickFiles();
                                      },
                                    ),
                                    _buildPureAttachMenuItem(
                                      p,
                                      key: const ValueKey(
                                        'attach-option-image',
                                      ),
                                      icon: Icons.image_outlined,
                                      label: '图片',
                                      onTap: () {
                                        Navigator.of(ctx).pop();
                                        _pickImages();
                                      },
                                    ),
                                    _buildPureAttachMenuItem(
                                      p,
                                      key: const ValueKey('attach-option-book'),
                                      icon: Icons.auto_stories_outlined,
                                      label: '书库',
                                      badgeCount: selectedBookCount,
                                      showChevron: true,
                                      onTap: () => setPopoverState(
                                        () => showingBooks = true,
                                      ),
                                    ),
                                  ],
                                )
                              : Column(
                                  mainAxisSize: MainAxisSize.min,
                                  crossAxisAlignment:
                                      CrossAxisAlignment.stretch,
                                  children: [
                                    Row(
                                      children: [
                                        IconButton(
                                          key: const ValueKey(
                                            'btn-book-picker-back',
                                          ),
                                          visualDensity: VisualDensity.compact,
                                          padding: EdgeInsets.zero,
                                          constraints: const BoxConstraints(
                                            minWidth: 30,
                                            minHeight: 30,
                                          ),
                                          icon: Icon(
                                            Icons.arrow_back_ios_new_rounded,
                                            size: 14,
                                            color: p.ink,
                                          ),
                                          onPressed: () => setPopoverState(
                                            () => showingBooks = false,
                                          ),
                                        ),
                                        const SizedBox(width: 2),
                                        Expanded(
                                          child: Text(
                                            '书库',
                                            style: TextStyle(
                                              fontSize: 14,
                                              fontWeight: FontWeight.w600,
                                              color: p.ink,
                                            ),
                                          ),
                                        ),
                                        if (selectedBookCount > 0)
                                          TextButton(
                                            key: const ValueKey(
                                              'btn-book-picker-clear',
                                            ),
                                            style: TextButton.styleFrom(
                                              visualDensity:
                                                  VisualDensity.compact,
                                              padding:
                                                  const EdgeInsets.symmetric(
                                                    horizontal: 6,
                                                  ),
                                              minimumSize: const Size(0, 28),
                                            ),
                                            onPressed: () {
                                              _clearBookAttachments();
                                              setPopoverState(() {});
                                            },
                                            child: const Text(
                                              '清空',
                                              style: TextStyle(fontSize: 12.5),
                                            ),
                                          ),
                                        TextButton(
                                          key: const ValueKey(
                                            'btn-book-picker-done',
                                          ),
                                          style: TextButton.styleFrom(
                                            visualDensity:
                                                VisualDensity.compact,
                                            padding: const EdgeInsets.symmetric(
                                              horizontal: 6,
                                            ),
                                            minimumSize: const Size(0, 28),
                                          ),
                                          onPressed: () =>
                                              Navigator.of(ctx).pop(),
                                          child: const Text(
                                            '完成',
                                            style: TextStyle(fontSize: 12.5),
                                          ),
                                        ),
                                      ],
                                    ),
                                    const SizedBox(height: 4),
                                    if (books.isEmpty)
                                      Padding(
                                        padding: const EdgeInsets.symmetric(
                                          vertical: 14,
                                        ),
                                        child: Row(
                                          mainAxisAlignment:
                                              MainAxisAlignment.center,
                                          children: [
                                            Text(
                                              '暂无书本',
                                              style: TextStyle(
                                                fontSize: 12.5,
                                                color: p.inkMuted,
                                              ),
                                            ),
                                            const SizedBox(width: 10),
                                            TextButton(
                                              style: TextButton.styleFrom(
                                                visualDensity:
                                                    VisualDensity.compact,
                                                padding:
                                                    const EdgeInsets.symmetric(
                                                      horizontal: 8,
                                                    ),
                                              ),
                                              onPressed: () {
                                                Navigator.of(ctx).pop();
                                                _openLibrary();
                                              },
                                              child: const Text('去导入'),
                                            ),
                                          ],
                                        ),
                                      )
                                    else
                                      Flexible(
                                        child: ListView(
                                          shrinkWrap: true,
                                          padding: EdgeInsets.zero,
                                          children: [
                                            for (final book in books)
                                              Padding(
                                                padding: const EdgeInsets.only(
                                                  bottom: 4,
                                                ),
                                                child: _buildBookPickRow(
                                                  p,
                                                  key: ValueKey(
                                                    'book-pick-item-${book.id}',
                                                  ),
                                                  title: book.title,
                                                  selected: currentSelectedIds
                                                      .contains(book.id),
                                                  isAllScope: false,
                                                  onTap: () {
                                                    _toggleBookAttachment(book);
                                                    setPopoverState(() {});
                                                  },
                                                ),
                                              ),
                                          ],
                                        ),
                                      ),
                                  ],
                                ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            );
          },
        );
      },
      transitionBuilder: (_, _, _, child) => child,
    );
  }

  /// 极简 Pure 单行引用选项：纤细图标 + 2 字标签（无副标题、无厚重底框、零黑涟漪）。
  Widget _buildPureAttachMenuItem(
    PureReadPalette p, {
    required Key key,
    required IconData icon,
    required String label,
    int badgeCount = 0,
    bool showChevron = false,
    required VoidCallback onTap,
  }) {
    return Material(
      color: Colors.transparent,
      borderRadius: BorderRadius.circular(12),
      child: InkWell(
        key: key,
        borderRadius: BorderRadius.circular(12),
        splashColor: Colors.transparent,
        hoverColor: p.ink.withValues(alpha: 0.05),
        focusColor: Colors.transparent,
        highlightColor: p.ink.withValues(alpha: 0.07),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 10),
          child: Row(
            children: [
              Icon(icon, size: 17, color: p.inkSecondary),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w500,
                    color: p.ink,
                  ),
                ),
              ),
              if (badgeCount > 0) ...[
                const SizedBox(width: 6),
                Container(
                  key: const ValueKey('attach-book-count-badge'),
                  constraints: const BoxConstraints(
                    minWidth: 18,
                    minHeight: 18,
                  ),
                  padding: const EdgeInsets.symmetric(horizontal: 5),
                  decoration: BoxDecoration(
                    color: p.ink,
                    borderRadius: BorderRadius.circular(999),
                  ),
                  alignment: Alignment.center,
                  child: Text(
                    '$badgeCount',
                    style: TextStyle(
                      fontSize: 10.5,
                      fontWeight: FontWeight.w600,
                      color: p.surface,
                    ),
                  ),
                ),
              ],
              if (showChevron) ...[
                const SizedBox(width: 2),
                Icon(
                  Icons.chevron_right_rounded,
                  size: 16,
                  color: p.inkMuted,
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildBookPickRow(
    PureReadPalette p, {
    required Key key,
    required String title,
    required bool selected,
    required bool isAllScope,
    required VoidCallback onTap,
  }) {
    return Material(
      color: selected
          ? p.accentSoft.withValues(alpha: 0.72)
          : p.surfaceSubtle.withValues(alpha: 0.52),
      borderRadius: BorderRadius.circular(12),
      child: InkWell(
        key: key,
        borderRadius: BorderRadius.circular(12),
        splashColor: Colors.transparent,
        hoverColor: Colors.transparent,
        focusColor: Colors.transparent,
        highlightColor: p.ink.withValues(alpha: 0.06),
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(12),
            border: Border.all(
              color: selected ? p.ink.withValues(alpha: 0.42) : p.border,
            ),
          ),
          child: Row(
            children: [
              Icon(
                isAllScope
                    ? Icons.library_books_outlined
                    : Icons.menu_book_rounded,
                size: 17,
                color: selected ? p.ink : p.inkSecondary,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 13.5,
                    fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                    color: p.ink,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Icon(
                selected
                    ? Icons.check_circle_rounded
                    : Icons.radio_button_unchecked_rounded,
                size: 18,
                color: selected ? p.ink : p.inkMuted,
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _submitEvidenceQuestion() async {
    final q = _inputCtrl.text.trim();
    if ((q.isEmpty && _attachments.isEmpty) || _asking) return;
    final active = widget.controller.activeModel;
    if (active == null) {
      setState(() => _errorMsg = '尚未配置 AI 模型，请先前往设置。');
      return;
    }

    final snapshotAttachments = List<QaAttachment>.unmodifiable(_attachments);
    final effectiveQuestion = q.isNotEmpty
        ? q
        : '请结合已附带的参考资料进行解析并提炼关键要点。';
    final sessionId = widget.controller.ensureActiveSessionForQuestion(
      effectiveQuestion,
    );
    final projectInstruction = widget.controller.activeProject?.instruction ?? '';
    final historySnapshot = List<QaTurn>.unmodifiable(_qaTurns);
    final cancelToken = AiCancelToken();

    setState(() {
      _asking = true;
      _activeCancelToken = cancelToken;
      _streamingQuestion = effectiveQuestion;
      _streamingAttachments = snapshotAttachments;
      _streamingAnswer = '';
      _mentionQuery = null;
      _mentionStart = -1;
      _mentionEnd = -1;
      _errorMsg = null;
      _noticeMsg = null;
    });
    _scrollToBottom();

    try {
      final apiKey = active.isCloud
          ? (await widget.controller.secrets.read() ?? '')
          : '';
      await widget.controller.qaService.askWithEvidence(
        question: effectiveQuestion,
        providerModelId: active.id,
        cloudBaseUrl: widget.controller.settings.cloudBaseUrl,
        cloudApiKey: apiKey,
        cloudModelName: widget.controller.settings.cloudModelName,
        sessionId: sessionId,
        projectInstruction: projectInstruction,
        historyTurns: historySnapshot,
        attachments: snapshotAttachments,
        cancelToken: cancelToken,
        onNotice: (notice) {
          if (mounted) setState(() => _noticeMsg = notice);
        },
        onPartial: (text) {
          if (mounted) {
            setState(() => _streamingAnswer = text);
            _scrollToBottom();
          }
        },
      );
      widget.controller.notifyDataChanged();
      if (mounted) {
        _inputCtrl.clear();
        setState(() {
          _qaTurns = widget.controller.listActiveQaTurns();
          _fastResults = null;
          _streamingQuestion = '';
          _streamingAttachments = const [];
          _streamingAnswer = '';
          // 保留用户限定的书本范围便于连续追问；一次性附带的文件与图片发完自动清理
          _attachments.removeWhere((a) => a.kind != QaAttachmentKind.book);
        });
        _scrollToBottom();
      }
    } catch (error) {
      if (mounted) {
        if (cancelToken.isCancelled) {
          setState(() {
            _qaTurns = widget.controller.listActiveQaTurns();
            _streamingQuestion = '';
            _streamingAttachments = const [];
            _streamingAnswer = '';
          });
        } else {
          setState(() => _errorMsg = '$error');
        }
      }
    } finally {
      if (mounted) {
        setState(() {
          _asking = false;
          if (_activeCancelToken == cancelToken) {
            _activeCancelToken = null;
          }
        });
      }
    }
  }

  void _stopStreamingGeneration() {
    _activeCancelToken?.cancel();
  }

  Future<void> _allowGeneralKnowledge(QaTurn turn) async {
    final active = widget.controller.activeModel;
    if (active == null) return;
    final decoded = QaAttachmentCodec.decodeQuestion(turn.question);
    final cancelToken = AiCancelToken();
    setState(() {
      _asking = true;
      _activeCancelToken = cancelToken;
      _streamingQuestion = decoded.question;
      _streamingAttachments = widget.controller.qaService.attachmentsForTurn(
        turn,
      );
      _streamingAnswer = '';
      _errorMsg = null;
    });
    try {
      final apiKey = active.isCloud
          ? (await widget.controller.secrets.read() ?? '')
          : '';
      await widget.controller.qaService.askGeneralKnowledgeSupplement(
        originalTurn: turn,
        providerModelId: active.id,
        cloudBaseUrl: widget.controller.settings.cloudBaseUrl,
        cloudApiKey: apiKey,
        cloudModelName: widget.controller.settings.cloudModelName,
        cancelToken: cancelToken,
        onPartial: (text) {
          if (mounted) setState(() => _streamingAnswer = text);
        },
      );
      if (mounted) {
        setState(() {
          _qaTurns = widget.controller.listActiveQaTurns();
          _streamingQuestion = '';
          _streamingAttachments = const [];
          _streamingAnswer = '';
        });
      }
    } catch (error) {
      if (mounted && !cancelToken.isCancelled) setState(() => _errorMsg = '$error');
    } finally {
      if (mounted) {
        setState(() {
          _asking = false;
          if (_activeCancelToken == cancelToken) {
            _activeCancelToken = null;
          }
        });
      }
    }
  }

  Future<void> _reanswerCompare(QaTurn turn, ResolvedLlmModel altModel) async {
    setState(() {
      _reansweringTurnId = turn.id;
      _reansweringPartial = '';
      _errorMsg = null;
    });
    try {
      final apiKey = altModel.isCloud
          ? (await widget.controller.secrets.read() ?? '')
          : '';
      await widget.controller.qaService.reanswerForComparison(
        originalTurn: turn,
        alternateModelId: altModel.id,
        cloudBaseUrl: widget.controller.settings.cloudBaseUrl,
        cloudApiKey: apiKey,
        cloudModelName: widget.controller.settings.cloudModelName,
        onNotice: (notice) {
          if (mounted) setState(() => _noticeMsg = notice);
        },
        onPartial: (text) {
          if (mounted) setState(() => _reansweringPartial = text);
        },
      );
      if (mounted) {
        setState(() {
          _qaTurns = widget.controller.listActiveQaTurns();
          _reansweringTurnId = null;
          _reansweringPartial = '';
        });
      }
    } catch (error) {
      if (mounted) {
        setState(() {
          _reansweringTurnId = null;
          _errorMsg = '$error';
        });
      }
    }
  }

  Future<void> _toggleVoiceInput() async {
    setState(() => _errorMsg = null);
    try {
      if (widget.controller.isRecordingVoice) {
        final text = await widget.controller.stopVoiceCaptureAndTranscribe();
        if (mounted && text.isNotEmpty) {
          _inputCtrl.text = text;
          _onInputChanged(text);
        }
      } else {
        await widget.controller.startVoiceCapture();
      }
      if (mounted) setState(() {});
    } catch (error) {
      if (mounted) setState(() => _errorMsg = '$error');
    }
  }

  void _openHit(SearchHit hit, bool isWide) {
    widget.controller.openPdfEvidence(
      PdfJumpTarget(
        bookId: hit.paragraph.bookId,
        bookTitle: hit.bookTitle,
        pdfPath: hit.bookPdfPath,
        physicalPage: hit.paragraph.physicalPage,
        logicalPage: hit.displayPage,
        pageOffset: hit.pageOffset,
        chapterId: hit.paragraph.chapterId,
        chapterTitle: hit.chapterTitle,
        paragraphId: hit.paragraph.id,
        highlightText: hit.paragraph.text,
        highlightBBoxes: hit.paragraph.bboxes,
      ),
      isWide: isWide,
    );
  }

  void _openCitation(CitationRef cite, bool isWide) {
    final book = widget.controller.db.getBook(cite.bookId);
    widget.controller.openPdfEvidence(
      PdfJumpTarget(
        bookId: cite.bookId,
        bookTitle: cite.bookTitle,
        pdfPath: cite.pdfPath,
        physicalPage: cite.physicalPage,
        logicalPage: cite.logicalPage,
        pageOffset: book?.pageOffset ?? 0,
        chapterId: cite.chapterId,
        chapterTitle: cite.chapterTitle,
        paragraphId: cite.paragraphId,
        highlightText: cite.excerpt,
        highlightBBoxes: cite.bboxes,
      ),
      isWide: isWide,
    );
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final isWide = constraints.maxWidth >= 840;
        final hasOpenTabs = widget.controller.openPdfTabs.isNotEmpty;

        if (isWide && hasOpenTabs) {
          return ResizableSplitPane(
            dividerKey: const ValueKey('workbench-split-divider'),
            initialRatio: widget.controller.settings.workbenchSplitRatio,
            defaultRatio: PureReadSettings.defaultWorkbenchSplitRatio,
            minLeftWidth: 340,
            minRightWidth: 320,
            onRatioChangeEnd: (r) => widget.controller.setWorkbenchSplitRatio(r),
            left: _buildMainColumn(
              context,
              isWide: true,
              isCenteredDesktop: false,
            ),
            right: _buildDesktopMultiTabPdfPane(context),
          );
        }
        return _buildMainColumn(
          context,
          isWide: isWide,
          isCenteredDesktop: constraints.maxWidth >= 680,
          constrainContentWidth: true,
        );
      },
    );
  }

  Widget _buildDesktopMultiTabPdfPane(BuildContext context) {
    final p = PureReadPalette.of(context);
    final tabs = widget.controller.openPdfTabs;
    final activeIdx = widget.controller.activePdfTabIndex.clamp(
      0,
      tabs.length - 1,
    );
    final active = tabs[activeIdx];

    return Column(
      key: const ValueKey('desktop-pdf-split-pane'),
      children: [
        Container(
          height: 40,
          padding: const EdgeInsets.symmetric(horizontal: 8),
          decoration: BoxDecoration(
            color: p.surfaceSubtle,
            border: Border(bottom: BorderSide(color: p.border)),
          ),
          child: ListView.separated(
            scrollDirection: Axis.horizontal,
            itemCount: tabs.length,
            separatorBuilder: (_, _) => const SizedBox(width: 6),
            itemBuilder: (ctx, idx) {
              final tab = tabs[idx];
              final selected = idx == activeIdx;
              return Center(
                child: GestureDetector(
                  key: ValueKey('pdf-tab-${tab.bookId}'),
                  onTap: () => widget.controller.selectPdfTab(idx),
                  child: Container(
                    height: 30,
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                    decoration: BoxDecoration(
                      color: selected ? p.surface : Colors.transparent,
                      borderRadius: BorderRadius.circular(8),
                      border: selected
                          ? Border.all(color: p.borderStrong)
                          : null,
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 160),
                          child: Text(
                            '${tab.bookTitle} · P.${tab.logicalPage > 0 ? tab.logicalPage : tab.physicalPage}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: selected
                                  ? FontWeight.w600
                                  : FontWeight.w400,
                              color: selected ? p.ink : p.inkMuted,
                            ),
                          ),
                        ),
                        const SizedBox(width: 6),
                        InkWell(
                          onTap: () => widget.controller.closePdfTab(idx),
                          child: Icon(
                            Icons.close_rounded,
                            size: 14,
                            color: p.inkMuted,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              );
            },
          ),
        ),
        Expanded(
          child: PdfEvidenceViewer(
            controller: widget.controller,
            target: active,
            onClose: () => widget.controller.closePdfTab(activeIdx),
          ),
        ),
      ],
    );
  }

  /// 极简顶部单行栏：
  /// - 左侧：自由对话态完全留白；有后台提炼或处于「对话项目」内时显示轻巧透明玻璃胶囊
  /// - 右侧：三个统一「透明玻璃小圆圈」（新建/对话项目 `+`、文库书本、设置）
  Widget _buildMinimalTopBar(BuildContext context, PureReadPalette p) {
    final activeProj = widget.controller.activeProject;
    final bgExtraction = widget.controller.knowledgeExtraction;
    final tsOnline = widget.controller.tsnet.isOnline;

    return SizedBox(
      key: const ValueKey('workbench-top-bar'),
      height: 54,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14),
        child: Row(
          children: [
            if (widget.showBackButton) ...[
              LiquidGlassCircleButton(
                key: const ValueKey('btn-ai-back'),
                size: 38,
                iconSize: 16,
                icon: Icons.arrow_back_ios_new_rounded,
                semanticLabel: '返回阅读库',
                tooltip: '返回阅读库',
                onTap: _openLibrary,
              ),
              const SizedBox(width: 10),
            ],
            Expanded(
              child: (activeProj == null && bgExtraction == null)
                  ? const SizedBox.shrink()
                  : Row(
                      children: [
                        if (activeProj != null)
                          Flexible(
                            child: LiquidGlassPillButton(
                              key: const ValueKey('active-project-pill'),
                              height: 36,
                              padding: const EdgeInsets.only(
                                left: 11,
                                right: 6,
                              ),
                              semanticLabel: '当前项目 ${activeProj.name}',
                              onTap: _openProjectsSheet,
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Icon(
                                    Icons.folder_outlined,
                                    size: 15,
                                    color: p.inkSecondary,
                                  ),
                                  const SizedBox(width: 6),
                                  Flexible(
                                    child: Text(
                                      activeProj.name,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 13,
                                        fontWeight: FontWeight.w600,
                                        color: p.ink,
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 4),
                                  GestureDetector(
                                    key: const ValueKey('btn-exit-project'),
                                    behavior: HitTestBehavior.opaque,
                                    onTap: () {
                                      widget.controller.startNewChat(
                                        clearProject: true,
                                      );
                                      setState(() {
                                        _fastResults = null;
                                        _errorMsg = null;
                                        _noticeMsg = null;
                                      });
                                    },
                                    child: Padding(
                                      padding: const EdgeInsets.all(4),
                                      child: Icon(
                                        Icons.close_rounded,
                                        size: 14,
                                        color: p.inkMuted,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        if (activeProj != null && bgExtraction != null)
                          const SizedBox(width: 8),
                        if (bgExtraction != null)
                          Flexible(
                            child: Tooltip(
                              message:
                                  '后台正在提炼《${bgExtraction.bookTitle}》，点击查看进度',
                              child: LiquidGlassPillButton(
                                key: const ValueKey('home-bg-extraction-pill'),
                                height: 34,
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 10,
                                ),
                                semanticLabel: '后台提炼进度',
                                onTap: () {
                                  if (widget.onOpenBookInLibrary != null) {
                                    widget.onOpenBookInLibrary!(
                                      bgExtraction.bookId,
                                    );
                                  } else {
                                    _openLibrary();
                                  }
                                },
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    LdrsOrbit(size: 13, color: p.ink),
                                    const SizedBox(width: 6),
                                    Flexible(
                                      child: Text(
                                        bgExtraction.cancelling
                                            ? '停止中'
                                            : (bgExtraction.isBatch
                                                  ? '提炼中 ${bgExtraction.completed}/${bgExtraction.total}'
                                                  : '提炼中'),
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: 12,
                                          fontWeight: FontWeight.w600,
                                          color: p.ink,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                      ],
                    ),
            ),
            const SizedBox(width: 8),
            LiquidGlassCircleButton(
              key: const ValueKey('btn-chat-projects'),
              size: 38,
              iconSize: 20,
              icon: Icons.add_rounded,
              semanticLabel: '对话与项目',
              tooltip: '新建与对话项目',
              onTap: _openProjectsSheet,
            ),
            const SizedBox(width: 9),
            LiquidGlassCircleButton(
              key: const ValueKey('btn-open-library'),
              size: 38,
              iconSize: 18,
              icon: Icons.auto_stories_outlined,
              semanticLabel: '文库',
              tooltip: '文库',
              onTap: _openLibrary,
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
      ),
    );
  }

  String _formatRelativeTime(DateTime dt) {
    final local = dt.toLocal();
    final diff = DateTime.now().difference(local);
    if (diff.inMinutes < 1) return '刚刚';
    if (diff.inMinutes < 60) return '${diff.inMinutes}分钟前';
    if (diff.inHours < 24) {
      final hh = local.hour.toString().padLeft(2, '0');
      final mm = local.minute.toString().padLeft(2, '0');
      return '$hh:$mm';
    }
    return '${local.month}/${local.day}';
  }

  /// 点击右上角 `+` 透明玻璃小圆圈：弹出简洁版 ChatGPT 风格「对话与项目」浮层。
  Future<void> _openProjectsSheet() async {
    FocusScope.of(context).unfocus();
    final p = PureReadPalette.of(context);

    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      barrierColor: Colors.black.withValues(alpha: 0.20),
      builder: (sheetCtx) {
        return StatefulBuilder(
          builder: (ctx, setSheetState) {
            final projects = widget.controller.listChatProjects();
            final activeProjId = widget.controller.activeProjectId;
            final activeSessId = widget.controller.activeSessionId;
            final sessions = widget.controller.listChatSessions(
              projectId: activeProjId ?? '',
            );
            final allBooks = widget.controller.db.listBooks(
      space: LibrarySpace.professional,
    );
            final bookTitleMap = {for (final b in allBooks) b.id: b.title};

            return SafeArea(
              top: false,
              child: Center(
                widthFactor: 1,
                heightFactor: 1,
                child: ConstrainedBox(
                  constraints: BoxConstraints(
                    maxWidth: 440,
                    maxHeight: MediaQuery.of(ctx).size.height * 0.74,
                  ),
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
                    child: LiquidGlassSurface(
                      key: const ValueKey('chat-projects-sheet'),
                      tier: LiquidGlassTier.prominent,
                      enableShaderRefraction: false,
                      borderRadius: BorderRadius.circular(24),
                      tintOverride: p.surface.withValues(alpha: 0.96),
                      padding: const EdgeInsets.fromLTRB(16, 10, 16, 16),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Center(
                            child: Container(
                              width: 36,
                              height: 4,
                              margin: const EdgeInsets.only(bottom: 12),
                              decoration: BoxDecoration(
                                color: p.borderStrong,
                                borderRadius: BorderRadius.circular(999),
                              ),
                            ),
                          ),
                          // 顶部双快捷操作：新对话 / 新建项目
                          Row(
                            children: [
                              Expanded(
                                child: FilledButton.icon(
                                  key: const ValueKey('btn-new-chat'),
                                  onPressed: () {
                                    widget.controller.startNewChat();
                                    setState(() {
                                      _fastResults = null;
                                      _errorMsg = null;
                                      _noticeMsg = null;
                                    });
                                    Navigator.of(ctx).pop();
                                  },
                                  style: FilledButton.styleFrom(
                                    minimumSize: const Size(0, 40),
                                    shape: RoundedRectangleBorder(
                                      borderRadius: BorderRadius.circular(13),
                                    ),
                                  ),
                                  icon: const Icon(Icons.edit_outlined, size: 16),
                                  label: const Text(
                                    '新对话',
                                    style: TextStyle(fontSize: 13),
                                  ),
                                ),
                              ),
                              const SizedBox(width: 10),
                              Expanded(
                                child: OutlinedButton.icon(
                                  key: const ValueKey('btn-new-project'),
                                  onPressed: () async {
                                    final created = await _openProjectEditorDialog();
                                    if (created && ctx.mounted) {
                                      Navigator.of(ctx).pop();
                                    }
                                  },
                                  style: OutlinedButton.styleFrom(
                                    minimumSize: const Size(0, 40),
                                    shape: RoundedRectangleBorder(
                                      borderRadius: BorderRadius.circular(13),
                                    ),
                                  ),
                                  icon: const Icon(
                                    Icons.create_new_folder_outlined,
                                    size: 16,
                                  ),
                                  label: const Text(
                                    '新建项目',
                                    style: TextStyle(fontSize: 13),
                                  ),
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 14),
                          Flexible(
                            child: ListView(
                              shrinkWrap: true,
                              children: [
                                // 对话项目区
                                Row(
                                  children: [
                                    Text(
                                      '对话项目',
                                      style: TextStyle(
                                        fontSize: 12,
                                        fontWeight: FontWeight.w600,
                                        color: p.inkMuted,
                                      ),
                                    ),
                                    const Spacer(),
                                    if (activeProjId != null)
                                      TextButton(
                                        key: const ValueKey('btn-sheet-exit-project'),
                                        style: TextButton.styleFrom(
                                          visualDensity: VisualDensity.compact,
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 8,
                                          ),
                                          minimumSize: const Size(0, 26),
                                        ),
                                        onPressed: () {
                                          widget.controller.startNewChat(
                                            clearProject: true,
                                          );
                                          setSheetState(() {});
                                        },
                                        child: const Text(
                                          '回到自由对话',
                                          style: TextStyle(fontSize: 12),
                                        ),
                                      ),
                                  ],
                                ),
                                const SizedBox(height: 6),
                                if (projects.isEmpty)
                                  Container(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 12,
                                      vertical: 12,
                                    ),
                                    decoration: BoxDecoration(
                                      color: p.surfaceSubtle.withValues(alpha: 0.5),
                                      borderRadius: BorderRadius.circular(13),
                                    ),
                                    child: Text(
                                      '按主题或书本归类对话，点「新建项目」即可创建。',
                                      style: TextStyle(
                                        fontSize: 12.5,
                                        color: p.inkMuted,
                                      ),
                                    ),
                                  )
                                else
                                  for (final proj in projects) ...[
                                    _buildProjectRow(
                                      p,
                                      project: proj,
                                      selected: proj.id == activeProjId,
                                      sessionCount: widget.controller.db
                                          .countSessionsInProject(proj.id),
                                      validBookCount: proj.bookIds
                                          .where(bookTitleMap.containsKey)
                                          .length,
                                      onTap: () {
                                        widget.controller.selectChatProject(proj.id);
                                        setState(() {
                                          _fastResults = null;
                                          _errorMsg = null;
                                          _noticeMsg = null;
                                        });
                                        Navigator.of(ctx).pop();
                                      },
                                      onEdit: () async {
                                        final updated = await _openProjectEditorDialog(
                                          editing: proj,
                                        );
                                        if (updated && ctx.mounted) {
                                          setSheetState(() {});
                                        }
                                      },
                                      onDelete: () async {
                                        final ok = await _confirmDeleteDialog(
                                          title: '删除项目',
                                          message:
                                              '确定删除「${proj.name}」及其中的对话记录吗？关联的书本不会受影响。',
                                        );
                                        if (ok) {
                                          widget.controller.deleteChatProject(
                                            proj.id,
                                          );
                                          if (ctx.mounted) setSheetState(() {});
                                        }
                                      },
                                    ),
                                    const SizedBox(height: 6),
                                  ],

                                // 最近对话区
                                if (sessions.isNotEmpty) ...[
                                  const SizedBox(height: 10),
                                  Text(
                                    activeProjId != null ? '项目内对话' : '最近对话',
                                    style: TextStyle(
                                      fontSize: 12,
                                      fontWeight: FontWeight.w600,
                                      color: p.inkMuted,
                                    ),
                                  ),
                                  const SizedBox(height: 6),
                                  for (final sess in sessions) ...[
                                    _buildSessionRow(
                                      p,
                                      session: sess,
                                      selected: sess.id == activeSessId,
                                      onTap: () {
                                        widget.controller.selectChatSession(sess.id);
                                        setState(() {
                                          _fastResults = null;
                                          _errorMsg = null;
                                          _noticeMsg = null;
                                        });
                                        Navigator.of(ctx).pop();
                                      },
                                      onDelete: () {
                                        widget.controller.deleteChatSession(sess.id);
                                        setSheetState(() {});
                                      },
                                    ),
                                    const SizedBox(height: 5),
                                  ],
                                ],
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            );
          },
        );
      },
    );
  }

  Widget _buildProjectRow(
    PureReadPalette p, {
    required ChatProject project,
    required bool selected,
    required int sessionCount,
    required int validBookCount,
    required VoidCallback onTap,
    required VoidCallback onEdit,
    required VoidCallback onDelete,
  }) {
    final parts = <String>[
      if (validBookCount > 0) '$validBookCount 本书',
      if (sessionCount > 0) '$sessionCount 条对话',
    ];
    final subtitle = parts.isEmpty ? '空项目' : parts.join(' · ');

    return Material(
      color: selected
          ? p.accentSoft.withValues(alpha: 0.78)
          : p.surfaceSubtle.withValues(alpha: 0.56),
      borderRadius: BorderRadius.circular(13),
      child: InkWell(
        key: ValueKey('project-item-${project.id}'),
        borderRadius: BorderRadius.circular(13),
        splashColor: Colors.transparent,
        highlightColor: p.ink.withValues(alpha: 0.06),
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.fromLTRB(12, 9, 4, 9),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(13),
            border: Border.all(
              color: selected ? p.ink.withValues(alpha: 0.36) : p.border,
            ),
          ),
          child: Row(
            children: [
              Icon(
                selected ? Icons.folder_rounded : Icons.folder_outlined,
                size: 18,
                color: selected ? p.ink : p.inkSecondary,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      project.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w600,
                        color: p.ink,
                      ),
                    ),
                    Text(
                      subtitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 11.5, color: p.inkMuted),
                    ),
                  ],
                ),
              ),
              PopupMenuButton<String>(
                tooltip: '项目操作',
                padding: EdgeInsets.zero,
                onSelected: (act) {
                  if (act == 'edit') onEdit();
                  if (act == 'delete') onDelete();
                },
                itemBuilder: (_) => const [
                  PopupMenuItem(value: 'edit', child: Text('编辑项目')),
                  PopupMenuItem(value: 'delete', child: Text('删除项目')),
                ],
                child: Padding(
                  padding: const EdgeInsets.all(6),
                  child: Icon(
                    Icons.more_horiz_rounded,
                    size: 17,
                    color: p.inkMuted,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildSessionRow(
    PureReadPalette p, {
    required ChatSession session,
    required bool selected,
    required VoidCallback onTap,
    required VoidCallback onDelete,
  }) {
    return Material(
      color: selected
          ? p.accentSoft.withValues(alpha: 0.65)
          : p.surfaceSubtle.withValues(alpha: 0.40),
      borderRadius: BorderRadius.circular(11),
      child: InkWell(
        key: ValueKey('session-item-${session.id}'),
        borderRadius: BorderRadius.circular(11),
        splashColor: Colors.transparent,
        highlightColor: p.ink.withValues(alpha: 0.05),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(11, 8, 6, 8),
          child: Row(
            children: [
              Icon(
                Icons.chat_bubble_outline_rounded,
                size: 14,
                color: selected ? p.ink : p.inkMuted,
              ),
              const SizedBox(width: 9),
              Expanded(
                child: Text(
                  session.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
                    color: p.ink,
                  ),
                ),
              ),
              const SizedBox(width: 6),
              Text(
                _formatRelativeTime(session.updatedAt),
                style: TextStyle(fontSize: 11, color: p.inkMuted),
              ),
              const SizedBox(width: 2),
              InkWell(
                key: ValueKey('btn-delete-session-${session.id}'),
                borderRadius: BorderRadius.circular(999),
                onTap: onDelete,
                child: Padding(
                  padding: const EdgeInsets.all(4),
                  child: Icon(
                    Icons.close_rounded,
                    size: 14,
                    color: p.inkMuted,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<bool> _openProjectEditorDialog({ChatProject? editing}) async {
    final books = widget.controller.db.listBooks(
      space: LibrarySpace.professional,
    );
    final result = await showDialog<
      ({String name, String instruction, List<String> bookIds})
    >(
      context: context,
      builder: (_) => _ChatProjectEditorDialog(
        editing: editing,
        books: books,
      ),
    );
    if (result == null || result.name.isEmpty || !mounted) return false;
    if (editing == null) {
      widget.controller.createChatProject(
        name: result.name,
        instruction: result.instruction,
        bookIds: result.bookIds,
      );
    } else {
      widget.controller.updateChatProject(
        editing.copyWith(
          name: result.name,
          instruction: result.instruction,
          bookIds: result.bookIds,
        ),
      );
      if (widget.controller.activeProjectId == editing.id) {
        _syncProjectBooksIfNeeded(force: true);
      }
    }
    setState(() {
      _fastResults = null;
      _errorMsg = null;
      _noticeMsg = null;
    });
    return true;
  }

  Future<bool> _confirmDeleteDialog({
    required String title,
    required String message,
  }) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(title),
        content: Text(message, style: const TextStyle(fontSize: 13.5, height: 1.5)),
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
    return ok == true;
  }

  Widget _buildMainColumn(
    BuildContext context, {
    required bool isWide,
    required bool isCenteredDesktop,
    bool constrainContentWidth = false,
  }) {
    final p = PureReadPalette.of(context);
    final availableModels = widget.controller.availableModels;
    final activeModel = widget.controller.activeModel;
    final hasScopedBooks = _selectedBookIds.isNotEmpty;
    final hasSearchQuery =
        _stripTrailingMentionToken(_inputCtrl.text).trim().characters.length >=
        2;
    final showFastResults =
        hasScopedBooks && hasSearchQuery && _fastResults != null;
    final isBlankHome = !showFastResults && _qaTurns.isEmpty && !_asking;

    Widget wrapContentWidth(Widget child) {
      if (!constrainContentWidth) return child;
      return Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 820),
          child: child,
        ),
      );
    }

    // 通过状态级 GlobalKey 固定输入框子树，确保空态 <-> 实时检索 <-> 对话流
    // 任意切换时复用同一 EditableTextState，绝不失焦断输入。
    final composerSection = KeyedSubtree(
      key: _composerSlotKey,
      child: Padding(
        padding: EdgeInsets.fromLTRB(
          16,
          6,
          16,
          isCenteredDesktop && isBlankHome ? 0 : 12,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (_errorMsg != null) _buildInlineErrorBanner(p),
            if (_noticeMsg != null && !_asking) _buildInlineNoticeBanner(p),
            if (_mentionQuery != null) _buildMentionBookPicker(p),
            _buildUnifiedComposerCard(
              context,
              p,
              availableModels: availableModels,
              activeModel: activeModel,
            ),
          ],
        ),
      ),
    );

    return Column(
      children: [
        _buildMinimalTopBar(context, p),
        if (isBlankHome && isCenteredDesktop)
          Expanded(
            child: Center(
              child: SingleChildScrollView(
                padding: const EdgeInsets.only(bottom: 48),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 680),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      _buildHeroGreeting(context, p),
                      const SizedBox(height: 28),
                      composerSection,
                    ],
                  ),
                ),
              ),
            ),
          )
        else ...[
          Expanded(
            child: isBlankHome
                ? Center(
                    child: SingleChildScrollView(
                      padding: const EdgeInsets.symmetric(horizontal: 28),
                      child: _buildHeroGreeting(context, p),
                    ),
                  )
                : wrapContentWidth(
                    ListView(
                      controller: _chatScrollCtrl,
                      padding: const EdgeInsets.fromLTRB(16, 6, 16, 16),
                      children: [
                        // 仅当已艾特/引用书本时才显示实时原文匹配结果（双端一致）
                        if (showFastResults) ...[
                          _buildFastResultsHeader(p),
                          const SizedBox(height: 8),
                          if (_fastResults!.hits.isEmpty)
                            Container(
                              padding: const EdgeInsets.all(14),
                              decoration: BoxDecoration(
                                color: p.surface,
                                borderRadius: BorderRadius.circular(14),
                                border: Border.all(color: p.border),
                              ),
                              child: Text(
                                '未找到匹配原文，可直接发送提问',
                                style: TextStyle(fontSize: 13, color: p.inkMuted),
                              ),
                            )
                          else
                            for (final hit in _fastResults!.hits.take(20))
                              _buildFastHitCard(p, hit, isWide),
                          const SizedBox(height: 12),
                        ],

                        // 问答记录流
                        if (_qaTurns.isNotEmpty || _asking) ...[
                          for (final turn in _qaTurns)
                            _buildQaTurnCard(p, turn, availableModels, isWide),
                          if (_asking && _streamingQuestion.isNotEmpty)
                            _buildStreamingTurnCard(p),
                        ],
                      ],
                    ),
                  ),
          ),
          wrapContentWidth(composerSection),
        ],
      ],
    );
  }

  /// 极简 AI 首页主体：
  /// - 自由态：精致圆角软件图标 + 一句克制温暖的鼓励语
  /// - 项目态：透明玻璃文件夹图标 + 项目名称 + 可选一句项目说明
  Widget _buildHeroGreeting(BuildContext context, PureReadPalette p) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final activeProj = widget.controller.activeProject;

    if (activeProj != null) {
      return Column(
        key: const ValueKey('home-hero-greeting'),
        mainAxisSize: MainAxisSize.min,
        children: [
          LiquidGlassSurface(
            tier: LiquidGlassTier.standard,
            enableShaderRefraction: false,
            width: 54,
            height: 54,
            borderRadius: BorderRadius.circular(18),
            child: Center(
              child: Icon(Icons.folder_outlined, size: 26, color: p.ink),
            ),
          ),
          const SizedBox(height: 14),
          Text(
            activeProj.name,
            key: const ValueKey('home-greeting-text'),
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: 20,
              fontWeight: FontWeight.w600,
              letterSpacing: -0.2,
              height: 1.35,
              color: p.ink,
            ),
          ),
          if (activeProj.instruction.isNotEmpty) ...[
            const SizedBox(height: 6),
            Text(
              activeProj.instruction,
              textAlign: TextAlign.center,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 13,
                color: p.inkMuted,
                height: 1.45,
              ),
            ),
          ],
        ],
      );
    }

    return Column(
      key: const ValueKey('home-hero-greeting'),
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          key: const ValueKey('home-app-icon'),
          width: 54,
          height: 54,
          decoration: BoxDecoration(
            color: Colors.white,
            borderRadius: BorderRadius.circular(15),
            border: Border.all(
              color: isDark
                  ? Colors.white.withValues(alpha: 0.14)
                  : p.border.withValues(alpha: 0.9),
            ),
            boxShadow: [
              BoxShadow(
                color: p.glassShadow.withValues(alpha: isDark ? 0.36 : 0.10),
                blurRadius: 18,
                offset: const Offset(0, 6),
              ),
            ],
          ),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(14),
            child: Image.asset(
              'assets/icon/app_icon.png',
              width: 54,
              height: 54,
              fit: BoxFit.cover,
              filterQuality: FilterQuality.high,
              isAntiAlias: true,
              errorBuilder: (_, _, _) => Container(
                color: p.surface,
                alignment: Alignment.center,
                child: Icon(
                  Icons.auto_stories_rounded,
                  size: 26,
                  color: p.ink,
                ),
              ),
            ),
          ),
        ),
        const SizedBox(height: 16),
        Text(
          _greetingLine,
          key: const ValueKey('home-greeting-text'),
          textAlign: TextAlign.center,
          style: TextStyle(
            fontSize: 20,
            fontWeight: FontWeight.w600,
            letterSpacing: -0.2,
            height: 1.35,
            color: p.ink,
          ),
        ),
      ],
    );
  }

  Widget _buildInlineErrorBanner(PureReadPalette p) {
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: p.dangerBg,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        children: [
          Icon(Icons.error_outline_rounded, size: 15, color: p.dangerInk),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              _errorMsg!,
              style: TextStyle(fontSize: 12.5, color: p.dangerInk),
            ),
          ),
          InkWell(
            onTap: () => setState(() => _errorMsg = null),
            child: Icon(Icons.close_rounded, size: 15, color: p.dangerInk),
          ),
        ],
      ),
    );
  }

  Widget _buildInlineNoticeBanner(PureReadPalette p) {
    return Container(
      key: const ValueKey('workbench-vision-notice'),
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: p.reviewBg,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: p.amberBorder.withValues(alpha: 0.35)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 1),
            child: Icon(
              Icons.info_outline_rounded,
              size: 15,
              color: p.amberInk,
            ),
          ),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              _noticeMsg!,
              style: TextStyle(fontSize: 12, color: p.amberInk),
            ),
          ),
          InkWell(
            onTap: () => setState(() => _noticeMsg = null),
            child: Icon(Icons.close_rounded, size: 15, color: p.amberInk),
          ),
        ],
      ),
    );
  }

  /// 输入 `@` 触发的极简书本提及候选浮层（桌面端与移动端一致）。
  Widget _buildMentionBookPicker(PureReadPalette p) {
    final query = (_mentionQuery ?? '').trim().toLowerCase();
    final allBooks = widget.controller.db.listBooks(
      space: LibrarySpace.professional,
    );
    final matchedBooks = query.isEmpty
        ? allBooks
        : allBooks
              .where((b) => b.title.toLowerCase().contains(query))
              .toList(growable: false);
    final selectedIds = _selectedBookIds.toSet();

    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: LiquidGlassSurface(
        key: const ValueKey('mention-book-picker'),
        tier: LiquidGlassTier.prominent,
        enableShaderRefraction: false,
        borderRadius: BorderRadius.circular(16),
        tintOverride: p.surface.withValues(alpha: 0.96),
        padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Text(
                  '@ 引用书本',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: p.inkSecondary,
                  ),
                ),
                const Spacer(),
                InkWell(
                  borderRadius: BorderRadius.circular(999),
                  onTap: () => setState(() {
                    _mentionQuery = null;
                    _mentionStart = -1;
                    _mentionEnd = -1;
                  }),
                  child: Padding(
                    padding: const EdgeInsets.all(2),
                    child: Icon(Icons.close_rounded, size: 15, color: p.inkMuted),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            if (allBooks.isEmpty)
              Row(
                children: [
                  Text(
                    '暂无书本',
                    style: TextStyle(fontSize: 12.5, color: p.inkMuted),
                  ),
                  const SizedBox(width: 8),
                  TextButton(
                    style: TextButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                    ),
                    onPressed: () {
                      setState(() {
                        _mentionQuery = null;
                        _mentionStart = -1;
                        _mentionEnd = -1;
                      });
                      _openLibrary();
                    },
                    child: const Text('去导入'),
                  ),
                ],
              )
            else if (matchedBooks.isEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 6),
                child: Text(
                  '未找到匹配书本',
                  style: TextStyle(fontSize: 12.5, color: p.inkMuted),
                ),
              )
            else
              ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 168),
                child: ListView.separated(
                  shrinkWrap: true,
                  itemCount: matchedBooks.length,
                  separatorBuilder: (_, _) => const SizedBox(height: 4),
                  itemBuilder: (_, idx) {
                    final book = matchedBooks[idx];
                    final selected = selectedIds.contains(book.id);
                    return _buildBookPickRow(
                      p,
                      key: ValueKey('mention-book-item-${book.id}'),
                      title: book.title,
                      selected: selected,
                      isAllScope: false,
                      onTap: () => _selectMentionedBook(book),
                    );
                  },
                ),
              ),
          ],
        ),
      ),
    );
  }

  /// 一体化现代输入卡片：
  /// - 顶部（按需展开）：已引用书本 / 文件 / 图片缩略图 chips
  /// - 中部：多行自适应输入框
  /// - 底部工具栏：左 `[+] [模型选择胶囊]`，右 `[语音] [发送]`
  Widget _buildUnifiedComposerCard(
    BuildContext context,
    PureReadPalette p, {
    required List<ResolvedLlmModel> availableModels,
    required ResolvedLlmModel? activeModel,
  }) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final showVisionHint =
        _hasImageAttachment &&
        activeModel != null &&
        !LlmProviderRouter.likelySupportsVision(
          providerModelId: activeModel.id,
          cloudModelName: widget.controller.settings.cloudModelName,
        );
    final canSubmit =
        !_asking &&
        (_inputCtrl.text.trim().isNotEmpty || _attachments.isNotEmpty);

    return AnimatedScale(
      scale: _focusNode.hasFocus ? 1.004 : 1.0,
      duration: const Duration(milliseconds: 200),
      curve: Curves.easeOutCubic,
      child: LiquidGlassSurface(
        key: const ValueKey('search-composer-pod'),
        tier: LiquidGlassTier.standard,
        enableShaderRefraction: false,
        borderRadius: BorderRadius.circular(22),
        highlightSpot: _focusNode.hasFocus ? const Offset(0.30, 0.08) : null,
        padding: EdgeInsets.zero,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // 1. 顶部附件栏（仅当有已引用项或正在读取时展开）
            if (_attachments.isNotEmpty || _loadingAttachment)
              Padding(
                key: const ValueKey('composer-attachments-bar'),
                padding: const EdgeInsets.fromLTRB(12, 10, 12, 2),
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: [
                      for (final att in _attachments)
                        Padding(
                          padding: const EdgeInsets.only(right: 6),
                          child: _buildAttachmentChip(
                            p,
                            att,
                            removable: true,
                          ),
                        ),
                      if (_loadingAttachment)
                        Container(
                          height: 30,
                          padding: const EdgeInsets.symmetric(horizontal: 10),
                          decoration: BoxDecoration(
                            color: p.surfaceSubtle,
                            borderRadius: BorderRadius.circular(10),
                            border: Border.all(color: p.border),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              LdrsOrbit(size: 13, color: p.inkSecondary),
                              const SizedBox(width: 6),
                              Text(
                                '读取中…',
                                style: TextStyle(
                                  fontSize: 11.5,
                                  color: p.inkSecondary,
                                ),
                              ),
                            ],
                          ),
                        ),
                    ],
                  ),
                ),
              ),

            // 2. 中部多行输入框
            Padding(
              padding: EdgeInsets.fromLTRB(
                14,
                (_attachments.isNotEmpty || _loadingAttachment) ? 4 : 10,
                10,
                4,
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  Expanded(
                    child: TextField(
                      key: const ValueKey('search-main-input'),
                      controller: _inputCtrl,
                      focusNode: _focusNode,
                      minLines: 1,
                      maxLines: 4,
                      textInputAction: TextInputAction.send,
                      style: TextStyle(
                        fontSize: 14.5,
                        color: p.ink,
                        height: 1.45,
                      ),
                      decoration: InputDecoration(
                        hintText: _selectedBookIds.isNotEmpty
                            ? '在所选书本中提问或搜索…'
                            : '问点什么…',
                        hintStyle: TextStyle(
                          fontSize: 14,
                          color: p.inkMuted,
                        ),
                        border: InputBorder.none,
                        enabledBorder: InputBorder.none,
                        focusedBorder: InputBorder.none,
                        filled: false,
                        isDense: true,
                        contentPadding: const EdgeInsets.symmetric(vertical: 6),
                      ),
                      onChanged: _onInputChanged,
                      onSubmitted: (_) => _submitEvidenceQuestion(),
                    ),
                  ),
                  if (_inputCtrl.text.isNotEmpty)
                    IconButton(
                      tooltip: '清空',
                      visualDensity: VisualDensity.compact,
                      padding: EdgeInsets.zero,
                      constraints: const BoxConstraints(
                        minWidth: 28,
                        minHeight: 28,
                      ),
                      icon: Icon(
                        Icons.close_rounded,
                        size: 16,
                        color: p.inkMuted,
                      ),
                      onPressed: () {
                        _inputCtrl.clear();
                        _onInputChanged('');
                      },
                    ),
                ],
              ),
            ),

            // 2.5 纯文本模型附带图片时的极简提示
            if (showVisionHint)
              Padding(
                key: const ValueKey('composer-vision-hint'),
                padding: const EdgeInsets.fromLTRB(12, 0, 12, 4),
                child: Row(
                  children: [
                    Icon(
                      Icons.visibility_off_outlined,
                      size: 13,
                      color: p.amberInk,
                    ),
                    const SizedBox(width: 5),
                    Expanded(
                      child: Text(
                        '${activeModel.label} 暂不支持识图，发送时将自动提示',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 11, color: p.amberInk),
                      ),
                    ),
                  ],
                ),
              ),

            // 3. 框内底部工具栏（左：`+` 引用按钮 + 内置模型选择胶囊；右：语音 + 发送）
            Padding(
              key: const ValueKey('composer-toolbar'),
              padding: const EdgeInsets.fromLTRB(10, 4, 10, 10),
              child: Row(
                children: [
                  Expanded(
                    child: Row(
                      children: [
                        _buildAttachPlusButton(p, isDark: isDark),
                        const SizedBox(width: 8),
                        Flexible(
                          child: _buildModelCapsule(
                            p,
                            availableModels,
                            activeModel,
                            isDark: isDark,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 8),
                  IconButton(
                    key: const ValueKey('btn-search-voice'),
                    tooltip: '语音输入',
                    visualDensity: VisualDensity.compact,
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(
                      minWidth: 34,
                      minHeight: 34,
                    ),
                    onPressed: widget.controller.isTranscribingVoice
                        ? null
                        : _toggleVoiceInput,
                    icon: widget.controller.isRecordingVoice
                        ? LdrsWaveform(
                            size: 16,
                            color: p.dangerInk,
                            active: true,
                          )
                        : Icon(
                            Icons.mic_none_rounded,
                            size: 19,
                            color: p.inkSecondary,
                          ),
                  ),
                  const SizedBox(width: 4),
                  Tooltip(
                    message: _asking ? '停止生成' : '发送',
                    child: SpringTactileSurface(
                      borderRadius: BorderRadius.circular(12),
                      pressedScale: 0.94,
                      onTap: _asking
                          ? _stopStreamingGeneration
                          : (canSubmit ? _submitEvidenceQuestion : null),
                      child: DistortionWaveBurst(
                        borderRadius: BorderRadius.circular(12),
                        child: LiquidPrimaryButton(
                          key: const ValueKey('btn-ask-evidence'),
                          onPressed: _asking
                              ? _stopStreamingGeneration
                              : (canSubmit ? _submitEvidenceQuestion : null),
                          borderRadius: BorderRadius.circular(12),
                          minHeight: 34,
                          padding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 7,
                          ),
                          child: _asking
                              ? Icon(
                                  Icons.stop_rounded,
                                  size: 17,
                                  color: isDark
                                      ? const Color(0xFF080B12)
                                      : Colors.white,
                                )
                              : const Icon(
                                  Icons.arrow_upward_rounded,
                                  size: 18,
                                ),
                        ),
                      ),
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

  /// 输入框左下角 `+` 号引用按钮。
  Widget _buildAttachPlusButton(PureReadPalette p, {required bool isDark}) {
    final count = _attachments.length;
    final highlighted = count > 0;
    return KeyedSubtree(
      key: _attachBtnKey,
      child: SpringTactileSurface(
        key: const ValueKey('btn-composer-attach'),
        borderRadius: BorderRadius.circular(11),
        pressedScale: 0.92,
        onTap: _openAttachMenu,
        child: Tooltip(
          message: '引用',
          child: Container(
            height: 32,
            padding: EdgeInsets.symmetric(horizontal: highlighted ? 8 : 0),
            constraints: const BoxConstraints(minWidth: 32),
            decoration: BoxDecoration(
              color: highlighted
                  ? p.ink.withValues(alpha: isDark ? 0.16 : 0.09)
                  : p.surfaceSubtle.withValues(alpha: isDark ? 0.72 : 0.86),
              borderRadius: BorderRadius.circular(11),
              border: Border.all(
                color: highlighted ? p.ink.withValues(alpha: 0.32) : p.border,
              ),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(Icons.add_rounded, size: 18, color: p.ink),
                if (highlighted) ...[
                  const SizedBox(width: 2),
                  Text(
                    '$count',
                    style: TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w600,
                      color: p.ink,
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 紧凑附件胶囊（用于输入框顶部附件栏与历史问答气泡）。
  Widget _buildAttachmentChip(
    PureReadPalette p,
    QaAttachment att, {
    required bool removable,
    bool compact = false,
  }) {
    final bgColor = switch (att.kind) {
      QaAttachmentKind.book => p.accentSoft.withValues(alpha: 0.72),
      QaAttachmentKind.file => p.surfaceSubtle.withValues(alpha: 0.9),
      QaAttachmentKind.image => p.surfaceSubtle.withValues(alpha: 0.9),
    };

    Widget leading;
    if (att.kind == QaAttachmentKind.image) {
      leading = _buildImageThumb(
        p,
        att.previewBytes,
        size: compact ? 18 : 22,
      );
    } else {
      leading = Icon(
        att.kind == QaAttachmentKind.book
            ? Icons.menu_book_rounded
            : Icons.description_outlined,
        size: compact ? 13 : 14,
        color: p.inkSecondary,
      );
    }

    return Container(
      key: removable ? ValueKey('attachment-chip-${att.id}') : null,
      height: compact ? 26 : 30,
      padding: EdgeInsets.only(
        left: att.kind == QaAttachmentKind.image ? 4 : 8,
        right: removable ? 4 : 8,
      ),
      decoration: BoxDecoration(
        color: bgColor,
        borderRadius: BorderRadius.circular(compact ? 8 : 10),
        border: Border.all(color: p.borderStrong.withValues(alpha: 0.72)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          leading,
          const SizedBox(width: 5),
          ConstrainedBox(
            constraints: BoxConstraints(maxWidth: compact ? 130 : 128),
            child: Text(
              att.title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: compact ? 11 : 12,
                fontWeight: FontWeight.w500,
                color: p.ink,
              ),
            ),
          ),
          if (removable) ...[
            const SizedBox(width: 2),
            InkWell(
              key: ValueKey('attachment-remove-${att.id}'),
              borderRadius: BorderRadius.circular(999),
              onTap: () => _removeAttachment(att.id),
              child: Padding(
                padding: const EdgeInsets.all(3),
                child: Icon(Icons.close_rounded, size: 13, color: p.inkMuted),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildImageThumb(
    PureReadPalette p,
    Uint8List? bytes, {
    required double size,
  }) {
    if (bytes != null && bytes.isNotEmpty) {
      return ClipRRect(
        borderRadius: BorderRadius.circular(6),
        child: Image.memory(
          bytes,
          width: size,
          height: size,
          fit: BoxFit.cover,
          errorBuilder: (_, _, _) => Container(
            width: size,
            height: size,
            color: p.surface,
            alignment: Alignment.center,
            child: Icon(
              Icons.image_outlined,
              size: size * 0.62,
              color: p.inkSecondary,
            ),
          ),
        ),
      );
    }
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        color: p.surface,
        borderRadius: BorderRadius.circular(6),
      ),
      alignment: Alignment.center,
      child: Icon(
        Icons.image_outlined,
        size: size * 0.65,
        color: p.inkSecondary,
      ),
    );
  }

  /// 内置于输入卡片左下角的紧凑模型选择胶囊。
  Widget _buildModelCapsule(
    PureReadPalette p,
    List<ResolvedLlmModel> available,
    ResolvedLlmModel? active, {
    required bool isDark,
  }) {
    if (available.isEmpty) {
      return SpringTactileSurface(
        key: const ValueKey('model-switch-empty'),
        borderRadius: BorderRadius.circular(11),
        pressedScale: 0.94,
        onTap: widget.onOpenSettings,
        child: Container(
          height: 32,
          padding: const EdgeInsets.symmetric(horizontal: 10),
          decoration: BoxDecoration(
            color: p.surfaceSubtle.withValues(alpha: isDark ? 0.72 : 0.86),
            borderRadius: BorderRadius.circular(11),
            border: Border.all(color: p.border),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.auto_awesome_outlined,
                size: 13.5,
                color: p.inkSecondary,
              ),
              const SizedBox(width: 5),
              Flexible(
                child: Text(
                  '配置模型',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w500,
                    color: p.inkSecondary,
                  ),
                ),
              ),
            ],
          ),
        ),
      );
    }

    const openSettingsAction = '__open_model_settings__';
    final isLegacyRetired = widget.controller.isLegacyRetiredOfficialCloudModel;
    final hasInvalidOfficial = widget.controller.hasInvalidOfficialCloudModel;
    final tooltipText = active == null
        ? '切换模型'
        : () {
            final base =
                active.isCloud &&
                    active.cloudApiModelName.isNotEmpty &&
                    active.cloudApiModelName != active.label
                ? '当前模型：${active.label} (${active.cloudApiModelName})'
                : '当前模型：${active.label}';
            if (isLegacyRetired) {
              return '$base · 检测到已退役旧模型，请前往设置页升级为 DeepSeek V4';
            }
            return hasInvalidOfficial ? '$base · 请前往设置页确认官方模型' : base;
          }();

    return PopupMenuButton<String>(
      key: const ValueKey('model-switch-capsule'),
      tooltip: tooltipText,
      constraints: const BoxConstraints(minWidth: 244, maxWidth: 320),
      onSelected: (id) {
        if (id == openSettingsAction) {
          widget.onOpenSettings();
        } else {
          widget.controller.selectModel(id);
        }
      },
      itemBuilder: (_) => [
        for (final m in available)
          PopupMenuItem<String>(
            key: ValueKey('model-menu-item-${m.id}'),
            value: m.id,
            height: m.subtitle.isNotEmpty ? 54 : 44,
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                Icon(
                  m.isLocal ? Icons.memory_rounded : Icons.cloud_outlined,
                  size: 16,
                  color: active?.id == m.id ? p.ink : p.inkSecondary,
                ),
                const SizedBox(width: 9),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Row(
                        children: [
                          Flexible(
                            child: Text(
                              m.label,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 13,
                                fontWeight: active?.id == m.id
                                    ? FontWeight.w600
                                    : FontWeight.w500,
                                color: p.ink,
                              ),
                            ),
                          ),
                          if (m.badge.isNotEmpty) ...[
                            const SizedBox(width: 6),
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 5,
                                vertical: 1,
                              ),
                              decoration: BoxDecoration(
                                color: active?.id == m.id
                                    ? p.ink.withValues(
                                        alpha: isDark ? 0.18 : 0.10,
                                      )
                                    : p.surfaceSubtle,
                                borderRadius: BorderRadius.circular(5),
                                border: Border.all(color: p.border),
                              ),
                              child: Text(
                                m.badge,
                                style: TextStyle(
                                  fontSize: 10,
                                  fontWeight: FontWeight.w600,
                                  color: p.inkSecondary,
                                ),
                              ),
                            ),
                          ],
                        ],
                      ),
                      if (m.subtitle.isNotEmpty) ...[
                        const SizedBox(height: 2),
                        Text(
                          m.subtitle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 11, color: p.inkMuted),
                        ),
                      ],
                    ],
                  ),
                ),
                if (active?.id == m.id) ...[
                  const SizedBox(width: 8),
                  Icon(Icons.check_rounded, size: 15, color: p.ink),
                ],
              ],
            ),
          ),
        const PopupMenuDivider(),
        PopupMenuItem<String>(
          value: openSettingsAction,
          child: Row(
            children: [
              Icon(
                Icons.tune_rounded,
                size: 15,
                color: hasInvalidOfficial ? p.amberInk : p.inkMuted,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  '模型设置…',
                  style: TextStyle(
                    fontSize: 12.5,
                    color: hasInvalidOfficial ? p.amberInk : p.inkSecondary,
                  ),
                ),
              ),
              if (hasInvalidOfficial) ...[
                const SizedBox(width: 6),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 6,
                    vertical: 1.5,
                  ),
                  decoration: BoxDecoration(
                    color: p.reviewBg,
                    borderRadius: BorderRadius.circular(6),
                    border: Border.all(
                      color: p.amberBorder.withValues(alpha: 0.5),
                    ),
                  ),
                  child: Text(
                    isLegacyRetired ? '建议升级' : '待确认',
                    style: TextStyle(
                      fontSize: 10,
                      fontWeight: FontWeight.w600,
                      color: p.amberInk,
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ],
      child: Container(
        height: 32,
        padding: const EdgeInsets.symmetric(horizontal: 10),
        decoration: BoxDecoration(
          color: p.surfaceSubtle.withValues(alpha: isDark ? 0.72 : 0.86),
          borderRadius: BorderRadius.circular(11),
          border: Border.all(
            color: hasInvalidOfficial
                ? p.amberBorder.withValues(alpha: 0.65)
                : p.border,
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              active?.isLocal == true
                  ? Icons.memory_rounded
                  : Icons.cloud_outlined,
              size: 13.5,
              color: p.inkSecondary,
            ),
            const SizedBox(width: 5),
            Flexible(
              child: Text(
                active?.label ?? '选择模型',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: p.inkSecondary,
                ),
              ),
            ),
            if (hasInvalidOfficial) ...[
              const SizedBox(width: 5),
              Container(
                key: const ValueKey('model-capsule-warning-dot'),
                width: 6,
                height: 6,
                decoration: BoxDecoration(
                  color: p.amberBorder,
                  shape: BoxShape.circle,
                ),
              ),
            ],
            const SizedBox(width: 2),
            Icon(Icons.expand_more_rounded, size: 14, color: p.inkMuted),
          ],
        ),
      ),
    );
  }

  /// 实时检索结果头：统计条 + 耗时 + 所选书本数（仅艾特书本后展示，无多余筛选标签）。
  Widget _buildFastResultsHeader(PureReadPalette p) {
    final scopedCount = _selectedBookIds.length;
    return Wrap(
      spacing: 8,
      runSpacing: 6,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        Text(
          '匹配原文 · ${_fastResults!.hits.length} 处',
          style: TextStyle(
            fontSize: 12.5,
            fontWeight: FontWeight.w600,
            color: p.inkSecondary,
          ),
        ),
        Container(
          key: const ValueKey('fts-latency-badge'),
          padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
          decoration: BoxDecoration(
            color: p.surfaceSubtle,
            borderRadius: BorderRadius.circular(6),
          ),
          child: Text(
            '${_fastResults!.elapsedMs.toStringAsFixed(1)} ms',
            style: TextStyle(fontSize: 11, color: p.inkMuted),
          ),
        ),
        if (scopedCount > 0)
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
            decoration: BoxDecoration(
              color: p.accentSoft,
              borderRadius: BorderRadius.circular(6),
            ),
            child: Text(
              '限定 $scopedCount 本书',
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w500,
                color: p.inkSecondary,
              ),
            ),
          ),
      ],
    );
  }

  Widget _buildFastHitCard(PureReadPalette p, SearchHit hit, bool isWide) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: SpringTactileSurface(
        key: ValueKey('fts-hit-${hit.paragraph.id}'),
        borderRadius: BorderRadius.circular(16),
        onTap: () => _openHit(hit, isWide),
        child: LiquidGlassSurface(
          tier: LiquidGlassTier.subtle,
          enableShaderRefraction: false,
          borderRadius: BorderRadius.circular(16),
          padding: const EdgeInsets.all(14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                hit.locationLabel,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: p.inkSecondary,
                ),
              ),
              const SizedBox(height: 6),
              RichText(
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
                text: _buildHighlightedSnippet(
                  hit.paragraph.text,
                  hit.matchedTerms,
                  p,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  TextSpan _buildHighlightedSnippet(
    String text,
    List<String> terms,
    PureReadPalette p,
  ) {
    final baseStyle = TextStyle(fontSize: 13.5, color: p.ink, height: 1.5);
    if (terms.isEmpty) return TextSpan(text: text, style: baseStyle);

    final escaped = terms
        .where((t) => t.trim().isNotEmpty)
        .map(RegExp.escape)
        .toList();
    if (escaped.isEmpty) return TextSpan(text: text, style: baseStyle);

    final re = RegExp(escaped.join('|'), caseSensitive: false);
    final spans = <TextSpan>[];
    var cursor = 0;
    for (final m in re.allMatches(text)) {
      if (m.start > cursor) {
        spans.add(TextSpan(text: text.substring(cursor, m.start)));
      }
      spans.add(
        TextSpan(
          text: m.group(0),
          style: TextStyle(
            backgroundColor: p.amberHighlight,
            fontWeight: FontWeight.w600,
            color: p.ink,
          ),
        ),
      );
      cursor = m.end;
    }
    if (cursor < text.length) {
      spans.add(TextSpan(text: text.substring(cursor)));
    }
    return TextSpan(style: baseStyle, children: spans);
  }

  Widget _buildQaTurnCard(
    PureReadPalette p,
    QaTurn turn,
    List<ResolvedLlmModel> availableModels,
    bool isWide,
  ) {
    final alternates = availableModels
        .where((m) => m.id != turn.modelId)
        .toList();
    final isComparing = _reansweringTurnId == turn.id;
    final compText = isComparing ? _reansweringPartial : turn.comparisonAnswer;
    final decoded = QaAttachmentCodec.decodeQuestion(turn.question);
    final turnRefs = widget.controller.qaService.attachmentsForTurn(turn);
    final isStrictNoEvidence =
        !turn.hasEvidence &&
        !turn.usedGeneralKnowledge &&
        turn.answer == EvidenceQaService.noEvidenceStatement;
    final isCapabilityNoticeOnly =
        !turn.hasEvidence &&
        !turn.usedGeneralKnowledge &&
        turn.answer != EvidenceQaService.noEvidenceStatement;

    return LiquidGlassSurface(
      key: ValueKey('qa-turn-${turn.id}'),
      tier: LiquidGlassTier.standard,
      enableShaderRefraction: false,
      borderRadius: BorderRadius.circular(18),
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            decoded.question,
            style: TextStyle(
              fontSize: 14.5,
              fontWeight: FontWeight.w600,
              color: p.ink,
              height: 1.45,
            ),
          ),
          if (turnRefs.isNotEmpty) ...[
            const SizedBox(height: 8),
            Wrap(
              key: ValueKey('qa-turn-refs-${turn.id}'),
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final ref in turnRefs)
                  _buildAttachmentChip(p, ref, removable: false, compact: true),
              ],
            ),
          ],
          const SizedBox(height: 10),
          if (isStrictNoEvidence) ...[
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: p.surfaceSubtle,
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: p.borderStrong),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Icon(
                        Icons.info_outline_rounded,
                        size: 16,
                        color: p.inkSecondary,
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          EvidenceQaService.noEvidenceStatement,
                          style: TextStyle(
                            fontSize: 13.5,
                            fontWeight: FontWeight.w600,
                            color: p.ink,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  OutlinedButton(
                    key: ValueKey('btn-allow-general-${turn.id}'),
                    onPressed: _asking
                        ? null
                        : () => _allowGeneralKnowledge(turn),
                    child: const Text('使用通用知识回答'),
                  ),
                ],
              ),
            ),
          ] else if (isCapabilityNoticeOnly) ...[
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: p.reviewBg,
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: p.amberBorder.withValues(alpha: 0.4)),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    turn.answer,
                    style: TextStyle(
                      fontSize: 13,
                      color: p.amberInk,
                      height: 1.55,
                    ),
                  ),
                  const SizedBox(height: 10),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      OutlinedButton(
                        onPressed: widget.onOpenSettings,
                        child: const Text('切换 / 配置模型'),
                      ),
                      OutlinedButton(
                        key: ValueKey('btn-allow-general-${turn.id}'),
                        onPressed: _asking
                            ? null
                            : () => _allowGeneralKnowledge(turn),
                        child: const Text('仅按文字通用回答'),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ] else ...[
            if (turn.usedGeneralKnowledge &&
                turnRefs.any((r) => r.kind == QaAttachmentKind.book))
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 3,
                  ),
                  decoration: BoxDecoration(
                    color: p.reviewBg,
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Text(
                    '通用知识补充',
                    style: TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w600,
                      color: p.reviewInk,
                    ),
                  ),
                ),
              ),
            _buildAnswerWithOptionalDowngradeBanner(
              p,
              turn.answer,
              turn.citations,
              isWide,
            ),
          ],

          // 备选模型对比区
          if (compText != null && compText.isNotEmpty) ...[
            const SizedBox(height: 12),
            Container(
              key: ValueKey('qa-compare-${turn.id}'),
              width: double.infinity,
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: p.surfaceSubtle,
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: p.border),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '对比 · ${turn.comparisonModelLabel ?? '重答中…'}',
                    style: TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w600,
                      color: p.inkSecondary,
                    ),
                  ),
                  const SizedBox(height: 6),
                  _buildAnswerWithOptionalDowngradeBanner(
                    p,
                    compText,
                    turn.citations,
                    isWide,
                  ),
                ],
              ),
            ),
          ],

          if (turn.citations.isNotEmpty) ...[
            const SizedBox(height: 10),
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
                  for (final c in turn.citations)
                    Padding(
                      padding: const EdgeInsets.only(right: 6),
                      child: SpringTactileSurface(
                        onTap: () => _openCitation(c, isWide),
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 4,
                          ),
                          decoration: BoxDecoration(
                            color: p.reviewBg,
                            borderRadius: BorderRadius.circular(7),
                            border: Border.all(
                              color: p.amberBorder.withValues(alpha: 0.4),
                            ),
                          ),
                          child: Text(
                            c.badgeLabel,
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w600,
                              color: p.amberInk,
                            ),
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ],
          const SizedBox(height: 8),
          Row(
            children: [
              Text(
                turn.modelLabel,
                style: TextStyle(fontSize: 11.5, color: p.inkMuted),
              ),
              const Spacer(),
              Tooltip(
                message: '复制回答',
                child: InkWell(
                  key: ValueKey('btn-copy-turn-${turn.id}'),
                  borderRadius: BorderRadius.circular(8),
                  splashColor: Colors.transparent,
                  onTap: () {
                    Clipboard.setData(ClipboardData(text: turn.answer));
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(
                        content: Text('已复制回答'),
                        duration: Duration(milliseconds: 1400),
                      ),
                    );
                  },
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 4,
                    ),
                    child: Icon(
                      Icons.copy_rounded,
                      size: 14,
                      color: p.inkMuted,
                    ),
                  ),
                ),
              ),
              if (alternates.isNotEmpty) ...[
                const SizedBox(width: 4),
                PopupMenuButton<ResolvedLlmModel>(
                  key: ValueKey('btn-compare-model-${turn.id}'),
                  onSelected: (alt) => _reanswerCompare(turn, alt),
                  itemBuilder: (_) => [
                    for (final m in alternates)
                      PopupMenuItem(
                        value: m,
                        child: Text('换用 ${m.label} 重答'),
                      ),
                  ],
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 2,
                    ),
                    child: Text(
                      '换模型重答',
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w600,
                        color: p.inkSecondary,
                      ),
                    ),
                  ),
                ),
              ],
            ],
          ),
        ],
      ),
    );
  }

  /// 将回答开头的 `> 提示：...` 视觉降级说明渲染为独立提示条，正文正常渲染可点角标。
  Widget _buildAnswerWithOptionalDowngradeBanner(
    PureReadPalette p,
    String answer,
    List<CitationRef> citations,
    bool isWide,
  ) {
    const prefix = '> 提示：';
    if (!answer.startsWith(prefix)) {
      return _buildRichAnswerWithBadges(p, answer, citations, isWide);
    }
    final sepIdx = answer.indexOf('\n\n');
    final banner = sepIdx >= 0
        ? answer.substring(prefix.length, sepIdx).trim()
        : answer.substring(prefix.length).trim();
    final body = sepIdx >= 0 ? answer.substring(sepIdx + 2).trim() : '';

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Container(
          width: double.infinity,
          margin: EdgeInsets.only(bottom: body.isNotEmpty ? 8 : 0),
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
          decoration: BoxDecoration(
            color: p.reviewBg,
            borderRadius: BorderRadius.circular(9),
            border: Border.all(color: p.amberBorder.withValues(alpha: 0.35)),
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.only(top: 1),
                child: Icon(
                  Icons.info_outline_rounded,
                  size: 14,
                  color: p.amberInk,
                ),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  banner,
                  style: TextStyle(
                    fontSize: 12,
                    color: p.amberInk,
                    height: 1.45,
                  ),
                ),
              ),
            ],
          ),
        ),
        if (body.isNotEmpty)
          _buildRichAnswerWithBadges(p, body, citations, isWide),
      ],
    );
  }

  Widget _buildRichAnswerWithBadges(
    PureReadPalette p,
    String answer,
    List<CitationRef> citations,
    bool isWide,
  ) {
    final segments = EvidenceQaService.parseInlineCitations(answer, citations);
    final baseStyle = TextStyle(fontSize: 13.8, color: p.ink, height: 1.65);

    return Text.rich(
      TextSpan(
        style: baseStyle,
        children: [
          for (final seg in segments)
            if (seg.citation == null)
              TextSpan(text: seg.text)
            else
              WidgetSpan(
                alignment: PlaceholderAlignment.middle,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 2),
                  child: GestureDetector(
                    onTap: () => _openCitation(seg.citation!, isWide),
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 1.5,
                      ),
                      decoration: BoxDecoration(
                        color: p.reviewBg,
                        borderRadius: BorderRadius.circular(5),
                        border: Border.all(
                          color: p.amberBorder.withValues(alpha: 0.45),
                        ),
                      ),
                      child: Text(
                        seg.text,
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w600,
                          color: p.amberInk,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
        ],
      ),
    );
  }

  Widget _buildStreamingTurnCard(PureReadPalette p) {
    return LiquidGlassSurface(
      tier: LiquidGlassTier.standard,
      enableShaderRefraction: false,
      borderRadius: BorderRadius.circular(18),
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            _streamingQuestion,
            style: TextStyle(
              fontSize: 14.5,
              fontWeight: FontWeight.w600,
              color: p.ink,
            ),
          ),
          if (_streamingAttachments.isNotEmpty) ...[
            const SizedBox(height: 8),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final ref in _streamingAttachments)
                  _buildAttachmentChip(p, ref, removable: false, compact: true),
              ],
            ),
          ],
          const SizedBox(height: 12),
          if (_streamingAnswer.isEmpty) ...[
            Row(
              children: [
                LiquidGooeyLoader(size: 16, color: p.inkSecondary),
                const SizedBox(width: 10),
                Text(
                  '回答中…',
                  style: TextStyle(fontSize: 12.5, color: p.inkMuted),
                ),
              ],
            ),
            const SizedBox(height: 12),
            const LiquidShimmerLines(lines: 3),
          ] else
            Text(
              _streamingAnswer,
              style: TextStyle(fontSize: 13.8, color: p.ink, height: 1.65),
            ),
        ],
      ),
    );
  }
}

/// 简洁版「新建 / 编辑对话项目」弹窗：项目名 + 可选关联书本 + 可选一句项目说明。
class _ChatProjectEditorDialog extends StatefulWidget {
  const _ChatProjectEditorDialog({
    this.editing,
    required this.books,
  });

  final ChatProject? editing;
  final List<PureBook> books;

  @override
  State<_ChatProjectEditorDialog> createState() =>
      _ChatProjectEditorDialogState();
}

class _ChatProjectEditorDialogState extends State<_ChatProjectEditorDialog> {
  late final TextEditingController _nameCtrl;
  late final TextEditingController _instructionCtrl;
  late final Set<String> _selectedBookIds;

  @override
  void initState() {
    super.initState();
    _nameCtrl = TextEditingController(text: widget.editing?.name ?? '');
    _instructionCtrl = TextEditingController(
      text: widget.editing?.instruction ?? '',
    );
    _selectedBookIds = {...(widget.editing?.bookIds ?? const <String>[])};
  }

  @override
  void dispose() {
    _nameCtrl.dispose();
    _instructionCtrl.dispose();
    super.dispose();
  }

  void _submit() {
    final name = _nameCtrl.text.trim();
    if (name.isEmpty) return;
    Navigator.of(context).pop((
      name: name,
      instruction: _instructionCtrl.text.trim(),
      bookIds: _selectedBookIds.toList(growable: false),
    ));
  }

  @override
  Widget build(BuildContext context) {
    final p = PureReadPalette.of(context);
    final isEdit = widget.editing != null;

    return AlertDialog(
      key: const ValueKey('chat-project-editor-dialog'),
      title: Text(isEdit ? '编辑项目' : '新建对话项目'),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 380),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              TextField(
                key: const ValueKey('input-project-name'),
                controller: _nameCtrl,
                autofocus: true,
                textInputAction: TextInputAction.next,
                decoration: const InputDecoration(
                  isDense: true,
                  labelText: '项目名称',
                  hintText: '如：内科护理复习',
                ),
                onSubmitted: (_) => _submit(),
              ),
              const SizedBox(height: 12),
              TextField(
                key: const ValueKey('input-project-instruction'),
                controller: _instructionCtrl,
                maxLines: 2,
                minLines: 1,
                decoration: const InputDecoration(
                  isDense: true,
                  labelText: '项目说明（可选）',
                  hintText: '如：重点整理考点与禁忌证',
                ),
              ),
              if (widget.books.isNotEmpty) ...[
                const SizedBox(height: 14),
                Text(
                  '关联书本（可选）',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: p.inkSecondary,
                  ),
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    for (final b in widget.books)
                      FilterChip(
                        key: ValueKey('project-book-chip-${b.id}'),
                        label: Text(
                          b.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: 12),
                        ),
                        selected: _selectedBookIds.contains(b.id),
                        onSelected: (v) {
                          setState(() {
                            if (v) {
                              _selectedBookIds.add(b.id);
                            } else {
                              _selectedBookIds.remove(b.id);
                            }
                          });
                        },
                      ),
                  ],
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
          key: const ValueKey('btn-confirm-save-project'),
          onPressed: _submit,
          child: Text(isEdit ? '保存' : '创建'),
        ),
      ],
    );
  }
}

/// 将 `+` 按钮引用菜单精准锚定在按钮正上方（必要时自动翻转至下方），并保证四边永不越界。
class _AttachPopoverLayoutDelegate extends SingleChildLayoutDelegate {
  const _AttachPopoverLayoutDelegate({
    required this.anchorRect,
    required this.safePadding,
    required this.preferAbove,
  });

  final Rect anchorRect;
  final EdgeInsets safePadding;
  final bool preferAbove;

  static const double _gap = 8.0;
  static const double _edgeMargin = 12.0;

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) {
    final maxW = (constraints.maxWidth - _edgeMargin * 2).clamp(
      0.0,
      constraints.maxWidth,
    );
    final maxH =
        (constraints.maxHeight -
                safePadding.top -
                safePadding.bottom -
                _edgeMargin * 2)
            .clamp(0.0, constraints.maxHeight);
    return BoxConstraints(maxWidth: maxW, maxHeight: maxH);
  }

  @override
  Offset getPositionForChild(Size size, Size childSize) {
    final minX = _edgeMargin;
    final maxX = (size.width - childSize.width - _edgeMargin).clamp(
      minX,
      size.width,
    );
    final dx = anchorRect.left.clamp(minX, maxX);

    final minY = safePadding.top + 8.0;
    final maxY = (size.height - safePadding.bottom - childSize.height - 8.0)
        .clamp(minY, size.height);

    final aboveY = anchorRect.top - childSize.height - _gap;
    final belowY = anchorRect.bottom + _gap;

    double dy;
    if (preferAbove) {
      if (aboveY >= minY) {
        dy = aboveY;
      } else if (belowY <= maxY) {
        dy = belowY;
      } else {
        dy = aboveY.clamp(minY, maxY);
      }
    } else {
      if (belowY <= maxY) {
        dy = belowY;
      } else if (aboveY >= minY) {
        dy = aboveY;
      } else {
        dy = belowY.clamp(minY, maxY);
      }
    }

    return Offset(dx, dy);
  }

  @override
  bool shouldRelayout(_AttachPopoverLayoutDelegate oldDelegate) =>
      oldDelegate.anchorRect != anchorRect ||
      oldDelegate.safePadding != safePadding ||
      oldDelegate.preferAbove != preferAbove;
}
