import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../../data/models.dart';
import '../../data/pureread_db.dart';
import 'cloud_drive_models.dart';
import 'cloud_drive_provider.dart';
import 'knowledge_markdown_exporter.dart';

/// 远端 `manifest.json` 中单本书的同步摘要条目。
class RemoteManifestBook {
  const RemoteManifestBook({
    required this.bookId,
    required this.title,
    required this.categoryId,
    required this.updatedAt,
    required this.lastActivityAt,
    required this.bundleHash,
    required this.pdfSha256,
    required this.pdfBytes,
    required this.hasRemotePdf,
    required this.chapterCount,
    required this.extractedChapterCount,
    required this.keyPointCount,
    required this.knowledgeFileName,
    this.librarySpace = LibrarySpace.professional,
    this.bookFormat = BookFormat.pdf,
    this.lastReadPage = 1,
    this.lastReadChapterId = '',
    this.lastReadProgress = 0.0,
    this.lastReadAt,
    this.logicalMetaPath = '',
    this.logicalPdfPath = '',
  });

  final String bookId;
  final String title;
  final String categoryId;
  final DateTime updatedAt;
  final DateTime lastActivityAt;
  final String bundleHash;
  final String pdfSha256;
  final int pdfBytes;
  final bool hasRemotePdf;
  final int chapterCount;
  final int extractedChapterCount;
  final int keyPointCount;
  final String knowledgeFileName;
  final LibrarySpace librarySpace;
  final BookFormat bookFormat;
  final int lastReadPage;
  final String lastReadChapterId;
  final double lastReadProgress;
  final DateTime? lastReadAt;
  final String logicalMetaPath;
  final String logicalPdfPath;

  String get remoteSourceFileName => bookFormat == BookFormat.pdf
      ? 'book.pdf'
      : 'book.${bookFormat.primaryExtension}';

  RemoteManifestBook copyWith({
    bool? hasRemotePdf,
    String? pdfSha256,
    int? pdfBytes,
    String? logicalPdfPath,
    DateTime? updatedAt,
  }) {
    final nextHasPdf = hasRemotePdf ?? this.hasRemotePdf;
    return RemoteManifestBook(
      bookId: bookId,
      title: title,
      categoryId: categoryId,
      updatedAt: updatedAt ?? this.updatedAt,
      lastActivityAt: lastActivityAt,
      bundleHash: bundleHash,
      pdfSha256: pdfSha256 ?? this.pdfSha256,
      pdfBytes: pdfBytes ?? this.pdfBytes,
      hasRemotePdf: nextHasPdf,
      chapterCount: chapterCount,
      extractedChapterCount: extractedChapterCount,
      keyPointCount: keyPointCount,
      knowledgeFileName: knowledgeFileName,
      librarySpace: librarySpace,
      bookFormat: bookFormat,
      lastReadPage: lastReadPage,
      lastReadChapterId: lastReadChapterId,
      lastReadProgress: lastReadProgress,
      lastReadAt: lastReadAt,
      logicalMetaPath: logicalMetaPath.isNotEmpty
          ? logicalMetaPath
          : 'books/$bookId/meta.json',
      logicalPdfPath:
          logicalPdfPath ??
          (nextHasPdf ? 'books/$bookId/$remoteSourceFileName' : ''),
    );
  }

  Map<String, dynamic> toJson() => {
    'bookId': bookId,
    'title': title,
    'categoryId': categoryId,
    'updatedAt': updatedAt.toUtc().toIso8601String(),
    'lastActivityAt': lastActivityAt.toUtc().toIso8601String(),
    'bundleHash': bundleHash,
    'pdfSha256': pdfSha256,
    'pdfBytes': pdfBytes,
    'hasRemotePdf': hasRemotePdf,
    'chapterCount': chapterCount,
    'extractedChapterCount': extractedChapterCount,
    'keyPointCount': keyPointCount,
    'knowledgeFileName': knowledgeFileName,
    if (librarySpace != LibrarySpace.professional)
      'librarySpace': librarySpace.code,
    if (bookFormat != BookFormat.pdf) 'bookFormat': bookFormat.code,
    'lastReadPage': lastReadPage,
    if (lastReadChapterId.isNotEmpty) 'lastReadChapterId': lastReadChapterId,
    if (lastReadProgress > 0) 'lastReadProgress': lastReadProgress,
    if (lastReadAt != null) 'lastReadAt': lastReadAt!.toUtc().toIso8601String(),
    'logicalMetaPath': logicalMetaPath.isNotEmpty
        ? logicalMetaPath
        : 'books/$bookId/meta.json',
    if (hasRemotePdf)
      'logicalPdfPath': logicalPdfPath.isNotEmpty
          ? logicalPdfPath
          : 'books/$bookId/$remoteSourceFileName',
  };

  factory RemoteManifestBook.fromJson(Map<String, dynamic> m) {
    final updated =
        DateTime.tryParse('${m['updatedAt'] ?? ''}')?.toUtc() ??
        DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);
    final activity =
        DateTime.tryParse('${m['lastActivityAt'] ?? ''}')?.toUtc() ?? updated;
    final rawPage = (m['lastReadPage'] as num?)?.toInt() ?? 1;
    final parsedId = '${m['bookId'] ?? ''}';
    final hasPdf = m['hasRemotePdf'] == true;
    final rawMetaPath = '${m['logicalMetaPath'] ?? ''}'.trim();
    final rawPdfPath = '${m['logicalPdfPath'] ?? ''}'.trim();
    final fmt = BookFormat.fromCode(
      '${m['bookFormat'] ?? ''}',
      fallbackPath: rawPdfPath,
    );
    final defaultFileName = fmt == BookFormat.pdf
        ? 'book.pdf'
        : 'book.${fmt.primaryExtension}';
    final rawProgress = (m['lastReadProgress'] as num?)?.toDouble() ?? 0.0;
    return RemoteManifestBook(
      bookId: parsedId,
      title: '${m['title'] ?? ''}',
      categoryId: '${m['categoryId'] ?? 'cat_default'}',
      updatedAt: updated,
      lastActivityAt: activity,
      bundleHash: '${m['bundleHash'] ?? ''}',
      pdfSha256: '${m['pdfSha256'] ?? ''}',
      pdfBytes: (m['pdfBytes'] as num?)?.toInt() ?? 0,
      hasRemotePdf: hasPdf,
      chapterCount: (m['chapterCount'] as num?)?.toInt() ?? 0,
      extractedChapterCount: (m['extractedChapterCount'] as num?)?.toInt() ?? 0,
      keyPointCount: (m['keyPointCount'] as num?)?.toInt() ?? 0,
      knowledgeFileName: '${m['knowledgeFileName'] ?? ''}',
      librarySpace: LibrarySpace.fromCode('${m['librarySpace'] ?? ''}'),
      bookFormat: fmt,
      lastReadPage: rawPage < 1 ? 1 : rawPage,
      lastReadChapterId: '${m['lastReadChapterId'] ?? ''}',
      lastReadProgress: rawProgress.isFinite
          ? rawProgress.clamp(0.0, 1.0)
          : 0.0,
      lastReadAt: DateTime.tryParse('${m['lastReadAt'] ?? ''}')?.toUtc(),
      logicalMetaPath: rawMetaPath.isNotEmpty
          ? rawMetaPath
          : (parsedId.isNotEmpty ? 'books/$parsedId/meta.json' : ''),
      logicalPdfPath: rawPdfPath.isNotEmpty
          ? rawPdfPath
          : (hasPdf && parsedId.isNotEmpty
                ? 'books/$parsedId/$defaultFileName'
                : ''),
    );
  }
}

/// 待后台慢车道异步执行的原书文件传输任务（与秒级元数据快车道彻底解耦）。
enum PendingPdfTransferDirection { upload, download }

class PendingPdfTransfer {
  const PendingPdfTransfer({
    required this.direction,
    required this.bookId,
    required this.bookTitle,
    required this.pdfBytes,
    required this.pdfSha256,
    this.localPdfPath = '',
    this.remoteBookFolderId = '',
    this.remotePdfFileId = '',
    this.allowLargePdfUpload = false,
    this.sourceFileName = 'book.pdf',
  });

  final PendingPdfTransferDirection direction;
  final String bookId;
  final String bookTitle;
  final int pdfBytes;
  final String pdfSha256;
  final String localPdfPath;
  final String remoteBookFolderId;
  final String remotePdfFileId;
  final bool allowLargePdfUpload;
  final String sourceFileName;
}

/// 远端 `manifest.json` 完整结构。
class RemoteSyncManifest {
  const RemoteSyncManifest({
    this.schema = 2,
    required this.updatedAt,
    required this.deviceName,
    required this.categories,
    required this.books,
    required this.deletedBooks,
    this.lastActiveBookId = '',
    this.lastActivePage = 1,
    this.lastActiveChapterId = '',
    this.lastActiveAt,
    this.workspaceStateHash = '',
  });

  final int schema;
  final DateTime updatedAt;
  final String deviceName;
  final List<LibraryCategory> categories;
  final Map<String, RemoteManifestBook> books;
  final Map<String, DateTime> deletedBooks;
  final String lastActiveBookId;
  final int lastActivePage;
  final String lastActiveChapterId;
  final DateTime? lastActiveAt;
  final String workspaceStateHash;

  factory RemoteSyncManifest.empty() => RemoteSyncManifest(
    updatedAt: DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
    deviceName: '',
    categories: const [],
    books: const {},
    deletedBooks: const {},
  );

  Map<String, dynamic> toJson() => {
    'format': 'pureread.cloud_sync',
    'schema': schema,
    'updatedAt': updatedAt.toUtc().toIso8601String(),
    'deviceName': deviceName,
    'categories': categories.map((c) => c.toMap()).toList(),
    'books': {for (final e in books.entries) e.key: e.value.toJson()},
    'deletedBooks': {
      for (final e in deletedBooks.entries)
        e.key: e.value.toUtc().toIso8601String(),
    },
    if (lastActiveBookId.isNotEmpty) 'lastActiveBookId': lastActiveBookId,
    if (lastActiveBookId.isNotEmpty) 'lastActivePage': lastActivePage,
    if (lastActiveChapterId.isNotEmpty)
      'lastActiveChapterId': lastActiveChapterId,
    if (lastActiveAt != null)
      'lastActiveAt': lastActiveAt!.toUtc().toIso8601String(),
    if (workspaceStateHash.isNotEmpty) 'workspaceStateHash': workspaceStateHash,
  };

  factory RemoteSyncManifest.fromJson(Map<String, dynamic> m) {
    final cats = ((m['categories'] as List?) ?? const [])
        .whereType<Map>()
        .map((e) => LibraryCategory.fromMap(Map<String, Object?>.from(e)))
        .toList(growable: false);
    final booksMap = <String, RemoteManifestBook>{};
    final rawBooks = m['books'];
    if (rawBooks is Map) {
      for (final entry in rawBooks.entries) {
        if (entry.value is Map) {
          final parsed = RemoteManifestBook.fromJson(
            Map<String, dynamic>.from(entry.value as Map),
          );
          final key = parsed.bookId.isNotEmpty
              ? parsed.bookId
              : '${entry.key}';
          if (key.isNotEmpty) booksMap[key] = parsed;
        }
      }
    }
    final deletedMap = <String, DateTime>{};
    final rawDeleted = m['deletedBooks'];
    if (rawDeleted is Map) {
      for (final entry in rawDeleted.entries) {
        final dt = DateTime.tryParse('${entry.value ?? ''}');
        if (dt != null) deletedMap['${entry.key}'] = dt.toUtc();
      }
    }
    final rawActivePage = (m['lastActivePage'] as num?)?.toInt() ?? 1;
    return RemoteSyncManifest(
      schema: (m['schema'] as num?)?.toInt() ?? 1,
      updatedAt:
          DateTime.tryParse('${m['updatedAt'] ?? ''}')?.toUtc() ??
          DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
      deviceName: '${m['deviceName'] ?? ''}',
      categories: cats,
      books: booksMap,
      deletedBooks: deletedMap,
      lastActiveBookId: '${m['lastActiveBookId'] ?? ''}'.trim(),
      lastActivePage: rawActivePage < 1 ? 1 : rawActivePage,
      lastActiveChapterId: '${m['lastActiveChapterId'] ?? ''}'.trim(),
      lastActiveAt: DateTime.tryParse('${m['lastActiveAt'] ?? ''}')?.toUtc(),
      workspaceStateHash: '${m['workspaceStateHash'] ?? ''}'.trim(),
    );
  }
}

/// PureRead 网盘与 PureCloud `:5245` 双向智能同步引擎：
/// - 支持 `/gdrive/PureSeries/PureRead/`（或 `/pureread/`）多级目录结构：
///   - `manifest.json`（全局同步索引、分类、全局最近阅读状态、工作区哈希与删除墓碑）
///   - `workspace_state.json`（AI 溯源问答项目/会话/对话轮次与非敏感外观偏好，增量免读写）
///   - `books/<bookId>/meta.json`（完整书目、精确翻页进度、目录树、提炼知识点、段落坐标、批注及删除墓碑与复盘记录）
///   - `books/<bookId>/knowledge.md`（本书章节与知识点 Markdown 笔记）
///   - `books/<bookId>/book.pdf`（原书 PDF，按 SHA-256 增量去重；自动同步严格遵守 `<= 200 MB` 红线）
///   - `知识点/<书名_短ID>.md`（人类可读的汇总目录）
class CloudSyncEngine {
  CloudSyncEngine({
    required this.db,
    required this.booksStorageDir,
    String? deviceName,
  }) : deviceName = (deviceName ?? '').trim().isNotEmpty
           ? deviceName!.trim()
           : _defaultDeviceName();

  final PureReadDb db;
  final Directory booksStorageDir;
  final String deviceName;

  static const String manifestFileName = 'manifest.json';
  static const String workspaceStateFileName = 'workspace_state.json';
  static const String readmeFileName = 'README.txt';
  static const String booksSubFolderName = 'books';
  static const String knowledgeSubFolderName = '知识点';

  /// 内存级 `(path, size, mtimeMs) -> sha256` 缓存，消除大体积 PDF 重复全量哈希扫描。
  static final Map<String, ({int length, int mtimeMs, String sha256})>
  _pdfSha256Cache = {};

  static Future<String> _computeCachedFileSha256(File file) async {
    final stat = await file.stat();
    if (stat.type == FileSystemEntityType.notFound || stat.size <= 0) {
      return '';
    }
    final key = file.path;
    final mtimeMs = stat.modified.millisecondsSinceEpoch;
    final hit = _pdfSha256Cache[key];
    if (hit != null && hit.length == stat.size && hit.mtimeMs == mtimeMs) {
      return hit.sha256;
    }
    final computed = (await sha256.bind(file.openRead()).first).toString();
    if (_pdfSha256Cache.length >= 512) {
      _pdfSha256Cache.remove(_pdfSha256Cache.keys.first);
    }
    _pdfSha256Cache[key] = (
      length: stat.size,
      mtimeMs: mtimeMs,
      sha256: computed,
    );
    return computed;
  }

  /// 同名文件防覆盖与选新去重：当直连网盘因多端并发写入出现多个同名清单/元数据时，
  /// 严格选取 `modifiedAt` 最新的一份作为权威源，并按需清理陈旧同名副本。
  static Future<CloudDriveRemoteEntry?> _pickNewestFile(
    CloudDriveClient client,
    List<CloudDriveRemoteEntry> list,
    String name, {
    required bool cleanupDuplicates,
  }) async {
    final matches = list.where((e) => !e.isFolder && e.name == name).toList();
    if (matches.isEmpty) return null;
    if (matches.length == 1) return matches.first;
    matches.sort((a, b) {
      final ta = a.modifiedAt?.millisecondsSinceEpoch ?? 0;
      final tb = b.modifiedAt?.millisecondsSinceEpoch ?? 0;
      if (tb != ta) return tb.compareTo(ta);
      return b.size.compareTo(a.size);
    });
    final winner = matches.first;
    if (cleanupDuplicates) {
      for (var i = 1; i < matches.length; i++) {
        try {
          await client.deleteEntry(matches[i].id);
        } catch (_) {}
      }
    }
    return winner;
  }

  String _baselineMetaKey(CloudDriveClient client, String effectiveFolder) =>
      'cloud_synced_books_v1:${client.provider.name}:$effectiveFolder';

  Set<String> _loadSyncedBookBaseline(String key) {
    final raw = db.getMeta(key);
    if (raw == null || raw.trim().isEmpty) return <String>{};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is List) {
        return decoded
            .map((e) => '$e'.trim())
            .where((s) => s.isNotEmpty)
            .toSet();
      }
    } catch (_) {}
    return <String>{};
  }

  DateTime? _loadSyncedBaselineTimestamp(String key) =>
      DateTime.tryParse(db.getMeta('$key:at') ?? '')?.toUtc();

  void _saveSyncedBookBaseline(String key, Iterable<String> bookIds) {
    final sorted = bookIds.map((e) => e.trim()).where((s) => s.isNotEmpty).toSet().toList()
      ..sort();
    db.setMeta(key, jsonEncode(sorted));
    db.setMeta('$key:at', DateTime.now().toUtc().toIso8601String());
  }

  static String _defaultDeviceName() {
    try {
      final host = Platform.localHostname.trim();
      final os = Platform.isAndroid
          ? 'Android'
          : (Platform.isWindows ? 'Windows' : Platform.operatingSystem);
      return host.isNotEmpty ? '$os-$host' : os;
    } catch (_) {
      return 'PureRead';
    }
  }

  /// 统一幂等确保顶层共享目录 `Pure Series` 及其下的 `PureView`、`PureRead`、`PureNote`
  /// 三个兄弟子文件夹全部就绪，并返回当前目标同步目录条目（默认 `Pure Series/PureRead`
  /// 或 `/gdrive/Pure Series/PureRead`）。
  static Future<CloudDriveRemoteEntry> ensurePureSeriesFolders(
    CloudDriveClient client,
    String folderPath,
  ) async {
    if (client.provider == CloudDriveProvider.pureCloud) {
      final targetPath = migrateLegacySyncFolderPath(
        folderPath,
        isPureCloud: true,
      );
      final segs = targetPath.split('/').where((s) => s.isNotEmpty).toList();
      final mountRoot = segs.isNotEmpty
          ? '/${segs.first}'
          : client.rootParentId;
      final pureSeriesDir = await client.ensureFolder(
        mountRoot,
        kPureSeriesRootFolderName,
      );
      CloudDriveRemoteEntry? pureReadDir;
      for (final appSub in kPureSeriesAppFolderNames) {
        final subEntry = await client.ensureFolder(pureSeriesDir.id, appSub);
        if (appSub == 'PureRead') {
          pureReadDir = subEntry;
        }
      }
      final defaultMountRead = '$mountRoot/$kDefaultDirectCloudSyncFolder';
      if (targetPath == defaultMountRead && pureReadDir != null) {
        return pureReadDir;
      }
      return client.ensureFolder(mountRoot, targetPath);
    }

    // 三大网盘独立直连模式（Google Drive / 夸克网盘 / 阿里云盘）
    final targetRel = migrateLegacySyncFolderPath(
      folderPath,
      isPureCloud: false,
    );
    final pureSeriesDir = await client.ensureFolder(
      client.rootParentId,
      kPureSeriesRootFolderName,
    );
    final existingChildren = await client.listFolder(pureSeriesDir.id);
    final childFolderByName = <String, CloudDriveRemoteEntry>{
      for (final e in existingChildren)
        if (e.isFolder) e.name: e,
    };
    CloudDriveRemoteEntry? pureReadDir;
    for (final appSub in kPureSeriesAppFolderNames) {
      final entry =
          childFolderByName[appSub] ??
          await client.ensureFolder(pureSeriesDir.id, appSub);
      childFolderByName[appSub] = entry;
      if (appSub == 'PureRead') {
        pureReadDir = entry;
      }
    }

    if (targetRel == kDefaultDirectCloudSyncFolder && pureReadDir != null) {
      return pureReadDir;
    }

    final segments = targetRel.split('/').where((s) => s.isNotEmpty).toList();
    if (segments.isNotEmpty && segments.first == kPureSeriesRootFolderName) {
      var cur = pureSeriesDir;
      for (var i = 1; i < segments.length; i++) {
        final seg = segments[i];
        if (i == 1 && childFolderByName.containsKey(seg)) {
          cur = childFolderByName[seg]!;
        } else {
          cur = await client.ensureFolder(cur.id, seg);
        }
      }
      return cur;
    }

    var parentId = client.rootParentId;
    CloudDriveRemoteEntry? current;
    for (final seg in segments) {
      current = await client.ensureFolder(parentId, seg);
      parentId = current.id;
    }
    return current ?? pureReadDir!;
  }

  /// 确保支持多级 `/` 的远端目标根文件夹及 `Pure Series/{PureView, PureRead, PureNote}` 树存在。
  static Future<CloudDriveRemoteEntry> ensureNestedSyncRoot(
    CloudDriveClient client,
    String folderPath,
  ) => ensurePureSeriesFolders(client, folderPath);

  /// 轻量只读探测远端 `manifest.json` 是否存在尚未合入本机的变更（无变化时 0 磁盘写入开销）。
  Future<bool> probeRemoteManifestHasChanges({
    required CloudDriveClient client,
    required String rootFolderName,
    bool syncPdfFiles = true,
    Map<String, dynamic>? localAppearance,
  }) async {
    final isPureCloud = client.provider == CloudDriveProvider.pureCloud;
    final effectiveFolder = migrateLegacySyncFolderPath(
      rootFolderName,
      isPureCloud: isPureCloud,
    );

    String targetFolderId;
    if (isPureCloud) {
      targetFolderId = effectiveFolder;
    } else {
      final segments = effectiveFolder
          .split('/')
          .where((s) => s.isNotEmpty)
          .toList();
      var curParentId = client.rootParentId;
      for (final seg in segments) {
        final items = await client.listFolder(curParentId);
        CloudDriveRemoteEntry? found;
        for (final e in items) {
          if (e.isFolder && e.name == seg) {
            found = e;
            break;
          }
        }
        if (found == null) {
          return false;
        }
        curParentId = found.id;
      }
      targetFolderId = curParentId;
    }

    final rootEntries = await client.listFolder(targetFolderId);
    final manifestEntry = await _pickNewestFile(
      client,
      rootEntries,
      manifestFileName,
      cleanupDuplicates: false,
    );
    if (manifestEntry == null) {
      return false;
    }

    final rawBytes = await client.downloadBytes(manifestEntry.id);
    if (rawBytes.isEmpty) return false;
    final decoded = jsonDecode(utf8.decode(rawBytes));
    if (decoded is! Map) return false;
    final remoteManifest = RemoteSyncManifest.fromJson(
      Map<String, dynamic>.from(decoded),
    );

    // 1. 检查远端删除墓碑或三方基线隐式移除是否会影响本地现有书籍
    final localBooksById = <String, PureBook>{
      for (final b in db.listBooks()) b.id: b,
    };
    for (final delEntry in remoteManifest.deletedBooks.entries) {
      final localBook = localBooksById[delEntry.key];
      if (localBook != null &&
          delEntry.value.isAfter(db.latestBookActivityAt(delEntry.key))) {
        return true;
      }
    }

    final baselineKey = _baselineMetaKey(client, effectiveFolder);
    final baselineIds = _loadSyncedBookBaseline(baselineKey);
    final baselineAt = _loadSyncedBaselineTimestamp(baselineKey);
    for (final bookId in localBooksById.keys) {
      if (!remoteManifest.books.containsKey(bookId) &&
          baselineIds.contains(bookId)) {
        final localAct = db.latestBookActivityAt(bookId);
        if (baselineAt == null || !localAct.isAfter(baselineAt)) {
          return true;
        }
      }
    }

    // 2. 检查远端新书、bundleHash 差异，或远端后台已补齐原书 PDF 而本机尚未下载
    final localDeleted = db.listDeletedBooks();
    for (final entry in remoteManifest.books.entries) {
      final bookId = entry.key;
      final remoteMeta = entry.value;
      final localBook = localBooksById[bookId];
      if (localBook == null) {
        final localDelAt = localDeleted[bookId];
        if (localDelAt == null || !localDelAt.isAfter(remoteMeta.lastActivityAt)) {
          return true;
        }
      } else {
        final localHash = db.computeBookSyncHash(bookId);
        if (localHash != remoteMeta.bundleHash) {
          return true;
        }
        if (syncPdfFiles &&
            remoteMeta.hasRemotePdf &&
            !await _hasMatchingLocalPdf(
              localBook,
              expectedSha256: remoteMeta.pdfSha256,
            )) {
          return true;
        }
      }
    }

    // 3. 检查远端全局最近阅读胶囊状态是否比本机更新
    final remoteActiveAt = remoteManifest.lastActiveAt?.toUtc();
    if (remoteActiveAt != null && remoteManifest.lastActiveBookId.isNotEmpty) {
      final localActiveAt = DateTime.tryParse(
        db.getMeta('last_active_at') ?? '',
      )?.toUtc();
      if (localActiveAt == null || remoteActiveAt.isAfter(localActiveAt)) {
        final localActiveBook = db.getMeta('last_book_id') ?? '';
        final localActivePage =
            int.tryParse(db.getMeta('last_page') ?? '') ?? 1;
        final localActiveCh = db.getMeta('last_chapter_id') ?? '';
        if (localActiveBook != remoteManifest.lastActiveBookId ||
            localActivePage != remoteManifest.lastActivePage ||
            localActiveCh != remoteManifest.lastActiveChapterId) {
          return true;
        }
      }
    }

    // 4. 检查远端 AI 问答工作区与外观状态哈希差异
    if (remoteManifest.workspaceStateHash.isNotEmpty) {
      final localWsHash = db.computeWorkspaceStateHash(
        appearance: localAppearance,
      );
      if (remoteManifest.workspaceStateHash != localWsHash) {
        return true;
      }
    }

    return false;
  }

  Future<CloudSyncReport> sync({
    required CloudDriveClient client,
    String rootFolderName = CloudDriveSyncConfig.defaultRootFolderName,
    CloudSyncMode mode = CloudSyncMode.bidirectional,
    bool syncPdfFiles = true,
    bool allowLargePdfUpload = false,
    bool deferPdfTransfers = false,
    List<PendingPdfTransfer>? outDeferredPdfTransfers,
    Map<String, dynamic>? localAppearance,
    void Function(Map<String, dynamic> updatedAppearance)? onAppearanceMerged,
    CloudSyncCancelToken? cancelToken,
    void Function(CloudSyncProgress progress)? onProgress,
  }) async {
    final sw = Stopwatch()..start();
    final isPureCloud = client.provider == CloudDriveProvider.pureCloud;
    final effectiveFolder = migrateLegacySyncFolderPath(
      rootFolderName,
      isPureCloud: isPureCloud,
    );
    final displayPath = effectiveFolder.startsWith('/')
        ? effectiveFolder
        : '/$effectiveFolder';
    final allowDuplicateCleanup = mode != CloudSyncMode.pullRemote;

    void reportProgress(
      String stage,
      double ratio, {
      String detail = '',
      int completed = 0,
      int total = 0,
    }) {
      onProgress?.call(
        CloudSyncProgress(
          stage: stage,
          progress: ratio.clamp(0.0, 1.0),
          detail: detail,
          completedItems: completed,
          totalItems: total,
        ),
      );
    }

    cancelToken?.throwIfCancelled();
    reportProgress('正在连接${client.provider.label}并定位 $displayPath…', 0.05);

    // 1. 统一幂等确保 Pure Series/{PureView, PureRead, PureNote} 目录树及 books / 知识点 子目录存在
    final rootDir = await ensurePureSeriesFolders(client, effectiveFolder);
    cancelToken?.throwIfCancelled();
    final rootEntries = await client.listFolder(rootDir.id);
    CloudDriveRemoteEntry? findFolderIn(
      List<CloudDriveRemoteEntry> list,
      String name,
    ) {
      for (final e in list) {
        if (e.isFolder && e.name == name) return e;
      }
      return null;
    }

    final booksDirEntry =
        findFolderIn(rootEntries, booksSubFolderName) ??
        await client.ensureFolder(rootDir.id, booksSubFolderName);
    final knowledgeDirEntry =
        findFolderIn(rootEntries, knowledgeSubFolderName) ??
        await client.ensureFolder(rootDir.id, knowledgeSubFolderName);
    final manifestEntry = await _pickNewestFile(
      client,
      rootEntries,
      manifestFileName,
      cleanupDuplicates: allowDuplicateCleanup,
    );
    final workspaceEntry = await _pickNewestFile(
      client,
      rootEntries,
      workspaceStateFileName,
      cleanupDuplicates: allowDuplicateCleanup,
    );
    final readmeEntry = await _pickNewestFile(
      client,
      rootEntries,
      readmeFileName,
      cleanupDuplicates: false,
    );

    // 首次初始化时写入可读 README.txt（仅拉取模式不改写远端）
    if (readmeEntry == null && mode != CloudSyncMode.pullRemote) {
      try {
        await client.uploadBytes(
          parentId: rootDir.id,
          fileName: readmeFileName,
          bytes: utf8.encode(KnowledgeMarkdownExporter.folderReadmeText),
          mimeType: 'text/plain',
        );
      } catch (_) {}
    }

    // 2. 拉取远端 manifest.json（网络/鉴权异常严禁吞错当成空清单，防止覆盖冲掉云端书籍）
    reportProgress('正在读取云端同步清单…', 0.12);
    RemoteSyncManifest remoteManifest = RemoteSyncManifest.empty();
    var remoteManifestLoaded = false;
    if (manifestEntry != null) {
      final rawBytes = await client.downloadBytes(manifestEntry.id);
      final rawText = utf8.decode(rawBytes, allowMalformed: true).trim();
      if (rawText.isNotEmpty) {
        final decoded = jsonDecode(rawText);
        if (decoded is Map) {
          remoteManifest = RemoteSyncManifest.fromJson(
            Map<String, dynamic>.from(decoded),
          );
          remoteManifestLoaded = true;
        }
      }
    }

    final baselineKey = _baselineMetaKey(client, effectiveFolder);
    final baselineBookIds = _loadSyncedBookBaseline(baselineKey);
    final baselineSyncedAt = _loadSyncedBaselineTimestamp(baselineKey);

    // 3. 同步合并分类（双向 / 拉取模式吸收远端新分类）
    if (mode != CloudSyncMode.pushLocal) {
      for (final remoteCat in remoteManifest.categories) {
        if (remoteCat.id.trim().isNotEmpty &&
            remoteCat.name.trim().isNotEmpty) {
          db.upsertCategory(remoteCat);
        }
      }
    }

    // 4. 合并删除墓碑
    final localDeleted = db.listDeletedBooks();
    final mergedDeleted = <String, DateTime>{...remoteManifest.deletedBooks};
    for (final entry in localDeleted.entries) {
      final prev = mergedDeleted[entry.key];
      if (prev == null || entry.value.isAfter(prev)) {
        mergedDeleted[entry.key] = entry.value;
      }
    }

    final remoteBookFolders = await client.listFolder(booksDirEntry.id);
    final remoteBookFolderByName = <String, CloudDriveRemoteEntry>{
      for (final e in remoteBookFolders)
        if (e.isFolder) e.name: e,
    };
    final remoteKnowledgeFiles = await client.listFolder(knowledgeDirEntry.id);
    final remoteKnowledgeByName = <String, CloudDriveRemoteEntry>{
      for (final e in remoteKnowledgeFiles)
        if (!e.isFolder) e.name: e,
    };

    final localBooksById = <String, PureBook>{
      for (final b in db.listBooks()) b.id: b,
    };
    final nextRemoteBooks = Map<String, RemoteManifestBook>.from(
      remoteManifest.books,
    );

    final allBookIds = <String>{
      ...localBooksById.keys,
      ...remoteManifest.books.keys,
    }.toList()..sort();

    var uploadedBooks = 0;
    var downloadedBooks = 0;
    var mergedBooks = 0;
    var skippedBooks = 0;
    var deletedLocalBooks = 0;
    var deletedRemoteBooks = 0;
    var skippedLargePdfBooks = 0;
    final remoteReadingJumps = <String, ({int page, String chapterId})>{};

    final totalBooks = allBookIds.length;
    for (var i = 0; i < allBookIds.length; i++) {
      cancelToken?.throwIfCancelled();
      final bookId = allBookIds[i];
      final localBook = localBooksById[bookId];
      final remoteMeta = remoteManifest.books[bookId];
      final baseRatio = totalBooks == 0
          ? 0.2
          : (0.18 + (i / totalBooks) * 0.68);
      final displayTitle = localBook?.title ?? remoteMeta?.title ?? bookId;

      reportProgress(
        '正在同步《$displayTitle》',
        baseRatio,
        detail: '${i + 1} / $totalBooks',
        completed: i,
        total: totalBooks,
      );

      if (localBook != null && remoteMeta == null) {
        // === 仅本地有 ===
        final remoteDelAt = remoteManifest.deletedBooks[bookId];
        final localActivity = db.latestBookActivityAt(bookId);
        if (mode != CloudSyncMode.pushLocal &&
            remoteDelAt != null &&
            remoteDelAt.isAfter(localActivity)) {
          await _deleteLocalBookAndFile(localBook);
          db.recordDeletedBook(bookId, deletedAt: remoteDelAt);
          deletedLocalBooks++;
          continue;
        }
        // 三方合并基线防复活：若该书上次同步时已在远端登记，现从远端清单消失且本机未新编辑，
        // 则判定为远端已删除，不在本端重新上传复活。
        final implicitlyRemovedRemotely =
            mode != CloudSyncMode.pushLocal &&
            remoteManifestLoaded &&
            baselineBookIds.contains(bookId) &&
            (baselineSyncedAt == null || !localActivity.isAfter(baselineSyncedAt));
        if (implicitlyRemovedRemotely) {
          final tombstoneAt = remoteManifest.updatedAt.millisecondsSinceEpoch > 0
              ? remoteManifest.updatedAt
              : DateTime.now().toUtc();
          await _deleteLocalBookAndFile(localBook);
          db.recordDeletedBook(bookId, deletedAt: tombstoneAt);
          deletedLocalBooks++;
          continue;
        }
        if (mode == CloudSyncMode.pullRemote) {
          skippedBooks++;
          continue;
        }
        final uploaded = await _uploadBookToCloud(
          client: client,
          booksDirId: booksDirEntry.id,
          knowledgeDirId: knowledgeDirEntry.id,
          remoteBookFolderByName: remoteBookFolderByName,
          remoteKnowledgeByName: remoteKnowledgeByName,
          book: localBook,
          existingRemoteMeta: null,
          syncPdfFiles: syncPdfFiles,
          allowLargePdfUpload: allowLargePdfUpload,
          deferPdfTransfers: deferPdfTransfers,
          outDeferredPdfTransfers: outDeferredPdfTransfers,
          cancelToken: cancelToken,
        );
        if (uploaded.skippedLargePdf) skippedLargePdfBooks++;
        nextRemoteBooks[bookId] = uploaded.manifestEntry;
        mergedDeleted.remove(bookId);
        uploadedBooks++;
      } else if (localBook == null && remoteMeta != null) {
        // === 仅远端有 ===
        final localDelAt = localDeleted[bookId];
        if (mode != CloudSyncMode.pullRemote &&
            localDelAt != null &&
            localDelAt.isAfter(remoteMeta.lastActivityAt)) {
          await _deleteRemoteBook(
            client: client,
            bookId: bookId,
            remoteMeta: remoteMeta,
            remoteBookFolderByName: remoteBookFolderByName,
            remoteKnowledgeByName: remoteKnowledgeByName,
          );
          nextRemoteBooks.remove(bookId);
          mergedDeleted[bookId] = localDelAt;
          deletedRemoteBooks++;
          continue;
        }
        if (mode == CloudSyncMode.pushLocal) {
          skippedBooks++;
          continue;
        }
        final pulled = await _downloadNewBookFromCloud(
          client: client,
          bookId: bookId,
          remoteMeta: remoteMeta,
          remoteBookFolder: remoteBookFolderByName[bookId],
          syncPdfFiles: syncPdfFiles,
          deferPdfTransfers: deferPdfTransfers,
          outDeferredPdfTransfers: outDeferredPdfTransfers,
          cancelToken: cancelToken,
        );
        if (pulled) {
          mergedDeleted.remove(bookId);
          downloadedBooks++;
        } else {
          skippedBooks++;
        }
      } else if (localBook != null && remoteMeta != null) {
        // === 两端皆有：对比指纹与 PDF 完整性，按需增量无损合并 ===
        final localHash = db.computeBookSyncHash(bookId);
        final localHasPdf = await _hasMatchingLocalPdf(
          localBook,
          expectedSha256: remoteMeta.pdfSha256,
        );
        final needDownloadPdf =
            syncPdfFiles && remoteMeta.hasRemotePdf && !localHasPdf;
        final needUploadPdf = await _shouldUploadLocalPdf(
          book: localBook,
          remoteMeta: remoteMeta,
          syncPdfFiles: syncPdfFiles,
          allowLargePdfUpload: allowLargePdfUpload,
        );

        if (localHash == remoteMeta.bundleHash &&
            !needDownloadPdf &&
            !needUploadPdf) {
          skippedBooks++;
          continue;
        }

        if (mode == CloudSyncMode.pushLocal) {
          final uploaded = await _uploadBookToCloud(
            client: client,
            booksDirId: booksDirEntry.id,
            knowledgeDirId: knowledgeDirEntry.id,
            remoteBookFolderByName: remoteBookFolderByName,
            remoteKnowledgeByName: remoteKnowledgeByName,
            book: localBook,
            existingRemoteMeta: remoteMeta,
            syncPdfFiles: syncPdfFiles,
            allowLargePdfUpload: allowLargePdfUpload,
            deferPdfTransfers: deferPdfTransfers,
            outDeferredPdfTransfers: outDeferredPdfTransfers,
            cancelToken: cancelToken,
          );
          if (uploaded.skippedLargePdf) skippedLargePdfBooks++;
          nextRemoteBooks[bookId] = uploaded.manifestEntry;
          uploadedBooks++;
          continue;
        }

        final oldReadPage = localBook.lastReadPage;
        final oldReadAt = localBook.lastReadAt?.toUtc();

        // 拉取远端 meta.json（若仅需补传/补拉原书 PDF 且 bundleHash 已完全一致，则免重复拉取 meta.json）
        final remoteBookFolder = remoteBookFolderByName[bookId];
        Map<String, dynamic>? remoteBundle;
        List<CloudDriveRemoteEntry> remoteFiles = const [];
        final metadataDiffers = localHash != remoteMeta.bundleHash;
        if (remoteBookFolder != null && (metadataDiffers || needDownloadPdf)) {
          remoteFiles = await client.listFolder(remoteBookFolder.id);
          if (metadataDiffers) {
            final metaFile = await _pickNewestFile(
              client,
              remoteFiles,
              'meta.json',
              cleanupDuplicates: allowDuplicateCleanup,
            );
            if (metaFile != null) {
              final metaBytes = await client.downloadBytes(metaFile.id);
              final decoded = jsonDecode(utf8.decode(metaBytes));
              if (decoded is Map) {
                remoteBundle = Map<String, dynamic>.from(decoded);
              }
            }
          }
        }

        var effectivePdfPath = localBook.pdfPath;
        if (needDownloadPdf && remoteBookFolder != null) {
          final targetFileName = remoteMeta.remoteSourceFileName;
          final remotePdf = await _pickNewestFile(
            client,
            remoteFiles,
            targetFileName,
            cleanupDuplicates: allowDuplicateCleanup,
          );
          if (remotePdf != null) {
            if (deferPdfTransfers && outDeferredPdfTransfers != null) {
              outDeferredPdfTransfers.add(
                PendingPdfTransfer(
                  direction: PendingPdfTransferDirection.download,
                  bookId: bookId,
                  bookTitle: localBook.title,
                  pdfBytes: remoteMeta.pdfBytes > 0
                      ? remoteMeta.pdfBytes
                      : remotePdf.size,
                  pdfSha256: remoteMeta.pdfSha256,
                  remoteBookFolderId: remoteBookFolder.id,
                  remotePdfFileId: remotePdf.id,
                  sourceFileName: targetFileName,
                ),
              );
            } else {
              effectivePdfPath = await _downloadBookPdf(
                client: client,
                remotePdfFileId: remotePdf.id,
                bookId: bookId,
                expectedSha256: remoteMeta.pdfSha256,
                sourceFileName: targetFileName,
              );
            }
          }
        }

        PureBook finalBook = localBook;
        if (remoteBundle != null) {
          finalBook = db.mergeBookBundleData(
            remoteBundle,
            localPdfPath: effectivePdfPath,
          );
        } else if (effectivePdfPath != localBook.pdfPath) {
          db.updateBookPdfLocation(
            bookId: localBook.id,
            pdfPath: effectivePdfPath,
            pdfSha256: remoteMeta.pdfSha256,
            pdfBytes: remoteMeta.pdfBytes,
          );
          finalBook = db.getBook(localBook.id) ??
              localBook.copyWith(pdfPath: effectivePdfPath);
        }

        final newReadAt = finalBook.lastReadAt?.toUtc();
        if (newReadAt != null &&
            (oldReadAt == null || newReadAt.isAfter(oldReadAt)) &&
            finalBook.lastReadPage != oldReadPage) {
          remoteReadingJumps[bookId] = (
            page: finalBook.lastReadPage,
            chapterId: finalBook.lastReadChapterId,
          );
        }

        if (mode == CloudSyncMode.bidirectional) {
          final mergedHash = db.computeBookSyncHash(bookId);
          final stillNeedUploadPdf = await _shouldUploadLocalPdf(
            book: finalBook,
            remoteMeta: remoteMeta,
            syncPdfFiles: syncPdfFiles,
            allowLargePdfUpload: allowLargePdfUpload,
          );
          if (mergedHash != remoteMeta.bundleHash || stillNeedUploadPdf) {
            final uploaded = await _uploadBookToCloud(
              client: client,
              booksDirId: booksDirEntry.id,
              knowledgeDirId: knowledgeDirEntry.id,
              remoteBookFolderByName: remoteBookFolderByName,
              remoteKnowledgeByName: remoteKnowledgeByName,
              book: finalBook,
              existingRemoteMeta: remoteMeta,
              syncPdfFiles: syncPdfFiles,
              allowLargePdfUpload: allowLargePdfUpload,
              deferPdfTransfers: deferPdfTransfers,
              outDeferredPdfTransfers: outDeferredPdfTransfers,
              cancelToken: cancelToken,
            );
            if (uploaded.skippedLargePdf) skippedLargePdfBooks++;
            nextRemoteBooks[bookId] = uploaded.manifestEntry;
          }
        }
        if (metadataDiffers || effectivePdfPath != localBook.pdfPath) {
          mergedBooks++;
        } else {
          skippedBooks++;
        }
      }
    }

    // 5. 同步全局最近活跃阅读状态（驱动主页「继续阅读」胶囊跨端联动）
    var globalReadingUpdated = false;
    final localActiveAt = DateTime.tryParse(
      db.getMeta('last_active_at') ?? '',
    )?.toUtc();
    final remoteActiveAt = remoteManifest.lastActiveAt?.toUtc();
    if (mode != CloudSyncMode.pushLocal &&
        remoteActiveAt != null &&
        remoteManifest.lastActiveBookId.isNotEmpty &&
        (localActiveAt == null || remoteActiveAt.isAfter(localActiveAt)) &&
        db.getBook(remoteManifest.lastActiveBookId) != null) {
      final prevBookId = db.getMeta('last_book_id') ?? '';
      final prevPage = int.tryParse(db.getMeta('last_page') ?? '') ?? 1;
      final prevCh = db.getMeta('last_chapter_id') ?? '';
      if (prevBookId != remoteManifest.lastActiveBookId ||
          prevPage != remoteManifest.lastActivePage ||
          prevCh != remoteManifest.lastActiveChapterId) {
        globalReadingUpdated = true;
      }
      db.setMeta('last_book_id', remoteManifest.lastActiveBookId);
      db.setMeta('last_page', '${remoteManifest.lastActivePage}');
      db.setMeta('last_chapter_id', remoteManifest.lastActiveChapterId);
      db.setMeta('last_active_at', remoteActiveAt.toIso8601String());
    }

    // 6. 增量同步 workspace_state.json（AI 溯源问答项目/会话/问答记录 + 外观偏好，哈希无变化时免读写）
    var workspaceUpdated = false;
    var workspacePushed = false;
    var effectiveAppearance = localAppearance;
    final initialWsHash = db.computeWorkspaceStateHash(
      appearance: effectiveAppearance,
    );
    var finalWsHash = initialWsHash;

    final remoteWsChanged =
        workspaceEntry != null &&
        (remoteManifest.workspaceStateHash.isEmpty ||
            remoteManifest.workspaceStateHash != initialWsHash);

    if (mode != CloudSyncMode.pushLocal && remoteWsChanged) {
      try {
        final rawWs = await client.downloadBytes(workspaceEntry.id);
        final decodedWs = jsonDecode(utf8.decode(rawWs));
        if (decodedWs is Map) {
          final mergedWs = db.mergeWorkspaceState(
            Map<String, dynamic>.from(decodedWs),
            localAppearance: effectiveAppearance,
          );
          if (mergedWs.dbMutated) {
            workspaceUpdated = true;
          }
          if (mergedWs.updatedAppearance != null) {
            effectiveAppearance = mergedWs.updatedAppearance;
            onAppearanceMerged?.call(mergedWs.updatedAppearance!);
            workspaceUpdated = true;
          }
          finalWsHash = db.computeWorkspaceStateHash(
            appearance: effectiveAppearance,
          );
        }
      } catch (_) {}
    }

    if (mode != CloudSyncMode.pullRemote) {
      final hasLocalWorkspaceContent =
          db.listChatProjects().isNotEmpty ||
          db.listAllChatSessions().isNotEmpty ||
          db.listAllQaTurns().isNotEmpty ||
          (effectiveAppearance != null && effectiveAppearance.isNotEmpty);
      final needUploadWs =
          (workspaceEntry == null && hasLocalWorkspaceContent) ||
          (workspaceEntry != null &&
              finalWsHash != remoteManifest.workspaceStateHash);
      if (needUploadWs) {
        cancelToken?.throwIfCancelled();
        final wsJsonBytes = utf8.encode(
          jsonEncode(db.exportWorkspaceState(appearance: effectiveAppearance)),
        );
        await client.uploadBytes(
          parentId: rootDir.id,
          fileName: workspaceStateFileName,
          bytes: wsJsonBytes,
          mimeType: 'application/json',
          existingFileId: workspaceEntry?.id,
        );
        if (manifestEntry != null &&
            finalWsHash != remoteManifest.workspaceStateHash) {
          workspacePushed = true;
        }
      } else if (workspaceEntry == null) {
        finalWsHash = '';
      }
    }

    // 7. 写回最新 manifest.json（若完全无远端/本地变化且清单哈希一致则免写，消除无谓修订号自增）
    final finalActiveBookId = db.getMeta('last_book_id') ?? '';
    final finalActivePage = int.tryParse(db.getMeta('last_page') ?? '') ?? 1;
    final finalActiveChapterId = db.getMeta('last_chapter_id') ?? '';
    final finalActiveAt = DateTime.tryParse(
      db.getMeta('last_active_at') ?? '',
    )?.toUtc();

    final remoteBooksDiffer =
        jsonEncode({
          for (final e in nextRemoteBooks.entries) e.key: e.value.toJson(),
        }) !=
        jsonEncode({
          for (final e in remoteManifest.books.entries) e.key: e.value.toJson(),
        });

    final hasAnySyncMutation =
        uploadedBooks > 0 ||
        downloadedBooks > 0 ||
        mergedBooks > 0 ||
        deletedLocalBooks > 0 ||
        deletedRemoteBooks > 0 ||
        remoteBooksDiffer ||
        workspaceUpdated ||
        workspacePushed ||
        manifestEntry == null;

    final activeStateDiffersFromRemote =
        finalActiveBookId != remoteManifest.lastActiveBookId ||
        (finalActiveBookId.isNotEmpty &&
            finalActivePage != remoteManifest.lastActivePage) ||
        finalActiveChapterId != remoteManifest.lastActiveChapterId;

    final categoriesDifferFromRemote =
        jsonEncode(db.listCategories().map((c) => c.toMap()).toList()) !=
        jsonEncode(remoteManifest.categories.map((c) => c.toMap()).toList());

    if (mode != CloudSyncMode.pullRemote &&
        (hasAnySyncMutation ||
            activeStateDiffersFromRemote ||
            categoriesDifferFromRemote)) {
      cancelToken?.throwIfCancelled();
      reportProgress('正在更新云端同步清单…', 0.94);
      final finalManifest = RemoteSyncManifest(
        schema: 2,
        updatedAt: DateTime.now().toUtc(),
        deviceName: deviceName,
        categories: db.listCategories(),
        books: nextRemoteBooks,
        deletedBooks: mergedDeleted,
        lastActiveBookId: finalActiveBookId,
        lastActivePage: finalActivePage,
        lastActiveChapterId: finalActiveChapterId,
        lastActiveAt: finalActiveAt,
        workspaceStateHash: finalWsHash,
      );
      final manifestBytes = utf8.encode(
        const JsonEncoder.withIndent('  ').convert(finalManifest.toJson()),
      );
      await client.uploadBytes(
        parentId: rootDir.id,
        fileName: manifestFileName,
        bytes: manifestBytes,
        mimeType: 'application/json',
        existingFileId: manifestEntry?.id,
      );
      if (activeStateDiffersFromRemote && manifestEntry != null) {
        workspacePushed = true;
      }
    }

    // 持久化三方合并基线：记录两端已共同确认同步过的 bookId 集合
    final currentLocalIds = db.listBooks().map((b) => b.id).toSet();
    final alignedBookIds = nextRemoteBooks.keys.where(currentLocalIds.contains);
    _saveSyncedBookBaseline(baselineKey, alignedBookIds);

    // 统计本机最新总知识点数量
    var totalKps = 0;
    for (final b in db.listBooks()) {
      for (final node in db.listTocNodes(b.id)) {
        totalKps += node.keyPoints.length;
      }
    }

    sw.stop();
    reportProgress('网盘同步完成', 1.0, completed: totalBooks, total: totalBooks);

    final reportFolder = effectiveFolder.startsWith('/')
        ? effectiveFolder.substring(1)
        : effectiveFolder;

    return CloudSyncReport(
      provider: client.provider,
      folderName: reportFolder,
      mode: mode,
      uploadedBooks: uploadedBooks,
      downloadedBooks: downloadedBooks,
      mergedBooks: mergedBooks,
      skippedBooks: skippedBooks,
      deletedLocalBooks: deletedLocalBooks,
      deletedRemoteBooks: deletedRemoteBooks,
      syncedKnowledgePoints: totalKps,
      finishedAt: DateTime.now().toUtc(),
      elapsedMs: sw.elapsedMilliseconds,
      skippedLargePdfBooks: skippedLargePdfBooks,
      workspaceUpdated: workspaceUpdated,
      workspacePushed: workspacePushed,
      globalReadingUpdated: globalReadingUpdated,
      remoteReadingJumps: remoteReadingJumps,
    );
  }

  /// 后台慢车道执行单本原书 PDF 下载，完成后无损回填数据库 `pdf_path`（不覆盖阅读进度）。
  Future<String?> downloadDeferredBookPdf({
    required CloudDriveClient client,
    required PendingPdfTransfer task,
    void Function(int received, int total)? onProgress,
  }) async {
    var remotePdfId = task.remotePdfFileId;
    if (remotePdfId.isEmpty && task.remoteBookFolderId.isNotEmpty) {
      final files = await client.listFolder(task.remoteBookFolderId);
      final found = await _pickNewestFile(
        client,
        files,
        task.sourceFileName,
        cleanupDuplicates: false,
      );
      remotePdfId = found?.id ?? '';
    }
    if (remotePdfId.isEmpty) return null;

    final savedPath = await _downloadBookPdf(
      client: client,
      remotePdfFileId: remotePdfId,
      bookId: task.bookId,
      expectedSha256: task.pdfSha256,
      sourceFileName: task.sourceFileName,
      onProgress: onProgress,
    );
    db.updateBookPdfLocation(
      bookId: task.bookId,
      pdfPath: savedPath,
      pdfSha256: task.pdfSha256,
      pdfBytes: task.pdfBytes,
    );
    return savedPath;
  }

  /// 后台慢车道执行单本原书 PDF 流式上传（大体积文件不在元数据快车道锁内阻塞）。
  Future<bool> uploadDeferredBookPdf({
    required CloudDriveClient client,
    required PendingPdfTransfer task,
    void Function(int sent, int total)? onProgress,
  }) async {
    if (task.localPdfPath.trim().isEmpty ||
        task.remoteBookFolderId.trim().isEmpty) {
      return false;
    }
    final localPdf = File(task.localPdfPath);
    if (!await localPdf.exists()) return false;
    final len = await localPdf.length();
    if (len <= 0) return false;
    if (!task.allowLargePdfUpload && len > kMaxAutoUploadPdfBytes) {
      return false;
    }

    var existingPdfId = task.remotePdfFileId;
    if (existingPdfId.isEmpty) {
      final files = await client.listFolder(task.remoteBookFolderId);
      final found = await _pickNewestFile(
        client,
        files,
        task.sourceFileName,
        cleanupDuplicates: true,
      );
      existingPdfId = found?.id ?? '';
    }

    try {
      await client.uploadFile(
        parentId: task.remoteBookFolderId,
        fileName: task.sourceFileName,
        file: localPdf,
        mimeType: _mimeTypeForSourceFile(task.sourceFileName),
        existingFileId: existingPdfId.isEmpty ? null : existingPdfId,
        onProgress: onProgress,
      );
      return true;
    } on CloudOversizeFileSkippedException {
      return false;
    }
  }

  /// 在轻量元数据锁保护下，将后台已完成上传的原书 PDF 状态（`hasRemotePdf: true`）回写至远端 `manifest.json`。
  Future<bool> markUploadedBooksPdfReadyInManifest({
    required CloudDriveClient client,
    required String rootFolderName,
    required Map<String, ({String pdfSha256, int pdfBytes})>
    uploadedPdfByBookId,
  }) async {
    if (uploadedPdfByBookId.isEmpty) return false;
    final isPureCloud = client.provider == CloudDriveProvider.pureCloud;
    final effectiveFolder = migrateLegacySyncFolderPath(
      rootFolderName,
      isPureCloud: isPureCloud,
    );
    final rootDir = await ensurePureSeriesFolders(client, effectiveFolder);
    final rootEntries = await client.listFolder(rootDir.id);
    final manifestEntry = await _pickNewestFile(
      client,
      rootEntries,
      manifestFileName,
      cleanupDuplicates: true,
    );
    if (manifestEntry == null) return false;

    final rawBytes = await client.downloadBytes(manifestEntry.id);
    if (rawBytes.isEmpty) return false;
    final decoded = jsonDecode(utf8.decode(rawBytes));
    if (decoded is! Map) return false;
    final manifest = RemoteSyncManifest.fromJson(
      Map<String, dynamic>.from(decoded),
    );

    final updatedBooks = Map<String, RemoteManifestBook>.from(manifest.books);
    var changed = false;
    for (final entry in uploadedPdfByBookId.entries) {
      final existing = updatedBooks[entry.key];
      if (existing == null) continue;
      if (!existing.hasRemotePdf ||
          (entry.value.pdfSha256.isNotEmpty &&
              existing.pdfSha256 != entry.value.pdfSha256)) {
        updatedBooks[entry.key] = existing.copyWith(
          hasRemotePdf: true,
          pdfSha256: entry.value.pdfSha256.isNotEmpty
              ? entry.value.pdfSha256
              : existing.pdfSha256,
          pdfBytes: entry.value.pdfBytes > 0
              ? entry.value.pdfBytes
              : existing.pdfBytes,
          logicalPdfPath:
              'books/${entry.key}/${existing.remoteSourceFileName}',
        );
        changed = true;
      }
    }
    if (!changed) return false;

    final nextManifest = RemoteSyncManifest(
      schema: manifest.schema < 2 ? 2 : manifest.schema,
      updatedAt: DateTime.now().toUtc(),
      deviceName: deviceName,
      categories: manifest.categories,
      books: updatedBooks,
      deletedBooks: manifest.deletedBooks,
      lastActiveBookId: manifest.lastActiveBookId,
      lastActivePage: manifest.lastActivePage,
      lastActiveChapterId: manifest.lastActiveChapterId,
      lastActiveAt: manifest.lastActiveAt,
      workspaceStateHash: manifest.workspaceStateHash,
    );
    final outBytes = utf8.encode(
      const JsonEncoder.withIndent('  ').convert(nextManifest.toJson()),
    );
    await client.uploadBytes(
      parentId: rootDir.id,
      fileName: manifestFileName,
      bytes: outBytes,
      mimeType: 'application/json',
      existingFileId: manifestEntry.id,
    );
    return true;
  }

  Future<bool> _shouldUploadLocalPdf({
    required PureBook book,
    required RemoteManifestBook remoteMeta,
    required bool syncPdfFiles,
    required bool allowLargePdfUpload,
  }) async {
    if (!syncPdfFiles || book.pdfPath.trim().isEmpty) return false;
    final f = File(book.pdfPath);
    if (!await f.exists()) return false;
    final len = await f.length();
    if (len <= 0) return false;
    if (!allowLargePdfUpload && len > kMaxAutoUploadPdfBytes) {
      return false;
    }
    if (!remoteMeta.hasRemotePdf) return true;
    if (remoteMeta.pdfSha256.isEmpty) return false;
    final localSha = book.pdfSha256.isNotEmpty
        ? book.pdfSha256
        : await _computeCachedFileSha256(f);
    return localSha.isNotEmpty && localSha != remoteMeta.pdfSha256;
  }

  Future<({RemoteManifestBook manifestEntry, bool skippedLargePdf})>
  _uploadBookToCloud({
    required CloudDriveClient client,
    required String booksDirId,
    required String knowledgeDirId,
    required Map<String, CloudDriveRemoteEntry> remoteBookFolderByName,
    required Map<String, CloudDriveRemoteEntry> remoteKnowledgeByName,
    required PureBook book,
    required RemoteManifestBook? existingRemoteMeta,
    required bool syncPdfFiles,
    required bool allowLargePdfUpload,
    bool deferPdfTransfers = false,
    List<PendingPdfTransfer>? outDeferredPdfTransfers,
    CloudSyncCancelToken? cancelToken,
  }) async {
    cancelToken?.throwIfCancelled();
    final bookFolder =
        remoteBookFolderByName[book.id] ??
        await client.ensureFolder(booksDirId, book.id);
    remoteBookFolderByName[book.id] = bookFolder;

    final existingFiles = await client.listFolder(bookFolder.id);
    final metaExisting = await _pickNewestFile(
      client,
      existingFiles,
      'meta.json',
      cleanupDuplicates: true,
    );
    final knowledgeExisting = await _pickNewestFile(
      client,
      existingFiles,
      'knowledge.md',
      cleanupDuplicates: true,
    );
    final sourceFileName = book.remoteSourceFileName;
    final remotePdfEntry = await _pickNewestFile(
      client,
      existingFiles,
      sourceFileName,
      cleanupDuplicates: true,
    );

    // 1. 按需上传原书 PDF（支持解耦至后台慢车道异步上传，且严格执行 >200MB 自动上传跳过红线）
    var hasRemotePdf =
        existingRemoteMeta?.hasRemotePdf ?? (remotePdfEntry != null);
    var effectiveSha = book.pdfSha256;
    var effectiveBytes = book.pdfBytes;
    var skippedLargePdf = false;

    if (syncPdfFiles && book.pdfPath.isNotEmpty) {
      final localPdf = File(book.pdfPath);
      if (await localPdf.exists()) {
        final fileLen = await localPdf.length();
        if (fileLen > 0) {
          effectiveBytes = fileLen;
          if (!allowLargePdfUpload && fileLen > kMaxAutoUploadPdfBytes) {
            // 超过 200 MB：自动同步跳过上传 book.pdf 原件，仅同步元数据、目录、阅读进度与知识点
            skippedLargePdf = true;
          } else {
            if (effectiveSha.isEmpty) {
              effectiveSha = await _computeCachedFileSha256(localPdf);
              if (effectiveSha.isNotEmpty) {
                db.updateBookPdfLocation(
                  bookId: book.id,
                  pdfPath: book.pdfPath,
                  pdfSha256: effectiveSha,
                  pdfBytes: fileLen,
                );
              }
            }
            final sameOnCloud =
                remotePdfEntry != null &&
                existingRemoteMeta != null &&
                existingRemoteMeta.pdfSha256.isNotEmpty &&
                existingRemoteMeta.pdfSha256 == effectiveSha;
            if (!sameOnCloud) {
              if (deferPdfTransfers && outDeferredPdfTransfers != null) {
                outDeferredPdfTransfers.add(
                  PendingPdfTransfer(
                    direction: PendingPdfTransferDirection.upload,
                    bookId: book.id,
                    bookTitle: book.title,
                    pdfBytes: fileLen,
                    pdfSha256: effectiveSha,
                    localPdfPath: localPdf.path,
                    remoteBookFolderId: bookFolder.id,
                    remotePdfFileId: remotePdfEntry?.id ?? '',
                    allowLargePdfUpload: allowLargePdfUpload,
                    sourceFileName: sourceFileName,
                  ),
                );
                // 原书文件尚在后台慢车道队列中，先保留云端当前真实可用状态，待上传完毕后再标记 true
                hasRemotePdf = existingRemoteMeta?.hasRemotePdf ?? false;
              } else {
                try {
                  await client.uploadFile(
                    parentId: bookFolder.id,
                    fileName: sourceFileName,
                    file: localPdf,
                    mimeType: _mimeTypeForSourceFile(sourceFileName),
                    existingFileId: remotePdfEntry?.id,
                  );
                  hasRemotePdf = true;
                } on CloudOversizeFileSkippedException {
                  skippedLargePdf = true;
                }
              }
            } else {
              hasRemotePdf = true;
            }
          }
        }
      }
    }

    // 2. 上传完整 meta.json（含书目、精确翻页进度、目录树、提炼知识点、段落坐标、批注及删除墓碑与复盘记录）
    cancelToken?.throwIfCancelled();
    final bundle = db.exportBookBundleData(book.id);
    if (bundle['book'] is Map) {
      final bMap = Map<String, dynamic>.from(bundle['book'] as Map);
      if (effectiveSha.isNotEmpty) bMap['pdfSha256'] = effectiveSha;
      if (effectiveBytes > 0) bMap['pdfBytes'] = effectiveBytes;
      // 清除设备绝对路径，避免泄露本地用户名目录或单机私有挂载点
      bMap['pdfPath'] = '';
      bMap.remove('coverPath');
      bundle['book'] = bMap;
    }
    final metaBytes = utf8.encode(jsonEncode(bundle));
    await client.uploadBytes(
      parentId: bookFolder.id,
      fileName: 'meta.json',
      bytes: metaBytes,
      mimeType: 'application/json',
      existingFileId: metaExisting?.id,
    );

    // 3. 专业库书籍同步人类可读的章节与知识点 Markdown 笔记；娱乐阅读库不污染 `知识点/` 目录
    var readableMdName = '';
    if (book.isProfessional) {
      final mdText = KnowledgeMarkdownExporter.renderBookKnowledgeMarkdown(
        db: db,
        bookId: book.id,
      );
      final mdBytes = utf8.encode(mdText);
      await client.uploadBytes(
        parentId: bookFolder.id,
        fileName: 'knowledge.md',
        bytes: mdBytes,
        mimeType: 'text/markdown',
        existingFileId: knowledgeExisting?.id,
      );

      readableMdName = KnowledgeMarkdownExporter.buildReadableFileName(book);
      final oldMdName = existingRemoteMeta?.knowledgeFileName ?? '';
      if (oldMdName.isNotEmpty && oldMdName != readableMdName) {
        final oldEntry = remoteKnowledgeByName.remove(oldMdName);
        if (oldEntry != null) {
          try {
            await client.deleteEntry(oldEntry.id);
          } catch (_) {}
        }
      }
      final uploadedMd = await client.uploadBytes(
        parentId: knowledgeDirId,
        fileName: readableMdName,
        bytes: mdBytes,
        mimeType: 'text/markdown',
        existingFileId: remoteKnowledgeByName[readableMdName]?.id,
      );
      remoteKnowledgeByName[readableMdName] = uploadedMd;
    }

    final freshBook = db.getBook(book.id) ?? book;
    final tocs = db.listTocNodes(book.id, substantiveOnly: true);
    final extractedCount = tocs.where((n) => n.keyPoints.isNotEmpty).length;
    final kpCount = tocs.fold<int>(0, (s, n) => s + n.keyPoints.length);

    return (
      manifestEntry: RemoteManifestBook(
        bookId: freshBook.id,
        title: freshBook.title,
        categoryId: freshBook.categoryId,
        updatedAt: freshBook.updatedAt.toUtc(),
        lastActivityAt: db.latestBookActivityAt(freshBook.id),
        bundleHash: db.computeBookSyncHash(freshBook.id),
        pdfSha256: effectiveSha,
        pdfBytes: effectiveBytes,
        hasRemotePdf: hasRemotePdf,
        chapterCount: tocs.length,
        extractedChapterCount: extractedCount,
        keyPointCount: kpCount,
        knowledgeFileName: readableMdName,
        librarySpace: freshBook.librarySpace,
        bookFormat: freshBook.format,
        lastReadPage: freshBook.lastReadPage,
        lastReadChapterId: freshBook.lastReadChapterId,
        lastReadProgress: freshBook.lastReadProgress,
        lastReadAt: freshBook.lastReadAt?.toUtc(),
        logicalMetaPath: 'books/${freshBook.id}/meta.json',
        logicalPdfPath: hasRemotePdf
            ? 'books/${freshBook.id}/${freshBook.remoteSourceFileName}'
            : '',
      ),
      skippedLargePdf: skippedLargePdf,
    );
  }

  Future<bool> _downloadNewBookFromCloud({
    required CloudDriveClient client,
    required String bookId,
    required RemoteManifestBook remoteMeta,
    required CloudDriveRemoteEntry? remoteBookFolder,
    required bool syncPdfFiles,
    bool deferPdfTransfers = false,
    List<PendingPdfTransfer>? outDeferredPdfTransfers,
    CloudSyncCancelToken? cancelToken,
  }) async {
    if (remoteBookFolder == null) return false;
    cancelToken?.throwIfCancelled();
    final files = await client.listFolder(remoteBookFolder.id);
    final metaFile = await _pickNewestFile(
      client,
      files,
      'meta.json',
      cleanupDuplicates: false,
    );
    if (metaFile == null) return false;
    final metaBytes = await client.downloadBytes(metaFile.id);
    final decoded = jsonDecode(utf8.decode(metaBytes));
    if (decoded is! Map) return false;
    final bundle = Map<String, dynamic>.from(decoded);

    var localPdfPath = '';
    if (syncPdfFiles) {
      final targetFileName = remoteMeta.remoteSourceFileName;
      final pdfFile = await _pickNewestFile(
        client,
        files,
        targetFileName,
        cleanupDuplicates: false,
      );
      if (pdfFile != null) {
        if (deferPdfTransfers && outDeferredPdfTransfers != null) {
          outDeferredPdfTransfers.add(
            PendingPdfTransfer(
              direction: PendingPdfTransferDirection.download,
              bookId: bookId,
              bookTitle: remoteMeta.title,
              pdfBytes: remoteMeta.pdfBytes > 0
                  ? remoteMeta.pdfBytes
                  : pdfFile.size,
              pdfSha256: remoteMeta.pdfSha256,
              remoteBookFolderId: remoteBookFolder.id,
              remotePdfFileId: pdfFile.id,
              sourceFileName: targetFileName,
            ),
          );
        } else {
          cancelToken?.throwIfCancelled();
          localPdfPath = await _downloadBookPdf(
            client: client,
            remotePdfFileId: pdfFile.id,
            bookId: bookId,
            expectedSha256: remoteMeta.pdfSha256,
            sourceFileName: targetFileName,
          );
        }
      }
    }

    db.importBookBundleData(bundle, localPdfPath: localPdfPath);
    return true;
  }

  static String _mimeTypeForSourceFile(String fileName) {
    final lower = fileName.toLowerCase();
    if (lower.endsWith('.pdf')) return 'application/pdf';
    if (lower.endsWith('.epub')) return 'application/epub+zip';
    if (lower.endsWith('.txt')) return 'text/plain; charset=utf-8';
    if (lower.endsWith('.md')) return 'text/markdown; charset=utf-8';
    if (lower.endsWith('.html') || lower.endsWith('.htm')) {
      return 'text/html; charset=utf-8';
    }
    return 'application/octet-stream';
  }

  Future<String> _downloadBookPdf({
    required CloudDriveClient client,
    required String remotePdfFileId,
    required String bookId,
    required String expectedSha256,
    String sourceFileName = 'book.pdf',
    void Function(int received, int total)? onProgress,
  }) async {
    await booksStorageDir.create(recursive: true);
    final ext = p.extension(sourceFileName).isNotEmpty
        ? p.extension(sourceFileName)
        : '.pdf';
    final dest = File(p.join(booksStorageDir.path, '$bookId$ext'));
    await client.downloadToFile(remotePdfFileId, dest, onProgress: onProgress);
    if (expectedSha256.isNotEmpty) {
      final actual = await _computeCachedFileSha256(dest);
      if (actual != expectedSha256) {
        try {
          if (await dest.exists()) await dest.delete();
        } catch (_) {}
        _pdfSha256Cache.remove(dest.path);
        throw const CloudSyncException('原书 PDF 校验失败，文件在传输中可能受损，请重新同步。');
      }
    }
    return dest.path;
  }

  Future<bool> _hasMatchingLocalPdf(
    PureBook book, {
    required String expectedSha256,
  }) async {
    if (book.pdfPath.trim().isEmpty) return false;
    final f = File(book.pdfPath);
    if (!await f.exists()) return false;
    if (await f.length() <= 0) return false;
    if (expectedSha256.isEmpty) return true;
    if (book.pdfSha256 == expectedSha256) return true;
    final actual = await _computeCachedFileSha256(f);
    if (actual == expectedSha256) {
      db.updateBookPdfLocation(
        bookId: book.id,
        pdfPath: book.pdfPath,
        pdfSha256: actual,
      );
      return true;
    }
    return false;
  }

  Future<void> _deleteLocalBookAndFile(PureBook book) async {
    db.deleteBook(book.id);
    if (book.pdfPath.trim().isNotEmpty) {
      final pdf = File(book.pdfPath);
      try {
        final inBooksDir = p.isWithin(booksStorageDir.path, pdf.path);
        if (inBooksDir && await pdf.exists()) {
          await pdf.delete();
        }
      } catch (_) {}
    }
  }

  Future<void> _deleteRemoteBook({
    required CloudDriveClient client,
    required String bookId,
    required RemoteManifestBook remoteMeta,
    required Map<String, CloudDriveRemoteEntry> remoteBookFolderByName,
    required Map<String, CloudDriveRemoteEntry> remoteKnowledgeByName,
  }) async {
    final folder = remoteBookFolderByName.remove(bookId);
    if (folder != null) {
      try {
        await client.deleteEntry(folder.id);
      } catch (_) {}
    }
    if (remoteMeta.knowledgeFileName.isNotEmpty) {
      final mdEntry = remoteKnowledgeByName.remove(
        remoteMeta.knowledgeFileName,
      );
      if (mdEntry != null) {
        try {
          await client.deleteEntry(mdEntry.id);
        } catch (_) {}
      }
    }
  }
}
