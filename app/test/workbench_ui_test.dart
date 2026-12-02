import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:pureread/ai/deepseek_client.dart';
import 'package:pureread/ai/local_llm/llm_model_registry.dart';
import 'package:pureread/ai/local_llm/llm_provider_router.dart';
import 'package:pureread/ai/local_llm/local_llm_runtime_manager.dart';
import 'package:pureread/ai/local_llm/local_model_manager.dart';
import 'package:pureread/ai/sse.dart';
import 'package:pureread/data/pureread_db.dart';
import 'package:pureread/evidence/evidence_qa_service.dart';
import 'package:pureread/indexing/book_indexer.dart';
import 'package:pureread/indexing/toc_parser.dart';
import 'package:pureread/secrets/secret_store.dart';
import 'package:pureread/state/pureread_controller.dart';
import 'package:pureread/theme/pureread_theme.dart';
import 'package:pureread/ui/liquid_glass.dart';
import 'package:pureread/ui/search_workbench_page.dart';

/// 最小合法 1×1 透明 PNG 字节（用于测试图片缩略图与 base64 多模态编码）。
final Uint8List _tinyPngBytes = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+X2dIAAAAASUVORK5CYII=',
);

class _MemSecretStore extends SecretStore {
  _MemSecretStore(this.apiKey);
  String? apiKey;

  @override
  Future<String?> read() async => apiKey;

  @override
  Future<void> write(String? value) async => apiKey = value;
}

class _CapturingCloudClient extends DeepSeekClient {
  _CapturingCloudClient({
    required this.onCall,
    this.rejectVision = false,
  });

  final String Function(List<AiMessage> messages, String? systemPrompt) onCall;
  final bool rejectVision;
  int callCount = 0;
  List<AiMessage> lastMessages = const [];
  String lastSystemPrompt = '';
  bool sawImagesOnFirstCall = false;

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
    callCount++;
    if (callCount == 1) {
      sawImagesOnFirstCall = messages.any((m) => m.hasImages);
    }
    lastMessages = messages;
    lastSystemPrompt = systemPrompt ?? '';
    if (rejectVision && messages.any((m) => m.hasImages)) {
      throw AiVisionUnsupportedError(
        'unknown variant `image_url`, expected `text`',
      );
    }
    final reply = onCall(messages, systemPrompt);
    onDelta(ChatDelta(content: reply));
    onDelta(const ChatDelta(done: true, finishReason: 'stop'));
  }
}

class _FakeLocalHandle implements LocalLlmEngineHandle {
  _FakeLocalHandle(this.output, this.capturedPrompts);
  final String output;
  final List<String> capturedPrompts;

  @override
  Stream<String> generateStream(
    String prompt, {
    required LocalLlmInferenceOptions options,
  }) async* {
    capturedPrompts.add(prompt);
    yield output;
  }

  @override
  Future<int?> countTokens(String prompt) async => null;

  @override
  void cancelGeneration() {}

  @override
  Future<void> dispose() async {}
}

Future<void> _pumpUntilFound(
  WidgetTester tester,
  Finder finder, {
  int maxTries = 60,
}) async {
  for (var i = 0; i < maxTries; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 15)),
    );
    await tester.pump(const Duration(milliseconds: 16));
    if (finder.evaluate().isNotEmpty) return;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('1) 问答引用链路：书本限定、文件注入、图片多模态与优雅降级', () {
    test('引用单本/多本书本严格限定与均衡召回范围', () async {
      final db = await PureReadDb.open(':memory:');
      addTearDown(db.close);
      final indexer = BookIndexer(db: db, booksStorageDir: Directory.systemTemp);

      indexer.indexExtractedPages(
        bookId: 'bk_cardio',
        categoryId: 'cat_default',
        title: '心血管内科学',
        discipline: '心内科',
        pdfPath: 'cardio.pdf',
        outline: const [RawOutlineItem(title: '第一章 心房颤动', pageNumber: 1)],
        pages: const [
          ExtractedPageData(
            physicalPage: 1,
            fullText: '房颤患者抗凝治疗推荐使用华法林或新型口服抗凝药，需监测凝血指标。',
            paragraphs: [
              (
                text: '房颤患者抗凝治疗推荐使用华法林或新型口服抗凝药，需监测凝血指标。',
                bboxes: [],
              ),
            ],
          ),
        ],
      );

      indexer.indexExtractedPages(
        bookId: 'bk_neuro',
        categoryId: 'cat_default',
        title: '神经病学手册',
        discipline: '神经内科',
        pdfPath: 'neuro.pdf',
        outline: const [RawOutlineItem(title: '第一章 脑卒中', pageNumber: 1)],
        pages: const [
          ExtractedPageData(
            physicalPage: 1,
            fullText: '缺血性卒中二级预防抗凝治疗需根据心源性栓塞风险个体化选择方案。',
            paragraphs: [
              (
                text: '缺血性卒中二级预防抗凝治疗需根据心源性栓塞风险个体化选择方案。',
                bboxes: [],
              ),
            ],
          ),
        ],
      );

      final client = _CapturingCloudClient(
        onCall: (msgs, _) => '依据原书，房颤抗凝推荐华法林 [心血管内科学 P.1]。',
      );
      final qa = EvidenceQaService(
        db: db,
        router: LlmProviderRouter(cloudClientFactory: () => client),
      );

      // 仅限定心血管内科学：不能召回神经病学手册
      final packetA = qa.prepareEvidencePacket(
        '抗凝治疗',
        bookIds: const ['bk_cardio'],
      );
      expect(packetA.hits, isNotEmpty);
      expect(
        packetA.hits.every((h) => h.paragraph.bookId == 'bk_cardio'),
        isTrue,
      );

      // 同时引用两本书：均衡包含两本书证据
      final packetBoth = qa.prepareEvidencePacket(
        '抗凝治疗',
        bookIds: const ['bk_cardio', 'bk_neuro'],
      );
      final recalledBookIds = packetBoth.hits
          .map((h) => h.paragraph.bookId)
          .toSet();
      expect(recalledBookIds, containsAll(['bk_cardio', 'bk_neuro']));

      // 通过 askWithEvidence 传入书本附件并校验消息气泡引用标签持久化还原
      final bookA = db.getBook('bk_cardio')!;
      final turn = await qa.askWithEvidence(
        question: '抗凝治疗怎么选择',
        providerModelId: deepseekCloudModelId,
        cloudBaseUrl: 'https://api.example.com/v1',
        cloudApiKey: 'test-key',
        cloudModelName: 'deepseek-chat',
        attachments: [QaAttachment.book(bookA)],
        onPartial: (_) {},
      );
      expect(turn.hasEvidence, isTrue);
      expect(turn.citations.every((c) => c.bookId == 'bk_cardio'), isTrue);
      final decoded = QaAttachmentCodec.decodeQuestion(turn.question);
      expect(decoded.question, '抗凝治疗怎么选择');
      expect(decoded.refs, hasLength(1));
      expect(decoded.refs.first.title, '心血管内科学');
    });

    test('引用文本与 PDF 文件读取后注入问答上下文，并可还原附件标签', () async {
      final tmp = await Directory.systemTemp.createTemp('pureread_attach_');
      addTearDown(() => tmp.delete(recursive: true));

      final mdFile = File(p.join(tmp.path, 'study_notes.md'));
      await mdFile.writeAsString(
        '# 复习笔记\n急性肺栓塞高危患者首选静脉溶栓，常规剂量 rt-PA 50mg 持续泵入 2h。',
      );
      final fakePdfFile = File(p.join(tmp.path, 'guideline.pdf'));
      await fakePdfFile.writeAsBytes([0x25, 0x50, 0x44, 0x46]);

      final mdAtt = await QaAttachmentLoader.loadFile(mdFile.path);
      expect(mdAtt.kind, QaAttachmentKind.file);
      expect(mdAtt.title, 'study_notes.md');
      expect(mdAtt.extractedText, contains('rt-PA 50mg'));

      final pdfAtt = await QaAttachmentLoader.loadFile(
        fakePdfFile.path,
        pdfTextExtractor: (_) async => '指南要点：低分子肝素按体重 100 IU/kg 皮下注射。',
      );
      expect(pdfAtt.extractedText, contains('100 IU/kg'));

      final db = await PureReadDb.open(':memory:');
      addTearDown(db.close);
      final client = _CapturingCloudClient(
        onCall: (msgs, _) => '依据附件 [study_notes.md]，推荐 rt-PA 50mg 持续泵入 2h。',
      );
      final qa = EvidenceQaService(
        db: db,
        router: LlmProviderRouter(cloudClientFactory: () => client),
      );

      final turn = await qa.askWithEvidence(
        question: '附件里的剂量是多少？',
        providerModelId: deepseekCloudModelId,
        cloudBaseUrl: 'https://api.example.com/v1',
        cloudApiKey: 'test-key',
        cloudModelName: 'deepseek-chat',
        attachments: [mdAtt, pdfAtt],
        onPartial: (_) {},
      );

      expect(turn.hasEvidence, isTrue);
      expect(client.lastMessages.single.content, contains('study_notes.md'));
      expect(client.lastMessages.single.content, contains('rt-PA 50mg'));
      expect(client.lastMessages.single.content, contains('100 IU/kg'));
      expect(qa.attachmentsForTurn(turn), hasLength(2));
    });

    test('图片构造标准 OpenAI vision content blocks，且云端/本地纯文本模型优雅降级并明确提示', () async {
      final tmp = await Directory.systemTemp.createTemp('pureread_vision_');
      addTearDown(() => tmp.delete(recursive: true));
      final imgFile = File(p.join(tmp.path, 'ecg.png'));
      await imgFile.writeAsBytes(_tinyPngBytes);
      final noteFile = File(p.join(tmp.path, 'case.txt'));
      await noteFile.writeAsString('患者窦性心动过速，心率 118 次/分。');

      final imgAtt = await QaAttachmentLoader.loadImage(imgFile.path);
      final noteAtt = await QaAttachmentLoader.loadFile(noteFile.path);

      // 1) 验证 OpenAI vision content blocks 结构
      final msg = AiMessage(
        role: 'user',
        content: '请分析这张心电图',
        imageDataUrls: [imgAtt.imageDataUrl!],
      );
      final json = msg.toJson();
      expect(json['content'], isA<List>());
      final blocks = json['content'] as List;
      expect(blocks, hasLength(2));
      expect((blocks[0] as Map)['type'], 'text');
      expect((blocks[1] as Map)['type'], 'image_url');
      expect(
        ((blocks[1] as Map)['image_url'] as Map)['url'],
        startsWith('data:image/png;base64,'),
      );

      final db = await PureReadDb.open(':memory:');
      addTearDown(db.close);

      // 2) 支持视觉的云端模型：直接发送图片并成功返回
      final visionClient = _CapturingCloudClient(
        rejectVision: false,
        onCall: (msgs, _) => '图像显示标准导联波形清晰。',
      );
      final visionQa = EvidenceQaService(
        db: db,
        router: LlmProviderRouter(cloudClientFactory: () => visionClient),
      );
      String? visionNotice;
      final visionTurn = await visionQa.askWithEvidence(
        question: '请读图',
        providerModelId: deepseekCloudModelId,
        cloudBaseUrl: 'https://api.example.com/v1',
        cloudApiKey: 'key',
        cloudModelName: 'gpt-4o',
        attachments: [imgAtt],
        onNotice: (n) => visionNotice = n,
        onPartial: (_) {},
      );
      expect(visionClient.sawImagesOnFirstCall, isTrue);
      expect(visionNotice, isNull);
      expect(visionTurn.hasEvidence, isTrue);
      expect(visionTurn.answer, contains('波形清晰'));

      // 3) 不支持视觉的云端模型 + 图文混合附件：捕获 AiVisionUnsupportedError 后自动降级纯文本重发并提示
      final textOnlyCloud = _CapturingCloudClient(
        rejectVision: true,
        onCall: (msgs, _) => '依据 case.txt，患者心率 118 次/分。',
      );
      final mixedQa = EvidenceQaService(
        db: db,
        router: LlmProviderRouter(cloudClientFactory: () => textOnlyCloud),
      );
      String? cloudDowngradeNotice;
      final mixedTurn = await mixedQa.askWithEvidence(
        question: '结合病例和图片总结',
        providerModelId: deepseekCloudModelId,
        cloudBaseUrl: 'https://api.example.com/v1',
        cloudApiKey: 'key',
        cloudModelName: 'deepseek-chat',
        attachments: [noteAtt, imgAtt],
        onNotice: (n) => cloudDowngradeNotice = n,
        onPartial: (_) {},
      );
      expect(textOnlyCloud.sawImagesOnFirstCall, isTrue);
      expect(textOnlyCloud.callCount, 2);
      expect(textOnlyCloud.lastMessages.any((m) => m.hasImages), isFalse);
      expect(cloudDowngradeNotice, contains('不支持直接读取图片'));
      expect(mixedTurn.answer, contains('提示：'));
      expect(mixedTurn.answer, contains('118 次/分'));

      // 4) 本地纯文本 Qwen3 模型 + 纯图附件：绝不静默丢图或崩溃，给出明确降级指引
      final modelDir = Directory(p.join(tmp.path, 'models'))..createSync();
      File(
        p.join(modelDir.path, LlmModelRegistry.qwen306bLocal.fileName),
      ).writeAsBytesSync([1, 2, 3]);
      final localMgr = LocalModelManager(
        modelsDirectoryProvider: () async => modelDir,
        verifySha256: false,
        catalogOverride: [
          LlmModelSpec(
            id: qwen306bLocalModelId,
            displayName: 'Qwen3 0.6B',
            shortBadge: '轻量',
            providerKind: LlmProviderKind.localLlamaCpp,
            description: '',
            fileName: LlmModelRegistry.qwen306bLocal.fileName,
            expectedBytes: 3,
            requiresNoThinkDirective: true,
          ),
        ],
      );
      await localMgr.refresh();
      final capturedLocalPrompts = <String>[];
      final localRuntime = LocalLlmRuntimeManager(
        modelManager: localMgr,
        idleTimeout: Duration.zero,
        engineLoader: (_, _, _) async =>
            _FakeLocalHandle('本地文本回答', capturedLocalPrompts),
      );
      addTearDown(localRuntime.dispose);

      final localQa = EvidenceQaService(
        db: db,
        router: LlmProviderRouter(
          modelManager: localMgr,
          runtimeManager: localRuntime,
        ),
      );
      String? localNotice;
      final localImgOnlyTurn = await localQa.askWithEvidence(
        question: '这张图里有什么？',
        providerModelId: qwen306bLocalModelId,
        cloudBaseUrl: '',
        cloudApiKey: '',
        cloudModelName: '',
        attachments: [imgAtt],
        onNotice: (n) => localNotice = n,
        onPartial: (_) {},
      );
      expect(localNotice, contains('仅支持纯文本'));
      expect(localImgOnlyTurn.hasEvidence, isFalse);
      expect(localImgOnlyTurn.answer, contains('ecg.png'));
      expect(capturedLocalPrompts, isEmpty);
    });

    test('换模型重答完整保留文件与图片附件上下文，支持视觉切换与纯文本降级提示', () async {
      final tmp = await Directory.systemTemp.createTemp('pureread_reanswer_');
      addTearDown(() => tmp.delete(recursive: true));

      final noteFile = File(p.join(tmp.path, 'lab_report.md'));
      await noteFile.writeAsString('检验报告：血钾 6.4 mmol/L，提示高钾血症。');
      final imgFile = File(p.join(tmp.path, 'ekg_tall_t.png'));
      await imgFile.writeAsBytes(_tinyPngBytes);

      final noteAtt = await QaAttachmentLoader.loadFile(noteFile.path);
      final imgAtt = await QaAttachmentLoader.loadImage(imgFile.path);

      final modelDir = Directory(p.join(tmp.path, 'models'))..createSync();
      File(
        p.join(modelDir.path, LlmModelRegistry.qwen306bLocal.fileName),
      ).writeAsBytesSync([1, 2, 3]);
      final localMgr = LocalModelManager(
        modelsDirectoryProvider: () async => modelDir,
        verifySha256: false,
        catalogOverride: [
          LlmModelSpec(
            id: qwen306bLocalModelId,
            displayName: 'Qwen3 0.6B',
            shortBadge: '轻量',
            providerKind: LlmProviderKind.localLlamaCpp,
            description: '',
            fileName: LlmModelRegistry.qwen306bLocal.fileName,
            expectedBytes: 3,
            requiresNoThinkDirective: true,
          ),
        ],
      );
      await localMgr.refresh();

      final localPrompts = <String>[];
      final localRuntime = LocalLlmRuntimeManager(
        modelManager: localMgr,
        idleTimeout: Duration.zero,
        engineLoader: (_, _, _) async =>
            _FakeLocalHandle('依据检验报告血钾 6.4 mmol/L，属高钾血症。', localPrompts),
      );
      addTearDown(localRuntime.dispose);

      final visionClient = _CapturingCloudClient(
        rejectVision: false,
        onCall: (msgs, _) => '视觉模型识别到心电图呈高尖 T 波，与附件血钾 6.4 mmol/L 一致。',
      );

      final db = await PureReadDb.open(':memory:');
      addTearDown(db.close);
      final qa = EvidenceQaService(
        db: db,
        router: LlmProviderRouter(
          modelManager: localMgr,
          runtimeManager: localRuntime,
          cloudClientFactory: () => visionClient,
        ),
      );

      // 场景 A：纯图先由本地纯文本模型拦截降级 -> 换用支持视觉的云端模型重答，应真实发送 imageDataUrls
      final initialImgTurn = await qa.askWithEvidence(
        question: '心电图有什么特征？',
        providerModelId: qwen306bLocalModelId,
        cloudBaseUrl: '',
        cloudApiKey: '',
        cloudModelName: '',
        attachments: [imgAtt],
        onPartial: (_) {},
      );
      expect(initialImgTurn.hasEvidence, isFalse);

      final comparedWithVision = await qa.reanswerForComparison(
        originalTurn: initialImgTurn,
        alternateModelId: deepseekCloudModelId,
        cloudBaseUrl: 'https://api.example.com/v1',
        cloudApiKey: 'key',
        cloudModelName: 'gpt-4o',
        onPartial: (_) {},
      );
      expect(visionClient.sawImagesOnFirstCall, isTrue);
      expect(comparedWithVision.comparisonAnswer, contains('高尖 T 波'));

      // 场景 B：图文混合先由云端视觉模型作答（书库无命中）-> 换用本地纯文本模型重答，
      // 必须完整注入原 lab_report.md 文件内容并给出明确视觉降级提示，绝不退化为无附件通用知识
      final initialMixedTurn = await qa.askWithEvidence(
        question: '结合检验报告与心电图分析',
        providerModelId: deepseekCloudModelId,
        cloudBaseUrl: 'https://api.example.com/v1',
        cloudApiKey: 'key',
        cloudModelName: 'gpt-4o',
        attachments: [noteAtt, imgAtt],
        onPartial: (_) {},
      );
      String? compareNotice;
      final comparedWithLocal = await qa.reanswerForComparison(
        originalTurn: initialMixedTurn,
        alternateModelId: qwen306bLocalModelId,
        cloudBaseUrl: '',
        cloudApiKey: '',
        cloudModelName: '',
        onNotice: (n) => compareNotice = n,
        onPartial: (_) {},
      );
      expect(compareNotice, contains('仅支持纯文本'));
      expect(localPrompts, isNotEmpty);
      expect(localPrompts.last, contains('lab_report.md'));
      expect(localPrompts.last, contains('6.4 mmol/L'));
      expect(comparedWithLocal.comparisonAnswer, contains('提示：'));
      expect(comparedWithLocal.comparisonAnswer, contains('6.4 mmol/L'));
    });
  });

  group('2) 极简 AI 首页与轻量 + 引用菜单：图标/鼓励语/对话框、2字菜单、附件增删与窄屏无溢出', () {
    testWidgets('验证极简 AI 首页、极简 2 字 + 菜单、附件增删、对话流切换与 360px/1280px 无 overflow', (
      tester,
    ) async {
      final tmp = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('pureread_wb_ui_'),
      ))!;
      addTearDown(() => tester.runAsync(() => tmp.delete(recursive: true)));

      late File sampleMd;
      late File samplePng;
      late PureReadController controller;

      await tester.runAsync(() async {
        sampleMd = File(p.join(tmp.path, 'heart_notes.md'));
        await sampleMd.writeAsString('心衰急性加重期利尿剂常用呋塞米静脉推注。');
        samplePng = File(p.join(tmp.path, 'chest_xray.png'));
        await samplePng.writeAsBytes(_tinyPngBytes);

        controller = await PureReadController.bootstrap(
          rootDirOverride: tmp,
          secretsOverride: _MemSecretStore('test-key'),
          routerOverride: LlmProviderRouter(
            cloudClientFactory: () => _CapturingCloudClient(
              rejectVision: true,
              onCall: (msgs, _) => '依据 heart_notes.md 与原书，急性期可使用呋塞米 [内科学精要 P.1]。',
            ),
          ),
        );
        controller.indexer.indexExtractedPages(
          bookId: 'bk_med',
          categoryId: 'cat_default',
          title: '内科学精要',
          discipline: '内科学',
          pdfPath: '',
          outline: const [RawOutlineItem(title: '第一章 心力衰竭', pageNumber: 1)],
          pages: const [
            ExtractedPageData(
              physicalPage: 1,
              fullText: '心力衰竭容量负荷过重首选袢利尿剂呋塞米。',
              paragraphs: [
                (text: '心力衰竭容量负荷过重首选袢利尿剂呋塞米。', bboxes: []),
              ],
            ),
          ],
        );
        controller.notifyDataChanged();
      });
      addTearDown(() => tester.runAsync(() async => controller.dispose()));

      var libraryOpened = 0;
      var settingsOpened = 0;

      // 在极窄手机屏 360x800 下进行全流程交互与防溢出验证
      await tester.binding.setSurfaceSize(const Size(360, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.pumpWidget(
        MaterialApp(
          theme: buildPureReadTheme(Brightness.light),
          home: Scaffold(
            body: SafeArea(
              child: SearchWorkbenchPage(
                controller: controller,
                onOpenLibrary: () => libraryOpened++,
                onOpenSettings: () => settingsOpened++,
                onOpenChapterInLibrary: (_, _, _) {},
                filePickerOverride: () async => [sampleMd.path],
                imagePickerOverride: () async => [samplePng.path],
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 1. 极简顶栏与 AI 首页空态：无左侧三条杠，右上角为三个透明玻璃小圆圈（+ / 文库 / 设置）
      final topBar = find.byKey(const ValueKey('workbench-top-bar'));
      expect(topBar, findsOneWidget);
      expect(tester.getSize(topBar).height, lessThanOrEqualTo(56));
      expect(find.byKey(const ValueKey('btn-open-drawer')), findsNothing);
      expect(find.byKey(const ValueKey('btn-chat-projects')), findsOneWidget);
      expect(find.byKey(const ValueKey('btn-open-library')), findsOneWidget);
      expect(find.byKey(const ValueKey('btn-open-settings')), findsOneWidget);
      expect(find.byKey(const ValueKey('home-app-icon')), findsOneWidget);
      expect(find.byKey(const ValueKey('home-greeting-text')), findsOneWidget);
      expect(find.byKey(const ValueKey('study-capsule-continue')), findsNothing);
      expect(find.text('最近阅读'), findsNothing);
      expect(find.text('书库为空'), findsNothing);
      expect(find.text('PureRead'), findsNothing);
      expect(find.textContaining('循证'), findsNothing);
      expect(find.textContaining('FTS5'), findsNothing);

      // 移动端空态下，对话框在屏幕下半区、鼓励语在对话框上方
      final greetingTop = tester.getTopLeft(find.byKey(const ValueKey('home-greeting-text'))).dy;
      final composerTop = tester.getTopLeft(find.byKey(const ValueKey('search-composer-pod'))).dy;
      expect(composerTop, greaterThan(greetingTop));

      await tester.tap(find.byKey(const ValueKey('btn-open-library')));
      await tester.pump();
      expect(libraryOpened, 1);

      await tester.tap(find.byKey(const ValueKey('btn-open-settings')));
      await tester.pump();
      expect(settingsOpened, 1);

      // 1.5 验证右上角 `+` 透明玻璃小圆圈：新建对话项目（关联书本）、展示项目胶囊、切回自由对话
      await tester.tap(find.byKey(const ValueKey('btn-chat-projects')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('chat-projects-sheet')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('btn-new-project')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('chat-project-editor-dialog')), findsOneWidget);
      await tester.enterText(find.byKey(const ValueKey('input-project-name')), '心衰专题复习');
      await tester.enterText(
        find.byKey(const ValueKey('input-project-instruction')),
        '重点整理利尿剂用量',
      );
      await tester.tap(find.byKey(const ValueKey('project-book-chip-bk_med')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('btn-confirm-save-project')));
      await tester.pumpAndSettle();

      // 进入项目后：左上角显示项目胶囊，输入框自动挂载项目关联的书本
      expect(find.byKey(const ValueKey('active-project-pill')), findsOneWidget);
      expect(find.text('心衰专题复习'), findsWidgets);
      expect(find.byKey(const ValueKey('attachment-chip-book:bk_med')), findsOneWidget);

      // 点项目胶囊上的 × 退出项目，回到干净自由对话首页
      await tester.tap(find.byKey(const ValueKey('btn-exit-project')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('active-project-pill')), findsNothing);
      expect(find.byKey(const ValueKey('attachment-chip-book:bk_med')), findsNothing);

      // 2. 输入框内保留 + 号与内置模型选择器，不含搜索放大镜
      final composer = find.byKey(const ValueKey('search-composer-pod'));
      expect(composer, findsOneWidget);
      expect(
        find.descendant(
          of: composer,
          matching: find.byKey(const ValueKey('btn-composer-attach')),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: composer,
          matching: find.byIcon(Icons.add_rounded),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: composer,
          matching: find.byIcon(Icons.search_rounded),
        ),
        findsNothing,
      );
      expect(
        find.descendant(
          of: composer,
          matching: find.byKey(const ValueKey('model-switch-capsule')),
        ),
        findsOneWidget,
      );

      // 3. 点击 + 紧贴加号上方展开零暗屏极简 3 项浮层（仅 2 字标签：文件 / 图片 / 书库，无副标题与长标题）
      final attachBtn = find.byKey(const ValueKey('btn-composer-attach'));
      final plusRect = tester.getRect(attachBtn);
      await tester.tap(attachBtn);
      await tester.pumpAndSettle();
      final sheet = find.byKey(const ValueKey('attach-reference-sheet'));
      expect(sheet, findsOneWidget);
      final sheetRect = tester.getRect(sheet);
      // 验证紧贴 + 按钮上方展开且左对齐
      expect(sheetRect.bottom, lessThanOrEqualTo(plusRect.top));
      expect(plusRect.top - sheetRect.bottom, lessThanOrEqualTo(18));
      expect((sheetRect.left - plusRect.left).abs(), lessThanOrEqualTo(6));
      // 验证零暗屏（barrierColor 为透明）
      final sheetElement = tester.element(sheet);
      final sheetRoute = ModalRoute.of(sheetElement);
      expect(sheetRoute?.barrierColor, Colors.transparent);

      expect(find.descendant(of: sheet, matching: find.text('文件')), findsOneWidget);
      expect(find.descendant(of: sheet, matching: find.text('图片')), findsOneWidget);
      expect(find.descendant(of: sheet, matching: find.text('书库')), findsOneWidget);
      expect(find.descendant(of: sheet, matching: find.text('添加引用')), findsNothing);
      expect(
        find.descendant(of: sheet, matching: find.textContaining('TXT / MD')),
        findsNothing,
      );
      // 竖排顺序：文件 -> 图片 -> 书库
      final fileTop = tester.getTopLeft(find.byKey(const ValueKey('attach-option-file'))).dy;
      final imgTop = tester.getTopLeft(find.byKey(const ValueKey('attach-option-image'))).dy;
      final bookTop = tester.getTopLeft(find.byKey(const ValueKey('attach-option-book'))).dy;
      expect(fileTop, lessThan(imgTop));
      expect(imgTop, lessThan(bookTop));
      // 整个三项弹层仅包含 3 个 2 字 Text 节点（极端简洁）
      expect(
        find.descendant(of: sheet, matching: find.byType(Text)),
        findsNWidgets(3),
      );

      // 进入「书库」子页勾选 -> 返回主菜单确认数字徽标实时更新
      await tester.tap(find.byKey(const ValueKey('attach-option-book')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('book-picker-sheet')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('book-pick-item-bk_med')));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('btn-book-picker-back')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('attach-reference-sheet')), findsOneWidget);
      expect(find.byKey(const ValueKey('attach-book-count-badge')), findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('attach-book-count-badge')),
          matching: find.text('1'),
        ),
        findsOneWidget,
      );

      // 再次进入取消勾选后再返回主菜单：确认角标消失，再重新勾选并完成
      await tester.tap(find.byKey(const ValueKey('attach-option-book')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('book-pick-item-bk_med')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('btn-book-picker-back')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('attach-book-count-badge')), findsNothing);

      await tester.tap(find.byKey(const ValueKey('attach-option-book')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('book-pick-item-bk_med')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('btn-book-picker-done')));
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey('attachment-chip-book:bk_med')),
        findsOneWidget,
      );

      // 4. 点击 + -> 选择「文件」，验证附件 chip 出现
      await tester.tap(find.byKey(const ValueKey('btn-composer-attach')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('attach-option-file')));
      final fileChip = find.byKey(
        ValueKey('attachment-chip-file:${sampleMd.path}'),
      );
      await _pumpUntilFound(tester, fileChip);
      await tester.pumpAndSettle();
      expect(fileChip, findsOneWidget);

      // 5. 点击 + -> 选择「图片」：
      // 默认主力模型 DeepSeek Flash 原生支持多模态识图（不弹纯文本提示），
      // 切至纯文本旗舰 DeepSeek V4 Pro 后应立即展示纯文本识图轻提示。
      await tester.tap(find.byKey(const ValueKey('btn-composer-attach')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('attach-option-image')));
      final imgChip = find.byKey(
        ValueKey('attachment-chip-image:${samplePng.path}'),
      );
      await _pumpUntilFound(tester, imgChip);
      await tester.pumpAndSettle();
      expect(imgChip, findsOneWidget);
      expect(
        find.descendant(of: imgChip, matching: find.byType(Image)),
        findsOneWidget,
      );
      expect(find.byKey(const ValueKey('composer-vision-hint')), findsNothing);

      await tester.runAsync(
        () => controller.selectModel(deepseekV4ProCloudModelId),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('composer-vision-hint')), findsOneWidget);

      // 6. 发送混合引用提问 -> 平滑切换为消息流 + 底部输入框（空态英雄区收起）
      await tester.enterText(
        find.byKey(const ValueKey('search-main-input')),
        '呋塞米怎么用？',
      );
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('btn-ask-evidence')));
      await _pumpUntilFound(tester, find.textContaining('不支持直接读取图片'));
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('home-hero-greeting')), findsNothing);
      expect(find.text('呋塞米怎么用？'), findsOneWidget);
      expect(find.textContaining('heart_notes.md'), findsWidgets);
      expect(find.textContaining('chest_xray.png'), findsWidgets);
      expect(find.textContaining('不支持直接读取图片'), findsWidgets);

      // 临时文件与图片发完自动清理，书本范围保留并支持点 × 移除
      expect(imgChip, findsNothing);
      expect(
        find.byKey(const ValueKey('attachment-chip-book:bk_med')),
        findsOneWidget,
      );
      await tester.tap(
        find.byKey(const ValueKey('attachment-remove-book:bk_med')),
      );
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('attachment-chip-book:bk_med')),
        findsNothing,
      );

      // 点击右上角 `+` -> 「新对话」开启干净新对话（历史对话保留不丢失）-> 回到极简 AI 首页
      await tester.tap(find.byKey(const ValueKey('btn-chat-projects')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('chat-projects-sheet')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('btn-new-chat')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('home-hero-greeting')), findsOneWidget);

      // 7. 切至 390x844 标准手机屏与 1280x840 桌面宽屏（桌面端空态居中展示）验证零 overflow
      await tester.binding.setSurfaceSize(const Size(390, 844));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('model-switch-capsule')));
      await tester.pumpAndSettle();
      expect(find.text('模型设置…'), findsOneWidget);
      await tester.tapAt(const Offset(10, 10));
      await tester.pumpAndSettle();

      await tester.binding.setSurfaceSize(const Size(1280, 840));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('home-hero-greeting')), findsOneWidget);
      expect(find.byKey(const ValueKey('search-composer-pod')), findsOneWidget);

      // 桌面宽屏下：顶栏撑满窗口宽度、右上角玻璃圆圈靠右对齐，主输入框居中限宽且禁用 GPU backdrop shader
      final wideTopBarRect = tester.getRect(
        find.byKey(const ValueKey('workbench-top-bar')),
      );
      final wideSettingsRect = tester.getRect(
        find.byKey(const ValueKey('btn-open-settings')),
      );
      final wideComposerRect = tester.getRect(
        find.byKey(const ValueKey('search-composer-pod')),
      );
      expect(wideTopBarRect.width, closeTo(1280, 0.5));
      expect(wideSettingsRect.right, greaterThanOrEqualTo(1250));
      expect(wideComposerRect.width, lessThanOrEqualTo(680));
      expect(wideComposerRect.center.dx, closeTo(640, 2.0));
      final composerGlass = tester.widget<LiquidGlassSurface>(
        find.byKey(const ValueKey('search-composer-pod')),
      );
      expect(composerGlass.enableShaderRefraction, isFalse);
      if (Platform.isWindows || Platform.isLinux || Platform.isMacOS) {
        expect(LiquidGlassShaderEngine.canUseBackdropShader, isFalse);
      }

      // 8. 桌面端 1280x800 与移动端 360x800：
      //    - 未艾特书时打字绝不显示匹配原文/全部/剂量/禁忌/表格，且保持首页空态与焦点；
      //    - 艾特书后打字才显示匹配原文（仍不含全部/剂量/禁忌/表格），全程复用 EditableTextState 不失焦。
      for (final surface in const [Size(1280, 800), Size(360, 800)]) {
        await tester.binding.setSurfaceSize(surface);
        await tester.pumpAndSettle();

        final inputFinder = find.byKey(const ValueKey('search-main-input'));
        await tester.tap(inputFinder);
        await tester.pump();
        final focusNode = tester.widget<TextField>(inputFinder).focusNode!;
        final initialEditable = tester.state<EditableTextState>(
          find.descendant(of: inputFinder, matching: find.byType(EditableText)),
        );
        expect(focusNode.hasFocus, isTrue);

        // 未艾特书输入 2 字“你好”：不显示匹配原文与筛选标签，保持首页空态和焦点
        await tester.enterText(inputFinder, '你好');
        await tester.pump();
        expect(find.byKey(const ValueKey('home-hero-greeting')), findsOneWidget);
        expect(find.byKey(const ValueKey('fts-latency-badge')), findsNothing);
        expect(find.textContaining('匹配原文'), findsNothing);
        expect(find.text('全部'), findsNothing);
        expect(find.text('剂量'), findsNothing);
        expect(find.text('禁忌'), findsNothing);
        expect(find.text('表格'), findsNothing);
        expect(focusNode.hasFocus, isTrue);

        // 通过 `@` 艾特书本后，再输入 2 字：触发空态 -> 匹配原文切换，保持原 EditableTextState 且不失焦
        await tester.enterText(inputFinder, '@');
        await tester.pump();
        expect(find.byKey(const ValueKey('mention-book-picker')), findsOneWidget);
        await tester.tap(find.byKey(const ValueKey('mention-book-item-bk_med')));
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('attachment-chip-book:bk_med')),
          findsOneWidget,
        );

        await tester.enterText(inputFinder, '呋');
        await tester.pump();
        expect(find.byKey(const ValueKey('home-hero-greeting')), findsOneWidget);
        expect(focusNode.hasFocus, isTrue);

        await tester.enterText(inputFinder, '呋塞');
        await tester.pump();
        expect(find.byKey(const ValueKey('home-hero-greeting')), findsNothing);
        expect(find.byKey(const ValueKey('fts-latency-badge')), findsOneWidget);
        expect(find.text('全部'), findsNothing);
        expect(find.text('剂量'), findsNothing);
        expect(find.text('禁忌'), findsNothing);
        expect(find.text('表格'), findsNothing);
        expect(focusNode.hasFocus, isTrue);
        expect(
          tester.state<EditableTextState>(
            find.descendant(
              of: inputFinder,
              matching: find.byType(EditableText),
            ),
          ),
          same(initialEditable),
        );

        // 移除书本引用：即使输入框仍有“呋塞”，匹配原文也立刻消失回到空态
        await tester.tap(
          find.byKey(const ValueKey('attachment-remove-book:bk_med')),
        );
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('fts-latency-badge')), findsNothing);
        expect(find.textContaining('匹配原文'), findsNothing);
        expect(find.byKey(const ValueKey('home-hero-greeting')), findsOneWidget);

        // 清空输入框，为下一轮尺寸测试复位
        await tester.enterText(inputFinder, '');
        await tester.pump();
      }

      // 9. 验证桌面宽屏居中态下 + 菜单依然紧贴加号正上方展开且零暗屏，且无 InkWell 暗色涟漪
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('btn-open-library')),
          matching: find.byType(InkWell),
        ),
        findsNothing,
      );

      await tester.binding.setSurfaceSize(const Size(1280, 840));
      await tester.pumpAndSettle();
      final widePlusRect = tester.getRect(
        find.byKey(const ValueKey('btn-composer-attach')),
      );
      await tester.tap(find.byKey(const ValueKey('btn-composer-attach')));
      await tester.pumpAndSettle();
      final wideSheet = find.byKey(const ValueKey('attach-reference-sheet'));
      expect(wideSheet, findsOneWidget);
      final wideSheetRect = tester.getRect(wideSheet);
      expect(wideSheetRect.bottom, lessThanOrEqualTo(widePlusRect.top));
      expect(widePlusRect.top - wideSheetRect.bottom, lessThanOrEqualTo(18));
      expect((wideSheetRect.left - widePlusRect.left).abs(), lessThanOrEqualTo(6));
      expect(
        ModalRoute.of(tester.element(wideSheet))?.barrierColor,
        Colors.transparent,
      );
      final bookInk = tester.widget<InkWell>(
        find.byKey(const ValueKey('attach-option-book')),
      );
      expect(bookInk.splashColor, Colors.transparent);
      await tester.tapAt(const Offset(10, 10));
      await tester.pumpAndSettle();
      expect(wideSheet, findsNothing);

      final err = tester.takeException();
      expect(
        err,
        isNull,
        reason: err is FlutterError ? err.toStringDeep() : '$err',
      );

      await tester.pumpWidget(const SizedBox.shrink());
    });
  });
}
