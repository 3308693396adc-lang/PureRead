import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../data/models.dart';
import '../data/pureread_db.dart';

/// Single-file offline archive codec (`.prpak`) for transferring a fully indexed
/// book (original PDF + cleaned paragraphs + PDF bounding boxes + TOC tree +
/// distilled key points + annotations + SHA-256 manifest) between Desktop and
/// Android without needing network access.
abstract final class PrpakCodec {
  static const fileExtension = '.prpak';

  static Future<File> exportBook({
    required PureReadDb db,
    required String bookId,
    required File outputFile,
  }) async {
    final book = db.getBook(bookId);
    if (book == null) {
      throw StateError('找不到指定书册：$bookId');
    }
    final pdfFile = File(book.pdfPath);
    if (!await pdfFile.exists()) {
      throw FileSystemException('原书 PDF 缺失，无法打包 .prpak', book.pdfPath);
    }

    final pdfBytes = await pdfFile.readAsBytes();
    final pdfHash = sha256.convert(pdfBytes).toString();
    final bundleMap = db.exportBookBundleData(bookId);
    final bundleBytes = utf8.encode(jsonEncode(bundleMap));
    final bundleHash = sha256.convert(bundleBytes).toString();

    final manifest = {
      'format': 'pureread.prpak',
      'schema': 1,
      'exportedAt': DateTime.now().toUtc().toIso8601String(),
      'bookId': book.id,
      'title': book.title,
      'checksums': {
        'book.pdf': pdfHash,
        'book_data.json': bundleHash,
      },
      'sizes': {
        'book.pdf': pdfBytes.length,
        'book_data.json': bundleBytes.length,
      },
    };
    final manifestBytes = utf8.encode(jsonEncode(manifest));

    final archive = Archive()
      ..addFile(ArchiveFile('manifest.json', manifestBytes.length, manifestBytes))
      ..addFile(ArchiveFile('book_data.json', bundleBytes.length, bundleBytes))
      ..addFile(ArchiveFile.noCompress('book.pdf', pdfBytes.length, pdfBytes));

    final zipBytes = ZipEncoder().encode(archive);
    await outputFile.parent.create(recursive: true);
    final tmp = File('${outputFile.path}.tmp');
    await tmp.writeAsBytes(zipBytes, flush: true);
    if (await outputFile.exists()) await outputFile.delete();
    return tmp.rename(outputFile.path);
  }

  static Future<PureBook> importArchive({
    required PureReadDb db,
    required File prpakFile,
    required Directory booksStorageDir,
  }) async {
    if (!await prpakFile.exists()) {
      throw FileSystemException('.prpak 文件不存在', prpakFile.path);
    }
    final rawBytes = await prpakFile.readAsBytes();
    final archive = ZipDecoder().decodeBytes(rawBytes, verify: true);

    ArchiveFile? findEntry(String name) {
      for (final f in archive.files) {
        if (f.name == name && f.isFile) return f;
      }
      return null;
    }

    final manifestEntry = findEntry('manifest.json');
    final dataEntry = findEntry('book_data.json');
    final pdfEntry = findEntry('book.pdf');
    if (manifestEntry == null || dataEntry == null || pdfEntry == null) {
      throw const FormatException('无效的 .prpak 归档包：缺少核心文件');
    }

    final manifest = jsonDecode(
      utf8.decode(manifestEntry.content as List<int>),
    );
    if (manifest is! Map || manifest['format'] != 'pureread.prpak') {
      throw const FormatException('归档包格式不匹配（非 PureRead .prpak）');
    }

    final pdfBytes = pdfEntry.content as List<int>;
    final dataBytes = dataEntry.content as List<int>;
    final checksums = manifest['checksums'];
    if (checksums is Map) {
      final expectedPdf = '${checksums['book.pdf'] ?? ''}';
      final expectedData = '${checksums['book_data.json'] ?? ''}';
      if (expectedPdf.isNotEmpty &&
          sha256.convert(pdfBytes).toString() != expectedPdf) {
        throw const FormatException('原书 PDF SHA-256 校验失败，归档包可能已损坏');
      }
      if (expectedData.isNotEmpty &&
          sha256.convert(dataBytes).toString() != expectedData) {
        throw const FormatException('索引数据 SHA-256 校验失败，归档包可能已损坏');
      }
    }

    final bundle = Map<String, dynamic>.from(
      jsonDecode(utf8.decode(dataBytes)) as Map,
    );
    final bookId = '${manifest['bookId'] ?? (bundle['book'] as Map)['id']}';

    await booksStorageDir.create(recursive: true);
    final targetPdf = File(p.join(booksStorageDir.path, '$bookId.pdf'));
    final tmpPdf = File('${targetPdf.path}.tmp');
    await tmpPdf.writeAsBytes(pdfBytes, flush: true);
    if (await targetPdf.exists()) await targetPdf.delete();
    await tmpPdf.rename(targetPdf.path);

    return db.importBookBundleData(bundle, localPdfPath: targetPdf.path);
  }
}
