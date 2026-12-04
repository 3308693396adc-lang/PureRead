import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

import 'models.dart';

/// Bilingual CJK bigram/unigram + Latin/numeric/dosage tokenizer for SQLite FTS5.
/// Guarantees <10ms full-text recall for Chinese phrases, English medical/legal
/// terms, and dosage units (`4.5h`, `60mmHg`, `5000IU`, `rt-PA`) without any
/// external ICU/jieba native plugin dependency.
String tokenizeForFts(String input) {
  if (input.trim().isEmpty) return '';
  final normalized = _normalizeQueryChars(input);
  final tokens = <String>[];
  final latinWordRe = RegExp(r'[a-z0-9]+(?:[.\-/+][a-z0-9]+)*');
  final cjkRunRe = RegExp(r'[\u4e00-\u9fff\u3400-\u4dbf]+');

  for (final m in latinWordRe.allMatches(normalized)) {
    final w = m.group(0)!;
    if (w.isNotEmpty) {
      tokens.add(w);
      // Also split compound hyphen/slash tokens so `rt-pa` matches `pa` too.
      if (w.contains('-') || w.contains('/')) {
        for (final part in w.split(RegExp(r'[-/]'))) {
          if (part.isNotEmpty) tokens.add(part);
        }
      }
    }
  }

  for (final m in cjkRunRe.allMatches(normalized)) {
    final run = m.group(0)!;
    final runes = run.runes.toList(growable: false);
    for (var i = 0; i < runes.length; i++) {
      final c1 = String.fromCharCode(runes[i]);
      tokens.add(c1);
      if (i + 1 < runes.length) {
        final c2 = String.fromCharCode(runes[i + 1]);
        tokens.add('$c1$c2');
      }
    }
  }

  return tokens.join(' ');
}

/// Builds a fast, safe FTS5 MATCH expression from user input.
({String matchExpr, List<String> highlightTerms}) buildFtsQuery(String rawQuery) {
  final cleaned = _normalizeQueryChars(rawQuery).trim();
  if (cleaned.isEmpty) return (matchExpr: '', highlightTerms: const []);

  final highlightTerms = <String>[];
  final clauses = <String>[];

  // Respect explicit quoted exact phrases `"..."`
  final phraseRe = RegExp(r'"([^"]+)"');
  var remainder = cleaned;
  for (final m in phraseRe.allMatches(cleaned)) {
    final phrase = m.group(1)!.trim();
    if (phrase.isNotEmpty) {
      highlightTerms.add(phrase);
      final toks = _queryTokens(phrase);
      if (toks.isNotEmpty) {
        clauses.add('"${toks.join(' ')}"');
      }
    }
  }
  remainder = remainder.replaceAll(phraseRe, ' ').trim();

  for (final segment in remainder.split(RegExp(r'\s+')).where((s) => s.isNotEmpty)) {
    highlightTerms.add(segment);
    final toks = _queryTokens(segment);
    if (toks.isEmpty) continue;
    // Deduplicate tokens while preserving order
    final unique = <String>[];
    for (final t in toks) {
      if (!unique.contains(t)) unique.add(t);
    }
    if (unique.length == 1) {
      clauses.add('"${unique.first}"');
    } else {
      clauses.add('(${unique.map((t) => '"$t"').join(' AND ')})');
    }
  }

  if (clauses.isEmpty) return (matchExpr: '', highlightTerms: const []);
  return (
    matchExpr: clauses.join(' AND '),
    highlightTerms: highlightTerms.toSet().toList(growable: false),
  );
}

List<String> _queryTokens(String segment) {
  final toks = <String>[];
  final latinRe = RegExp(r'[a-z0-9]+(?:[.\-/+][a-z0-9]+)*');
  for (final m in latinRe.allMatches(segment)) {
    toks.add(m.group(0)!);
  }
  final cjkRe = RegExp(r'[\u4e00-\u9fff\u3400-\u4dbf]+');
  for (final m in cjkRe.allMatches(segment)) {
    final runes = m.group(0)!.runes.toList(growable: false);
    if (runes.length == 1) {
      toks.add(String.fromCharCode(runes.first));
    } else {
      for (var i = 0; i + 1 < runes.length; i++) {
        toks.add(
          String.fromCharCode(runes[i]) + String.fromCharCode(runes[i + 1]),
        );
      }
    }
  }
  return toks;
}

String _normalizeQueryChars(String input) {
  return input
      .toLowerCase()
      .replaceAll('₂', '2')
      .replaceAll('₃', '3')
      .replaceAll('Ⅰ', 'i')
      .replaceAll('Ⅱ', 'ii')
      .replaceAll('Ⅲ', 'iii')
      .replaceAll('Ⅳ', 'iv')
      .replaceAll('µ', 'u')
      .replaceAll('μ', 'u')
      .replaceAll('“', '"')
      .replaceAll('”', '"');
}

/// Core SQLite + FTS5 storage engine for PureRead.
class PureReadDb {
  PureReadDb._(this._db, this.dbPath);

  final Database _db;
  final String dbPath;

  static Future<PureReadDb> open(String dbPath) async {
    if (dbPath != ':memory:') {
      final parent = Directory(p.dirname(dbPath));
      if (!await parent.exists()) {
        await parent.create(recursive: true);
      }
    }
    final db = dbPath == ':memory:' ? sqlite3.openInMemory() : sqlite3.open(dbPath);
    final instance = PureReadDb._(db, dbPath);
    instance._configureAndMigrate();
    return instance;
  }

  void _configureAndMigrate() {
    _db.execute('PRAGMA journal_mode = WAL;');
    _db.execute('PRAGMA synchronous = NORMAL;');
    _db.execute('PRAGMA foreign_keys = ON;');
    _db.execute('PRAGMA temp_store = MEMORY;');

    _db.execute('''
CREATE TABLE IF NOT EXISTS categories (
  id TEXT PRIMARY KEY,
  name TEXT NOT NULL,
  discipline TEXT NOT NULL DEFAULT '通用学术',
  library_space TEXT NOT NULL DEFAULT 'professional',
  sort_order INTEGER NOT NULL DEFAULT 0,
  created_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS books (
  id TEXT PRIMARY KEY,
  category_id TEXT NOT NULL,
  title TEXT NOT NULL,
  author TEXT NOT NULL DEFAULT '',
  discipline TEXT NOT NULL DEFAULT '通用学术',
  library_space TEXT NOT NULL DEFAULT 'professional',
  book_format TEXT NOT NULL DEFAULT 'pdf',
  cover_path TEXT NOT NULL DEFAULT '',
  pdf_path TEXT NOT NULL,
  pdf_sha256 TEXT NOT NULL DEFAULT '',
  pdf_bytes INTEGER NOT NULL DEFAULT 0,
  total_pages INTEGER NOT NULL DEFAULT 0,
  page_offset INTEGER NOT NULL DEFAULT 0,
  substantive_pages INTEGER NOT NULL DEFAULT 0,
  skipped_pages INTEGER NOT NULL DEFAULT 0,
  indexed_at TEXT,
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL,
  last_read_page INTEGER NOT NULL DEFAULT 1,
  last_read_chapter_id TEXT NOT NULL DEFAULT '',
  last_read_progress REAL NOT NULL DEFAULT 0.0,
  last_read_at TEXT
);

CREATE TABLE IF NOT EXISTS novel_chapters (
  book_id TEXT NOT NULL,
  chapter_index INTEGER NOT NULL,
  toc_node_id TEXT NOT NULL DEFAULT '',
  title TEXT NOT NULL,
  volume_title TEXT NOT NULL DEFAULT '',
  content TEXT NOT NULL,
  word_count INTEGER NOT NULL DEFAULT 0,
  start_offset INTEGER NOT NULL DEFAULT 0,
  end_offset INTEGER NOT NULL DEFAULT 0,
  image_paths_json TEXT NOT NULL DEFAULT '[]',
  PRIMARY KEY (book_id, chapter_index),
  FOREIGN KEY (book_id) REFERENCES books(id) ON DELETE CASCADE
);
CREATE INDEX IF NOT EXISTS idx_novel_chapters_toc ON novel_chapters(book_id, toc_node_id);

CREATE TABLE IF NOT EXISTS toc_nodes (
  id TEXT PRIMARY KEY,
  book_id TEXT NOT NULL,
  parent_id TEXT NOT NULL DEFAULT '',
  title TEXT NOT NULL,
  level INTEGER NOT NULL DEFAULT 1,
  start_page INTEGER NOT NULL DEFAULT 1,
  end_page INTEGER NOT NULL DEFAULT 1,
  sort_order INTEGER NOT NULL DEFAULT 0,
  is_substantive INTEGER NOT NULL DEFAULT 1,
  status TEXT NOT NULL DEFAULT 'unstudied',
  manual_status_override INTEGER NOT NULL DEFAULT 0,
  next_review_at TEXT,
  review_stage INTEGER NOT NULL DEFAULT 0,
  summary_json TEXT NOT NULL DEFAULT '[]',
  summary_model_id TEXT NOT NULL DEFAULT '',
  summary_model_label TEXT NOT NULL DEFAULT '',
  summary_updated_at TEXT,
  FOREIGN KEY (book_id) REFERENCES books(id) ON DELETE CASCADE
);
CREATE INDEX IF NOT EXISTS idx_toc_book ON toc_nodes(book_id, sort_order);

CREATE TABLE IF NOT EXISTS paragraphs (
  id TEXT PRIMARY KEY,
  book_id TEXT NOT NULL,
  chapter_id TEXT NOT NULL DEFAULT '',
  physical_page INTEGER NOT NULL,
  logical_page INTEGER NOT NULL,
  para_index INTEGER NOT NULL DEFAULT 0,
  text TEXT NOT NULL,
  bboxes_json TEXT NOT NULL DEFAULT '[]',
  tags TEXT NOT NULL DEFAULT '',
  is_substantive INTEGER NOT NULL DEFAULT 1,
  heading_path TEXT NOT NULL DEFAULT '',
  FOREIGN KEY (book_id) REFERENCES books(id) ON DELETE CASCADE
);
CREATE INDEX IF NOT EXISTS idx_para_book_page ON paragraphs(book_id, physical_page, para_index);
CREATE INDEX IF NOT EXISTS idx_para_chapter ON paragraphs(book_id, chapter_id);

CREATE VIRTUAL TABLE IF NOT EXISTS paragraphs_fts USING fts5(
  paragraph_id UNINDEXED,
  book_id UNINDEXED,
  chapter_id UNINDEXED,
  tags UNINDEXED,
  is_substantive UNINDEXED,
  tokens,
  tokenize = 'unicode61 remove_diacritics 0'
);

CREATE TABLE IF NOT EXISTS annotations (
  id TEXT PRIMARY KEY,
  book_id TEXT NOT NULL,
  chapter_id TEXT NOT NULL DEFAULT '',
  physical_page INTEGER NOT NULL,
  logical_page INTEGER NOT NULL,
  paragraph_id TEXT NOT NULL DEFAULT '',
  quote TEXT NOT NULL DEFAULT '',
  note TEXT NOT NULL,
  bbox_json TEXT NOT NULL DEFAULT '[]',
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL,
  FOREIGN KEY (book_id) REFERENCES books(id) ON DELETE CASCADE
);
CREATE INDEX IF NOT EXISTS idx_ann_book ON annotations(book_id, physical_page);

CREATE TABLE IF NOT EXISTS kp_marks (
  id TEXT PRIMARY KEY,
  book_id TEXT NOT NULL,
  chapter_id TEXT NOT NULL DEFAULT '',
  kp_key TEXT NOT NULL,
  target_field TEXT NOT NULL DEFAULT 'summary',
  start_offset INTEGER NOT NULL DEFAULT -1,
  end_offset INTEGER NOT NULL DEFAULT -1,
  selected_text TEXT NOT NULL DEFAULT '',
  color_hex TEXT NOT NULL DEFAULT '#FEF08A',
  note TEXT NOT NULL DEFAULT '',
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL,
  FOREIGN KEY (book_id) REFERENCES books(id) ON DELETE CASCADE
);
CREATE INDEX IF NOT EXISTS idx_kpm_book ON kp_marks(book_id, chapter_id);

CREATE TABLE IF NOT EXISTS check_records (
  id TEXT PRIMARY KEY,
  book_id TEXT NOT NULL,
  chapter_id TEXT NOT NULL,
  kind TEXT NOT NULL,
  payload_json TEXT NOT NULL,
  wrong_items_json TEXT NOT NULL DEFAULT '[]',
  score_correct INTEGER NOT NULL DEFAULT 0,
  score_total INTEGER NOT NULL DEFAULT 0,
  model_id TEXT NOT NULL DEFAULT '',
  model_label TEXT NOT NULL DEFAULT '',
  created_at TEXT NOT NULL,
  FOREIGN KEY (book_id) REFERENCES books(id) ON DELETE CASCADE
);
CREATE INDEX IF NOT EXISTS idx_check_chapter ON check_records(book_id, chapter_id, created_at DESC);

CREATE TABLE IF NOT EXISTS chat_projects (
  id TEXT PRIMARY KEY,
  name TEXT NOT NULL,
  instruction TEXT NOT NULL DEFAULT '',
  book_ids_json TEXT NOT NULL DEFAULT '[]',
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS chat_sessions (
  id TEXT PRIMARY KEY,
  project_id TEXT NOT NULL DEFAULT '',
  title TEXT NOT NULL,
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_chat_sessions_project ON chat_sessions(project_id, updated_at DESC);

CREATE TABLE IF NOT EXISTS qa_turns (
  id TEXT PRIMARY KEY,
  session_id TEXT NOT NULL DEFAULT '',
  question TEXT NOT NULL,
  answer TEXT NOT NULL,
  model_id TEXT NOT NULL,
  model_label TEXT NOT NULL,
  has_evidence INTEGER NOT NULL DEFAULT 1,
  used_general_knowledge INTEGER NOT NULL DEFAULT 0,
  citations_json TEXT NOT NULL DEFAULT '[]',
  comparison_answer TEXT,
  comparison_model_label TEXT,
  created_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS app_meta (
  key TEXT PRIMARY KEY,
  value TEXT NOT NULL
);
''');

    // 平滑迁移旧版数据库：补充 categories/books 双库与小说格式列、阅读进度列与 qa_turns.session_id 列。
    final catCols = _db
        .select('PRAGMA table_info(categories)')
        .map((r) => '${r['name'] ?? ''}')
        .toSet();
    if (!catCols.contains('library_space')) {
      _db.execute(
        "ALTER TABLE categories ADD COLUMN library_space TEXT NOT NULL DEFAULT 'professional'",
      );
    }

    final bookCols = _db
        .select('PRAGMA table_info(books)')
        .map((r) => '${r['name'] ?? ''}')
        .toSet();
    if (!bookCols.contains('library_space')) {
      _db.execute(
        "ALTER TABLE books ADD COLUMN library_space TEXT NOT NULL DEFAULT 'professional'",
      );
    }
    if (!bookCols.contains('book_format')) {
      _db.execute(
        "ALTER TABLE books ADD COLUMN book_format TEXT NOT NULL DEFAULT 'pdf'",
      );
    }
    if (!bookCols.contains('cover_path')) {
      _db.execute(
        "ALTER TABLE books ADD COLUMN cover_path TEXT NOT NULL DEFAULT ''",
      );
    }
    if (!bookCols.contains('last_read_page')) {
      _db.execute(
        'ALTER TABLE books ADD COLUMN last_read_page INTEGER NOT NULL DEFAULT 1',
      );
    }
    if (!bookCols.contains('last_read_chapter_id')) {
      _db.execute(
        "ALTER TABLE books ADD COLUMN last_read_chapter_id TEXT NOT NULL DEFAULT ''",
      );
    }
    if (!bookCols.contains('last_read_progress')) {
      _db.execute(
        'ALTER TABLE books ADD COLUMN last_read_progress REAL NOT NULL DEFAULT 0.0',
      );
    }
    if (!bookCols.contains('last_read_at')) {
      _db.execute('ALTER TABLE books ADD COLUMN last_read_at TEXT');
    }

    final qaCols = _db
        .select('PRAGMA table_info(qa_turns)')
        .map((r) => '${r['name'] ?? ''}')
        .toSet();
    if (!qaCols.contains('session_id')) {
      _db.execute(
        "ALTER TABLE qa_turns ADD COLUMN session_id TEXT NOT NULL DEFAULT ''",
      );
    }
    _db.execute(
      'CREATE INDEX IF NOT EXISTS idx_qa_turns_session ON qa_turns(session_id, created_at ASC)',
    );

    // Ensure a default category exists so first-time users can import immediately.
    final count = (_db.select('SELECT COUNT(*) AS c FROM categories').first['c'] as int?) ?? 0;
    if (count == 0) {
      upsertCategory(
        LibraryCategory(
          id: 'cat_default',
          name: '专业文库',
          discipline: '临床医学 / 通用专业',
          sortOrder: 0,
          createdAt: DateTime.now().toUtc(),
        ),
      );
    }

    // 自愈：若存在 category_id 指向已失效分类的书籍，安全归并到默认/首个有效分类，防止书籍“隐身”。
    final fallbackRows = _db.select(
      'SELECT id FROM categories ORDER BY sort_order ASC, created_at ASC LIMIT 1',
    );
    if (fallbackRows.isNotEmpty) {
      final fallbackId = '${fallbackRows.first['id'] ?? 'cat_default'}';
      _db.execute(
        'UPDATE books SET category_id = ? '
        'WHERE category_id = \'\' OR category_id NOT IN (SELECT id FROM categories)',
        [fallbackId],
      );
    }
  }

  void close() => _db.dispose();

  // ---- Meta ----
  String? getMeta(String key) {
    final rows = _db.select('SELECT value FROM app_meta WHERE key = ?', [key]);
    if (rows.isEmpty) return null;
    return rows.first['value'] as String?;
  }

  void setMeta(String key, String value) {
    _db.execute(
      'INSERT INTO app_meta(key, value) VALUES (?, ?) '
      'ON CONFLICT(key) DO UPDATE SET value = excluded.value',
      [key, value],
    );
  }

  static const String defaultProfessionalCategoryId = 'cat_default';
  static const String defaultEntertainmentCategoryId =
      'cat_entertainment_default';

  /// 幂等确保娱乐阅读默认书单存在（按需创建，不干扰纯专业库旧有行为）。
  LibraryCategory ensureEntertainmentDefaultCategory() {
    final existing = listCategories(space: LibrarySpace.entertainment);
    if (existing.isNotEmpty) {
      return existing.firstWhere(
        (c) => c.id == defaultEntertainmentCategoryId,
        orElse: () => existing.first,
      );
    }
    final cat = LibraryCategory(
      id: defaultEntertainmentCategoryId,
      name: '默认书单',
      discipline: '娱乐阅读',
      librarySpace: LibrarySpace.entertainment,
      sortOrder: 0,
      createdAt: DateTime.now().toUtc(),
    );
    upsertCategory(cat);
    return cat;
  }

  // ---- Categories ----
  List<LibraryCategory> listCategories({LibrarySpace? space}) {
    final rows = space == null
        ? _db.select(
            'SELECT * FROM categories ORDER BY sort_order ASC, created_at ASC',
          )
        : _db.select(
            'SELECT * FROM categories WHERE library_space = ? '
            'ORDER BY sort_order ASC, created_at ASC',
            [space.code],
          );
    return rows.map((r) => LibraryCategory.fromMap(r)).toList(growable: false);
  }

  void upsertCategory(LibraryCategory cat) {
    _db.execute(
      '''
INSERT INTO categories(id, name, discipline, library_space, sort_order, created_at)
VALUES (?, ?, ?, ?, ?, ?)
ON CONFLICT(id) DO UPDATE SET
  name = excluded.name,
  discipline = excluded.discipline,
  library_space = excluded.library_space,
  sort_order = excluded.sort_order
''',
      [
        cat.id,
        cat.name,
        cat.discipline,
        cat.librarySpace.code,
        cat.sortOrder,
        cat.createdAt.toIso8601String(),
      ],
    );
  }

  bool deleteCategory(String categoryId) {
    final all = listCategories();
    final removing = all.where((c) => c.id == categoryId).firstOrNull;
    if (removing == null) return false;
    final sameSpace = all
        .where((c) => c.librarySpace == removing.librarySpace)
        .toList(growable: false);
    if (sameSpace.length <= 1) return false;
    final preferredDefaultId =
        removing.librarySpace == LibrarySpace.entertainment
        ? defaultEntertainmentCategoryId
        : defaultProfessionalCategoryId;
    final target = sameSpace.firstWhere(
      (c) => c.id != categoryId && c.id == preferredDefaultId,
      orElse: () => sameSpace.firstWhere((c) => c.id != categoryId),
    );
    final now = DateTime.now().toUtc().toIso8601String();
    _db.execute('BEGIN');
    try {
      _db.execute(
        'UPDATE books SET category_id = ?, updated_at = ? WHERE category_id = ?',
        [target.id, now, categoryId],
      );
      _db.execute('DELETE FROM categories WHERE id = ?', [categoryId]);
      _db.execute('COMMIT');
      return true;
    } catch (_) {
      _db.execute('ROLLBACK');
      rethrow;
    }
  }

  Map<String, int> countBooksByCategory({LibrarySpace? space}) {
    final rows = space == null
        ? _db.select(
            'SELECT category_id, COUNT(*) AS c FROM books GROUP BY category_id',
          )
        : _db.select(
            'SELECT category_id, COUNT(*) AS c FROM books '
            'WHERE library_space = ? GROUP BY category_id',
            [space.code],
          );
    return {
      for (final r in rows)
        '${r['category_id'] ?? ''}': (r['c'] as num?)?.toInt() ?? 0,
    };
  }

  void updateBookCategory(String bookId, String categoryId) {
    final rows = _db.select(
      'SELECT library_space FROM categories WHERE id = ? LIMIT 1',
      [categoryId],
    );
    if (rows.isEmpty) {
      throw StateError('目标分类不存在：$categoryId');
    }
    final targetSpace = '${rows.first['library_space'] ?? 'professional'}';
    _db.execute(
      'UPDATE books SET category_id = ?, library_space = ?, updated_at = ? WHERE id = ?',
      [categoryId, targetSpace, DateTime.now().toUtc().toIso8601String(), bookId],
    );
  }

  // ---- Books ----
  List<PureBook> listBooks({String? categoryId, LibrarySpace? space}) {
    final whereParts = <String>[];
    final args = <Object?>[];
    if (categoryId != null && categoryId.isNotEmpty) {
      whereParts.add('category_id = ?');
      args.add(categoryId);
    }
    if (space != null) {
      whereParts.add('library_space = ?');
      args.add(space.code);
    }
    final sql = whereParts.isEmpty
        ? 'SELECT * FROM books ORDER BY updated_at DESC'
        : 'SELECT * FROM books WHERE ${whereParts.join(' AND ')} '
              'ORDER BY COALESCE(last_read_at, updated_at) DESC, updated_at DESC';
    final rows = _db.select(sql, args);
    return rows.map((r) => PureBook.fromMap(r)).toList(growable: false);
  }

  PureBook? getBook(String bookId) {
    final rows = _db.select('SELECT * FROM books WHERE id = ?', [bookId]);
    if (rows.isEmpty) return null;
    return PureBook.fromMap(rows.first);
  }

  void upsertBook(PureBook book) {
    _db.execute(
      '''
INSERT INTO books(
  id, category_id, title, author, discipline, library_space, book_format,
  cover_path, pdf_path, pdf_sha256, pdf_bytes,
  total_pages, page_offset, substantive_pages, skipped_pages, indexed_at,
  created_at, updated_at, last_read_page, last_read_chapter_id,
  last_read_progress, last_read_at
) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
ON CONFLICT(id) DO UPDATE SET
  category_id = excluded.category_id,
  title = excluded.title,
  author = excluded.author,
  discipline = excluded.discipline,
  library_space = excluded.library_space,
  book_format = excluded.book_format,
  cover_path = excluded.cover_path,
  pdf_path = excluded.pdf_path,
  pdf_sha256 = excluded.pdf_sha256,
  pdf_bytes = excluded.pdf_bytes,
  total_pages = excluded.total_pages,
  page_offset = excluded.page_offset,
  substantive_pages = excluded.substantive_pages,
  skipped_pages = excluded.skipped_pages,
  indexed_at = excluded.indexed_at,
  updated_at = excluded.updated_at,
  last_read_page = excluded.last_read_page,
  last_read_chapter_id = excluded.last_read_chapter_id,
  last_read_progress = excluded.last_read_progress,
  last_read_at = excluded.last_read_at
''',
      [
        book.id,
        book.categoryId,
        book.title,
        book.author,
        book.discipline,
        book.librarySpace.code,
        book.format.code,
        book.coverPath,
        book.pdfPath,
        book.pdfSha256,
        book.pdfBytes,
        book.totalPages,
        book.pageOffset,
        book.substantivePages,
        book.skippedPages,
        book.indexedAt?.toIso8601String(),
        book.createdAt.toIso8601String(),
        book.updatedAt.toIso8601String(),
        book.lastReadPage < 1 ? 1 : book.lastReadPage,
        book.lastReadChapterId,
        book.lastReadProgress.clamp(0.0, 1.0),
        book.lastReadAt?.toUtc().toIso8601String(),
      ],
    );
  }

  /// 更新单本书的精确物理页码/章节阅读进度，并同步刷新全局最近阅读元信息。
  void updateBookReadingProgress({
    required String bookId,
    required int physicalPage,
    String? chapterId,
    double? readProgress,
    DateTime? readAt,
    bool updateGlobalLastActive = true,
  }) {
    final existing = getBook(bookId);
    if (existing == null) return;
    final clampedPage = physicalPage < 1
        ? 1
        : (existing.totalPages > 0 && physicalPage > existing.totalPages
              ? existing.totalPages
              : physicalPage);
    final ts = (readAt ?? DateTime.now()).toUtc();
    final effectiveProgress = readProgress != null && readProgress.isFinite
        ? readProgress.clamp(0.0, 1.0)
        : existing.lastReadProgress;

    var effectiveChapterId = (chapterId ?? '').trim();
    if (effectiveChapterId.isEmpty) {
      final tocs = listTocNodes(bookId, substantiveOnly: true);
      TocNode? matched;
      for (final node in tocs) {
        if (clampedPage >= node.startPage && clampedPage <= node.endPage) {
          if (matched == null || node.level >= matched.level) {
            matched = node;
          }
        }
      }
      effectiveChapterId = matched?.id ?? existing.lastReadChapterId;
    }

    _db.execute(
      '''
UPDATE books SET
  last_read_page = ?,
  last_read_chapter_id = ?,
  last_read_progress = ?,
  last_read_at = ?
WHERE id = ?
''',
      [
        clampedPage,
        effectiveChapterId,
        effectiveProgress,
        ts.toIso8601String(),
        bookId,
      ],
    );

    if (updateGlobalLastActive) {
      setMeta('last_book_id', bookId);
      setMeta('last_page', '$clampedPage');
      setMeta('last_chapter_id', effectiveChapterId);
      setMeta('last_active_at', ts.toIso8601String());
    }
  }

  /// 仅原地回填单本书的本地原书 PDF 路径及校验指纹，不触碰阅读页码与 updated_at。
  void updateBookPdfLocation({
    required String bookId,
    required String pdfPath,
    String? pdfSha256,
    int? pdfBytes,
  }) {
    final existing = getBook(bookId);
    if (existing == null) return;
    final nextSha = (pdfSha256 != null && pdfSha256.trim().isNotEmpty)
        ? pdfSha256.trim()
        : existing.pdfSha256;
    final nextBytes = (pdfBytes != null && pdfBytes > 0)
        ? pdfBytes
        : existing.pdfBytes;
    _db.execute(
      '''
UPDATE books SET
  pdf_path = ?,
  pdf_sha256 = ?,
  pdf_bytes = ?
WHERE id = ?
''',
      [pdfPath, nextSha, nextBytes, bookId],
    );
  }

  void updateBookPageOffset(String bookId, int pageOffset) {
    final now = DateTime.now().toUtc().toIso8601String();
    _db.execute('BEGIN');
    try {
      _db.execute(
        'UPDATE books SET page_offset = ?, updated_at = ? WHERE id = ?',
        [pageOffset, now, bookId],
      );
      _db.execute(
        'UPDATE paragraphs SET logical_page = physical_page - ? WHERE book_id = ?',
        [pageOffset, bookId],
      );
      _db.execute(
        'UPDATE annotations SET logical_page = physical_page - ? WHERE book_id = ?',
        [pageOffset, bookId],
      );
      _db.execute('COMMIT');
    } catch (_) {
      _db.execute('ROLLBACK');
      rethrow;
    }
  }

  /// 重命名指定书籍，仅更新 `books.title` 与 `updated_at`，保持书库索引与关联数据完整不变。
  void renameBook(String bookId, String newTitle) {
    final cleanTitle = newTitle.trim();
    if (cleanTitle.isEmpty) {
      throw ArgumentError.value(newTitle, 'newTitle', '书名不能为空');
    }
    final exists = _db
        .select('SELECT 1 FROM books WHERE id = ? LIMIT 1', [bookId])
        .isNotEmpty;
    if (!exists) {
      throw StateError('书籍不存在：$bookId');
    }
    _db.execute(
      'UPDATE books SET title = ?, updated_at = ? WHERE id = ?',
      [cleanTitle, DateTime.now().toUtc().toIso8601String(), bookId],
    );
  }

  /// 更新指定书籍的本地封面路径（传空串表示恢复默认封面），不影响正文、目录与阅读进度。
  void updateBookCoverPath(String bookId, String coverPath) {
    final exists = _db
        .select('SELECT 1 FROM books WHERE id = ? LIMIT 1', [bookId])
        .isNotEmpty;
    if (!exists) {
      throw StateError('书籍不存在：$bookId');
    }
    _db.execute(
      'UPDATE books SET cover_path = ?, updated_at = ? WHERE id = ?',
      [coverPath.trim(), DateTime.now().toUtc().toIso8601String(), bookId],
    );
  }

  void deleteBook(String bookId) {
    _db.execute('BEGIN');
    try {
      _db.execute('DELETE FROM paragraphs_fts WHERE book_id = ?', [bookId]);
      _db.execute('DELETE FROM novel_chapters WHERE book_id = ?', [bookId]);
      _db.execute('DELETE FROM books WHERE id = ?', [bookId]);
      _db.execute('COMMIT');
    } catch (_) {
      _db.execute('ROLLBACK');
      rethrow;
    }
  }

  // ---- Novel Reflowable Chapters (Isolated from Academic FTS5) ----

  /// 原子替换单本流式小说的书目、目录树与章节正文（绝不写入专业库 FTS5 索引）。
  void replaceNovelContent({
    required PureBook book,
    required List<TocNode> tocNodes,
    required List<NovelChapter> chapters,
  }) {
    final existing = getBook(book.id);
    final effectiveBook =
        (book.lastReadAt == null && existing?.lastReadAt != null)
        ? book.copyWith(
            lastReadPage: existing!.lastReadPage,
            lastReadChapterId: existing.lastReadChapterId,
            lastReadProgress: existing.lastReadProgress,
            lastReadAt: existing.lastReadAt,
          )
        : book;
    _db.execute('BEGIN');
    try {
      upsertBook(effectiveBook);
      _db.execute('DELETE FROM paragraphs_fts WHERE book_id = ?', [book.id]);
      _db.execute('DELETE FROM paragraphs WHERE book_id = ?', [book.id]);
      _db.execute('DELETE FROM toc_nodes WHERE book_id = ?', [book.id]);
      _db.execute('DELETE FROM novel_chapters WHERE book_id = ?', [book.id]);

      final tocStmt = _db.prepare('''
INSERT INTO toc_nodes(
  id, book_id, parent_id, title, level, start_page, end_page, sort_order,
  is_substantive, status, manual_status_override, next_review_at, review_stage,
  summary_json, summary_model_id, summary_model_label, summary_updated_at
) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
''');
      try {
        for (final node in tocNodes) {
          tocStmt.execute([
            node.id,
            book.id,
            node.parentId,
            node.title,
            node.level,
            node.startPage,
            node.endPage,
            node.sortOrder,
            node.isSubstantive ? 1 : 0,
            node.status.code,
            node.manualStatusOverride ? 1 : 0,
            node.nextReviewAt?.toIso8601String(),
            node.reviewStage,
            jsonEncode(node.keyPoints.map((e) => e.toJson()).toList()),
            node.summaryModelId,
            node.summaryModelLabel,
            node.summaryUpdatedAt?.toIso8601String(),
          ]);
        }
      } finally {
        tocStmt.dispose();
      }

      final chStmt = _db.prepare('''
INSERT INTO novel_chapters(
  book_id, chapter_index, toc_node_id, title, volume_title,
  content, word_count, start_offset, end_offset, image_paths_json
) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
''');
      try {
        for (final ch in chapters) {
          chStmt.execute([
            book.id,
            ch.chapterIndex,
            ch.tocNodeId,
            ch.title,
            ch.volumeTitle,
            ch.content,
            ch.wordCount,
            ch.startOffset,
            ch.endOffset,
            jsonEncode(ch.imagePaths),
          ]);
        }
      } finally {
        chStmt.dispose();
      }

      _db.execute('COMMIT');
    } catch (_) {
      _db.execute('ROLLBACK');
      rethrow;
    }
  }

  NovelChapter? getNovelChapter(String bookId, int chapterIndex) {
    final rows = _db.select(
      'SELECT * FROM novel_chapters WHERE book_id = ? AND chapter_index = ? LIMIT 1',
      [bookId, chapterIndex],
    );
    if (rows.isEmpty) return null;
    return NovelChapter.fromMap(rows.first);
  }

  NovelChapter? getNovelChapterByTocId(String bookId, String tocNodeId) {
    final rows = _db.select(
      'SELECT * FROM novel_chapters WHERE book_id = ? AND toc_node_id = ? LIMIT 1',
      [bookId, tocNodeId],
    );
    if (rows.isEmpty) return null;
    return NovelChapter.fromMap(rows.first);
  }

  int countNovelChapters(String bookId) {
    final rows = _db.select(
      'SELECT COUNT(*) AS c FROM novel_chapters WHERE book_id = ?',
      [bookId],
    );
    return (rows.first['c'] as num?)?.toInt() ?? 0;
  }

  bool hasNovelChapters(String bookId) => countNovelChapters(bookId) > 0;

  /// 读取章节元信息列表（不含正文，避免大书目录构建占内存）。
  List<NovelChapter> listNovelChapterHeaders(String bookId) {
    final rows = _db.select(
      '''
SELECT book_id, chapter_index, toc_node_id, title, volume_title,
       '' AS content, word_count, start_offset, end_offset, '[]' AS image_paths_json
FROM novel_chapters
WHERE book_id = ?
ORDER BY chapter_index ASC
''',
      [bookId],
    );
    return rows.map((r) => NovelChapter.fromMap(r)).toList(growable: false);
  }

  /// 按范围读取若干章正文（用于防剧透 AI 伴读上下文，仅取当前章及之前章节）。
  List<NovelChapter> listNovelChaptersRange(
    String bookId, {
    required int fromIndex,
    required int toIndex,
  }) {
    final rows = _db.select(
      '''
SELECT * FROM novel_chapters
WHERE book_id = ? AND chapter_index >= ? AND chapter_index <= ?
ORDER BY chapter_index ASC
''',
      [bookId, fromIndex, toIndex],
    );
    return rows.map((r) => NovelChapter.fromMap(r)).toList(growable: false);
  }

  // ---- TOC & Paragraphs Batch Indexing ----
  void replaceBookIndex({
    required PureBook book,
    required List<TocNode> tocNodes,
    required List<ParagraphRecord> paragraphs,
  }) {
    final existing = getBook(book.id);
    final effectiveBook =
        (book.lastReadAt == null && existing?.lastReadAt != null)
        ? book.copyWith(
            lastReadPage: existing!.lastReadPage,
            lastReadChapterId: existing.lastReadChapterId,
            lastReadProgress: existing.lastReadProgress,
            lastReadAt: existing.lastReadAt,
          )
        : book;
    _db.execute('BEGIN');
    try {
      upsertBook(effectiveBook);
      _db.execute('DELETE FROM paragraphs_fts WHERE book_id = ?', [book.id]);
      _db.execute('DELETE FROM paragraphs WHERE book_id = ?', [book.id]);
      _db.execute('DELETE FROM toc_nodes WHERE book_id = ?', [book.id]);

      final tocStmt = _db.prepare('''
INSERT INTO toc_nodes(
  id, book_id, parent_id, title, level, start_page, end_page, sort_order,
  is_substantive, status, manual_status_override, next_review_at, review_stage,
  summary_json, summary_model_id, summary_model_label, summary_updated_at
) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
''');
      try {
        for (final node in tocNodes) {
          tocStmt.execute([
            node.id,
            book.id,
            node.parentId,
            node.title,
            node.level,
            node.startPage,
            node.endPage,
            node.sortOrder,
            node.isSubstantive ? 1 : 0,
            node.status.code,
            node.manualStatusOverride ? 1 : 0,
            node.nextReviewAt?.toIso8601String(),
            node.reviewStage,
            jsonEncode(node.keyPoints.map((e) => e.toJson()).toList()),
            node.summaryModelId,
            node.summaryModelLabel,
            node.summaryUpdatedAt?.toIso8601String(),
          ]);
        }
      } finally {
        tocStmt.dispose();
      }

      final paraStmt = _db.prepare('''
INSERT INTO paragraphs(
  id, book_id, chapter_id, physical_page, logical_page, para_index,
  text, bboxes_json, tags, is_substantive, heading_path
) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
''');
      final ftsStmt = _db.prepare('''
INSERT INTO paragraphs_fts(
  paragraph_id, book_id, chapter_id, tags, is_substantive, tokens
) VALUES (?, ?, ?, ?, ?, ?)
''');
      try {
        for (final para in paragraphs) {
          final tagsStr = para.tags.join(',');
          paraStmt.execute([
            para.id,
            book.id,
            para.chapterId,
            para.physicalPage,
            para.logicalPage,
            para.paraIndex,
            para.text,
            NormalizedBBox.encodeList(para.bboxes),
            tagsStr,
            para.isSubstantive ? 1 : 0,
            para.headingPath,
          ]);
          final tokens = tokenizeForFts('${para.headingPath} ${para.text}');
          if (tokens.isNotEmpty) {
            ftsStmt.execute([
              para.id,
              book.id,
              para.chapterId,
              tagsStr,
              para.isSubstantive ? '1' : '0',
              tokens,
            ]);
          }
        }
      } finally {
        paraStmt.dispose();
        ftsStmt.dispose();
      }

      _db.execute('COMMIT');
    } catch (_) {
      _db.execute('ROLLBACK');
      rethrow;
    }
  }

  List<TocNode> listTocNodes(String bookId, {bool substantiveOnly = false}) {
    final sql = substantiveOnly
        ? 'SELECT * FROM toc_nodes WHERE book_id = ? AND is_substantive = 1 ORDER BY sort_order ASC'
        : 'SELECT * FROM toc_nodes WHERE book_id = ? ORDER BY sort_order ASC';
    return _db.select(sql, [bookId]).map((r) => TocNode.fromMap(r)).toList(growable: false);
  }

  TocNode? getTocNode(String chapterId) {
    final rows = _db.select('SELECT * FROM toc_nodes WHERE id = ?', [chapterId]);
    if (rows.isEmpty) return null;
    return TocNode.fromMap(rows.first);
  }

  void updateChapterSummary({
    required String chapterId,
    required List<ChapterKeyPoint> keyPoints,
    required String modelId,
    required String modelLabel,
  }) {
    _db.execute(
      '''
UPDATE toc_nodes SET
  summary_json = ?,
  summary_model_id = ?,
  summary_model_label = ?,
  summary_updated_at = ?
WHERE id = ?
''',
      [
        jsonEncode(keyPoints.map((e) => e.toJson()).toList()),
        modelId,
        modelLabel,
        DateTime.now().toUtc().toIso8601String(),
        chapterId,
      ],
    );
  }

  void updateChapterStatus({
    required String chapterId,
    required ChapterStatus status,
    bool manualOverride = false,
    DateTime? nextReviewAt,
    int? reviewStage,
  }) {
    _db.execute(
      '''
UPDATE toc_nodes SET
  status = ?,
  manual_status_override = ?,
  next_review_at = ?,
  review_stage = COALESCE(?, review_stage)
WHERE id = ?
''',
      [
        status.code,
        manualOverride ? 1 : 0,
        nextReviewAt?.toIso8601String(),
        reviewStage,
        chapterId,
      ],
    );
  }

  List<ParagraphRecord> listChapterParagraphs(
    String bookId,
    String chapterId, {
    bool substantiveOnly = true,
  }) {
    final sql = substantiveOnly
        ? 'SELECT * FROM paragraphs WHERE book_id = ? AND chapter_id = ? AND is_substantive = 1 ORDER BY physical_page ASC, para_index ASC'
        : 'SELECT * FROM paragraphs WHERE book_id = ? AND chapter_id = ? ORDER BY physical_page ASC, para_index ASC';
    return _db
        .select(sql, [bookId, chapterId])
        .map((r) => ParagraphRecord.fromMap(r))
        .toList(growable: false);
  }

  /// 获取指定目录节点（章或节）覆盖的全部正文段落：
  /// - 若该节点包含子节（如「章 -> 节」结构），自动合并自身与所有后代子节的段落；
  /// - 若为叶子小节且同页存在多节或节尾跨越至下一节起始页上半页，自动兼顾边界页并按标题锚点截取，
  ///   杜绝小节提炼因跨页截断、同页归属后一节或页码微偏而漏内容/报错；
  /// - 若直接按 chapter_id 查得为空，按物理页码区间兜底。
  List<ParagraphRecord> listParagraphsForTocNode(
    String bookId,
    TocNode chapter, {
    bool substantiveOnly = true,
  }) {
    final allNodes = listTocNodes(bookId, substantiveOnly: false);
    final childrenByParent = <String, List<String>>{};
    for (final n in allNodes) {
      if (n.parentId.isNotEmpty) {
        childrenByParent.putIfAbsent(n.parentId, () => []).add(n.id);
      }
    }

    final targetIds = <String>{chapter.id};
    final queue = <String>[chapter.id];
    while (queue.isNotEmpty) {
      final cur = queue.removeLast();
      final kids = childrenByParent[cur];
      if (kids == null) continue;
      for (final kid in kids) {
        if (targetIds.add(kid)) {
          queue.add(kid);
        }
      }
    }

    final start = chapter.startPage <= chapter.endPage
        ? chapter.startPage
        : chapter.endPage;
    final end = chapter.endPage >= chapter.startPage
        ? chapter.endPage
        : chapter.startPage;

    // 找出同级或更高级的下一个边界节点，用于处理“小节从某页底部起、正文延续至下一页上半页”的常见教材排版
    TocNode? nextBoundary;
    final selfIdx = allNodes.indexWhere((n) => n.id == chapter.id);
    if (selfIdx >= 0) {
      for (var i = selfIdx + 1; i < allNodes.length; i++) {
        final cand = allNodes[i];
        if (!cand.isSubstantive) continue;
        if (cand.level <= chapter.level) {
          nextBoundary = cand;
          break;
        }
      }
    }

    List<ParagraphRecord> queryRange(int fromPage, int toPage) {
      final rangeSql = substantiveOnly
          ? 'SELECT * FROM paragraphs WHERE book_id = ? AND physical_page >= ? AND physical_page <= ? AND is_substantive = 1 ORDER BY physical_page ASC, para_index ASC'
          : 'SELECT * FROM paragraphs WHERE book_id = ? AND physical_page >= ? AND physical_page <= ? ORDER BY physical_page ASC, para_index ASC';
      return _db
          .select(rangeSql, [bookId, fromPage, toPage])
          .map((r) => ParagraphRecord.fromMap(r))
          .toList(growable: false);
    }

    if (targetIds.length == 1) {
      // 单叶小节统一执行页码区间查询 + 行级/段内非破坏性边界精切：
      // 1) 若起始页顶部残留上一节尾部（如跨页换节），自动从本节标题行切起，杜绝整节串节；
      // 2) 若同一页/同一段落挤着多个短小节，自动在下一节标题行前截断，杜绝重复抽水；
      // 3) 若正文延续至下一节起始页上半页，仅在明确锚定下一节标题时精准收回其前残尾。
      final mayContinueOnNextStartPage =
          nextBoundary != null && nextBoundary.startPage == end + 1;
      final effectiveEnd = mayContinueOnNextStartPage ? end + 1 : end;
      final ranged = queryRange(start, effectiveEnd);
      if (ranged.isNotEmpty) {
        return sliceSectionParagraphs(
          ranged,
          section: chapter,
          nextBoundary: nextBoundary,
          hasSpillProbePage: mayContinueOnNextStartPage,
        );
      }
      return listChapterParagraphs(
        bookId,
        chapter.id,
        substantiveOnly: substantiveOnly,
      );
    } else {
      final placeholders = List.filled(targetIds.length, '?').join(', ');
      final sql = substantiveOnly
          ? 'SELECT * FROM paragraphs WHERE book_id = ? AND chapter_id IN ($placeholders) AND is_substantive = 1 ORDER BY physical_page ASC, para_index ASC'
          : 'SELECT * FROM paragraphs WHERE book_id = ? AND chapter_id IN ($placeholders) ORDER BY physical_page ASC, para_index ASC';
      final rows = _db.select(sql, [bookId, ...targetIds]);
      if (rows.isNotEmpty) {
        final mapped = rows
            .map((r) => ParagraphRecord.fromMap(r))
            .toList(growable: false);
        // 若父章跨页远大于已命中的 chapter_id 段落覆盖，回退区间补全防止漏子节
        final mappedChars = mapped.fold<int>(0, (s, e) => s + e.text.length);
        if (end - start <= 1 || mappedChars >= 120) {
          return mapped;
        }
      }
    }

    // 按页码区间兜底（兼容无显式 parentId 的扁平层级或旧索引数据）
    final fallbackSpill =
        nextBoundary != null && nextBoundary.startPage == end + 1;
    final fallbackEnd = fallbackSpill ? end + 1 : end;
    final ranged = queryRange(start, fallbackEnd);
    if (ranged.isEmpty) return ranged;
    return sliceSectionParagraphs(
      ranged,
      section: chapter,
      nextBoundary: nextBoundary,
      hasSpillProbePage: fallbackSpill,
    );
  }

  /// 在包含边界衔接页或同页多小节的段落列表中，执行行级/段内非破坏性小节边界精切：
  /// - 起始页精切：若当前小节标题出现在起始页某段中后部，自动裁掉标题行之前的上一节残尾；
  /// - 结束页/同页精切：支持跨段及**同一段落内部**精准识别 `nextBoundary` 标题并截断于其前，
  ///   彻底解决同页多短小节重复提取与跨页换节串节问题；
  /// - 跨页探针页保护：当 `hasSpillProbePage == true`（额外探查了 `end + 1` 页）时，
  ///   仅在成功锚定 `nextBoundary` 标题（或本节原区间为空）时保留其前延续文本，绝不误吞下一节整页；
  /// - 兜底安全网：若裁剪后有效文本过短（< 12 字），自动回退到本节原始区间段落，宁全勿漏。
  static List<ParagraphRecord> sliceSectionParagraphs(
    List<ParagraphRecord> paras, {
    required TocNode section,
    required TocNode? nextBoundary,
    bool hasSpillProbePage = false,
  }) {
    if (paras.isEmpty) return paras;

    String normKey(String s) => s
        .toLowerCase()
        .replaceAll(RegExp(r'[\s\u3000·•—–\-_\.:：;；,，。、\(\)（）【】\[\]\|｜■▪□●]'), '');

    String stripHeadingPrefix(String title) {
      return title
          .trim()
          .replaceFirst(
            RegExp(
              r'^(?:第\s*[一二三四五六七八九十百千万零〇两\d]+\s*[篇编部章节]|'
              r'(?:chapter|part|unit|section)\s+[ivx\d\.]+|'
              r'\d+(?:\.\d+){1,2}|'
              r'[一二三四五六七八九十]+、|'
              r'（[一二三四五六七八九十]+）|'
              r'附\s*[:：])\s*',
              caseSensitive: false,
            ),
            '',
          )
          .trim();
    }

    String extractNumberPrefix(String title) {
      final m = RegExp(
        r'^(第\s*[一二三四五六七八九十百千万零〇两\d]+\s*[篇编部章节]|[一二三四五六七八九十]+、|（[一二三四五六七八九十]+）|附\s*[:：])',
      ).firstMatch(title.trim());
      return m == null ? '' : normKey(m.group(1)!);
    }

    bool lineMatchesTitle(String rawLine, TocNode target) {
      final trimmed = rawLine.trim();
      if (trimmed.isEmpty) return false;
      final normLine = normKey(trimmed);
      if (normLine.isEmpty || normLine.length > 52) return false;
      // 排除正文叙述长句或含句号的交叉引用（如“详见第十节肝硬化。”）
      if (trimmed.contains('。') && normLine.length > 24) return false;
      if (RegExp(r'^(?:详见|参见|参阅|见第|在第|参考第)').hasMatch(trimmed)) {
        return false;
      }

      final fullKey = normKey(target.title);
      final coreKey = normKey(stripHeadingPrefix(target.title));
      final prefixKey = extractNumberPrefix(target.title);

      if (fullKey.length >= 3 &&
          normLine.contains(fullKey) &&
          normLine.length <= fullKey.length + 14) {
        return true;
      }
      if (coreKey.length >= 2) {
        if (normLine == coreKey) return true;
        // 兼容前缀 OCR 轻度变异（如“第十节”识别成“第10节”或“—、”识别成“一、”）
        if (normLine.endsWith(coreKey) &&
            normLine.length <= coreKey.length + 10 &&
            !trimmed.contains('，')) {
          return true;
        }
        // 兼容“一、咳嗽与咳痰”等带编号子目后接冒号或短暂说明
        if (prefixKey.isNotEmpty &&
            normLine.startsWith(prefixKey) &&
            normLine.contains(coreKey) &&
            normLine.length <= fullKey.length + 12) {
          return true;
        }
      }
      // 兼容核心词含单字 OCR 错别字但编号与字数高度吻合（如目录“五、暧气”匹配正文“五、嗳气”）
      if (prefixKey.isNotEmpty &&
          coreKey.length >= 2 &&
          normLine.startsWith(prefixKey) &&
          normLine.length <= fullKey.length + 3 &&
          (normLine.length - fullKey.length).abs() <= 1 &&
          !trimmed.contains('，') &&
          !trimmed.contains('。')) {
        var overlap = 0;
        final restLine = normLine.substring(prefixKey.length);
        for (var i = 0; i < coreKey.length; i++) {
          if (restLine.contains(coreKey[i])) overlap++;
        }
        if (overlap >= (coreKey.length / 2).ceil()) return true;
      }
      return false;
    }

    ParagraphRecord copyWithText(ParagraphRecord orig, String newText) {
      return ParagraphRecord(
        id: orig.id,
        bookId: orig.bookId,
        chapterId: orig.chapterId,
        physicalPage: orig.physicalPage,
        logicalPage: orig.logicalPage,
        paraIndex: orig.paraIndex,
        text: newText,
        bboxes: orig.bboxes,
        tags: orig.tags,
        isSubstantive: orig.isSubstantive,
        headingPath: orig.headingPath,
      );
    }

    final secStart = section.startPage <= section.endPage
        ? section.startPage
        : section.endPage;
    final secEnd = section.endPage >= section.startPage
        ? section.endPage
        : section.startPage;

    final baseRangeParas = paras
        .where((p) => p.physicalPage >= secStart && p.physicalPage <= secEnd)
        .toList(growable: false);

    // 1. 定位本节起始锚点（段落下标 + 段内行下标），仅在起始页（或原起始页为空时的探针首段）搜索
    final allowStartSearchPage = baseRangeParas.isEmpty
        ? (hasSpillProbePage ? secEnd + 1 : secStart)
        : secStart;
    var startParaIdx = 0;
    var startLineIdx = 0;
    var foundStartAnchor = false;
    for (var i = 0; i < paras.length; i++) {
      if (paras[i].physicalPage > allowStartSearchPage) break;
      final lines = paras[i].text.split('\n');
      for (var l = 0; l < lines.length; l++) {
        if (lineMatchesTitle(lines[l], section)) {
          startParaIdx = i;
          startLineIdx = l;
          foundStartAnchor = true;
          break;
        }
      }
      if (foundStartAnchor) break;
    }

    // 2. 定位下一同级/上级边界节点 `nextBoundary` 的起始锚点（支持与本节同段内部截断！）
    var endParaIdx = paras.length;
    var endLineIdx = 0;
    var foundNextAnchor = false;
    if (nextBoundary != null) {
      final nextStart = nextBoundary.startPage;
      for (var i = startParaIdx; i < paras.length; i++) {
        if (paras[i].physicalPage < nextStart) continue;
        final lines = paras[i].text.split('\n');
        final firstLineToCheck = (i == startParaIdx) ? startLineIdx + 1 : 0;
        for (var l = firstLineToCheck; l < lines.length; l++) {
          if (lineMatchesTitle(lines[l], nextBoundary)) {
            endParaIdx = i;
            endLineIdx = l;
            foundNextAnchor = true;
            break;
          }
        }
        if (foundNextAnchor) break;
      }
    }

    // 3. 探针页安全保护：若探测了 end+1 页但未能明确锚定下一节标题，
    //    且本节原 [secStart, secEnd] 区间已有正文，则不吞入整个 end+1 页
    if (hasSpillProbePage && !foundNextAnchor && baseRangeParas.isNotEmpty) {
      var cutoff = paras.length;
      for (var i = startParaIdx; i < paras.length; i++) {
        if (paras[i].physicalPage > secEnd) {
          cutoff = i;
          break;
        }
      }
      endParaIdx = cutoff;
      endLineIdx = 0;
    }

    // 4. 组装精切后的段落列表（包含段内行级切片）
    final out = <ParagraphRecord>[];
    if (foundNextAnchor && endParaIdx == startParaIdx) {
      final lines = paras[startParaIdx].text.split('\n');
      if (endLineIdx > startLineIdx) {
        final piece = lines.sublist(startLineIdx, endLineIdx).join('\n').trim();
        if (piece.isNotEmpty) {
          out.add(copyWithText(paras[startParaIdx], piece));
        }
      }
    } else {
      for (var i = startParaIdx; i < endParaIdx && i < paras.length; i++) {
        if (i == startParaIdx && foundStartAnchor && startLineIdx > 0) {
          final lines = paras[i].text.split('\n');
          final piece = lines.sublist(startLineIdx).join('\n').trim();
          if (piece.isNotEmpty) {
            out.add(copyWithText(paras[i], piece));
          }
        } else {
          out.add(paras[i]);
        }
      }
      if (foundNextAnchor && endParaIdx < paras.length && endLineIdx > 0) {
        final lines = paras[endParaIdx].text.split('\n');
        final piece = lines.sublist(0, endLineIdx).join('\n').trim();
        if (piece.isNotEmpty) {
          out.add(copyWithText(paras[endParaIdx], piece));
        }
      }
    }

    final outChars = out.fold<int>(
      0,
      (s, e) => s + e.text.replaceAll(RegExp(r'\s+'), '').length,
    );
    if (outChars >= 12) {
      return out;
    }

    // 兜底：若精切过头（例如标题位于页尾且无后续页），回退到本节原始区间段落
    return baseRangeParas.isNotEmpty ? baseRangeParas : paras;
  }

  List<ParagraphRecord> listBookParagraphs(String bookId, {bool substantiveOnly = false}) {
    final sql = substantiveOnly
        ? 'SELECT * FROM paragraphs WHERE book_id = ? AND is_substantive = 1 ORDER BY physical_page ASC, para_index ASC'
        : 'SELECT * FROM paragraphs WHERE book_id = ? ORDER BY physical_page ASC, para_index ASC';
    return _db
        .select(sql, [bookId])
        .map((r) => ParagraphRecord.fromMap(r))
        .toList(growable: false);
  }

  /// 毫秒级单页段落查询（命中复合索引 `idx_para_book_page`），供知识点「一键定位原文」实时匹配段落坐标框。
  List<ParagraphRecord> listPageParagraphs(String bookId, int physicalPage) {
    return _db
        .select(
          'SELECT * FROM paragraphs WHERE book_id = ? AND physical_page = ? ORDER BY para_index ASC',
          [bookId, physicalPage],
        )
        .map((r) => ParagraphRecord.fromMap(r))
        .toList(growable: false);
  }

  /// 为指定知识点在目标物理页上精准匹配最佳原书段落及其高亮坐标框（优先 `quote` 子串，其次双字 bigram 重叠）。
  ParagraphRecord? matchParagraphForKeyPoint(
    String bookId,
    ChapterKeyPoint kp,
  ) {
    final pageParas = listPageParagraphs(bookId, kp.page);
    if (pageParas.isEmpty) return null;

    String norm(String s) => s
        .toLowerCase()
        .replaceAll(RegExp(r'[\s\u3000·•—–\-_\.:：;；,，。、!！?？\(\)（）【】\[\]“”"\x27]'), '');

    final qNorm = norm(kp.quote);
    final tNorm = norm(kp.title);

    Set<String> bigrams(String s) {
      final out = <String>{};
      for (var i = 0; i + 1 < s.length; i++) {
        out.add(s.substring(i, i + 2));
      }
      return out;
    }

    final qGrams = qNorm.length >= 4 ? bigrams(qNorm) : const <String>{};
    final tGrams = tNorm.length >= 4 ? bigrams(tNorm) : const <String>{};

    ParagraphRecord? best;
    var bestScore = 0.0;

    for (final para in pageParas) {
      final pNorm = norm(para.text);
      if (pNorm.isEmpty) continue;
      var score = 0.0;

      if (qNorm.length >= 6) {
        if (pNorm.contains(qNorm)) {
          score += 100.0;
        } else {
          // 滑动取 quote 片段检查直接子串命中
          final probeLen = qNorm.length >= 16 ? 12 : (qNorm.length ~/ 2).clamp(4, 12);
          final headProbe = qNorm.substring(0, probeLen);
          final tailProbe = qNorm.substring(qNorm.length - probeLen);
          if (pNorm.contains(headProbe)) score += 45.0;
          if (pNorm.contains(tailProbe)) score += 35.0;
          if (qGrams.isNotEmpty) {
            final pGrams = bigrams(pNorm);
            var hit = 0;
            for (final g in qGrams) {
              if (pGrams.contains(g)) hit++;
            }
            score += (hit / qGrams.length) * 55.0;
          }
        }
      }

      if (tGrams.isNotEmpty) {
        final pGrams = bigrams(pNorm);
        var hit = 0;
        for (final g in tGrams) {
          if (pGrams.contains(g)) hit++;
        }
        score += (hit / tGrams.length) * 18.0;
      }

      if (score > bestScore) {
        bestScore = score;
        best = para;
      }
    }

    return bestScore >= 6.0 ? best : pageParas.first;
  }

  // ---- Millisecond FTS5 Full-Text Search (<10ms target) ----
  SearchResultBundle searchParagraphs(
    String rawQuery, {
    SearchFilterKind filter = SearchFilterKind.all,
    String? bookId,
    bool substantiveOnly = true,
    int limit = 40,
  }) {
    final sw = Stopwatch()..start();
    final built = buildFtsQuery(rawQuery);
    if (built.matchExpr.isEmpty) {
      sw.stop();
      return SearchResultBundle(
        query: rawQuery,
        hits: const [],
        elapsedMicros: sw.elapsedMicroseconds,
      );
    }

    final whereParts = <String>['paragraphs_fts MATCH ?'];
    final args = <Object?>[built.matchExpr];

    if (substantiveOnly) {
      whereParts.add('p.is_substantive = 1');
    }
    if (bookId != null && bookId.isNotEmpty) {
      whereParts.add('p.book_id = ?');
      args.add(bookId);
    } else {
      whereParts.add("b.library_space = 'professional'");
    }
    if (filter != SearchFilterKind.all) {
      whereParts.add("instr(',' || p.tags || ',', ?) > 0");
      args.add(',${filter.code},');
    }

    args.add(limit);

    final sql = '''
SELECT
  p.*,
  b.title AS book_title,
  b.pdf_path AS book_pdf_path,
  b.discipline AS book_discipline,
  b.page_offset AS book_page_offset,
  COALESCE(t.title, p.heading_path, '') AS chapter_title,
  bm25(paragraphs_fts) AS rank_score
FROM paragraphs_fts
JOIN paragraphs p ON p.id = paragraphs_fts.paragraph_id
JOIN books b ON b.id = p.book_id
LEFT JOIN toc_nodes t ON t.id = p.chapter_id
WHERE ${whereParts.join(' AND ')}
ORDER BY rank_score ASC
LIMIT ?
''';

    List<Row> rows;
    try {
      rows = _db.select(sql, args);
    } catch (_) {
      // Fallback safely if FTS5 syntax hits unusual punctuation.
      final likePattern = '%${rawQuery.trim()}%';
      final fallbackWhere = <String>['p.text LIKE ?'];
      final fallbackArgs = <Object?>[likePattern];
      if (substantiveOnly) fallbackWhere.add('p.is_substantive = 1');
      if (bookId != null && bookId.isNotEmpty) {
        fallbackWhere.add('p.book_id = ?');
        fallbackArgs.add(bookId);
      } else {
        fallbackWhere.add("b.library_space = 'professional'");
      }
      if (filter != SearchFilterKind.all) {
        fallbackWhere.add("instr(',' || p.tags || ',', ?) > 0");
        fallbackArgs.add(',${filter.code},');
      }
      fallbackArgs.add(limit);
      rows = _db.select('''
SELECT
  p.*,
  b.title AS book_title,
  b.pdf_path AS book_pdf_path,
  b.discipline AS book_discipline,
  b.page_offset AS book_page_offset,
  COALESCE(t.title, p.heading_path, '') AS chapter_title,
  -1.0 AS rank_score
FROM paragraphs p
JOIN books b ON b.id = p.book_id
LEFT JOIN toc_nodes t ON t.id = p.chapter_id
WHERE ${fallbackWhere.join(' AND ')}
LIMIT ?
''', fallbackArgs);
    }

    final hits = rows
        .map(
          (row) => SearchHit(
            paragraph: ParagraphRecord.fromMap(row),
            bookTitle: '${row['book_title'] ?? ''}',
            bookPdfPath: '${row['book_pdf_path'] ?? ''}',
            discipline: '${row['book_discipline'] ?? '通用学术'}',
            chapterTitle: '${row['chapter_title'] ?? ''}',
            pageOffset: (row['book_page_offset'] as num?)?.toInt() ?? 0,
            score: -((row['rank_score'] as num?)?.toDouble() ?? 0.0),
            matchedTerms: built.highlightTerms,
          ),
        )
        .toList(growable: false);
    sw.stop();
    return SearchResultBundle(
      query: rawQuery,
      hits: hits,
      elapsedMicros: sw.elapsedMicroseconds,
    );
  }

  /// Broadened recall for natural-language AI questions (extracts salient terms
  /// and executes OR-scored FTS5 lookup so long questions still recall Top-K chunks).
  /// 支持通过 [chapterIds] 优先在用户指定的章/节范围内精准召回，再在不足时回退全书补齐。
  List<SearchHit> recallEvidenceForQuestion(
    String question, {
    String? bookId,
    Set<String>? chapterIds,
    int limit = 6,
  }) {
    final trimmed = question.trim();
    if (trimmed.isEmpty) return const [];

    final hasChapterScope = chapterIds != null && chapterIds.isNotEmpty;

    // 剥离结构化定位短语与高频问答虚词，避免“第五章/第100个/知识点/是什么”淹没核心术语
    final strippedForTerms = _normalizeQueryChars(trimmed)
        .replaceAll(
          RegExp(r'第\s*(?:\d+|[零〇一二两三四五六七八九十百千万]+)\s*[篇编部章节页个条项]'),
          ' ',
        )
        .replaceAll(RegExp(r'[pP]\.?\s*\d{1,5}'), ' ')
        .replaceAll(
          RegExp(r'知识点|要点|考点|条目|重点|目录|倒数|最后|前面|一下|请问|告诉我|帮我查'),
          ' ',
        );

    // First try direct strict query (only when no narrow chapter filter is requested)
    final direct = hasChapterScope
        ? SearchResultBundle(query: trimmed, hits: const [], elapsedMicros: 0)
        : searchParagraphs(
            trimmed,
            bookId: bookId,
            substantiveOnly: true,
            limit: limit,
          );
    if (direct.hits.length >= 3) return direct.hits;

    // Otherwise extract salient keywords/bigrams and score with OR across FTS5
    const stopWords = {
      '什么', '怎么', '如何', '哪些', '为什', '是否', '可以', '应该', '需要', '请问',
      '一下', '多少', '以及', '关于', '这个', '那个', '我们', '你们', '他们', '进行',
      '主要', '包括', '特点', '原则', '标准', '指南', '书里', '原文', '依据', '内容',
      '介绍', '详细', '讲解', '说明', '总结', '概括', '归纳', '整理', '列出', '具体',
      '相关', '意思', '含义', '属于', '在第', '第几', '几页', '哪页', '讲了', '说了',
      '写了', '提到', '问题', '追问', '本书', '全书', '这本', '书中',
    };

    final terms = <String>[];
    for (final m in RegExp(r'[a-z0-9]+(?:[.\-/+][a-z0-9]+)*').allMatches(strippedForTerms)) {
      final w = m.group(0)!;
      if (w.length >= 2 && !terms.contains(w)) terms.add(w);
    }
    for (final m in RegExp(r'[\u4e00-\u9fff]{2,}').allMatches(strippedForTerms)) {
      final run = m.group(0)!;
      final runes = run.runes.toList(growable: false);
      for (var i = 0; i + 1 < runes.length; i++) {
        final bg = String.fromCharCode(runes[i]) + String.fromCharCode(runes[i + 1]);
        if (!stopWords.contains(bg) && !terms.contains(bg)) {
          terms.add(bg);
        }
      }
    }

    if (terms.isEmpty) return direct.hits;

    List<SearchHit> runScopedOrQuery({Set<String>? onlyChapters}) {
      final matchExpr = terms.take(24).map((t) => '"$t"').join(' OR ');
      final whereParts = <String>['paragraphs_fts MATCH ?', 'p.is_substantive = 1'];
      final args = <Object?>[matchExpr];
      if (bookId != null && bookId.isNotEmpty) {
        whereParts.add('p.book_id = ?');
        args.add(bookId);
      }
      if (onlyChapters != null && onlyChapters.isNotEmpty) {
        final placeholders = List.filled(onlyChapters.length, '?').join(', ');
        whereParts.add('p.chapter_id IN ($placeholders)');
        args.addAll(onlyChapters);
      }
      args.add(limit * 4);

      try {
        final rows = _db.select('''
SELECT
  p.*,
  b.title AS book_title,
  b.pdf_path AS book_pdf_path,
  b.discipline AS book_discipline,
  b.page_offset AS book_page_offset,
  COALESCE(t.title, p.heading_path, '') AS chapter_title,
  bm25(paragraphs_fts) AS rank_score
FROM paragraphs_fts
JOIN paragraphs p ON p.id = paragraphs_fts.paragraph_id
JOIN books b ON b.id = p.book_id
LEFT JOIN toc_nodes t ON t.id = p.chapter_id
WHERE ${whereParts.join(' AND ')}
ORDER BY rank_score ASC
LIMIT ?
''', args);

        final scored = <SearchHit>[];
        for (final row in rows) {
          final para = ParagraphRecord.fromMap(row);
          final normText = _normalizeQueryChars('${para.headingPath} ${para.text}');
          var overlap = 0;
          for (final t in terms) {
            if (normText.contains(t)) overlap++;
          }
          final minNeeded = terms.length <= 2 ? 1 : 2;
          if (overlap < minNeeded) continue;
          final chapterBonus =
              (hasChapterScope && chapterIds.contains(para.chapterId)) ? 25.0 : 0.0;
          scored.add(
            SearchHit(
              paragraph: para,
              bookTitle: '${row['book_title'] ?? ''}',
              bookPdfPath: '${row['book_pdf_path'] ?? ''}',
              discipline: '${row['book_discipline'] ?? '通用学术'}',
              chapterTitle: '${row['chapter_title'] ?? ''}',
              pageOffset: (row['book_page_offset'] as num?)?.toInt() ?? 0,
              score:
                  overlap * 10.0 +
                  chapterBonus -
                  ((row['rank_score'] as num?)?.toDouble() ?? 0.0),
              matchedTerms: terms.where(normText.contains).toList(growable: false),
            ),
          );
        }
        scored.sort((a, b) => b.score.compareTo(a.score));
        return scored;
      } catch (_) {
        return const [];
      }
    }

    final scopedHits = hasChapterScope
        ? runScopedOrQuery(onlyChapters: chapterIds)
        : const <SearchHit>[];
    final broadHits = scopedHits.length >= limit
        ? const <SearchHit>[]
        : runScopedOrQuery();

    final seen = <String>{};
    final merged = <SearchHit>[];
    for (final h in [...scopedHits, ...direct.hits, ...broadHits]) {
      if (seen.add(h.paragraph.id)) {
        merged.add(h);
        if (merged.length >= limit) break;
      }
    }
    return merged;
  }

  // ---- Annotations ----
  List<BookAnnotation> listAnnotations(String bookId, {int? physicalPage}) {
    final rows = physicalPage == null
        ? _db.select(
            'SELECT * FROM annotations WHERE book_id = ? ORDER BY physical_page ASC, created_at DESC',
            [bookId],
          )
        : _db.select(
            'SELECT * FROM annotations WHERE book_id = ? AND physical_page = ? ORDER BY created_at DESC',
            [bookId, physicalPage],
          );
    return rows.map((r) => BookAnnotation.fromMap(r)).toList(growable: false);
  }

  void upsertAnnotation(BookAnnotation ann) {
    _db.execute(
      '''
INSERT INTO annotations(
  id, book_id, chapter_id, physical_page, logical_page, paragraph_id,
  quote, note, bbox_json, created_at, updated_at
) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
ON CONFLICT(id) DO UPDATE SET
  quote = excluded.quote,
  note = excluded.note,
  updated_at = excluded.updated_at
''',
      [
        ann.id,
        ann.bookId,
        ann.chapterId,
        ann.physicalPage,
        ann.logicalPage,
        ann.paragraphId,
        ann.quote,
        ann.note,
        NormalizedBBox.encodeList(ann.bboxes),
        ann.createdAt.toIso8601String(),
        ann.updatedAt.toIso8601String(),
      ],
    );
    final tomb = listDeletedAnnotations()[ann.id];
    if (tomb != null && ann.updatedAt.toUtc().isAfter(tomb.deletedAt)) {
      clearDeletedAnnotation(ann.id);
    }
  }

  void deleteAnnotation(String id, {DateTime? deletedAt}) {
    final cleanId = id.trim();
    if (cleanId.isEmpty) return;
    final rows = _db.select(
      'SELECT book_id FROM annotations WHERE id = ? LIMIT 1',
      [cleanId],
    );
    final bookId = rows.isNotEmpty ? '${rows.first['book_id'] ?? ''}' : '';
    _db.execute('DELETE FROM annotations WHERE id = ?', [cleanId]);
    recordDeletedAnnotation(cleanId, bookId: bookId, deletedAt: deletedAt);
  }

  // ---- Knowledge Point Highlights & Notes (kp_marks) ----
  List<KnowledgePointMark> listKnowledgePointMarks(
    String bookId, {
    String? chapterId,
  }) {
    final rows = (chapterId == null || chapterId.isEmpty)
        ? _db.select(
            'SELECT * FROM kp_marks WHERE book_id = ? ORDER BY created_at ASC',
            [bookId],
          )
        : _db.select(
            'SELECT * FROM kp_marks WHERE book_id = ? AND chapter_id = ? ORDER BY created_at ASC',
            [bookId, chapterId],
          );
    return rows
        .map((r) => KnowledgePointMark.fromMap(r))
        .toList(growable: false);
  }

  void upsertKnowledgePointMark(KnowledgePointMark mark) {
    _db.execute(
      '''
INSERT INTO kp_marks(
  id, book_id, chapter_id, kp_key, target_field, start_offset, end_offset,
  selected_text, color_hex, note, created_at, updated_at
) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
ON CONFLICT(id) DO UPDATE SET
  color_hex = excluded.color_hex,
  note = excluded.note,
  start_offset = excluded.start_offset,
  end_offset = excluded.end_offset,
  selected_text = excluded.selected_text,
  updated_at = excluded.updated_at
''',
      [
        mark.id,
        mark.bookId,
        mark.chapterId,
        mark.kpKey,
        mark.targetField,
        mark.startOffset,
        mark.endOffset,
        mark.selectedText,
        mark.colorHex,
        mark.note,
        mark.createdAt.toUtc().toIso8601String(),
        mark.updatedAt.toUtc().toIso8601String(),
      ],
    );
  }

  void deleteKnowledgePointMark(String id) {
    final cleanId = id.trim();
    if (cleanId.isEmpty) return;
    _db.execute('DELETE FROM kp_marks WHERE id = ?', [cleanId]);
  }

  // ---- Chapter Checks & Wrong Item Ledger ----
  void insertCheckRecord(CheckRecord rec) {
    upsertCheckRecord(rec);
  }

  void upsertCheckRecord(CheckRecord rec) {
    _db.execute(
      '''
INSERT INTO check_records(
  id, book_id, chapter_id, kind, payload_json, wrong_items_json,
  score_correct, score_total, model_id, model_label, created_at
) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
ON CONFLICT(id) DO UPDATE SET
  payload_json = excluded.payload_json,
  wrong_items_json = excluded.wrong_items_json,
  score_correct = excluded.score_correct,
  score_total = excluded.score_total,
  model_id = excluded.model_id,
  model_label = excluded.model_label
''',
      [
        rec.id,
        rec.bookId,
        rec.chapterId,
        rec.kind,
        rec.payloadJson,
        rec.wrongItemsJson,
        rec.scoreCorrect,
        rec.scoreTotal,
        rec.modelId,
        rec.modelLabel,
        rec.createdAt.toIso8601String(),
      ],
    );
  }

  List<CheckRecord> listAllCheckRecordsForBook(String bookId) {
    final rows = _db.select(
      'SELECT * FROM check_records WHERE book_id = ? ORDER BY created_at ASC',
      [bookId],
    );
    return rows.map((r) => CheckRecord.fromMap(r)).toList(growable: false);
  }

  List<CheckRecord> listCheckRecords(String bookId, String chapterId, {String? kind}) {
    final rows = kind == null
        ? _db.select(
            'SELECT * FROM check_records WHERE book_id = ? AND chapter_id = ? ORDER BY created_at DESC LIMIT 20',
            [bookId, chapterId],
          )
        : _db.select(
            'SELECT * FROM check_records WHERE book_id = ? AND chapter_id = ? AND kind = ? ORDER BY created_at DESC LIMIT 20',
            [bookId, chapterId, kind],
          );
    return rows
        .map(
          (r) => CheckRecord(
            id: '${r['id'] ?? ''}',
            bookId: '${r['book_id'] ?? ''}',
            chapterId: '${r['chapter_id'] ?? ''}',
            kind: '${r['kind'] ?? ''}',
            payloadJson: '${r['payload_json'] ?? ''}',
            wrongItemsJson: '${r['wrong_items_json'] ?? '[]'}',
            scoreCorrect: (r['score_correct'] as num?)?.toInt() ?? 0,
            scoreTotal: (r['score_total'] as num?)?.toInt() ?? 0,
            modelId: '${r['model_id'] ?? ''}',
            modelLabel: '${r['model_label'] ?? ''}',
            createdAt: DateTime.tryParse('${r['created_at'] ?? ''}') ?? DateTime.now().toUtc(),
          ),
        )
        .toList(growable: false);
  }

  /// Computes 2–3 dynamic study capsules for the blank Search homepage.
  List<StudyCapsule> computeStudyCapsules([DateTime? now]) {
    final clock = now ?? DateTime.now().toUtc();
    final capsules = <StudyCapsule>[];

    // 1. Due for spaced review
    final dueRows = _db.select('''
SELECT t.id AS ch_id, t.book_id, t.title AS ch_title, t.start_page, t.next_review_at, b.title AS book_title
FROM toc_nodes t
JOIN books b ON b.id = t.book_id
WHERE t.is_substantive = 1 AND t.status = 'verified' AND t.next_review_at IS NOT NULL
ORDER BY t.next_review_at ASC
LIMIT 12
''');
    var dueCount = 0;
    Row? firstDue;
    for (final r in dueRows) {
      final dt = DateTime.tryParse('${r['next_review_at'] ?? ''}');
      if (dt != null && !clock.isBefore(dt)) {
        dueCount++;
        firstDue ??= r;
      }
    }
    if (firstDue != null) {
      capsules.add(
        StudyCapsule(
          kind: 'due_review',
          title: '待复习 ($dueCount 章)',
          subtitle: '${firstDue['book_title']} · ${firstDue['ch_title']}',
          bookId: '${firstDue['book_id']}',
          chapterId: '${firstDue['ch_id']}',
          physicalPage: (firstDue['start_page'] as num?)?.toInt() ?? 1,
        ),
      );
    }

    // 2. Chapters needing review (wrong quiz answers or missing oral points)
    final reviewRows = _db.select('''
SELECT t.id AS ch_id, t.book_id, t.title AS ch_title, t.start_page, b.title AS book_title
FROM toc_nodes t
JOIN books b ON b.id = t.book_id
WHERE t.is_substantive = 1 AND t.status = 'needs_review'
ORDER BY t.sort_order ASC
LIMIT 1
''');
    if (reviewRows.isNotEmpty) {
      final r = reviewRows.first;
      capsules.add(
        StudyCapsule(
          kind: 'wrong_review',
          title: '待复核要点',
          subtitle: '${r['book_title']} · ${r['ch_title']}',
          bookId: '${r['book_id']}',
          chapterId: '${r['ch_id']}',
          physicalPage: (r['start_page'] as num?)?.toInt() ?? 1,
        ),
      );
    }

    // 3. Continue last studied book/chapter
    final lastBookId = getMeta('last_book_id') ?? '';
    final metaChapterId = getMeta('last_chapter_id') ?? '';
    final metaPage = int.tryParse(getMeta('last_page') ?? '') ?? 1;
    final metaActiveAt = DateTime.tryParse(
      getMeta('last_active_at') ?? '',
    )?.toUtc();
    if (lastBookId.isNotEmpty) {
      final book = getBook(lastBookId);
      if (book != null) {
        final bookReadAt = book.lastReadAt?.toUtc();
        final preferBookProgress =
            bookReadAt != null &&
            (metaActiveAt == null || bookReadAt.isAfter(metaActiveAt));
        final lastPage = preferBookProgress ? book.lastReadPage : metaPage;
        final lastChapterId = preferBookProgress &&
                book.lastReadChapterId.isNotEmpty
            ? book.lastReadChapterId
            : (metaChapterId.isNotEmpty
                  ? metaChapterId
                  : book.lastReadChapterId);
        final ch = lastChapterId.isNotEmpty ? getTocNode(lastChapterId) : null;
        capsules.add(
          StudyCapsule(
            kind: 'continue',
            title: '继续阅读 · ${book.title}',
            subtitle: ch != null
                ? '${ch.title} · P.${book.toLogicalPage(lastPage) > 0 ? book.toLogicalPage(lastPage) : lastPage}'
                : 'P.$lastPage',
            bookId: book.id,
            chapterId: lastChapterId,
            physicalPage: lastPage,
          ),
        );
      }
    } else {
      final books = listBooks().toList();
      books.sort((a, b) {
        final ta = (a.lastReadAt ?? a.updatedAt).toUtc();
        final tb = (b.lastReadAt ?? b.updatedAt).toUtc();
        return tb.compareTo(ta);
      });
      if (books.isNotEmpty) {
        final b = books.first;
        final nodes = listTocNodes(b.id, substantiveOnly: true);
        final firstCh = nodes.isNotEmpty ? nodes.first : null;
        final hasSavedRead = b.lastReadAt != null && b.lastReadPage >= 1;
        final targetCh = (hasSavedRead && b.lastReadChapterId.isNotEmpty)
            ? (getTocNode(b.lastReadChapterId) ?? firstCh)
            : firstCh;
        final targetPage = hasSavedRead
            ? b.lastReadPage
            : (firstCh?.startPage ?? 1);
        capsules.add(
          StudyCapsule(
            kind: 'continue',
            title: '继续阅读 · ${b.title}',
            subtitle: hasSavedRead
                ? (targetCh != null
                      ? '${targetCh.title} · P.${b.toLogicalPage(targetPage) > 0 ? b.toLogicalPage(targetPage) : targetPage}'
                      : 'P.$targetPage')
                : (firstCh != null ? firstCh.title : '共 ${b.totalPages} 页'),
            bookId: b.id,
            chapterId: targetCh?.id ?? '',
            physicalPage: targetPage,
          ),
        );
      }
    }

    return capsules.take(3).toList(growable: false);
  }

  // ---- Chat Projects & Sessions ----
  List<ChatProject> listChatProjects() {
    final rows = _db.select(
      'SELECT * FROM chat_projects ORDER BY updated_at DESC, created_at DESC',
    );
    return rows.map((r) => ChatProject.fromMap(r)).toList(growable: false);
  }

  ChatProject? getChatProject(String projectId) {
    if (projectId.isEmpty) return null;
    final rows = _db.select('SELECT * FROM chat_projects WHERE id = ?', [projectId]);
    if (rows.isEmpty) return null;
    return ChatProject.fromMap(rows.first);
  }

  void upsertChatProject(ChatProject project) {
    _db.execute(
      '''
INSERT INTO chat_projects(id, name, instruction, book_ids_json, created_at, updated_at)
VALUES (?, ?, ?, ?, ?, ?)
ON CONFLICT(id) DO UPDATE SET
  name = excluded.name,
  instruction = excluded.instruction,
  book_ids_json = excluded.book_ids_json,
  updated_at = excluded.updated_at
''',
      [
        project.id,
        project.name,
        project.instruction,
        jsonEncode(project.bookIds),
        project.createdAt.toIso8601String(),
        project.updatedAt.toIso8601String(),
      ],
    );
  }

  void deleteChatProject(String projectId) {
    final sessions = listChatSessions(projectId: projectId, limit: 10000);
    _db.execute('BEGIN');
    try {
      _db.execute(
        'DELETE FROM qa_turns WHERE session_id IN (SELECT id FROM chat_sessions WHERE project_id = ?)',
        [projectId],
      );
      _db.execute('DELETE FROM chat_sessions WHERE project_id = ?', [projectId]);
      _db.execute('DELETE FROM chat_projects WHERE id = ?', [projectId]);
      _db.execute('COMMIT');
    } catch (_) {
      _db.execute('ROLLBACK');
      rethrow;
    }
    final now = DateTime.now().toUtc();
    _recordDeletedChatEntity(projectId, now);
    for (final s in sessions) {
      _recordDeletedChatEntity(s.id, now);
    }
  }

  List<ChatSession> listChatSessions({String? projectId, int limit = 50}) {
    final rows = projectId == null
        ? _db.select(
            'SELECT * FROM chat_sessions ORDER BY updated_at DESC, created_at DESC LIMIT ?',
            [limit],
          )
        : _db.select(
            'SELECT * FROM chat_sessions WHERE project_id = ? ORDER BY updated_at DESC, created_at DESC LIMIT ?',
            [projectId, limit],
          );
    return rows.map((r) => ChatSession.fromMap(r)).toList(growable: false);
  }

  ChatSession? getChatSession(String sessionId) {
    if (sessionId.isEmpty) return null;
    final rows = _db.select('SELECT * FROM chat_sessions WHERE id = ?', [sessionId]);
    if (rows.isEmpty) return null;
    return ChatSession.fromMap(rows.first);
  }

  int countSessionsInProject(String projectId) {
    final rows = _db.select(
      'SELECT COUNT(*) AS c FROM chat_sessions WHERE project_id = ?',
      [projectId],
    );
    return (rows.first['c'] as num?)?.toInt() ?? 0;
  }

  void upsertChatSession(ChatSession session) {
    _db.execute(
      '''
INSERT INTO chat_sessions(id, project_id, title, created_at, updated_at)
VALUES (?, ?, ?, ?, ?)
ON CONFLICT(id) DO UPDATE SET
  project_id = excluded.project_id,
  title = excluded.title,
  updated_at = excluded.updated_at
''',
      [
        session.id,
        session.projectId,
        session.title,
        session.createdAt.toIso8601String(),
        session.updatedAt.toIso8601String(),
      ],
    );
  }

  void deleteChatSession(String sessionId) {
    _db.execute('BEGIN');
    try {
      _db.execute('DELETE FROM qa_turns WHERE session_id = ?', [sessionId]);
      _db.execute('DELETE FROM chat_sessions WHERE id = ?', [sessionId]);
      _db.execute('COMMIT');
    } catch (_) {
      _db.execute('ROLLBACK');
      rethrow;
    }
    _recordDeletedChatEntity(sessionId, DateTime.now().toUtc());
  }

  List<ChatSession> listAllChatSessions() {
    final rows = _db.select(
      'SELECT * FROM chat_sessions ORDER BY updated_at ASC, created_at ASC',
    );
    return rows.map((r) => ChatSession.fromMap(r)).toList(growable: false);
  }

  List<QaTurn> listAllQaTurns() {
    final rows = _db.select(
      'SELECT * FROM qa_turns ORDER BY created_at ASC, id ASC',
    );
    return rows.map((r) => QaTurn.fromMap(r)).toList(growable: false);
  }

  // ---- QA History ----
  List<QaTurn> listQaTurns({String? sessionId, int limit = 60}) {
    final rows = sessionId == null
        ? _db.select(
            'SELECT * FROM qa_turns ORDER BY created_at ASC LIMIT ?',
            [limit],
          )
        : _db.select(
            'SELECT * FROM qa_turns WHERE session_id = ? ORDER BY created_at ASC LIMIT ?',
            [sessionId, limit],
          );
    return rows.map((r) {
      var cits = <CitationRef>[];
      try {
        final decoded = jsonDecode('${r['citations_json'] ?? '[]'}');
        if (decoded is List) {
          cits = decoded
              .whereType<Map>()
              .map((m) => CitationRef.fromJson(Map<String, dynamic>.from(m)))
              .toList();
        }
      } catch (_) {}
      return QaTurn(
        id: '${r['id'] ?? ''}',
        sessionId: '${r['session_id'] ?? ''}',
        question: '${r['question'] ?? ''}',
        answer: '${r['answer'] ?? ''}',
        modelId: '${r['model_id'] ?? ''}',
        modelLabel: '${r['model_label'] ?? ''}',
        hasEvidence: (r['has_evidence'] as num?)?.toInt() != 0,
        usedGeneralKnowledge: (r['used_general_knowledge'] as num?)?.toInt() == 1,
        citations: cits,
        comparisonAnswer: r['comparison_answer'] as String?,
        comparisonModelLabel: r['comparison_model_label'] as String?,
        createdAt: DateTime.tryParse('${r['created_at'] ?? ''}') ?? DateTime.now().toUtc(),
      );
    }).toList(growable: false);
  }

  void upsertQaTurn(QaTurn turn) {
    _db.execute(
      '''
INSERT INTO qa_turns(
  id, session_id, question, answer, model_id, model_label, has_evidence,
  used_general_knowledge, citations_json, comparison_answer,
  comparison_model_label, created_at
) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
ON CONFLICT(id) DO UPDATE SET
  session_id = excluded.session_id,
  answer = excluded.answer,
  model_id = excluded.model_id,
  model_label = excluded.model_label,
  has_evidence = excluded.has_evidence,
  used_general_knowledge = excluded.used_general_knowledge,
  citations_json = excluded.citations_json,
  comparison_answer = excluded.comparison_answer,
  comparison_model_label = excluded.comparison_model_label
''',
      [
        turn.id,
        turn.sessionId,
        turn.question,
        turn.answer,
        turn.modelId,
        turn.modelLabel,
        turn.hasEvidence ? 1 : 0,
        turn.usedGeneralKnowledge ? 1 : 0,
        jsonEncode(turn.citations.map((c) => c.toJson()).toList()),
        turn.comparisonAnswer,
        turn.comparisonModelLabel,
        turn.createdAt.toIso8601String(),
      ],
    );
  }

  void clearQaTurns({String? sessionId}) {
    if (sessionId == null) {
      _db.execute('DELETE FROM qa_turns');
    } else {
      _db.execute('DELETE FROM qa_turns WHERE session_id = ?', [sessionId]);
    }
  }

  // ---- Cloud Sync Tombstones & Deterministic Fingerprints ----
  static const String _deletedBooksMetaKey = 'cloud_deleted_books_v1';
  static const String _deletedAnnotationsMetaKey =
      'cloud_deleted_annotations_v1';
  static const String _deletedChatsMetaKey = 'cloud_deleted_chats_v1';

  Map<String, DateTime> listDeletedBooks() {
    final raw = getMeta(_deletedBooksMetaKey);
    if (raw == null || raw.trim().isEmpty) return const {};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return const {};
      final out = <String, DateTime>{};
      for (final entry in decoded.entries) {
        final id = '${entry.key}'.trim();
        final dt = DateTime.tryParse('${entry.value ?? ''}');
        if (id.isNotEmpty && dt != null) {
          out[id] = dt.toUtc();
        }
      }
      return out;
    } catch (_) {
      return const {};
    }
  }

  void recordDeletedBook(String bookId, {DateTime? deletedAt}) {
    final cleanId = bookId.trim();
    if (cleanId.isEmpty) return;
    final map = Map<String, DateTime>.from(listDeletedBooks());
    final ts = (deletedAt ?? DateTime.now()).toUtc();
    final prev = map[cleanId];
    if (prev == null || ts.isAfter(prev)) {
      map[cleanId] = ts;
    }
    _saveDeletedBooksMap(map);
  }

  void clearDeletedBook(String bookId) {
    final cleanId = bookId.trim();
    if (cleanId.isEmpty) return;
    final map = Map<String, DateTime>.from(listDeletedBooks());
    if (map.remove(cleanId) != null) {
      _saveDeletedBooksMap(map);
    }
  }

  void _saveDeletedBooksMap(Map<String, DateTime> map) {
    // 保留最近 500 条墓碑记录，避免 app_meta 无限膨胀。
    final entries = map.entries.toList()
      ..sort((a, b) => b.value.compareTo(a.value));
    final trimmed = <String, String>{
      for (final e in entries.take(500))
        e.key: e.value.toUtc().toIso8601String(),
    };
    setMeta(_deletedBooksMetaKey, jsonEncode(trimmed));
  }

  /// 读取全部已删除批注墓碑：`annId -> (bookId, deletedAt)`。
  Map<String, ({String bookId, DateTime deletedAt})> listDeletedAnnotations() {
    final raw = getMeta(_deletedAnnotationsMetaKey);
    if (raw == null || raw.trim().isEmpty) return const {};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return const {};
      final out = <String, ({String bookId, DateTime deletedAt})>{};
      for (final entry in decoded.entries) {
        final id = '${entry.key}'.trim();
        if (id.isEmpty) continue;
        final val = entry.value;
        if (val is Map) {
          final dt = DateTime.tryParse(
            '${val['deletedAt'] ?? val['deleted_at'] ?? ''}',
          );
          if (dt != null) {
            out[id] = (
              bookId: '${val['bookId'] ?? val['book_id'] ?? ''}'.trim(),
              deletedAt: dt.toUtc(),
            );
          }
        } else {
          final dt = DateTime.tryParse('${val ?? ''}');
          if (dt != null) {
            out[id] = (bookId: '', deletedAt: dt.toUtc());
          }
        }
      }
      return out;
    } catch (_) {
      return const {};
    }
  }

  Map<String, DateTime> listDeletedAnnotationsForBook(String bookId) {
    final all = listDeletedAnnotations();
    final out = <String, DateTime>{};
    for (final e in all.entries) {
      if (e.value.bookId.isEmpty || e.value.bookId == bookId) {
        out[e.key] = e.value.deletedAt;
      }
    }
    return out;
  }

  void recordDeletedAnnotation(
    String annotationId, {
    String bookId = '',
    DateTime? deletedAt,
  }) {
    final cleanId = annotationId.trim();
    if (cleanId.isEmpty) return;
    final map = Map<String, ({String bookId, DateTime deletedAt})>.from(
      listDeletedAnnotations(),
    );
    final ts = (deletedAt ?? DateTime.now()).toUtc();
    final prev = map[cleanId];
    if (prev == null || ts.isAfter(prev.deletedAt)) {
      map[cleanId] = (
        bookId: bookId.trim().isNotEmpty
            ? bookId.trim()
            : (prev?.bookId ?? ''),
        deletedAt: ts,
      );
      _saveDeletedAnnotationsMap(map);
    }
  }

  void clearDeletedAnnotation(String annotationId) {
    final cleanId = annotationId.trim();
    if (cleanId.isEmpty) return;
    final map = Map<String, ({String bookId, DateTime deletedAt})>.from(
      listDeletedAnnotations(),
    );
    if (map.remove(cleanId) != null) {
      _saveDeletedAnnotationsMap(map);
    }
  }

  void _saveDeletedAnnotationsMap(
    Map<String, ({String bookId, DateTime deletedAt})> map,
  ) {
    final entries = map.entries.toList()
      ..sort((a, b) => b.value.deletedAt.compareTo(a.value.deletedAt));
    final trimmed = <String, Map<String, String>>{
      for (final e in entries.take(2000))
        e.key: {
          if (e.value.bookId.isNotEmpty) 'bookId': e.value.bookId,
          'deletedAt': e.value.deletedAt.toUtc().toIso8601String(),
        },
    };
    setMeta(_deletedAnnotationsMetaKey, jsonEncode(trimmed));
  }

  Map<String, DateTime> _listDeletedChats() {
    final raw = getMeta(_deletedChatsMetaKey);
    if (raw == null || raw.trim().isEmpty) return const {};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return const {};
      final out = <String, DateTime>{};
      for (final entry in decoded.entries) {
        final id = '${entry.key}'.trim();
        final dt = DateTime.tryParse('${entry.value ?? ''}');
        if (id.isNotEmpty && dt != null) out[id] = dt.toUtc();
      }
      return out;
    } catch (_) {
      return const {};
    }
  }

  void _recordDeletedChatEntity(String id, DateTime deletedAt) {
    final clean = id.trim();
    if (clean.isEmpty) return;
    final map = Map<String, DateTime>.from(_listDeletedChats());
    final prev = map[clean];
    final utc = deletedAt.toUtc();
    if (prev == null || utc.isAfter(prev)) {
      map[clean] = utc;
      final entries = map.entries.toList()
        ..sort((a, b) => b.value.compareTo(a.value));
      setMeta(
        _deletedChatsMetaKey,
        jsonEncode({
          for (final e in entries.take(1000))
            e.key: e.value.toUtc().toIso8601String(),
        }),
      );
    }
  }

  /// 获取某本书最近一次真实活动时间（涵盖书名/分类/索引更新、翻页进度、知识点提炼、批注增删与复盘测验）。
  DateTime latestBookActivityAt(String bookId) {
    final book = getBook(bookId);
    var latest =
        book?.updatedAt.toUtc() ??
        DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);
    if (book?.indexedAt != null && book!.indexedAt!.toUtc().isAfter(latest)) {
      latest = book.indexedAt!.toUtc();
    }
    if (book?.lastReadAt != null && book!.lastReadAt!.toUtc().isAfter(latest)) {
      latest = book.lastReadAt!.toUtc();
    }
    for (final node in listTocNodes(bookId)) {
      final t = node.summaryUpdatedAt?.toUtc();
      if (t != null && t.isAfter(latest)) latest = t;
    }
    for (final ann in listAnnotations(bookId)) {
      final t = ann.updatedAt.toUtc();
      if (t.isAfter(latest)) latest = t;
    }
    for (final delAt in listDeletedAnnotationsForBook(bookId).values) {
      if (delAt.isAfter(latest)) latest = delAt;
    }
    for (final rec in listAllCheckRecordsForBook(bookId)) {
      final t = rec.createdAt.toUtc();
      if (t.isAfter(latest)) latest = t;
    }
    return latest;
  }

  /// 计算跨端无关本地路径的确定性内容指纹，确保 Windows 与 Android 之间仅在内容真正变化时才触发同步。
  String computeBookSyncHash(String bookId) {
    final book = getBook(bookId);
    if (book == null) return '';
    final cat = listCategories().firstWhere(
      (c) => c.id == book.categoryId,
      orElse: () => LibraryCategory(
        id: book.categoryId.isEmpty ? 'cat_default' : book.categoryId,
        name: '专业文库',
        createdAt: DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
      ),
    );
    final tocs = listTocNodes(bookId);
    final anns = listAnnotations(bookId).toList()
      ..sort((a, b) => a.id.compareTo(b.id));
    final delAnns = listDeletedAnnotationsForBook(bookId).entries.toList()
      ..sort((a, b) => a.key.compareTo(b.key));
    final checks = listAllCheckRecordsForBook(bookId).toList()
      ..sort((a, b) => a.id.compareTo(b.id));
    final paraCount =
        (_db
                .select(
                  'SELECT COUNT(*) AS c FROM paragraphs WHERE book_id = ?',
                  [bookId],
                )
                .first['c'] as num?)
            ?.toInt() ??
        0;

    final bookNorm = Map<String, dynamic>.from(book.toMap())
      ..remove('pdfPath')
      ..remove('coverPath');
    final canonical = {
      'schema': 3,
      'category': {
        'id': cat.id,
        'name': cat.name,
        'discipline': cat.discipline,
        if (cat.librarySpace != LibrarySpace.professional)
          'librarySpace': cat.librarySpace.code,
        'sortOrder': cat.sortOrder,
      },
      'book': bookNorm,
      'paragraphCount': paraCount,
      'tocNodes': tocs.map((t) => t.toMap()).toList(),
      'annotations': anns.map((a) => a.toMap()).toList(),
      if (delAnns.isNotEmpty)
        'deletedAnnotations': {
          for (final e in delAnns) e.key: e.value.toUtc().toIso8601String(),
        },
      'checkRecords': checks.map((c) => c.toMap()).toList(),
    };
    return sha256.convert(utf8.encode(jsonEncode(canonical))).toString();
  }

  // ---- Export / Import / Smart Merge payload for cloud sync, tsnet & .prpak ----
  Map<String, dynamic> exportBookBundleData(String bookId) {
    final book = getBook(bookId);
    if (book == null) throw StateError('Book not found: $bookId');
    final cat = listCategories().firstWhere(
      (c) => c.id == book.categoryId,
      orElse: () => LibraryCategory(
        id: 'cat_default',
        name: '专业文库',
        createdAt: DateTime.now().toUtc(),
      ),
    );
    final tocs = listTocNodes(bookId);
    final paras = listBookParagraphs(bookId);
    final anns = listAnnotations(bookId);
    final delAnns = listDeletedAnnotationsForBook(bookId);
    final checks = listAllCheckRecordsForBook(bookId);
    final kpMarks = listKnowledgePointMarks(bookId);
    return {
      'schema': 3,
      'exportedAt': DateTime.now().toUtc().toIso8601String(),
      'category': cat.toMap(),
      'book': book.toMap(),
      'tocNodes': tocs.map((t) => t.toMap()).toList(),
      'paragraphs': paras.map((p) => p.toMap()).toList(),
      'annotations': anns.map((a) => a.toMap()).toList(),
      'deletedAnnotations': {
        for (final e in delAnns.entries)
          e.key: e.value.toUtc().toIso8601String(),
      },
      'checkRecords': checks.map((c) => c.toMap()).toList(),
      'kpMarks': kpMarks.map((m) => m.toMap()).toList(),
    };
  }

  static Map<String, DateTime> _parseDeletedMap(Object? raw) {
    if (raw is! Map) return const {};
    final out = <String, DateTime>{};
    for (final e in raw.entries) {
      final id = '${e.key}'.trim();
      final val = e.value;
      DateTime? dt;
      if (val is Map) {
        dt = DateTime.tryParse('${val['deletedAt'] ?? val['deleted_at'] ?? ''}');
      } else {
        dt = DateTime.tryParse('${val ?? ''}');
      }
      if (id.isNotEmpty && dt != null) out[id] = dt.toUtc();
    }
    return out;
  }

  PureBook importBookBundleData(
    Map<String, dynamic> bundle, {
    required String localPdfPath,
  }) {
    if (bundle['category'] is Map) {
      upsertCategory(
        LibraryCategory.fromMap(
          Map<String, Object?>.from(bundle['category'] as Map),
        ),
      );
    }
    final rawBook = Map<String, Object?>.from(bundle['book'] as Map);
    rawBook['pdfPath'] = localPdfPath;
    rawBook['pdf_path'] = localPdfPath;
    final book = PureBook.fromMap(rawBook);
    final tocs = ((bundle['tocNodes'] as List?) ?? const [])
        .whereType<Map>()
        .map((m) => TocNode.fromMap(Map<String, Object?>.from(m)))
        .toList();
    final paras = ((bundle['paragraphs'] as List?) ?? const [])
        .whereType<Map>()
        .map((m) => ParagraphRecord.fromMap(Map<String, Object?>.from(m)))
        .toList();
    replaceBookIndex(book: book, tocNodes: tocs, paragraphs: paras);
    clearDeletedBook(book.id);

    final remoteDelAnns = _parseDeletedMap(bundle['deletedAnnotations']);
    for (final e in remoteDelAnns.entries) {
      recordDeletedAnnotation(e.key, bookId: book.id, deletedAt: e.value);
    }
    final mergedDelAnns = listDeletedAnnotationsForBook(book.id);

    for (final rawAnn in (bundle['annotations'] as List?) ?? const []) {
      if (rawAnn is Map) {
        final ann = BookAnnotation.fromMap(Map<String, Object?>.from(rawAnn));
        final delAt = mergedDelAnns[ann.id];
        if (delAt != null && !ann.updatedAt.toUtc().isAfter(delAt)) {
          continue;
        }
        upsertAnnotation(ann);
      }
    }
    for (final rawCheck in (bundle['checkRecords'] as List?) ?? const []) {
      if (rawCheck is Map) {
        upsertCheckRecord(
          CheckRecord.fromMap(Map<String, Object?>.from(rawCheck)),
        );
      }
    }
    for (final rawMark in (bundle['kpMarks'] as List?) ?? const []) {
      if (rawMark is Map) {
        upsertKnowledgePointMark(
          KnowledgePointMark.fromMap(Map<String, Object?>.from(rawMark)),
        );
      }
    }
    return book;
  }

  /// 双向无损合并远端书册数据包（含导入资料元信息、目录章节、提炼的知识点、阅读页码进度、批注及墓碑与复盘记录）：
  /// - 若本机无本书，直接全量导入并建好 FTS5 索引；
  /// - 若两端皆有本书，按章节逐一保留并合并两端分别提炼出的知识点（冲突时取 summaryUpdatedAt 较新者），
  ///   按 updatedAt 保留最新书名/分类/页码偏移，按 lastReadAt LWW 取较新阅读页码，
  ///   并对批注结合删除墓碑过滤合并（彻底杜绝已删批注复活）。
  PureBook mergeBookBundleData(
    Map<String, dynamic> remoteBundle, {
    required String localPdfPath,
  }) {
    if (remoteBundle['category'] is Map) {
      upsertCategory(
        LibraryCategory.fromMap(
          Map<String, Object?>.from(remoteBundle['category'] as Map),
        ),
      );
    }
    final rawRemoteBook = Map<String, Object?>.from(
      remoteBundle['book'] as Map,
    );
    rawRemoteBook['pdfPath'] = localPdfPath;
    rawRemoteBook['pdf_path'] = localPdfPath;
    final remoteBook = PureBook.fromMap(rawRemoteBook);

    final localBook = getBook(remoteBook.id);
    if (localBook == null) {
      return importBookBundleData(remoteBundle, localPdfPath: localPdfPath);
    }

    final localTocs = listTocNodes(localBook.id);
    final localParas = listBookParagraphs(localBook.id);
    final localAnns = listAnnotations(localBook.id);
    final localChecks = listAllCheckRecordsForBook(localBook.id);

    final remoteTocs = ((remoteBundle['tocNodes'] as List?) ?? const [])
        .whereType<Map>()
        .map((m) => TocNode.fromMap(Map<String, Object?>.from(m)))
        .toList();
    final remoteParas = ((remoteBundle['paragraphs'] as List?) ?? const [])
        .whereType<Map>()
        .map((m) => ParagraphRecord.fromMap(Map<String, Object?>.from(m)))
        .toList();
    final remoteAnns = ((remoteBundle['annotations'] as List?) ?? const [])
        .whereType<Map>()
        .map((m) => BookAnnotation.fromMap(Map<String, Object?>.from(m)))
        .toList();
    final remoteChecks = ((remoteBundle['checkRecords'] as List?) ?? const [])
        .whereType<Map>()
        .map((m) => CheckRecord.fromMap(Map<String, Object?>.from(m)))
        .toList();

    // 1. 合并书籍元信息与精确阅读进度（按 lastReadAt LWW 独立决策，支持往回翻页重看）
    final remoteMetaNewer = remoteBook.updatedAt.toUtc().isAfter(
      localBook.updatedAt.toUtc(),
    );
    final localIdxTime = localBook.indexedAt?.toUtc();
    final remoteIdxTime = remoteBook.indexedAt?.toUtc();
    final preferRemoteIndex =
        (localParas.isEmpty && remoteParas.isNotEmpty) ||
        (localTocs.isEmpty && remoteTocs.isNotEmpty) ||
        (remoteIdxTime != null &&
            (localIdxTime == null || remoteIdxTime.isAfter(localIdxTime)) &&
            remoteTocs.isNotEmpty);

    final localReadAt = localBook.lastReadAt?.toUtc();
    final remoteReadAt = remoteBook.lastReadAt?.toUtc();
    final useRemoteReadProgress =
        remoteReadAt != null &&
        (localReadAt == null || remoteReadAt.isAfter(localReadAt));

    final primaryBook = remoteMetaNewer ? remoteBook : localBook;
    final secondaryBook = remoteMetaNewer ? localBook : remoteBook;
    final effectivePdfPath = localPdfPath.isNotEmpty
        ? localPdfPath
        : localBook.pdfPath;
    final mergedBook = PureBook(
      id: localBook.id,
      categoryId: primaryBook.categoryId.isNotEmpty
          ? primaryBook.categoryId
          : secondaryBook.categoryId,
      title: primaryBook.title.isNotEmpty
          ? primaryBook.title
          : secondaryBook.title,
      author: primaryBook.author.isNotEmpty
          ? primaryBook.author
          : secondaryBook.author,
      discipline: primaryBook.discipline.isNotEmpty
          ? primaryBook.discipline
          : secondaryBook.discipline,
      librarySpace: primaryBook.librarySpace,
      format: primaryBook.format != BookFormat.pdf
          ? primaryBook.format
          : secondaryBook.format,
      coverPath: localBook.coverPath.isNotEmpty
          ? localBook.coverPath
          : remoteBook.coverPath,
      pdfPath: effectivePdfPath,
      pdfSha256: primaryBook.pdfSha256.isNotEmpty
          ? primaryBook.pdfSha256
          : secondaryBook.pdfSha256,
      pdfBytes: primaryBook.pdfBytes > 0
          ? primaryBook.pdfBytes
          : secondaryBook.pdfBytes,
      totalPages: preferRemoteIndex
          ? (remoteBook.totalPages > 0
                ? remoteBook.totalPages
                : localBook.totalPages)
          : (localBook.totalPages > 0
                ? localBook.totalPages
                : remoteBook.totalPages),
      pageOffset: primaryBook.pageOffset,
      substantivePages: preferRemoteIndex
          ? remoteBook.substantivePages
          : localBook.substantivePages,
      skippedPages: preferRemoteIndex
          ? remoteBook.skippedPages
          : localBook.skippedPages,
      indexedAt: preferRemoteIndex
          ? (remoteIdxTime ?? localIdxTime)
          : (localIdxTime ?? remoteIdxTime),
      createdAt:
          localBook.createdAt.toUtc().isBefore(remoteBook.createdAt.toUtc())
          ? localBook.createdAt
          : remoteBook.createdAt,
      updatedAt: remoteMetaNewer ? remoteBook.updatedAt : localBook.updatedAt,
      lastReadPage: useRemoteReadProgress
          ? remoteBook.lastReadPage
          : localBook.lastReadPage,
      lastReadChapterId: useRemoteReadProgress
          ? remoteBook.lastReadChapterId
          : localBook.lastReadChapterId,
      lastReadProgress: useRemoteReadProgress
          ? remoteBook.lastReadProgress
          : localBook.lastReadProgress,
      lastReadAt: useRemoteReadProgress ? remoteReadAt : localReadAt,
    );

    // 2. 合并目录与每章提炼的知识点：以较新目录为骨架，逐节点无损吸收另一端的知识点与学习状态
    final baseTocs = preferRemoteIndex ? remoteTocs : localTocs;
    final otherTocs = preferRemoteIndex ? localTocs : remoteTocs;
    final mergedTocs = _mergeTocNodes(baseTocs, otherTocs, localBook.id);

    final effectiveParas = preferRemoteIndex
        ? (remoteParas.isNotEmpty ? remoteParas : localParas)
        : (localParas.isNotEmpty ? localParas : remoteParas);

    // 若 pageOffset 与最终书籍元信息不同，同步校正段落逻辑页码
    final normalizedParas = effectiveParas
        .map(
          (para) =>
              para.logicalPage == para.physicalPage - mergedBook.pageOffset
              ? para
              : ParagraphRecord(
                  id: para.id,
                  bookId: para.bookId,
                  chapterId: para.chapterId,
                  physicalPage: para.physicalPage,
                  logicalPage: para.physicalPage - mergedBook.pageOffset,
                  paraIndex: para.paraIndex,
                  text: para.text,
                  bboxes: para.bboxes,
                  tags: para.tags,
                  isSubstantive: para.isSubstantive,
                  headingPath: para.headingPath,
                ),
        )
        .toList(growable: false);

    // 3. 合并单条批注删除墓碑 + 过滤批注
    final remoteDelAnns = _parseDeletedMap(remoteBundle['deletedAnnotations']);
    for (final e in remoteDelAnns.entries) {
      recordDeletedAnnotation(e.key, bookId: localBook.id, deletedAt: e.value);
    }
    final mergedDelAnns = listDeletedAnnotationsForBook(localBook.id);

    final mergedAnnsById = <String, BookAnnotation>{};
    for (final a in localAnns) {
      final delAt = mergedDelAnns[a.id];
      if (delAt != null && !a.updatedAt.toUtc().isAfter(delAt)) {
        continue;
      }
      mergedAnnsById[a.id] = a;
    }
    for (final a in remoteAnns) {
      final delAt = mergedDelAnns[a.id];
      if (delAt != null && !a.updatedAt.toUtc().isAfter(delAt)) {
        continue;
      }
      final existing = mergedAnnsById[a.id];
      if (existing == null ||
          a.updatedAt.toUtc().isAfter(existing.updatedAt.toUtc())) {
        mergedAnnsById[a.id] = a;
      }
    }

    final mergedChecksById = <String, CheckRecord>{
      for (final c in localChecks) c.id: c,
    };
    for (final c in remoteChecks) {
      mergedChecksById.putIfAbsent(c.id, () => c);
    }

    replaceBookIndex(
      book: mergedBook,
      tocNodes: mergedTocs,
      paragraphs: normalizedParas,
    );
    clearDeletedBook(mergedBook.id);

    // 清理本机数据库中已被对端删除且命中墓碑的旧批注
    for (final delId in mergedDelAnns.keys) {
      if (!mergedAnnsById.containsKey(delId)) {
        _db.execute('DELETE FROM annotations WHERE id = ?', [delId]);
      }
    }

    for (final ann in mergedAnnsById.values) {
      upsertAnnotation(ann);
    }
    for (final rec in mergedChecksById.values) {
      upsertCheckRecord(rec);
    }
    // 合并知识点荧光标记与批注（按 updatedAt LWW 无损保留）
    final localMarksById = <String, KnowledgePointMark>{
      for (final m in listKnowledgePointMarks(mergedBook.id)) m.id: m,
    };
    for (final rawMark in (remoteBundle['kpMarks'] as List?) ?? const []) {
      if (rawMark is Map) {
        final rm = KnowledgePointMark.fromMap(
          Map<String, Object?>.from(rawMark),
        );
        final lm = localMarksById[rm.id];
        if (lm == null || rm.updatedAt.toUtc().isAfter(lm.updatedAt.toUtc())) {
          upsertKnowledgePointMark(rm);
        }
      }
    }
    return mergedBook;
  }

  // ---- AI 溯源问答与全局外观工作区状态增量同步 (workspace_state.json) ----

  Map<String, dynamic> exportWorkspaceState({
    Map<String, dynamic>? appearance,
  }) {
    final projects = listChatProjects().toList()
      ..sort((a, b) => a.id.compareTo(b.id));
    final sessions = listAllChatSessions().toList()
      ..sort((a, b) => a.id.compareTo(b.id));
    final turns = listAllQaTurns().toList()
      ..sort((a, b) => a.id.compareTo(b.id));
    final deletedChats = _listDeletedChats().entries.toList()
      ..sort((a, b) => a.key.compareTo(b.key));

    return {
      'format': 'pureread.workspace_state',
      'schema': 1,
      if (appearance != null && appearance.isNotEmpty) 'appearance': appearance,
      'chatProjects': projects.map((p) => p.toMap()).toList(),
      'chatSessions': sessions.map((s) => s.toMap()).toList(),
      'qaTurns': turns.map((t) => t.toMap()).toList(),
      if (deletedChats.isNotEmpty)
        'deletedChats': {
          for (final e in deletedChats)
            e.key: e.value.toUtc().toIso8601String(),
        },
    };
  }

  String computeWorkspaceStateHash({Map<String, dynamic>? appearance}) {
    final payload = exportWorkspaceState(appearance: appearance);
    return sha256.convert(utf8.encode(jsonEncode(payload))).toString();
  }

  /// 将远端 `workspace_state.json` 按 `id` + `updatedAt` 无损合并入库，并返回是否有变更及更新后的外观配置。
  ({bool dbMutated, Map<String, dynamic>? updatedAppearance})
  mergeWorkspaceState(
    Map<String, dynamic> remoteState, {
    Map<String, dynamic>? localAppearance,
  }) {
    var mutated = false;

    final remoteDelChats = _parseDeletedMap(remoteState['deletedChats']);
    for (final e in remoteDelChats.entries) {
      _recordDeletedChatEntity(e.key, e.value);
    }
    final mergedDelChats = _listDeletedChats();

    final localProjects = {for (final p in listChatProjects()) p.id: p};
    for (final raw in (remoteState['chatProjects'] as List?) ?? const []) {
      if (raw is! Map) continue;
      final proj = ChatProject.fromMap(Map<String, Object?>.from(raw));
      if (proj.id.isEmpty) continue;
      final delAt = mergedDelChats[proj.id];
      if (delAt != null && !proj.updatedAt.toUtc().isAfter(delAt)) continue;
      final existing = localProjects[proj.id];
      if (existing == null ||
          proj.updatedAt.toUtc().isAfter(existing.updatedAt.toUtc())) {
        upsertChatProject(proj);
        localProjects[proj.id] = proj;
        mutated = true;
      }
    }
    for (final id in localProjects.keys.toList()) {
      final delAt = mergedDelChats[id];
      final existing = localProjects[id];
      if (delAt != null &&
          existing != null &&
          !existing.updatedAt.toUtc().isAfter(delAt)) {
        _db.execute('DELETE FROM chat_projects WHERE id = ?', [id]);
        mutated = true;
      }
    }

    final localSessions = {for (final s in listAllChatSessions()) s.id: s};
    for (final raw in (remoteState['chatSessions'] as List?) ?? const []) {
      if (raw is! Map) continue;
      final sess = ChatSession.fromMap(Map<String, Object?>.from(raw));
      if (sess.id.isEmpty) continue;
      final delAt = mergedDelChats[sess.id];
      final projDelAt = sess.projectId.isNotEmpty
          ? mergedDelChats[sess.projectId]
          : null;
      if ((delAt != null && !sess.updatedAt.toUtc().isAfter(delAt)) ||
          (projDelAt != null && !sess.updatedAt.toUtc().isAfter(projDelAt))) {
        continue;
      }
      final existing = localSessions[sess.id];
      if (existing == null ||
          sess.updatedAt.toUtc().isAfter(existing.updatedAt.toUtc())) {
        upsertChatSession(sess);
        localSessions[sess.id] = sess;
        mutated = true;
      }
    }
    final validSessionIds = <String>{};
    for (final entry in localSessions.entries) {
      final s = entry.value;
      final delAt = mergedDelChats[s.id];
      final projDelAt = s.projectId.isNotEmpty
          ? mergedDelChats[s.projectId]
          : null;
      if ((delAt != null && !s.updatedAt.toUtc().isAfter(delAt)) ||
          (projDelAt != null && !s.updatedAt.toUtc().isAfter(projDelAt))) {
        _db.execute('DELETE FROM qa_turns WHERE session_id = ?', [s.id]);
        _db.execute('DELETE FROM chat_sessions WHERE id = ?', [s.id]);
        mutated = true;
      } else {
        validSessionIds.add(s.id);
      }
    }

    final localTurns = {for (final t in listAllQaTurns()) t.id: t};
    for (final raw in (remoteState['qaTurns'] as List?) ?? const []) {
      if (raw is! Map) continue;
      final turn = QaTurn.fromMap(Map<String, Object?>.from(raw));
      if (turn.id.isEmpty) continue;
      if (turn.sessionId.isNotEmpty &&
          mergedDelChats.containsKey(turn.sessionId) &&
          !validSessionIds.contains(turn.sessionId)) {
        continue;
      }
      final existing = localTurns[turn.id];
      if (existing == null ||
          (turn.answer.length > existing.answer.length) ||
          (existing.comparisonAnswer == null &&
              turn.comparisonAnswer != null)) {
        upsertQaTurn(turn);
        mutated = true;
      }
    }

    Map<String, dynamic>? nextAppearance;
    if (remoteState['appearance'] is Map) {
      final remoteApp = Map<String, dynamic>.from(
        remoteState['appearance'] as Map,
      );
      final remoteTs = DateTime.tryParse(
        '${remoteApp['updatedAt'] ?? ''}',
      )?.toUtc();
      final localTs = DateTime.tryParse(
        '${localAppearance?['updatedAt'] ?? getMeta('appearance_updated_at') ?? ''}',
      )?.toUtc();
      if (remoteTs != null && (localTs == null || remoteTs.isAfter(localTs))) {
        nextAppearance = remoteApp;
        setMeta('appearance_updated_at', remoteTs.toIso8601String());
      }
    }

    return (dbMutated: mutated, updatedAppearance: nextAppearance);
  }

  static List<TocNode> _mergeTocNodes(
    List<TocNode> baseTocs,
    List<TocNode> otherTocs,
    String bookId,
  ) {
    if (baseTocs.isEmpty) return otherTocs;
    if (otherTocs.isEmpty) return baseTocs;

    String normKey(TocNode n) {
      final cleanTitle = n.title
          .toLowerCase()
          .replaceAll(RegExp(r'[\s\u3000·•—–\-_\.:：;；,，。、\(\)（）]'), '');
      return '$cleanTitle@${n.startPage}';
    }

    final otherById = <String, TocNode>{for (final n in otherTocs) n.id: n};
    final otherByTitlePage = <String, TocNode>{
      for (final n in otherTocs) normKey(n): n,
    };

    int statusRank(ChapterStatus s) => switch (s) {
      ChapterStatus.unstudied => 0,
      ChapterStatus.needsReview => 1,
      ChapterStatus.dueReview => 2,
      ChapterStatus.verified => 3,
    };

    return baseTocs.map((base) {
      final peer = otherById[base.id] ?? otherByTitlePage[normKey(base)];
      if (peer == null) return base;

      // 知识点合并策略：宁留勿丢；双方皆有时取 summaryUpdatedAt 较新者
      final bool usePeerSummary;
      if (base.keyPoints.isEmpty && peer.keyPoints.isNotEmpty) {
        usePeerSummary = true;
      } else if (base.keyPoints.isNotEmpty && peer.keyPoints.isEmpty) {
        usePeerSummary = false;
      } else if (base.keyPoints.isNotEmpty && peer.keyPoints.isNotEmpty) {
        final baseTime = base.summaryUpdatedAt?.toUtc();
        final peerTime = peer.summaryUpdatedAt?.toUtc();
        if (peerTime != null && baseTime != null) {
          usePeerSummary = peerTime.isAfter(baseTime);
        } else if (peerTime != null && baseTime == null) {
          usePeerSummary = true;
        } else {
          usePeerSummary = peer.keyPoints.length > base.keyPoints.length;
        }
      } else {
        usePeerSummary = false;
      }

      // 学习状态合并策略：保留更高核验进度或更晚复习安排
      final baseRank = statusRank(base.status);
      final peerRank = statusRank(peer.status);
      final bool usePeerStatus;
      if (peerRank != baseRank) {
        usePeerStatus = peerRank > baseRank;
      } else if (peer.reviewStage != base.reviewStage) {
        usePeerStatus = peer.reviewStage > base.reviewStage;
      } else if (peer.nextReviewAt != null && base.nextReviewAt != null) {
        usePeerStatus = peer.nextReviewAt!.toUtc().isAfter(
          base.nextReviewAt!.toUtc(),
        );
      } else {
        usePeerStatus = peer.nextReviewAt != null && base.nextReviewAt == null;
      }

      return TocNode(
        id: base.id,
        bookId: bookId,
        parentId: base.parentId,
        title: base.title,
        level: base.level,
        startPage: base.startPage,
        endPage: base.endPage,
        sortOrder: base.sortOrder,
        isSubstantive: base.isSubstantive,
        status: usePeerStatus ? peer.status : base.status,
        manualStatusOverride: usePeerStatus
            ? peer.manualStatusOverride
            : base.manualStatusOverride,
        nextReviewAt: usePeerStatus ? peer.nextReviewAt : base.nextReviewAt,
        reviewStage: usePeerStatus ? peer.reviewStage : base.reviewStage,
        keyPoints: usePeerSummary ? peer.keyPoints : base.keyPoints,
        summaryModelId: usePeerSummary
            ? peer.summaryModelId
            : base.summaryModelId,
        summaryModelLabel: usePeerSummary
            ? peer.summaryModelLabel
            : base.summaryModelLabel,
        summaryUpdatedAt: usePeerSummary
            ? peer.summaryUpdatedAt
            : base.summaryUpdatedAt,
      );
    }).toList(growable: false);
  }

  Map<String, int> libraryStats() {
    final booksCount = (_db.select('SELECT COUNT(*) AS c FROM books').first['c'] as int?) ?? 0;
    final paraCount =
        (_db.select('SELECT COUNT(*) AS c FROM paragraphs WHERE is_substantive = 1').first['c'] as int?) ?? 0;
    final chapterCount =
        (_db.select('SELECT COUNT(*) AS c FROM toc_nodes WHERE is_substantive = 1').first['c'] as int?) ?? 0;
    return {
      'books': booksCount,
      'paragraphs': paraCount,
      'chapters': chapterCount,
    };
  }
}
