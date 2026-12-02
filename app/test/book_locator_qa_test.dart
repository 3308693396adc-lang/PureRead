import 'package:flutter_test/flutter_test.dart';
import 'package:pureread/ai/deepseek_client.dart';
import 'package:pureread/ai/local_llm/llm_provider_router.dart';
import 'package:pureread/ai/sse.dart';
import 'package:pureread/data/models.dart';
import 'package:pureread/data/pureread_db.dart';
import 'package:pureread/evidence/book_locator.dart';
import 'package:pureread/evidence/evidence_qa_service.dart';

class _CapturedCall {
  const _CapturedCall({
    required this.systemPrompt,
    required this.messages,
  });

  final String systemPrompt;
  final List<AiMessage> messages;
}

class _FakeCloudClient extends DeepSeekClient {
  final List<_CapturedCall> calls = [];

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
    calls.add(
      _CapturedCall(
        systemPrompt: systemPrompt ?? '',
        messages: List<AiMessage>.unmodifiable(messages),
      ),
    );
    onDelta(const ChatDelta(content: '已根据书库结构化定位给出准确回答 [内科护理学 P.356]'));
    onDelta(const ChatDelta(done: true, finishReason: 'stop'));
  }
}

/// 构造贴近真实教材的测试书册（含页码偏移 +16、多章、三层章-节-子目、第五章共 198 个知识点）。
Future<({PureReadDb db, PureBook book})> _buildSampleMedicalBook() async {
  final db = await PureReadDb.open(':memory:');
  final now = DateTime.now().toUtc();
  const bookId = 'bk_internal_nursing';
  const offset = 16;

  final book = PureBook(
    id: bookId,
    categoryId: 'cat_default',
    title: '内科护理学',
    discipline: '临床护理',
    pdfPath: '/tmp/internal_nursing.pdf',
    totalPages: 727,
    pageOffset: offset,
    substantivePages: 711,
    skippedPages: 16,
    indexedAt: now,
    createdAt: now,
    updatedAt: now,
  );

  // 构造第一章（简化）与第五章（9 节，共 198 个知识点，其中第四节下带 2 个 L3 子目）
  final tocNodes = <TocNode>[
    const TocNode(
      id: 'ch1',
      bookId: bookId,
      title: '第一章 绪论',
      level: 1,
      startPage: 1 + offset,
      endPage: 11 + offset,
      sortOrder: 0,
    ),
    const TocNode(
      id: 'ch1_s1',
      bookId: bookId,
      parentId: 'ch1',
      title: '第一节 内科护理学概论',
      level: 2,
      startPage: 1 + offset,
      endPage: 11 + offset,
      sortOrder: 1,
      keyPoints: [
        ChapterKeyPoint(
          title: '整体护理的核心理念',
          summary: '以人的健康为中心，实施系统化整体护理程序。',
          page: 2 + offset,
          quote: '现代内科护理强调以病人为中心实施整体护理。',
        ),
      ],
    ),
    const TocNode(
      id: 'ch5',
      bookId: bookId,
      title: '第五章 泌尿系统疾病病人的护理',
      level: 1,
      startPage: 332 + offset,
      endPage: 382 + offset,
      sortOrder: 2,
    ),
  ];

  // 第五章 9 个直接子节，分配总计 198 个知识点：
  // s1: 20, s2: 20, s3: 20, s4(含两个L3子目各25 -> 50), s5: 25, s6: 18, s7: 15, s8: 15, s9: 15 => 198
  final sectionDefs = <({String id, String title, int startLogical, int endLogical, int count, bool hasSubItems})>[
    (id: 'ch5_s1', title: '第一节 概述', startLogical: 332, endLogical: 337, count: 20, hasSubItems: false),
    (id: 'ch5_s2', title: '第二节 尿路感染', startLogical: 338, endLogical: 342, count: 20, hasSubItems: false),
    (id: 'ch5_s3', title: '第三节 肾盂肾炎', startLogical: 343, endLogical: 347, count: 20, hasSubItems: false),
    (id: 'ch5_s4', title: '第四节 肾小球肾炎', startLogical: 348, endLogical: 358, count: 50, hasSubItems: true),
    (id: 'ch5_s5', title: '第五节 肾病综合征', startLogical: 359, endLogical: 364, count: 25, hasSubItems: false),
    (id: 'ch5_s6', title: '第六节 急性肾损伤', startLogical: 365, endLogical: 369, count: 18, hasSubItems: false),
    (id: 'ch5_s7', title: '第七节 间质性肾炎', startLogical: 370, endLogical: 373, count: 15, hasSubItems: false),
    (id: 'ch5_s8', title: '第八节 慢性肾衰竭', startLogical: 374, endLogical: 378, count: 15, hasSubItems: false),
    (id: 'ch5_s9', title: '第九节 血液净化治疗的护理', startLogical: 379, endLogical: 382, count: 15, hasSubItems: false),
  ];

  final paragraphs = <ParagraphRecord>[];
  var sortOrder = 3;
  var ch5GlobalCounter = 0;

  List<ChapterKeyPoint> makePoints({
    required String secId,
    required String secTitle,
    required int count,
    required int startLogical,
    required int endLogical,
  }) {
    final list = <ChapterKeyPoint>[];
    for (var i = 1; i <= count; i++) {
      ch5GlobalCounter++;
      final logicalPage = startLogical + ((i - 1) % (endLogical - startLogical + 1));
      final physPage = logicalPage + offset;
      final isSpecial100 = ch5GlobalCounter == 100;
      final isSpecial101 = ch5GlobalCounter == 101;
      final title = isSpecial100
          ? '慢性肾小球肾炎的高血压控制目标'
          : (isSpecial101
                ? '慢性肾小球肾炎的优质低蛋白饮食原则'
                : '$secTitle 核心知识点$i');
      final summary = isSpecial100
          ? '尿蛋白≥1g/d者血压应控制在125/75mmHg以下，首选ACEI或ARB类降压药。'
          : (isSpecial101
                ? '肾功能减退者给予优质低蛋白饮食0.6-0.8g/(kg·d)，同时保证充足热量。'
                : '本条为$secTitle第$i条要点（第五章累计第$ch5GlobalCounter条），涵盖关键护理评估与干预措施。');
      final quote = isSpecial100
          ? '慢性肾小球肾炎患者尿蛋白≥1g/d时血压控制目标为125/75mmHg以下。'
          : '$title 原文摘录内容。';
      list.add(
        ChapterKeyPoint(
          title: title,
          summary: summary,
          page: physPage,
          quote: quote,
        ),
      );
      paragraphs.add(
        ParagraphRecord(
          id: 'p_${secId}_$i',
          bookId: bookId,
          chapterId: secId,
          physicalPage: physPage,
          logicalPage: logicalPage,
          paraIndex: i,
          text: '$quote $summary',
          bboxes: const [
            NormalizedBBox(left: 0.1, top: 0.2, right: 0.9, bottom: 0.3),
          ],
          headingPath: '第五章 泌尿系统疾病病人的护理 › $secTitle',
        ),
      );
    }
    return list;
  }

  for (final def in sectionDefs) {
    if (!def.hasSubItems) {
      final kps = makePoints(
        secId: def.id,
        secTitle: def.title,
        count: def.count,
        startLogical: def.startLogical,
        endLogical: def.endLogical,
      );
      tocNodes.add(
        TocNode(
          id: def.id,
          bookId: bookId,
          parentId: 'ch5',
          title: def.title,
          level: 2,
          startPage: def.startLogical + offset,
          endPage: def.endLogical + offset,
          sortOrder: sortOrder++,
          keyPoints: kps,
        ),
      );
    } else {
      // 第四节 肾小球肾炎（L2 父节）下设两个 L3 子目，各 25 个知识点（累计 61..85 和 86..110，故第100个落在子目二第15个）
      tocNodes.add(
        TocNode(
          id: def.id,
          bookId: bookId,
          parentId: 'ch5',
          title: def.title,
          level: 2,
          startPage: def.startLogical + offset,
          endPage: def.endLogical + offset,
          sortOrder: sortOrder++,
        ),
      );
      final sub1Kps = makePoints(
        secId: 'ch5_s4_1',
        secTitle: '一、急性肾小球肾炎',
        count: 25,
        startLogical: 348,
        endLogical: 352,
      );
      tocNodes.add(
        TocNode(
          id: 'ch5_s4_1',
          bookId: bookId,
          parentId: def.id,
          title: '一、急性肾小球肾炎',
          level: 3,
          startPage: 348 + offset,
          endPage: 352 + offset,
          sortOrder: sortOrder++,
          keyPoints: sub1Kps,
        ),
      );
      final sub2Kps = makePoints(
        secId: 'ch5_s4_2',
        secTitle: '二、慢性肾小球肾炎',
        count: 25,
        startLogical: 353,
        endLogical: 358,
      );
      tocNodes.add(
        TocNode(
          id: 'ch5_s4_2',
          bookId: bookId,
          parentId: def.id,
          title: '二、慢性肾小球肾炎',
          level: 3,
          startPage: 353 + offset,
          endPage: 358 + offset,
          sortOrder: sortOrder++,
          keyPoints: sub2Kps,
        ),
      );
    }
  }

  // 在慢性肾衰竭（ch5_s8）里追加一条含高钾血症精确数值的段落与知识点，测试章节限定语义问答
  paragraphs.add(
    const ParagraphRecord(
      id: 'p_crf_k',
      bookId: bookId,
      chapterId: 'ch5_s8',
      physicalPage: 376 + offset,
      logicalPage: 376,
      paraIndex: 99,
      text: '慢性肾衰竭并发高钾血症（血钾>6.5mmol/L）时，紧急静脉推注10%葡萄糖酸钙10-20ml拮抗钾离子对心肌的毒性，禁用保钾利尿剂。',
      bboxes: [NormalizedBBox(left: 0.12, top: 0.4, right: 0.88, bottom: 0.48)],
      headingPath: '第五章 泌尿系统疾病病人的护理 › 第八节 慢性肾衰竭',
    ),
  );

  db.replaceBookIndex(book: book, tocNodes: tocNodes, paragraphs: paragraphs);
  return (db: db, book: book);
}

void main() {
  group('BookLocator 中文/阿拉伯数字与定位意图解析', () {
    test('支持中文与阿拉伯数字序号解析', () {
      expect(BookLocator.parseFlexibleOrdinal('5'), 5);
      expect(BookLocator.parseFlexibleOrdinal('五'), 5);
      expect(BookLocator.parseFlexibleOrdinal('十二'), 12);
      expect(BookLocator.parseFlexibleOrdinal('一百'), 100);
      expect(BookLocator.parseFlexibleOrdinal('一百零八'), 108);
      expect(BookLocator.parseFlexibleOrdinal('两百三十五'), 235);
    });

    test('精准解析章/节/知识点序号/区间/倒数/页码', () {
      final i1 = BookLocator.parseIntent('第五章第100个知识点是什么');
      expect(i1.chapterNumber, 5);
      expect(i1.sectionNumber, isNull);
      expect(i1.keyPointStart, 100);
      expect(i1.keyPointEnd, 100);

      final i2 = BookLocator.parseIntent('第5章第4节第15到18个知识点');
      expect(i2.chapterNumber, 5);
      expect(i2.sectionNumber, 4);
      expect(i2.keyPointStart, 15);
      expect(i2.keyPointEnd, 18);

      final i3 = BookLocator.parseIntent('第五章最后一个知识点是什么');
      expect(i3.chapterNumber, 5);
      expect(i3.fromEnd, isTrue);
      expect(i3.keyPointStart, 1);

      final i4 = BookLocator.parseIntent('P.350讲了什么内容');
      expect(i4.pageStart, 350);
      expect(i4.pageEnd, 350);
      expect(i4.explicitPhysicalPage, isFalse);

      final i5 = BookLocator.parseIntent('物理第366页有哪些知识点');
      expect(i5.pageStart, 366);
      expect(i5.explicitPhysicalPage, isTrue);
    });
  });

  group('原书结构化定位与问答证据包端到端验证', () {
    late PureReadDb db;
    late PureBook book;
    late _FakeCloudClient cloud;
    late EvidenceQaService qa;

    setUp(() async {
      final setup = await _buildSampleMedicalBook();
      db = setup.db;
      book = setup.book;
      cloud = _FakeCloudClient();
      qa = EvidenceQaService(
        db: db,
        router: LlmProviderRouter(cloudClientFactory: () => cloud),
      );
    });

    tearDown(() {
      db.close();
    });

    test('精准定位「第五章第100个知识点是什么」并回溯原书段落与高亮角标', () {
      final packet = qa.prepareEvidencePacket(
        '第五章第100个知识点是什么',
        bookIds: [book.id],
      );

      expect(packet.evidencePromptBlock, contains('共提取 198 个知识点'));
      expect(packet.evidencePromptBlock, contains('第 100/198 个知识点'));
      expect(packet.evidencePromptBlock, contains('慢性肾小球肾炎的高血压控制目标'));
      expect(packet.evidencePromptBlock, contains('125/75mmHg'));
      expect(packet.evidencePromptBlock, contains('二、慢性肾小球肾炎'));
      // 顺带提供相邻第99和第101个参考
      expect(packet.evidencePromptBlock, contains('第 101 个'));
      expect(packet.evidencePromptBlock, contains('慢性肾小球肾炎的优质低蛋白饮食原则'));
      // 附带可点击高亮跳转的原书 CitationRef
      expect(packet.citations, isNotEmpty);
      expect(packet.citations.first.bboxes, isNotEmpty);
      expect(packet.citations.first.bookId, book.id);
      // 数值锁自动捕获精准阈值
      expect(packet.numericLock.any((n) => n.contains('125/75')), isTrue);
    });

    test('支持三层目录中按节定位「第五章第四节第40个知识点」（跨两个 L3 子目汇总）', () {
      // 第四节下：急性(1..25) + 慢性(26..50)，所以第四节第 40 个正好是第五章第 60+40=100 个！
      final packet = qa.prepareEvidencePacket(
        '第五章第四节第40个知识点是什么',
        bookIds: [book.id],
      );

      expect(packet.evidencePromptBlock, contains('第四节 肾小球肾炎'));
      expect(packet.evidencePromptBlock, contains('第 40/50 个知识点'));
      expect(packet.evidencePromptBlock, contains('慢性肾小球肾炎的高血压控制目标'));
    });

    test('序号超出本章知识点总数时返回明确边界提示而不瞎编', () {
      final packet = qa.prepareEvidencePacket(
        '第五章第300个知识点是什么',
        bookIds: [book.id],
      );

      expect(packet.evidencePromptBlock, contains('超出有效范围'));
      expect(packet.evidencePromptBlock, contains('共有 198 个知识点'));
    });

    test('按逻辑页码定位自动应用 pageOffset (+16)，精准取出该页原文与知识点', () {
      final packet = qa.prepareEvidencePacket(
        '第376页讲了什么',
        bookIds: [book.id],
      );

      expect(packet.evidencePromptBlock, contains('P.376'));
      expect(packet.evidencePromptBlock, contains('物理P.392'));
      expect(packet.evidencePromptBlock, contains('高钾血症'));
      expect(packet.evidencePromptBlock, contains('10%葡萄糖酸钙'));
      expect(packet.citations.any((c) => c.logicalPage == 376 && c.physicalPage == 392), isTrue);
    });

    test('目录与知识点统计问答「第五章有多少个知识点、有哪些节」准确返回 9 节 198 条', () {
      final packet = qa.prepareEvidencePacket(
        '第五章有多少个知识点，包含哪些节？',
        bookIds: [book.id],
      );

      expect(packet.evidencePromptBlock, contains('共 9 节'));
      expect(packet.evidencePromptBlock, contains('198 个知识点'));
      expect(packet.evidencePromptBlock, contains('第一节 概述'));
      expect(packet.evidencePromptBlock, contains('第四节 肾小球肾炎'));
      expect(packet.evidencePromptBlock, contains('第九节 血液净化治疗的护理'));
    });

    test('多轮追问继承上下文：先问第五章第100个知识点，再问「第101个呢」精准定位并携带对话历史', () async {
      final firstTurn = await qa.askWithEvidence(
        question: '第五章第100个知识点是什么',
        providerModelId: 'cloud:deepseek-chat',
        cloudBaseUrl: 'https://api.deepseek.com',
        cloudApiKey: 'sk-test-only',
        cloudModelName: 'deepseek-chat',
        bookIds: [book.id],
        onPartial: (_) {},
      );
      expect(firstTurn.hasEvidence, isTrue);

      final secondTurn = await qa.askWithEvidence(
        question: '第101个呢',
        providerModelId: 'cloud:deepseek-chat',
        cloudBaseUrl: 'https://api.deepseek.com',
        cloudApiKey: 'sk-test-only',
        cloudModelName: 'deepseek-chat',
        bookIds: [book.id],
        historyTurns: [firstTurn],
        onPartial: (_) {},
      );
      expect(secondTurn.hasEvidence, isTrue);
      expect(cloud.calls.length, 2);

      // 第二次请求应携带历史对话消息，并且 user payload 精准命中第 101 个知识点
      final secondCall = cloud.calls[1];
      expect(secondCall.messages.length, greaterThanOrEqualTo(3));
      expect(
        secondCall.messages.last.content,
        contains('慢性肾小球肾炎的优质低蛋白饮食原则'),
      );
      expect(secondCall.messages.last.content, contains('第 101/198 个知识点'));
    });

    test('普通专业问答融合「已提取知识点」与「原书段落」，并优先在提及章节内精准召回', () {
      final packet = qa.prepareEvidencePacket(
        '第五章慢性肾衰竭并发高钾血症怎么急救处理？',
        bookIds: [book.id],
      );

      expect(packet.evidencePromptBlock, contains('10%葡萄糖酸钙'));
      expect(packet.evidencePromptBlock, contains('禁用保钾利尿剂'));
      expect(packet.polarityLock.any((s) => s.contains('禁用')), isTrue);
      expect(packet.citations.any((c) => c.logicalPage == 376), isTrue);
    });
  });
}
