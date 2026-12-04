import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../data/models.dart';
import '../data/pureread_db.dart';
import '../indexing/book_indexer.dart';
import 'novel_format_parser.dart';
import 'novel_toc_recognizer.dart';

/// 整本小说导入、目录重建与跨端正文自愈服务。
class NovelImporter {
  NovelImporter({
    required this.db,
    required this.booksStorageDir,
    required this.pdfIndexer,
  });

  final PureReadDb db;
  final Directory booksStorageDir;
  final BookIndexer pdfIndexer;

  /// 导入任意常见格式小说（TXT / EPUB / MOBI / AZW3 / FB2 / MD / HTML / PDF）。
  Future<({PureBook book, int chapterCount, String tocStrategyLabel})>
  importNovelFile({
    required File sourceFile,
    required String categoryId,
    LibrarySpace librarySpace = LibrarySpace.entertainment,
    String? titleOverride,
    NovelTocRuleMode tocMode = NovelTocRuleMode.auto,
    String? customRegexPattern,
    void Function(IndexingProgress progress)? onProgress,
  }) async {
    if (!await sourceFile.exists()) {
      throw FileSystemException('电子书文件不存在', sourceFile.path);
    }

    final format = BookFormat.fromFilePath(sourceFile.path);

    // 娱乐库内也支持 PDF 小说/轻小说/画册，委托现有 PDF 引擎解析目录与页码，同时归入娱乐库。
    if (format == BookFormat.pdf) {
      final pdfBook = await pdfIndexer.importAndIndexPdf(
        sourcePdf: sourceFile,
        categoryId: categoryId,
        titleOverride: titleOverride,
        discipline: librarySpace == LibrarySpace.entertainment ? '娱乐阅读' : '通用专业',
        onProgress: onProgress,
      );
      final updated = pdfBook.copyWith(
        librarySpace: librarySpace,
        format: BookFormat.pdf,
        updatedAt: DateTime.now().toUtc(),
      );
      db.upsertBook(updated);
      final tocCount = db
          .listTocNodes(updated.id, substantiveOnly: true)
          .length;
      return (
        book: updated,
        chapterCount: tocCount,
        tocStrategyLabel: 'PDF 目录识别',
      );
    }

    onProgress?.call(
      IndexingProgress(
        stage: '读取 ${format.badgeLabel} 原书',
        progress: 0.12,
        detail: p.basename(sourceFile.path),
      ),
    );
    final bytes = await sourceFile.readAsBytes();
    final digest = sha256.convert(bytes).toString();
    final bookId = 'nv_${digest.substring(0, 16)}';

    await booksStorageDir.create(recursive: true);
    final ext = format.primaryExtension;
    final targetPath = p.join(booksStorageDir.path, '$bookId.$ext');
    final targetFile = File(targetPath);
    if (!await targetFile.exists() ||
        await targetFile.length() != bytes.length) {
      final tmpFile = File('$targetPath.tmp');
      await tmpFile.writeAsBytes(bytes, flush: true);
      if (await targetFile.exists()) await targetFile.delete();
      await tmpFile.rename(targetPath);
    }

    onProgress?.call(
      IndexingProgress(
        stage: '解析正文与识别整本目录',
        progress: 0.52,
        detail: p.basenameWithoutExtension(sourceFile.path),
      ),
    );
    final fallbackTitle =
        (titleOverride != null && titleOverride.trim().isNotEmpty)
        ? titleOverride.trim()
        : p.basenameWithoutExtension(sourceFile.path);

    final parsed = NovelFormatParser.parseBytes(
      bytes: bytes,
      bookId: bookId,
      format: format,
      fallbackTitle: fallbackTitle,
      tocMode: tocMode,
      customRegexPattern: customRegexPattern,
    );

    var coverPath = '';
    if (parsed.coverBytes != null && parsed.coverBytes!.isNotEmpty) {
      final cPath = p.join(
        booksStorageDir.path,
        '${bookId}_cover.${parsed.coverExtension}',
      );
      final cTmp = File('$cPath.tmp');
      await cTmp.writeAsBytes(parsed.coverBytes!, flush: true);
      final cFile = File(cPath);
      if (await cFile.exists()) await cFile.delete();
      await cTmp.rename(cPath);
      coverPath = cPath;
    }

    onProgress?.call(
      IndexingProgress(
        stage: '写入书架与目录索引',
        progress: 0.85,
        detail: '共识别 ${parsed.chapters.length} 章',
      ),
    );

    final now = DateTime.now().toUtc();
    final existing = db.getBook(bookId);
    final firstTocId = parsed.chapters.isNotEmpty
        ? '${bookId}_ch_1'
        : (parsed.tocNodes.isNotEmpty ? parsed.tocNodes.first.id : '');

    final book = PureBook(
      id: bookId,
      categoryId: categoryId,
      title: (titleOverride != null && titleOverride.trim().isNotEmpty)
          ? titleOverride.trim()
          : parsed.title,
      author: parsed.author,
      discipline: '娱乐阅读',
      librarySpace: librarySpace,
      format: format,
      coverPath: coverPath,
      pdfPath: targetPath,
      pdfSha256: digest,
      pdfBytes: bytes.length,
      totalPages: parsed.chapters.length,
      pageOffset: 0,
      substantivePages: parsed.chapters.length,
      skippedPages: 0,
      indexedAt: now,
      createdAt: existing?.createdAt ?? now,
      updatedAt: now,
      lastReadPage: existing?.lastReadPage ?? 1,
      lastReadChapterId:
          (existing?.lastReadChapterId.isNotEmpty == true)
          ? existing!.lastReadChapterId
          : firstTocId,
      lastReadProgress: existing?.lastReadProgress ?? 0.0,
      lastReadAt: existing?.lastReadAt,
    );

    final dbChapters = parsed.chapters
        .map(
          (c) => NovelChapter(
            bookId: bookId,
            chapterIndex: c.chapterIndex,
            tocNodeId: '${bookId}_ch_${c.chapterIndex}',
            title: c.title,
            volumeTitle: c.volumeTitle,
            content: c.content,
            wordCount: c.wordCount,
            startOffset: c.startOffset,
            endOffset: c.endOffset,
            imagePaths: c.imagePaths,
          ),
        )
        .toList(growable: false);

    db.replaceNovelContent(
      book: book,
      tocNodes: parsed.tocNodes,
      chapters: dbChapters,
    );

    onProgress?.call(
      IndexingProgress(
        stage: '导入完成',
        progress: 1.0,
        detail: '${parsed.tocStrategyLabel} · 共 ${dbChapters.length} 章',
      ),
    );

    return (
      book: db.getBook(bookId) ?? book,
      chapterCount: dbChapters.length,
      tocStrategyLabel: parsed.tocStrategyLabel,
    );
  }

  /// 对已导入的流式小说按指定规则/自定义正则重新识别整本目录，保留原有分类与书名。
  Future<({PureBook book, int chapterCount, String tocStrategyLabel})>
  rebuildNovelToc({
    required String bookId,
    required NovelTocRuleMode mode,
    String? customRegexPattern,
  }) async {
    final existing = db.getBook(bookId);
    if (existing == null) {
      throw StateError('未找到该小说：$bookId');
    }
    if (existing.isPdf) {
      throw UnsupportedError('PDF 书籍请使用专业目录重提功能');
    }
    final file = File(existing.sourcePath);
    if (!await file.exists()) {
      throw FileSystemException('本地原书文件不存在，请先完成同步下载', existing.sourcePath);
    }

    final parsed = await NovelFormatParser.parseFile(
      file: file,
      bookId: bookId,
      formatOverride: existing.format,
      titleOverride: existing.title,
      tocMode: mode,
      customRegexPattern: customRegexPattern,
    );

    var coverPath = existing.coverPath;
    if ((coverPath.isEmpty || !await File(coverPath).exists()) &&
        parsed.coverBytes != null &&
        parsed.coverBytes!.isNotEmpty) {
      final cPath = p.join(
        booksStorageDir.path,
        '${bookId}_cover.${parsed.coverExtension}',
      );
      final cTmp = File('$cPath.tmp');
      await cTmp.writeAsBytes(parsed.coverBytes!, flush: true);
      final cFile = File(cPath);
      if (await cFile.exists()) await cFile.delete();
      await cTmp.rename(cPath);
      coverPath = cPath;
    }

    final now = DateTime.now().toUtc();
    final safePage = existing.lastReadPage.clamp(
      1,
      parsed.chapters.isEmpty ? 1 : parsed.chapters.length,
    );
    final updatedBook = existing.copyWith(
      author: existing.author.isNotEmpty ? existing.author : parsed.author,
      coverPath: coverPath,
      totalPages: parsed.chapters.length,
      substantivePages: parsed.chapters.length,
      indexedAt: now,
      updatedAt: now,
      lastReadPage: safePage,
      lastReadChapterId: '${bookId}_ch_$safePage',
    );

    final dbChapters = parsed.chapters
        .map(
          (c) => NovelChapter(
            bookId: bookId,
            chapterIndex: c.chapterIndex,
            tocNodeId: '${bookId}_ch_${c.chapterIndex}',
            title: c.title,
            volumeTitle: c.volumeTitle,
            content: c.content,
            wordCount: c.wordCount,
            startOffset: c.startOffset,
            endOffset: c.endOffset,
            imagePaths: c.imagePaths,
          ),
        )
        .toList(growable: false);

    db.replaceNovelContent(
      book: updatedBook,
      tocNodes: parsed.tocNodes,
      chapters: dbChapters,
    );

    return (
      book: db.getBook(bookId) ?? updatedBook,
      chapterCount: dbChapters.length,
      tocStrategyLabel: parsed.tocStrategyLabel,
    );
  }

  /// 若跨端同步拉取了小说元信息与原书文件，但本机尚未缓存 `novel_chapters`，则自动毫秒级解析重建。
  Future<bool> ensureNovelChaptersLoaded(String bookId) async {
    final book = db.getBook(bookId);
    if (book == null || book.isPdf) return false;
    if (db.hasNovelChapters(bookId)) return true;
    if (book.sourcePath.trim().isEmpty) return false;
    final file = File(book.sourcePath);
    if (!await file.exists()) return false;
    await rebuildNovelToc(bookId: bookId, mode: NovelTocRuleMode.auto);
    return db.hasNovelChapters(bookId);
  }
}
