import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pdfrx/pdfrx.dart';
import 'package:pureread/ai/deepseek_client.dart';
import 'package:pureread/ai/local_llm/llm_model_registry.dart';
import 'package:pureread/ai/local_llm/llm_provider_router.dart';
import 'package:pureread/ai/local_llm/local_llm_output_sanitizer.dart';
import 'package:pureread/ai/local_llm/local_llm_runtime_manager.dart';
import 'package:pureread/ai/local_llm/local_model_manager.dart';
import 'package:pureread/ai/sse.dart';
import 'package:pureread/data/models.dart';
import 'package:pureread/data/pureread_db.dart';
import 'package:pureread/indexing/book_indexer.dart';
import 'package:pureread/indexing/toc_parser.dart';
import 'package:pureread/main.dart';
import 'package:pureread/secrets/secret_store.dart';
import 'package:pureread/state/pureread_controller.dart';
import 'package:pureread/ui/liquid_glass.dart';
import 'package:pureread/ui/pdf_evidence_viewer.dart';
import 'package:pureread/ui/search_workbench_page.dart';

class _MemSecretStore extends SecretStore {
  _MemSecretStore(this.apiKey);
  String? apiKey;

  @override
  Future<String?> read() async => apiKey;

  @override
  Future<void> write(String? value) async => apiKey = value;
}

class _StubCloudClient extends DeepSeekClient {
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
    final prompt = messages.map((m) => m.content).join('\n');
    final reply = prompt.contains('提炼') || (systemPrompt ?? '').contains('knowledge_points')
        ? jsonEncode({
            'knowledge_points': [
              {
                'title': '整体护理与气道评估',
                'summary': '重点掌握呼吸系统疾病的气流受限特征与规范护理评估。',
                'page': 10,
                'source_text': '内科护理学是临床护理学的重要组成部分',
                'tags': ['核心概念'],
              },
              {
                'title': '循证护理干预',
                'summary': '结合临床体征制定分期护理干预方案。',
                'page': 11,
                'source_text': '临床评估、护理诊断与循证实践要点',
                'tags': ['护理措施'],
              },
            ],
          })
        : '测试响应';
    onDelta(ChatDelta(content: reply));
    onDelta(const ChatDelta(done: true, finishReason: 'stop'));
  }
}

/// 构建带样本教材（带页码偏移 + 多章节）的完整测试控制器。
Future<({Directory tmp, PureReadController controller})> _createTestEnv(
  WidgetTester tester, {
  int pageOffset = 9,
}) async {
  final tmp = (await tester.runAsync(
    () => Directory.systemTemp.createTemp('pureread_nav_ui_'),
  ))!;

  late PureReadController controller;
  await tester.runAsync(() async {
    controller = await PureReadController.bootstrap(
      rootDirOverride: tmp,
      secretsOverride: _MemSecretStore('test-key'),
      routerOverride: LlmProviderRouter(
        cloudClientFactory: () => _StubCloudClient(),
      ),
    );
    final pages = <ExtractedPageData>[
      for (var i = 1; i <= 20; i++)
        ExtractedPageData(
          physicalPage: i,
          fullText: i == 10
              ? '第一章 绪论\n内科护理学是临床护理学的重要组成部分，强调整体护理理念。'
              : i == 15
              ? '第二章 呼吸系统疾病\n慢性阻塞性肺疾病以持续气流受限为特征。'
              : '正文内容第 $i 页，包含临床评估、护理诊断与循证实践要点。',
          paragraphs: [
            (
              text: i == 10
                  ? '内科护理学是临床护理学的重要组成部分，强调整体护理理念。'
                  : i == 15
                  ? '慢性阻塞性肺疾病以持续气流受限为特征。'
                  : '正文内容第 $i 页，包含临床评估、护理诊断与护理干预措施。',
              bboxes: const [
                NormalizedBBox(left: 0.1, top: 0.12, right: 0.9, bottom: 0.24),
              ],
            ),
          ],
        ),
    ];

    controller.indexer.indexExtractedPages(
      bookId: 'bk_nursing_7',
      categoryId: 'cat_default',
      title: '内科护理学 第七版',
      discipline: '临床护理',
      pdfPath: '',
      manualPageOffset: pageOffset,
      outline: const [
        RawOutlineItem(title: '第一章 绪论', pageNumber: 10),
        RawOutlineItem(title: '第二章 呼吸系统疾病', pageNumber: 15),
      ],
      pages: pages,
    );
    controller.db.setMeta('last_book_id', 'bk_nursing_7');
    controller.db.setMeta('last_chapter_id', 'bk_nursing_7_toc_1');
    controller.db.setMeta('last_page', '10');
    controller.notifyDataChanged();
  });

  addTearDown(() async {
    await tester.runAsync(() async => controller.dispose());
    await tester.runAsync(() => tmp.delete(recursive: true));
  });

  return (tmp: tmp, controller: controller);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('无侧边栏透明玻璃圆圈顶栏、文库全层级回退、目录后知识点提取与沉浸阅读测试', () {
    testWidgets('手机窄屏 (390x844) 零左侧菜单、右上角三玻璃圆圈、文库三级流畅进退 + 偏移同号 + 零溢出', (
      tester,
    ) async {
      final env = await _createTestEnv(tester, pageOffset: 9);

      await tester.binding.setSurfaceSize(const Size(390, 844));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.pumpWidget(PureReadApp(controller: env.controller));
      await tester.pumpAndSettle();

      // 0. 主页直接呈现双阅读库（默认专业库），右上角含 AI 助手与设置透明玻璃小圆圈
      expect(find.byKey(const ValueKey('library-level1-categories')), findsOneWidget);
      expect(find.byKey(const ValueKey('library-space-switcher')), findsOneWidget);
      expect(find.byKey(const ValueKey('btn-open-ai')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('btn-open-ai')));
      await tester.pumpAndSettle();

      // 1. AI 助手页彻底移除左侧菜单栏与三条杠；右上角展示 3 个透明玻璃小圆圈（+、文库、设置）
      expect(find.byKey(const ValueKey('btn-open-drawer')), findsNothing);
      expect(find.byKey(const ValueKey('liquid-nav-drawer')), findsNothing);
      final projBtn = find.byKey(const ValueKey('btn-chat-projects'));
      final libBtn = find.byKey(const ValueKey('btn-open-library'));
      final settingsBtn = find.byKey(const ValueKey('btn-open-settings'));
      expect(projBtn, findsOneWidget);
      expect(libBtn, findsOneWidget);
      expect(settingsBtn, findsOneWidget);

      // 三颗按钮均位于右上角且为等大正圆透明玻璃圆圈（LiquidGlassCircleButton，无 InkWell 黑涟漪）
      expect(tester.widget(projBtn), isA<LiquidGlassCircleButton>());
      expect(tester.widget(libBtn), isA<LiquidGlassCircleButton>());
      expect(tester.widget(settingsBtn), isA<LiquidGlassCircleButton>());
      final projRect = tester.getRect(projBtn);
      final libRect = tester.getRect(libBtn);
      final settingsRect = tester.getRect(settingsBtn);
      expect(projRect.width, closeTo(projRect.height, 0.5));
      expect(libRect.width, closeTo(libRect.height, 0.5));
      expect(settingsRect.width, closeTo(settingsRect.height, 0.5));
      expect(projRect.right, lessThan(libRect.left));
      expect(libRect.right, lessThan(settingsRect.left));
      expect(settingsRect.right, greaterThan(340));
      expect(
        find.descendant(of: libBtn, matching: find.byType(InkWell)),
        findsNothing,
      );

      // 2. 点击右上角书本玻璃圆圈回到文库一级分类页（不再直接赤裸呈现书本）
      await tester.tap(libBtn);
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('library-level1-categories')), findsOneWidget);
      expect(find.byKey(const ValueKey('btn-new-category')), findsOneWidget);
      expect(find.byKey(const ValueKey('category-card-cat_default')), findsOneWidget);
      expect(find.byKey(const ValueKey('library-topbar')), findsOneWidget);
      expect(find.byKey(const ValueKey('btn-open-ai')), findsOneWidget);
      expect(find.byKey(const ValueKey('btn-open-drawer')), findsNothing);

      // 点击分类卡片进入二级分类书架
      await tester.tap(find.byKey(const ValueKey('category-card-cat_default')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('library-level2-books')), findsOneWidget);
      // 页码偏移正负号统一性
      expect(find.text('偏移 -9'), findsNothing);
      expect(find.text('偏移 +9'), findsOneWidget);

      // 3. 点击书籍卡片进入目录与知识点工作台
      await tester.tap(find.byKey(const ValueKey('book-card-bk_nursing_7')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('library-level3-toc')), findsOneWidget);
      expect(find.byKey(const ValueKey('btn-library-back')), findsOneWidget);
      expect(find.byKey(const ValueKey('toc-knowledge-workflow-bar')), findsOneWidget);
      expect(find.byKey(const ValueKey('btn-reextract-toc')), findsOneWidget);
      expect(find.byKey(const ValueKey('btn-extract-knowledge')), findsOneWidget);

      // 4. 点击章节进入原文阅读页
      await tester.tap(find.byKey(const ValueKey('toc-node-bk_nursing_7_toc_1')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('library-level4-study-compact')), findsOneWidget);
      expect(find.byKey(const ValueKey('btn-library-back')), findsOneWidget);

      // 5. 逐级点击左上角透明玻璃圆圈返回：阅读 -> 目录 -> 分类书架 -> 文库分类主页，并可随时再点右上角 AI 圆圈进对话
      await tester.tap(find.byKey(const ValueKey('btn-library-back')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('library-level3-toc')), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('btn-library-back')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('library-level2-books')), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('btn-library-back')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('library-level1-categories')), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('btn-open-ai')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('page-search')), findsOneWidget);

      final err = tester.takeException();
      expect(err, isNull, reason: err is FlutterError ? err.toStringDeep() : '$err');
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('阅读页极致紧凑单行顶栏 (<=48px) + 一键沉浸全屏 (0px 顶栏) + 全部阅读功能可用', (
      tester,
    ) async {
      final env = await _createTestEnv(tester, pageOffset: 9);

      await tester.binding.setSurfaceSize(const Size(360, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.pumpWidget(PureReadApp(controller: env.controller));
      await tester.pumpAndSettle();

      // 主页直接落在专业库分类页 -> 分类书架 -> 目录 -> 阅读页
      await tester.tap(find.byKey(const ValueKey('category-card-cat_default')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('book-card-bk_nursing_7')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('toc-node-bk_nursing_7_toc_1')));
      await tester.pumpAndSettle();

      // 1. 验证顶部空间大幅压缩：仅存在唯一紧凑单行顶栏，无 PDF 内部重复工具栏与三条杠
      final readerTopBar = find.byKey(const ValueKey('reader-compact-topbar'));
      expect(readerTopBar, findsOneWidget);
      expect(tester.getRect(readerTopBar).height, lessThanOrEqualTo(48));
      expect(find.byKey(const ValueKey('pdf-viewer-header')), findsNothing);
      expect(find.byKey(const ValueKey('btn-open-drawer')), findsNothing);

      final viewerFinder = find.byKey(const ValueKey('pdf-evidence-viewer-bk_nursing_7'));
      expect(viewerFinder, findsOneWidget);
      final normalViewerHeight = tester.getRect(viewerFinder).height;
      expect(normalViewerHeight, greaterThanOrEqualTo(700));

      // 2. 点击沉浸全屏按钮 -> 顶栏平滑收起至 0px
      await tester.tap(find.byKey(const ValueKey('btn-reader-immersive')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('reader-compact-topbar')), findsNothing);
      expect(find.byKey(const ValueKey('btn-exit-immersive')), findsOneWidget);
      expect(tester.getRect(viewerFinder).height, greaterThan(normalViewerHeight));

      await tester.tap(find.byKey(const ValueKey('btn-exit-immersive')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('reader-compact-topbar')), findsOneWidget);

      // 3. 页内查找栏正常呼出与关闭
      await tester.tap(find.byKey(const ValueKey('btn-reader-find')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('pdf-find-bar')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('btn-reader-find')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('pdf-find-bar')), findsNothing);

      // 4. 点击页码胶囊快速跳转页码（物理页 10 偏移 +9 => 书本 P.1，跳到书本 P.6 => 物理 P.15）
      await tester.tap(find.byKey(const ValueKey('btn-reader-page-jump')));
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const ValueKey('input-reader-jump-page')), '6');
      await tester.tap(find.text('跳转'));
      await tester.pumpAndSettle();
      expect(find.text('P.6'), findsOneWidget);

      // 5. 切换「知识点」Tab 后，通过更多菜单点「新增批注」自动切回原文并弹出批注弹窗
      await tester.tap(find.byKey(const ValueKey('study-tab-points')));
      await tester.pumpAndSettle();
      expect(find.text('本章知识点'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('btn-reader-more')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('新增批注'));
      await tester.pumpAndSettle();
      expect(find.textContaining('新增批注 · P.15'), findsOneWidget);
      await tester.enterText(find.byType(TextField).last, '重点掌握气流受限特征');
      await tester.tap(find.text('保存'));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('pdf-annotations-drawer')), findsOneWidget);
      expect(find.text('重点掌握气流受限特征'), findsOneWidget);

      await tester.tap(find.byTooltip('收起批注'));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('study-tab-check')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('chapter-check-panel')), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('study-tab-pdf')));
      await tester.pumpAndSettle();
      expect(viewerFinder, findsOneWidget);

      final err = tester.takeException();
      expect(err, isNull, reason: err is FlutterError ? err.toStringDeep() : '$err');
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('从检索工作台直跳书本阅读时返回直达工作台；切全书目录后再逐级回退', (
      tester,
    ) async {
      final env = await _createTestEnv(tester, pageOffset: 9);

      await tester.binding.setSurfaceSize(const Size(390, 844));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.pumpWidget(PureReadApp(controller: env.controller));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('btn-open-ai')));
      await tester.pumpAndSettle();

      final workbench = tester.widget<SearchWorkbenchPage>(
        find.byType(SearchWorkbenchPage),
      );
      workbench.onOpenChapterInLibrary('bk_nursing_7', 'bk_nursing_7_toc_1', 10);
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('library-level4-study-compact')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('btn-library-back')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('page-search')), findsOneWidget);
      expect(env.controller.topNavIndex, 1);

      final workbenchAgain = tester.widget<SearchWorkbenchPage>(
        find.byType(SearchWorkbenchPage),
      );
      workbenchAgain.onOpenChapterInLibrary(
        'bk_nursing_7',
        'bk_nursing_7_toc_1',
        10,
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('btn-reader-more')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('全书目录'));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('library-level3-toc')), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('btn-library-back')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('library-level2-books')), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('btn-library-back')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('library-level1-categories')), findsOneWidget);

      final err = tester.takeException();
      expect(err, isNull, reason: err is FlutterError ? err.toStringDeep() : '$err');
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('PopScope 拦截 Android 系统返回键：逐级退出沉浸 -> 阅读 -> 目录 -> 书架 -> 对话首页', (
      tester,
    ) async {
      final env = await _createTestEnv(tester, pageOffset: 9);

      await tester.binding.setSurfaceSize(const Size(390, 844));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.pumpWidget(PureReadApp(controller: env.controller));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('category-card-cat_default')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('book-card-bk_nursing_7')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('toc-node-bk_nursing_7_toc_1')));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('btn-reader-immersive')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('btn-exit-immersive')), findsOneWidget);

      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('reader-compact-topbar')), findsOneWidget);

      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('library-level3-toc')), findsOneWidget);

      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('library-level2-books')), findsOneWidget);

      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('library-level1-categories')), findsOneWidget);

      // 再验证从主页点进 AI 助手页后，系统返回键可平滑回退至阅读库主页
      await tester.tap(find.byKey(const ValueKey('btn-open-ai')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('page-search')), findsOneWidget);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(env.controller.topNavIndex, 0);
      expect(find.byKey(const ValueKey('library-level1-categories')), findsOneWidget);

      final err = tester.takeException();
      expect(err, isNull, reason: err is FlutterError ? err.toStringDeep() : '$err');
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('文库两步流程：目录提取后解锁知识点提取，支持单章与批量提取、速览知识点及父章跨子节段落兜底', (
      tester,
    ) async {
      final env = await _createTestEnv(tester, pageOffset: 9);

      // 构造一本「无目录」的书，验证未提取目录前「提取知识点」提示先提取目录
      await tester.runAsync(() async {
        final now = DateTime.now().toUtc();
        env.controller.db.upsertBook(
          PureBook(
            id: 'bk_no_toc',
            categoryId: 'cat_default',
            title: '待解析教材',
            discipline: '临床护理',
            pdfPath: '',
            totalPages: 5,
            substantivePages: 5,
            createdAt: now,
            updatedAt: now,
          ),
        );
        env.controller.notifyDataChanged();
      });

      await tester.binding.setSurfaceSize(const Size(390, 844));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.pumpWidget(PureReadApp(controller: env.controller));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('category-card-cat_default')));
      await tester.pumpAndSettle();

      // 1) 无目录书本：点击进入后显示「请先提取目录」，点击提取知识点无弹窗
      await tester.tap(find.byKey(const ValueKey('book-card-bk_no_toc')));
      await tester.pumpAndSettle();
      expect(find.text('请先提取目录'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('btn-extract-knowledge')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('knowledge-extract-sheet')), findsNothing);

      // 返回书架，进入《内科护理学 第七版》
      await tester.tap(find.byKey(const ValueKey('btn-library-back')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('book-card-bk_nursing_7')));
      await tester.pumpAndSettle();

      // 2) 点击「1. 提取目录」重新提取目录并给出下一步引导提示
      await tester.tap(find.byKey(const ValueKey('btn-reextract-toc')));
      await tester.pumpAndSettle();
      expect(find.textContaining('目录已提取'), findsOneWidget);

      // 重新设定页码偏移 +9，验证逻辑页码展示（物理 P.10 -> 逻辑 P.1）
      await tester.runAsync(() async {
        env.controller.db.updateBookPageOffset('bk_nursing_7', 9);
        env.controller.notifyDataChanged();
      });
      await tester.pumpAndSettle();

      // 3) 点击「2. 提取知识点」打开简洁批量提取面板并开始提取
      await tester.tap(find.byKey(const ValueKey('btn-extract-knowledge')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('knowledge-extract-sheet')), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('btn-start-extract-knowledge')));
      for (var i = 0; i < 40 && find.text('2 知识点').evaluate().isEmpty; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 15)));
        await tester.pump();
      }
      await tester.pumpAndSettle();

      // 4) 提取后目录行直接显示「2 知识点」，点击可直接打开知识点速览 Sheet（且页码按逻辑页码展示 P.1）
      expect(find.text('2 知识点'), findsWidgets);
      final firstKpChip = find.text('2 知识点').first;
      await tester.tap(firstKpChip);
      await tester.pumpAndSettle();
      expect(find.text('1. 整体护理与气道评估'), findsOneWidget);
      expect(find.text('[P.1]'), findsOneWidget);

      // 点击页码角标直接跳入原文阅读页
      await tester.tap(find.text('[P.1]'));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('library-level4-study-compact')), findsOneWidget);

      final err = tester.takeException();
      expect(err, isNull, reason: err is FlutterError ? err.toStringDeep() : '$err');
      await tester.pumpWidget(const SizedBox.shrink());
    });

    test('PDF 阅读器滑动物理参数消除阻力感：启用原生顺滑滚动物理 + onGeneralTap 正确放行文本选区清除', () {
      var tapCount = 0;
      final params = PdfEvidenceViewer.buildSmoothViewerParams(
        backgroundColor: Colors.white,
        onCanvasTap: () => tapCount++,
      );

      expect(params.scrollPhysics, isA<PureReadPdfScrollPhysics>());
      expect(params.scrollPhysics, isA<BouncingScrollPhysics>());
      expect(params.scrollPhysicsScale, isA<ClampingScrollPhysics>());
      expect(
        params.interactionDelegateProvider,
        isA<PdfViewerScrollInteractionDelegateProviderPhysics>(),
      );
      expect(params.verticalCacheExtent, greaterThanOrEqualTo(3.0));
      expect(params.scrollByMouseWheel, greaterThanOrEqualTo(0.5));
      expect(params.onGeneralTap, isNotNull);

      // 校验超低阻力自然滑行物理：同力度一滑的距离至少是 Flutter 默认 Bouncing 的 2 倍
      const customPhysics = PureReadPdfScrollPhysics();
      const defaultBouncing = BouncingScrollPhysics(
        decelerationRate: ScrollDecelerationRate.normal,
      );
      final verticalMetrics = FixedScrollMetrics(
        minScrollExtent: 0.0,
        maxScrollExtent: 40000.0,
        pixels: 2000.0,
        viewportDimension: 800.0,
        axisDirection: AxisDirection.down,
        devicePixelRatio: 3.0,
      );
      final customSim = customPhysics.createBallisticSimulation(
        verticalMetrics,
        3000.0,
      )!;
      final defaultSim = defaultBouncing.createBallisticSimulation(
        verticalMetrics,
        3000.0,
      )!;
      final customTravel = customSim.x(6.0) - verticalMetrics.pixels;
      final defaultTravel = defaultSim.x(6.0) - verticalMetrics.pixels;
      expect(customTravel, greaterThan(defaultTravel * 2.0));
      expect(customPhysics.maxFlingVelocity, greaterThanOrEqualTo(15000.0));

      // 校验适应屏宽时横向自动锁定，竖向快滑不左右飘移
      final lockedHorizontal = FixedScrollMetrics(
        minScrollExtent: 0.0,
        maxScrollExtent: 0.0,
        pixels: 0.0,
        viewportDimension: 390.0,
        axisDirection: AxisDirection.right,
        devicePixelRatio: 3.0,
      );
      expect(customPhysics.shouldAcceptUserOffset(lockedHorizontal), isFalse);
      expect(
        customPhysics.createBallisticSimulation(lockedHorizontal, 800.0),
        isNull,
      );

      expect(
        PdfEvidenceViewer.handleSmoothPdfTap(
          tapType: PdfViewerGeneralTapType.tap,
          tapOn: PdfViewerPart.background,
          hasSelectedText: true,
          onCanvasTap: () => tapCount++,
        ),
        isFalse,
      );
      expect(tapCount, 0);

      expect(
        PdfEvidenceViewer.handleSmoothPdfTap(
          tapType: PdfViewerGeneralTapType.doubleTap,
          tapOn: PdfViewerPart.nonSelectedText,
          hasSelectedText: false,
          onCanvasTap: () => tapCount++,
        ),
        isFalse,
      );
      expect(tapCount, 0);

      expect(
        PdfEvidenceViewer.handleSmoothPdfTap(
          tapType: PdfViewerGeneralTapType.tap,
          tapOn: PdfViewerPart.nonSelectedText,
          hasSelectedText: false,
          onCanvasTap: () => tapCount++,
        ),
        isFalse,
      );
      expect(tapCount, 1);
    });

    testWidgets('目录树默认收起「节」直接看「章」，且对含子节的父章提取知识点能自动汇聚子节正文不报错', (
      tester,
    ) async {
      final env = await _createTestEnv(tester, pageOffset: 0);

      await tester.runAsync(() async {
        env.controller.indexer.indexExtractedPages(
          bookId: 'bk_nested_toc',
          categoryId: 'cat_default',
          title: '外科学精读教材',
          discipline: '外科学',
          pdfPath: '',
          manualPageOffset: 0,
          outline: const [
            RawOutlineItem(
              title: '第一章 绪论',
              pageNumber: 1,
              children: [
                RawOutlineItem(title: '第一节 外科学发展简史', pageNumber: 1),
                RawOutlineItem(title: '第二节 怎样学习外科学', pageNumber: 4),
              ],
            ),
            RawOutlineItem(
              title: '第二章 无菌术',
              pageNumber: 8,
              children: [
                RawOutlineItem(title: '第一节 手术器械灭菌法', pageNumber: 8),
                RawOutlineItem(title: '第二节 手术人员无菌准备', pageNumber: 12),
              ],
            ),
          ],
          pages: [
            for (var i = 1; i <= 15; i++)
              ExtractedPageData(
                physicalPage: i,
                fullText: '外科学第 $i 页临床核心内容。',
                paragraphs: [
                  (
                    text: '外科学第 $i 页临床核心内容。',
                    bboxes: const [
                      NormalizedBBox(left: 0.1, top: 0.1, right: 0.9, bottom: 0.2),
                    ],
                  ),
                ],
              ),
          ],
        );
        env.controller.notifyDataChanged();
      });

      final nestedNodes = env.controller.db.listTocNodes(
        'bk_nested_toc',
        substantiveOnly: true,
      );
      final ch1 = nestedNodes.firstWhere((n) => n.title.contains('第一章'));
      final sec11 = nestedNodes.firstWhere((n) => n.title.contains('第一节 外科学发展简史'));

      // 验证父章（所有段落挂在子节 chapter_id 下）仍能查出完整段落并提取知识点
      final ch1Paras = env.controller.db.listParagraphsForTocNode(
        'bk_nested_toc',
        ch1,
      );
      expect(ch1Paras, isNotEmpty);

      await tester.binding.setSurfaceSize(const Size(390, 844));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.pumpWidget(PureReadApp(controller: env.controller));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('category-card-cat_default')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('book-card-bk_nested_toc')));
      await tester.pumpAndSettle();

      // 1. 默认状态：直接看「章」，「节」全部收起隐藏
      expect(find.text('第一章 绪论'), findsOneWidget);
      expect(find.text('第二章 无菌术'), findsOneWidget);
      expect(find.text('第一节 外科学发展简史'), findsNothing);
      expect(find.text('2 节'), findsNWidgets(2));

      // 2. 直接对「第一章」点击「提知识点」成功提取（不会报暂无正文段落）
      await tester.tap(find.byKey(ValueKey('btn-distill-kp-${ch1.id}')));
      for (var i = 0; i < 40 && find.byKey(ValueKey('btn-view-kp-${ch1.id}')).evaluate().isEmpty; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 15)));
        await tester.pump();
      }
      await tester.pumpAndSettle();
      expect(find.byKey(ValueKey('btn-view-kp-${ch1.id}')), findsOneWidget);

      // 3. 展开第一章查看子节并点击进入阅读
      await tester.tap(find.byKey(ValueKey('toc-toggle-${ch1.id}')));
      await tester.pumpAndSettle();
      expect(find.text('第一节 外科学发展简史'), findsOneWidget);
      await tester.tap(find.byKey(ValueKey('toc-node-${sec11.id}')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('library-level4-study-compact')), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('btn-library-back')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('btn-toc-toggle-all')));
      await tester.pumpAndSettle();
      expect(find.text('第一节 手术器械灭菌法'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('btn-toc-toggle-all')));
      await tester.pumpAndSettle();
      expect(find.text('第一节 外科学发展简史'), findsNothing);
      expect(find.text('第一节 手术器械灭菌法'), findsNothing);

      final err = tester.takeException();
      expect(err, isNull, reason: err is FlutterError ? err.toStringDeep() : '$err');
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('「篇 -> 章 -> 节」与「篇 -> 章（无子节）」目录下默认态与一键展开/收起无死锁', (
      tester,
    ) async {
      final env = await _createTestEnv(tester, pageOffset: 0);

      await tester.runAsync(() async {
        env.controller.indexer.indexExtractedPages(
          bookId: 'bk_part_ch_sec',
          categoryId: 'cat_default',
          title: '三层教材测试',
          discipline: '内科学',
          pdfPath: '',
          manualPageOffset: 0,
          outline: const [
            RawOutlineItem(
              title: '第一篇 呼吸系统',
              pageNumber: 1,
              children: [
                RawOutlineItem(
                  title: '第一章 总论',
                  pageNumber: 1,
                  children: [
                    RawOutlineItem(title: '第一节 解剖基础', pageNumber: 1),
                    RawOutlineItem(title: '第二节 症状评估', pageNumber: 3),
                  ],
                ),
              ],
            ),
          ],
          pages: [
            for (var i = 1; i <= 6; i++)
              ExtractedPageData(
                physicalPage: i,
                fullText: '呼吸系统第 $i 页内容。',
                paragraphs: [
                  (
                    text: '呼吸系统第 $i 页内容。',
                    bboxes: const [
                      NormalizedBBox(left: 0.1, top: 0.1, right: 0.9, bottom: 0.2),
                    ],
                  ),
                ],
              ),
          ],
        );

        env.controller.indexer.indexExtractedPages(
          bookId: 'bk_part_ch_only',
          categoryId: 'cat_default',
          title: '仅篇章教材测试',
          discipline: '内科学',
          pdfPath: '',
          manualPageOffset: 0,
          outline: const [
            RawOutlineItem(
              title: '第一篇 总论',
              pageNumber: 1,
              children: [
                RawOutlineItem(title: '第一章 绪论', pageNumber: 1),
                RawOutlineItem(title: '第二章 诊断原则', pageNumber: 3),
              ],
            ),
          ],
          pages: [
            for (var i = 1; i <= 5; i++)
              ExtractedPageData(
                physicalPage: i,
                fullText: '仅篇章第 $i 页内容。',
                paragraphs: [
                  (
                    text: '仅篇章第 $i 页内容。',
                    bboxes: const [
                      NormalizedBBox(left: 0.1, top: 0.1, right: 0.9, bottom: 0.2),
                    ],
                  ),
                ],
              ),
          ],
        );
        env.controller.notifyDataChanged();
      });

      await tester.binding.setSurfaceSize(const Size(390, 844));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.pumpWidget(PureReadApp(controller: env.controller));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('category-card-cat_default')));
      await tester.pumpAndSettle();

      // A) 「篇 -> 章 -> 节」
      await tester.tap(find.byKey(const ValueKey('book-card-bk_part_ch_sec')));
      await tester.pumpAndSettle();
      expect(find.text('第一篇 呼吸系统'), findsOneWidget);
      expect(find.text('第一章 总论'), findsOneWidget);
      expect(find.text('第一节 解剖基础'), findsNothing);
      expect(find.text('展开全部'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('btn-toc-toggle-all')));
      await tester.pumpAndSettle();
      expect(find.text('第一节 解剖基础'), findsOneWidget);
      expect(find.text('收起节'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('btn-toc-toggle-all')));
      await tester.pumpAndSettle();
      expect(find.text('第一章 总论'), findsOneWidget);
      expect(find.text('第一节 解剖基础'), findsNothing);

      // B) 「篇 -> 章（无子节）」
      await tester.tap(find.byKey(const ValueKey('btn-library-back')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('book-card-bk_part_ch_only')));
      await tester.pumpAndSettle();

      expect(find.text('第一篇 总论'), findsOneWidget);
      expect(find.text('第一章 绪论'), findsOneWidget);
      expect(find.text('收起全部'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('btn-toc-toggle-all')));
      await tester.pumpAndSettle();
      expect(find.text('第一章 绪论'), findsNothing);
      expect(find.text('展开全部'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('btn-toc-toggle-all')));
      await tester.pumpAndSettle();
      expect(find.text('第一章 绪论'), findsOneWidget);

      final err = tester.takeException();
      expect(err, isNull, reason: err is FlutterError ? err.toStringDeep() : '$err');
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('文库新建分类、重命名、移动书本到新分类与删除分类（书本安全迁移不丢失）', (
      tester,
    ) async {
      final env = await _createTestEnv(tester, pageOffset: 9);

      await tester.binding.setSurfaceSize(const Size(390, 844));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.pumpWidget(PureReadApp(controller: env.controller));
      await tester.pumpAndSettle();

      // 1) 启动主页直接看到专业库分类首页（而非直接展示书）
      expect(find.byKey(const ValueKey('library-level1-categories')), findsOneWidget);
      expect(find.byKey(const ValueKey('library-level2-books')), findsNothing);

      // 2) 点击顶栏显眼「新建分类」按钮创建新分类，立刻可见且有提示
      await tester.tap(find.byKey(const ValueKey('btn-new-category')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('category-editor-dialog')), findsOneWidget);
      await tester.enterText(find.byKey(const ValueKey('input-category-name')), '护理核心');
      await tester.enterText(find.byKey(const ValueKey('input-category-discipline')), '临床护理');
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('btn-confirm-category')));
      await tester.pumpAndSettle();

      expect(find.text('护理核心'), findsOneWidget);
      expect(find.textContaining('已创建分类「护理核心」'), findsOneWidget);

      final createdCat = env.controller.db
          .listCategories()
          .firstWhere((c) => c.name == '护理核心');

      // 3) 进入默认分类，通过书籍菜单将《内科护理学 第七版》移动到「护理核心」
      await tester.tap(find.byKey(const ValueKey('category-card-cat_default')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('book-card-bk_nursing_7')), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('btn-book-more-bk_nursing_7')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('移动分类'));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('category-picker-sheet')), findsOneWidget);
      await tester.tap(find.byKey(ValueKey('pick-category-${createdCat.id}')));
      await tester.pumpAndSettle();

      // 原分类已清空，返回分类页再进入「护理核心」即可看到该书
      expect(find.byKey(const ValueKey('book-card-bk_nursing_7')), findsNothing);
      await tester.tap(find.byKey(const ValueKey('btn-library-back')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(ValueKey('category-card-${createdCat.id}')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('book-card-bk_nursing_7')), findsOneWidget);

      // 4) 返回分类页删除「护理核心」，书本安全迁回默认分类不丢失
      await tester.tap(find.byKey(const ValueKey('btn-library-back')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(ValueKey('btn-category-more-${createdCat.id}')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('删除分类'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('删除'));
      await tester.pumpAndSettle();

      expect(find.text('护理核心'), findsNothing);
      expect(env.controller.db.getBook('bk_nursing_7')?.categoryId, 'cat_default');

      final err = tester.takeException();
      expect(err, isNull, reason: err is FlutterError ? err.toStringDeep() : '$err');
      await tester.pumpWidget(const SizedBox.shrink());
    });

    test('书本提炼健壮性回归：本地4K上下文防溢出 + 字符串页码容错 + 云端无[DONE]/400降级兼容', () async {
      final tmp = await Directory.systemTemp.createTemp('pureread_distill_fix_');
      addTearDown(() => tmp.delete(recursive: true));

      final db = await PureReadDb.open(':memory:');
      addTearDown(db.close);

      // A) 本地模型场景：构造超长章节（> 14,000 字符），验证不会超过 4096 上下文，且字符串 page 不再 TypeError
      final modelDir = Directory('${tmp.path}/models')..createSync();
      File('${modelDir.path}/${LlmModelRegistry.qwen306bLocal.fileName}')
          .writeAsBytesSync([1, 2, 3]);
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
            defaultContextSize: 4096,
          ),
        ],
      );
      await localMgr.refresh();

      final observedTokenCounts = <int>[];
      final localRuntime = LocalLlmRuntimeManager(
        modelManager: localMgr,
        idleTimeout: Duration.zero,
        engineLoader: (_, _, opts) async => _ContextGuardedLocalHandle(
          maxCtx: opts.contextSize,
          onPromptTokens: observedTokenCounts.add,
          // 刻意返回字符串页码 "物理P.12" 与 "11" 验证不会抛 TypeError
          output: jsonEncode({
            'knowledge_points': [
              {
                'title': 'Ⅱ型呼吸衰竭氧疗原则',
                'summary': '持续低流量低浓度吸氧（1-2 L/min），严禁高浓度吸氧。',
                'page': '物理P.12',
                'source_text': '低浓度持续吸氧（1-2 L/min）',
                'tags': ['剂量', '禁忌'],
              },
              {
                'title': '血气诊断阈值',
                'summary': 'PaO2 < 60 mmHg 且 PaCO2 > 50 mmHg。',
                'page': '11',
                'source_text': 'PaO2<60mmHg 同时伴有 PaCO2>50mmHg',
                'tags': ['阈值'],
              },
            ],
          }),
        ),
      );
      addTearDown(localRuntime.dispose);

      final indexer = BookIndexer(
        db: db,
        booksStorageDir: tmp,
        router: LlmProviderRouter(
          modelManager: localMgr,
          runtimeManager: localRuntime,
        ),
      );

      final longParagraph =
          '慢性阻塞性肺疾病急性加重期合并Ⅱ型呼吸衰竭时，动脉血气分析表现为 PaO2<60mmHg 且 PaCO2>50mmHg，应给予低浓度持续吸氧 1-2 L/min，严禁高浓度吸氧以免抑制呼吸中枢。' *
          12;
      final pages = <ExtractedPageData>[
        for (var i = 1; i <= 15; i++)
          ExtractedPageData(
            physicalPage: i,
            fullText: '第 $i 页正文：$longParagraph',
            paragraphs: [
              (text: '第 $i 页正文：$longParagraph', bboxes: const []),
            ],
          ),
      ];
      final book = indexer.indexExtractedPages(
        bookId: 'bk_long_ch',
        categoryId: 'cat_default',
        title: '呼吸内科学精讲',
        discipline: '呼吸内科',
        pdfPath: '',
        manualPageOffset: 0,
        outline: const [
          RawOutlineItem(title: '第一章 呼吸衰竭', pageNumber: 1),
          RawOutlineItem(title: '第二章 支气管哮喘', pageNumber: 9),
        ],
        pages: pages,
      );

      final chapters = db.listTocNodes(book.id, substantiveOnly: true);
      final batchRes = await indexer.distillChaptersBatch(
        book: book,
        chapters: chapters,
        providerModelId: qwen306bLocalModelId,
        cloudBaseUrl: '',
        cloudApiKey: '',
        cloudModelName: '',
      );
      expect(batchRes.succeeded, 2);
      expect(batchRes.failed, 0);
      // 本地 Qwen（4096 上下文）已升级为按 ~2,200 字最多 3 个连续块自动分块精读：
      // 2 个超长章 × 3 块 = 6 次调用，且每次均严格控制在 3500 tokens 内避免撑爆 4K 上下文
      expect(observedTokenCounts, hasLength(6));
      for (final tok in observedTokenCounts) {
        expect(tok, lessThanOrEqualTo(3500));
      }
      final ch1Refreshed = db.getTocNode(chapters.first.id)!;
      expect(ch1Refreshed.keyPoints, hasLength(2));
      expect(ch1Refreshed.keyPoints.first.page, inInclusiveRange(1, 8));

      // B) 云端 HTTP 兼容回归：1) 首次带 thinking 返回 400 自动去参数重试；2) SSE 结束未发 [DONE] 仍正常通过
      final prevOverrides = HttpOverrides.current;
      HttpOverrides.global = null;
      addTearDown(() => HttpOverrides.global = prevOverrides);

      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);
      var requestCount = 0;
      var rejected400Count = 0;
      var accepted200Count = 0;
      server.listen((req) async {
        requestCount++;
        final bodyStr = await utf8.decoder.bind(req).join();
        final bodyMap = jsonDecode(bodyStr) as Map<String, dynamic>;
        if (bodyMap.containsKey('thinking') ||
            bodyMap.containsKey('stream_options')) {
          rejected400Count++;
          req.response.statusCode = 400;
          req.response.write(
            jsonEncode({
              'error': {'message': 'Unsupported parameter: thinking'},
            }),
          );
          await req.response.close();
          return;
        }
        accepted200Count++;
        req.response.statusCode = 200;
        req.response.headers.contentType = ContentType(
          'text',
          'event-stream',
          charset: 'utf-8',
        );
        final payload = jsonEncode({
          'knowledge_points': [
            {
              'title': '哮喘急性发作首选吸入短效β2受体激动剂',
              'summary': '沙丁胺醇雾化吸入起效迅速。',
              'page': 'P.10',
              'source_text': '首选吸入短效β2受体激动剂',
            },
          ],
        });
        // 故意不发送 data: [DONE] 且末尾不补换行，验证 SSE 解析仍稳健完成
        req.response.add(
          utf8.encode(
            'data: ${jsonEncode({'choices': [{'delta': {'content': payload}, 'finish_reason': 'stop'}]})}',
          ),
        );
        await req.response.close();
      });

      final cloudIndexer = BookIndexer(
        db: db,
        booksStorageDir: tmp,
        router: LlmProviderRouter(),
      );
      final cloudPts = await cloudIndexer.distillChapterKeyPoints(
        book: book,
        chapter: chapters.last,
        providerModelId: deepseekCloudModelId,
        cloudBaseUrl: 'http://127.0.0.1:${server.port}/v1',
        cloudApiKey: 'sk-test-1234',
        cloudModelName: 'deepseek-chat',
      );
      // 7 页（~7,700 字）现按云端逐页小块策略自动切分为多块并触发漏页自检，
      // 验证 400 参数自动降级重试与无 [DONE] SSE 兼容在多块请求下均稳定通过
      expect(requestCount, greaterThanOrEqualTo(2));
      expect(rejected400Count, greaterThanOrEqualTo(1));
      expect(accepted200Count, greaterThanOrEqualTo(1));
      expect(cloudPts, hasLength(1));
      expect(cloudPts.first.page, 10);
    });

    test('JSON 中文引号保护、截断对象无损挽救、小节跨页提炼与云端超长章深度分块/503 自动重试', () async {
      // 1) 中文引号 `“...”` + 尾逗号：repairJsonText 不得破坏字符串内的中文引号
      const zhQuoteBrokenJson = '''
以下是整理结果：
{
  "knowledge_points": [
    {
      "title": "糖尿病“三多一少”表现",
      "summary": "典型症状为“多饮、多食、多尿、体重减轻”，空腹血糖 ≥ 7.0 mmol/L。",
      "page": 12,
      "source_text": "典型表现为“三多一少”",
      "tags": ["诊断标准", "临床表现"],
    },
  ]
}
''';
      final parsedZh = LenientLlmJsonParser.parseOrDegradeKnowledgeExtraction(
        zhQuoteBrokenJson,
        defaultPage: 12,
      );
      expect(parsedZh, isNotNull);
      final zhPts = parsedZh!['knowledge_points'] as List;
      expect(zhPts, hasLength(1));
      expect((zhPts.first as Map)['title'], contains('“三多一少”'));
      expect((zhPts.first as Map)['summary'], contains('“多饮、多食、多尿、体重减轻”'));

      // 2) 中途被 max_tokens 截断的 JSON 数组：无损挽救前面所有完整知识点对象
      const truncatedJson = '''
{"knowledge_points":[
  {"title":"知识点一","summary":"保留精确剂量 500mg q8h 与肾功能调整原则。","page":3,"source_text":"每次500mg","tags":["剂量"]},
  {"title":"知识点二","summary":"严重肝功能不全患者禁用。","page":4,"source_text":"严重肝衰禁用","tags":["禁忌"]},
  {"title":"知识点三","summary":"这一条在中途被突然截断了''';
      final parsedTrunc = LenientLlmJsonParser.parseOrDegradeKnowledgeExtraction(
        truncatedJson,
        defaultPage: 3,
      );
      expect(parsedTrunc, isNotNull);
      final truncPts = parsedTrunc!['knowledge_points'] as List;
      expect(truncPts.length, greaterThanOrEqualTo(2));
      expect((truncPts[0] as Map)['title'], '知识点一');
      expect((truncPts[1] as Map)['title'], '知识点二');

      // 3) 小节跨页衔接 + 云端 503 波动自动退避重试 + 超长章自动分块深度提炼
      final tmp = await Directory.systemTemp.createTemp('pureread_section_deep_');
      addTearDown(() => tmp.delete(recursive: true));
      final db = await PureReadDb.open(':memory:');
      addTearDown(db.close);

      final prevOverrides = HttpOverrides.current;
      HttpOverrides.global = null;
      addTearDown(() => HttpOverrides.global = prevOverrides);

      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);
      var callIdx = 0;
      var sawThinkingParam = false;
      var sawJsonFormat = false;
      server.listen((req) async {
        callIdx++;
        final bodyStr = await utf8.decoder.bind(req).join();
        final bodyMap = jsonDecode(bodyStr) as Map<String, dynamic>;
        if (bodyMap.containsKey('thinking')) sawThinkingParam = true;
        if (bodyMap['response_format'] is Map) sawJsonFormat = true;

        // 首次模拟手机高峰期 503 服务繁忙，验证自动退避重试成功
        if (callIdx == 1) {
          req.response.statusCode = 503;
          req.response.write('{"error":{"message":"Service temporarily overloaded"}}');
          await req.response.close();
          return;
        }
        req.response.statusCode = 200;
        req.response.headers.contentType = ContentType(
          'text',
          'event-stream',
          charset: 'utf-8',
        );
        final payload = jsonEncode({
          'knowledge_points': [
            {
              'title': '深度考点-$callIdx',
              'summary': '针对原书核心机制与“金标准”阈值的完整归纳，保留全部精确剂量与禁忌条件。',
              'page': 2,
              'source_text': '原书逐字依据片段',
              'tags': ['核心机制', '诊断标准'],
            },
          ],
        });
        req.response.add(
          utf8.encode(
            'data: ${jsonEncode({'choices': [{'delta': {'content': payload}, 'finish_reason': 'stop'}]})}\n\n'
            'data: [DONE]\n\n',
          ),
        );
        await req.response.close();
      });

      final indexer = BookIndexer(
        db: db,
        booksStorageDir: tmp,
        router: LlmProviderRouter(),
      );

      // 构造同页起止且跨边界页的紧凑小节 + 一个超长整章 (> 24,000 字)
      final denseBody =
          '急性心肌梗死心电图典型表现为 ST 段弓背向上抬高、病理性 Q 波与 T 波倒置，发病 12 小时内首选急诊 PCI 再灌注治疗。' *
          60;
      final pages = <ExtractedPageData>[
        // 第 1 页为空白章扉页，小节 1 标记从第 1 页起，正文实质落在第 2 页上半页
        const ExtractedPageData(physicalPage: 1, fullText: '', paragraphs: []),
        ExtractedPageData(
          physicalPage: 2,
          fullText: '第一节 病因与机制\n冠状动脉粥样硬化斑块破裂继发血栓形成是核心机制。\n第二节 临床表现\n典型症状为剧烈胸骨后压榨性疼痛。',
          paragraphs: const [
            (
              text: '第一节 病因与机制\n冠状动脉粥样硬化斑块破裂继发血栓形成是核心机制。',
              bboxes: [],
            ),
            (
              text: '第二节 临床表现\n典型症状为剧烈胸骨后压榨性疼痛，持续超过30分钟含服硝酸甘油不缓解。',
              bboxes: [],
            ),
          ],
        ),
        for (var p = 3; p <= 14; p++)
          ExtractedPageData(
            physicalPage: p,
            fullText: '第二章 深度精讲第 $p 页\n$denseBody',
            paragraphs: [
              (text: '第二章 深度精讲第 $p 页\n$denseBody', bboxes: const []),
            ],
          ),
      ];

      final book = indexer.indexExtractedPages(
        bookId: 'bk_sec_deep',
        categoryId: 'cat_default',
        title: '心血管内科学',
        discipline: '临床医学',
        pdfPath: '',
        manualPageOffset: 0,
        outline: const [
          RawOutlineItem(
            title: '第一章 冠心病',
            pageNumber: 1,
            children: [
              RawOutlineItem(title: '第一节 病因与机制', pageNumber: 1),
              RawOutlineItem(title: '第二节 临床表现', pageNumber: 2),
            ],
          ),
          RawOutlineItem(title: '第二章 深度精讲', pageNumber: 3),
        ],
        pages: pages,
      );

      final nodes = db.listTocNodes(book.id, substantiveOnly: true);
      final sec1 = nodes.firstWhere((n) => n.title.contains('第一节'));
      final ch2 = nodes.firstWhere((n) => n.title.contains('第二章'));

      // 单独提炼处于扉页/跨页边界的小节 1，验证 503 自动重试后成功且不发送非标准 thinking 参数
      final sec1Pts = await indexer.distillChapterKeyPoints(
        book: book,
        chapter: sec1,
        providerModelId: deepseekCloudModelId,
        cloudBaseUrl: 'http://127.0.0.1:${server.port}/v1',
        cloudApiKey: 'sk-test-sec',
        cloudModelName: 'deepseek-chat',
      );
      expect(sec1Pts, isNotEmpty);
      expect(sawThinkingParam, isFalse);
      expect(sawJsonFormat, isTrue);
      expect(callIdx, 2); // 1st 503 + 2nd 200 OK

      // 提炼超长第二章 (> 24,000 字)，验证自动分段深度提炼（>= 2 次云端请求）并融合去重
      final beforeLongCalls = callIdx;
      final ch2Pts = await indexer.distillChapterKeyPoints(
        book: book,
        chapter: ch2,
        providerModelId: deepseekCloudModelId,
        cloudBaseUrl: 'http://127.0.0.1:${server.port}/v1',
        cloudApiKey: 'sk-test-sec',
        cloudModelName: 'deepseek-chat',
      );
      expect(callIdx - beforeLongCalls, greaterThanOrEqualTo(2));
      expect(ch2Pts.length, greaterThanOrEqualTo(2));
    });
  });
}

class _ContextGuardedLocalHandle implements LocalLlmEngineHandle {
  _ContextGuardedLocalHandle({
    required this.maxCtx,
    required this.onPromptTokens,
    required this.output,
  });

  final int maxCtx;
  final void Function(int tokens) onPromptTokens;
  final String output;

  @override
  Future<int?> countTokens(String prompt) async {
    // 模拟 BPE 分词：近似 0.85 tokens / 字符
    return (prompt.length * 0.85).ceil();
  }

  @override
  Stream<String> generateStream(
    String prompt, {
    required LocalLlmInferenceOptions options,
  }) async* {
    final est = (prompt.length * 0.85).ceil();
    onPromptTokens(est);
    if (est > maxCtx) {
      throw Exception('Tokenization failed or prompt too long');
    }
    yield output;
  }

  @override
  void cancelGeneration() {}

  @override
  Future<void> dispose() async {}
}
