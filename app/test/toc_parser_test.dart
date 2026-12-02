import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:pureread/data/models.dart';
import 'package:pureread/data/pureread_db.dart';
import 'package:pureread/indexing/book_indexer.dart';
import 'package:pureread/indexing/front_matter_cleaner.dart';
import 'package:pureread/indexing/toc_parser.dart';

void main() {
  group('1) 复现《内科护理学 第七版》真实脏数据全链路回归', () {
    test('完整隔离跨页编委/前言/多页目录，准确解析带 OCR 杂质的目录页与偏移 17，杜绝页眉误报', () {
      // 构造 200 页教材：
      // P.1 封面 | P.2 版权 | P.3-5 编委(每页>350字) | P.6-7 前言+续页(每页>350字)
      // P.8-17 跨 10 页印刷目录 | P.18 起正文第 1 页（真实偏移 = 17）
      final pages = List<String>.filled(200, '');

      // P.1 封面
      pages[0] = '内科护理学\n第七版\n人民卫生出版社';
      // P.2 版权/CIP
      pages[1] = '图书在版编目 (CIP) 数据\nISBN 978-7-117-33120-3\n版权所有 翻印必究\n出版发行：人民卫生出版社\n开本：850×1168 1/16';
      // P.3-5 多页编委会名单（无续页标题且字数远超 220，验证不会过早触发 reachedBody）
      pages[2] = '编写委员会\n'
          '主编  尤黎明（中山大学护理学院）  吴瑛（首都医科大学护理学院）\n'
          '副主编  林梅（天津医科大学总医院）  王晓燕（北京大学第一医院）\n'
          '编委（按姓氏笔画排列）\n'
          '${List.generate(18, (i) => '张编委$i（某医科大学附属第${i + 1}医院护理部 主任护师 教授）').join('\n')}';
      pages[3] = List.generate(
        22,
        (i) => '李编委$i（某大学护理学院 教授 主任护师）  王编委$i（附属医院 副主任护师）',
      ).join('\n');
      pages[4] = List.generate(
        20,
        (i) => '陈编委$i（医科大学附属医院 主任医师）  周编委$i（医学院 教授）',
      ).join('\n');
      // P.6-7 前言与前言续页（续页无“前言”标题且字数 > 350）
      pages[5] = '前 言\n'
          '《内科护理学》第 7 版是在第 6 版的基础上，结合近年来国内外内科医学和护理学最新进展修订而成。'
          '${'本教材全面贯彻立德树人根本任务，强调以患者为中心的整体护理理念与循证护理实践。' * 10}';
      pages[6] = '${'本书在编写过程中得到了全国各高等医学院校和临床教学医院各位专家的大力支持与无私奉献。' * 10}\n'
          '限于编者水平，书中难免存在不足之处，恳请广大师生批评指正。\n编 者\n2022年5月';

      // P.8-17 跨多页印刷目录（覆盖各种 OCR 脏引导符、断行续接、无标题续页、附录/参考文献/索引）
      pages[7] = '''目 录
第一篇 总论
第一章 绪 论 ................................ 1
第一节内科护理学概述 ........................ 1
第二节 内科护理学和护理专业实践的
发展 ........................................ 4
第三节成年人的主要健康问题 .................. 7
''';
      pages[8] = '''目 录 2
第二篇 呼吸系统疾病病人的护理
第二章 呼吸系统疾病病人的护理 ............... 15
第一节 概述 ................................. 15
第二节 呼吸系统疾病病人常见症状体征的护理 ... 20
第三节 急性呼吸道感染 ....................... 32
第四节 肺炎 ................................. 40
''';
      // 第 10 页模拟截图 1 中真实 OCR 脏行（混入分号、空格、无标题）
      pages[9] = '''第三篇 循环系统疾病病人的护理
第三章 循环系统疾病病人的护理 ............... 110
第一节 概述 ................................. 110
第二节 循环系统疾病病人常见症状体征的护理 ... 118
第三节 心力衰竭 . . . . . : . . . . ......... 130
第四节心律失常...............；............... 149
第五节 心脏骤停与心脏性猝死 …………… 160
''';
      for (var pIdx = 10; pIdx <= 15; pIdx++) {
        final chapNo = pIdx - 6;
        final basePage = 165 + (pIdx - 10) * 3;
        pages[pIdx] = '''| ${pIdx - 6} | 目 录
第$chapNo章 专科系统疾病护理$chapNo ................ $basePage
第一节 常见症状护理$chapNo ...................... ${basePage + 1}
''';
      }
      pages[16] = '''附 录 一 临床常用检验参考值 ................. 180
参 考 文 献 ................................. 182
中 英 文 名 词 对 照 索 引 .................. 183
''';

      // P.18 起进入正文（印刷第 1 页 -> 偏移 = 17）
      for (var phys = 18; phys <= 200; phys++) {
        final printed = phys - 17;
        final header = printed.isOdd
            ? '第一章绪 论 $printed'
            : '| $printed | 第一章 绪 论';
        pages[phys - 1] = '$header\n'
            '这是第 $printed 页正文内容。内科护理学是临床护理学的重要核心课程，强调运用护理程序开展系统评估、诊断与干预。';
      }

      // 注入与截图一致的真实正文锚点页：
      // 物理 18 (印刷 1)：大标题缺省，含第一节
      pages[17] = '第一节内科护理学概述\n'
          '内科护理学是一门临床专业核心课程，重点阐述内科常见病与多发病的病因、临床表现与护理措施。';
      // 物理 20 (印刷 3)：奇数页页眉 `第一章绪 论 3`
      pages[19] = '第一章绪 论 3\n'
          '简要言之，对护理程序的熟练应用，意味着使之融入护理工作之中，成为护士工作过程中无法分割的组成部分。';
      // 物理 21 (印刷 4)：偶数页页眉 `| 4 | 第一章 绪 论` + 第二节
      pages[20] = '| 4 | 第一章 绪 论\n'
          '第二节 内科护理学和护理专业实践的发展\n'
          '循证护理是循证医学的一个分支，是指护士在计划其护理活动过程中审慎明确地将研究证据与临床经验结合。';
      // 物理 22 (印刷 5)：奇数页页眉 `第一章绪 论 5`
      pages[21] = '第一章绪 论 5\n'
          '护理专业的发展不断推进专科护士培养与慢性病延续护理服务。';
      // 物理 24 (印刷 7)：奇数页页眉 `第一章绪 论 7` + 第三节
      pages[23] = '第一章绪 论 7\n'
          '第三节 成年人的主要健康问题\n'
          '随着人口老龄化进程加快，慢性非传染性疾病成为成年人主要健康负担。';
      // 物理 26 (印刷 9)：奇数页页眉 `第一章绪 论 9`
      pages[25] = '第一章绪 论 9\n'
          '健康促进与一级预防在社区慢性病管理中发挥核心作用。';
      // 物理 32 (印刷 15)：第二章
      pages[31] = '| 15 | 第二章 呼吸系统疾病病人的护理\n'
          '第二章 呼吸系统疾病病人的护理\n第一节 概述\n呼吸系统由呼吸道和肺组成。';
      // 物理 127 (印刷 110)：第三章
      pages[126] = '第三章 循环系统疾病病人的护理 110\n'
          '第三章 循环系统疾病病人的护理\n第一节 概述\n循环系统由心脏、血管和调节血液循环的神经体液组织构成。';
      // 物理 166 (印刷 149)：第四节 心律失常
      pages[165] = '第三章循环系统疾病 149\n'
          '第四节 心律失常\n心律失常是指心脏冲动的频率、节律、起源部位、传导速度或激动次序的异常。';

      final decisions = FrontMatterCleaner.classifyPages(pages);

      // 1) 前 17 页全部被清洗为非正文，目录页区间精准识别为 P.8..17
      for (var pNo = 1; pNo <= 17; pNo++) {
        expect(
          decisions[pNo - 1].isSubstantive,
          isFalse,
          reason: '物理第 $pNo 页应为前置非正文页',
        );
      }
      expect(
        FrontMatterCleaner.detectTocPages(pages, decisions: decisions),
        [8, 9, 10, 11, 12, 13, 14, 15, 16, 17],
      );
      expect(decisions[17].isSubstantive, isTrue);

      // 2) 解析目录
      final result = TocParser.build(
        bookId: 'bk_internal_nursing_7',
        outline: const [],
        pageTexts: pages,
        cleanDecisions: decisions,
      );

      expect(result.source, TocSource.printedToc);
      expect(result.inferredPageOffset, 17);

      final titles = result.nodes.map((n) => n.title).toList();
      // 必须彻底消灭截图中的所有错误条目
      expect(titles.any((t) => t.contains('...')), isFalse);
      expect(titles.any((t) => t.contains('；')), isFalse);
      expect(titles.any((t) => t.contains('149')), isFalse);
      expect(titles.any((t) => RegExp(r'绪\s*论\s*[3579]$').hasMatch(t)), isFalse);

      // 完整多级标题准确提取与清洗（含断行续接、分散空格收拢、附录/参考文献/索引）
      expect(titles, contains('第一篇 总论'));
      expect(titles, contains('第一章 绪论'));
      expect(titles, contains('第一节 内科护理学概述'));
      expect(titles, contains('第二节 内科护理学和护理专业实践的发展'));
      expect(titles, contains('第三节 成年人的主要健康问题'));
      expect(titles, contains('第四节 心律失常'));
      expect(titles, contains('附录一 临床常用检验参考值'));
      expect(titles, contains('参考文献'));
      expect(titles, contains('中英文名词对照索引'));

      // 校验层级结构（篇=1, 章=2, 节=3；附录/参考文献/索引=1）
      final part1 = result.nodes.firstWhere((n) => n.title == '第一篇 总论');
      final ch1 = result.nodes.firstWhere((n) => n.title == '第一章 绪论');
      final sec2 = result.nodes.firstWhere(
        (n) => n.title == '第二节 内科护理学和护理专业实践的发展',
      );
      final arrhythmia = result.nodes.firstWhere((n) => n.title == '第四节 心律失常');
      final appendix = result.nodes.firstWhere(
        (n) => n.title == '附录一 临床常用检验参考值',
      );
      final refs = result.nodes.firstWhere((n) => n.title == '参考文献');

      expect(part1.level, 1);
      expect(ch1.level, 2);
      expect(ch1.parentId, part1.id);
      expect(sec2.level, 3);
      expect(sec2.parentId, ch1.id);
      expect(appendix.level, 1);
      expect(appendix.parentId, isEmpty);
      expect(refs.level, 1);
      expect(refs.parentId, isEmpty);

      // 校验物理页码映射精准（printedPage + 17）与起止页单调
      expect(ch1.startPage, 18); // 1 + 17
      expect(sec2.startPage, 21); // 4 + 17
      expect(sec2.endPage, 23); // 下一节 7+17-1 = 23
      expect(arrhythmia.startPage, 166); // 149 + 17
      expect(arrhythmia.endPage, 176); // 下一节 160+17-1 = 176
      for (var i = 0; i < result.nodes.length; i++) {
        final n = result.nodes[i];
        expect(n.startPage, lessThanOrEqualTo(n.endPage));
        if (i > 0) {
          expect(n.startPage, greaterThanOrEqualTo(result.nodes[i - 1].startPage));
        }
      }
    });
  });

  group('2) 多页/双栏/无点线/简明+详细目录与抗噪偏移投票', () {
    test('双栏排版印刷目录按先左栏后右栏正确线性化提取', () {
      final pages = List<String>.generate(60, (i) => '第 ${i + 1} 页正文内容，详细讨论临床评估。');
      pages[0] = '临床指南\n封面';
      pages[1] = '''目 录
第一章 绪论 ................ 1    第三章 神经系统 .......... 30
第一节 概论 .............. 1    第一节 脑卒中 ............ 30
第二章 呼吸系统 .......... 12    第二节 癫痫 .............. 42
第一节 肺炎 .............. 12    附录 常用量表 ............ 52
''';
      // 偏移 = 2（物理 3 = 印刷 1）
      pages[2] = '第一章 绪论\n第一节 概论\n这里是正文第一页。';
      pages[13] = '第二章 呼吸系统\n第一节 肺炎\n肺炎诊疗要点。';
      pages[31] = '第三章 神经系统\n第一节 脑卒中\n缺血性卒中溶栓原则。';
      pages[43] = '第二节 癫痫\n抗癫痫药物使用原则。';

      final decisions = FrontMatterCleaner.classifyPages(pages);
      final result = TocParser.build(
        bookId: 'bk_twocol',
        outline: const [],
        pageTexts: pages,
        cleanDecisions: decisions,
      );

      expect(result.source, TocSource.printedToc);
      expect(result.inferredPageOffset, 2);
      expect(
        result.nodes.map((n) => n.title).toList(),
        [
          '第一章 绪论',
          '第一节 概论',
          '第二章 呼吸系统',
          '第一节 肺炎',
          '第三章 神经系统',
          '第一节 脑卒中',
          '第二节 癫痫',
          '附录 常用量表',
        ],
      );
      expect(
        result.nodes.firstWhere((n) => n.title == '第三章 神经系统').startPage,
        32,
      );
    });

    test('支持无点线纯空格对齐目录与中英文混合编号', () {
      final pages = List<String>.generate(35, (i) => 'Page body ${i + 1} content.');
      pages[0] = 'Medical Handbook';
      pages[1] = '''Contents
Chapter 1 Introduction    1
1.1 Background    1
1.2 Clinical Workflow    5
Chapter 2 Cardiology    12
2.1 Heart Failure    12
2.2 Arrhythmia    20
References    28
''';
      // 偏移 = 2（物理 3 = 印刷 1）
      pages[2] = 'Chapter 1 Introduction\n1.1 Background\nDetailed introduction text.\n- 1 -';
      pages[6] = '1.2 Clinical Workflow\nWorkflow description.\n- 5 -';
      pages[13] = 'Chapter 2 Cardiology\n2.1 Heart Failure\nCardiology basics.\n- 12 -';
      pages[21] = '2.2 Arrhythmia\nECG findings.\n- 20 -';

      final decisions = FrontMatterCleaner.classifyPages(pages);
      final result = TocParser.build(
        bookId: 'bk_en_spaced',
        outline: const [],
        pageTexts: pages,
        cleanDecisions: decisions,
      );

      expect(result.source, TocSource.printedToc);
      expect(result.inferredPageOffset, 2);
      expect(result.nodes.map((n) => n.title).toList(), [
        'Chapter 1 Introduction',
        '1.1 Background',
        '1.2 Clinical Workflow',
        'Chapter 2 Cardiology',
        '2.1 Heart Failure',
        '2.2 Arrhythmia',
        'References',
      ]);
      expect(result.nodes[1].level, 2);
      expect(result.nodes[1].parentId, result.nodes[0].id);
      expect(result.nodes.last.level, 1);
      expect(result.nodes.last.parentId, isEmpty);
    });

    test('简明目录与详细目录并存时择优保留详细目录，且单点错读页码不带偏全局偏移', () {
      final pages = List<String>.generate(80, (i) => '普通正文内容页 ${i + 1}，无特殊章节。');
      pages[0] = '教材封面';
      // P.2 简明目录
      pages[1] = '''简明目录
第一章 总论 ............ 1
第二章 呼吸 ............ 25
第三章 循环 ............ 50
''';
      // P.3 详细目录（其中故意混入 1 条 OCR 错页码噪点，其余 5 条准确）
      pages[2] = '''目 录
第一章 总论 ............ 1
第一节 绪论 ............ 1
第二节 方法 ............ 10
第二章 呼吸 ............ 25
第一节 肺炎 ............ 25
第二节 哮喘 ............ 3
第三章 循环 ............ 50
''';
      // 偏移 = 3（物理 4 = 印刷 1）
      pages[3] = '第一章 总论\n第一节 绪论\n正文开篇。\n1';
      pages[12] = '第二节 方法\n研究方法详述。\n10';
      pages[27] = '第二章 呼吸\n第一节 肺炎\n肺炎机制。\n25';
      pages[52] = '第三章 循环\n循环系统。\n50';

      final decisions = FrontMatterCleaner.classifyPages(pages);
      final result = TocParser.build(
        bookId: 'bk_brief_detail',
        outline: const [],
        pageTexts: pages,
        cleanDecisions: decisions,
      );

      expect(result.source, TocSource.printedToc);
      expect(result.inferredPageOffset, 3);
      // 应采纳 7 条详细目录，而不是把 3 条简明目录拼在一起变成 10 条
      expect(result.nodes.length, 7);
      // 单点倒退页码（哮喘 3）被单调修复，不会倒退回 P.6
      final asthma = result.nodes.firstWhere((n) => n.title == '第二节 哮喘');
      expect(asthma.startPage, greaterThanOrEqualTo(28));
    });
  });

  group('3) PDF 内置 Outline 解析、清洗与残缺降级', () {
    test('多层嵌套 Outline 清洗脏标题、去重、修正越界/空页码并保持层级', () {
      final pages = List<String>.generate(30, (i) {
        if (i == 0) return '封面\n医学教程';
        if (i == 1) return '前 言\n本书介绍内科要点。';
        final printed = i - 1; // 偏移 = 2（物理 3 = 印刷 1）
        return '正文第 $printed 页内容详述临床要点。\n- $printed -';
      });
      final decisions = FrontMatterCleaner.classifyPages(pages);

      final result = TocParser.build(
        bookId: 'bk_outline',
        outline: const [
          RawOutlineItem(title: '前言', pageNumber: 2),
          RawOutlineItem(
            title: '第一篇   总 论 .......... 1',
            pageNumber: null, // 空页码应自动从子节点继承
            children: [
              RawOutlineItem(
                title: '第一章 绪 论',
                pageNumber: 3,
                children: [
                  RawOutlineItem(title: '第一节 概述', pageNumber: 3),
                  RawOutlineItem(title: '第一节 概述', pageNumber: 3), // 重复项应去重
                  RawOutlineItem(title: '第二节 发展', pageNumber: 10),
                ],
              ),
              RawOutlineItem(
                title: '', // 空标题容器，不应丢弃其子书签
                pageNumber: 15,
                children: [
                  RawOutlineItem(title: '第二章 诊疗原则', pageNumber: 15),
                ],
              ),
            ],
          ),
          RawOutlineItem(title: '第三章 越界测试', pageNumber: 999), // 越界应 clamp 到 30
        ],
        pageTexts: pages,
        cleanDecisions: decisions,
      );

      expect(result.source, TocSource.outline);
      expect(result.inferredPageOffset, 2);

      final substantive = result.nodes.where((n) => n.isSubstantive).toList();
      expect(substantive.map((n) => n.title).toList(), [
        '第一篇 总论',
        '第一章 绪论',
        '第一节 概述',
        '第二节 发展',
        '第二章 诊疗原则',
        '第三章 越界测试',
      ]);
      // 校验继承页码与越界 clamp
      expect(substantive.first.startPage, 3);
      expect(substantive.last.startPage, 30);
      expect(substantive.last.endPage, 30);
      // 校验 ID 前缀与已有约定一致
      expect(result.nodes.first.id, 'bk_outline_toc_1');
    });

    test('厚书仅含 1 条残缺 Outline 且存在印刷目录页时自动降级采纳印刷目录', () {
      final pages = List<String>.generate(40, (i) => '正文内容第 ${i + 1} 页。');
      pages[0] = '厚书封面';
      pages[1] = '''目录
第一章 概论 ............ 1
第二章 基础 ............ 10
第三章 临床 ............ 20
第四章 总结 ............ 30
''';
      pages[2] = '第一章 概论\n正文本章开始。\n1';
      pages[11] = '第二章 基础\n基础理论。\n10';
      pages[21] = '第三章 临床\n临床应用。\n20';
      pages[31] = '第四章 总结\n总结归纳。\n30';

      final decisions = FrontMatterCleaner.classifyPages(pages);
      final result = TocParser.build(
        bookId: 'bk_poor_outline',
        outline: const [
          RawOutlineItem(title: '整书书签', pageNumber: 3),
        ],
        pageTexts: pages,
        cleanDecisions: decisions,
      );

      expect(result.source, TocSource.printedToc);
      expect(result.nodes.length, 4);
      expect(result.inferredPageOffset, 2);
    });

    test('扫描教材篇扉页仅含极少大字时 Outline 节点不会误隐身', () {
      final pages = List<String>.generate(12, (i) => '正文内容第 ${i + 1} 页，详述治疗措施。');
      pages[0] = '教材封面';
      pages[1] = '前 言\n前言正文内容。';
      pages[2] = '第一篇 总论'; // 篇扉页仅 6 字（compactLen < 12 -> blank）
      pages[3] = '第一章 绪论\n正文开篇。\n- 1 -';

      final decisions = FrontMatterCleaner.classifyPages(pages);
      final result = TocParser.build(
        bookId: 'bk_part_cover',
        outline: const [
          RawOutlineItem(title: '前言', pageNumber: 2),
          RawOutlineItem(
            title: '第一篇 总论',
            pageNumber: 3,
            children: [RawOutlineItem(title: '第一章 绪论', pageNumber: 4)],
          ),
        ],
        pageTexts: pages,
        cleanDecisions: decisions,
      );

      final substantive = result.nodes.where((n) => n.isSubstantive).toList();
      expect(substantive.map((n) => n.title).toList(), ['第一篇 总论', '第一章 绪论']);
    });
  });

  group('4) 纯正文无目录页时的启发式扫描与强力页眉/引用过滤', () {
    test('彻底剔除奇偶页眉、交叉引用和低级小标题爆炸，保留合法数字标题与跨行标题', () {
      final pages = List<String>.filled(25, '');
      // P.1-2 前置非正文（无目录页）
      pages[0] = '无目录专业教材\n第一版';
      pages[1] = '图书在版编目 (CIP) 数据\nISBN 978-7-000-00001-1\n版权所有';

      // P.3..25 正文（真实偏移 = 2，印刷页码 1..23）
      for (var phys = 3; phys <= 25; phys++) {
        final printed = phys - 2;
        final header = printed.isOdd
            ? '第一章绪 论 $printed'
            : '| $printed | 第一章 绪 论';
        pages[phys - 1] = '$header\n'
            '本页讨论相关病理生理机制，详见第三章临床处理规范。\n'
            '如第一章所述，护理评估应贯穿全程。\n'
            '一、病因与发病机制\n'
            '二、临床表现\n'
            '- $printed -';
      }

      // 注入真实正文章节标题：
      pages[2] = '第一章 绪论\n第一节 护理学概述\n一、病因与发病机制\n本节介绍基本概念。\n- 1 -';
      pages[5] = '| 4 | 第一章 绪 论\n第二节 维生素B12缺乏症\n一、病因与发病机制\n维生素B12缺乏导致巨幼细胞贫血。\n- 4 -';
      // 跨行大标题：`第二章` 独占一行，下一行 `呼吸系统疾病`
      pages[9] = '第一章绪 论 8\n第二章\n呼吸系统疾病\n第一节 社区获得性肺炎\n临床上常见细菌感染。\n- 8 -';
      // 合法带数字的章节标题
      pages[17] = '| 16 | 第二章 呼吸系统疾病\n第三章 2型糖尿病\n第一节 胰岛素抵抗机制\n高血糖持续损伤微血管。\n- 16 -';

      final decisions = FrontMatterCleaner.classifyPages(pages);
      final result = TocParser.build(
        bookId: 'bk_body_scan',
        outline: const [],
        pageTexts: pages,
        cleanDecisions: decisions,
      );

      expect(result.source, TocSource.bodyHeadings);
      expect(result.inferredPageOffset, 2);

      final titles = result.nodes.map((n) => n.title).toList();
      expect(titles, [
        '第一章 绪论',
        '第一节 护理学概述',
        '第二节 维生素B12缺乏症',
        '第二章 呼吸系统疾病',
        '第一节 社区获得性肺炎',
        '第三章 2型糖尿病',
        '第一节 胰岛素抵抗机制',
      ]);

      // 确认层级与父子关系
      expect(result.nodes[0].level, 1);
      expect(result.nodes[1].level, 2);
      expect(result.nodes[1].parentId, result.nodes[0].id);
      expect(result.nodes[3].level, 1);
      expect(result.nodes[4].parentId, result.nodes[3].id);
      expect(result.nodes[5].level, 1);
      expect(result.nodes[6].parentId, result.nodes[5].id);
    });
  });

  group('5) BookIndexer.reextractBookToc 状态保留与极端边界保护', () {
    test('重新提取目录时自动修复旧脏目录与偏移，并保留已核验状态与核心要点骨架', () async {
      final tmp = await Directory.systemTemp.createTemp('pureread_reextract_');
      addTearDown(() => tmp.delete(recursive: true));
      final db = await PureReadDb.open(p.join(tmp.path, 'reextract.sqlite'));
      addTearDown(db.close);

      final indexer = BookIndexer(
        db: db,
        booksStorageDir: Directory(p.join(tmp.path, 'books')),
      );

      final pages = <ExtractedPageData>[
        const ExtractedPageData(
          physicalPage: 1,
          fullText: '内科护理学\n第七版',
          paragraphs: [(text: '内科护理学\n第七版', bboxes: [])],
        ),
        const ExtractedPageData(
          physicalPage: 2,
          fullText: '目 录\n第一章 绪论 ........ 1\n第一节 概述 ........ 1\n第二章 呼吸 ........ 3',
          paragraphs: [
            (
              text: '目 录\n第一章 绪论 ........ 1\n第一节 概述 ........ 1\n第二章 呼吸 ........ 3',
              bboxes: [],
            ),
          ],
        ),
        const ExtractedPageData(
          physicalPage: 3,
          fullText: '第一章 绪论\n第一节 概述\n这是第一章正文内容。\n- 1 -',
          paragraphs: [
            (text: '第一章 绪论\n第一节 概述\n这是第一章正文内容。\n- 1 -', bboxes: []),
          ],
        ),
        const ExtractedPageData(
          physicalPage: 4,
          fullText: '第一章绪 论 2\n续页正文内容。\n- 2 -',
          paragraphs: [(text: '第一章绪 论 2\n续页正文内容。\n- 2 -', bboxes: [])],
        ),
        const ExtractedPageData(
          physicalPage: 5,
          fullText: '第二章 呼吸\n呼吸系统核心要点。\n- 3 -',
          paragraphs: [(text: '第二章 呼吸\n呼吸系统核心要点。\n- 3 -', bboxes: [])],
        ),
      ];

      // 1) 先写入一个错误偏移的旧建库状态，并标记“第一章 绪论”为已核验 + 已有要点
      final initial = indexer.indexExtractedPages(
        bookId: 'bk_reextract_1',
        categoryId: 'cat_default',
        title: '内科护理学 第七版',
        pdfPath: p.join(tmp.path, 'books', 'missing.pdf'),
        outline: const [],
        pages: pages,
        manualPageOffset: 0, // 模拟旧版本错误偏移
      );
      expect(initial.pageOffset, 0);

      final ch1Before = db
          .listTocNodes(initial.id, substantiveOnly: true)
          .firstWhere((n) => n.title == '第一章 绪论');
      db.updateChapterStatus(
        chapterId: ch1Before.id,
        status: ChapterStatus.verified,
        reviewStage: 2,
      );
      db.updateChapterSummary(
        chapterId: ch1Before.id,
        keyPoints: const [
          ChapterKeyPoint(
            title: '整体护理原则',
            summary: '以患者为中心实施护理程序。',
            page: 3,
          ),
        ],
        modelId: 'deepseek-cloud',
        modelLabel: 'DeepSeek',
      );

      // 2) 调用 reextractBookToc（无原 PDF 时从 DB 段落重建目录）
      final updated = await indexer.reextractBookToc(initial.id);
      expect(updated.pageOffset, 2); // 偏移校准回 2（物理 3 = 印刷 1）

      final tocsAfter = db.listTocNodes(updated.id, substantiveOnly: true);
      expect(
        tocsAfter.map((n) => n.title).toList(),
        ['第一章 绪论', '第一节 概述', '第二章 呼吸'],
      );
      final ch1After = tocsAfter.firstWhere((n) => n.title == '第一章 绪论');
      expect(ch1After.status, ChapterStatus.verified);
      expect(ch1After.reviewStage, 2);
      expect(ch1After.keyPoints, hasLength(1));
      expect(ch1After.keyPoints.first.title, '整体护理原则');
    });

    test('重提目录时多章同名小节（如两章均有「第一节 概述」）学习状态与要点互不串染', () async {
      final tmp = await Directory.systemTemp.createTemp('pureread_dup_sec_');
      addTearDown(() => tmp.delete(recursive: true));
      final db = await PureReadDb.open(p.join(tmp.path, 'dup_sec.sqlite'));
      addTearDown(db.close);

      final indexer = BookIndexer(
        db: db,
        booksStorageDir: Directory(p.join(tmp.path, 'books')),
      );

      final pages = <ExtractedPageData>[
        const ExtractedPageData(
          physicalPage: 1,
          fullText: '临床内科教程\n第一版',
          paragraphs: [(text: '临床内科教程\n第一版', bboxes: [])],
        ),
        const ExtractedPageData(
          physicalPage: 2,
          fullText: '''目 录
第二章 呼吸系统疾病 ............ 1
第一节 概述 .................... 1
第三章 循环系统疾病 ............ 5
第一节 概述 .................... 5
''',
          paragraphs: [
            (
              text: '''目 录
第二章 呼吸系统疾病 ............ 1
第一节 概述 .................... 1
第三章 循环系统疾病 ............ 5
第一节 概述 .................... 5
''',
              bboxes: [],
            ),
          ],
        ),
        const ExtractedPageData(
          physicalPage: 3,
          fullText: '第二章 呼吸系统疾病\n第一节 概述\n呼吸系统总览正文。\n- 1 -',
          paragraphs: [(text: '第二章 呼吸系统疾病\n第一节 概述\n呼吸系统总览正文。\n- 1 -', bboxes: [])],
        ),
        const ExtractedPageData(
          physicalPage: 4,
          fullText: '呼吸系统续页。\n- 2 -',
          paragraphs: [(text: '呼吸系统续页。\n- 2 -', bboxes: [])],
        ),
        const ExtractedPageData(
          physicalPage: 5,
          fullText: '呼吸系统续页三。\n- 3 -',
          paragraphs: [(text: '呼吸系统续页三。\n- 3 -', bboxes: [])],
        ),
        const ExtractedPageData(
          physicalPage: 6,
          fullText: '呼吸系统续页四。\n- 4 -',
          paragraphs: [(text: '呼吸系统续页四。\n- 4 -', bboxes: [])],
        ),
        const ExtractedPageData(
          physicalPage: 7,
          fullText: '第三章 循环系统疾病\n第一节 概述\n循环系统总览正文。\n- 5 -',
          paragraphs: [(text: '第三章 循环系统疾病\n第一节 概述\n循环系统总览正文。\n- 5 -', bboxes: [])],
        ),
      ];

      final initial = indexer.indexExtractedPages(
        bookId: 'bk_dup_sec',
        categoryId: 'cat_default',
        title: '临床内科教程',
        pdfPath: '',
        outline: const [],
        pages: pages,
      );

      final beforeNodes = db.listTocNodes(initial.id, substantiveOnly: true);
      final ch2Before = beforeNodes.firstWhere((n) => n.title == '第二章 呼吸系统疾病');
      final ch2Sec1Before = beforeNodes.firstWhere(
        (n) => n.parentId == ch2Before.id && n.title == '第一节 概述',
      );
      // 仅核验第二章下的「第一节 概述」，第三章的「第一节 概述」保持未阅
      db.updateChapterStatus(
        chapterId: ch2Sec1Before.id,
        status: ChapterStatus.verified,
        reviewStage: 3,
      );
      db.updateChapterSummary(
        chapterId: ch2Sec1Before.id,
        keyPoints: const [
          ChapterKeyPoint(
            title: '呼吸概述要点',
            summary: '气道与肺泡气体交换基础。',
            page: 3,
          ),
        ],
        modelId: 'deepseek-cloud',
        modelLabel: 'DeepSeek',
      );

      // 重提目录
      final updated = await indexer.reextractBookToc(initial.id);
      final afterNodes = db.listTocNodes(updated.id, substantiveOnly: true);
      final ch2After = afterNodes.firstWhere((n) => n.title == '第二章 呼吸系统疾病');
      final ch3After = afterNodes.firstWhere((n) => n.title == '第三章 循环系统疾病');
      final ch2Sec1After = afterNodes.firstWhere(
        (n) => n.parentId == ch2After.id && n.title == '第一节 概述',
      );
      final ch3Sec1After = afterNodes.firstWhere(
        (n) => n.parentId == ch3After.id && n.title == '第一节 概述',
      );

      // 第二章「第一节 概述」保留核验状态与要点；第三章「第一节 概述」不受串染
      expect(ch2Sec1After.status, ChapterStatus.verified);
      expect(ch2Sec1After.reviewStage, 3);
      expect(ch2Sec1After.keyPoints, hasLength(1));
      expect(ch2Sec1After.keyPoints.first.title, '呼吸概述要点');

      expect(ch3Sec1After.status, ChapterStatus.unstudied);
      expect(ch3Sec1After.reviewStage, 0);
      expect(ch3Sec1After.keyPoints, isEmpty);
    });

    test('多页目录尾页仅剩 1 条带引导符条目（含带页眉与无页眉孤行）均能准确识别不漏提', () {
      // 场景 A：无页眉目录末页仅剩 1 条短引导符行 `索引 ........ 18`
      final pagesA = List<String>.generate(25, (i) => '正文内容第 ${i + 1} 页。\n- ${i - 2} -');
      pagesA[0] = '医学专著\n封面';
      pagesA[1] = '''目 录
第一章 绪论 ................ 1
第二章 诊断 ................ 6
第三章 治疗 ................ 12
''';
      pagesA[2] = '索引 ........ 18'; // 无页眉、仅 1 行收尾目录页（即使较短也不误判为空白或正文）
      pagesA[3] = '第一章 绪论\n开篇正文。\n- 1 -';
      pagesA[8] = '第二章 诊断\n诊断标准。\n- 6 -';
      pagesA[14] = '第三章 治疗\n治疗措施。\n- 12 -';
      pagesA[20] = '索引\n名词索引条目。\n- 18 -';

      final decisionsA = FrontMatterCleaner.classifyPages(pagesA);
      expect(FrontMatterCleaner.detectTocPages(pagesA, decisions: decisionsA), [2, 3]);
      expect(decisionsA[2].isSubstantive, isFalse);

      final resA = TocParser.build(
        bookId: 'bk_tail_single_no_header',
        outline: const [],
        pageTexts: pagesA,
        cleanDecisions: decisionsA,
      );
      expect(resA.source, TocSource.printedToc);
      expect(resA.inferredPageOffset, 3);
      expect(resA.nodes.map((n) => n.title).toList(), [
        '第一章 绪论',
        '第二章 诊断',
        '第三章 治疗',
        '索引',
      ]);
      expect(resA.nodes.last.startPage, 21); // 18 + 3

      // 场景 B：带 `目 录` 页眉的末页仅剩 1 条 `参考文献 ........ 20`
      final pagesB = List<String>.from(pagesA);
      pagesB[2] = '目 录\n参考文献 ........ 20';
      final decisionsB = FrontMatterCleaner.classifyPages(pagesB);
      expect(FrontMatterCleaner.detectTocPages(pagesB, decisions: decisionsB), [2, 3]);
      final resB = TocParser.build(
        bookId: 'bk_tail_single_with_header',
        outline: const [],
        pageTexts: pagesB,
        cleanDecisions: decisionsB,
      );
      expect(resB.nodes.map((n) => n.title).toList(), [
        '第一章 绪论',
        '第二章 诊断',
        '第三章 治疗',
        '参考文献',
      ]);
    });

    test('极端边界保护：空文档、全空白页与无任何标题的纯正文安全兜底', () {
      final emptyRes = TocParser.build(
        bookId: 'bk_empty',
        outline: const [],
        pageTexts: const [],
        cleanDecisions: const [],
      );
      expect(emptyRes.nodes, isEmpty);
      expect(emptyRes.inferredPageOffset, 0);

      final plainPages = [
        '这是一篇没有章节编号的短临床指南，主要讨论急性冠脉综合征早期抗血小板治疗策略。',
        '第二页继续讨论双联抗血小板疗程、出血风险评分以及随访监测指标。',
      ];
      final decisions = FrontMatterCleaner.classifyPages(plainPages);
      final fallbackRes = TocParser.build(
        bookId: 'bk_plain',
        outline: const [],
        pageTexts: plainPages,
        cleanDecisions: decisions,
      );
      expect(fallbackRes.source, TocSource.fallback);
      expect(fallbackRes.nodes, hasLength(1));
      expect(fallbackRes.nodes.first.title, '全文正文');
      expect(fallbackRes.nodes.first.startPage, 1);
      expect(fallbackRes.nodes.first.endPage, 2);
    });
  });
}
