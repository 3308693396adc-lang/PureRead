import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pureread/ai/deepseek_client.dart';
import 'package:pureread/ai/local_llm/llm_model_registry.dart';
import 'package:pureread/ai/local_llm/llm_provider_router.dart';
import 'package:pureread/ai/sse.dart';
import 'package:pureread/data/models.dart';
import 'package:pureread/data/pureread_db.dart';
import 'package:pureread/indexing/book_indexer.dart';
import 'package:pureread/indexing/front_matter_cleaner.dart';
import 'package:pureread/indexing/toc_parser.dart';

class _StubCloudClient extends DeepSeekClient {
  _StubCloudClient(this._handler);

  final String Function(String systemPrompt, String userPrompt, int callIndex)
  _handler;
  int callCount = 0;
  final List<String> userPrompts = [];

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
    final userPrompt = messages.map((m) => m.content).join('\n');
    userPrompts.add(userPrompt);
    final reply = _handler(systemPrompt ?? '', userPrompt, callCount);
    onDelta(ChatDelta(content: reply));
    onDelta(const ChatDelta(done: true, finishReason: 'stop'));
  }
}

void main() {
  group('印刷目录 OCR 容错与附项层级修复', () {
    test('版心装饰页眉 `12 | ■` 不污染标题，OCR `—、肠结核` 还原为三级子目且 `附：` 归属三级子目', () {
      final pageTexts = <String>[
        '封面\n内科护理学 第7版',
        '版权所有\nISBN 978-7-117-33087-9',
        // 物理第 3 页：印刷目录第 1 页
        '''目 录
第四章 消化系统疾病病人的护理........................237
第七节 肠结核和结核性腹膜炎..........................268''',
        // 物理第 4 页：印刷目录第 2 页，复现 `12 | ■`、`—、肠结核`、`附：无痛内镜检查术`
        '''12 | ■
目 录
—、肠结核............................................268
二、结核性腹膜炎.....................................270
三、肠结核和结核性腹膜炎病人的护理...................272
第十五节 消化系统常用诊疗技术及护理..................314
四、上消化道内镜检查术...............................318
附：无痛内镜检查术...................................320
五、消化道内镜下治疗术...............................321''',
        for (var i = 0; i < 330; i++) '第四章 消化系统疾病病人的护理 ${i + 1}\n正文段落内容。',
      ];

      final decisions = FrontMatterCleaner.classifyPages(pageTexts);
      final res = TocParser.build(
        bookId: 'bk_ocr_toc',
        outline: const [],
        pageTexts: pageTexts,
        cleanDecisions: decisions,
      );

      final nodes = res.nodes;
      expect(nodes.any((n) => n.title.contains('■')), isFalse);
      expect(nodes.any((n) => n.title.contains('目录')), isFalse);

      final sec7 = nodes.firstWhere((n) => n.title.contains('第七节'));
      final tb = nodes.firstWhere((n) => n.title == '一、肠结核');
      final peritonitis = nodes.firstWhere((n) => n.title == '二、结核性腹膜炎');
      expect(tb.level, 3);
      expect(tb.parentId, sec7.id);
      expect(peritonitis.level, 3);
      expect(peritonitis.parentId, sec7.id);

      final sec15 = nodes.firstWhere((n) => n.title.contains('第十五节'));
      final painless = nodes.firstWhere((n) => n.title == '附：无痛内镜检查术');
      final endoTx = nodes.firstWhere((n) => n.title == '五、消化道内镜下治疗术');
      expect(painless.level, 3);
      expect(painless.parentId, sec15.id);
      expect(endoTx.level, 3);
      expect(endoTx.parentId, sec15.id);
    });
  });

  group('行级/段内小节边界精准切分', () {
    test('跨页换节精准剥离首页顶上一节残尾，同时为上一节收回该残尾', () async {
      final tmp = await Directory.systemTemp.createTemp('pureread_boundary_');
      addTearDown(() => tmp.delete(recursive: true));
      final db = await PureReadDb.open(':memory:');
      addTearDown(db.close);

      final indexer = BookIndexer(db: db, booksStorageDir: tmp);
      final book = indexer.indexExtractedPages(
        bookId: 'bk_cirrhosis_split',
        categoryId: 'cat_default',
        title: '内科护理学',
        pdfPath: '',
        manualPageOffset: 0,
        outline: const [
          RawOutlineItem(title: '二、酒精性肝病', pageNumber: 1),
          RawOutlineItem(title: '第十节 肝硬化', pageNumber: 2),
          RawOutlineItem(title: '第十一节 原发性肝癌', pageNumber: 4),
        ],
        pages: const [
          ExtractedPageData(
            physicalPage: 1,
            fullText: '二、酒精性肝病\n长期大量饮酒导致肝细胞脂肪变性与坏死。',
            paragraphs: [
              (text: '二、酒精性肝病\n长期大量饮酒导致肝细胞脂肪变性与坏死。', bboxes: []),
            ],
          ),
          // 物理第 2 页复现真实场景：前 90% 是上一节“酒精性肝病”的尾巴，最后才开始“第十节 肝硬化”
          ExtractedPageData(
            physicalPage: 2,
            fullText:
                '严格戒酒原则：每天饮酒量减少前一天的1/3，1~2周内完全戒断。\n'
                '酒精性肝病预后：戒酒后脂肪肝大多可恢复。\n'
                '第十节 肝硬化\n肝硬化是以假小叶形成为特征的慢性进行性肝病。',
            paragraphs: [
              (
                text:
                    '严格戒酒原则：每天饮酒量减少前一天的1/3，1~2周内完全戒断。\n'
                    '酒精性肝病预后：戒酒后脂肪肝大多可恢复。\n'
                    '第十节 肝硬化\n肝硬化是以假小叶形成为特征的慢性进行性肝病。',
                bboxes: [],
              ),
            ],
          ),
          ExtractedPageData(
            physicalPage: 3,
            fullText: '门静脉高压三大临床表现：脾大、侧支循环建立和开放、腹水。',
            paragraphs: [
              (text: '门静脉高压三大临床表现：脾大、侧支循环建立和开放、腹水。', bboxes: []),
            ],
          ),
          ExtractedPageData(
            physicalPage: 4,
            fullText: '第十一节 原发性肝癌\n甲胎蛋白 AFP 是重要肿瘤标志物。',
            paragraphs: [
              (text: '第十一节 原发性肝癌\n甲胎蛋白 AFP 是重要肿瘤标志物。', bboxes: []),
            ],
          ),
        ],
      );

      final nodes = db.listTocNodes(book.id, substantiveOnly: true);
      final alcNode = nodes.firstWhere((n) => n.title.contains('酒精性肝病'));
      final cirNode = nodes.firstWhere((n) => n.title.contains('肝硬化'));

      final cirParas = db.listParagraphsForTocNode(book.id, cirNode);
      final cirText = cirParas.map((p) => p.text).join('\n');
      expect(cirText, contains('第十节 肝硬化'));
      expect(cirText, contains('假小叶形成'));
      expect(cirText, contains('门静脉高压三大临床表现'));
      expect(cirText, isNot(contains('严格戒酒原则')));
      expect(cirText, isNot(contains('甲胎蛋白')));

      final alcParas = db.listParagraphsForTocNode(book.id, alcNode);
      final alcText = alcParas.map((p) => p.text).join('\n');
      expect(alcText, contains('长期大量饮酒'));
      expect(alcText, contains('严格戒酒原则'));
      expect(alcText, isNot(contains('假小叶形成')));
    });

    test('同页多短小节挤在同一段落内时精准段内切片且兼容单字 OCR 错字', () async {
      final tmp = await Directory.systemTemp.createTemp('pureread_samepage_');
      addTearDown(() => tmp.delete(recursive: true));
      final db = await PureReadDb.open(':memory:');
      addTearDown(db.close);

      final indexer = BookIndexer(db: db, booksStorageDir: tmp);
      final book = indexer.indexExtractedPages(
        bookId: 'bk_same_page_7',
        categoryId: 'cat_default',
        title: '内科护理学',
        pdfPath: '',
        manualPageOffset: 0,
        outline: const [
          RawOutlineItem(title: '四、吞咽困难', pageNumber: 1),
          RawOutlineItem(title: '五、暧气', pageNumber: 1),
          RawOutlineItem(title: '六、反酸', pageNumber: 1),
          RawOutlineItem(title: '七、烧心感', pageNumber: 1),
        ],
        pages: const [
          ExtractedPageData(
            physicalPage: 1,
            fullText:
                '四、吞咽困难\n食物由口腔经食管进入胃的过程受阻。\n'
                '五、嗳气\n消化道内气体经口腔溢出俗称打饱嗝，多见于胃炎与消化不良。\n'
                '六、反酸\n酸性胃内容物反流至口咽部，常伴胸骨后灼热感。\n'
                '七、烧心感\n胸骨后或剑突下烧灼感，常提示反流性食管炎。',
            paragraphs: [
              (
                text:
                    '四、吞咽困难\n食物由口腔经食管进入胃的过程受阻。\n'
                    '五、嗳气\n消化道内气体经口腔溢出俗称打饱嗝，多见于胃炎与消化不良。\n'
                    '六、反酸\n酸性胃内容物反流至口咽部，常伴胸骨后灼热感。\n'
                    '七、烧心感\n胸骨后或剑突下烧灼感，常提示反流性食管炎。',
                bboxes: [],
              ),
            ],
          ),
        ],
      );

      final nodes = db.listTocNodes(book.id, substantiveOnly: true);
      final belchNode = nodes.firstWhere((n) => n.title == '五、暧气');
      final acidNode = nodes.firstWhere((n) => n.title == '六、反酸');

      final belchText = db
          .listParagraphsForTocNode(book.id, belchNode)
          .map((p) => p.text)
          .join('\n');
      expect(belchText, contains('打饱嗝'));
      expect(belchText, isNot(contains('食物由口腔经食管进入胃')));
      expect(belchText, isNot(contains('酸性胃内容物反流至口咽部')));

      final acidText = db
          .listParagraphsForTocNode(book.id, acidNode)
          .map((p) => p.text)
          .join('\n');
      expect(acidText, contains('酸性胃内容物反流至口咽部'));
      expect(acidText, isNot(contains('打饱嗝')));
      expect(acidText, isNot(contains('反流性食管炎')));
    });
  });

  group('云端逐页小块切分、漏页自动补提与严禁静默丢块', () {
    test('12 页长节自动按 <=4 页/块、<=4600 字逐页切分不跨页撕裂', () {
      final pageBody =
          '糖尿病是由于胰岛素分泌和（或）作用缺陷引起的以慢性高血糖为特征的代谢性疾病，典型表现为三多一少。' * 35;
      final paras = <ParagraphRecord>[
        for (var p = 1; p <= 12; p++)
          ParagraphRecord(
            id: 'dm_p$p',
            bookId: 'bk_dm',
            chapterId: 'ch_dm',
            physicalPage: p,
            logicalPage: p,
            paraIndex: 0,
            text: '第$p页正文：$pageBody',
          ),
      ];

      final chunks = BookIndexer.buildCloudContextChunks(paras);
      expect(chunks.length, greaterThanOrEqualTo(4));
      expect(chunks.length, lessThanOrEqualTo(36));
      for (final c in chunks) {
        expect(c.endPage - c.startPage + 1, lessThanOrEqualTo(4));
      }
      expect(chunks.first.startPage, 1);
      expect(chunks.last.endPage, 12);
    });

    test('模型首轮偷懒只提炼首 1 页时自动触发漏页补提，最终覆盖全部实质页', () async {
      final tmp = await Directory.systemTemp.createTemp('pureread_supp_');
      addTearDown(() => tmp.delete(recursive: true));
      final db = await PureReadDb.open(':memory:');
      addTearDown(db.close);

      final stub = _StubCloudClient((sys, user, idx) {
        if (user.contains('漏页精准补提')) {
          return jsonEncode({
            'knowledge_points': [
              {
                'title': '肺结核化疗十字原则',
                'summary': '坚持早期、规律、全程、适量、联合五项十字方针。',
                'page': 2,
                'source_text': '早期、规律、全程、适量、联合',
                'tags': ['治疗原则'],
              },
              {
                'title': '肺结核一线抗结核药物不良反应',
                'summary': '异烟肼致周围神经炎，利福平致肝损害，乙胺丁醇致球后视神经炎。',
                'page': 3,
                'source_text': '异烟肼致周围神经炎',
                'tags': ['用药护理'],
              },
            ],
          });
        }
        // 首轮模拟 DeepSeek 早停：3 页正文只返回了第 1 页的 1 条知识点
        return jsonEncode({
          'knowledge_points': [
            {
              'title': '肺结核传播途径与传染源',
              'summary': '飞沫传播是主要途径，排菌肺结核病人是最主要传染源。',
              'page': 1,
              'source_text': '飞沫传播是主要途径',
              'tags': ['病因机制'],
            },
          ],
        });
      });

      final indexer = BookIndexer(
        db: db,
        booksStorageDir: tmp,
        router: LlmProviderRouter(cloudClientFactory: () => stub),
      );
      final bodyUnit =
          '肺结核是由结核分枝杆菌引起的慢性传染病，坚持早期、规律、全程、适量、联合化疗原则并监测肝功能及视力视野变化。' * 8;
      final book = indexer.indexExtractedPages(
        bookId: 'bk_tb_supp',
        categoryId: 'cat_default',
        title: '内科护理学',
        pdfPath: '',
        manualPageOffset: 0,
        outline: const [RawOutlineItem(title: '第六节 肺结核', pageNumber: 1)],
        pages: [
          for (var p = 1; p <= 3; p++)
            ExtractedPageData(
              physicalPage: p,
              fullText: '第六节 肺结核 第$p页\n$bodyUnit',
              paragraphs: [(text: '第六节 肺结核 第$p页\n$bodyUnit', bboxes: const [])],
            ),
        ],
      );

      final tb = db.listTocNodes(book.id, substantiveOnly: true).first;
      final pts = await indexer.distillChapterKeyPoints(
        book: book,
        chapter: tb,
        providerModelId: deepseekFlashCloudModelId,
        cloudBaseUrl: LlmModelRegistry.officialDeepSeekBaseUrl,
        cloudApiKey: 'sk-test',
        cloudModelName: 'deepseek-chat',
      );

      expect(stub.callCount, 2); // 1 次主提炼 + 1 次自动漏页补提
      expect(stub.userPrompts.last, contains('P.2、P.3'));
      expect(pts.map((e) => e.page).toSet(), containsAll([1, 2, 3]));
      expect(pts.length, 3);
    });

    test('多块长节中任一分块彻底失败时严禁静默落库残缺数据', () async {
      final tmp = await Directory.systemTemp.createTemp('pureread_nofail_');
      addTearDown(() => tmp.delete(recursive: true));
      final db = await PureReadDb.open(':memory:');
      addTearDown(db.close);

      final stub = _StubCloudClient((sys, user, idx) {
        if (user.contains('第 2/')) {
          throw StateError('模拟第 2 块服务端异常');
        }
        return jsonEncode({
          'knowledge_points': [
            {
              'title': '糖尿病诊断标准与分型',
              'summary': '空腹血糖 ≥ 7.0 mmol/L 或 OGTT 2h ≥ 11.1 mmol/L。',
              'page': 1,
              'source_text': '空腹血糖 ≥ 7.0 mmol/L',
              'tags': ['诊断标准'],
            },
          ],
        });
      });

      final indexer = BookIndexer(
        db: db,
        booksStorageDir: tmp,
        router: LlmProviderRouter(cloudClientFactory: () => stub),
      );
      final dense = '糖尿病临床表现、诊断标准、胰岛素治疗方案与糖尿病足护理要点。' * 65;
      final book = indexer.indexExtractedPages(
        bookId: 'bk_dm_partial',
        categoryId: 'cat_default',
        title: '内科护理学',
        pdfPath: '',
        manualPageOffset: 0,
        outline: const [RawOutlineItem(title: '第七节 糖尿病', pageNumber: 1)],
        pages: [
          for (var p = 1; p <= 8; p++)
            ExtractedPageData(
              physicalPage: p,
              fullText: '第七节 糖尿病 第$p页\n$dense',
              paragraphs: [(text: '第七节 糖尿病 第$p页\n$dense', bboxes: const [])],
            ),
        ],
      );

      final dm = db.listTocNodes(book.id, substantiveOnly: true).first;
      await expectLater(
        () => indexer.distillChapterKeyPoints(
          book: book,
          chapter: dm,
          providerModelId: deepseekFlashCloudModelId,
          cloudBaseUrl: LlmModelRegistry.officialDeepSeekBaseUrl,
          cloudApiKey: 'sk-test',
          cloudModelName: 'deepseek-chat',
        ),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('阻止残缺落库'),
          ),
        ),
      );

      // 确认数据库未写入残缺半成品，避免界面出现“绿色已完成实则丢块”的假象
      final saved = db.getTocNode(dm.id)!;
      expect(saved.keyPoints, isEmpty);
    });
  });
}
