import 'dart:convert';

import 'package:flutter/foundation.dart';

/// 阅读库空间隔离：专业知识阅读库 vs 娱乐小说阅读库。
enum LibrarySpace {
  professional('professional', '专业阅读', '专业'),
  entertainment('entertainment', '娱乐阅读', '娱乐');

  const LibrarySpace(this.code, this.label, this.shortLabel);

  final String code;
  final String label;
  final String shortLabel;

  static LibrarySpace fromCode(String? code) {
    final normalized = (code ?? '').trim().toLowerCase();
    for (final s in values) {
      if (s.code == normalized) return s;
    }
    return LibrarySpace.professional;
  }
}

/// 电子书与小说文件格式支持（涵盖全部常见小说/电子书格式与专业 PDF）。
enum BookFormat {
  pdf('pdf', 'PDF', 'pdf', ['pdf']),
  txt('txt', 'TXT', 'txt', ['txt', 'text']),
  epub('epub', 'EPUB', 'epub', ['epub']),
  mobi('mobi', 'MOBI', 'mobi', ['mobi', 'prc']),
  azw3('azw3', 'AZW3', 'azw3', ['azw3', 'azw', 'kf8']),
  fb2('fb2', 'FB2', 'fb2', ['fb2']),
  markdown('markdown', 'MD', 'md', ['md', 'markdown']),
  html('html', 'HTML', 'html', ['html', 'htm', 'xhtml']);

  const BookFormat(
    this.code,
    this.badgeLabel,
    this.primaryExtension,
    this.extensions,
  );

  final String code;
  final String badgeLabel;
  final String primaryExtension;
  final List<String> extensions;

  bool get isPdf => this == BookFormat.pdf;
  bool get isReflowable => this != BookFormat.pdf;

  static const List<String> allNovelFileExtensions = [
    'txt',
    'epub',
    'mobi',
    'azw3',
    'azw',
    'prc',
    'kf8',
    'fb2',
    'md',
    'markdown',
    'html',
    'htm',
    'pdf',
  ];

  static BookFormat fromCode(String? code, {String? fallbackPath}) {
    final clean = (code ?? '').trim().toLowerCase();
    if (clean.isNotEmpty) {
      for (final f in values) {
        if (f.code == clean || f.extensions.contains(clean)) return f;
      }
    }
    if (fallbackPath != null && fallbackPath.trim().isNotEmpty) {
      return fromFilePath(fallbackPath);
    }
    return BookFormat.pdf;
  }

  static BookFormat fromFilePath(String path) {
    final lower = path.trim().toLowerCase();
    final dot = lower.lastIndexOf('.');
    if (dot < 0 || dot + 1 >= lower.length) return BookFormat.pdf;
    final ext = lower.substring(dot + 1);
    for (final f in values) {
      if (f.extensions.contains(ext)) return f;
    }
    return BookFormat.pdf;
  }
}

/// 流式小说阅读器纸面主题。
enum NovelReaderTheme {
  system('system', '跟随系统'),
  paperWhite('paper_white', '素白'),
  warmPaper('warm_paper', '护眼纸'),
  deepNight('deep_night', '深夜墨');

  const NovelReaderTheme(this.code, this.label);
  final String code;
  final String label;

  static NovelReaderTheme fromCode(String? code) {
    for (final t in values) {
      if (t.code == code) return t;
    }
    return NovelReaderTheme.system;
  }
}

/// 流式小说阅读器翻页模式。
enum NovelPageTurnMode {
  paged('paged', '仿真'),
  slide('slide', '平移'),
  scroll('scroll', '滚动');

  const NovelPageTurnMode(this.code, this.label);
  final String code;
  final String label;

  static NovelPageTurnMode fromCode(String? code) {
    for (final m in values) {
      if (m.code == code) return m;
    }
    return NovelPageTurnMode.paged;
  }
}

/// 流式小说本地阅读排版偏好（单机持久化，极简实用）。
@immutable
class NovelReaderPrefs {
  const NovelReaderPrefs({
    this.fontSize = 18.0,
    this.lineHeight = 1.75,
    this.horizontalPadding = 22.0,
    this.paragraphSpacing = 14.0,
    this.theme = NovelReaderTheme.system,
    this.pageTurnMode = NovelPageTurnMode.paged,
  });

  final double fontSize;
  final double lineHeight;
  final double horizontalPadding;
  final double paragraphSpacing;
  final NovelReaderTheme theme;
  final NovelPageTurnMode pageTurnMode;

  NovelReaderPrefs copyWith({
    double? fontSize,
    double? lineHeight,
    double? horizontalPadding,
    double? paragraphSpacing,
    NovelReaderTheme? theme,
    NovelPageTurnMode? pageTurnMode,
  }) => NovelReaderPrefs(
    fontSize: (fontSize ?? this.fontSize).clamp(13.0, 28.0),
    lineHeight: (lineHeight ?? this.lineHeight).clamp(1.3, 2.4),
    horizontalPadding: (horizontalPadding ?? this.horizontalPadding).clamp(
      12.0,
      48.0,
    ),
    paragraphSpacing: (paragraphSpacing ?? this.paragraphSpacing).clamp(
      6.0,
      28.0,
    ),
    theme: theme ?? this.theme,
    pageTurnMode: pageTurnMode ?? this.pageTurnMode,
  );

  Map<String, dynamic> toJson() => {
    'fontSize': fontSize,
    'lineHeight': lineHeight,
    'horizontalPadding': horizontalPadding,
    'paragraphSpacing': paragraphSpacing,
    'theme': theme.code,
    'pageTurnMode': pageTurnMode.code,
  };

  factory NovelReaderPrefs.fromJson(Map<String, dynamic>? m) {
    if (m == null) return const NovelReaderPrefs();
    return NovelReaderPrefs(
      fontSize: ((m['fontSize'] as num?)?.toDouble() ?? 18.0).clamp(13.0, 28.0),
      lineHeight: ((m['lineHeight'] as num?)?.toDouble() ?? 1.75).clamp(
        1.3,
        2.4,
      ),
      horizontalPadding: ((m['horizontalPadding'] as num?)?.toDouble() ?? 22.0)
          .clamp(12.0, 48.0),
      paragraphSpacing: ((m['paragraphSpacing'] as num?)?.toDouble() ?? 14.0)
          .clamp(6.0, 28.0),
      theme: NovelReaderTheme.fromCode('${m['theme'] ?? ''}'),
      pageTurnMode: NovelPageTurnMode.fromCode('${m['pageTurnMode'] ?? ''}'),
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is NovelReaderPrefs &&
          runtimeType == other.runtimeType &&
          fontSize == other.fontSize &&
          lineHeight == other.lineHeight &&
          horizontalPadding == other.horizontalPadding &&
          paragraphSpacing == other.paragraphSpacing &&
          theme == other.theme &&
          pageTurnMode == other.pageTurnMode;

  @override
  int get hashCode => Object.hash(
    fontSize,
    lineHeight,
    horizontalPadding,
    paragraphSpacing,
    theme,
    pageTurnMode,
  );
}

/// 流式小说单章正文存储记录（与专业库 FTS5 索引彻底物理隔离，百万字整本小说毫秒加载）。
@immutable
class NovelChapter {
  const NovelChapter({
    required this.bookId,
    required this.chapterIndex,
    required this.tocNodeId,
    required this.title,
    this.volumeTitle = '',
    required this.content,
    this.wordCount = 0,
    this.startOffset = 0,
    this.endOffset = 0,
    this.imagePaths = const [],
  });

  final String bookId;

  /// 1-based 章节序号（与 `TocNode.startPage` 与 `PureBook.lastReadPage` 一一对应）。
  final int chapterIndex;
  final String tocNodeId;
  final String title;
  final String volumeTitle;
  final String content;
  final int wordCount;
  final int startOffset;
  final int endOffset;
  final List<String> imagePaths;

  Map<String, dynamic> toMap() => {
    'bookId': bookId,
    'chapterIndex': chapterIndex,
    'tocNodeId': tocNodeId,
    'title': title,
    'volumeTitle': volumeTitle,
    'content': content,
    'wordCount': wordCount,
    'startOffset': startOffset,
    'endOffset': endOffset,
    'imagePaths': imagePaths,
  };

  factory NovelChapter.fromMap(Map<String, Object?> map) {
    var imgs = const <String>[];
    final rawImgs = map['image_paths_json'] ?? map['imagePaths'];
    if (rawImgs is String && rawImgs.trim().isNotEmpty) {
      try {
        final decoded = jsonDecode(rawImgs);
        if (decoded is List) {
          imgs = decoded.map((e) => '$e').where((s) => s.isNotEmpty).toList();
        }
      } catch (_) {}
    } else if (rawImgs is List) {
      imgs = rawImgs.map((e) => '$e').where((s) => s.isNotEmpty).toList();
    }
    return NovelChapter(
      bookId: '${map['book_id'] ?? map['bookId'] ?? ''}',
      chapterIndex:
          ((map['chapter_index'] ?? map['chapterIndex']) as num?)?.toInt() ?? 1,
      tocNodeId: '${map['toc_node_id'] ?? map['tocNodeId'] ?? ''}',
      title: '${map['title'] ?? ''}',
      volumeTitle: '${map['volume_title'] ?? map['volumeTitle'] ?? ''}',
      content: '${map['content'] ?? ''}',
      wordCount: ((map['word_count'] ?? map['wordCount']) as num?)?.toInt() ?? 0,
      startOffset:
          ((map['start_offset'] ?? map['startOffset']) as num?)?.toInt() ?? 0,
      endOffset: ((map['end_offset'] ?? map['endOffset']) as num?)?.toInt() ?? 0,
      imagePaths: imgs,
    );
  }
}

/// Academic study verification status — strictly rigorous, zero gamification.
enum ChapterStatus {
  unstudied('unstudied', '未阅'),
  needsReview('needs_review', '待复核'),
  verified('verified', '已核验'),
  dueReview('due_review', '到期复核');

  const ChapterStatus(this.code, this.label);

  final String code;
  final String label;

  static ChapterStatus fromCode(String? code) {
    for (final s in values) {
      if (s.code == code) return s;
    }
    return ChapterStatus.unstudied;
  }
}

/// Fast-track FTS5 quick filter chip types.
enum SearchFilterKind {
  all('all', '全部'),
  dosage('dosage', '剂量'),
  contraindication('contraindication', '禁忌'),
  table('table', '表格');

  const SearchFilterKind(this.code, this.label);

  final String code;
  final String label;
}

/// Normalized bounding box inside a PDF page (`0.0..1.0`, top-left origin).
@immutable
class NormalizedBBox {
  const NormalizedBBox({
    required this.left,
    required this.top,
    required this.right,
    required this.bottom,
  });

  final double left;
  final double top;
  final double right;
  final double bottom;

  double get width => (right - left).clamp(0.0, 1.0);
  double get height => (bottom - top).clamp(0.0, 1.0);

  List<double> toList() => [
    double.parse(left.toStringAsFixed(4)),
    double.parse(top.toStringAsFixed(4)),
    double.parse(right.toStringAsFixed(4)),
    double.parse(bottom.toStringAsFixed(4)),
  ];

  static NormalizedBBox? fromDynamic(Object? raw) {
    if (raw is List && raw.length >= 4) {
      final l = (raw[0] as num?)?.toDouble() ?? 0.0;
      final t = (raw[1] as num?)?.toDouble() ?? 0.0;
      final r = (raw[2] as num?)?.toDouble() ?? 0.0;
      final b = (raw[3] as num?)?.toDouble() ?? 0.0;
      if (r <= l || b <= t) return null;
      return NormalizedBBox(
        left: l.clamp(0.0, 1.0),
        top: t.clamp(0.0, 1.0),
        right: r.clamp(0.0, 1.0),
        bottom: b.clamp(0.0, 1.0),
      );
    }
    return null;
  }

  static List<NormalizedBBox> decodeList(String? jsonStr) {
    if (jsonStr == null || jsonStr.trim().isEmpty) return const [];
    try {
      final decoded = jsonDecode(jsonStr);
      if (decoded is! List) return const [];
      return decoded
          .map(fromDynamic)
          .whereType<NormalizedBBox>()
          .toList(growable: false);
    } catch (_) {
      return const [];
    }
  }

  static String encodeList(List<NormalizedBBox> boxes) =>
      jsonEncode(boxes.map((b) => b.toList()).toList());
}

@immutable
class LibraryCategory {
  const LibraryCategory({
    required this.id,
    required this.name,
    this.discipline = '通用学术',
    this.librarySpace = LibrarySpace.professional,
    this.sortOrder = 0,
    required this.createdAt,
  });

  final String id;
  final String name;
  final String discipline;
  final LibrarySpace librarySpace;
  final int sortOrder;
  final DateTime createdAt;

  Map<String, dynamic> toMap() => {
    'id': id,
    'name': name,
    'discipline': discipline,
    if (librarySpace != LibrarySpace.professional)
      'librarySpace': librarySpace.code,
    'sortOrder': sortOrder,
    'createdAt': createdAt.toIso8601String(),
  };

  factory LibraryCategory.fromMap(Map<String, Object?> map) => LibraryCategory(
    id: '${map['id'] ?? ''}',
    name: '${map['name'] ?? ''}',
    discipline: '${map['discipline'] ?? '通用学术'}',
    librarySpace: LibrarySpace.fromCode(
      '${map['library_space'] ?? map['librarySpace'] ?? ''}',
    ),
    sortOrder: ((map['sort_order'] ?? map['sortOrder']) as num?)?.toInt() ?? 0,
    createdAt: DateTime.tryParse('${map['created_at'] ?? map['createdAt'] ?? ''}') ??
        DateTime.now().toUtc(),
  );
}

@immutable
class PureBook {
  const PureBook({
    required this.id,
    required this.categoryId,
    required this.title,
    this.author = '',
    this.discipline = '通用学术',
    this.librarySpace = LibrarySpace.professional,
    this.format = BookFormat.pdf,
    this.coverPath = '',
    required this.pdfPath,
    this.pdfSha256 = '',
    this.pdfBytes = 0,
    this.totalPages = 0,
    this.pageOffset = 0,
    this.substantivePages = 0,
    this.skippedPages = 0,
    this.indexedAt,
    required this.createdAt,
    required this.updatedAt,
    this.lastReadPage = 1,
    this.lastReadChapterId = '',
    this.lastReadProgress = 0.0,
    this.lastReadAt,
  });

  final String id;
  final String categoryId;
  final String title;
  final String author;
  final String discipline;
  final LibrarySpace librarySpace;
  final BookFormat format;
  final String coverPath;
  final String pdfPath;
  final String pdfSha256;
  final int pdfBytes;
  final int totalPages;

  /// `logicalPage = physicalPage - pageOffset`.
  final int pageOffset;
  final int substantivePages;
  final int skippedPages;
  final DateTime? indexedAt;
  final DateTime createdAt;
  final DateTime updatedAt;
  final int lastReadPage;
  final String lastReadChapterId;

  /// 流式小说的章内阅读进度比例（`0.0..1.0`）；PDF 书本默认 0.0。
  final double lastReadProgress;
  final DateTime? lastReadAt;

  String get sourcePath => pdfPath;
  bool get isPdf => format.isPdf;
  bool get isReflowable => format.isReflowable;
  bool get isEntertainment => librarySpace == LibrarySpace.entertainment;
  bool get isProfessional => librarySpace == LibrarySpace.professional;

  /// 远端网盘/PureCloud 中该书的原文件名（PDF 保持 `book.pdf` 100% 兼容既有契约）。
  String get remoteSourceFileName =>
      format == BookFormat.pdf ? 'book.pdf' : 'book.${format.primaryExtension}';

  int toLogicalPage(int physicalPage) => physicalPage - pageOffset;

  String formatPageLabel(int physicalPage) {
    if (isReflowable) {
      return '第 $physicalPage 章';
    }
    final logical = toLogicalPage(physicalPage);
    if (pageOffset == 0 || logical <= 0) {
      return 'P.$physicalPage';
    }
    return 'P.$logical (物理 $physicalPage)';
  }

  /// 全书综合阅读进度百分比（0.0..1.0）。
  double get overallProgressRatio {
    if (totalPages <= 0) return 0.0;
    if (isReflowable) {
      final idx = (lastReadPage - 1).clamp(0, totalPages - 1);
      final inChapter = lastReadProgress.clamp(0.0, 1.0);
      return ((idx + inChapter) / totalPages).clamp(0.0, 1.0);
    }
    return (lastReadPage / totalPages).clamp(0.0, 1.0);
  }

  PureBook copyWith({
    String? categoryId,
    String? title,
    String? author,
    String? discipline,
    LibrarySpace? librarySpace,
    BookFormat? format,
    String? coverPath,
    String? pdfPath,
    String? pdfSha256,
    int? pdfBytes,
    int? totalPages,
    int? pageOffset,
    int? substantivePages,
    int? skippedPages,
    DateTime? indexedAt,
    DateTime? createdAt,
    DateTime? updatedAt,
    int? lastReadPage,
    String? lastReadChapterId,
    double? lastReadProgress,
    DateTime? lastReadAt,
  }) => PureBook(
    id: id,
    categoryId: categoryId ?? this.categoryId,
    title: title ?? this.title,
    author: author ?? this.author,
    discipline: discipline ?? this.discipline,
    librarySpace: librarySpace ?? this.librarySpace,
    format: format ?? this.format,
    coverPath: coverPath ?? this.coverPath,
    pdfPath: pdfPath ?? this.pdfPath,
    pdfSha256: pdfSha256 ?? this.pdfSha256,
    pdfBytes: pdfBytes ?? this.pdfBytes,
    totalPages: totalPages ?? this.totalPages,
    pageOffset: pageOffset ?? this.pageOffset,
    substantivePages: substantivePages ?? this.substantivePages,
    skippedPages: skippedPages ?? this.skippedPages,
    indexedAt: indexedAt ?? this.indexedAt,
    createdAt: createdAt ?? this.createdAt,
    updatedAt: updatedAt ?? this.updatedAt,
    lastReadPage: lastReadPage ?? this.lastReadPage,
    lastReadChapterId: lastReadChapterId ?? this.lastReadChapterId,
    lastReadProgress: lastReadProgress ?? this.lastReadProgress,
    lastReadAt: lastReadAt ?? this.lastReadAt,
  );

  Map<String, dynamic> toMap() => {
    'id': id,
    'categoryId': categoryId,
    'title': title,
    'author': author,
    'discipline': discipline,
    if (librarySpace != LibrarySpace.professional)
      'librarySpace': librarySpace.code,
    if (format != BookFormat.pdf) 'bookFormat': format.code,
    if (coverPath.isNotEmpty) 'coverPath': coverPath,
    'pdfPath': pdfPath,
    'pdfSha256': pdfSha256,
    'pdfBytes': pdfBytes,
    'totalPages': totalPages,
    'pageOffset': pageOffset,
    'substantivePages': substantivePages,
    'skippedPages': skippedPages,
    'indexedAt': indexedAt?.toIso8601String(),
    'createdAt': createdAt.toIso8601String(),
    'updatedAt': updatedAt.toIso8601String(),
    'lastReadPage': lastReadPage,
    'lastReadChapterId': lastReadChapterId,
    if (lastReadProgress > 0) 'lastReadProgress': lastReadProgress,
    'lastReadAt': lastReadAt?.toIso8601String(),
  };

  factory PureBook.fromMap(Map<String, Object?> map) {
    final rawReadPage =
        ((map['last_read_page'] ?? map['lastReadPage']) as num?)?.toInt() ?? 1;
    final rawPath = '${map['pdf_path'] ?? map['pdfPath'] ?? ''}';
    final rawFmt = '${map['book_format'] ?? map['bookFormat'] ?? ''}';
    final rawProgress =
        ((map['last_read_progress'] ?? map['lastReadProgress']) as num?)
            ?.toDouble() ??
        0.0;
    return PureBook(
      id: '${map['id'] ?? ''}',
      categoryId: '${map['category_id'] ?? map['categoryId'] ?? ''}',
      title: '${map['title'] ?? ''}',
      author: '${map['author'] ?? ''}',
      discipline: '${map['discipline'] ?? '通用学术'}',
      librarySpace: LibrarySpace.fromCode(
        '${map['library_space'] ?? map['librarySpace'] ?? ''}',
      ),
      format: BookFormat.fromCode(rawFmt, fallbackPath: rawPath),
      coverPath: '${map['cover_path'] ?? map['coverPath'] ?? ''}',
      pdfPath: rawPath,
      pdfSha256: '${map['pdf_sha256'] ?? map['pdfSha256'] ?? ''}',
      pdfBytes: ((map['pdf_bytes'] ?? map['pdfBytes']) as num?)?.toInt() ?? 0,
      totalPages:
          ((map['total_pages'] ?? map['totalPages']) as num?)?.toInt() ?? 0,
      pageOffset:
          ((map['page_offset'] ?? map['pageOffset']) as num?)?.toInt() ?? 0,
      substantivePages:
          ((map['substantive_pages'] ?? map['substantivePages']) as num?)
              ?.toInt() ??
          0,
      skippedPages:
          ((map['skipped_pages'] ?? map['skippedPages']) as num?)?.toInt() ?? 0,
      indexedAt: DateTime.tryParse(
        '${map['indexed_at'] ?? map['indexedAt'] ?? ''}',
      ),
      createdAt:
          DateTime.tryParse('${map['created_at'] ?? map['createdAt'] ?? ''}') ??
          DateTime.now().toUtc(),
      updatedAt:
          DateTime.tryParse('${map['updated_at'] ?? map['updatedAt'] ?? ''}') ??
          DateTime.now().toUtc(),
      lastReadPage: rawReadPage < 1 ? 1 : rawReadPage,
      lastReadChapterId:
          '${map['last_read_chapter_id'] ?? map['lastReadChapterId'] ?? ''}',
      lastReadProgress: rawProgress.isFinite
          ? rawProgress.clamp(0.0, 1.0)
          : 0.0,
      lastReadAt: DateTime.tryParse(
        '${map['last_read_at'] ?? map['lastReadAt'] ?? ''}',
      ),
    );
  }
}

/// 宽容解析模型 JSON 中可能返回为字符串、浮点或带页码前缀（如 `"P.12"`、`"物理P.18"`、`"12-14"`）的整数字段，
/// 彻底避免小模型或云端模型字段类型轻微偏移导致整章提炼/测验抛出 `TypeError`。
int parseFlexibleInt(Object? raw, {int fallback = 1}) {
  if (raw is int) return raw;
  if (raw is num) return raw.round();
  if (raw is String) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return fallback;
    final direct = int.tryParse(trimmed);
    if (direct != null) return direct;
    final asDouble = double.tryParse(trimmed);
    if (asDouble != null && asDouble.isFinite) return asDouble.round();
    final match = RegExp(r'-?\d+').firstMatch(trimmed);
    if (match != null) {
      final parsed = int.tryParse(match.group(0)!);
      if (parsed != null) return parsed;
    }
  }
  return fallback;
}

/// 宽容解析选择题答案下标（兼容 `0..3`、`int`/`String` 以及 `"A"/"B"/"C"/"D"`）。
int parseFlexibleAnswerIndex(Object? raw, {int fallback = 0}) {
  if (raw is int) return raw;
  if (raw is num) return raw.round();
  if (raw is String) {
    final trimmed = raw.trim().toUpperCase();
    if (trimmed.isEmpty) return fallback;
    final direct = int.tryParse(trimmed);
    if (direct != null) return direct;
    final letterMatch = RegExp(r'^[（(\[]?([A-D])[）)\]\.、:：\s]?').firstMatch(trimmed);
    if (letterMatch != null) {
      return switch (letterMatch.group(1)) {
        'A' => 0,
        'B' => 1,
        'C' => 2,
        'D' => 3,
        _ => fallback,
      };
    }
  }
  return fallback;
}

@immutable
class ChapterKeyPoint {
  const ChapterKeyPoint({
    required this.title,
    required this.summary,
    required this.page,
    this.quote = '',
    this.tags = const [],
  });

  final String title;
  final String summary;
  final int page;
  final String quote;
  final List<String> tags;

  Map<String, dynamic> toJson() => {
    'title': title,
    'summary': summary,
    'page': page,
    'quote': quote,
    'tags': tags,
  };

  factory ChapterKeyPoint.fromJson(Map<String, dynamic> map) => ChapterKeyPoint(
    title: '${map['title'] ?? ''}'.trim(),
    summary: '${map['summary'] ?? ''}'.trim(),
    page: parseFlexibleInt(map['page'], fallback: 1),
    quote: '${map['quote'] ?? map['source_text'] ?? ''}'.trim(),
    tags: (map['tags'] is List)
        ? (map['tags'] as List)
            .map((e) => '$e'.trim())
            .where((e) => e.isNotEmpty)
            .toList()
        : const [],
  );
}

@immutable
class TocNode {
  const TocNode({
    required this.id,
    required this.bookId,
    this.parentId = '',
    required this.title,
    this.level = 1,
    required this.startPage,
    required this.endPage,
    this.sortOrder = 0,
    this.isSubstantive = true,
    this.status = ChapterStatus.unstudied,
    this.manualStatusOverride = false,
    this.nextReviewAt,
    this.reviewStage = 0,
    this.keyPoints = const [],
    this.summaryModelId = '',
    this.summaryModelLabel = '',
    this.summaryUpdatedAt,
  });

  final String id;
  final String bookId;
  final String parentId;
  final String title;
  final int level;
  final int startPage;
  final int endPage;
  final int sortOrder;
  final bool isSubstantive;
  final ChapterStatus status;
  final bool manualStatusOverride;
  final DateTime? nextReviewAt;
  final int reviewStage;
  final List<ChapterKeyPoint> keyPoints;
  final String summaryModelId;
  final String summaryModelLabel;
  final DateTime? summaryUpdatedAt;

  ChapterStatus effectiveStatus([DateTime? now]) {
    final clock = now ?? DateTime.now().toUtc();
    if (status == ChapterStatus.verified &&
        nextReviewAt != null &&
        !clock.isBefore(nextReviewAt!)) {
      return ChapterStatus.dueReview;
    }
    return status;
  }

  Map<String, dynamic> toMap() => {
    'id': id,
    'bookId': bookId,
    'parentId': parentId,
    'title': title,
    'level': level,
    'startPage': startPage,
    'endPage': endPage,
    'sortOrder': sortOrder,
    'isSubstantive': isSubstantive,
    'status': status.code,
    'manualStatusOverride': manualStatusOverride,
    'nextReviewAt': nextReviewAt?.toIso8601String(),
    'reviewStage': reviewStage,
    'keyPoints': keyPoints.map((e) => e.toJson()).toList(),
    'summaryModelId': summaryModelId,
    'summaryModelLabel': summaryModelLabel,
    'summaryUpdatedAt': summaryUpdatedAt?.toIso8601String(),
  };

  factory TocNode.fromMap(Map<String, Object?> map) {
    final rawSummary = map['summary_json'] ?? map['keyPoints'];
    var pts = <ChapterKeyPoint>[];
    if (rawSummary is String && rawSummary.trim().isNotEmpty) {
      try {
        final decoded = jsonDecode(rawSummary);
        if (decoded is List) {
          pts = decoded
              .whereType<Map>()
              .map((m) => ChapterKeyPoint.fromJson(Map<String, dynamic>.from(m)))
              .toList();
        }
      } catch (_) {}
    } else if (rawSummary is List) {
      pts = rawSummary
          .whereType<Map>()
          .map((m) => ChapterKeyPoint.fromJson(Map<String, dynamic>.from(m)))
          .toList();
    }
    return TocNode(
      id: '${map['id'] ?? ''}',
      bookId: '${map['book_id'] ?? map['bookId'] ?? ''}',
      parentId: '${map['parent_id'] ?? map['parentId'] ?? ''}',
      title: '${map['title'] ?? ''}',
      level: ((map['level']) as num?)?.toInt() ?? 1,
      startPage: ((map['start_page'] ?? map['startPage']) as num?)?.toInt() ?? 1,
      endPage: ((map['end_page'] ?? map['endPage']) as num?)?.toInt() ?? 1,
      sortOrder: ((map['sort_order'] ?? map['sortOrder']) as num?)?.toInt() ?? 0,
      isSubstantive: (map['is_substantive'] ?? map['isSubstantive'] ?? 1) != 0 &&
          (map['is_substantive'] ?? map['isSubstantive'] ?? true) != false,
      status: ChapterStatus.fromCode('${map['status'] ?? 'unstudied'}'),
      manualStatusOverride:
          (map['manual_status_override'] ?? map['manualStatusOverride'] ?? 0) == 1 ||
          (map['manual_status_override'] ?? map['manualStatusOverride']) == true,
      nextReviewAt:
          DateTime.tryParse('${map['next_review_at'] ?? map['nextReviewAt'] ?? ''}'),
      reviewStage:
          ((map['review_stage'] ?? map['reviewStage']) as num?)?.toInt() ?? 0,
      keyPoints: pts,
      summaryModelId: '${map['summary_model_id'] ?? map['summaryModelId'] ?? ''}',
      summaryModelLabel:
          '${map['summary_model_label'] ?? map['summaryModelLabel'] ?? ''}',
      summaryUpdatedAt: DateTime.tryParse(
        '${map['summary_updated_at'] ?? map['summaryUpdatedAt'] ?? ''}',
      ),
    );
  }
}

@immutable
class ParagraphRecord {
  const ParagraphRecord({
    required this.id,
    required this.bookId,
    required this.chapterId,
    required this.physicalPage,
    required this.logicalPage,
    required this.paraIndex,
    required this.text,
    this.bboxes = const [],
    this.tags = const [],
    this.isSubstantive = true,
    this.headingPath = '',
  });

  final String id;
  final String bookId;
  final String chapterId;
  final int physicalPage;
  final int logicalPage;
  final int paraIndex;
  final String text;
  final List<NormalizedBBox> bboxes;
  final List<String> tags;
  final bool isSubstantive;
  final String headingPath;

  Map<String, dynamic> toMap() => {
    'id': id,
    'bookId': bookId,
    'chapterId': chapterId,
    'physicalPage': physicalPage,
    'logicalPage': logicalPage,
    'paraIndex': paraIndex,
    'text': text,
    'bboxes': bboxes.map((b) => b.toList()).toList(),
    'tags': tags,
    'isSubstantive': isSubstantive,
    'headingPath': headingPath,
  };

  factory ParagraphRecord.fromMap(Map<String, Object?> map) {
    final rawTags = map['tags'];
    List<String> tagList = const [];
    if (rawTags is String && rawTags.trim().isNotEmpty) {
      tagList = rawTags.split(',').map((e) => e.trim()).where((e) => e.isNotEmpty).toList();
    } else if (rawTags is List) {
      tagList = rawTags.map((e) => '$e'.trim()).where((e) => e.isNotEmpty).toList();
    }
    final rawBoxes = map['bboxes_json'] ?? map['bboxes'];
    final boxes = rawBoxes is String
        ? NormalizedBBox.decodeList(rawBoxes)
        : (rawBoxes is List
              ? rawBoxes
                    .map(NormalizedBBox.fromDynamic)
                    .whereType<NormalizedBBox>()
                    .toList()
              : const <NormalizedBBox>[]);
    return ParagraphRecord(
      id: '${map['id'] ?? ''}',
      bookId: '${map['book_id'] ?? map['bookId'] ?? ''}',
      chapterId: '${map['chapter_id'] ?? map['chapterId'] ?? ''}',
      physicalPage:
          ((map['physical_page'] ?? map['physicalPage']) as num?)?.toInt() ?? 1,
      logicalPage:
          ((map['logical_page'] ?? map['logicalPage']) as num?)?.toInt() ?? 1,
      paraIndex: ((map['para_index'] ?? map['paraIndex']) as num?)?.toInt() ?? 0,
      text: '${map['text'] ?? ''}',
      bboxes: boxes,
      tags: tagList,
      isSubstantive: (map['is_substantive'] ?? map['isSubstantive'] ?? 1) != 0 &&
          (map['is_substantive'] ?? map['isSubstantive'] ?? true) != false,
      headingPath: '${map['heading_path'] ?? map['headingPath'] ?? ''}',
    );
  }
}

@immutable
class SearchHit {
  const SearchHit({
    required this.paragraph,
    required this.bookTitle,
    required this.bookPdfPath,
    required this.discipline,
    required this.chapterTitle,
    required this.pageOffset,
    required this.score,
    required this.matchedTerms,
  });

  final ParagraphRecord paragraph;
  final String bookTitle;
  final String bookPdfPath;
  final String discipline;
  final String chapterTitle;
  final int pageOffset;
  final double score;
  final List<String> matchedTerms;

  int get displayPage =>
      paragraph.logicalPage > 0 ? paragraph.logicalPage : paragraph.physicalPage;

  String get locationLabel =>
      '[$bookTitle · ${chapterTitle.isNotEmpty ? chapterTitle : '正文'} · P.$displayPage]';
}

@immutable
class SearchResultBundle {
  const SearchResultBundle({
    required this.query,
    required this.hits,
    required this.elapsedMicros,
  });

  final String query;
  final List<SearchHit> hits;
  final int elapsedMicros;

  double get elapsedMs => elapsedMicros / 1000.0;
}

@immutable
class BookAnnotation {
  const BookAnnotation({
    required this.id,
    required this.bookId,
    required this.chapterId,
    required this.physicalPage,
    required this.logicalPage,
    this.paragraphId = '',
    this.quote = '',
    required this.note,
    this.bboxes = const [],
    required this.createdAt,
    required this.updatedAt,
  });

  final String id;
  final String bookId;
  final String chapterId;
  final int physicalPage;
  final int logicalPage;
  final String paragraphId;
  final String quote;
  final String note;
  final List<NormalizedBBox> bboxes;
  final DateTime createdAt;
  final DateTime updatedAt;

  Map<String, dynamic> toMap() => {
    'id': id,
    'bookId': bookId,
    'chapterId': chapterId,
    'physicalPage': physicalPage,
    'logicalPage': logicalPage,
    'paragraphId': paragraphId,
    'quote': quote,
    'note': note,
    'bboxes': bboxes.map((b) => b.toList()).toList(),
    'createdAt': createdAt.toIso8601String(),
    'updatedAt': updatedAt.toIso8601String(),
  };

  factory BookAnnotation.fromMap(Map<String, Object?> map) {
    final rawBoxes = map['bbox_json'] ?? map['bboxes'];
    final boxes = rawBoxes is String
        ? NormalizedBBox.decodeList(rawBoxes)
        : (rawBoxes is List
              ? rawBoxes
                    .map(NormalizedBBox.fromDynamic)
                    .whereType<NormalizedBBox>()
                    .toList()
              : const <NormalizedBBox>[]);
    return BookAnnotation(
      id: '${map['id'] ?? ''}',
      bookId: '${map['book_id'] ?? map['bookId'] ?? ''}',
      chapterId: '${map['chapter_id'] ?? map['chapterId'] ?? ''}',
      physicalPage:
          ((map['physical_page'] ?? map['physicalPage']) as num?)?.toInt() ?? 1,
      logicalPage:
          ((map['logical_page'] ?? map['logicalPage']) as num?)?.toInt() ?? 1,
      paragraphId: '${map['paragraph_id'] ?? map['paragraphId'] ?? ''}',
      quote: '${map['quote'] ?? ''}',
      note: '${map['note'] ?? ''}',
      bboxes: boxes,
      createdAt:
          DateTime.tryParse('${map['created_at'] ?? map['createdAt'] ?? ''}') ??
          DateTime.now().toUtc(),
      updatedAt:
          DateTime.tryParse('${map['updated_at'] ?? map['updatedAt'] ?? ''}') ??
          DateTime.now().toUtc(),
    );
  }
}

/// 知识点文本的荧光标记与精读批注记录（支持划选精准多色荧光高亮 + 独立或附带批注）。
@immutable
class KnowledgePointMark {
  const KnowledgePointMark({
    required this.id,
    required this.bookId,
    required this.chapterId,
    required this.kpKey,
    this.targetField = 'summary',
    this.startOffset = -1,
    this.endOffset = -1,
    this.selectedText = '',
    this.colorHex = yellowHex,
    this.note = '',
    required this.createdAt,
    required this.updatedAt,
  });

  /// 经典护眼高辨识荧光色板（亮/暗主题均清晰易读）。
  static const yellowHex = '#FEF08A';
  static const greenHex = '#BBF7D0';
  static const pinkHex = '#FBCFE8';
  static const blueHex = '#BAE6FD';

  static const presetColors = <({String hex, String label})>[
    (hex: yellowHex, label: '鹅黄'),
    (hex: greenHex, label: '薄荷绿'),
    (hex: pinkHex, label: '樱花粉'),
    (hex: blueHex, label: '晴空蓝'),
  ];

  /// 基于物理页码与知识点标题生成稳定定位键，避免列表微调导致标记错位。
  static String buildKpKey(int page, String title) {
    final norm = title
        .trim()
        .toLowerCase()
        .replaceAll(RegExp(r'\s+'), '');
    return 'p${page}_$norm';
  }

  final String id;
  final String bookId;
  final String chapterId;
  final String kpKey;

  /// 目标字段：`'title'` | `'summary'` | `'quote'` | `'card'`（整条卡片批注）。
  final String targetField;
  final int startOffset;
  final int endOffset;
  final String selectedText;
  final String colorHex;
  final String note;
  final DateTime createdAt;
  final DateTime updatedAt;

  bool get hasHighlight =>
      colorHex.trim().isNotEmpty &&
      (selectedText.trim().isNotEmpty ||
          (startOffset >= 0 && endOffset > startOffset));

  bool get hasNote => note.trim().isNotEmpty;

  KnowledgePointMark copyWith({
    String? colorHex,
    String? note,
    int? startOffset,
    int? endOffset,
    String? selectedText,
    DateTime? updatedAt,
  }) => KnowledgePointMark(
    id: id,
    bookId: bookId,
    chapterId: chapterId,
    kpKey: kpKey,
    targetField: targetField,
    startOffset: startOffset ?? this.startOffset,
    endOffset: endOffset ?? this.endOffset,
    selectedText: selectedText ?? this.selectedText,
    colorHex: colorHex ?? this.colorHex,
    note: note ?? this.note,
    createdAt: createdAt,
    updatedAt: updatedAt ?? this.updatedAt,
  );

  Map<String, dynamic> toMap() => {
    'id': id,
    'bookId': bookId,
    'chapterId': chapterId,
    'kpKey': kpKey,
    'targetField': targetField,
    'startOffset': startOffset,
    'endOffset': endOffset,
    'selectedText': selectedText,
    'colorHex': colorHex,
    'note': note,
    'createdAt': createdAt.toIso8601String(),
    'updatedAt': updatedAt.toIso8601String(),
  };

  factory KnowledgePointMark.fromMap(Map<String, Object?> map) =>
      KnowledgePointMark(
        id: '${map['id'] ?? ''}',
        bookId: '${map['book_id'] ?? map['bookId'] ?? ''}',
        chapterId: '${map['chapter_id'] ?? map['chapterId'] ?? ''}',
        kpKey: '${map['kp_key'] ?? map['kpKey'] ?? ''}',
        targetField: '${map['target_field'] ?? map['targetField'] ?? 'summary'}',
        startOffset:
            ((map['start_offset'] ?? map['startOffset']) as num?)?.toInt() ??
            -1,
        endOffset:
            ((map['end_offset'] ?? map['endOffset']) as num?)?.toInt() ?? -1,
        selectedText:
            '${map['selected_text'] ?? map['selectedText'] ?? ''}',
        colorHex: '${map['color_hex'] ?? map['colorHex'] ?? yellowHex}',
        note: '${map['note'] ?? ''}',
        createdAt:
            DateTime.tryParse(
              '${map['created_at'] ?? map['createdAt'] ?? ''}',
            ) ??
            DateTime.now().toUtc(),
        updatedAt:
            DateTime.tryParse(
              '${map['updated_at'] ?? map['updatedAt'] ?? ''}',
            ) ??
            DateTime.now().toUtc(),
      );
}

@immutable
class QuizQuestion {
  const QuizQuestion({
    required this.stem,
    required this.options,
    required this.answerIndex,
    required this.explanation,
    required this.physicalPage,
    this.logicalPage = 0,
    this.quote = '',
    this.weakTag = '',
    this.selectedIndex,
  });

  final String stem;
  final List<String> options;
  final int answerIndex;
  final String explanation;
  final int physicalPage;
  final int logicalPage;
  final String quote;
  final String weakTag;
  final int? selectedIndex;

  bool get isAnswered => selectedIndex != null;
  bool get isCorrect => selectedIndex == answerIndex;

  QuizQuestion copyWith({int? selectedIndex}) => QuizQuestion(
    stem: stem,
    options: options,
    answerIndex: answerIndex,
    explanation: explanation,
    physicalPage: physicalPage,
    logicalPage: logicalPage,
    quote: quote,
    weakTag: weakTag,
    selectedIndex: selectedIndex ?? this.selectedIndex,
  );

  Map<String, dynamic> toJson() => {
    'stem': stem,
    'options': options,
    'answerIndex': answerIndex,
    'explanation': explanation,
    'physicalPage': physicalPage,
    'logicalPage': logicalPage,
    'quote': quote,
    'weakTag': weakTag,
    if (selectedIndex != null) 'selectedIndex': selectedIndex,
  };

  factory QuizQuestion.fromJson(Map<String, dynamic> map) {
    final opts = (map['options'] is List)
        ? (map['options'] as List).map((e) => '$e'.trim()).toList()
        : const <String>[];
    final ans = parseFlexibleAnswerIndex(
      map['answerIndex'] ?? map['answer_index'] ?? map['answer'],
      fallback: 0,
    );
    final phys = parseFlexibleInt(
      map['physicalPage'] ?? map['physical_page'] ?? map['page'],
      fallback: 1,
    );
    final logi = parseFlexibleInt(
      map['logicalPage'] ?? map['logical_page'],
      fallback: phys,
    );
    final selRaw = map['selectedIndex'];
    final sel = selRaw == null ? null : parseFlexibleInt(selRaw, fallback: -1);
    return QuizQuestion(
      stem: '${map['stem'] ?? ''}'.trim(),
      options: opts,
      answerIndex: opts.isEmpty ? 0 : ans.clamp(0, opts.length - 1),
      explanation: '${map['explanation'] ?? ''}'.trim(),
      physicalPage: phys > 0 ? phys : 1,
      logicalPage: logi > 0 ? logi : (phys > 0 ? phys : 1),
      quote: '${map['quote'] ?? ''}'.trim(),
      weakTag: '${map['weakTag'] ?? ''}'.trim(),
      selectedIndex: (sel != null && sel >= 0) ? sel : null,
    );
  }
}

@immutable
class OralReviewResult {
  const OralReviewResult({
    required this.transcript,
    required this.coveredPoints,
    required this.missingPoints,
    required this.corrections,
    required this.verdictPassed,
    required this.summaryNote,
    required this.modelLabel,
  });

  final String transcript;
  final List<String> coveredPoints;
  final List<String> missingPoints;
  final List<({String issue, String quote, int page})> corrections;
  final bool verdictPassed;
  final String summaryNote;
  final String modelLabel;

  Map<String, dynamic> toJson() => {
    'transcript': transcript,
    'coveredPoints': coveredPoints,
    'missingPoints': missingPoints,
    'corrections': corrections
        .map((c) => {'issue': c.issue, 'quote': c.quote, 'page': c.page})
        .toList(),
    'verdictPassed': verdictPassed,
    'summaryNote': summaryNote,
    'modelLabel': modelLabel,
  };

  factory OralReviewResult.fromJson(Map<String, dynamic> map) {
    final rawCorr = (map['corrections'] is List) ? map['corrections'] as List : const [];
    final corrs = <({String issue, String quote, int page})>[];
    for (final item in rawCorr) {
      if (item is Map) {
        corrs.add((
          issue: '${item['issue'] ?? ''}',
          quote: '${item['quote'] ?? ''}',
          page: parseFlexibleInt(item['page'], fallback: 1),
        ));
      }
    }
    return OralReviewResult(
      transcript: '${map['transcript'] ?? ''}',
      coveredPoints: (map['coveredPoints'] is List)
          ? (map['coveredPoints'] as List).map((e) => '$e').toList()
          : const [],
      missingPoints: (map['missingPoints'] is List)
          ? (map['missingPoints'] as List).map((e) => '$e').toList()
          : const [],
      corrections: corrs,
      verdictPassed: map['verdictPassed'] == true,
      summaryNote: '${map['summaryNote'] ?? ''}',
      modelLabel: '${map['modelLabel'] ?? ''}',
    );
  }
}

@immutable
class CheckRecord {
  const CheckRecord({
    required this.id,
    required this.bookId,
    required this.chapterId,
    required this.kind,
    required this.payloadJson,
    required this.wrongItemsJson,
    this.scoreCorrect = 0,
    this.scoreTotal = 0,
    this.modelId = '',
    this.modelLabel = '',
    required this.createdAt,
  });

  final String id;
  final String bookId;
  final String chapterId;
  final String kind; // 'quiz' | 'oral_review'
  final String payloadJson;
  final String wrongItemsJson;
  final int scoreCorrect;
  final int scoreTotal;
  final String modelId;
  final String modelLabel;
  final DateTime createdAt;

  List<QuizQuestion> decodeQuestions() {
    if (kind != 'quiz' || payloadJson.isEmpty) return const [];
    try {
      final decoded = jsonDecode(payloadJson);
      final list = decoded is List ? decoded : (decoded is Map ? decoded['questions'] : null);
      if (list is! List) return const [];
      return list
          .whereType<Map>()
          .map((e) => QuizQuestion.fromJson(Map<String, dynamic>.from(e)))
          .toList();
    } catch (_) {
      return const [];
    }
  }

  List<QuizQuestion> decodeWrongQuestions() {
    if (wrongItemsJson.isEmpty) return const [];
    try {
      final decoded = jsonDecode(wrongItemsJson);
      if (decoded is! List) return const [];
      return decoded
          .whereType<Map>()
          .map((e) => QuizQuestion.fromJson(Map<String, dynamic>.from(e)))
          .toList();
    } catch (_) {
      return const [];
    }
  }

  OralReviewResult? decodeOralReview() {
    if (kind != 'oral_review' || payloadJson.isEmpty) return null;
    try {
      final decoded = jsonDecode(payloadJson);
      if (decoded is Map) {
        return OralReviewResult.fromJson(Map<String, dynamic>.from(decoded));
      }
    } catch (_) {}
    return null;
  }

  Map<String, dynamic> toMap() => {
    'id': id,
    'bookId': bookId,
    'chapterId': chapterId,
    'kind': kind,
    'payloadJson': payloadJson,
    'wrongItemsJson': wrongItemsJson,
    'scoreCorrect': scoreCorrect,
    'scoreTotal': scoreTotal,
    'modelId': modelId,
    'modelLabel': modelLabel,
    'createdAt': createdAt.toIso8601String(),
  };

  factory CheckRecord.fromMap(Map<String, Object?> map) => CheckRecord(
    id: '${map['id'] ?? ''}',
    bookId: '${map['book_id'] ?? map['bookId'] ?? ''}',
    chapterId: '${map['chapter_id'] ?? map['chapterId'] ?? ''}',
    kind: '${map['kind'] ?? ''}',
    payloadJson: '${map['payload_json'] ?? map['payloadJson'] ?? ''}',
    wrongItemsJson:
        '${map['wrong_items_json'] ?? map['wrongItemsJson'] ?? '[]'}',
    scoreCorrect:
        ((map['score_correct'] ?? map['scoreCorrect']) as num?)?.toInt() ?? 0,
    scoreTotal:
        ((map['score_total'] ?? map['scoreTotal']) as num?)?.toInt() ?? 0,
    modelId: '${map['model_id'] ?? map['modelId'] ?? ''}',
    modelLabel: '${map['model_label'] ?? map['modelLabel'] ?? ''}',
    createdAt:
        DateTime.tryParse('${map['created_at'] ?? map['createdAt'] ?? ''}') ??
        DateTime.now().toUtc(),
  );
}

/// Resolved inline citation badge (`[书名 P.xx]`) linked to exact PDF coordinates.
@immutable
class CitationRef {
  const CitationRef({
    required this.badgeLabel,
    required this.bookId,
    required this.bookTitle,
    required this.pdfPath,
    required this.chapterId,
    required this.chapterTitle,
    required this.physicalPage,
    required this.logicalPage,
    required this.paragraphId,
    required this.excerpt,
    this.bboxes = const [],
  });

  final String badgeLabel;
  final String bookId;
  final String bookTitle;
  final String pdfPath;
  final String chapterId;
  final String chapterTitle;
  final int physicalPage;
  final int logicalPage;
  final String paragraphId;
  final String excerpt;
  final List<NormalizedBBox> bboxes;

  Map<String, dynamic> toJson() => {
    'badgeLabel': badgeLabel,
    'bookId': bookId,
    'bookTitle': bookTitle,
    'pdfPath': pdfPath,
    'chapterId': chapterId,
    'chapterTitle': chapterTitle,
    'physicalPage': physicalPage,
    'logicalPage': logicalPage,
    'paragraphId': paragraphId,
    'excerpt': excerpt,
    'bboxes': bboxes.map((b) => b.toList()).toList(),
  };

  factory CitationRef.fromJson(Map<String, dynamic> map) => CitationRef(
    badgeLabel: '${map['badgeLabel'] ?? ''}',
    bookId: '${map['bookId'] ?? ''}',
    bookTitle: '${map['bookTitle'] ?? ''}',
    pdfPath: '${map['pdfPath'] ?? ''}',
    chapterId: '${map['chapterId'] ?? ''}',
    chapterTitle: '${map['chapterTitle'] ?? ''}',
    physicalPage: (map['physicalPage'] as num?)?.toInt() ?? 1,
    logicalPage: (map['logicalPage'] as num?)?.toInt() ?? 1,
    paragraphId: '${map['paragraphId'] ?? ''}',
    excerpt: '${map['excerpt'] ?? ''}',
    bboxes: (map['bboxes'] is List)
        ? (map['bboxes'] as List)
              .map(NormalizedBBox.fromDynamic)
              .whereType<NormalizedBBox>()
              .toList()
        : const [],
  );
}

@immutable
class ChatProject {
  const ChatProject({
    required this.id,
    required this.name,
    this.instruction = '',
    this.bookIds = const [],
    required this.createdAt,
    required this.updatedAt,
  });

  final String id;
  final String name;
  final String instruction;
  final List<String> bookIds;
  final DateTime createdAt;
  final DateTime updatedAt;

  ChatProject copyWith({
    String? name,
    String? instruction,
    List<String>? bookIds,
    DateTime? updatedAt,
  }) => ChatProject(
    id: id,
    name: name ?? this.name,
    instruction: instruction ?? this.instruction,
    bookIds: bookIds ?? this.bookIds,
    createdAt: createdAt,
    updatedAt: updatedAt ?? this.updatedAt,
  );

  Map<String, dynamic> toMap() => {
    'id': id,
    'name': name,
    'instruction': instruction,
    'bookIds': bookIds,
    'createdAt': createdAt.toIso8601String(),
    'updatedAt': updatedAt.toIso8601String(),
  };

  factory ChatProject.fromMap(Map<String, Object?> map) {
    final rawBooks = map['book_ids_json'] ?? map['bookIds'];
    var ids = <String>[];
    if (rawBooks is String && rawBooks.trim().isNotEmpty) {
      try {
        final decoded = jsonDecode(rawBooks);
        if (decoded is List) {
          ids = decoded
              .map((e) => '$e'.trim())
              .where((e) => e.isNotEmpty)
              .toList(growable: false);
        }
      } catch (_) {}
    } else if (rawBooks is List) {
      ids = rawBooks
          .map((e) => '$e'.trim())
          .where((e) => e.isNotEmpty)
          .toList(growable: false);
    }
    return ChatProject(
      id: '${map['id'] ?? ''}',
      name: '${map['name'] ?? ''}'.trim(),
      instruction: '${map['instruction'] ?? ''}'.trim(),
      bookIds: ids,
      createdAt:
          DateTime.tryParse('${map['created_at'] ?? map['createdAt'] ?? ''}') ??
          DateTime.now().toUtc(),
      updatedAt:
          DateTime.tryParse('${map['updated_at'] ?? map['updatedAt'] ?? ''}') ??
          DateTime.now().toUtc(),
    );
  }
}

@immutable
class ChatSession {
  const ChatSession({
    required this.id,
    this.projectId = '',
    required this.title,
    required this.createdAt,
    required this.updatedAt,
  });

  final String id;
  final String projectId;
  final String title;
  final DateTime createdAt;
  final DateTime updatedAt;

  ChatSession copyWith({
    String? projectId,
    String? title,
    DateTime? updatedAt,
  }) => ChatSession(
    id: id,
    projectId: projectId ?? this.projectId,
    title: title ?? this.title,
    createdAt: createdAt,
    updatedAt: updatedAt ?? this.updatedAt,
  );

  Map<String, dynamic> toMap() => {
    'id': id,
    'projectId': projectId,
    'title': title,
    'createdAt': createdAt.toIso8601String(),
    'updatedAt': updatedAt.toIso8601String(),
  };

  factory ChatSession.fromMap(Map<String, Object?> map) => ChatSession(
    id: '${map['id'] ?? ''}',
    projectId: '${map['project_id'] ?? map['projectId'] ?? ''}',
    title: '${map['title'] ?? '新对话'}'.trim(),
    createdAt:
        DateTime.tryParse('${map['created_at'] ?? map['createdAt'] ?? ''}') ??
        DateTime.now().toUtc(),
    updatedAt:
        DateTime.tryParse('${map['updated_at'] ?? map['updatedAt'] ?? ''}') ??
        DateTime.now().toUtc(),
  );
}

@immutable
class QaTurn {
  const QaTurn({
    required this.id,
    this.sessionId = '',
    required this.question,
    required this.answer,
    required this.modelId,
    required this.modelLabel,
    required this.hasEvidence,
    this.usedGeneralKnowledge = false,
    this.citations = const [],
    this.comparisonAnswer,
    this.comparisonModelLabel,
    required this.createdAt,
  });

  final String id;
  final String sessionId;
  final String question;
  final String answer;
  final String modelId;
  final String modelLabel;
  final bool hasEvidence;
  final bool usedGeneralKnowledge;
  final List<CitationRef> citations;
  final String? comparisonAnswer;
  final String? comparisonModelLabel;
  final DateTime createdAt;

  QaTurn copyWith({
    String? sessionId,
    String? answer,
    String? modelId,
    String? modelLabel,
    bool? hasEvidence,
    bool? usedGeneralKnowledge,
    List<CitationRef>? citations,
    String? comparisonAnswer,
    String? comparisonModelLabel,
  }) => QaTurn(
    id: id,
    sessionId: sessionId ?? this.sessionId,
    question: question,
    answer: answer ?? this.answer,
    modelId: modelId ?? this.modelId,
    modelLabel: modelLabel ?? this.modelLabel,
    hasEvidence: hasEvidence ?? this.hasEvidence,
    usedGeneralKnowledge: usedGeneralKnowledge ?? this.usedGeneralKnowledge,
    citations: citations ?? this.citations,
    comparisonAnswer: comparisonAnswer ?? this.comparisonAnswer,
    comparisonModelLabel: comparisonModelLabel ?? this.comparisonModelLabel,
    createdAt: createdAt,
  );

  Map<String, dynamic> toMap() => {
    'id': id,
    'sessionId': sessionId,
    'question': question,
    'answer': answer,
    'modelId': modelId,
    'modelLabel': modelLabel,
    'hasEvidence': hasEvidence,
    'usedGeneralKnowledge': usedGeneralKnowledge,
    'citations': citations.map((c) => c.toJson()).toList(),
    if (comparisonAnswer != null) 'comparisonAnswer': comparisonAnswer,
    if (comparisonModelLabel != null)
      'comparisonModelLabel': comparisonModelLabel,
    'createdAt': createdAt.toIso8601String(),
  };

  factory QaTurn.fromMap(Map<String, Object?> map) {
    final rawCits = map['citations'] ?? map['citations_json'];
    var cits = <CitationRef>[];
    if (rawCits is List) {
      cits = rawCits
          .whereType<Map>()
          .map((m) => CitationRef.fromJson(Map<String, dynamic>.from(m)))
          .toList();
    } else if (rawCits is String && rawCits.trim().isNotEmpty) {
      try {
        final decoded = jsonDecode(rawCits);
        if (decoded is List) {
          cits = decoded
              .whereType<Map>()
              .map((m) => CitationRef.fromJson(Map<String, dynamic>.from(m)))
              .toList();
        }
      } catch (_) {}
    }
    final rawHasEv = map['hasEvidence'] ?? map['has_evidence'];
    final rawGen = map['usedGeneralKnowledge'] ?? map['used_general_knowledge'];
    return QaTurn(
      id: '${map['id'] ?? ''}',
      sessionId: '${map['sessionId'] ?? map['session_id'] ?? ''}',
      question: '${map['question'] ?? ''}',
      answer: '${map['answer'] ?? ''}',
      modelId: '${map['modelId'] ?? map['model_id'] ?? ''}',
      modelLabel: '${map['modelLabel'] ?? map['model_label'] ?? ''}',
      hasEvidence: rawHasEv == null
          ? true
          : (rawHasEv == true || (rawHasEv is num && rawHasEv.toInt() != 0)),
      usedGeneralKnowledge:
          rawGen == true || (rawGen is num && rawGen.toInt() == 1),
      citations: cits,
      comparisonAnswer:
          (map['comparisonAnswer'] ?? map['comparison_answer']) as String?,
      comparisonModelLabel:
          (map['comparisonModelLabel'] ?? map['comparison_model_label'])
              as String?,
      createdAt:
          DateTime.tryParse('${map['createdAt'] ?? map['created_at'] ?? ''}') ??
          DateTime.now().toUtc(),
    );
  }
}

/// Dynamic study capsule surfaced on the blank Search homepage based on real local state.
@immutable
class StudyCapsule {
  const StudyCapsule({
    required this.kind,
    required this.title,
    required this.subtitle,
    required this.bookId,
    this.chapterId = '',
    this.physicalPage = 1,
  });

  final String kind; // 'continue' | 'wrong_review' | 'due_review'
  final String title;
  final String subtitle;
  final String bookId;
  final String chapterId;
  final int physicalPage;
}

/// Target for opening a PDF document tab / mobile bottom drawer at exact coordinates.
@immutable
class PdfJumpTarget {
  const PdfJumpTarget({
    required this.bookId,
    required this.bookTitle,
    required this.pdfPath,
    required this.physicalPage,
    this.logicalPage = 0,
    this.pageOffset = 0,
    this.chapterId = '',
    this.chapterTitle = '',
    this.paragraphId = '',
    this.highlightText = '',
    this.highlightBBoxes = const [],
  });

  final String bookId;
  final String bookTitle;
  final String pdfPath;
  final int physicalPage;
  final int logicalPage;
  final int pageOffset;
  final String chapterId;
  final String chapterTitle;
  final String paragraphId;
  final String highlightText;
  final List<NormalizedBBox> highlightBBoxes;
}
