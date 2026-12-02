import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../data/models.dart';
import '../state/pureread_controller.dart';
import '../theme/pureread_theme.dart';
import 'liquid_glass.dart';
import 'motion_primitives.dart';

/// Chapter-end rigorous verification panel:
/// - Segmented switch: `[考点核验]` | `[口述复盘]`
/// - Top-right utility actions: `复制复审包` + `人工核定状态`
/// - Strictly grounded in cleaned substantive paragraphs with clickable `[P.xx]` jump badges
/// - Zero gamification wording
class ChapterCheckPanel extends StatefulWidget {
  const ChapterCheckPanel({
    super.key,
    required this.controller,
    required this.book,
    required this.chapter,
    required this.onJumpToPage,
  });

  final PureReadController controller;
  final PureBook book;
  final TocNode chapter;
  final void Function(int physicalPage, String quote) onJumpToPage;

  @override
  State<ChapterCheckPanel> createState() => _ChapterCheckPanelState();
}

class _ChapterCheckPanelState extends State<ChapterCheckPanel> {
  String _mode = 'quiz'; // 'quiz' | 'oral'
  bool _generatingQuiz = false;
  bool _evaluatingOral = false;
  bool _onlyWrongFilter = false;
  String? _errorMsg;
  List<QuizQuestion> _questions = const [];
  String _quizModelLabel = '';
  bool _quizSubmitted = false;

  final TextEditingController _oralCtrl = TextEditingController();
  OralReviewResult? _oralResult;

  @override
  void initState() {
    super.initState();
    _loadLatestRecords();
  }

  @override
  void didUpdateWidget(ChapterCheckPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.chapter.id != widget.chapter.id) {
      _errorMsg = null;
      _onlyWrongFilter = false;
      _loadLatestRecords();
    }
  }

  @override
  void dispose() {
    _oralCtrl.dispose();
    super.dispose();
  }

  void _loadLatestRecords() {
    final quizRecs = widget.controller.db.listCheckRecords(
      widget.book.id,
      widget.chapter.id,
      kind: 'quiz',
    );
    if (quizRecs.isNotEmpty) {
      final latest = quizRecs.first;
      _questions = latest.decodeQuestions();
      _quizModelLabel = latest.modelLabel;
      _quizSubmitted = _questions.isNotEmpty && _questions.every((q) => q.isAnswered);
    } else {
      _questions = const [];
      _quizModelLabel = '';
      _quizSubmitted = false;
    }

    final oralRecs = widget.controller.db.listCheckRecords(
      widget.book.id,
      widget.chapter.id,
      kind: 'oral_review',
    );
    if (oralRecs.isNotEmpty) {
      _oralResult = oralRecs.first.decodeOralReview();
      if (_oralResult != null && _oralCtrl.text.isEmpty) {
        _oralCtrl.text = _oralResult!.transcript;
      }
    } else {
      _oralResult = null;
    }
  }

  Future<void> _generateQuiz() async {
    final active = widget.controller.activeModel;
    if (active == null) {
      setState(() => _errorMsg = '请先在设置中配置 AI 模型。');
      return;
    }
    setState(() {
      _generatingQuiz = true;
      _errorMsg = null;
      _quizSubmitted = false;
      _onlyWrongFilter = false;
    });
    try {
      final apiKey = active.isCloud
          ? (await widget.controller.secrets.read() ?? '')
          : '';
      final qs = await widget.controller.checkService.generateChapterQuiz(
        book: widget.book,
        chapter: widget.chapter,
        providerModelId: active.id,
        cloudBaseUrl: widget.controller.settings.cloudBaseUrl,
        cloudApiKey: apiKey,
        cloudModelName: widget.controller.settings.cloudModelName,
      );
      if (!mounted) return;
      setState(() {
        _questions = qs;
        _quizModelLabel = active.label;
      });
    } catch (error) {
      if (mounted) setState(() => _errorMsg = '$error');
    } finally {
      if (mounted) setState(() => _generatingQuiz = false);
    }
  }

  void _selectOption(int qIndex, int optIndex) {
    if (qIndex < 0 || qIndex >= _questions.length) return;
    if (_questions[qIndex].isAnswered) return;
    final next = List<QuizQuestion>.from(_questions);
    next[qIndex] = next[qIndex].copyWith(selectedIndex: optIndex);
    setState(() => _questions = next);

    if (next.every((q) => q.isAnswered) && !_quizSubmitted) {
      _quizSubmitted = true;
      final active = widget.controller.activeModel;
      widget.controller.checkService.recordQuizSubmission(
        book: widget.book,
        chapter: widget.chapter,
        answeredQuestions: next,
        modelId: active?.id ?? '',
        modelLabel: _quizModelLabel.isNotEmpty
            ? _quizModelLabel
            : (active?.label ?? ''),
      );
      widget.controller.notifyDataChanged();
    }
  }

  Future<void> _toggleVoiceOral() async {
    setState(() => _errorMsg = null);
    try {
      if (widget.controller.isRecordingVoice) {
        final text = await widget.controller.stopVoiceCaptureAndTranscribe();
        if (mounted && text.isNotEmpty) {
          final current = _oralCtrl.text.trim();
          _oralCtrl.text = current.isEmpty ? text : '$current\n$text';
        }
      } else {
        await widget.controller.startVoiceCapture();
      }
      if (mounted) setState(() {});
    } catch (error) {
      if (mounted) setState(() => _errorMsg = '$error');
    }
  }

  Future<void> _submitOralReview() async {
    if (_oralCtrl.text.trim().isEmpty) {
      setState(() => _errorMsg = '请先录入语音复盘或输入口述要点。');
      return;
    }
    setState(() {
      _evaluatingOral = true;
      _errorMsg = null;
    });
    try {
      final active = widget.controller.activeModel;
      final apiKey = (active != null && active.isCloud)
          ? (await widget.controller.secrets.read() ?? '')
          : '';
      final res = await widget.controller.checkService.evaluateOralReview(
        book: widget.book,
        chapter: widget.chapter,
        transcript: _oralCtrl.text.trim(),
        providerModelId: active?.id,
        cloudBaseUrl: widget.controller.settings.cloudBaseUrl,
        cloudApiKey: apiKey,
        cloudModelName: widget.controller.settings.cloudModelName,
      );
      widget.controller.notifyDataChanged();
      if (mounted) setState(() => _oralResult = res);
    } catch (error) {
      if (mounted) setState(() => _errorMsg = '$error');
    } finally {
      if (mounted) setState(() => _evaluatingOral = false);
    }
  }

  Future<void> _copyReviewPacket() async {
    final latestChapter =
        widget.controller.db.getTocNode(widget.chapter.id) ?? widget.chapter;
    final md = widget.controller.checkService.buildReviewExportPacket(
      book: widget.book,
      chapter: latestChapter,
    );
    await Clipboard.setData(ClipboardData(text: md));
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('已复制本章结构化复审包至剪贴板')),
    );
  }

  void _setManualStatus(ChapterStatus nextStatus) {
    final now = DateTime.now().toUtc();
    widget.controller.db.updateChapterStatus(
      chapterId: widget.chapter.id,
      status: nextStatus,
      manualOverride: true,
      nextReviewAt: nextStatus == ChapterStatus.verified
          ? now.add(const Duration(days: 7))
          : null,
    );
    widget.controller.notifyDataChanged();
    setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final p = PureReadPalette.of(context);
    final freshChapter =
        widget.controller.db.getTocNode(widget.chapter.id) ?? widget.chapter;
    final status = freshChapter.effectiveStatus();

    return LiquidGlassSurface(
      key: const ValueKey('chapter-check-panel'),
      tier: LiquidGlassTier.standard,
      enableShaderRefraction: false,
      borderRadius: BorderRadius.circular(18),
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Wrap(
            spacing: 8,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            alignment: WrapAlignment.spaceBetween,
            children: [
              SizedBox(
                width: 128,
                child: SpringSegmentedPill<String>(
                  height: 34,
                  items: const [
                    (value: 'quiz', label: '自测', key: ValueKey('check-tab-quiz')),
                    (value: 'oral', label: '口述', key: ValueKey('check-tab-oral')),
                  ],
                  selected: _mode,
                  onSelected: (v) => setState(() => _mode = v),
                ),
              ),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  OutlinedButton.icon(
                    key: const ValueKey('btn-copy-review-packet'),
                    onPressed: _copyReviewPacket,
                    style: OutlinedButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 6,
                      ),
                    ),
                    icon: const Icon(Icons.copy_all_rounded, size: 14),
                    label: const Text('复制笔记', style: TextStyle(fontSize: 12)),
                  ),
                  PopupMenuButton<ChapterStatus>(
                    key: const ValueKey('btn-manual-status'),
                    onSelected: _setManualStatus,
                    itemBuilder: (_) => const [
                      PopupMenuItem(value: ChapterStatus.unstudied, child: Text('设为：未阅')),
                      PopupMenuItem(value: ChapterStatus.needsReview, child: Text('设为：待复核')),
                      PopupMenuItem(value: ChapterStatus.verified, child: Text('设为：已核验')),
                    ],
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                      decoration: BoxDecoration(
                        color: p.surfaceSubtle,
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(color: p.borderStrong),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            '状态：${status.label}',
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                              color: p.ink,
                            ),
                          ),
                          const SizedBox(width: 2),
                          Icon(Icons.expand_more_rounded, size: 15, color: p.inkMuted),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
          if (_errorMsg != null) ...[
            const SizedBox(height: 12),
            Container(
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: p.dangerBg,
                borderRadius: BorderRadius.circular(8),
              ),
              child: Text(
                _errorMsg!,
                style: TextStyle(fontSize: 12.5, color: p.dangerInk),
              ),
            ),
          ],
          const SizedBox(height: 14),
          if (_mode == 'quiz') _buildQuizBody(p) else _buildOralBody(p),
        ],
      ),
    );
  }

  Widget _buildQuizBody(PureReadPalette p) {
    final wrongCount = _questions.where((q) => q.isAnswered && !q.isCorrect).length;
    final visible = _onlyWrongFilter
        ? _questions.asMap().entries.where((e) => e.value.isAnswered && !e.value.isCorrect).toList()
        : _questions.asMap().entries.toList();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Wrap(
          spacing: 8,
          runSpacing: 8,
          crossAxisAlignment: WrapCrossAlignment.center,
          alignment: WrapAlignment.end,
          children: [
            if (wrongCount > 0)
              FilterChip(
                key: const ValueKey('quiz-filter-wrong'),
                label: Text('仅看错题 ($wrongCount)', style: const TextStyle(fontSize: 12)),
                selected: _onlyWrongFilter,
                onSelected: (v) => setState(() => _onlyWrongFilter = v),
              ),
            DistortionWaveBurst(
              child: FilledButton.icon(
                key: const ValueKey('btn-generate-quiz'),
                onPressed: _generatingQuiz ? null : _generateQuiz,
                icon: _generatingQuiz
                    ? LdrsOrbit(size: 14, color: p.surface)
                    : const Icon(Icons.fact_check_outlined, size: 16),
                label: Text(
                  _questions.isEmpty ? '生成自测' : '重新生成',
                  style: const TextStyle(fontSize: 13),
                ),
              ),
            ),
          ],
        ),
        if (_questions.isEmpty && !_generatingQuiz) ...[
          const SizedBox(height: 20),
          Center(
            child: Text(
              '点击「生成自测」，基于本章内容生成 3–5 道单选题。',
              style: TextStyle(fontSize: 13, color: p.inkMuted),
            ),
          ),
          const SizedBox(height: 12),
        ],
        for (final entry in visible) ...[
          const SizedBox(height: 14),
          _buildQuestionCard(p, entry.key, entry.value),
        ],
        if (_quizModelLabel.isNotEmpty) ...[
          const SizedBox(height: 10),
          Text(
            '命题模型：$_quizModelLabel',
            textAlign: TextAlign.right,
            style: TextStyle(fontSize: 11.5, color: p.inkMuted),
          ),
        ],
      ],
    );
  }

  Widget _buildQuestionCard(PureReadPalette p, int qIndex, QuizQuestion q) {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: p.surfaceSubtle.withValues(alpha: 0.55),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: p.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Text(
                  '${qIndex + 1}. ${q.stem}',
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                    color: p.ink,
                    height: 1.5,
                  ),
                ),
              ),
              if (q.weakTag.isNotEmpty)
                Container(
                  margin: const EdgeInsets.only(left: 8),
                  padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                  decoration: BoxDecoration(
                    color: p.surface,
                    borderRadius: BorderRadius.circular(6),
                    border: Border.all(color: p.border),
                  ),
                  child: Text(
                    q.weakTag,
                    style: TextStyle(fontSize: 11, color: p.inkMuted),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 10),
          for (var optIdx = 0; optIdx < q.options.length; optIdx++) ...[
            _buildOptionRow(p, qIndex, optIdx, q),
            const SizedBox(height: 6),
          ],
          if (q.isAnswered) ...[
            const SizedBox(height: 6),
            Container(
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: p.surface,
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: p.border),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Icon(
                        q.isCorrect
                            ? Icons.check_circle_outline_rounded
                            : Icons.error_outline_rounded,
                        size: 16,
                        color: q.isCorrect ? p.verifiedInk : p.dangerInk,
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          q.isCorrect ? '核验正确' : '已自动加入待复核错题清单',
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w600,
                            color: q.isCorrect ? p.verifiedInk : p.dangerInk,
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      SpringTactileSurface(
                        onTap: () => widget.onJumpToPage(q.physicalPage, q.quote),
                        child: Container(
                          key: ValueKey('quiz-jump-$qIndex'),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 3,
                          ),
                          decoration: BoxDecoration(
                            color: p.reviewBg,
                            borderRadius: BorderRadius.circular(6),
                            border: Border.all(color: p.amberBorder.withValues(alpha: 0.45)),
                          ),
                          child: Text(
                            '回跳原文 [P.${q.logicalPage}]',
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w600,
                              color: p.amberInk,
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  Text(
                    q.explanation,
                    style: TextStyle(fontSize: 12.5, color: p.inkSecondary, height: 1.5),
                  ),
                  if (q.quote.isNotEmpty) ...[
                    const SizedBox(height: 4),
                    Text(
                      '原书依据：“${q.quote}”',
                      style: TextStyle(fontSize: 12, color: p.inkMuted, height: 1.45),
                    ),
                  ],
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildOptionRow(
    PureReadPalette p,
    int qIndex,
    int optIdx,
    QuizQuestion q,
  ) {
    final labels = ['A', 'B', 'C', 'D', 'E'];
    final prefix = optIdx < labels.length ? labels[optIdx] : '${optIdx + 1}';
    Color bg = p.surface;
    Color textColor = p.ink;
    BorderSide? border;

    if (q.isAnswered) {
      if (optIdx == q.answerIndex) {
        bg = p.verifiedBg;
        textColor = p.verifiedInk;
        border = BorderSide(color: p.verifiedInk.withValues(alpha: 0.35));
      } else if (optIdx == q.selectedIndex) {
        bg = p.dangerBg;
        textColor = p.dangerInk;
        border = BorderSide(color: p.dangerInk.withValues(alpha: 0.35));
      }
    }

    return SpringTactileSurface(
      key: ValueKey('quiz-opt-$qIndex-$optIdx'),
      enabled: !q.isAnswered,
      onTap: () => _selectOption(qIndex, optIdx),
      child: Container(
        width: double.infinity,
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          color: bg,
          borderRadius: BorderRadius.circular(9),
          border: border != null ? Border.fromBorderSide(border) : Border.all(color: p.border),
        ),
        child: Text(
          '$prefix. ${q.options[optIdx]}',
          style: TextStyle(fontSize: 13.5, color: textColor, height: 1.4),
        ),
      ),
    );
  }

  Widget _buildOralBody(PureReadPalette p) {
    final recording = widget.controller.isRecordingVoice;
    final transcribing = widget.controller.isTranscribingVoice;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          '合上书本口述本章要点，系统将对照原文帮你查漏补缺。',
          style: TextStyle(fontSize: 12.5, color: p.inkMuted, height: 1.5),
        ),
        const SizedBox(height: 10),
        TextField(
          key: const ValueKey('oral-review-input'),
          controller: _oralCtrl,
          maxLines: 5,
          decoration: const InputDecoration(
            hintText: '点击下方语音输入，或直接键入要点…',
          ),
        ),
        const SizedBox(height: 10),
        Wrap(
          spacing: 10,
          runSpacing: 8,
          children: [
            OutlinedButton.icon(
              key: const ValueKey('btn-oral-voice'),
              onPressed: transcribing ? null : _toggleVoiceOral,
              icon: recording
                  ? LdrsWaveform(size: 16, color: p.dangerInk, active: true)
                  : Icon(
                      transcribing ? Icons.hourglass_top_rounded : Icons.mic_none_rounded,
                      size: 17,
                    ),
              label: Text(
                recording
                    ? '停止录音'
                    : (transcribing ? '转写中…' : '语音口述'),
              ),
            ),
            DistortionWaveBurst(
              child: FilledButton.icon(
                key: const ValueKey('btn-oral-submit'),
                onPressed: _evaluatingOral ? null : _submitOralReview,
                icon: _evaluatingOral
                    ? LdrsOrbit(size: 14, color: p.surface)
                    : const Icon(Icons.verified_outlined, size: 16),
                label: const Text('开始核对'),
              ),
            ),
          ],
        ),
        if (_oralResult != null) ...[
          const SizedBox(height: 14),
          Container(
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: p.surfaceSubtle.withValues(alpha: 0.6),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: p.border),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(
                      _oralResult!.verdictPassed
                          ? Icons.verified_rounded
                          : Icons.rate_review_outlined,
                      size: 17,
                      color: _oralResult!.verdictPassed ? p.verifiedInk : p.reviewInk,
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        _oralResult!.summaryNote,
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                          color: p.ink,
                        ),
                      ),
                    ),
                  ],
                ),
                if (_oralResult!.coveredPoints.isNotEmpty) ...[
                  const SizedBox(height: 10),
                  Text('已覆盖要点', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: p.verifiedInk)),
                  for (final item in _oralResult!.coveredPoints)
                    Padding(
                      padding: const EdgeInsets.only(top: 4),
                      child: Text('• $item', style: TextStyle(fontSize: 12.5, color: p.inkSecondary)),
                    ),
                ],
                if (_oralResult!.missingPoints.isNotEmpty) ...[
                  const SizedBox(height: 10),
                  Text('遗漏要点（建议复核）', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: p.reviewInk)),
                  for (final item in _oralResult!.missingPoints)
                    Padding(
                      padding: const EdgeInsets.only(top: 4),
                      child: Text('• $item', style: TextStyle(fontSize: 12.5, color: p.ink)),
                    ),
                ],
                if (_oralResult!.corrections.isNotEmpty) ...[
                  const SizedBox(height: 10),
                  Text('表述偏差核正', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: p.dangerInk)),
                  for (final c in _oralResult!.corrections)
                    Padding(
                      padding: const EdgeInsets.only(top: 6),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Expanded(
                            child: Text(
                              '• ${c.issue}${c.quote.isNotEmpty ? '（原文：“${c.quote}”）' : ''}',
                              style: TextStyle(fontSize: 12.5, color: p.ink),
                            ),
                          ),
                          const SizedBox(width: 8),
                          TextButton(
                            onPressed: () => widget.onJumpToPage(c.page, c.quote),
                            child: Text('[P.${c.page}]'),
                          ),
                        ],
                      ),
                    ),
                ],
                const SizedBox(height: 6),
                Align(
                  alignment: Alignment.centerRight,
                  child: Text(
                    '核验来源：${_oralResult!.modelLabel}',
                    style: TextStyle(fontSize: 11, color: p.inkMuted),
                  ),
                ),
              ],
            ),
          ),
        ],
      ],
    );
  }
}
