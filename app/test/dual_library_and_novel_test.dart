import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:charset/charset.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:pureread/ai/deepseek_client.dart';
import 'package:pureread/ai/local_llm/llm_provider_router.dart';
import 'package:pureread/ai/sse.dart';
import 'package:pureread/data/models.dart';
import 'package:pureread/main.dart';
import 'package:pureread/novel/novel_format_parser.dart';
import 'package:pureread/novel/novel_paginator.dart';
import 'package:pureread/novel/novel_toc_recognizer.dart';
import 'package:pureread/novel/text_encoding_decoder.dart';
import 'package:pureread/secrets/secret_store.dart';
import 'package:pureread/state/pureread_controller.dart';
import 'package:pureread/sync/cloud/cloud_drive_models.dart';
import 'package:pureread/sync/cloud/cloud_drive_provider.dart';
import 'package:pureread/ui/entertainment_library_view.dart';
import 'package:pureread/ui/liquid_glass.dart';
import 'package:pureread/ui/motion_primitives.dart';
import 'package:pureread/ui/novel_reader_page.dart';

class _MemSecretStore extends SecretStore {
  _MemSecretStore(this.apiKey);
  String? apiKey;

  @override
  Future<String?> read() async => apiKey;

  @override
  Future<void> write(String? value) async => apiKey = value;
}

class _CapturingAiClient extends DeepSeekClient {
  String lastUserPrompt = '';
  String lastSystemPrompt = '';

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
    lastSystemPrompt = systemPrompt ?? '';
    lastUserPrompt = messages.map((m) => m.content).join('\n');
    onDelta(const ChatDelta(content: '前情提要：主角刚在青石镇拿到玉佩，尚未揭晓后续秘密。'));
    onDelta(const ChatDelta(done: true, finishReason: 'stop'));
  }
}

/// 构造合法的最小 EPUB 压缩包（含 container.xml、content.opf、toc.ncx、封面图与同文件锚点多章）。
Uint8List _buildSampleEpubBytes() {
  final archive = Archive();
  void addStr(String name, String content) {
    final bytes = utf8.encode(content);
    archive.addFile(ArchiveFile(name, bytes.length, bytes));
  }

  final tinyPng = base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+X2dIAAAAASUVORK5CYII=',
  );
  archive.addFile(ArchiveFile('OEBPS/cover.png', tinyPng.length, tinyPng));

  addStr('META-INF/container.xml', '''<?xml version="1.0" encoding="UTF-8"?>
<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
  <rootfiles>
    <rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/>
  </rootfiles>
</container>''');

  addStr('OEBPS/content.opf', '''<?xml version="1.0" encoding="UTF-8"?>
<package xmlns="http://www.idpf.org/2007/opf" version="2.0">
  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
    <dc:title>星海远征记</dc:title>
    <dc:creator>林青羽</dc:creator>
    <meta name="cover" content="cover-img"/>
  </metadata>
  <manifest>
    <item id="ncx" href="toc.ncx" media-type="application/x-dtbncx+xml"/>
    <item id="cover-img" href="cover.png" media-type="image/png"/>
    <item id="part1" href="part1.xhtml" media-type="application/xhtml+xml"/>
    <item id="part2" href="part2.xhtml" media-type="application/xhtml+xml"/>
  </manifest>
  <spine toc="ncx">
    <itemref idref="part1"/>
    <itemref idref="part2"/>
  </spine>
</package>''');

  addStr('OEBPS/toc.ncx', '''<?xml version="1.0" encoding="UTF-8"?>
<ncx xmlns="http://www.daisy.org/z3986/2005/ncx/" version="2005-1">
  <navMap>
    <navPoint id="vol1" playOrder="1">
      <navLabel><text>第一卷 启航</text></navLabel>
      <content src="part1.xhtml#c1"/>
      <navPoint id="ch1" playOrder="2">
        <navLabel><text>第一章 银港夜雾</text></navLabel>
        <content src="part1.xhtml#c1"/>
      </navPoint>
      <navPoint id="ch2" playOrder="3">
        <navLabel><text>第二章 跃迁信号</text></navLabel>
        <content src="part1.xhtml#c2"/>
      </navPoint>
    </navPoint>
    <navPoint id="ch3" playOrder="4">
      <navLabel><text>第三章 寂静星环</text></navLabel>
      <content src="part2.xhtml"/>
    </navPoint>
  </navMap>
</ncx>''');

  addStr(
    'OEBPS/part1.xhtml',
    '''<html xmlns="http://www.w3.org/1999/xhtml"><body>
<h2 id="c1">第一章 银港夜雾</h2>
<p>深秋的银港笼罩在淡蓝色薄雾中，探险船缓缓滑离泊位。</p>
<h2 id="c2">第二章 跃迁信号</h2>
<p>导航台突然响起低频脉冲，来自猎户座悬臂边缘的古老坐标被点亮。</p>
</body></html>''',
  );

  addStr(
    'OEBPS/part2.xhtml',
    '''<html xmlns="http://www.w3.org/1999/xhtml"><body>
<h2>第三章 寂静星环</h2>
<p>星环内部没有任何电磁噪声，只有冰晶折射着微弱星光。</p>
</body></html>''',
  );

  return Uint8List.fromList(ZipEncoder().encode(archive));
}

/// 构造合法的无 DRM PalmDOC/MOBI 二进制样本（UTF-8 + EXTH 书名/作者 + 无压缩正文）。
Uint8List _buildSampleMobiBytes() {
  final htmlPayload = utf8.encode(
    '<html><body>'
    '<h2>第一章 寒山古寺</h2>'
    '<p>大雪封山之夜，旅人推开了吱呀作响的木门，佛龛前的长明灯微微摇曳。</p>'
    '<h2>第二章 残卷秘闻</h2>'
    '<p>老僧从木匣中取出一卷泛黄手抄，讲述三十年前失落的秘录。</p>'
    '<h2>第三章 雪霁启程</h2>'
    '<p>次日黎明，群峰泛起鱼肚白，旅人背起行囊踏上南下古道。</p>'
    '</body></html>',
  );

  // EXTH header (author=100, title=503)
  final authorBytes = utf8.encode('沈墨言');
  final titleBytes = utf8.encode('雪山听禅录');
  final exthBody = BytesBuilder()
    ..add(utf8.encode('EXTH'))
    ..add(_u32(12 + (8 + authorBytes.length) + (8 + titleBytes.length)))
    ..add(_u32(2))
    ..add(_u32(100))
    ..add(_u32(8 + authorBytes.length))
    ..add(authorBytes)
    ..add(_u32(503))
    ..add(_u32(8 + titleBytes.length))
    ..add(titleBytes);
  final exthBytes = exthBody.toBytes();

  // Record 0: 16 bytes PalmDOC + 232 bytes MOBI header + EXTH
  const mobiHeaderLen = 232;
  final rec0 = Uint8List(16 + mobiHeaderLen + exthBytes.length);
  final r0 = ByteData.sublistView(rec0);
  r0.setUint16(0, 1, Endian.big); // compression = 1 (none)
  r0.setUint32(4, htmlPayload.length, Endian.big); // textLength
  r0.setUint16(8, 1, Endian.big); // textRecordCount = 1
  r0.setUint16(10, 4096, Endian.big); // recordSize
  r0.setUint16(12, 0, Endian.big); // encryption = 0 (none)

  rec0.setRange(16, 20, utf8.encode('MOBI'));
  r0.setUint32(20, mobiHeaderLen, Endian.big);
  r0.setUint32(28, 65001, Endian.big); // UTF-8
  r0.setUint32(36, 6, Endian.big); // MOBI v6
  r0.setUint32(128, 0x40, Endian.big); // EXTH flag
  rec0.setRange(16 + mobiHeaderLen, rec0.length, exthBytes);

  // PDB header (78 bytes) + 2 record entries (16 bytes) + 2 bytes gap
  const rec0Offset = 78 + 2 * 8 + 2;
  final rec1Offset = rec0Offset + rec0.length;
  final pdb = Uint8List(rec1Offset + htmlPayload.length);
  final pbd = ByteData.sublistView(pdb);
  pdb.setRange(0, 8, utf8.encode('TESTMOBI'));
  pbd.setUint16(76, 2, Endian.big); // 2 records
  pbd.setUint32(78, rec0Offset, Endian.big);
  pbd.setUint32(86, rec1Offset, Endian.big);
  pdb.setRange(rec0Offset, rec0Offset + rec0.length, rec0);
  pdb.setRange(rec1Offset, pdb.length, htmlPayload);
  return pdb;
}

Uint8List _u32(int v) {
  final b = Uint8List(4);
  ByteData.sublistView(b).setUint32(0, v, Endian.big);
  return b;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('1) 整本小说编码解码、全常见格式解析与智能目录识别', () {
    test('GBK 编码整本 TXT 自动解码 + 剔除开头目录列表 + 卷章二级树 + 对话抗误杀', () {
      final fullNovel = '''
书名：青云问道
作者：清风居士

目录
第一章 少年出山
第二章 青石奇遇
第三章 剑鸣幽谷
第四章 宗门大比
第五章 秘境开启

楔子
百年前苍穹裂隙骤现，灵气潮汐席卷九州大地，无数宗门应运而生，也有无数古迹沉入沧海。

第一卷 初入江湖

第一章 少年出山
晨雾未散，少年背着竹篓走下青云山道。
他忽然想起师父临行前的叮嘱：“第一章的心法口诀千万不可外传。”
说完他加快了脚步，朝青石镇奔去。

第二章 青石奇遇
青石镇长街人声鼎沸，他在旧书摊角落翻出一枚温润古玉。
摊主叹道：“见第三章记载的古纹，怕是有来历。”

第二卷 问道九州

第三章 剑鸣幽谷
夜色沉沉，古玉发出清越剑鸣，照亮幽谷深处的石碑。

第四章 宗门大比
演武场上鼓声雷动，各峰弟子齐聚青石高台。

第五章 秘境开启
七星连珠之夜，秘境石门轰然洞开。

番外 师父的旧茶壶
青云峰顶，老道士独坐松下煮茶，望着山下灯火微微一笑。
''';

      // 模拟真实中文下载小说的 GBK 编码字节流
      final gbkBytes = Uint8List.fromList(gbk.encode(fullNovel));
      final decoded = TextEncodingDecoder.decodeBytes(gbkBytes);
      expect(decoded.encodingName, 'gbk');
      expect(decoded.text, contains('青云问道'));
      expect(decoded.text, contains('青石奇遇'));

      final parsed = NovelFormatParser.parseBytes(
        bytes: gbkBytes,
        bookId: 'nv_test_gbk',
        format: BookFormat.txt,
        fallbackTitle: '',
      );

      expect(parsed.title, '青云问道');
      expect(parsed.author, '清风居士');
      // 剔除开头 5 行目录清单，不应生成空章；保留 楔子 + 5 正文章 + 番外 = 7 章
      expect(parsed.chapters, hasLength(7));
      expect(parsed.chapters.map((c) => c.title).toList(), [
        '楔子',
        '第一章 少年出山',
        '第二章 青石奇遇',
        '第三章 剑鸣幽谷',
        '第四章 宗门大比',
        '第五章 秘境开启',
        '番外 师父的旧茶壶',
      ]);
      // 对话中出现“第一章的心法口诀”与“见第三章”绝不误切
      expect(parsed.chapters[1].content, contains('第一章的心法口诀'));
      expect(parsed.chapters[2].content, contains('见第三章记载'));
      // 卷章二级目录树完整保留
      final volumeNodes = parsed.tocNodes
          .where((n) => n.id.contains('_vol_'))
          .toList();
      expect(volumeNodes, hasLength(2));
      expect(volumeNodes[0].title, '第一卷 初入江湖');
      expect(volumeNodes[1].title, '第二卷 问道九州');
    });

    test('支持数字序号、英文、EPUB、MOBI、FB2、Markdown、HTML 全部常见格式与目录识别', () {
      // 1. 数字序号型小说
      final numericTxt = '''
001 雨夜来信
雨点敲打着窗棂，一封没有署名的火漆信静静躺在门廊地毯上，信封边缘还留着淡淡海盐气味，让人不由自主地屏住了呼吸。

002 钟楼密室
穿过潮湿的鹅卵石窄巷，老钟楼的铁门半掩着，齿轮缓缓转动发出低沉回响，仿佛在等待迟到多年的访客踏入其中。

003 失落怀表
桌案正中放着一块停在三点一刻的铜壳怀表，表盖内侧刻着一行极细的小字，揭示了二十年前沉船案的真正线索。
''';
      final numRes = NovelTocRecognizer.recognize(
        bookId: 'nv_num',
        fullText: numericTxt,
      );
      expect(numRes.chapters, hasLength(3));
      expect(numRes.chapters.first.title, '001 雨夜来信');

      // 2. 英文小说
      final enTxt = '''
Prologue
Long before the towers fell, the northern watch kept its lantern burning through every winter storm.

Chapter 1 The Iron Gate
At dawn the scouts reached the iron gate and found the ancient seal broken from within.

Chapter 2 Ash and Ember
Smoke curled above the ridge as they descended into the quiet valley below.

Epilogue
Years later, travelers still spoke softly of the night the watchfire returned.
''';
      final enRes = NovelTocRecognizer.recognize(
        bookId: 'nv_en',
        fullText: enTxt,
      );
      expect(enRes.chapters, hasLength(4));
      expect(enRes.chapters[1].title, 'Chapter 1 The Iron Gate');

      // 3. EPUB（含封面、卷章层级与同文件 #anchor 精准切分）
      final epubDoc = NovelFormatParser.parseBytes(
        bytes: _buildSampleEpubBytes(),
        bookId: 'nv_epub',
        format: BookFormat.epub,
        fallbackTitle: 'fallback',
      );
      expect(epubDoc.title, '星海远征记');
      expect(epubDoc.author, '林青羽');
      expect(epubDoc.coverBytes, isNotNull);
      expect(epubDoc.chapters, hasLength(3));
      expect(epubDoc.chapters[0].title, '第一章 银港夜雾');
      expect(epubDoc.chapters[0].volumeTitle, '第一卷 启航');
      expect(epubDoc.chapters[0].content, isNot(contains('猎户座悬臂')));
      expect(epubDoc.chapters[1].title, '第二章 跃迁信号');
      expect(epubDoc.chapters[1].content, contains('猎户座悬臂'));

      // 4. MOBI（纯 Dart 二进制解析 + EXTH 书名/作者 + 目录拆分）
      final mobiDoc = NovelFormatParser.parseBytes(
        bytes: _buildSampleMobiBytes(),
        bookId: 'nv_mobi',
        format: BookFormat.mobi,
        fallbackTitle: 'fallback_mobi',
      );
      expect(mobiDoc.title, '雪山听禅录');
      expect(mobiDoc.author, '沈墨言');
      expect(mobiDoc.chapters, hasLength(3));
      expect(mobiDoc.chapters[1].title, '第二章 残卷秘闻');

      // 5. FB2 XML 电子书
      final fb2Xml = '''<?xml version="1.0" encoding="UTF-8"?>
<FictionBook xmlns="http://www.gribuser.ru/xml/fictionbook/2.0">
  <description><title-info>
    <book-title>北境风雪</book-title>
    <author><first-name>安</first-name><last-name>澜</last-name></author>
  </title-info></description>
  <body>
    <section>
      <title><p>第一部 冰原</p></title>
      <section><title><p>第一章 白鹿</p></title><p>寒风掠过冰原，白鹿在雾中回望。</p></section>
      <section><title><p>第二章 篝火</p></title><p>猎人在松林边缘点起温暖篝火。</p></section>
    </section>
  </body>
</FictionBook>''';
      final fb2Doc = NovelFormatParser.parseBytes(
        bytes: Uint8List.fromList(utf8.encode(fb2Xml)),
        bookId: 'nv_fb2',
        format: BookFormat.fb2,
        fallbackTitle: 'fb2',
      );
      expect(fb2Doc.title, '北境风雪');
      expect(fb2Doc.chapters, hasLength(2));
      expect(fb2Doc.chapters.first.volumeTitle, '第一部 冰原');

      // 6. Markdown 与 HTML
      final mdDoc = NovelFormatParser.parseBytes(
        bytes: Uint8List.fromList(
          utf8.encode('# 第一卷\n## 第一章 起风\n风起青萍之末。\n## 第二章 落雨\n细雨打湿屋檐。'),
        ),
        bookId: 'nv_md',
        format: BookFormat.markdown,
        fallbackTitle: '风雅集',
      );
      expect(mdDoc.chapters, hasLength(2));

      final htmlDoc = NovelFormatParser.parseBytes(
        bytes: Uint8List.fromList(
          utf8.encode(
            '<html><head><title>网页长篇</title></head><body>'
            '<h2>第一章 开端</h2><p>第一段正文内容足够长以供识别。</p>'
            '<h2>第二章 转折</h2><p>第二段正文内容同样完整呈现。</p>'
            '<h2>第三章 收束</h2><p>第三段正文内容作为最终章节。</p>'
            '</body></html>',
          ),
        ),
        bookId: 'nv_html',
        format: BookFormat.html,
        fallbackTitle: '网页长篇',
      );
      expect(htmlDoc.chapters, hasLength(3));
    });
  });

  group('2) 双阅读库持久化记忆、右上角 AI 玻璃圆圈、阅读器目录与防剧透伴读', () {
    testWidgets('记住上次退出所在阅读库 + 娱乐库导入与目录跳转 + 防剧透伴读绝不泄露后续章节', (tester) async {
      final tmp = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('pureread_dual_lib_'),
      ))!;
      addTearDown(() => tester.runAsync(() => tmp.delete(recursive: true)));

      final aiClient = _CapturingAiClient();
      late PureReadController ctrl1;
      late File sampleTxt;

      await tester.runAsync(() async {
        ctrl1 = await PureReadController.bootstrap(
          rootDirOverride: tmp,
          secretsOverride: _MemSecretStore('sk-test'),
          routerOverride: LlmProviderRouter(cloudClientFactory: () => aiClient),
        );
        sampleTxt = File(p.join(tmp.path, '剑影长歌.txt'));
        await sampleTxt.writeAsString('''
第一章 青石微光
主角沈言在青石镇旧书铺里意外捡到半块青玉佩，掌柜欲言又止。

第二章 山雨欲来
黑衣剑客连夜潜入客栈，沈言借屋檐阴影侥幸逃脱。

第三章 幕后黑手真相
【严重剧透内容】其实旧书铺掌柜就是失踪二十年的魔教宗主，最终反叛偷袭主角。
''');
        await ctrl1.importNovelBook(
          sourceFile: sampleTxt,
          librarySpace: LibrarySpace.entertainment,
        );
      });

      // 1. 验证娱乐小说绝不污染专业库 FTS5 搜索与专业分类列表
      expect(ctrl1.db.searchParagraphs('魔教宗主').hits, isEmpty);
      expect(ctrl1.db.listBooks(space: LibrarySpace.professional), isEmpty);
      expect(
        ctrl1.db.listBooks(space: LibrarySpace.entertainment),
        hasLength(1),
      );

      await tester.binding.setSurfaceSize(const Size(390, 844));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.pumpWidget(PureReadApp(controller: ctrl1));
      await tester.pumpAndSettle();

      // 2. 启动默认落在专业库主页（顶栏有双库切换胶囊 + 右上角 AI 玻璃圆圈 + 设置圆圈）
      expect(
        find.byKey(const ValueKey('library-level1-categories')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('library-space-switcher')),
        findsOneWidget,
      );
      final aiBtn = find.byKey(const ValueKey('btn-open-ai'));
      final settingsBtn = find.byKey(const ValueKey('btn-open-settings'));
      expect(aiBtn, findsOneWidget);
      expect(settingsBtn, findsOneWidget);
      expect(tester.widget(aiBtn), isA<LiquidGlassCircleButton>());

      // 点击右上角 AI 助手玻璃圆圈 -> 进入 AI 问答页，点返回回到专业库主页
      await tester.tap(aiBtn);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('page-search')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('btn-ai-back')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('library-level1-categories')),
        findsOneWidget,
      );

      // 3. 切换到娱乐阅读库，验证单机持久化“退出在哪个库，下次点进去就在哪个库”
      await tester.tap(find.byKey(const ValueKey('space-tab-entertainment')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('entertainment-library-root')),
        findsOneWidget,
      );
      expect(ctrl1.activeLibrarySpace, LibrarySpace.entertainment);

      // 模拟完全退出后重新启动 App（重建全新 controller 实例）
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(() async {
        ctrl1.dispose();
      });

      late PureReadController ctrl2;
      await tester.runAsync(() async {
        ctrl2 = await PureReadController.bootstrap(
          rootDirOverride: tmp,
          secretsOverride: _MemSecretStore('sk-test'),
          routerOverride: LlmProviderRouter(cloudClientFactory: () => aiClient),
        );
      });
      addTearDown(
        () => tester.runAsync(() async {
          ctrl2.dispose();
        }),
      );

      expect(ctrl2.activeLibrarySpace, LibrarySpace.entertainment);

      await tester.pumpWidget(PureReadApp(controller: ctrl2));
      await tester.pumpAndSettle();
      // 重启后直接落在娱乐阅读库！
      expect(
        find.byKey(const ValueKey('entertainment-library-root')),
        findsOneWidget,
      );

      // 4. 点击小说封面秒进流式阅读器 -> 呼出浮层 -> 打开整本目录 -> 切换章节 -> 呼出防剧透伴读 AI
      final novel = ctrl2.db
          .listBooks(space: LibrarySpace.entertainment)
          .single;
      await tester.tap(find.byKey(ValueKey('novel-card-${novel.id}')));
      await tester.pumpAndSettle();
      expect(find.byKey(ValueKey('novel-reader-${novel.id}')), findsOneWidget);
      expect(find.textContaining('第一章 青石微光'), findsWidgets);

      // 轻触屏幕中央呼出透明玻璃浮层
      await tester.tapAt(const Offset(195, 422));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('novel-reader-topbar')), findsOneWidget);
      expect(
        find.byKey(const ValueKey('novel-reader-bottom-dock')),
        findsOneWidget,
      );

      // 打开目录并校验全部 3 章均可识别与跳转
      await tester.tap(find.byKey(const ValueKey('btn-novel-toc')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('novel-toc-drawer')), findsOneWidget);
      expect(find.byKey(const ValueKey('novel-toc-item-1')), findsOneWidget);
      expect(find.byKey(const ValueKey('novel-toc-item-2')), findsOneWidget);
      expect(find.byKey(const ValueKey('novel-toc-item-3')), findsOneWidget);

      // 跳转到第 2 章
      await tester.tap(find.byKey(const ValueKey('novel-toc-item-2')));
      await tester.pumpAndSettle();
      expect(find.textContaining('黑衣剑客'), findsWidgets);

      // 呼出防剧透 AI 伴读，验证第 3 章剧透内容绝不会传给模型
      await tester.tapAt(const Offset(195, 422));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('btn-novel-ai')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('novel-ai-companion-sheet')),
        findsOneWidget,
      );

      await tester.tap(find.text('前情提要'));
      await tester.pumpAndSettle();
      expect(aiClient.lastUserPrompt, contains('第一章 青石微光'));
      expect(aiClient.lastUserPrompt, contains('第二章 山雨欲来'));
      expect(aiClient.lastUserPrompt, isNot(contains('魔教宗主')));
      expect(aiClient.lastUserPrompt, isNot(contains('严重剧透内容')));
      expect(find.textContaining('主角刚在青石镇拿到玉佩'), findsOneWidget);

      final err = tester.takeException();
      expect(
        err,
        isNull,
        reason: err is FlutterError ? err.toStringDeep() : '$err',
      );
      await tester.pumpWidget(const SizedBox.shrink());
    });
  });

  group('3) 胶囊等宽对齐、继续阅读同行、自定义封面、防无限转圈刷新与物理仿真翻书', () {
    test('NovelPaginator 对 25,000 字超长单章极速行度量分页：零漏字、零死循环', () {
      final buf = StringBuffer();
      for (var i = 1; i <= 250; i++) {
        buf.writeln('第$i段：洪武年间的风霜与烟火交织在应天府长街，史官执笔详录每一桩朝堂风云与市井百态，字字斟酌未敢稍有疏漏。');
      }
      final longChapter = NovelChapter(
        bookId: 'nv_perf',
        chapterIndex: 1,
        tocNodeId: 'nv_perf_ch_1',
        title: '第一章 超长史诗章节',
        content: buf.toString(),
      );

      final sw = Stopwatch()..start();
      final slices = NovelPaginator.paginateChapter(
        chapter: longChapter,
        style: const TextStyle(fontSize: 18, height: 1.75, letterSpacing: 0.25),
        maxWidth: 346,
        maxHeight: 680,
      );
      sw.stop();

      expect(slices.length, greaterThan(15));
      expect(slices.first.text, contains('第一章 超长史诗章节'));
      expect(slices.first.text, contains('第1段'));
      expect(slices.last.text, contains('第250段'));
      // 校验每一页页码元数据连贯
      for (var i = 0; i < slices.length; i++) {
        expect(slices[i].pageIndexInChapter, i);
        expect(slices[i].totalPagesInChapter, slices.length);
      }
      // 确认不会发生长耗时卡死
      expect(sw.elapsedMilliseconds, lessThan(4000));
    });

    testWidgets('专业/娱乐胶囊等宽齐高 + 继续阅读与全部/书单同一行 + 导入/恢复自定义封面 + 刷新不卡死转圈', (
      tester,
    ) async {
      final tmp = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('pureread_ui_polish_'),
      ))!;
      addTearDown(() => tester.runAsync(() => tmp.delete(recursive: true)));

      late PureReadController ctrl;
      late File sampleTxt;
      late File sampleCoverPng;

      await tester.runAsync(() async {
        ctrl = await PureReadController.bootstrap(
          rootDirOverride: tmp,
          secretsOverride: _MemSecretStore('sk-test'),
          cloudDriveClientFactory: (creds, onUpdated) =>
              _FailingFastDriveClient(),
        );
        sampleTxt = File(p.join(tmp.path, '明朝那些事儿.txt'));
        await sampleTxt.writeAsString('''
第一章 童年
朱元璋生于濠州钟离之东乡，少时家贫如洗，却志气非凡。

第二章 起点
元末天下大乱，群雄并起，一代传奇就此拉开帷幕。
''');
        final imported = await ctrl.importNovelBook(
          sourceFile: sampleTxt,
          librarySpace: LibrarySpace.entertainment,
        );
        // 标记已读过，以触发「继续阅读」胶囊显示
        ctrl.recordReadingProgress(
          bookId: imported.book.id,
          physicalPage: 1,
          readProgress: 0.35,
          triggerAutoSync: false,
        );

        // 生成合法 1x1 PNG 作为自定义封面源文件
        sampleCoverPng = File(p.join(tmp.path, 'my_custom_cover.png'));
        final tinyPng = base64Decode(
          'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+X2dIAAAAASUVORK5CYII=',
        );
        await sampleCoverPng.writeAsBytes(tinyPng, flush: true);
      });
      addTearDown(() => tester.runAsync(() async => ctrl.dispose()));

      await tester.binding.setSurfaceSize(const Size(390, 844));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.pumpWidget(PureReadApp(controller: ctrl));
      await tester.pumpAndSettle();

      // 1. 专业库顶栏：胶囊总高与右侧 AI/设置圆圈一致（38px），滑块尺寸精确相等
      final proSwitcherSize = tester.getSize(
        find.byKey(const ValueKey('library-space-switcher')),
      );
      final aiCircleSize = tester.getSize(
        find.byKey(const ValueKey('btn-open-ai')),
      );
      final proPillSize = tester.getSize(
        find.byKey(const ValueKey('library-space-active-pill')),
      );
      final proTabSize = tester.getSize(
        find.byKey(const ValueKey('space-tab-professional')),
      );
      final entTabSize = tester.getSize(
        find.byKey(const ValueKey('space-tab-entertainment')),
      );
      expect(proSwitcherSize.height, closeTo(aiCircleSize.height, 0.5));
      expect(proTabSize.width, closeTo(entTabSize.width, 0.5));
      expect(proPillSize.width, closeTo(proTabSize.width, 0.5));

      // 切换到娱乐库后，高亮滑块宽高与在专业库时完全 1:1 相等，不再缩小
      await tester.tap(find.byKey(const ValueKey('space-tab-entertainment')));
      await tester.pumpAndSettle();
      final entSwitcherSize = tester.getSize(
        find.byKey(const ValueKey('library-space-switcher')),
      );
      final entPillSize = tester.getSize(
        find.byKey(const ValueKey('library-space-active-pill')),
      );
      expect(entSwitcherSize.height, closeTo(proSwitcherSize.height, 0.5));
      expect(entSwitcherSize.width, closeTo(proSwitcherSize.width, 0.5));
      expect(entPillSize.width, closeTo(proPillSize.width, 0.5));
      expect(entPillSize.height, closeTo(proPillSize.height, 0.5));

      // 2. 「继续阅读」放在「全部」和「+ 书单」同一行，垂直中心对齐
      final book = ctrl.db.listBooks(space: LibrarySpace.entertainment).single;
      final filterRowFinder = find.byKey(
        const ValueKey('ent-shelf-filter-row'),
      );
      final continueFinder = find.byKey(
        ValueKey('ent-continue-card-${book.id}'),
      );
      expect(
        find.descendant(of: filterRowFinder, matching: continueFinder),
        findsOneWidget,
      );
      final allCenterY = tester
          .getCenter(find.byKey(const ValueKey('ent-chip-all')))
          .dy;
      final shelfCenterY = tester
          .getCenter(find.byKey(const ValueKey('btn-new-ent-shelf')))
          .dy;
      final continueCenterY = tester.getCenter(continueFinder).dy;
      expect((continueCenterY - allCenterY).abs(), lessThan(2.0));
      expect((continueCenterY - shelfCenterY).abs(), lessThan(2.0));

      // 3. 测试独立挂载 EntertainmentLibraryView 并通过 UI 菜单导入自定义封面与恢复默认封面
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: EntertainmentLibraryView(
              controller: ctrl,
              onSwitchSpace: (_) {},
              onOpenAi: () {},
              onOpenSettings: () {},
              onOpenNovelBook: (_, {initialChapterIndex}) {},
              onOpenPdfBook: (_) {},
              coverPickerOverride: () async => sampleCoverPng.path,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(ValueKey('novel-card-more-${book.id}')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('action-set-book-cover')));
      for (var i = 0; i < 20; i++) {
        await tester.pump();
        if (ctrl.db.getBook(book.id)!.coverPath.isNotEmpty) break;
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 15)),
        );
      }
      await tester.pumpAndSettle();

      final updatedBook = ctrl.db.getBook(book.id)!;
      expect(updatedBook.coverPath, isNotEmpty);
      expect(File(updatedBook.coverPath).existsSync(), isTrue);
      // 确认自定义封面被原子拷贝到 booksDir 内，且不覆盖外部源文件
      expect(p.isWithin(ctrl.booksDir.path, updatedBook.coverPath), isTrue);
      expect(
        find.byKey(ValueKey('novel-cover-img-${updatedBook.coverPath}')),
        findsOneWidget,
      );

      // 恢复默认封面后，托管封面已清理且外部原图完好无损
      final managedPath = updatedBook.coverPath;
      await tester.tap(find.byKey(ValueKey('novel-card-more-${book.id}')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('action-clear-book-cover')));
      for (var i = 0; i < 10; i++) {
        await tester.pump();
        if (ctrl.db.getBook(book.id)!.coverPath.isEmpty) break;
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 15)),
        );
      }
      await tester.pumpAndSettle();
      expect(ctrl.db.getBook(book.id)!.coverPath, isEmpty);
      expect(File(managedPath).existsSync(), isFalse);
      expect(sampleCoverPng.existsSync(), isTrue);

      // 4. 下拉刷新：即使云同步抛出异常也能安全收起转圈且给出友好反馈
      await tester.runAsync(() async {
        await ctrl.cloudSync.saveCredentials(
          const CloudDriveCredentials(
            provider: CloudDriveProvider.pureCloud,
            endpoint: 'http://127.0.0.1:5245',
            bridgeToken: 'tok-test',
          ),
        );
        await ctrl.cloudSync.selectProvider(CloudDriveProvider.pureCloud);
      });
      await tester.drag(
        find.byKey(ValueKey('novel-card-${book.id}')),
        const Offset(0, 260),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('同步失败'), findsOneWidget);

      final err = tester.takeException();
      expect(
        err,
        isNull,
        reason: err is FlutterError ? err.toStringDeep() : '$err',
      );
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('物理翻书阅读器：手势拖翻、点击左右翻页、防抖动点中间必出菜单与滚动模式点触菜单', (tester) async {
      final tmp = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('pureread_page_curl_'),
      ))!;
      addTearDown(() => tester.runAsync(() => tmp.delete(recursive: true)));

      late PureReadController ctrl;
      late PureBook book;

      await tester.runAsync(() async {
        ctrl = await PureReadController.bootstrap(
          rootDirOverride: tmp,
          secretsOverride: _MemSecretStore('sk-test'),
        );
        final buf = StringBuffer('第一章 长卷开篇\n');
        for (var i = 1; i <= 45; i++) {
          buf.writeln(
            '标记段落P$i：风起青萍之末，大明初年的风云际会正从江淮大地缓缓铺展，每一段叙事都足够撑开多页内容以便测试真实翻书体验。',
          );
        }
        buf.writeln('\n第二章 烽火连天\n');
        buf.writeln('第二章专属标记文本：江北烽烟骤起，群豪汇聚渡口。');
        final f = File(p.join(tmp.path, 'curl_test.txt'));
        await f.writeAsString(buf.toString());
        final res = await ctrl.importNovelBook(
          sourceFile: f,
          librarySpace: LibrarySpace.entertainment,
        );
        book = res.book;
      });
      addTearDown(() => tester.runAsync(() async => ctrl.dispose()));

      await tester.binding.setSurfaceSize(const Size(390, 844));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.pumpWidget(
        MaterialApp(
          home: NovelReaderPage(controller: ctrl, bookId: book.id),
        ),
      );
      await tester.pumpAndSettle();

      String currentPageText() =>
          (tester.widget(
            find.byKey(const ValueKey('novel-page-text')),
          ) as Text).data ??
          '';

      final page1Text = currentPageText();
      expect(page1Text, contains('标记段落P1'));

      // 1. 模拟人手点击中央带 6px 轻微水平抖动 -> 仍 100% 稳定唤醒菜单！
      final jitterTap = await tester.startGesture(const Offset(195, 420));
      await jitterTap.moveBy(const Offset(6, 2));
      await jitterTap.up();
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('novel-reader-topbar')), findsOneWidget);
      expect(
        find.byKey(const ValueKey('novel-reader-bottom-dock')),
        findsOneWidget,
      );

      // 再次轻点正文中央收起菜单
      await tester.tapAt(const Offset(195, 420));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('novel-reader-topbar')), findsNothing);

      // 2. 点击屏幕右侧 -> 触发物理翻书动画并进入第 2 页
      await tester.tapAt(const Offset(350, 520));
      await tester.pump(const Duration(milliseconds: 120));
      await tester.pumpAndSettle();
      final page2Text = currentPageText();
      expect(page2Text, isNot(equals(page1Text)));

      // 3. 点击屏幕左侧 -> 物理翻书回到第 1 页
      await tester.tapAt(const Offset(40, 520));
      await tester.pump(const Duration(milliseconds: 120));
      await tester.pumpAndSettle();
      expect(currentPageText(), equals(page1Text));

      // 4. 手指从右向左物理拖拽翻书 -> 翻到第 2 页
      await tester.drag(
        find.byKey(const ValueKey('novel-paged-surface')),
        const Offset(-220, -18),
      );
      await tester.pumpAndSettle();
      expect(currentPageText(), equals(page2Text));

      // 5. 手指从左向右物理拖拽翻书 -> 翻回第 1 页
      await tester.drag(
        find.byKey(const ValueKey('novel-paged-surface')),
        const Offset(220, 14),
      );
      await tester.pumpAndSettle();
      expect(currentPageText(), equals(page1Text));

      // 6. 打开排版面板切换到「上下滚动」模式 -> 验证滚动模式轻点也能稳定唤醒菜单
      await tester.tapAt(const Offset(195, 420));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('btn-novel-typography')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('上下滚动'));
      await tester.pumpAndSettle();
      expect(ctrl.novelReaderPrefs.pageTurnMode, NovelPageTurnMode.scroll);

      // 收起菜单后再轻点正文唤出菜单
      await tester.tapAt(const Offset(195, 320));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('novel-reader-topbar')), findsNothing);
      await tester.tapAt(const Offset(195, 320));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('novel-reader-topbar')), findsOneWidget);

      final err = tester.takeException();
      expect(
        err,
        isNull,
        reason: err is FlutterError ? err.toStringDeep() : '$err',
      );
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('163 章 TXT：长章分页期间菜单响应、整书页码、返回和续读', (tester) async {
      final tmp = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('pureread_reader_regression_'),
      ))!;
      addTearDown(() => tester.runAsync(() => tmp.delete(recursive: true)));

      late PureReadController controller;
      late PureBook book;
      await tester.runAsync(() async {
        controller = await PureReadController.bootstrap(
          rootDirOverride: tmp,
          secretsOverride: _MemSecretStore(null),
        );
        const paragraph = '城楼拍遍，江潮如雪，秋风卷过空庭，守城的兵卒依旧等着渡江的行人。';
        final source = StringBuffer('$paragraph$paragraph\n\n');
        for (var chapter = 1; chapter <= 162; chapter++) {
          source.writeln('第$chapter章 城南往事');
          for (var line = 0; line < (chapter == 1 ? 3200 : 3); line++) {
            source.writeln('$paragraph$paragraph');
          }
          source.writeln();
        }
        final file = File(p.join(tmp.path, 'reader_regression.txt'));
        await file.writeAsString(source.toString());
        book = (await controller.importNovelBook(
          sourceFile: file,
          librarySpace: LibrarySpace.entertainment,
        )).book;
      });
      addTearDown(() => tester.runAsync(() async => controller.dispose()));
      expect(controller.db.countNovelChapters(book.id), 163);
      await tester.binding.setSurfaceSize(const Size(390, 844));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      const openBook = ValueKey('open-regression-book');
      const progress = ValueKey('novel-reader-progress');
      const back = ValueKey('btn-novel-back');
      const body = ValueKey('novel-page-text');
      const center = Offset(195, 420);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) {
                return TextButton(
                  key: openBook,
                  onPressed: () => Navigator.of(context).push(
                    LiquidPageRoute<void>(
                      builder: (_) => NovelReaderPage(
                        controller: controller,
                        bookId: book.id,
                      ),
                    ),
                  ),
                  child: const Text('打开回归书'),
                );
              },
            ),
          ),
        ),
      );

      String footer() => tester.widget<Text>(find.byKey(progress)).data!;

      await tester.tap(find.byKey(openBook));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 450));
      expect(footer(), '第 1 页 · 0.0%');
      expect(find.text('简介与开篇'), findsNothing);

      // 首章已能操作，长相邻章尚在分页。菜单和退出无需等待。
      await tester.tapAt(center);
      await tester.pump();
      expect(find.byKey(back), findsOneWidget);
      await tester.tap(find.byKey(back));
      await tester.pumpAndSettle();
      expect(find.byKey(openBook), findsOneWidget);
      expect(controller.db.getBook(book.id)!.lastReadPage, 1);

      await tester.tap(find.byKey(openBook));
      await tester.pumpAndSettle();
      await tester.tapAt(const Offset(350, 520));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 380));
      await tester.pump();
      expect(find.byKey(body), findsNothing);
      expect(find.byType(CircularProgressIndicator), findsOneWidget);
      await tester.tapAt(center);
      await tester.pump();
      expect(find.byKey(back), findsOneWidget);
      await tester.tapAt(center);
      await tester.pumpAndSettle();

      expect(
        tester.widget<Text>(find.byKey(body)).data,
        startsWith('第1章 城南往事'),
      );
      expect(footer(), startsWith('第 2 页 · '));

      await tester.drag(
        find.byKey(const ValueKey('novel-paged-surface')),
        const Offset(-220, -12),
      );
      await tester.pumpAndSettle();
      final nextPage = footer();
      expect(nextPage, startsWith('第 3 页 · '));

      await tester.tapAt(center);
      await tester.pump();
      await tester.binding.handlePopRoute();
      await tester.pump();
      expect(find.byKey(back), findsNothing);
      expect(find.byKey(body), findsOneWidget);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.byKey(openBook), findsOneWidget);
      expect(controller.db.getBook(book.id)!.lastReadPage, 2);
      expect(controller.db.getBook(book.id)!.lastReadProgress, greaterThan(0));

      await tester.runAsync(() async {
        controller.dispose();
        controller = await PureReadController.bootstrap(
          rootDirOverride: tmp,
          secretsOverride: _MemSecretStore(null),
        );
      });
      await tester.tap(find.byKey(openBook));
      await tester.pumpAndSettle();
      expect(footer(), nextPage);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 20));
    });
  });
}

/// 模拟云端离线/异常的轻量驱动，用于验证下拉刷新错误路径快速收起不无限转圈。
class _FailingFastDriveClient implements CloudDriveClient {
  @override
  CloudDriveProvider get provider => CloudDriveProvider.pureCloud;

  @override
  String get rootParentId => '/';

  @override
  Future<CloudDriveAccountInfo> verifyAccount() async =>
      throw const CloudSyncException('无法连接电脑端 PureCloud');

  @override
  Future<CloudDriveRemoteEntry> ensureFolder(
    String parentId,
    String folderName,
  ) async => throw const CloudSyncException('无法连接电脑端 PureCloud');

  @override
  Future<List<CloudDriveRemoteEntry>> listFolder(String folderId) async =>
      throw const CloudSyncException('无法连接电脑端 PureCloud');

  @override
  Future<CloudDriveRemoteEntry> uploadBytes({
    required String parentId,
    required String fileName,
    required List<int> bytes,
    required String mimeType,
    String? existingFileId,
    void Function(int sent, int total)? onProgress,
  }) async => throw const CloudSyncException('无法连接电脑端 PureCloud');

  @override
  Future<CloudDriveRemoteEntry> uploadFile({
    required String parentId,
    required String fileName,
    required File file,
    required String mimeType,
    String? existingFileId,
    void Function(int sent, int total)? onProgress,
  }) async => throw const CloudSyncException('无法连接电脑端 PureCloud');

  @override
  Future<Uint8List> downloadBytes(String fileId) async =>
      throw const CloudSyncException('无法连接电脑端 PureCloud');

  @override
  Future<void> downloadToFile(
    String fileId,
    File destination, {
    void Function(int received, int total)? onProgress,
  }) async => throw const CloudSyncException('无法连接电脑端 PureCloud');

  @override
  Future<void> deleteEntry(String fileId) async {}

  @override
  void close() {}
}
