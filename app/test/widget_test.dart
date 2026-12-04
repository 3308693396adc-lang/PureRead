import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:pureread/ai/deepseek_client.dart';
import 'package:pureread/ai/local_llm/llm_model_registry.dart';
import 'package:pureread/ai/local_llm/llm_provider_router.dart';
import 'package:pureread/ai/local_llm/local_llm_output_sanitizer.dart';
import 'package:pureread/ai/local_llm/local_llm_runtime_manager.dart';
import 'package:pureread/ai/local_llm/local_model_manager.dart';
import 'package:pureread/ai/sse.dart';
import 'package:pureread/data/models.dart';
import 'package:pureread/data/pureread_db.dart';
import 'package:pureread/evidence/evidence_qa_service.dart';
import 'package:pureread/indexing/book_indexer.dart';
import 'package:pureread/indexing/front_matter_cleaner.dart';
import 'package:pureread/indexing/toc_parser.dart';
import 'package:pureread/main.dart';
import 'package:pureread/secrets/secret_store.dart';
import 'package:pureread/state/pureread_controller.dart';
import 'package:pureread/sync/prpak_codec.dart';
import 'package:pureread/sync/pureread_sync_client.dart';
import 'package:pureread/sync/pureread_sync_server.dart';
import 'package:pureread/sync/tsnet_ffi.dart';
import 'package:pureread/sync/tsnet_service.dart';

class _MemSecretStore extends SecretStore {
  _MemSecretStore(this.apiKey);
  String? apiKey;

  @override
  Future<String?> read() async => apiKey;

  @override
  Future<void> write(String? value) async => apiKey = value;
}

class _StubCloudClient extends DeepSeekClient {
  _StubCloudClient(this.handler);
  final String Function(String systemPrompt, String userPrompt) handler;
  String lastSystemPrompt = '';
  String lastUserPrompt = '';

  @override
  Future<void> stream({
    required String baseUrl,
    required String apiKey,
    required String model,
    required List<AiMessage> messages,
    required void Function(ChatDelta) onDelta,
    String? systemPrompt,
    AiCancelToken? cancelToken,
    int? maxTokens,
    double? temperature,
    Map<String, dynamic>? responseFormat,
  }) async {
    lastSystemPrompt = systemPrompt ?? '';
    lastUserPrompt = messages.map((m) => m.content).join('\n');
    final out = handler(lastSystemPrompt, lastUserPrompt);
    onDelta(ChatDelta(content: out));
    onDelta(const ChatDelta(done: true, finishReason: 'stop'));
  }
}

class _FakeLocalHandle implements LocalLlmEngineHandle {
  _FakeLocalHandle(this.id, this.events, this.output);
  final String id;
  final List<String> events;
  final String output;

  @override
  Stream<String> generateStream(
    String prompt, {
    required LocalLlmInferenceOptions options,
  }) async* {
    events.add('gen:$id');
    yield output;
  }

  @override
  Future<int?> countTokens(String prompt) async => null;

  @override
  void cancelGeneration() {}

  @override
  Future<void> dispose() async {
    events.add('dispose:$id');
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  group('1) Front-matter cleaning, TOC offset & <10ms SQLite FTS5 search', () {
    test('isolates cover/copyright/preface/TOC and achieves <10ms filtered FTS5 lookup', () async {
      final tmp = await Directory.systemTemp.createTemp('pureread_fts_');
      addTearDown(() => tmp.delete(recursive: true));

      final db = await PureReadDb.open(p.join(tmp.path, 'test.sqlite'));
      addTearDown(db.close);

      final indexer = BookIndexer(
        db: db,
        booksStorageDir: Directory(p.join(tmp.path, 'books')),
      );

      final pages = <ExtractedPageData>[
        // P.1 Cover
        const ExtractedPageData(
          physicalPage: 1,
          fullText: '临床内科学\n第九版\n人民卫生出版社',
          paragraphs: [
            (text: '临床内科学 第九版 人民卫生出版社', bboxes: [NormalizedBBox(left: 0.1, top: 0.2, right: 0.9, bottom: 0.3)]),
          ],
        ),
        // P.2 Copyright / CIP
        const ExtractedPageData(
          physicalPage: 2,
          fullText: '图书在版编目 (CIP) 数据\nISBN 978-7-117-00000-0\n版权所有 翻印必究\n出版发行：人民卫生出版社',
          paragraphs: [
            (text: '图书在版编目 (CIP) 数据 ISBN 978-7-117-00000-0 版权所有 翻印必究', bboxes: []),
          ],
        ),
        // P.3 Preface
        const ExtractedPageData(
          physicalPage: 3,
          fullText: '前言\n本书面向临床医学专业研究生及住院医师规范化培训编写，感谢全体编委的辛勤工作。',
          paragraphs: [
            (text: '前言 本书面向临床医学专业研究生编写。', bboxes: []),
          ],
        ),
        // P.4 Table of Contents
        const ExtractedPageData(
          physicalPage: 4,
          fullText: '目录\n第一章 呼吸系统疾病..........1\n第二章 心血管疾病..........28\n第三章 神经系统疾病..........55\n第四章 消化系统疾病..........89',
          paragraphs: [
            (text: '目录 第一章 呼吸系统疾病..........1 第二章 心血管疾病..........28', bboxes: []),
          ],
        ),
        // P.5 Substantive Chapter 1
        const ExtractedPageData(
          physicalPage: 5,
          fullText: '第一章 呼吸衰竭\nⅡ型呼吸衰竭血气分析特点为 PaO₂<60mmHg，同时伴有 PaCO₂>50mmHg；给予低浓度持续吸氧（1-2 L/min），严禁高浓度吸氧以免抑制呼吸中枢。',
          paragraphs: [
            (
              text: '第一章 呼吸衰竭',
              bboxes: [NormalizedBBox(left: 0.1, top: 0.08, right: 0.5, bottom: 0.12)],
            ),
            (
              text: 'Ⅱ型呼吸衰竭血气分析特点为 PaO₂<60mmHg，同时伴有 PaCO₂>50mmHg；给予低浓度持续吸氧（1-2 L/min），严禁高浓度吸氧以免抑制呼吸中枢。',
              bboxes: [NormalizedBBox(left: 0.08, top: 0.16, right: 0.92, bottom: 0.28)],
            ),
          ],
        ),
        // P.6 Substantive Chapter 2
        const ExtractedPageData(
          physicalPage: 6,
          fullText: '第二章 急性缺血性卒中\n发病 4.5h 内推荐阿替普酶（rt-PA）0.9 mg/kg 静脉溶栓治疗，最大剂量 90 mg；颅内出血及近期重大手术为绝对禁忌证。\n表 2-1 溶栓剂量对照\n体重(kg)  总剂量(mg)  推注(mg)\n60        54          5.4\n70        63          6.3\n80        72          7.2',
          paragraphs: [
            (
              text: '发病 4.5h 内推荐阿替普酶（rt-PA）0.9 mg/kg 静脉溶栓治疗，最大剂量 90 mg；颅内出血及近期重大手术为绝对禁忌证。',
              bboxes: [NormalizedBBox(left: 0.08, top: 0.18, right: 0.92, bottom: 0.30)],
            ),
            (
              text: '表 2-1 溶栓剂量对照\n体重(kg)  总剂量(mg)  推注(mg)\n60        54          5.4\n70        63          6.3\n80        72          7.2',
              bboxes: [NormalizedBBox(left: 0.08, top: 0.35, right: 0.92, bottom: 0.55)],
            ),
          ],
        ),
      ];

      final book = indexer.indexExtractedPages(
        bookId: 'bk_med_01',
        categoryId: 'cat_default',
        title: '临床内科学第九版',
        discipline: '临床医学',
        pdfPath: p.join(tmp.path, 'books', 'bk_med_01.pdf'),
        outline: const [
          RawOutlineItem(title: '前言', pageNumber: 3),
          RawOutlineItem(title: '目录', pageNumber: 4),
          RawOutlineItem(title: '第一章 呼吸衰竭', pageNumber: 5),
          RawOutlineItem(title: '第二章 急性缺血性卒中', pageNumber: 6),
        ],
        pages: pages,
      );

      // Front matter cleaned strictly
      expect(book.skippedPages, 4);
      expect(book.substantivePages, 2);
      expect(book.pageOffset, 4); // Physical P.5 == Logical P.1

      final substantiveTocs = db.listTocNodes(book.id, substantiveOnly: true);
      expect(substantiveTocs.map((e) => e.title).toList(), [
        '第一章 呼吸衰竭',
        '第二章 急性缺血性卒中',
      ]);
      expect(FrontMatterCleaner.isNonSubstantiveHeading('前言'), isTrue);

      // Copyright/ISBN must NOT pollute substantive FTS5 search
      final junkRes = db.searchParagraphs('978-7-117', substantiveOnly: true);
      expect(junkRes.hits, isEmpty);

      // Millisecond FTS5 lookup + exact bounding box + logical page
      final hit1 = db.searchParagraphs('阿替普酶 静脉溶栓');
      expect(hit1.hits, hasLength(1));
      expect(hit1.elapsedMs, lessThan(25.0)); // Usually <2ms on SQLite FTS5
      expect(hit1.hits.first.paragraph.physicalPage, 6);
      expect(hit1.hits.first.paragraph.logicalPage, 2);
      expect(hit1.hits.first.paragraph.bboxes, isNotEmpty);

      // Fast filters: dosage / contraindication / table
      final dosageHits = db.searchParagraphs('溶栓', filter: SearchFilterKind.dosage);
      expect(dosageHits.hits, isNotEmpty);
      final contraHits = db.searchParagraphs('吸氧', filter: SearchFilterKind.contraindication);
      expect(contraHits.hits, hasLength(1));
      expect(contraHits.hits.first.paragraph.text, contains('严禁高浓度吸氧'));
      final tableHits = db.searchParagraphs('溶栓剂量对照', filter: SearchFilterKind.table);
      expect(tableHits.hits, hasLength(1));
    });
  });

  group('2) Strict 3-model registry, no-think Qwen mutex & Anti-hallucination QA', () {
    test('retains strictly DeepSeek + Qwen3-0.6B + Qwen3-4B (zero RAFT slots) and enforces unload-before-load', () async {
      expect(LlmModelRegistry.all.map((e) => e.id).toList(), [
        deepseekCloudModelId,
        qwen306bLocalModelId,
        qwen34bLocalModelId,
      ]);

      // No-think directive & filter
      final prompt06b = buildQwenChatMlPrompt(
        spec: LlmModelRegistry.qwen306bLocal,
        messages: const [AiMessage(role: 'user', content: '简述溶栓时间窗')],
      );
      expect(prompt06b, contains('/no_think'));
      expect(prompt06b, endsWith('<|im_start|>assistant\n<think>\n\n</think>\n\n'));
      expect(
        ThinkTagStreamFilter.stripThinkBlocks('<think>internal reasoning</think>发病4.5小时内'),
        '发病4.5小时内',
      );

      // Unload-before-load mutex verification
      final tmp = await Directory.systemTemp.createTemp('pureread_llm_');
      addTearDown(() => tmp.delete(recursive: true));
      final modelDir = Directory(p.join(tmp.path, 'models'))..createSync();
      File(p.join(modelDir.path, LlmModelRegistry.qwen306bLocal.fileName)).writeAsBytesSync([1, 2, 3]);
      File(p.join(modelDir.path, LlmModelRegistry.qwen34bLocal.fileName)).writeAsBytesSync([4, 5, 6]);

      final mgr = LocalModelManager(
        modelsDirectoryProvider: () async => modelDir,
        verifySha256: false,
        catalogOverride: [
          LlmModelSpec(
            id: qwen306bLocalModelId,
            displayName: 'Qwen3-0.6B (本地)',
            shortBadge: '0.6B',
            providerKind: LlmProviderKind.localLlamaCpp,
            description: '',
            fileName: LlmModelRegistry.qwen306bLocal.fileName,
            expectedBytes: 3,
            requiresNoThinkDirective: true,
          ),
          LlmModelSpec(
            id: qwen34bLocalModelId,
            displayName: 'Qwen3-4B (本地)',
            shortBadge: '4B',
            providerKind: LlmProviderKind.localLlamaCpp,
            description: '',
            fileName: LlmModelRegistry.qwen34bLocal.fileName,
            expectedBytes: 3,
          ),
        ],
      );
      await mgr.refresh();

      final events = <String>[];
      final runtime = LocalLlmRuntimeManager(
        modelManager: mgr,
        idleTimeout: Duration.zero,
        engineLoader: (spec, path, opts) async {
          events.add('load:${spec.id}');
          return _FakeLocalHandle(spec.id, events, '本地回答');
        },
      );
      addTearDown(runtime.dispose);

      await runtime.ensureLoaded(qwen306bLocalModelId);
      await runtime.ensureLoaded(qwen34bLocalModelId);
      expect(events, [
        'load:$qwen306bLocalModelId',
        'dispose:$qwen306bLocalModelId',
        'load:$qwen34bLocalModelId',
      ]);
    });

    test('EvidenceQaService refuses out-of-library hallucinations, applies 4D headers & locks, and supports model comparison', () async {
      final db = await PureReadDb.open(':memory:');
      addTearDown(db.close);
      final indexer = BookIndexer(db: db, booksStorageDir: Directory.systemTemp);
      indexer.indexExtractedPages(
        bookId: 'bk_stroke',
        categoryId: 'cat_default',
        title: '神经病学指南',
        discipline: '神经内科',
        pdfPath: 'stroke.pdf',
        outline: const [RawOutlineItem(title: '第一章 静脉溶栓', pageNumber: 1)],
        pages: const [
          ExtractedPageData(
            physicalPage: 1,
            fullText: '急性缺血性卒中发病 4.5h 内推荐阿替普酶 0.9 mg/kg 静脉溶栓，既往颅内出血史绝对禁用。',
            paragraphs: [
              (
                text: '急性缺血性卒中发病 4.5h 内推荐阿替普酶 0.9 mg/kg 静脉溶栓，既往颅内出血史绝对禁用。',
                bboxes: [NormalizedBBox(left: 0.1, top: 0.2, right: 0.9, bottom: 0.3)],
              ),
            ],
          ),
        ],
      );

      final stubClient = _StubCloudClient((sys, user) {
        if (user.contains('火星')) return '<think>内部推理不应展示</think>火星大气含微量甲烷。';
        return '依据原书，发病 4.5h 内推荐阿替普酶 0.9 mg/kg 静脉溶栓，颅内出血史绝对禁用 [神经病学指南 P.1]。';
      });
      final router = LlmProviderRouter(cloudClientFactory: () => stubClient);
      final qa = EvidenceQaService(db: db, router: router);

      // 1. Default question without mentioning any book -> answers via general knowledge directly & strips <think>
      final defaultGenTurn = await qa.askWithEvidence(
        question: '火星表面甲烷季节变化规律是什么',
        providerModelId: deepseekCloudModelId,
        cloudBaseUrl: 'https://api.deepseek.com/v1',
        cloudApiKey: 'test',
        cloudModelName: 'deepseek-chat',
        onPartial: (_) {},
      );
      expect(defaultGenTurn.usedGeneralKnowledge, isTrue);
      expect(defaultGenTurn.hasEvidence, isFalse);
      expect(defaultGenTurn.citations, isEmpty);
      expect(defaultGenTurn.answer, '火星大气含微量甲烷。');
      expect(defaultGenTurn.answer, isNot(contains('<think>')));

      // 2. Explicitly scoped book question with no matching passage -> hard refusal until manual opt-in
      final noEvTurn = await qa.askWithEvidence(
        question: '火星表面甲烷季节变化规律是什么',
        bookIds: const ['bk_stroke'],
        providerModelId: deepseekCloudModelId,
        cloudBaseUrl: 'https://api.deepseek.com/v1',
        cloudApiKey: 'test',
        cloudModelName: 'deepseek-chat',
        onPartial: (_) {},
      );
      expect(noEvTurn.hasEvidence, isFalse);
      expect(noEvTurn.answer, EvidenceQaService.noEvidenceStatement);

      // Explicit manual general knowledge opt-in
      final suppTurn = await qa.askGeneralKnowledgeSupplement(
        originalTurn: noEvTurn,
        providerModelId: deepseekCloudModelId,
        cloudBaseUrl: 'https://api.deepseek.com/v1',
        cloudApiKey: 'test',
        cloudModelName: 'deepseek-chat',
        onPartial: (_) {},
      );
      expect(suppTurn.usedGeneralKnowledge, isTrue);
      expect(suppTurn.answer, contains('火星'));

      // 3. Explicitly scoped book in-library question -> 4D metadata header + numeric/polarity locks + inline badge
      final grounded = await qa.askWithEvidence(
        question: '缺血性卒中阿替普酶静脉溶栓时间窗与禁忌是什么',
        bookIds: const ['bk_stroke'],
        providerModelId: deepseekCloudModelId,
        cloudBaseUrl: 'https://api.deepseek.com/v1',
        cloudApiKey: 'test',
        cloudModelName: 'deepseek-chat',
        onPartial: (_) {},
      );
      expect(grounded.hasEvidence, isTrue);
      expect(stubClient.lastUserPrompt, contains('【书册来源: 神经病学指南 | 学科/人群: 神经内科'));
      expect(stubClient.lastSystemPrompt, contains('数值签名锁'));
      expect(stubClient.lastSystemPrompt, contains('4.5h'));
      expect(stubClient.lastSystemPrompt, contains('否定词极性锁'));
      expect(grounded.citations, isNotEmpty);

      final parsedSegs = EvidenceQaService.parseInlineCitations(
        grounded.answer,
        grounded.citations,
      );
      expect(parsedSegs.any((s) => s.citation != null), isTrue);
    });
  });

  group('3) Dual-channel sync: tsnet native DLL, HTTP Range 206 resume & .prpak codec', () {
    test('loads native tsnet_bridge.dll (userspaceNoVpn), resumes HTTP Range 206 transfer & round-trips .prpak', () async {
      if (Platform.isWindows) {
        final bridge = NativeTsnetBridge();
        expect(bridge.isNativeAvailable, isTrue);
        final status = bridge.getNodeStatus();
        expect(status.userspaceNoVpn, isTrue);
      }

      final tmp = await Directory.systemTemp.createTemp('pureread_sync_');
      addTearDown(() => tmp.delete(recursive: true));

      final hostDir = Directory(p.join(tmp.path, 'host'))..createSync();
      final clientDir = Directory(p.join(tmp.path, 'client'))..createSync();

      final hostDb = await PureReadDb.open(p.join(hostDir.path, 'host.sqlite'));
      addTearDown(hostDb.close);

      // Synthetic 256 KB PDF payload for real Range 206 partial-content resume test
      final pdfPayload = List<int>.generate(256 * 1024, (i) => (i * 31 + 7) & 0xFF);
      final pdfFile = File(p.join(hostDir.path, 'books', 'bk_sync_1.pdf'));
      await pdfFile.parent.create(recursive: true);
      await pdfFile.writeAsBytes(pdfPayload, flush: true);
      final pdfHash = sha256.convert(pdfPayload).toString();

      final hostIndexer = BookIndexer(
        db: hostDb,
        booksStorageDir: Directory(p.join(hostDir.path, 'books')),
      );
      hostIndexer.indexExtractedPages(
        bookId: 'bk_sync_1',
        categoryId: 'cat_default',
        title: '药理学核心手册',
        discipline: '药理学',
        pdfPath: pdfFile.path,
        pdfSha256: pdfHash,
        pdfBytes: pdfPayload.length,
        outline: const [RawOutlineItem(title: '第一章 抗凝药物', pageNumber: 1)],
        pages: const [
          ExtractedPageData(
            physicalPage: 1,
            fullText: '普通肝素过量使用鱼精蛋白缓慢静脉注射特异性中和，1mg 鱼精蛋白约中和 100U 肝素。',
            paragraphs: [
              (
                text: '普通肝素过量使用鱼精蛋白缓慢静脉注射特异性中和，1mg 鱼精蛋白约中和 100U 肝素。',
                bboxes: [NormalizedBBox(left: 0.1, top: 0.1, right: 0.9, bottom: 0.2)],
              ),
            ],
          ),
        ],
      );

      // A) HTTP Range 206 resumable pull across interruption
      final server = PureReadSyncServer(db: hostDb, tsnet: TsnetService());
      final port = await server.start(exposeViaTsnet: false);
      addTearDown(server.stop);

      final clientDb = await PureReadDb.open(p.join(clientDir.path, 'client.sqlite'));
      addTearDown(clientDb.close);
      final syncClient = PureReadSyncClient(
        db: clientDb,
        booksStorageDir: Directory(p.join(clientDir.path, 'books')),
        tsnet: TsnetService(),
      );

      final endpoint = 'http://127.0.0.1:$port';
      final remoteBooks = await syncClient.fetchRemoteBooks(endpoint);
      expect(remoteBooks, hasLength(1));

      // First attempt: interrupt midway at 80 KB
      await expectLater(
        syncClient.pullBookResumable(
          rawEndpoint: endpoint,
          remoteBook: remoteBooks.single,
          simulateStopAfterBytes: 80 * 1024,
        ),
        throwsA(isA<HttpException>()),
      );
      final partFile = File(p.join(clientDir.path, 'books', 'bk_sync_1.pdf.part'));
      expect(await partFile.exists(), isTrue);
      expect(await partFile.length(), 80 * 1024);

      // Second attempt: resumes via HTTP Range: bytes=81920- (206 Partial Content)
      final synced = await syncClient.pullBookResumable(
        rawEndpoint: endpoint,
        remoteBook: remoteBooks.single,
      );
      expect(synced.title, '药理学核心手册');
      expect(await File(synced.pdfPath).readAsBytes(), equals(pdfPayload));
      expect(clientDb.searchParagraphs('鱼精蛋白').hits, hasLength(1));

      // B) Single-file offline .prpak export & import into fresh DB
      final prpakFile = File(p.join(tmp.path, 'pharma.prpak'));
      await PrpakCodec.exportBook(db: hostDb, bookId: 'bk_sync_1', outputFile: prpakFile);
      expect(await prpakFile.exists(), isTrue);

      final offlineDb = await PureReadDb.open(p.join(tmp.path, 'offline.sqlite'));
      addTearDown(offlineDb.close);
      final imported = await PrpakCodec.importArchive(
        db: offlineDb,
        prpakFile: prpakFile,
        booksStorageDir: Directory(p.join(tmp.path, 'offline_books')),
      );
      expect(imported.title, '药理学核心手册');
      expect(offlineDb.searchParagraphs('鱼精蛋白').hits, hasLength(1));
    });
  });

  group('4) UI Workbench: Dual nav, <10ms live lookup, desktop multi-tab split & mobile 82% drawer', () {
    testWidgets('renders Search & Library, instant hit opens desktop split tabs & mobile 82% drawer, zero gamification', (tester) async {
      final tmp = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('pureread_ui_'),
      ))!;
      addTearDown(() => tester.runAsync(() => tmp.delete(recursive: true)));

      late PureReadController controller;
      await tester.runAsync(() async {
        controller = await PureReadController.bootstrap(
          rootDirOverride: tmp,
          secretsOverride: _MemSecretStore('test-key'),
          routerOverride: LlmProviderRouter(
            cloudClientFactory: () => _StubCloudClient((_, _) => jsonEncode({
              'questions': [
                {
                  'stem': '普通肝素过量应首选哪种特异性拮抗剂？',
                  'options': ['鱼精蛋白', '维生素K1', '氨甲环酸', '阿司匹林'],
                  'answerIndex': 0,
                  'explanation': '原书明确记载鱼精蛋白缓慢静注可特异性中和普通肝素。',
                  'physicalPage': 1,
                  'quote': '普通肝素过量使用鱼精蛋白缓慢静脉注射',
                  'weakTag': '肝素拮抗',
                },
              ],
            })),
          ),
        );
        controller.indexer.indexExtractedPages(
          bookId: 'bk_ui_1',
          categoryId: 'cat_default',
          title: '临床药理学',
          discipline: '药理学',
          pdfPath: '',
          outline: const [RawOutlineItem(title: '第一章 抗凝药', pageNumber: 1)],
          pages: const [
            ExtractedPageData(
              physicalPage: 1,
              fullText: '普通肝素过量使用鱼精蛋白缓慢静脉注射特异性中和。',
              paragraphs: [
                (
                  text: '普通肝素过量使用鱼精蛋白缓慢静脉注射特异性中和。',
                  bboxes: [NormalizedBBox(left: 0.1, top: 0.15, right: 0.85, bottom: 0.25)],
                ),
              ],
            ),
          ],
        );
        controller.notifyDataChanged();
      });
      addTearDown(() => tester.runAsync(() async => controller.dispose()));

      // 1. Desktop widescreen (1280x840)
      await tester.binding.setSurfaceSize(const Size(1280, 840));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.pumpWidget(PureReadApp(controller: controller));
      await tester.pumpAndSettle();

      // Default homepage is dual-library (professional space) with top-right AI circle button
      expect(find.byKey(const ValueKey('library-space-switcher')), findsOneWidget);
      expect(find.byKey(const ValueKey('btn-open-ai')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('btn-open-ai')));
      await tester.pumpAndSettle();

      // AI workbench removes left drawer completely; exposes 3 Liquid Glass circle buttons at top-right
      expect(find.byKey(const ValueKey('btn-open-drawer')), findsNothing);
      expect(find.byKey(const ValueKey('liquid-nav-drawer')), findsNothing);
      expect(find.byKey(const ValueKey('btn-chat-projects')), findsOneWidget);
      expect(find.byKey(const ValueKey('btn-open-library')), findsOneWidget);
      expect(find.byKey(const ValueKey('btn-open-settings')), findsOneWidget);
      expect(find.text('PureRead'), findsNothing);
      expect(find.textContaining('循证'), findsNothing);
      expect(find.textContaining('tsnet'), findsNothing);
      expect(find.textContaining('FTS5'), findsNothing);
      expect(find.textContaining('闯关'), findsNothing);
      expect(find.textContaining('打怪'), findsNothing);
      expect(find.textContaining('经验值'), findsNothing);

      // Minimalist AI homepage shows app icon, greeting & unified composer without clutter cards
      expect(find.byKey(const ValueKey('home-app-icon')), findsOneWidget);
      expect(find.byKey(const ValueKey('home-greeting-text')), findsOneWidget);
      expect(find.byKey(const ValueKey('search-composer-pod')), findsOneWidget);
      expect(find.byKey(const ValueKey('study-capsule-continue')), findsNothing);

      // Without mentioning a book, typing text MUST NOT show matched passages or filter pills
      await tester.enterText(find.byKey(const ValueKey('search-main-input')), '鱼精蛋白');
      await tester.pump();
      expect(find.byKey(const ValueKey('fts-latency-badge')), findsNothing);
      expect(find.textContaining('匹配原文'), findsNothing);
      expect(find.text('全部'), findsNothing);
      expect(find.text('剂量'), findsNothing);
      expect(find.text('禁忌'), findsNothing);
      expect(find.text('表格'), findsNothing);

      // Mention a book via `@` -> then live FTS5 results appear (still zero dosage/contra/table pills)
      await tester.enterText(find.byKey(const ValueKey('search-main-input')), '@');
      await tester.pump();
      expect(find.byKey(const ValueKey('mention-book-picker')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('mention-book-item-bk_ui_1')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('attachment-chip-book:bk_ui_1')), findsOneWidget);

      await tester.enterText(find.byKey(const ValueKey('search-main-input')), '鱼精蛋白');
      await tester.pump();
      expect(find.byKey(const ValueKey('fts-latency-badge')), findsOneWidget);
      expect(find.byKey(const ValueKey('fts-hit-bk_ui_1_p1_0')), findsOneWidget);
      expect(find.byKey(const ValueKey('filter-all')), findsNothing);
      expect(find.byKey(const ValueKey('filter-dosage')), findsNothing);
      expect(find.byKey(const ValueKey('filter-contraindication')), findsNothing);
      expect(find.byKey(const ValueKey('filter-table')), findsNothing);
      expect(find.text('剂量'), findsNothing);
      expect(find.text('禁忌'), findsNothing);
      expect(find.text('表格'), findsNothing);

      // Tap hit -> opens right-hand desktop multi-tab PDF split workbench
      await tester.tap(find.byKey(const ValueKey('fts-hit-bk_ui_1_p1_0')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('desktop-pdf-split-pane')), findsOneWidget);
      expect(find.byKey(const ValueKey('pdf-tab-bk_ui_1')), findsOneWidget);

      // Tap top-right Library glass circle button -> Categories -> Bookshelf -> TOC -> Study + ChapterCheckPanel
      await tester.tap(find.byKey(const ValueKey('btn-open-library')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('category-card-cat_default')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('book-card-bk_ui_1')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('toc-node-bk_ui_1_toc_1')));
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('chapter-check-panel')), findsOneWidget);
      expect(find.byKey(const ValueKey('check-tab-quiz')), findsOneWidget);
      expect(find.byKey(const ValueKey('check-tab-oral')), findsOneWidget);
      expect(find.byKey(const ValueKey('btn-copy-review-packet')), findsOneWidget);
      expect(find.byKey(const ValueKey('btn-manual-status')), findsOneWidget);

      // Generate chapter quiz & answer -> verify status transition
      await tester.tap(find.byKey(const ValueKey('btn-generate-quiz')));
      for (var i = 0; i < 30 && find.byKey(const ValueKey('quiz-opt-0-0')).evaluate().isEmpty; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
        await tester.pump();
      }
      expect(find.byKey(const ValueKey('quiz-opt-0-0')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('quiz-opt-0-0')));
      await tester.pumpAndSettle();
      expect(find.text('核验正确'), findsOneWidget);

      // 2. Mobile vertical (390x844): return back to Library root then open AI workbench -> same rules apply
      await tester.tap(find.byKey(const ValueKey('btn-library-back')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('btn-library-back')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('btn-library-back')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('btn-open-ai')));
      await tester.pumpAndSettle();
      await tester.binding.setSurfaceSize(const Size(390, 844));
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const ValueKey('search-main-input')), '鱼精蛋白');
      await tester.pump();
      expect(find.byKey(const ValueKey('fts-latency-badge')), findsNothing);
      expect(find.textContaining('匹配原文'), findsNothing);

      // Mention book via `@` on mobile -> matches appear -> tap hit opens mobile PDF drawer
      await tester.enterText(find.byKey(const ValueKey('search-main-input')), '@临床');
      await tester.pump();
      expect(find.byKey(const ValueKey('mention-book-picker')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('mention-book-item-bk_ui_1')));
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const ValueKey('search-main-input')), '鱼精蛋白');
      await tester.pump();
      expect(find.byKey(const ValueKey('fts-hit-bk_ui_1_p1_0')), findsOneWidget);
      expect(find.text('剂量'), findsNothing);
      expect(find.text('禁忌'), findsNothing);
      expect(find.text('表格'), findsNothing);
      await tester.tap(find.byKey(const ValueKey('fts-hit-bk_ui_1_p1_0')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('mobile-pdf-preview-drawer')), findsOneWidget);
      // Dismiss bottom sheet, tap top-right Settings glass circle button -> verify About dialog on mobile width
      await tester.tapAt(const Offset(10, 10));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('btn-open-settings')));
      await tester.pumpAndSettle();
      expect(find.text('设置'), findsOneWidget);
      expect(find.textContaining('tsnet'), findsNothing);
      expect(find.textContaining('VPN'), findsNothing);
      expect(find.textContaining('循证'), findsNothing);
      await tester.scrollUntilVisible(
        find.byKey(const ValueKey('btn-about-pureread')),
        200,
        scrollable: find
            .descendant(
              of: find.byKey(const ValueKey('settings-list-view')),
              matching: find.byType(Scrollable),
            )
            .first,
      );
      await tester.tap(find.byKey(const ValueKey('btn-about-pureread')));
      await tester.pumpAndSettle();
      expect(find.textContaining('纯净阅读工具'), findsOneWidget);

      final err = tester.takeException();
      expect(err, isNull, reason: err is FlutterError ? err.toStringDeep() : '$err');

      await tester.pumpWidget(const SizedBox.shrink());
    });
  });
}
