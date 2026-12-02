import '../../data/models.dart';
import '../../data/pureread_db.dart';

/// 将书籍的提炼章节目录、知识点汇总与原文批注渲染为人类可直接阅读的 Markdown 笔记，
/// 同步保存在网盘 `pureread/知识点/` 目录与每本书目录内，方便用户在任意网盘 App 中直接查看。
abstract final class KnowledgeMarkdownExporter {
  /// 生成安全可读的 Markdown 文件名（保留中文书名并附加 bookId 尾缀防重名冲突）。
  static String buildReadableFileName(PureBook book) {
    final cleaned = book.title
        .trim()
        .replaceAll(RegExp(r'[\\/:*?"<>|\r\n\t]+'), '_')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    final safeTitle = cleaned.isEmpty ? '未命名资料' : cleaned;
    final truncated = safeTitle.length > 48
        ? safeTitle.substring(0, 48).trim()
        : safeTitle;
    final rawId = book.id.replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '');
    final suffix = rawId.length <= 6
        ? rawId
        : rawId.substring(rawId.length - 6);
    return suffix.isEmpty ? '$truncated.md' : '${truncated}_$suffix.md';
  }

  /// 生成整本书的章节与知识点 Markdown 文档。
  static String renderBookKnowledgeMarkdown({
    required PureReadDb db,
    required String bookId,
  }) {
    final book = db.getBook(bookId);
    if (book == null) return '';
    final cat = db.listCategories().where((c) => c.id == book.categoryId).firstOrNull;
    final nodes = db.listTocNodes(bookId, substantiveOnly: true);
    final annotations = db.listAnnotations(bookId);
    final extractedNodes = nodes.where((n) => n.keyPoints.isNotEmpty).toList();
    final totalKeyPoints = nodes.fold<int>(0, (s, n) => s + n.keyPoints.length);

    final buf = StringBuffer()
      ..writeln('# 《${book.title}》 · 章节与知识点汇总')
      ..writeln()
      ..writeln('- **所属分类**：${cat?.name ?? '专业文库'}')
      ..writeln('- **学科领域**：${book.discipline}')
      ..writeln(
        '- **作者**：${book.author.trim().isNotEmpty ? book.author.trim() : '未填写'}',
      )
      ..writeln('- **页数信息**：共 ${book.totalPages} 页（正文 ${book.substantivePages} 页）')
      ..writeln(
        '- **知识点进度**：已提炼 ${extractedNodes.length}/${nodes.length} 个章节，共 $totalKeyPoints 条知识点',
      )
      ..writeln('- **同步生成时间**：${DateTime.now().toUtc().toIso8601String()}')
      ..writeln();

    if (nodes.isEmpty) {
      buf
        ..writeln('## 章节与知识点')
        ..writeln()
        ..writeln('_本书尚未提取目录或知识点。_')
        ..writeln();
    } else {
      buf
        ..writeln('## 章节目录与提炼知识点')
        ..writeln();
      for (final node in nodes) {
        final headingPrefix = node.level <= 1 ? '###' : '####';
        final pageSpan = node.endPage > node.startPage
            ? '${book.formatPageLabel(node.startPage)} - ${book.formatPageLabel(node.endPage)}'
            : book.formatPageLabel(node.startPage);
        final statusLabel = node.effectiveStatus().label;
        buf
          ..writeln('$headingPrefix ${node.title}')
          ..writeln()
          ..writeln(
            '> 页码：$pageSpan · 状态：$statusLabel'
            '${node.summaryModelLabel.isNotEmpty ? ' · 提炼模型：${node.summaryModelLabel}' : ''}',
          )
          ..writeln();

        if (node.keyPoints.isEmpty) {
          buf
            ..writeln('_本节暂未提炼知识点。_')
            ..writeln();
        } else {
          for (var i = 0; i < node.keyPoints.length; i++) {
            final kp = node.keyPoints[i];
            final pageStr = kp.page > 0 ? book.formatPageLabel(kp.page) : '';
            final tagsStr = kp.tags.isNotEmpty
                ? ' · `${kp.tags.join('` `')}`'
                : '';
            buf.writeln(
              '${i + 1}. **${kp.title}**'
              '${pageStr.isNotEmpty ? '（$pageStr）' : ''}$tagsStr',
            );
            if (kp.summary.trim().isNotEmpty) {
              buf.writeln('   ${kp.summary.trim()}');
            }
            if (kp.quote.trim().isNotEmpty) {
              buf.writeln('   > 原文：${kp.quote.trim().replaceAll('\n', ' ')}');
            }
            buf.writeln();
          }
        }
      }
    }

    if (annotations.isNotEmpty) {
      buf
        ..writeln('## 原文批注与笔记（${annotations.length} 条）')
        ..writeln();
      for (final ann in annotations) {
        buf.writeln(
          '- **${book.formatPageLabel(ann.physicalPage)}**：${ann.note.trim()}',
        );
        if (ann.quote.trim().isNotEmpty) {
          buf.writeln('  > 摘录：${ann.quote.trim().replaceAll('\n', ' ')}');
        }
      }
      buf.writeln();
    }

    return buf.toString();
  }

  /// 网盘 `/Pure Series/PureRead/README.txt` 说明内容。
  static const String folderReadmeText = '''PureRead 多端同步资料库目录 (Pure Series/PureRead)
==============================

本目录位于 Pure 系列统一云端目录 Pure Series/PureRead 下，由 PureRead 自动创建并维护：

1. manifest.json        - 全局同步索引清单（请勿手动修改或删除）
2. workspace_state.json - 问答对话与界面外观偏好增量同步状态
3. books/               - 导入的原书 PDF 文件（≤200MB 自动上传）与目录/坐标/知识点/阅读页码/批注数据
4. 知识点/               - 自动导出的各书章节与提炼知识点 Markdown 笔记，可在网盘内直接查阅

提示：支持电脑端 PureCloud 实时中枢，以及夸克网盘、阿里云盘、Google 网盘独立直连双向同步。
''';
}
