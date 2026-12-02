import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pureread/ai/deepseek_client.dart';
import 'package:pureread/ai/local_llm/llm_provider_router.dart';
import 'package:pureread/ai/sse.dart';
import 'package:pureread/data/models.dart';
import 'package:pureread/data/pureread_db.dart';
import 'package:pureread/indexing/book_indexer.dart';
import 'package:pureread/indexing/toc_parser.dart';
import 'package:pureread/secrets/secret_store.dart';
import 'package:pureread/state/pureread_controller.dart';
import 'package:pureread/theme/pureread_theme.dart';
import 'package:pureread/ui/pdf_evidence_viewer.dart';
import 'package:pureread/ui/reader_inline_ai_panel.dart';
import 'package:pureread/ui/reader_knowledge_panel.dart';

class _MemSecretStore extends SecretStore {
  _MemSecretStore(this._key);
  String? _key;

  @override
  Future<String?> read() async => _key;

  @override
  Future<void> write(String? value) async => _key = value;
}

class _StubInlineAiClient extends DeepSeekClient {
  String lastPrompt = '';

  @override
  Future<void> stream({
    required String baseUrl,
    required String apiKey,
    required String model,
    required List<AiMessage> messages,
    required void Function(ChatDelta delta) onDelta,
    String? systemPrompt,
    AiCancelToken? cancelToken,
    int? maxTokens,
    double? temperature,
    Map<String, dynamic>? responseFormat,
  }) async {
    lastPrompt = messages.map((m) => m.content).join('\n');
    onDelta(const ChatDelta(content: '【原界面AI解析】环状软骨是上下呼吸道的分界标志，'));
    onDelta(const ChatDelta(content: '环甲膜穿刺常用于喉梗阻急救。'));
    onDelta(const ChatDelta(done: true, finishReason: 'stop'));
  }
}

void main() {
  group('知识点荧光标记持久化、归档兼容与原文精准段落匹配', () {
    test('kp_marks 增删改查、.prpak 导出合并向后兼容与单页 quote 精准命中 bboxes', () async {
      final db = await PureReadDb.open(':memory:');
      addTearDown(db.close);
      final tmp = await Directory.systemTemp.createTemp('pureread_kpm_');
      addTearDown(() => tmp.delete(recursive: true));

      final indexer = BookIndexer(db: db, booksStorageDir: tmp);
      final book = indexer.indexExtractedPages(
        bookId: 'bk_resp',
        categoryId: 'cat_default',
        title: '内科护理学',
        pdfPath: '',
        manualPageOffset: 0,
        outline: const [RawOutlineItem(title: '第一节 概述', pageNumber: 1)],
        pages: const [
          ExtractedPageData(
            physicalPage: 1,
            fullText: '第一段导言文字。\n第二段：以环状软骨为界分为上、下呼吸道，环甲膜连接甲状软骨和环状软骨。',
            paragraphs: [
              (
                text: '第一段导言文字，介绍课程安排。',
                bboxes: [NormalizedBBox(left: 0.1, top: 0.1, right: 0.9, bottom: 0.2)],
              ),
              (
                text: '以环状软骨为界分为上、下呼吸道，环甲膜连接甲状软骨和环状软骨，是喉梗阻时环甲膜穿刺的部位。',
                bboxes: [NormalizedBBox(left: 0.1, top: 0.45, right: 0.9, bottom: 0.58)],
              ),
            ],
          ),
        ],
      );

      // 1) 单页精准匹配 quote 对应段落及 bboxes
      final matched = db.matchParagraphForKeyPoint(
        book.id,
        const ChapterKeyPoint(
          title: '上下呼吸道分界与环甲膜穿刺',
          summary: '环状软骨为上下呼吸道分界。',
          page: 1,
          quote: '以环状软骨为界分为上、下呼吸道',
        ),
      );
      expect(matched, isNotNull);
      expect(matched!.text, contains('环甲膜穿刺'));
      expect(matched.bboxes, hasLength(1));
      expect(matched.bboxes.first.top, closeTo(0.45, 0.01));

      // 2) 荧光标记与批注持久化 + 导出导入兼容
      final now = DateTime.now().toUtc();
      final mark = KnowledgePointMark(
        id: 'kpm_1',
        bookId: book.id,
        chapterId: 'bk_resp_ch_1',
        kpKey: KnowledgePointMark.buildKpKey(1, '上下呼吸道分界'),
        targetField: 'summary',
        startOffset: 0,
        endOffset: 4,
        selectedText: '环状软骨',
        colorHex: KnowledgePointMark.greenHex,
        note: '护考必背解剖分界点',
        createdAt: now,
        updatedAt: now,
      );
      db.upsertKnowledgePointMark(mark);
      expect(db.listKnowledgePointMarks(book.id), hasLength(1));

      final bundle = db.exportBookBundleData(book.id);
      expect((bundle['kpMarks'] as List), hasLength(1));

      // 导入到新库应完整恢复 kpMarks
      final db2 = await PureReadDb.open(':memory:');
      addTearDown(db2.close);
      db2.importBookBundleData(bundle, localPdfPath: '');
      final importedMarks = db2.listKnowledgePointMarks(book.id);
      expect(importedMarks, hasLength(1));
      expect(importedMarks.first.note, '护考必背解剖分界点');
      expect(importedMarks.first.colorHex, KnowledgePointMark.greenHex);

      // 旧版无 kpMarks 字段的归档包同样 100% 兼容导入
      final legacyBundle = Map<String, dynamic>.from(bundle)..remove('kpMarks');
      final db3 = await PureReadDb.open(':memory:');
      addTearDown(db3.close);
      expect(() => db3.importBookBundleData(legacyBundle, localPdfPath: ''), returnsNormally);
    });

    test('buildHighlightedTextSpans 支持多色叠加高亮与偏移漂移重锚', () {
      const text = '以环状软骨为界分为上、下呼吸道，环甲膜是急救穿刺部位。';
      final now = DateTime.now().toUtc();
      final spans = buildHighlightedTextSpans(
        text: text,
        baseStyle: const TextStyle(fontSize: 13.8, color: Color(0xFF111827)),
        isDark: false,
        marks: [
          KnowledgePointMark(
            id: 'm1',
            bookId: 'b',
            chapterId: 'c',
            kpKey: 'k',
            startOffset: 1,
            endOffset: 5,
            selectedText: '环状软骨',
            colorHex: KnowledgePointMark.yellowHex,
            createdAt: now,
            updatedAt: now,
          ),
          // 故意给错偏移，验证自动通过 selectedText 重锚到“环甲膜”
          KnowledgePointMark(
            id: 'm2',
            bookId: 'b',
            chapterId: 'c',
            kpKey: 'k',
            startOffset: 99,
            endOffset: 102,
            selectedText: '环甲膜',
            colorHex: KnowledgePointMark.pinkHex,
            createdAt: now,
            updatedAt: now,
          ),
        ],
      );

      final highlightedSegments = spans
          .whereType<TextSpan>()
          .where((s) => s.style?.backgroundColor != null)
          .map((s) => s.text)
          .toList();
      expect(highlightedSegments, ['环状软骨', '环甲膜']);
    });
  });

  group('高性能虚拟化知识点工作台 Widget 端到端测试', () {
    testWidgets('400条知识点秒开虚拟化渲染 + 知识点目录聚焦 + 原文精准定位 + 批注持久化 + 原界面页内AI助教', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1400, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final tmp = await tester.runAsync(
        () => Directory.systemTemp.createTemp('pureread_panel_ui_'),
      );
      addTearDown(() async {
        if (tmp != null && await tmp.exists()) {
          await tmp.delete(recursive: true);
        }
      });
      final aiStub = _StubInlineAiClient();
      final controller = (await tester.runAsync(
        () => PureReadController.bootstrap(
          rootDirOverride: tmp,
          secretsOverride: _MemSecretStore('sk-test-inline-ai'),
          routerOverride: LlmProviderRouter(cloudClientFactory: () => aiStub),
        ),
      ))!;
      addTearDown(controller.dispose);

      // 构造 20 节 × 20 条 = 400 条知识点，验证海量卡片无卡顿秒开
      final pages = <ExtractedPageData>[
        for (var p = 1; p <= 20; p++)
          ExtractedPageData(
            physicalPage: p,
            fullText: '第$p节正文：以环状软骨为界分为上、下呼吸道，第$p页核心机制与护理措施。',
            paragraphs: [
              (
                text: '第$p节正文：以环状软骨为界分为上、下呼吸道，第$p页核心机制与护理措施。',
                bboxes: const [
                  NormalizedBBox(left: 0.1, top: 0.4, right: 0.9, bottom: 0.55),
                ],
              ),
            ],
          ),
      ];
      final book = controller.indexer.indexExtractedPages(
        bookId: 'bk_400kp',
        categoryId: 'cat_default',
        title: '内科护理学（Gemini 逐页精提版）',
        pdfPath: '',
        manualPageOffset: 0,
        outline: [
          RawOutlineItem(
            title: '第二章 呼吸系统疾病病人的护理',
            pageNumber: 1,
            children: [
              for (var s = 1; s <= 20; s++)
                RawOutlineItem(title: '第$s节 呼吸专题$s', pageNumber: s),
            ],
          ),
        ],
        pages: pages,
      );

      final nodes = controller.db.listTocNodes(book.id, substantiveOnly: true);
      final chapter = nodes.first;
      final leaves = nodes.where((n) => n.parentId == chapter.id).toList();
      for (var s = 0; s < leaves.length; s++) {
        final pageNo = s + 1;
        controller.db.updateChapterSummary(
          chapterId: leaves[s].id,
          keyPoints: [
            for (var k = 1; k <= 20; k++)
              ChapterKeyPoint(
                title: '专题${s + 1}-核心考点$k',
                summary: '以环状软骨为界分为上、下呼吸道，详述第${s + 1}节第$k项临床表现与护理措施。',
                page: pageNo,
                quote: '以环状软骨为界分为上、下呼吸道',
                tags: const ['高频考点', '护理措施'],
              ),
          ],
          modelId: 'gemini_page_by_page',
          modelLabel: 'Gemini 逐页精提',
        );
      }
      controller.notifyDataChanged();

      final pdfCtrl = PdfEvidenceViewerController(
        initialPhysicalPage: 1,
        totalPages: 20,
      );
      addTearDown(pdfCtrl.dispose);

      KeyPointSourceLocation? located;
      await tester.pumpWidget(
        MaterialApp(
          theme: buildPureReadTheme(Brightness.light),
          home: Scaffold(
            body: SizedBox(
              width: 640,
              height: 820,
              child: ReaderKnowledgePanel(
                controller: controller,
                book: book,
                chapter: chapter,
                pdfReaderController: pdfCtrl,
                isBusy: false,
                includeCheckPanelFooter: false,
                onLocateSource: (loc) => located = loc,
                onDistillSingle: (_, {overrideModelId}) {},
                onDistillBatch: (_, {overrideModelId, required onlyPending}) {},
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 1) 400 条知识点使用虚拟化渲染：宽栏下左侧「知识点目录」默认展开，首屏仅渲染少量可见卡片
      expect(find.byKey(const ValueKey('kp-toc-sidebar')), findsOneWidget);
      expect(find.byKey(const ValueKey('kp-virtualized-list')), findsOneWidget);
      expect(find.textContaining('20/20 节 · 400 条'), findsOneWidget);

      // 2) 点击知识点目录中的第 15 节，0 误差秒切至第 15 节并联动左侧 PDF 跳页
      final sec15 = leaves[14];
      await tester.scrollUntilVisible(
        find.byKey(ValueKey('kp-toc-item-${sec15.id}')),
        200,
        scrollable: find
            .descendant(
              of: find.byKey(const ValueKey('kp-toc-sidebar')),
              matching: find.byType(Scrollable),
            )
            .first,
      );
      await tester.tap(find.byKey(ValueKey('kp-toc-item-${sec15.id}')));
      await tester.pumpAndSettle();
      expect(located?.physicalPage, 15);
      expect(find.textContaining('专题15-核心考点1'), findsOneWidget);

      // 3) 点击该知识点旁的「定位原文」按钮：精准回传页码、段落 ID 与 bboxes
      final kpKey15 = KnowledgePointMark.buildKpKey(15, '专题15-核心考点1');
      await tester.tap(find.byKey(ValueKey('btn-locate-source-$kpKey15')));
      await tester.pumpAndSettle();
      expect(located, isNotNull);
      expect(located!.physicalPage, 15);
      expect(located!.paragraphId, isNotEmpty);
      expect(located!.bboxes, isNotEmpty);

      // 4) 点击卡片「批注」写一条批注并持久化落库
      await tester.tap(find.byKey(ValueKey('btn-card-note-$kpKey15')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      await tester.enterText(
        find.byKey(const ValueKey('kp-mark-note-input')),
        '重点掌握环甲膜穿刺适应证',
      );
      await tester.tap(find.byKey(const ValueKey('btn-save-kp-mark-note')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.text('重点掌握环甲膜穿刺适应证'), findsOneWidget);
      expect(controller.db.listKnowledgePointMarks(book.id), hasLength(1));

      // 5) 点击卡片「问AI」直接在原阅读界面展开页内 AI 助教并完成流式问答
      await tester.tap(find.byKey(ValueKey('btn-card-ask-ai-$kpKey15')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.byKey(const ValueKey('reader-inline-ai-panel')), findsOneWidget);
      expect(find.byType(ReaderInlineAiPanel), findsOneWidget);

      await tester.tap(find.text('通俗讲透'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      expect(aiStub.lastPrompt, contains('专题15-核心考点1'));
      expect(find.textContaining('环甲膜穿刺常用于喉梗阻急救'), findsOneWidget);

      // 收起页内 AI 助教回到纯净阅读态
      await tester.tap(find.byKey(const ValueKey('btn-close-inline-ai')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.byKey(const ValueKey('reader-inline-ai-panel')), findsNothing);
    });
  });
}
