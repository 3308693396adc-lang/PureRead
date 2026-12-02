import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../ai/deepseek_client.dart';
import '../ai/local_llm/llm_model_registry.dart';
import '../ai/local_llm/local_llm_runtime_manager.dart';
import '../data/models.dart';
import '../evidence/book_locator.dart';
import '../state/pureread_controller.dart';
import '../theme/pureread_theme.dart';
import 'motion_primitives.dart';

/// 传入页内 AI 助手的选中上下文（可来自划选的一段话、某条完整知识点或原文段落）。
@immutable
class ReaderAiContext {
  const ReaderAiContext({
    required this.bookTitle,
    required this.chapterTitle,
    required this.selectedText,
    this.kpTitle = '',
    this.physicalPage = 1,
    this.pageLabel = '',
  });

  final String bookTitle;
  final String chapterTitle;
  final String selectedText;
  final String kpTitle;
  final int physicalPage;
  final String pageLabel;
}

class _InlineAiMessage {
  _InlineAiMessage({
    required this.role,
    required this.content,
    this.quotePreview = '',
    this.isError = false,
  });

  final String role; // 'user' | 'assistant'
  String content;
  final String quotePreview;
  bool isError;
}

/// 原阅读界面内嵌 AI 精读助手面板：
/// - 选中知识点任意一段话或点击卡片「问 AI」后直接在当前阅读界面原位展开，绝不打断阅读位置；
/// - 携带书名、章节、页码与选中片段作为精准上下文，支持多轮流式对话、一键停止与快捷精读芯片。
class ReaderInlineAiPanel extends StatefulWidget {
  const ReaderInlineAiPanel({
    super.key,
    required this.controller,
    required this.book,
    required this.chapter,
    required this.contextQuote,
    required this.onClearContext,
    required this.onClose,
    this.onJumpToPage,
  });

  final PureReadController controller;
  final PureBook book;
  final TocNode chapter;
  final ReaderAiContext? contextQuote;
  final VoidCallback onClearContext;
  final VoidCallback onClose;
  final ValueChanged<int>? onJumpToPage;

  @override
  State<ReaderInlineAiPanel> createState() => _ReaderInlineAiPanelState();
}

class _ReaderInlineAiPanelState extends State<ReaderInlineAiPanel> {
  final TextEditingController _inputCtrl = TextEditingController();
  final ScrollController _scrollCtrl = ScrollController();
  final FocusNode _inputFocus = FocusNode();
  final List<_InlineAiMessage> _messages = [];

  bool _isStreaming = false;
  AiCancelToken? _cancelToken;

  @override
  void didUpdateWidget(covariant ReaderInlineAiPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.book.id != widget.book.id) {
      _stopStream();
      _messages.clear();
    }
  }

  @override
  void dispose() {
    _stopStream();
    _inputCtrl.dispose();
    _scrollCtrl.dispose();
    _inputFocus.dispose();
    super.dispose();
  }

  void _stopStream() {
    _cancelToken?.cancel();
    _cancelToken = null;
    if (_isStreaming && mounted) {
      setState(() => _isStreaming = false);
    } else {
      _isStreaming = false;
    }
  }

  void _scrollToBottom() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scrollCtrl.hasClients) return;
      _scrollCtrl.animateTo(
        _scrollCtrl.position.maxScrollExtent,
        duration: const Duration(milliseconds: 160),
        curve: Curves.easeOutCubic,
      );
    });
  }

  Future<void> _sendQuestion(String rawQuestion) async {
    final question = rawQuestion.trim();
    if (question.isEmpty || _isStreaming) return;

    final ctx = widget.contextQuote;
    final quotePreview = ctx == null ? '' : ctx.selectedText.trim();
    final activeModel = widget.controller.activeModel;
    final providerModelId =
        activeModel?.id ?? widget.controller.settings.activeModelId;
    final isLocal = LlmModelRegistry.isLocalId(providerModelId);

    String apiKey = '';
    if (!isLocal) {
      apiKey = (await widget.controller.secrets.read() ?? '').trim();
      if (apiKey.isEmpty) {
        if (!mounted) return;
        setState(() {
          _messages.add(
            _InlineAiMessage(
              role: 'assistant',
              content: '未检测到云端 API Key，请先在设置页配置 API Key，或切换到本地离线模型后再提问。',
              isError: true,
            ),
          );
        });
        _scrollToBottom();
        return;
      }
    }

    _inputCtrl.clear();
    final userMsg = _InlineAiMessage(
      role: 'user',
      content: question,
      quotePreview: quotePreview,
    );
    final assistantMsg = _InlineAiMessage(role: 'assistant', content: '');
    final token = AiCancelToken();

    setState(() {
      _messages.add(userMsg);
      _messages.add(assistantMsg);
      _isStreaming = true;
      _cancelToken = token;
    });
    _scrollToBottom();

    final systemPrompt = '''
你是专业教材伴读 AI 助教，正在阅读页面中实时解答读者对当前教材内容的提问。
当前书册：《${widget.book.title}》（学科：${widget.book.discipline}）
当前章节：${widget.chapter.title}
回答要求：
1. 紧扣用户选中的原文/知识点作答，准确严谨、条理清晰、分点直奔重点，避免空话套话；
2. 保留精确医学/专业数值、剂量、阈值与禁忌条件，绝不编造与原书相反的结论；
3. 若用户要求出题，提供高质量单选题（含题干、A–D选项、正确答案与简明解析）。
''';

    // 组装多轮历史（保留最近 6 轮对话）
    final apiMessages = <AiMessage>[];
    final historyEnd = _messages.length - 2; // 排除刚加入的 userMsg 与空 assistantMsg
    final historyStart = (historyEnd - 12).clamp(0, historyEnd);
    for (var i = historyStart; i < historyEnd; i++) {
      final m = _messages[i];
      if (m.isError || m.content.trim().isEmpty) continue;
      apiMessages.add(AiMessage(role: m.role, content: m.content));
    }

    final currentUserPayload = StringBuffer();
    final hasSelectedContext = ctx != null && ctx.selectedText.trim().isNotEmpty;
    if (hasSelectedContext) {
      currentUserPayload.writeln(
        '【选中内容来源】《${ctx.bookTitle}》· ${ctx.chapterTitle}'
        '${ctx.pageLabel.isNotEmpty ? ' · ${ctx.pageLabel}' : ''}'
        '${ctx.kpTitle.isNotEmpty ? ' · ${ctx.kpTitle}' : ''}',
      );
      currentUserPayload.writeln('【选中片段】\n${ctx.selectedText.trim()}\n');
    }
    final intent = BookLocator.parseIntent(question);
    if (!hasSelectedContext || intent.hasExplicitStructure) {
      final packet = widget.controller.qaService.prepareEvidencePacket(
        question,
        bookId: widget.book.id,
        topK: 4,
      );
      if (packet.evidencePromptBlock.isNotEmpty) {
        currentUserPayload.writeln('【本书结构化定位与检索依据】');
        currentUserPayload.writeln(packet.evidencePromptBlock);
        currentUserPayload.writeln();
      }
    }
    currentUserPayload.write('【我的问题】$question');
    apiMessages.add(AiMessage(role: 'user', content: currentUserPayload.toString()));

    try {
      await widget.controller.router.streamChat(
        providerModelId: providerModelId,
        cloudBaseUrl: widget.controller.settings.cloudBaseUrl,
        cloudApiKey: apiKey,
        cloudModelName: widget.controller.settings.cloudModelName,
        systemPrompt: systemPrompt,
        messages: apiMessages,
        cancelToken: token,
        temperature: 0.25,
        maxTokens: 2048,
        localOptions: const LocalLlmInferenceOptions(
          contextSize: 4096,
          maxTokens: 1024,
          temperature: 0.3,
        ),
        onDelta: (delta) {
          if (!mounted || token.isCancelled) return;
          if (delta.content.isEmpty) return;
          setState(() {
            assistantMsg.content += delta.content;
          });
          if (_scrollCtrl.hasClients &&
              _scrollCtrl.position.maxScrollExtent - _scrollCtrl.offset < 120) {
            _scrollCtrl.jumpTo(_scrollCtrl.position.maxScrollExtent);
          }
        },
      );
      if (mounted && assistantMsg.content.trim().isEmpty && !token.isCancelled) {
        setState(() {
          assistantMsg.content = '模型未返回内容，请重试。';
          assistantMsg.isError = true;
        });
      }
    } catch (err) {
      if (err is AiRequestCancelled || token.isCancelled) {
        if (mounted && assistantMsg.content.trim().isEmpty) {
          setState(() {
            assistantMsg.content = '已停止生成。';
          });
        }
      } else if (mounted) {
        setState(() {
          assistantMsg.content = '请求失败：${publicAiFailure(err, apiKey: apiKey)}';
          assistantMsg.isError = true;
        });
      }
    } finally {
      if (mounted) {
        setState(() {
          _isStreaming = false;
          if (_cancelToken == token) _cancelToken = null;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = PureReadPalette.of(context);
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final bodyInk = isDark ? const Color(0xFFE8EEF6) : const Color(0xFF111827);
    final titleInk = isDark ? const Color(0xFFF8FAFC) : const Color(0xFF090F1D);
    final activeModel = widget.controller.activeModel;
    final availableModels = widget.controller.availableModels;
    final ctx = widget.contextQuote;

    return Container(
      key: const ValueKey('reader-inline-ai-panel'),
      decoration: BoxDecoration(
        color: p.surface,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: p.borderStrong),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: isDark ? 0.36 : 0.12),
            blurRadius: 18,
            offset: const Offset(0, 6),
          ),
        ],
      ),
      child: Column(
        children: [
          // 顶栏：AI 助教标题 + 模型切换 + 清空 + 关闭
          Container(
            padding: const EdgeInsets.fromLTRB(12, 8, 6, 8),
            decoration: BoxDecoration(
              color: p.surfaceSubtle,
              borderRadius: const BorderRadius.vertical(
                top: Radius.circular(13),
              ),
              border: Border(bottom: BorderSide(color: p.border)),
            ),
            child: Row(
              children: [
                Icon(Icons.auto_awesome_rounded, size: 16, color: p.amberInk),
                const SizedBox(width: 6),
                Text(
                  '页内 AI 助教',
                  style: TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w700,
                    color: titleInk,
                  ),
                ),
                const SizedBox(width: 8),
                if (availableModels.isNotEmpty)
                  Flexible(
                    child: PopupMenuButton<String>(
                      tooltip: '切换 AI 模型',
                      onSelected: (id) {
                        unawaited(widget.controller.selectModel(id));
                        setState(() {});
                      },
                      itemBuilder: (_) => [
                        for (final m in availableModels)
                          PopupMenuItem(
                            value: m.id,
                            child: Row(
                              children: [
                                if (m.id == activeModel?.id)
                                  Icon(
                                    Icons.check_rounded,
                                    size: 14,
                                    color: p.verifiedInk,
                                  )
                                else
                                  const SizedBox(width: 14),
                                const SizedBox(width: 6),
                                Expanded(
                                  child: Text(
                                    m.label,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(fontSize: 12.5),
                                  ),
                                ),
                              ],
                            ),
                          ),
                      ],
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 7,
                          vertical: 3,
                        ),
                        decoration: BoxDecoration(
                          color: p.surface,
                          borderRadius: BorderRadius.circular(999),
                          border: Border.all(color: p.border),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Flexible(
                              child: Text(
                                activeModel?.label ?? '未配置模型',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 11,
                                  fontWeight: FontWeight.w600,
                                  color: p.inkSecondary,
                                ),
                              ),
                            ),
                            Icon(
                              Icons.keyboard_arrow_down_rounded,
                              size: 14,
                              color: p.inkMuted,
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                const Spacer(),
                if (_messages.isNotEmpty)
                  IconButton(
                    tooltip: '清空对话',
                    visualDensity: VisualDensity.compact,
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(
                      minWidth: 28,
                      minHeight: 28,
                    ),
                    icon: Icon(
                      Icons.delete_sweep_outlined,
                      size: 16,
                      color: p.inkMuted,
                    ),
                    onPressed: _isStreaming
                        ? null
                        : () => setState(() => _messages.clear()),
                  ),
                IconButton(
                  key: const ValueKey('btn-close-inline-ai'),
                  tooltip: '收起 AI 助教',
                  visualDensity: VisualDensity.compact,
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(
                    minWidth: 28,
                    minHeight: 28,
                  ),
                  icon: Icon(Icons.close_rounded, size: 17, color: p.inkMuted),
                  onPressed: widget.onClose,
                ),
              ],
            ),
          ),

          // 当前引用上下文卡片（划选片段 / 知识点）
          if (ctx != null && ctx.selectedText.trim().isNotEmpty)
            Container(
              width: double.infinity,
              margin: const EdgeInsets.fromLTRB(10, 8, 10, 0),
              padding: const EdgeInsets.fromLTRB(10, 7, 6, 7),
              decoration: BoxDecoration(
                color: p.reviewBg,
                borderRadius: BorderRadius.circular(9),
                border: Border.all(color: p.amberBorder.withValues(alpha: 0.55)),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Icon(
                              Icons.format_quote_rounded,
                              size: 13,
                              color: p.amberInk,
                            ),
                            const SizedBox(width: 4),
                            Expanded(
                              child: Text(
                                ctx.kpTitle.isNotEmpty
                                    ? '已引用：${ctx.kpTitle}'
                                    : '已引用选中片段',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.w700,
                                  color: p.amberInk,
                                ),
                              ),
                            ),
                            if (ctx.pageLabel.isNotEmpty &&
                                widget.onJumpToPage != null)
                              GestureDetector(
                                onTap: () =>
                                    widget.onJumpToPage!(ctx.physicalPage),
                                child: Text(
                                  ctx.pageLabel,
                                  style: TextStyle(
                                    fontSize: 11,
                                    fontWeight: FontWeight.w600,
                                    color: p.amberInk,
                                    decoration: TextDecoration.underline,
                                  ),
                                ),
                              ),
                          ],
                        ),
                        const SizedBox(height: 3),
                        Text(
                          ctx.selectedText.trim(),
                          maxLines: 3,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 12,
                            color: bodyInk,
                            height: 1.45,
                          ),
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    tooltip: '移除引用',
                    visualDensity: VisualDensity.compact,
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(
                      minWidth: 24,
                      minHeight: 24,
                    ),
                    icon: Icon(
                      Icons.close_rounded,
                      size: 14,
                      color: p.amberInk,
                    ),
                    onPressed: widget.onClearContext,
                  ),
                ],
              ),
            ),

          // 对话消息流
          Expanded(
            child: _messages.isEmpty
                ? SingleChildScrollView(
                    padding: const EdgeInsets.all(12),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          ctx != null
                              ? '已锁定上方选中的知识点片段，点下面快捷按钮或直接提问：'
                              : '在旁边知识点中划选任意一段话点「问 AI」，或直接在此就本章提问：',
                          style: TextStyle(
                            fontSize: 12.5,
                            color: p.inkSecondary,
                            height: 1.5,
                          ),
                        ),
                        const SizedBox(height: 10),
                        Wrap(
                          spacing: 6,
                          runSpacing: 6,
                          children: [
                            for (final preset in const [
                              ('通俗讲透', '请用通俗清晰的临床逻辑把这段内容讲透，帮我彻底理解核心原理。'),
                              ('考点与易错点', '请提炼这段内容的高频考点、关键数字阈值和考试最容易挖坑的易错点。'),
                              ('出 2 道考题', '请基于这段内容出 2 道高仿真护考/医学单选题（含 A-D 选项、答案与解析）。'),
                              ('记忆口诀', '请帮我把这段内容提炼成好记的记忆口诀和精简结构化框架。'),
                            ])
                              ActionChip(
                                visualDensity: VisualDensity.compact,
                                backgroundColor: p.surfaceSubtle,
                                side: BorderSide(color: p.borderStrong),
                                label: Text(
                                  preset.$1,
                                  style: TextStyle(
                                    fontSize: 12,
                                    fontWeight: FontWeight.w600,
                                    color: titleInk,
                                  ),
                                ),
                                onPressed: _isStreaming
                                    ? null
                                    : () => _sendQuestion(preset.$2),
                              ),
                          ],
                        ),
                      ],
                    ),
                  )
                : ListView.builder(
                    controller: _scrollCtrl,
                    padding: const EdgeInsets.fromLTRB(10, 8, 10, 10),
                    itemCount: _messages.length,
                    itemBuilder: (_, idx) {
                      final msg = _messages[idx];
                      final isUser = msg.role == 'user';
                      return Align(
                        alignment: isUser
                            ? Alignment.centerRight
                            : Alignment.centerLeft,
                        child: Container(
                          constraints: const BoxConstraints(maxWidth: 520),
                          margin: const EdgeInsets.only(bottom: 8),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 8,
                          ),
                          decoration: BoxDecoration(
                            color: isUser
                                ? p.accentSoft
                                : (msg.isError
                                      ? p.dangerBg
                                      : p.surfaceSubtle),
                            borderRadius: BorderRadius.circular(10),
                            border: Border.all(
                              color: msg.isError ? p.dangerInk : p.border,
                            ),
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              if (isUser && msg.quotePreview.isNotEmpty) ...[
                                Container(
                                  margin: const EdgeInsets.only(bottom: 4),
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 6,
                                    vertical: 3,
                                  ),
                                  decoration: BoxDecoration(
                                    color: p.surface.withValues(alpha: 0.7),
                                    borderRadius: BorderRadius.circular(5),
                                  ),
                                  child: Text(
                                    '引用：${msg.quotePreview}',
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 11,
                                      color: p.inkSecondary,
                                    ),
                                  ),
                                ),
                              ],
                              if (!isUser &&
                                  msg.content.isEmpty &&
                                  _isStreaming)
                                Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    LdrsOrbit(size: 14, color: p.ink),
                                    const SizedBox(width: 6),
                                    Text(
                                      '正在思考…',
                                      style: TextStyle(
                                        fontSize: 12,
                                        color: p.inkSecondary,
                                      ),
                                    ),
                                  ],
                                )
                              else
                                SelectableText(
                                  msg.content,
                                  style: TextStyle(
                                    fontSize: 13,
                                    color: msg.isError ? p.dangerInk : bodyInk,
                                    height: 1.6,
                                  ),
                                ),
                              if (!isUser &&
                                  msg.content.isNotEmpty &&
                                  !_isStreaming)
                                Align(
                                  alignment: Alignment.centerRight,
                                  child: InkWell(
                                    onTap: () {
                                      Clipboard.setData(
                                        ClipboardData(text: msg.content),
                                      );
                                      ScaffoldMessenger.maybeOf(context)
                                          ?.showSnackBar(
                                        const SnackBar(
                                          content: Text('已复制 AI 回答'),
                                          duration: Duration(seconds: 1),
                                        ),
                                      );
                                    },
                                    child: Padding(
                                      padding: const EdgeInsets.only(top: 4),
                                      child: Row(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          Icon(
                                            Icons.copy_rounded,
                                            size: 12,
                                            color: p.inkMuted,
                                          ),
                                          const SizedBox(width: 3),
                                          Text(
                                            '复制',
                                            style: TextStyle(
                                              fontSize: 11,
                                              color: p.inkMuted,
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
                      );
                    },
                  ),
          ),

          // 底部快捷芯片（已有对话且刚选了新上下文时快速追问）+ 输入栏
          Container(
            padding: const EdgeInsets.fromLTRB(8, 6, 8, 8),
            decoration: BoxDecoration(
              color: p.surfaceSubtle.withValues(alpha: 0.7),
              borderRadius: const BorderRadius.vertical(
                bottom: Radius.circular(13),
              ),
              border: Border(top: BorderSide(color: p.border)),
            ),
            child: Row(
              children: [
                Expanded(
                  child: TextField(
                    key: const ValueKey('inline-ai-input'),
                    controller: _inputCtrl,
                    focusNode: _inputFocus,
                    minLines: 1,
                    maxLines: 3,
                    textInputAction: TextInputAction.send,
                    style: TextStyle(fontSize: 13, color: bodyInk),
                    decoration: InputDecoration(
                      isDense: true,
                      hintText: ctx != null ? '针对选中内容继续提问…' : '向页内 AI 助教提问…',
                      hintStyle: TextStyle(fontSize: 12.5, color: p.inkMuted),
                      filled: true,
                      fillColor: p.surface,
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 8,
                      ),
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(10),
                        borderSide: BorderSide(color: p.border),
                      ),
                      enabledBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(10),
                        borderSide: BorderSide(color: p.border),
                      ),
                    ),
                    onSubmitted: _sendQuestion,
                  ),
                ),
                const SizedBox(width: 6),
                if (_isStreaming)
                  IconButton.filled(
                    tooltip: '停止生成',
                    style: IconButton.styleFrom(
                      backgroundColor: p.dangerInk,
                      foregroundColor: Colors.white,
                      minimumSize: const Size(34, 34),
                      padding: EdgeInsets.zero,
                    ),
                    icon: const Icon(Icons.stop_rounded, size: 17),
                    onPressed: _stopStream,
                  )
                else
                  IconButton.filled(
                    key: const ValueKey('btn-inline-ai-send'),
                    tooltip: '发送',
                    style: IconButton.styleFrom(
                      backgroundColor: p.accent,
                      foregroundColor: p.surface,
                      minimumSize: const Size(34, 34),
                      padding: EdgeInsets.zero,
                    ),
                    icon: const Icon(Icons.arrow_upward_rounded, size: 17),
                    onPressed: () => _sendQuestion(_inputCtrl.text),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
