import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pureread/ai/deepseek_client.dart';
import 'package:pureread/ai/local_llm/llm_model_registry.dart';
import 'package:pureread/ai/local_llm/llm_provider_router.dart';
import 'package:pureread/ai/local_llm/local_llm_output_sanitizer.dart';
import 'package:pureread/ai/sse.dart';
import 'package:pureread/data/models.dart';
import 'package:pureread/data/pureread_db.dart';
import 'package:pureread/indexing/book_indexer.dart';
import 'package:pureread/indexing/toc_parser.dart';
import 'package:pureread/main.dart';
import 'package:pureread/secrets/secret_store.dart';
import 'package:pureread/state/pureread_controller.dart';
import 'package:pureread/theme/pureread_theme.dart';
import 'package:pureread/ui/library_page.dart';
import 'package:pureread/ui/pdf_evidence_viewer.dart';
import 'package:pureread/ui/search_workbench_page.dart';
import 'package:pureread/ui/settings_sync_page.dart';

class _MemSecretStore extends SecretStore {
  _MemSecretStore(this.apiKey);
  String? apiKey;

  @override
  Future<String?> read() async => apiKey;

  @override
  Future<void> write(String? value) async => apiKey = value;
}

class _RecordedCloudRequest {
  const _RecordedCloudRequest({
    required this.baseUrl,
    required this.model,
    required this.systemPrompt,
    required this.userPrompt,
  });

  final String baseUrl;
  final String model;
  final String systemPrompt;
  final String userPrompt;
}

class _RecordingCloudClient extends DeepSeekClient {
  _RecordingCloudClient({this.onStream});

  final String Function(_RecordedCloudRequest req)? onStream;

  final List<_RecordedCloudRequest> requests = [];
  final List<String> fetchedBaseUrls = [];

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
    final req = _RecordedCloudRequest(
      baseUrl: baseUrl,
      model: model,
      systemPrompt: systemPrompt ?? '',
      userPrompt: messages.map((m) => m.content).join('\n'),
    );
    requests.add(req);
    final reply = onStream?.call(req) ?? '已收到测试请求（模型：$model）';
    onDelta(ChatDelta(content: reply));
    onDelta(const ChatDelta(done: true, finishReason: 'stop'));
  }

  @override
  Future<List<String>> fetchAvailableModels({
    required String baseUrl,
    required String apiKey,
  }) async {
    fetchedBaseUrls.add(baseUrl);
    if (LlmModelRegistry.isOfficialDeepSeekBaseUrl(baseUrl)) {
      return const [
        'deepseek-flash',
        'deepseek-v4-pro',
        'deepseek-v5',
        'deepseek-chat',
      ];
    }
    return const ['claude-3.7-sonnet', 'gpt-4o', 'qwen-max'];
  }
}

Future<void> _pumpUntilFound(
  WidgetTester tester,
  Finder finder, {
  int maxTries = 80,
}) async {
  for (var i = 0; i < maxTries; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 15)),
    );
    await tester.pump(const Duration(milliseconds: 16));
    if (finder.evaluate().isNotEmpty) return;
  }
}

/// 在 FakeAsync Widget 测试中交替推进真实磁盘 IO 与 Flutter 帧循环，直到条件满足。
Future<void> _pumpUntil(
  WidgetTester tester,
  Future<bool> Function() condition, {
  int maxTries = 80,
}) async {
  for (var i = 0; i < maxTries; i++) {
    final ok = await tester.runAsync(condition) ?? false;
    await tester.pump(const Duration(milliseconds: 16));
    if (ok) return;
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 15)),
    );
    await tester.pump(const Duration(milliseconds: 16));
  }
}

/// 构造包含「2 章 + 5 个小节」的典型教材书籍（每节都有独立正文与页码区间）。
PureBook _seedStructuredTextbook(
  BookIndexer indexer, {
  String bookId = 'bk_textbook',
  String title = '临床内科学精讲',
  int pageOffset = 0,
}) {
  final sectionBodies = <int, String>{
    1: '第一章 心血管系统疾病\n第一节 冠心病\n冠状动脉粥样硬化斑块破裂继发血栓形成是急性冠脉综合征的核心机制，典型表现为胸骨后压榨性疼痛。',
    2: '第一节 冠心病续\n心电图表现为 ST 段弓背向上抬高，发病 12 小时内首选急诊 PCI 再灌注治疗。',
    3: '第一节 冠心病护理\n急性期绝对卧床休息，严密监测心律与血压，阿司匹林 300mg 嚼服负荷。',
    4: '第二节 高血压\n非同日 3 次诊室血压收缩压 ≥ 140mmHg 和/或舒张压 ≥ 90mmHg 可诊断高血压。',
    5: '第二节 高血压药物\n常用五大类降压药包括 CCB、ACEI、ARB、利尿剂与 β 受体阻滞剂，妊娠禁用 ACEI/ARB。',
    6: '第二节 高血压危象\n高血压急症需在 1 小时内将平均动脉压降低不超过 25%，防止脑灌注不足。',
    7: '第三节 心力衰竭\n左心衰竭以肺循环淤血为特征，劳力性呼吸困难是最早出现的典型症状，急性肺水肿咳粉红色泡沫痰。',
    8: '第三节 心力衰竭治疗\n容量负荷过重首选袢利尿剂呋塞米，同时应用 ARNI/ACEI、β 受体阻滞剂、MRA 与 SGLT2i 改善预后。',
    9: '第三节 心力衰竭护理\n严格控制每日入液量与钠盐摄入（<3g/d），每日晨起测体重以监测液体潴留。',
    10: '第二章 呼吸系统疾病\n第一节 慢性阻塞性肺疾病\nCOPD 以持续存在的气流受限为特征，吸入支气管舒张剂后 FEV1/FVC < 70% 是确诊金标准。',
    11: '第一节 COPD 氧疗\n合并Ⅱ型呼吸衰竭时予持续低流量低浓度吸氧（1-2 L/min，氧浓度 28%-30%），严禁高浓度吸氧。',
    12: '第一节 COPD 康复\n指导患者进行缩唇呼吸与腹式呼吸训练，以延缓小气道塌陷、改善通气效率。',
    13: '第二节 支气管哮喘\n支气管哮喘是由嗜酸性粒细胞、肥大细胞等参与的气道慢性炎症，表现为反复发作性喘息、气急与胸闷。',
    14: '第二节 支气管哮喘急救\n急性发作首选吸入短效 β2 受体激动剂（SABA，如沙丁胺醇），长期控制基石为吸入糖皮质激素（ICS）。',
    15: '第二节 支气管哮喘监测\n峰流速（PEF）昼夜变异率 ≥ 20% 提示气道高反应性，应避开过敏原并随身携带急救吸入剂。',
  };

  final pages = <ExtractedPageData>[
    for (var pageNo = 1; pageNo <= 15; pageNo++)
      ExtractedPageData(
        physicalPage: pageNo,
        fullText: sectionBodies[pageNo]!,
        paragraphs: [
          (
            text: sectionBodies[pageNo]!,
            bboxes: const [
              NormalizedBBox(left: 0.08, top: 0.12, right: 0.92, bottom: 0.28),
            ],
          ),
        ],
      ),
  ];

  return indexer.indexExtractedPages(
    bookId: bookId,
    categoryId: 'cat_default',
    title: title,
    discipline: '临床医学',
    pdfPath: '',
    manualPageOffset: pageOffset,
    outline: const [
      RawOutlineItem(
        title: '第一章 心血管系统疾病',
        pageNumber: 1,
        children: [
          RawOutlineItem(title: '第一节 冠心病', pageNumber: 1),
          RawOutlineItem(title: '第二节 高血压', pageNumber: 4),
          RawOutlineItem(title: '第三节 心力衰竭', pageNumber: 7),
        ],
      ),
      RawOutlineItem(
        title: '第二章 呼吸系统疾病',
        pageNumber: 10,
        children: [
          RawOutlineItem(title: '第一节 慢性阻塞性肺疾病', pageNumber: 10),
          RawOutlineItem(title: '第二节 支气管哮喘', pageNumber: 13),
        ],
      ),
    ],
    pages: pages,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('场景 1：桌面端阅读页与工作台 PDF 分屏拖拽、最小宽度约束、双击复位与持久化', () {
    testWidgets('阅读页宽屏拖拽 reader-split-divider、最小宽度保护、持久化与双击复位', (
      tester,
    ) async {
      final tmp = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('pureread_split_reader_'),
      ))!;
      late PureReadController controller;
      await tester.runAsync(() async {
        controller = await PureReadController.bootstrap(
          rootDirOverride: tmp,
          secretsOverride: _MemSecretStore('sk-test'),
          routerOverride: LlmProviderRouter(
            cloudClientFactory: () => _RecordingCloudClient(),
          ),
        );
        _seedStructuredTextbook(
          controller.indexer,
          bookId: 'bk_split_reader',
          title: '分屏测试教材',
        );
        controller.notifyDataChanged();
      });
      addTearDown(() async {
        await tester.runAsync(() async => controller.dispose());
        await tester.runAsync(() => tmp.delete(recursive: true));
      });

      final nodes = controller.db.listTocNodes(
        'bk_split_reader',
        substantiveOnly: true,
      );
      final firstSec = nodes.firstWhere((n) => n.title.contains('第一节 冠心病'));

      await tester.binding.setSurfaceSize(const Size(1280, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.pumpWidget(
        MaterialApp(
          theme: buildPureReadTheme(Brightness.light),
          home: Scaffold(
            body: LibraryPage(
              controller: controller,
              initialBookId: 'bk_split_reader',
              initialChapterId: firstSec.id,
              initialPage: 1,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey('library-level4-study-wide')),
        findsOneWidget,
      );
      final divider = find.byKey(const ValueKey('reader-split-divider'));
      expect(divider, findsOneWidget);

      final pdfFinder = find.byType(PdfEvidenceViewer);
      expect(pdfFinder, findsOneWidget);

      final initialDividerX = tester.getCenter(divider).dx;
      final initialLeftWidth = tester.getSize(pdfFinder).width;
      expect(
        controller.settings.readerSplitRatio,
        closeTo(PureReadSettings.defaultReaderSplitRatio, 0.001),
      );

      // 向右拖动分界线 160px -> 左栏明显变宽、比例增大并落盘
      await tester.drag(divider, const Offset(160, 0));
      await tester.pumpAndSettle();
      await _pumpUntil(tester, () async {
        try {
          if (!await controller.settingsFile.exists()) return false;
          final map =
              jsonDecode(await controller.settingsFile.readAsString())
                  as Map<String, dynamic>;
          final ratio = (map['readerSplitRatio'] as num?)?.toDouble() ?? -1;
          return (ratio - controller.settings.readerSplitRatio).abs() < 0.002;
        } catch (_) {
          return false;
        }
      });

      final draggedDividerX = tester.getCenter(divider).dx;
      final draggedLeftWidth = tester.getSize(pdfFinder).width;
      expect(draggedDividerX, greaterThan(initialDividerX + 80));
      expect(draggedLeftWidth, greaterThan(initialLeftWidth + 80));
      expect(
        controller.settings.readerSplitRatio,
        greaterThan(PureReadSettings.defaultReaderSplitRatio + 0.06),
      );

      final savedJson = await tester.runAsync(
        () async => jsonDecode(await controller.settingsFile.readAsString())
            as Map<String, dynamic>,
      );
      expect(
        (savedJson!['readerSplitRatio'] as num).toDouble(),
        closeTo(controller.settings.readerSplitRatio, 0.001),
      );

      // 极端向左拖拽 -> 严格守住最小宽度（>= 320px）与 minRatio（>= 0.25）且零溢出
      await tester.drag(divider, const Offset(-900, 0));
      await tester.pumpAndSettle();
      expect(tester.getSize(pdfFinder).width, greaterThanOrEqualTo(319.5));
      expect(
        controller.settings.readerSplitRatio,
        greaterThanOrEqualTo(PureReadSettings.minSplitRatio),
      );

      // 双击分界线 -> 平滑复位到默认比例 0.55 并持久化落盘
      final center = tester.getCenter(divider);
      await tester.tapAt(center);
      await tester.pump(const Duration(milliseconds: 50));
      await tester.tapAt(center);
      await tester.pumpAndSettle();
      await _pumpUntil(tester, () async {
        try {
          if (!await controller.settingsFile.exists()) return false;
          final map =
              jsonDecode(await controller.settingsFile.readAsString())
                  as Map<String, dynamic>;
          final ratio = (map['readerSplitRatio'] as num?)?.toDouble() ?? -1;
          return (ratio - PureReadSettings.defaultReaderSplitRatio).abs() <
              0.01;
        } catch (_) {
          return false;
        }
      });

      expect(
        controller.settings.readerSplitRatio,
        closeTo(PureReadSettings.defaultReaderSplitRatio, 0.01),
      );
      expect(tester.getCenter(divider).dx, closeTo(initialDividerX, 6.0));
      final resetJson = await tester.runAsync(
        () async => jsonDecode(await controller.settingsFile.readAsString())
            as Map<String, dynamic>,
      );
      expect(
        (resetJson!['readerSplitRatio'] as num).toDouble(),
        closeTo(PureReadSettings.defaultReaderSplitRatio, 0.01),
      );

      expect(tester.takeException(), isNull);
    });

    testWidgets('主页宽屏 PDF 分屏拖拽 workbench-split-divider、持久化与双击复位', (
      tester,
    ) async {
      final tmp = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('pureread_split_wb_'),
      ))!;
      late PureReadController controller;
      await tester.runAsync(() async {
        controller = await PureReadController.bootstrap(
          rootDirOverride: tmp,
          secretsOverride: _MemSecretStore('sk-test'),
          routerOverride: LlmProviderRouter(
            cloudClientFactory: () => _RecordingCloudClient(),
          ),
        );
        _seedStructuredTextbook(
          controller.indexer,
          bookId: 'bk_split_wb',
          title: '工作台对照教材',
        );
        controller.openPdfEvidence(
          const PdfJumpTarget(
            bookId: 'bk_split_wb',
            bookTitle: '工作台对照教材',
            pdfPath: '',
            physicalPage: 2,
            logicalPage: 2,
          ),
          isWide: true,
        );
      });
      addTearDown(() async {
        await tester.runAsync(() async => controller.dispose());
        await tester.runAsync(() => tmp.delete(recursive: true));
      });

      await tester.binding.setSurfaceSize(const Size(1280, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.pumpWidget(
        MaterialApp(
          theme: buildPureReadTheme(Brightness.light),
          home: Scaffold(
            body: SearchWorkbenchPage(
              controller: controller,
              onOpenSettings: () {},
              onOpenChapterInLibrary: (_, _, _) {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final divider = find.byKey(const ValueKey('workbench-split-divider'));
      final rightPdfPane = find.byKey(const ValueKey('desktop-pdf-split-pane'));
      expect(divider, findsOneWidget);
      expect(rightPdfPane, findsOneWidget);

      final beforeRightWidth = tester.getSize(rightPdfPane).width;

      // 向左拖动分界线 140px -> 右侧 PDF 分屏区域变宽，workbenchSplitRatio 变小并持久化
      await tester.drag(divider, const Offset(-140, 0));
      await tester.pumpAndSettle();
      await _pumpUntil(tester, () async {
        try {
          if (!await controller.settingsFile.exists()) return false;
          final map =
              jsonDecode(await controller.settingsFile.readAsString())
                  as Map<String, dynamic>;
          final ratio = (map['workbenchSplitRatio'] as num?)?.toDouble() ?? -1;
          return (ratio - controller.settings.workbenchSplitRatio).abs() <
              0.002;
        } catch (_) {
          return false;
        }
      });

      final afterRightWidth = tester.getSize(rightPdfPane).width;
      expect(afterRightWidth, greaterThan(beforeRightWidth + 80));
      expect(
        controller.settings.workbenchSplitRatio,
        lessThan(PureReadSettings.defaultWorkbenchSplitRatio - 0.05),
      );

      final savedJson = await tester.runAsync(
        () async => jsonDecode(await controller.settingsFile.readAsString())
            as Map<String, dynamic>,
      );
      expect(
        (savedJson!['workbenchSplitRatio'] as num).toDouble(),
        closeTo(controller.settings.workbenchSplitRatio, 0.001),
      );

      // 双击复位至默认 0.46
      final center = tester.getCenter(divider);
      await tester.tapAt(center);
      await tester.pump(const Duration(milliseconds: 50));
      await tester.tapAt(center);
      await tester.pumpAndSettle();
      await _pumpUntil(tester, () async {
        try {
          if (!await controller.settingsFile.exists()) return false;
          final map =
              jsonDecode(await controller.settingsFile.readAsString())
                  as Map<String, dynamic>;
          final ratio = (map['workbenchSplitRatio'] as num?)?.toDouble() ?? -1;
          return (ratio - PureReadSettings.defaultWorkbenchSplitRatio).abs() <
              0.01;
        } catch (_) {
          return false;
        }
      });
      expect(
        controller.settings.workbenchSplitRatio,
        closeTo(PureReadSettings.defaultWorkbenchSplitRatio, 0.01),
      );
      expect(tester.takeException(), isNull);
    });
  });

  group('场景 2：书本重命名（空白拦截 + SQLite/书架/目录/阅读页/主页胶囊与 PDF Tab 全界面同步）', () {
    test('数据库层 renameBook 空白校验、不存在拦截与持久化更新', () async {
      final db = await PureReadDb.open(':memory:');
      addTearDown(db.close);
      final indexer = BookIndexer(db: db, booksStorageDir: Directory.systemTemp);
      _seedStructuredTextbook(
        indexer,
        bookId: 'bk_unit_rename',
        title: '原始教材名',
      );

      expect(
        () => db.renameBook('bk_unit_rename', '   '),
        throwsArgumentError,
      );
      expect(
        () => db.renameBook('non_existent_book', '有效书名'),
        throwsStateError,
      );

      db.renameBook('bk_unit_rename', '  新编内科学  ');
      expect(db.getBook('bk_unit_rename')?.title, '新编内科学');
    });

    testWidgets('书架菜单与目录菜单重命名、空白拦截，并全界面同步更新（含阅读顶栏、主页胶囊与 PDF Tab）', (
      tester,
    ) async {
      final tmp = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('pureread_rename_ui_'),
      ))!;
      late PureReadController controller;
      await tester.runAsync(() async {
        controller = await PureReadController.bootstrap(
          rootDirOverride: tmp,
          secretsOverride: _MemSecretStore('sk-test'),
          routerOverride: LlmProviderRouter(
            cloudClientFactory: () => _RecordingCloudClient(),
          ),
        );
        _seedStructuredTextbook(
          controller.indexer,
          bookId: 'bk_rename_e2e',
          title: '旧版内科学教材',
        );
        // 打开主页 PDF 分屏 Tab，用于验证重命名后 Tab 标题同步刷新
        controller.openPdfEvidence(
          const PdfJumpTarget(
            bookId: 'bk_rename_e2e',
            bookTitle: '旧版内科学教材',
            pdfPath: '',
            physicalPage: 1,
            logicalPage: 1,
          ),
          isWide: true,
        );
        controller.notifyDataChanged();
      });
      addTearDown(() async {
        await tester.runAsync(() async => controller.dispose());
        await tester.runAsync(() => tmp.delete(recursive: true));
      });

      await tester.binding.setSurfaceSize(const Size(1280, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.pumpWidget(PureReadApp(controller: controller));
      await tester.pumpAndSettle();

      // 1) 从主页右上角 AI 小圆圈进入对话工作台，通过 + -> 书本 附着该书，验证实时重命名时胶囊与 PDF Tab 同步刷新
      await tester.tap(find.byKey(const ValueKey('btn-open-ai')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('btn-composer-attach')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('attach-option-book')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('book-pick-item-bk_rename_e2e')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('btn-book-picker-done')));
      await tester.pumpAndSettle();

      final attachChip = find.byKey(
        const ValueKey('attachment-chip-book:bk_rename_e2e'),
      );
      final pdfTab = find.byKey(const ValueKey('pdf-tab-bk_rename_e2e'));
      expect(attachChip, findsOneWidget);
      expect(
        find.descendant(of: attachChip, matching: find.text('旧版内科学教材')),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: pdfTab,
          matching: find.textContaining('旧版内科学教材'),
        ),
        findsOneWidget,
      );

      // 在主页保持挂载时触发 renameBook，验证主页已附着胶囊与 PDF Tab 标题即时同步
      controller.renameBook('bk_rename_e2e', '实时同步测试书名');
      await tester.pumpAndSettle();
      expect(
        find.descendant(of: attachChip, matching: find.text('实时同步测试书名')),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: pdfTab,
          matching: find.textContaining('实时同步测试书名'),
        ),
        findsOneWidget,
      );

      // 2) 进入文库 -> 分类书架 -> 通过书架卡片菜单重命名，并校验空白拦截
      await tester.tap(find.byKey(const ValueKey('btn-open-library')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('category-card-cat_default')));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('btn-book-more-bk_rename_e2e')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('重命名'));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('book-rename-dialog')), findsOneWidget);

      // 空白输入拦截：确认按钮禁用且弹窗不关闭
      await tester.enterText(find.byKey(const ValueKey('input-book-title')), '   ');
      await tester.pump();
      final saveBtn = tester.widget<FilledButton>(
        find.byKey(const ValueKey('btn-confirm-rename-book')),
      );
      expect(saveBtn.onPressed, isNull);
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pump();
      expect(find.byKey(const ValueKey('book-rename-dialog')), findsOneWidget);

      // 输入新书名并保存
      await tester.enterText(
        find.byKey(const ValueKey('input-book-title')),
        '临床内科学（第9版）',
      );
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('btn-confirm-rename-book')));
      await tester.pumpAndSettle();

      expect(controller.db.getBook('bk_rename_e2e')?.title, '临床内科学（第9版）');
      final bookCard = find.byKey(const ValueKey('book-card-bk_rename_e2e'));
      expect(
        find.descendant(of: bookCard, matching: find.text('临床内科学（第9版）')),
        findsOneWidget,
      );

      // 3) 进入目录页 -> 通过目录顶栏菜单重命名
      await tester.tap(bookCard);
      await tester.pumpAndSettle();
      expect(find.text('临床内科学（第9版）'), findsWidgets);

      await tester.tap(find.byKey(const ValueKey('btn-toc-more')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('重命名书籍'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('input-book-title')),
        '精编内科学指南',
      );
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('btn-confirm-rename-book')));
      await tester.pumpAndSettle();

      expect(controller.db.getBook('bk_rename_e2e')?.title, '精编内科学指南');
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('library-topbar')),
          matching: find.text('精编内科学指南'),
        ),
        findsOneWidget,
      );

      // 4) 进入阅读页 -> 验证阅读页顶栏同步显示新书名
      final nodes = controller.db.listTocNodes(
        'bk_rename_e2e',
        substantiveOnly: true,
      );
      final ch1 = nodes.firstWhere((n) => n.title.contains('第一章'));
      await tester.tap(find.byKey(ValueKey('toc-node-${ch1.id}')));
      await tester.pumpAndSettle();
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('reader-compact-topbar')),
          matching: find.textContaining('精编内科学指南'),
        ),
        findsOneWidget,
      );

      // 5) 切回 AI 助手工作台并创建一个关联该书的项目 -> 验证 PDF Tab 标题与已引用书本胶囊全同步为最新书名
      controller.createChatProject(
        name: '内科学复习项目',
        bookIds: const ['bk_rename_e2e'],
      );
      controller.openAiWorkbench();
      await tester.pumpAndSettle();

      expect(
        find.descendant(
          of: find.byKey(const ValueKey('attachment-chip-book:bk_rename_e2e')),
          matching: find.text('精编内科学指南'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('pdf-tab-bk_rename_e2e')),
          matching: find.textContaining('精编内科学指南'),
        ),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    });
  });

  group('场景 3：DeepSeek V4 官方模型体系、退役旧值警示、动态拉取官方新模型与自定义兼容接口', () {
    test('默认 V4 Flash 识图能力、退役旧模型检测、未验证拦截、官方动态模型与 GET /models Key 脱敏', () async {
      // 1) 默认配置即为 DeepSeek Flash (deepseek-flash) 且兼容旧 JSON
      final freshDefault = PureReadSettings();
      expect(freshDefault.cloudModelName, 'deepseek-flash');
      expect(freshDefault.activeModelId, deepseekFlashCloudModelId);

      final legacy = PureReadSettings.fromJson({
        'themeMode': 'light',
        'cloudBaseUrl': 'https://api.deepseek.com/v1',
        'cloudModelName': 'deepseek-chat',
        'activeModelId': deepseekCloudModelId,
      });
      expect(legacy.useCustomCloudEndpoint, isFalse);
      expect(
        legacy.readerSplitRatio,
        PureReadSettings.defaultReaderSplitRatio,
      );
      expect(
        legacy.workbenchSplitRatio,
        PureReadSettings.defaultWorkbenchSplitRatio,
      );
      expect(legacy.cachedRemoteModels, isEmpty);

      // 2) 透明标签与视觉能力判定
      expect(
        LlmModelRegistry.displayLabelFor(deepseekFlashCloudModelId),
        'DeepSeek Flash',
      );
      expect(
        LlmModelRegistry.displayLabelFor(deepseekV4ProCloudModelId),
        'DeepSeek V4 Pro',
      );
      // 退役旧模型原样透明透传，不伪装成 V4 主力名也不糊成 "DeepSeek"
      expect(
        LlmModelRegistry.displayLabelFor(
          deepseekCloudModelId,
          cloudModelName: 'deepseek-chat',
        ),
        'deepseek-chat',
      );
      expect(
        LlmModelRegistry.displayLabelFor(
          deepseekCloudModelId,
          cloudModelName: 'deepseek-reasoner',
        ),
        'deepseek-reasoner',
      );
      // 视觉能力：deepseek-flash 原生支持识图，deepseek-v4-pro / 退役模型为纯文本
      expect(
        LlmProviderRouter.likelySupportsVision(
          providerModelId: deepseekFlashCloudModelId,
          cloudModelName: 'deepseek-flash',
        ),
        isTrue,
      );
      expect(
        LlmProviderRouter.likelySupportsVision(
          providerModelId: deepseekCloudModelId,
          cloudModelName: 'deepseek-v4.1-flash-1017',
        ),
        isTrue,
      );
      expect(
        LlmProviderRouter.likelySupportsVision(
          providerModelId: deepseekV4ProCloudModelId,
          cloudModelName: 'deepseek-v4-pro',
        ),
        isFalse,
      );
      expect(
        LlmProviderRouter.likelySupportsVision(
          providerModelId: deepseekCloudModelId,
          cloudModelName: 'deepseek-chat',
        ),
        isFalse,
      );

      final tmp = await Directory.systemTemp.createTemp('pureread_cloud_cfg_');
      addTearDown(() => tmp.delete(recursive: true));
      final settingsFile = File('${tmp.path}/pureread_settings.json');
      await settingsFile.writeAsString(jsonEncode(legacy.toJson()));

      final controller = await PureReadController.bootstrap(
        rootDirOverride: tmp,
        secretsOverride: _MemSecretStore('sk-official'),
        routerOverride: LlmProviderRouter(
          cloudClientFactory: () => _RecordingCloudClient(),
        ),
      );
      addTearDown(controller.dispose);

      // 3) 退役旧模型 deepseek-chat 明确触发退役与无效标记，并在快捷切换中安全回退至 DeepSeek Flash
      expect(controller.isOfficialCloudProvider, isTrue);
      expect(controller.isLegacyRetiredOfficialCloudModel, isTrue);
      expect(controller.hasInvalidOfficialCloudModel, isTrue);
      expect(controller.activeModel?.id, deepseekFlashCloudModelId);

      // 官方模式下 saveCloudConfig 拒绝保存退役旧名 deepseek-chat 与未验证非法名
      await expectLater(
        () => controller.saveCloudConfig(
          baseUrl: LlmModelRegistry.officialDeepSeekBaseUrl,
          modelName: 'deepseek-chat',
          useCustomEndpoint: false,
        ),
        throwsArgumentError,
      );
      await expectLater(
        () => controller.saveCloudConfig(
          baseUrl: LlmModelRegistry.officialDeepSeekBaseUrl,
          modelName: 'deepseek-unverified-xyz',
          useCustomEndpoint: false,
        ),
        throwsArgumentError,
      );

      // 4) 官方 `/models` 拉取到官方新增模型 deepseek-v5 后，动态放行并允许保存与切换
      final officialModels = await controller.fetchRemoteCloudModels();
      expect(officialModels, contains('deepseek-v5'));
      expect(
        LlmModelRegistry.isValidOfficialDeepSeekModel(
          'deepseek-v5',
          fetchedOfficialModels: officialModels,
        ),
        isTrue,
      );
      expect(
        LlmModelRegistry.isValidOfficialDeepSeekModel(
          'deepseek-chat',
          fetchedOfficialModels: officialModels,
        ),
        isFalse,
      );
      await controller.saveCloudConfig(
        baseUrl: LlmModelRegistry.officialDeepSeekBaseUrl,
        modelName: 'deepseek-v5',
        useCustomEndpoint: false,
      );
      expect(controller.isLegacyRetiredOfficialCloudModel, isFalse);
      expect(controller.hasInvalidOfficialCloudModel, isFalse);
      expect(controller.settings.cloudModelName, 'deepseek-v5');
      expect(
        controller.settings.activeModelId,
        LlmModelRegistry.customCloudModelIdFor('deepseek-v5'),
      );
      expect(
        controller.availableModels.any(
          (m) => m.cloudApiModelName == 'deepseek-v5',
        ),
        isTrue,
      );

      // 现役官方预设 deepseek-v4-pro 可正常保存
      await controller.saveCloudConfig(
        baseUrl: LlmModelRegistry.officialDeepSeekBaseUrl,
        modelName: 'deepseek-v4-pro',
        useCustomEndpoint: false,
      );
      expect(controller.hasInvalidOfficialCloudModel, isFalse);
      expect(controller.settings.cloudModelName, 'deepseek-v4-pro');
      expect(controller.settings.activeModelId, deepseekV4ProCloudModelId);

      // 5) 验证 DeepSeekClient.fetchAvailableModels 真实 GET /models 解析与错误脱敏（绝不泄露明文 Key）
      final prevOverrides = HttpOverrides.current;
      HttpOverrides.global = null;
      addTearDown(() => HttpOverrides.global = prevOverrides);

      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);
      server.listen((req) async {
        final auth = req.headers.value(HttpHeaders.authorizationHeader) ?? '';
        if (auth.contains('bad-secret-key-999')) {
          req.response.statusCode = 401;
          req.response.write(
            jsonEncode({
              'error': {'message': 'Invalid key sk-bad-secret-key-999'},
            }),
          );
          await req.response.close();
          return;
        }
        req.response.statusCode = 200;
        req.response.write(
          jsonEncode({
            'data': [
              {'id': 'qwen-max'},
              {'id': 'gpt-4o'},
              {'id': 'gpt-4o'},
            ],
          }),
        );
        await req.response.close();
      });

      final realClient = DeepSeekClient();
      addTearDown(realClient.close);
      final fetched = await realClient.fetchAvailableModels(
        baseUrl: 'http://127.0.0.1:${server.port}/v1',
        apiKey: 'sk-good-key',
      );
      expect(fetched, equals(['gpt-4o', 'qwen-max']));

      Object? capturedErr;
      try {
        await realClient.fetchAvailableModels(
          baseUrl: 'http://127.0.0.1:${server.port}/v1',
          apiKey: 'sk-bad-secret-key-999',
        );
      } catch (e) {
        capturedErr = e;
      }
      expect(capturedErr, isA<StateError>());
      expect('$capturedErr', isNot(contains('sk-bad-secret-key-999')));
    });

    testWidgets('设置页直显 V4 Flash/Pro、区分退役升级警示、官方刷新拉取 deepseek-v5 并支持自定义接口', (
      tester,
    ) async {
      final tmp = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('pureread_settings_model_'),
      ))!;
      final recordingClient = _RecordingCloudClient();
      late PureReadController controller;
      await tester.runAsync(() async {
        final settingsFile = File('${tmp.path}/pureread_settings.json');
        await settingsFile.writeAsString(
          jsonEncode({
            'cloudBaseUrl': LlmModelRegistry.officialDeepSeekBaseUrl,
            'cloudModelName': 'deepseek-chat',
            'activeModelId': deepseekCloudModelId,
            'useCustomCloudEndpoint': false,
          }),
        );
        controller = await PureReadController.bootstrap(
          rootDirOverride: tmp,
          secretsOverride: _MemSecretStore('sk-secret-key'),
          routerOverride: LlmProviderRouter(
            cloudClientFactory: () => recordingClient,
          ),
        );
      });
      addTearDown(() async {
        await tester.runAsync(() async => controller.dispose());
        await tester.runAsync(() => tmp.delete(recursive: true));
      });

      await tester.binding.setSurfaceSize(const Size(430, 920));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.pumpWidget(
        MaterialApp(
          theme: buildPureReadTheme(Brightness.light),
          home: SettingsSyncPage(controller: controller),
        ),
      );
      await tester.pumpAndSettle();

      // 1) 官方模式：退役旧模型 deepseek-chat 展示升级警示条 + 「建议升级」标示 + V4 预设卡片
      final banner = find.byKey(const ValueKey('invalid-official-model-banner'));
      expect(banner, findsOneWidget);
      expect(
        find.descendant(
          of: banner,
          matching: find.textContaining('deepseek-chat'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(of: banner, matching: find.textContaining('退役')),
        findsOneWidget,
      );
      expect(find.text('建议升级'), findsOneWidget);

      final flashCard = find.byKey(
        const ValueKey('cloud-preset-deepseek_flash'),
      );
      final proCard = find.byKey(
        const ValueKey('cloud-preset-deepseek_v4_pro'),
      );
      expect(flashCard, findsOneWidget);
      expect(proCard, findsOneWidget);
      expect(
        find.descendant(of: flashCard, matching: find.text('DeepSeek Flash')),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: flashCard,
          matching: find.textContaining('deepseek-flash'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(of: proCard, matching: find.text('DeepSeek V4 Pro')),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: proCard,
          matching: find.textContaining('deepseek-v4-pro'),
        ),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('input-custom-model-name')),
        findsNothing,
      );

      // 不选择合法官方模型直接保存 -> 被强校验拦截，仍停留在退役态
      await tester.tap(find.byKey(const ValueKey('btn-save-cloud-config')));
      await tester.pumpAndSettle();
      expect(controller.isLegacyRetiredOfficialCloudModel, isTrue);
      expect(find.textContaining('保存失败'), findsOneWidget);

      // 2) 点击「刷新官方模型」-> 拉取到官方新增模型 deepseek-v5（自动过滤退役 deepseek-chat）并可直接启用保存
      await tester.tap(find.byKey(const ValueKey('btn-verify-cloud-models')));
      final officialV5Chip = find.byKey(
        const ValueKey('official-remote-model-deepseek-v5'),
      );
      await _pumpUntil(
        tester,
        () async =>
            officialV5Chip.evaluate().isNotEmpty &&
            find
                .byKey(const ValueKey('cloud-remote-check-status'))
                .evaluate()
                .isNotEmpty &&
            find.text('刷新官方模型').evaluate().isNotEmpty,
      );
      await tester.pumpAndSettle();

      expect(officialV5Chip, findsOneWidget);
      expect(
        find.byKey(const ValueKey('official-remote-model-deepseek-chat')),
        findsNothing,
      );

      await tester.tap(officialV5Chip);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('btn-save-cloud-config')));
      await _pumpUntilFound(
        tester,
        find.textContaining('已保存：deepseek-v5（DeepSeek 官方）'),
      );
      await tester.pumpAndSettle();
      expect(controller.isLegacyRetiredOfficialCloudModel, isFalse);
      expect(controller.hasInvalidOfficialCloudModel, isFalse);
      expect(controller.settings.cloudModelName, 'deepseek-v5');
      expect(banner, findsNothing);

      // 再切回官方旗舰 DeepSeek V4 Pro 并保存
      await tester.tap(proCard);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('btn-save-cloud-config')));
      await _pumpUntilFound(
        tester,
        find.textContaining('已保存：DeepSeek V4 Pro (deepseek-v4-pro)'),
      );
      await tester.pumpAndSettle();
      expect(controller.settings.cloudModelName, 'deepseek-v4-pro');
      expect(controller.settings.activeModelId, deepseekV4ProCloudModelId);

      // 3) 切换到「自定义兼容接口」：允许填写第三方地址、拉取模型列表并点击填入保存
      await tester.tap(find.byKey(const ValueKey('cloud-mode-custom')));
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey('input-custom-base-url')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('input-custom-model-name')),
        findsOneWidget,
      );

      await tester.enterText(
        find.byKey(const ValueKey('input-custom-base-url')),
        'https://openrouter.example/api/v1',
      );
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('btn-fetch-remote-models')));
      await _pumpUntil(
        tester,
        () async =>
            find
                .byKey(const ValueKey('remote-model-chip-gpt-4o'))
                .evaluate()
                .isNotEmpty &&
            find
                .byKey(const ValueKey('cloud-remote-check-status'))
                .evaluate()
                .isNotEmpty &&
            find.text('拉取模型列表').evaluate().isNotEmpty,
      );
      await tester.pumpAndSettle();

      expect(
        recordingClient.fetchedBaseUrls,
        contains('https://openrouter.example/api/v1'),
      );
      expect(
        find.byKey(const ValueKey('remote-model-chip-claude-3.7-sonnet')),
        findsOneWidget,
      );

      await tester.tap(find.byKey(const ValueKey('remote-model-chip-gpt-4o')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('btn-save-cloud-config')));
      await _pumpUntil(
        tester,
        () async =>
            controller.settings.useCustomCloudEndpoint &&
            controller.settings.cloudModelName == 'gpt-4o',
      );
      await tester.pumpAndSettle();

      expect(controller.settings.useCustomCloudEndpoint, isTrue);
      expect(controller.settings.cloudBaseUrl, 'https://openrouter.example/api/v1');
      expect(controller.settings.cloudModelName, 'gpt-4o');
      expect(
        controller.settings.cachedRemoteModels,
        containsAll(['claude-3.7-sonnet', 'gpt-4o', 'qwen-max']),
      );
      expect(tester.takeException(), isNull);
    });
  });

  group('场景 4：主页模型胶囊透明直显 V4 Flash/Pro 与动态官方模型，一键切换真实生效且识图提示准确', () {
    testWidgets('常态显示 DeepSeek Flash、附图片不弹识图警告、一键切 V4 Pro 显识图提示并实传 deepseek-v4-pro、支持切官方新增模型', (
      tester,
    ) async {
      final tmp = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('pureread_home_model_'),
      ))!;
      final recordingClient = _RecordingCloudClient(
        onStream: (req) => '测试回复来自 ${req.model}',
      );
      late File samplePng;
      late PureReadController controller;
      await tester.runAsync(() async {
        samplePng = File('${tmp.path}/sample_img.png');
        await samplePng.writeAsBytes(
          base64Decode(
            'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+X2dIAAAAASUVORK5CYII=',
          ),
        );
        controller = await PureReadController.bootstrap(
          rootDirOverride: tmp,
          secretsOverride: _MemSecretStore('sk-home-test'),
          routerOverride: LlmProviderRouter(
            cloudClientFactory: () => recordingClient,
          ),
        );
        // 预先拉取一次官方 `/models`，将官方新增模型 deepseek-v5 纳入快捷切换列表
        await controller.fetchRemoteCloudModels();
      });
      addTearDown(() async {
        await tester.runAsync(() async => controller.dispose());
        await tester.runAsync(() => tmp.delete(recursive: true));
      });

      await tester.binding.setSurfaceSize(const Size(1200, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.pumpWidget(
        MaterialApp(
          theme: buildPureReadTheme(Brightness.light),
          home: Scaffold(
            body: SearchWorkbenchPage(
              controller: controller,
              onOpenSettings: () {},
              onOpenChapterInLibrary: (_, _, _) {},
              imagePickerOverride: () async => [samplePng.path],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final capsule = find.byKey(const ValueKey('model-switch-capsule'));
      expect(capsule, findsOneWidget);

      // 1) 常态直接显示具体模型名 DeepSeek Flash，而不是模糊的纯 "DeepSeek"
      expect(
        find.descendant(of: capsule, matching: find.text('DeepSeek Flash')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: capsule, matching: find.text('DeepSeek')),
        findsNothing,
      );

      // 2) 附带图片：默认 DeepSeek Flash 原生支持识图，绝不弹出不支持识图轻提示
      await tester.tap(find.byKey(const ValueKey('btn-composer-attach')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('attach-option-image')));
      final imgChip = find.byKey(
        ValueKey('attachment-chip-image:${samplePng.path}'),
      );
      await _pumpUntilFound(tester, imgChip);
      await tester.pumpAndSettle();
      expect(imgChip, findsOneWidget);
      expect(find.byKey(const ValueKey('composer-vision-hint')), findsNothing);

      // 3) 展开菜单：直显 DeepSeek Flash + deepseek-flash、DeepSeek V4 Pro + deepseek-v4-pro 与官方新增 deepseek-v5
      await tester.tap(capsule);
      await tester.pumpAndSettle();

      final flashItem = find.byKey(
        const ValueKey('model-menu-item-deepseek_flash'),
      );
      final proItem = find.byKey(
        const ValueKey('model-menu-item-deepseek_v4_pro'),
      );
      final v5Item = find.byKey(
        const ValueKey('model-menu-item-custom_cloud:deepseek-v5'),
      );
      expect(flashItem, findsOneWidget);
      expect(proItem, findsOneWidget);
      expect(v5Item, findsOneWidget);
      expect(
        find.descendant(of: flashItem, matching: find.text('DeepSeek Flash')),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: flashItem,
          matching: find.textContaining('deepseek-flash'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(of: proItem, matching: find.text('DeepSeek V4 Pro')),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: proItem,
          matching: find.textContaining('deepseek-v4-pro'),
        ),
        findsOneWidget,
      );

      // 4) 点击 DeepSeek V4 Pro -> 胶囊立即切为 DeepSeek V4 Pro，且因附带图片立即浮现纯文本识图提示
      await tester.tap(proItem);
      await _pumpUntilFound(
        tester,
        find.descendant(of: capsule, matching: find.text('DeepSeek V4 Pro')),
      );
      await tester.pumpAndSettle();

      expect(
        find.descendant(of: capsule, matching: find.text('DeepSeek V4 Pro')),
        findsOneWidget,
      );
      expect(controller.activeModel?.id, deepseekV4ProCloudModelId);
      expect(controller.settings.cloudModelName, 'deepseek-v4-pro');
      expect(find.byKey(const ValueKey('composer-vision-hint')), findsOneWidget);

      // 移除图片后发送提问 -> 验证底层实际传入 model == 'deepseek-v4-pro' 且消息归属显示 DeepSeek V4 Pro
      await tester.tap(
        find.byKey(ValueKey('attachment-remove-image:${samplePng.path}')),
      );
      await tester.pumpAndSettle();

      await tester.enterText(
        find.byKey(const ValueKey('search-main-input')),
        '请简述心衰的病理生理机制',
      );
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('btn-ask-evidence')));
      await _pumpUntilFound(tester, find.textContaining('deepseek-v4-pro'));
      await tester.pumpAndSettle();

      expect(recordingClient.requests, isNotEmpty);
      expect(recordingClient.requests.last.model, 'deepseek-v4-pro');
      expect(find.text('DeepSeek V4 Pro'), findsWidgets);

      // 5) 在主页一键切换至官方 `/models` 拉取的新模型 deepseek-v5 -> 胶囊与实发请求同步生效
      await tester.tap(capsule);
      await tester.pumpAndSettle();
      await tester.tap(v5Item);
      await _pumpUntilFound(
        tester,
        find.descendant(of: capsule, matching: find.text('deepseek-v5')),
      );
      await tester.pumpAndSettle();

      await tester.enterText(
        find.byKey(const ValueKey('search-main-input')),
        '补充说明利尿剂机制',
      );
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('btn-ask-evidence')));
      await _pumpUntilFound(tester, find.textContaining('测试回复来自 deepseek-v5'));
      await tester.pumpAndSettle();

      expect(recordingClient.requests.last.model, 'deepseek-v5');
      expect(tester.takeException(), isNull);
    });
  });

  group('场景 5：告别固定 8 知识点与长章 4 块抽样限制，按正文密度自然动态提炼', () {
    test('buildDensityGuidance 与实际 Prompt 零凑数限制、短2/长15条完整保留、9万字切分超4块且精准确重', () async {
      // 1) 检查不同字数/分块/本地密度引导均不含旧版固定条数凑数限制
      final samples = <String>[
        BookIndexer.buildDensityGuidance(
          charCount: 500,
          pageSpan: 1,
          chunkIndex: 0,
          totalChunks: 1,
        ),
        BookIndexer.buildDensityGuidance(
          charCount: 3000,
          pageSpan: 3,
          chunkIndex: 0,
          totalChunks: 1,
        ),
        BookIndexer.buildDensityGuidance(
          charCount: 10000,
          pageSpan: 8,
          chunkIndex: 0,
          totalChunks: 1,
        ),
        BookIndexer.buildDensityGuidance(
          charCount: 15000,
          pageSpan: 12,
          chunkIndex: 1,
          totalChunks: 6,
        ),
        BookIndexer.buildDensityGuidance(
          charCount: 600,
          pageSpan: 1,
          chunkIndex: 0,
          totalChunks: 1,
          isLocal: true,
        ),
        BookIndexer.buildDensityGuidance(
          charCount: 2200,
          pageSpan: 2,
          chunkIndex: 0,
          totalChunks: 3,
          isLocal: true,
        ),
      ];
      for (final g in samples) {
        expect(g, isNot(contains('5 至 8')));
        expect(g, isNot(contains('6 至 10')));
        expect(g, isNot(contains('8 至 14')));
        expect(g, isNot(contains('3 至 6')));
      }

      // 2) 超长文本（约 90,000 字）按 ~15,000 字连续切分超过 4 块（不再强压成 4 块），且首尾零丢失
      final para500 =
          '慢性肾脏病按肾小球滤过率分为五期，需严格控制血压、蛋白尿及电解质紊乱并监测血肌酐水平变化。' * 11;
      final ninetyKParas = <ParagraphRecord>[
        for (var i = 0; i < 180; i++)
          ParagraphRecord(
            id: 'p_$i',
            bookId: 'bk_90k',
            chapterId: 'ch_long',
            physicalPage: (i ~/ 2) + 1,
            logicalPage: (i ~/ 2) + 1,
            paraIndex: i % 2,
            text: '第${i + 1}段：$para500',
          ),
      ];
      final totalChars = ninetyKParas.fold<int>(
        0,
        (sum, p) => sum + p.text.length,
      );
      expect(totalChars, greaterThanOrEqualTo(85000));

      final chunks = BookIndexer.buildContextChunks(ninetyKParas);
      expect(chunks.length, greaterThan(4));
      expect(chunks.length, lessThanOrEqualTo(12));
      expect(chunks.first.combinedRaw, contains('第1段：'));
      expect(chunks.last.combinedRaw, contains('第180段：'));

      // 3) 实际蒸馏链路：短小节返回 2 条与长小节返回 15 条均完整保留不截断，且发送 Prompt 无旧凑数限制
      final tmp = await Directory.systemTemp.createTemp('pureread_density_kp_');
      addTearDown(() => tmp.delete(recursive: true));
      final db = await PureReadDb.open(':memory:');
      addTearDown(db.close);

      final recordingClient = _RecordingCloudClient(
        onStream: (req) {
          if (req.userPrompt.contains('短导言节')) {
            return jsonEncode({
              'knowledge_points': [
                {
                  'title': '学科定义',
                  'summary': '简明定义核心研究对象。',
                  'page': 1,
                  'source_text': '短导言节核心定义',
                  'tags': ['定义'],
                },
                {
                  'title': '学习方法',
                  'summary': '结合病例与机制学习。',
                  'page': 1,
                  'source_text': '结合病例与机制学习',
                  'tags': ['方法'],
                },
              ],
            });
          }
          return jsonEncode({
            'knowledge_points': [
              for (var i = 1; i <= 15; i++)
                {
                  'title': '长节独立考点 $i',
                  'summary': '详细阐述第 $i 项独立机制、阈值与治疗方案，保留精确剂量与禁忌条件。',
                  'page': 2 + (i % 5),
                  'source_text': '原书第 $i 条依据片段',
                  'tags': ['核心考点'],
                },
            ],
          });
        },
      );

      final indexer = BookIndexer(
        db: db,
        booksStorageDir: tmp,
        router: LlmProviderRouter(cloudClientFactory: () => recordingClient),
      );
      final longSecBody =
          '本节系统覆盖病因、发病机制、临床分型、辅助检查、诊断标准、鉴别诊断、首选药物剂量与禁忌证。' * 160;
      final book = indexer.indexExtractedPages(
        bookId: 'bk_density',
        categoryId: 'cat_default',
        title: '知识密度测试书',
        pdfPath: '',
        manualPageOffset: 0,
        outline: const [
          RawOutlineItem(title: '第一节 短导言节', pageNumber: 1),
          RawOutlineItem(title: '第二节 充实长节', pageNumber: 2),
        ],
        pages: [
          const ExtractedPageData(
            physicalPage: 1,
            fullText: '第一节 短导言节\n本节仅做概念导入与学习方法提示。',
            paragraphs: [
              (text: '第一节 短导言节\n本节仅做概念导入与学习方法提示。', bboxes: []),
            ],
          ),
          for (var p = 2; p <= 6; p++)
            ExtractedPageData(
              physicalPage: p,
              fullText: '第二节 充实长节第 $p 页\n$longSecBody',
              paragraphs: [(text: '第二节 充实长节第 $p 页\n$longSecBody', bboxes: [])],
            ),
        ],
      );

      final nodes = db.listTocNodes(book.id, substantiveOnly: true);
      final shortPts = await indexer.distillChapterKeyPoints(
        book: book,
        chapter: nodes[0],
        providerModelId: deepseekFlashCloudModelId,
        cloudBaseUrl: LlmModelRegistry.officialDeepSeekBaseUrl,
        cloudApiKey: 'sk-test',
        cloudModelName: 'deepseek-flash',
      );
      expect(shortPts, hasLength(2));

      final longPts = await indexer.distillChapterKeyPoints(
        book: book,
        chapter: nodes[1],
        providerModelId: deepseekFlashCloudModelId,
        cloudBaseUrl: LlmModelRegistry.officialDeepSeekBaseUrl,
        cloudApiKey: 'sk-test',
        cloudModelName: 'deepseek-flash',
      );
      expect(longPts, hasLength(15));

      for (final req in recordingClient.requests) {
        final combinedPrompt = '${req.systemPrompt}\n${req.userPrompt}';
        expect(combinedPrompt, isNot(contains('5 至 8')));
        expect(combinedPrompt, isNot(contains('6 至 10')));
        expect(combinedPrompt, isNot(contains('8 至 14')));
        expect(combinedPrompt, isNot(contains('3 至 6')));
      }

      // 4) 纯文本降级放宽上限（20 条不被截断成 16 条）与跨页同名通用标题不被误删
      final plain20 = [
        for (var i = 1; i <= 20; i++) '$i. 考点$i：详细描述第$i条临床关键结论与阈值。',
      ].join('\n');
      final degraded = LenientLlmJsonParser.parseOrDegradeKnowledgeExtraction(
        plain20,
        defaultPage: 1,
      );
      expect((degraded!['knowledge_points'] as List).length, 20);

      final deduped = BookIndexer.deduplicateKeyPoints(const [
        ChapterKeyPoint(
          title: '护理措施',
          summary: '冠心病患者卧床休息、吸氧并严密监测心电图与胸痛变化。',
          page: 3,
        ),
        ChapterKeyPoint(
          title: '护理措施',
          summary: '支气管哮喘患者取端坐位、避开过敏原并监测峰流速 PEF 变化。',
          page: 15,
        ),
        ChapterKeyPoint(
          title: '护理措施',
          summary: '冠心病患者急性期绝对卧床休息、吸氧并严密监测心电图、血压与胸痛性质变化。',
          page: 3,
        ),
      ]);
      expect(deduped, hasLength(2));
      expect(deduped.first.page, 3);
      expect(deduped.first.summary, contains('绝对卧床'));
      expect(deduped.last.page, 15);
    });
  });

  group('场景 6：一键提取全覆盖全部小节、断点续提、父章汇总展示与旧数据兼容', () {
    testWidgets('单章提整章全覆盖子节、父章分组速览、已提 2 节后默认断点续提剩余 3 节', (
      tester,
    ) async {
      final tmp = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('pureread_subsec_e2e_'),
      ))!;
      final extractedNodeTitles = <String>[];
      final recordingClient = _RecordingCloudClient(
        onStream: (req) {
          final match = RegExp(r'目录节点:\s*([^|\]]+)').firstMatch(req.userPrompt);
          final nodeTitle = (match?.group(1) ?? '未知节点').trim();
          extractedNodeTitles.add(nodeTitle);
          return jsonEncode({
            'knowledge_points': [
              {
                'title': '$nodeTitle 核心机制',
                'summary': '系统阐述 $nodeTitle 的核心病理机制与关键数值标准。',
                'page': 1,
                'source_text': '$nodeTitle 原文依据',
                'tags': ['核心机制'],
              },
              {
                'title': '$nodeTitle 临床处置',
                'summary': '明确 $nodeTitle 的首选治疗方案、剂量与禁忌证。',
                'page': 1,
                'source_text': '$nodeTitle 处置依据',
                'tags': ['治疗原则'],
              },
            ],
          });
        },
      );

      late PureReadController controller;
      await tester.runAsync(() async {
        controller = await PureReadController.bootstrap(
          rootDirOverride: tmp,
          secretsOverride: _MemSecretStore('sk-subsec'),
          routerOverride: LlmProviderRouter(
            cloudClientFactory: () => recordingClient,
          ),
        );
        _seedStructuredTextbook(
          controller.indexer,
          bookId: 'bk_subsec',
          title: '分层章节教材',
        );
        controller.notifyDataChanged();
      });
      addTearDown(() async {
        await tester.runAsync(() async => controller.dispose());
        await tester.runAsync(() => tmp.delete(recursive: true));
      });

      final allNodes = controller.db.listTocNodes(
        'bk_subsec',
        substantiveOnly: true,
      );
      final ch1 = allNodes.firstWhere((n) => n.title.contains('第一章'));
      final ch2 = allNodes.firstWhere((n) => n.title.contains('第二章'));
      final leaves = BookIndexer.resolveExtractionUnits(allNodes);
      expect(leaves, hasLength(5));

      await tester.binding.setSurfaceSize(const Size(1100, 820));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.pumpWidget(
        MaterialApp(
          theme: buildPureReadTheme(Brightness.light),
          home: Scaffold(
            body: LibraryPage(
              controller: controller,
              initialBookId: 'bk_subsec',
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 1) 初始状态：顶部工作流卡未虚标完成，明确展示共 5 节
      final extractStepBtn = find.byKey(const ValueKey('btn-extract-knowledge'));
      expect(extractStepBtn, findsOneWidget);
      expect(
        find.descendant(
          of: extractStepBtn,
          matching: find.textContaining('共 5 节'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: extractStepBtn,
          matching: find.byIcon(Icons.check_rounded),
        ),
        findsNothing,
      );

      // 2) 第一章点击「提整章 (3 节)」-> 自动逐节提取第一章全部 3 个小节（不对父章本身重复调 AI）
      final ch1DistillBtn = find.byKey(ValueKey('btn-distill-kp-${ch1.id}'));
      expect(ch1DistillBtn, findsOneWidget);
      expect(
        find.descendant(of: ch1DistillBtn, matching: find.text('提整章 (3 节)')),
        findsOneWidget,
      );

      await tester.tap(ch1DistillBtn);
      await _pumpUntilFound(
        tester,
        find.byKey(ValueKey('btn-view-kp-${ch1.id}')),
        maxTries: 120,
      );
      await tester.pumpAndSettle();

      expect(
        extractedNodeTitles,
        equals(['第一节 冠心病', '第二节 高血压', '第三节 心力衰竭']),
      );
      // 校验数据库：第一章的 3 个小节全部已有 keyPoints，且父章汇总 6 条知识点
      final refreshedAfterCh1 = controller.db.listTocNodes(
        'bk_subsec',
        substantiveOnly: true,
      );
      final ch1Leaves = BookIndexer.resolveExtractionUnits(
        refreshedAfterCh1,
        selectedRoots: [ch1],
      );
      expect(ch1Leaves, hasLength(3));
      for (final sec in ch1Leaves) {
        expect(sec.keyPoints, hasLength(2));
      }
      expect(
        find.descendant(
          of: find.byKey(ValueKey('btn-view-kp-${ch1.id}')),
          matching: find.text('共 6 知识点'),
        ),
        findsOneWidget,
      );

      // 点击第一章「共 6 知识点」-> 弹出速览弹窗，按 3 个小节分组展示
      await tester.tap(find.byKey(ValueKey('btn-view-kp-${ch1.id}')));
      await tester.pumpAndSettle();
      final kpSheet = find.byKey(ValueKey('chapter-kp-sheet-${ch1.id}'));
      expect(kpSheet, findsOneWidget);
      expect(
        find.descendant(
          of: kpSheet,
          matching: find.textContaining('已提取 3/3 节 · 共 6 个知识点'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(of: kpSheet, matching: find.text('第一节 冠心病')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: kpSheet, matching: find.text('第二节 高血压')),
        findsOneWidget,
      );
      // 向下滚动速览弹窗列表以核验第三个小节分组完整展示
      await tester.scrollUntilVisible(
        find.descendant(of: kpSheet, matching: find.text('第三节 心力衰竭')),
        200,
        scrollable: find
            .descendant(of: kpSheet, matching: find.byType(Scrollable))
            .first,
      );
      expect(
        find.descendant(of: kpSheet, matching: find.text('第三节 心力衰竭')),
        findsOneWidget,
      );
      // 关闭速览弹窗
      await tester.tapAt(const Offset(10, 10));
      await tester.pumpAndSettle();

      // 3) 模拟已提 2 节（清空第 3 节以精确测试「已提 2 节 + 剩余 3 节」断点续提场景）
      controller.db.updateChapterSummary(
        chapterId: ch1Leaves[2].id,
        keyPoints: const [],
        modelId: '',
        modelLabel: '',
      );
      controller.notifyDataChanged();
      await tester.pumpAndSettle();

      expect(
        find.descendant(
          of: extractStepBtn,
          matching: find.textContaining('已提取 2/5 节'),
        ),
        findsOneWidget,
      );

      // 打开批量提取面板 -> 验证默认断点续提跳过已提 2 节，仅提剩余 3 节
      extractedNodeTitles.clear();
      await tester.tap(extractStepBtn);
      await tester.pumpAndSettle();
      final batchSheet = find.byKey(const ValueKey('knowledge-extract-sheet'));
      expect(batchSheet, findsOneWidget);
      expect(
        find.byKey(const ValueKey('toggle-kp-reextract-existing')),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: batchSheet,
          matching: find.textContaining('自动跳过已提的 2 节'),
        ),
        findsOneWidget,
      );
      final startBatchBtn = find.byKey(
        const ValueKey('btn-start-extract-knowledge'),
      );
      expect(
        find.descendant(
          of: startBatchBtn,
          matching: find.text('开始提取（共 2 章 · 3 节）'),
        ),
        findsOneWidget,
      );

      await tester.tap(startBatchBtn);
      await _pumpUntilFound(
        tester,
        find.descendant(
          of: extractStepBtn,
          matching: find.textContaining('已提取 5/5 节'),
        ),
        maxTries: 120,
      );
      await tester.pumpAndSettle();

      // 仅对剩余 3 节发起请求，绝不重复请求已提的 2 节
      expect(
        extractedNodeTitles,
        equals(['第三节 心力衰竭', '第一节 慢性阻塞性肺疾病', '第二节 支气管哮喘']),
      );
      final allFinalLeaves = BookIndexer.resolveExtractionUnits(
        controller.db.listTocNodes('bk_subsec', substantiveOnly: true),
      );
      expect(allFinalLeaves, hasLength(5));
      for (final sec in allFinalLeaves) {
        expect(sec.keyPoints, isNotEmpty);
      }
      expect(
        find.descendant(
          of: find.byKey(ValueKey('btn-view-kp-${ch2.id}')),
          matching: find.text('共 4 知识点'),
        ),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('旧版仅父章有 keyPoints 时数据不丢、不虚标完成并提供一键按节重提', (
      tester,
    ) async {
      final tmp = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('pureread_legacy_parent_kp_'),
      ))!;
      final extractedTitles = <String>[];
      final recordingClient = _RecordingCloudClient(
        onStream: (req) {
          final match = RegExp(r'目录节点:\s*([^|\]]+)').firstMatch(req.userPrompt);
          final nodeTitle = (match?.group(1) ?? '').trim();
          extractedTitles.add(nodeTitle);
          return jsonEncode({
            'knowledge_points': [
              {
                'title': '$nodeTitle 新版小节考点',
                'summary': '按小节深度提炼的完整考点内容。',
                'page': 1,
                'source_text': '原文依据',
                'tags': ['新版按节'],
              },
            ],
          });
        },
      );

      late PureReadController controller;
      await tester.runAsync(() async {
        controller = await PureReadController.bootstrap(
          rootDirOverride: tmp,
          secretsOverride: _MemSecretStore('sk-legacy'),
          routerOverride: LlmProviderRouter(
            cloudClientFactory: () => recordingClient,
          ),
        );
        _seedStructuredTextbook(
          controller.indexer,
          bookId: 'bk_legacy_kp',
          title: '旧版整章兼容教材',
        );
        final nodes = controller.db.listTocNodes(
          'bk_legacy_kp',
          substantiveOnly: true,
        );
        final ch1 = nodes.firstWhere((n) => n.title.contains('第一章'));
        // 仅在旧版父章上写入 3 条知识点，其下 3 个小节均为空
        controller.db.updateChapterSummary(
          chapterId: ch1.id,
          keyPoints: const [
            ChapterKeyPoint(
              title: '旧版父章要点一',
              summary: '旧版本整章摘要保留内容 1。',
              page: 1,
            ),
            ChapterKeyPoint(
              title: '旧版父章要点二',
              summary: '旧版本整章摘要保留内容 2。',
              page: 4,
            ),
            ChapterKeyPoint(
              title: '旧版父章要点三',
              summary: '旧版本整章摘要保留内容 3。',
              page: 7,
            ),
          ],
          modelId: deepseekCloudModelId,
          modelLabel: 'DeepSeek V3',
        );
        controller.notifyDataChanged();
      });
      addTearDown(() async {
        await tester.runAsync(() async => controller.dispose());
        await tester.runAsync(() => tmp.delete(recursive: true));
      });

      final allNodes = controller.db.listTocNodes(
        'bk_legacy_kp',
        substantiveOnly: true,
      );
      final ch1 = allNodes.firstWhere((n) => n.title.contains('第一章'));
      final ch1Summary = BookIndexer.summarizeNodeKnowledge(ch1, allNodes);
      expect(ch1Summary.extractedUnits, 0);
      expect(ch1Summary.totalUnits, 3);
      expect(ch1Summary.legacyOwnKeyPointsCount, 3);

      await tester.binding.setSurfaceSize(const Size(1100, 820));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.pumpWidget(
        MaterialApp(
          theme: buildPureReadTheme(Brightness.light),
          home: Scaffold(
            body: LibraryPage(
              controller: controller,
              initialBookId: 'bk_legacy_kp',
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 顶部未虚标完成，提示待按节提取；第一章行展示旧版 3 条且可点击查看
      final extractStepBtn = find.byKey(const ValueKey('btn-extract-knowledge'));
      expect(
        find.descendant(
          of: extractStepBtn,
          matching: find.textContaining('待按节提取（共 5 节）'),
        ),
        findsOneWidget,
      );
      final ch1ViewBtn = find.byKey(ValueKey('btn-view-kp-${ch1.id}'));
      expect(
        find.descendant(of: ch1ViewBtn, matching: find.text('旧版 3 条 · 按节提')),
        findsOneWidget,
      );

      // 打开速览弹窗：旧版 3 条知识点完整可见不丢失，且提供一键「按节提取 (3 节)」
      await tester.tap(ch1ViewBtn);
      await tester.pumpAndSettle();
      expect(find.textContaining('旧版父章要点一'), findsOneWidget);
      expect(find.textContaining('旧版父章要点二'), findsOneWidget);
      expect(find.textContaining('旧版父章要点三'), findsOneWidget);

      final reextractBySecBtn = find.byKey(
        const ValueKey('btn-sheet-extract-by-section'),
      );
      expect(reextractBySecBtn, findsOneWidget);
      await tester.tap(reextractBySecBtn);
      await _pumpUntilFound(
        tester,
        find.descendant(
          of: find.byKey(ValueKey('btn-view-kp-${ch1.id}')),
          matching: find.text('共 3 知识点'),
        ),
        maxTries: 120,
      );
      await tester.pumpAndSettle();

      expect(
        extractedTitles,
        equals(['第一节 冠心病', '第二节 高血压', '第三节 心力衰竭']),
      );
      final refreshedLeaves = BookIndexer.resolveExtractionUnits(
        controller.db.listTocNodes('bk_legacy_kp', substantiveOnly: true),
        selectedRoots: [ch1],
      );
      for (final sec in refreshedLeaves) {
        expect(sec.keyPoints, hasLength(1));
        expect(sec.keyPoints.first.title, contains('新版小节考点'));
      }
      expect(tester.takeException(), isNull);
    });
  });

  group('场景 7：后台知识点提炼返回主页绝不中断、主页微胶囊可直达、手动停止生效且版本号固定 1.0.0', () {
    testWidgets('文库启动提炼后退回主页不中断并全量落库，且点击主页微胶囊可返回停止', (
      tester,
    ) async {
      expect(SettingsSyncPage.appVersion, '1.0.0');

      final tmp = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('pureread_bg_extract_'),
      ))!;
      final gates = <Completer<void>>[];
      final startedNodes = <String>[];
      var cancelledSeen = false;

      final gatedClient = _GatedCloudClient(
        onStart: (prompt, cancelToken) {
          final match = RegExp(r'目录节点:\s*([^|\]]+)').firstMatch(prompt);
          final title = (match?.group(1) ?? '未知').trim();
          startedNodes.add(title);
          final gate = Completer<void>();
          gates.add(gate);
          cancelToken?.whenCancelled.then((_) {
            cancelledSeen = true;
            if (!gate.isCompleted) gate.complete();
          });
          return (gate: gate, title: title);
        },
      );

      late PureReadController controller;
      await tester.runAsync(() async {
        controller = await PureReadController.bootstrap(
          rootDirOverride: tmp,
          secretsOverride: _MemSecretStore('sk-bg-test'),
          routerOverride: LlmProviderRouter(
            cloudClientFactory: () => gatedClient,
          ),
        );
        _seedStructuredTextbook(
          controller.indexer,
          bookId: 'bk_bg_extract',
          title: '内科护理学 第七版',
        );
        controller.notifyDataChanged();
      });
      addTearDown(() async {
        await tester.runAsync(() async => controller.dispose());
        await tester.runAsync(() => tmp.delete(recursive: true));
      });

      final allNodes = controller.db.listTocNodes(
        'bk_bg_extract',
        substantiveOnly: true,
      );
      final ch1 = allNodes.firstWhere((n) => n.title.contains('第一章'));
      final ch2 = allNodes.firstWhere((n) => n.title.contains('第二章'));

      await tester.binding.setSurfaceSize(const Size(1180, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.pumpWidget(PureReadApp(controller: controller));
      await tester.pumpAndSettle();

      // 1) 启动直达专业库首页 -> 分类 -> 书本目录 -> 点击第一章「提整章 (3 节)」
      await tester.tap(find.byKey(const ValueKey('category-card-cat_default')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('book-card-bk_bg_extract')));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(ValueKey('btn-distill-kp-${ch1.id}')));
      await _pumpUntil(tester, () async => gates.length == 1);
      expect(controller.isExtractingKnowledge, isTrue);
      expect(
        find.byKey(const ValueKey('knowledge-batch-progress-banner')),
        findsOneWidget,
      );

      Future<void> pumpTransition() async {
        await tester.pump(const Duration(milliseconds: 250));
        await tester.pump(const Duration(milliseconds: 250));
      }

      // 2) 在第 1 节仍在请求中时，退回书架 -> 分类主页 -> 切入 AI 助手页（LibraryPage 彻底 dispose）
      await tester.tap(find.byKey(const ValueKey('btn-library-back')));
      await pumpTransition();
      // 书架页仍显示「后台提炼中」徽标与顶部进度横幅
      expect(
        find.byKey(const ValueKey('book-card-distilling-bk_bg_extract')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('knowledge-batch-progress-banner')),
        findsOneWidget,
      );

      await tester.tap(find.byKey(const ValueKey('btn-library-back')));
      await pumpTransition();
      await tester.tap(find.byKey(const ValueKey('btn-open-ai')));
      await pumpTransition();

      // 已回到主页，LibraryPage 已彻底卸载，但后台提炼绝不中断！
      expect(find.byKey(const ValueKey('page-search')), findsOneWidget);
      expect(find.byKey(const ValueKey('page-library')), findsNothing);
      expect(cancelledSeen, isFalse);
      expect(controller.isExtractingKnowledge, isTrue);
      expect(
        find.byKey(const ValueKey('home-bg-extraction-pill')),
        findsOneWidget,
      );

      // 3) 停留在主页状态下依次放行全部 3 个小节 -> 全程在后台自动跑完并落库
      gates[0].complete();
      await _pumpUntil(tester, () async => gates.length == 2);
      expect(controller.knowledgeExtraction?.completed, 1);

      gates[1].complete();
      await _pumpUntil(tester, () async => gates.length == 3);
      expect(controller.knowledgeExtraction?.completed, 2);

      gates[2].complete();
      await _pumpUntil(
        tester,
        () async => !controller.isExtractingKnowledge,
        maxTries: 120,
      );
      await pumpTransition();

      expect(cancelledSeen, isFalse);
      expect(
        startedNodes,
        equals(['第一节 冠心病', '第二节 高血压', '第三节 心力衰竭']),
      );
      expect(find.byKey(const ValueKey('home-bg-extraction-pill')), findsNothing);
      expect(find.textContaining('知识点提取完成：共 3 节'), findsOneWidget);

      final ch1Leaves = BookIndexer.resolveExtractionUnits(
        controller.db.listTocNodes('bk_bg_extract', substantiveOnly: true),
        selectedRoots: [ch1],
      );
      expect(ch1Leaves, hasLength(3));
      for (final leaf in ch1Leaves) {
        expect(leaf.keyPoints, isNotEmpty);
      }

      // 4) 再启动第二章（2 节），回主页点「后台提炼中」胶囊直达该书目录并点「停止」主动取消
      gates.clear();
      startedNodes.clear();
      await tester.tap(find.byKey(const ValueKey('btn-open-library')));
      await pumpTransition();
      await tester.tap(find.byKey(const ValueKey('category-card-cat_default')));
      await pumpTransition();
      await tester.tap(find.byKey(const ValueKey('book-card-bk_bg_extract')));
      await pumpTransition();

      await tester.tap(find.byKey(ValueKey('btn-distill-kp-${ch2.id}')));
      await _pumpUntil(tester, () async => gates.length == 1);

      // 返回分类主页 -> 切入 AI 助手页 -> 点击顶栏「提炼中」胶囊直达《内科护理学 第七版》目录
      await tester.tap(find.byKey(const ValueKey('btn-library-back')));
      await pumpTransition();
      await tester.tap(find.byKey(const ValueKey('btn-library-back')));
      await pumpTransition();
      await tester.tap(find.byKey(const ValueKey('btn-open-ai')));
      await pumpTransition();
      expect(find.byKey(const ValueKey('page-library')), findsNothing);
      expect(
        find.byKey(const ValueKey('home-bg-extraction-pill')),
        findsOneWidget,
      );

      await tester.tap(find.byKey(const ValueKey('home-bg-extraction-pill')));
      await pumpTransition();
      expect(find.byKey(const ValueKey('library-level3-toc')), findsOneWidget);

      // 主动点击「停止」按钮 -> 后台任务真正停止
      await tester.tap(find.byKey(const ValueKey('btn-stop-batch-knowledge')));
      await _pumpUntil(
        tester,
        () async => !controller.isExtractingKnowledge,
        maxTries: 120,
      );
      await pumpTransition();
      expect(cancelledSeen, isTrue);
      expect(
        find.byKey(const ValueKey('knowledge-batch-progress-banner')),
        findsNothing,
      );
      expect(tester.takeException(), isNull);
    });
  });
}

class _GatedCloudClient extends DeepSeekClient {
  _GatedCloudClient({required this.onStart});

  final ({Completer<void> gate, String title}) Function(
    String userPrompt,
    AiCancelToken? cancelToken,
  )
  onStart;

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
    final prompt = messages.map((m) => m.content).join('\n');
    final started = onStart(prompt, cancelToken);
    await started.gate.future;
    if (cancelToken?.isCancelled == true) {
      throw const AiRequestCancelled();
    }
    final payload = jsonEncode({
      'knowledge_points': [
        {
          'title': '${started.title} 后台提炼要点',
          'summary': '验证返回主页后仍可在后台持续完成提炼并落库。',
          'page': 1,
          'source_text': '${started.title} 原文依据',
          'tags': ['后台提炼'],
        },
      ],
    });
    onDelta(ChatDelta(content: payload));
    onDelta(const ChatDelta(done: true, finishReason: 'stop'));
  }
}
