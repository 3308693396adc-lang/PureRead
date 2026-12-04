import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:html/dom.dart' as html_dom;
import 'package:html/parser.dart' as html_parser;
import 'package:path/path.dart' as p;
import 'package:xml/xml.dart';

import '../data/models.dart';
import 'mobi_parser.dart';
import 'novel_toc_recognizer.dart';
import 'text_encoding_decoder.dart';

/// 全常见电子书/小说统一解析产物。
class ParsedNovelDocument {
  const ParsedNovelDocument({
    required this.title,
    required this.author,
    required this.format,
    required this.chapters,
    required this.tocNodes,
    required this.totalWords,
    required this.tocStrategyLabel,
    this.coverBytes,
    this.coverExtension = 'jpg',
  });

  final String title;
  final String author;
  final BookFormat format;
  final List<RecognizedNovelChapter> chapters;
  final List<TocNode> tocNodes;
  final int totalWords;
  final String tocStrategyLabel;
  final Uint8List? coverBytes;
  final String coverExtension;
}

class _EpubNavEntry {
  const _EpubNavEntry({
    required this.title,
    required this.href,
    required this.fragment,
    required this.volumeTitle,
  });

  final String title;
  final String href;
  final String fragment;
  final String volumeTitle;
}

/// 统一多格式小说解析器：
/// - TXT（自动编码 UTF-8/GBK/UTF-16 + 高精度整本目录识别）
/// - EPUB（EPUB2 `toc.ncx` + EPUB3 `nav.xhtml` + spine 精准映射 + 同文件锚点切分 + 封面提取 + 目录缺失自动回退智能识别）
/// - MOBI / AZW3 / AZW / PRC / KF8（PalmDOC / HUFF/CDIC 解压 + 封面提取 + HTML 标题与智能分章）
/// - FB2（FictionBook2 XML 多级 `<section>` + 封面 Base64 提取）
/// - Markdown（`#`/`##`/`###` 原生目录 + 文本兜底）
/// - HTML / HTM（DOM 清洗 + 标题与智能目录识别）
abstract final class NovelFormatParser {
  static Future<ParsedNovelDocument> parseFile({
    required File file,
    required String bookId,
    BookFormat? formatOverride,
    String? titleOverride,
    NovelTocRuleMode tocMode = NovelTocRuleMode.auto,
    String? customRegexPattern,
  }) async {
    final bytes = await file.readAsBytes();
    final format = formatOverride ?? BookFormat.fromFilePath(file.path);
    final fallbackTitle = (titleOverride != null && titleOverride.trim().isNotEmpty)
        ? titleOverride.trim()
        : p.basenameWithoutExtension(file.path);

    return parseBytes(
      bytes: bytes,
      bookId: bookId,
      format: format,
      fallbackTitle: fallbackTitle,
      tocMode: tocMode,
      customRegexPattern: customRegexPattern,
    );
  }

  static ParsedNovelDocument parseBytes({
    required Uint8List bytes,
    required String bookId,
    required BookFormat format,
    required String fallbackTitle,
    NovelTocRuleMode tocMode = NovelTocRuleMode.auto,
    String? customRegexPattern,
  }) {
    switch (format) {
      case BookFormat.txt:
        return _parseTxt(
          bytes: bytes,
          bookId: bookId,
          fallbackTitle: fallbackTitle,
          tocMode: tocMode,
          customRegexPattern: customRegexPattern,
        );
      case BookFormat.markdown:
        return _parseMarkdown(
          bytes: bytes,
          bookId: bookId,
          fallbackTitle: fallbackTitle,
          tocMode: tocMode == NovelTocRuleMode.auto
              ? NovelTocRuleMode.markdown
              : tocMode,
          customRegexPattern: customRegexPattern,
        );
      case BookFormat.epub:
        return _parseEpub(
          bytes: bytes,
          bookId: bookId,
          fallbackTitle: fallbackTitle,
          tocMode: tocMode,
          customRegexPattern: customRegexPattern,
        );
      case BookFormat.mobi:
      case BookFormat.azw3:
        return _parseMobi(
          bytes: bytes,
          bookId: bookId,
          format: format,
          fallbackTitle: fallbackTitle,
          tocMode: tocMode,
          customRegexPattern: customRegexPattern,
        );
      case BookFormat.fb2:
        return _parseFb2(
          bytes: bytes,
          bookId: bookId,
          fallbackTitle: fallbackTitle,
          tocMode: tocMode,
          customRegexPattern: customRegexPattern,
        );
      case BookFormat.html:
        return _parseHtml(
          bytes: bytes,
          bookId: bookId,
          fallbackTitle: fallbackTitle,
          tocMode: tocMode,
          customRegexPattern: customRegexPattern,
        );
      case BookFormat.pdf:
        throw UnsupportedError('PDF 格式请使用 BookIndexer 解析');
    }
  }

  // ---- 1. TXT ----
  static ParsedNovelDocument _parseTxt({
    required Uint8List bytes,
    required String bookId,
    required String fallbackTitle,
    required NovelTocRuleMode tocMode,
    String? customRegexPattern,
  }) {
    final decoded = TextEncodingDecoder.decodeBytes(bytes);
    final rec = NovelTocRecognizer.recognize(
      bookId: bookId,
      fullText: decoded.text,
      mode: tocMode,
      customRegexPattern: customRegexPattern,
    );
    final title = fallbackTitle.trim().isNotEmpty
        ? fallbackTitle.trim()
        : (rec.inferredTitle.isNotEmpty ? rec.inferredTitle : '未命名小说');
    return _packResult(
      title: title,
      author: rec.inferredAuthor,
      format: BookFormat.txt,
      rec: rec,
    );
  }

  // ---- 2. Markdown ----
  static ParsedNovelDocument _parseMarkdown({
    required Uint8List bytes,
    required String bookId,
    required String fallbackTitle,
    required NovelTocRuleMode tocMode,
    String? customRegexPattern,
  }) {
    final decoded = TextEncodingDecoder.decodeBytes(bytes);
    var rec = NovelTocRecognizer.recognize(
      bookId: bookId,
      fullText: decoded.text,
      mode: tocMode,
      customRegexPattern: customRegexPattern,
    );
    // 如果 Markdown 无 `#` 标题导致只拆出单章且文本较长，再自动尝试标准小说章节识别
    if (tocMode == NovelTocRuleMode.markdown &&
        rec.chapters.length <= 1 &&
        decoded.text.length > 600) {
      final fallback = NovelTocRecognizer.recognize(
        bookId: bookId,
        fullText: decoded.text,
        mode: NovelTocRuleMode.auto,
      );
      if (fallback.chapters.length > rec.chapters.length) {
        rec = fallback;
      }
    }
    final title = fallbackTitle.trim().isNotEmpty
        ? fallbackTitle.trim()
        : (rec.inferredTitle.isNotEmpty ? rec.inferredTitle : '未命名文档');
    return _packResult(
      title: title,
      author: rec.inferredAuthor,
      format: BookFormat.markdown,
      rec: rec,
    );
  }

  // ---- 3. EPUB (EPUB2 + EPUB3) ----
  static ParsedNovelDocument _parseEpub({
    required Uint8List bytes,
    required String bookId,
    required String fallbackTitle,
    required NovelTocRuleMode tocMode,
    String? customRegexPattern,
  }) {
    final archive = ZipDecoder().decodeBytes(bytes);
    final entriesByNormPath = <String, ArchiveFile>{};
    for (final f in archive.files) {
      if (!f.isFile) continue;
      final norm = _normalizeZipPath(f.name);
      entriesByNormPath[norm] = f;
      entriesByNormPath[norm.toLowerCase()] = f;
    }

    ArchiveFile? lookupFile(String path) {
      final norm = _normalizeZipPath(Uri.decodeFull(path));
      return entriesByNormPath[norm] ?? entriesByNormPath[norm.toLowerCase()];
    }

    // 3.1 读取 container.xml 定位 OPF
    var opfPath = '';
    final containerFile = lookupFile('META-INF/container.xml');
    if (containerFile != null) {
      try {
        final xmlText = TextEncodingDecoder.decodeBytes(
          Uint8List.fromList(containerFile.content as List<int>),
        ).text;
        final doc = XmlDocument.parse(xmlText);
        for (final el in doc.findAllElements('rootfile')) {
          final fp = el.getAttribute('full-path');
          if (fp != null && fp.trim().isNotEmpty) {
            opfPath = _normalizeZipPath(fp);
            break;
          }
        }
      } catch (_) {}
    }
    if (opfPath.isEmpty) {
      for (final key in entriesByNormPath.keys) {
        if (key.toLowerCase().endsWith('.opf')) {
          opfPath = key;
          break;
        }
      }
    }

    final opfDir = opfPath.contains('/')
        ? opfPath.substring(0, opfPath.lastIndexOf('/'))
        : '';

    var title = fallbackTitle;
    var author = '';
    Uint8List? coverBytes;
    var coverExt = 'jpg';
    final manifestById = <String, ({String href, String mediaType, String props})>{};
    final spineIdRefs = <String>[];
    var ncxId = '';
    var navHref = '';
    var coverItemId = '';

    final opfFile = opfPath.isNotEmpty ? lookupFile(opfPath) : null;
    if (opfFile != null) {
      try {
        final opfText = TextEncodingDecoder.decodeBytes(
          Uint8List.fromList(opfFile.content as List<int>),
        ).text;
        final opfDoc = XmlDocument.parse(opfText);

        // Metadata
        for (final el in opfDoc.descendants.whereType<XmlElement>()) {
          final local = el.name.local.toLowerCase();
          if (local == 'title' && el.innerText.trim().isNotEmpty) {
            if (title == fallbackTitle || title.isEmpty) {
              title = el.innerText.trim();
            }
          } else if (local == 'creator' && el.innerText.trim().isNotEmpty) {
            final v = el.innerText.trim();
            author = author.isEmpty ? v : '$author / $v';
          } else if (local == 'meta' &&
              el.getAttribute('name')?.toLowerCase() == 'cover') {
            coverItemId = el.getAttribute('content')?.trim() ?? '';
          }
        }

        // Manifest
        for (final item in opfDoc.descendants.whereType<XmlElement>()) {
          if (item.name.local.toLowerCase() != 'item') continue;
          final id = item.getAttribute('id') ?? '';
          final href = item.getAttribute('href') ?? '';
          final mediaType = item.getAttribute('media-type') ?? '';
          final props = item.getAttribute('properties') ?? '';
          if (id.isEmpty || href.isEmpty) continue;
          final fullHref = _joinZipPath(opfDir, href);
          manifestById[id] = (href: fullHref, mediaType: mediaType, props: props);
          if (props.split(RegExp(r'\s+')).contains('nav')) {
            navHref = fullHref;
          }
          if (props.split(RegExp(r'\s+')).contains('cover-image') &&
              coverItemId.isEmpty) {
            coverItemId = id;
          }
          if (mediaType.toLowerCase().contains('dtbncx') && ncxId.isEmpty) {
            ncxId = id;
          }
        }

        // Spine
        for (final spine in opfDoc.descendants.whereType<XmlElement>()) {
          if (spine.name.local.toLowerCase() != 'spine') continue;
          final tocAttr = spine.getAttribute('toc');
          if (tocAttr != null && tocAttr.isNotEmpty) ncxId = tocAttr;
          for (final itemref in spine.childElements) {
            if (itemref.name.local.toLowerCase() != 'itemref') continue;
            final idref = itemref.getAttribute('idref');
            if (idref != null && idref.isNotEmpty) {
              spineIdRefs.add(idref);
            }
          }
        }
      } catch (_) {}
    }

    // 3.2 提取封面图
    if (coverItemId.isNotEmpty && manifestById.containsKey(coverItemId)) {
      final covHref = manifestById[coverItemId]!.href;
      final covFile = lookupFile(covHref);
      if (covFile != null) {
        coverBytes = Uint8List.fromList(covFile.content as List<int>);
        coverExt = _extensionFromHref(covHref);
      }
    } else {
      // 兜底查找名含 cover 的图片资源
      for (final item in manifestById.values) {
        if (item.mediaType.startsWith('image/') &&
            item.href.toLowerCase().contains('cover')) {
          final covFile = lookupFile(item.href);
          if (covFile != null) {
            coverBytes = Uint8List.fromList(covFile.content as List<int>);
            coverExt = _extensionFromHref(item.href);
            break;
          }
        }
      }
    }

    // 若用户显式选择按文本规则/自定义正则重识别，则直接拼接全书纯文本运行识别器
    if (tocMode != NovelTocRuleMode.auto) {
      final combinedText = _extractAllEpubPlainText(
        spineIdRefs: spineIdRefs,
        manifestById: manifestById,
        entriesByNormPath: entriesByNormPath,
        lookupFile: lookupFile,
      );
      final rec = NovelTocRecognizer.recognize(
        bookId: bookId,
        fullText: combinedText,
        mode: tocMode,
        customRegexPattern: customRegexPattern,
      );
      return _packResult(
        title: title,
        author: author,
        format: BookFormat.epub,
        rec: rec,
        coverBytes: coverBytes,
        coverExtension: coverExt,
      );
    }

    // 3.3 优先解析 EPUB3 nav.xhtml 或 EPUB2 toc.ncx 完整目录
    var navEntries = <_EpubNavEntry>[];
    if (navHref.isNotEmpty) {
      final navFile = lookupFile(navHref);
      if (navFile != null) {
        navEntries = _parseEpub3Nav(
          TextEncodingDecoder.decodeBytes(
            Uint8List.fromList(navFile.content as List<int>),
          ).text,
          _dirnameZip(navHref),
        );
      }
    }
    if (navEntries.isEmpty && ncxId.isNotEmpty && manifestById.containsKey(ncxId)) {
      final ncxHref = manifestById[ncxId]!.href;
      final ncxFile = lookupFile(ncxHref);
      if (ncxFile != null) {
        navEntries = _parseEpub2Ncx(
          TextEncodingDecoder.decodeBytes(
            Uint8List.fromList(ncxFile.content as List<int>),
          ).text,
          _dirnameZip(ncxHref),
        );
      }
    }

    // 3.4 将目录节点精确映射到 XHTML 正文（支持多条目录指向同一 XHTML 的不同 #anchor 切分！）
    final sections =
        <
          ({
            String title,
            String volumeTitle,
            String content,
            List<String> imagePaths,
          })
        >[];

    if (navEntries.length >= 2) {
      // 按文件分组检查是否有同文件锚点切分需求
      final docCache = <String, String>{};
      String loadHtml(String href) {
        return docCache.putIfAbsent(href, () {
          final f = lookupFile(href);
          if (f == null) return '';
          return TextEncodingDecoder.decodeBytes(
            Uint8List.fromList(f.content as List<int>),
          ).text;
        });
      }

      // 构建 spine 顺序映射，便于补足两目录项之间跨多个 spine 文件的内容
      final spineHrefs = <String>[];
      for (final idref in spineIdRefs) {
        final item = manifestById[idref];
        if (item != null) spineHrefs.add(_normalizeZipPath(item.href));
      }
      final spineIndexByHref = <String, int>{
        for (var i = 0; i < spineHrefs.length; i++)
          spineHrefs[i].toLowerCase(): i,
      };

      for (var i = 0; i < navEntries.length; i++) {
        final cur = navEntries[i];
        final next = i + 1 < navEntries.length ? navEntries[i + 1] : null;
        final curHref = _normalizeZipPath(cur.href);
        final nextHref = next != null ? _normalizeZipPath(next.href) : '';

        String extractedText;
        if (next != null &&
            curHref.toLowerCase() == nextHref.toLowerCase() &&
            (cur.fragment.isNotEmpty || next.fragment.isNotEmpty)) {
          extractedText = _extractHtmlSliceByFragments(
            loadHtml(curHref),
            startId: cur.fragment,
            endId: next.fragment,
          );
        } else {
          final buf = StringBuffer();
          final firstHtml = loadHtml(curHref);
          final firstSlice = cur.fragment.isNotEmpty
              ? _extractHtmlSliceByFragments(firstHtml, startId: cur.fragment)
              : _htmlToPlainText(firstHtml);
          if (firstSlice.trim().isNotEmpty) buf.writeln(firstSlice.trim());

          // 若当前章节跨越多个 spine 文件直至下一目录项
          final curSp = spineIndexByHref[curHref.toLowerCase()];
          final nextSp = nextHref.isNotEmpty
              ? spineIndexByHref[nextHref.toLowerCase()]
              : null;
          if (curSp != null) {
            final endSp = nextSp ?? spineHrefs.length;
            if (endSp > curSp + 1 && endSp - curSp <= 30) {
              for (var s = curSp + 1; s < endSp; s++) {
                final extraText = _htmlToPlainText(loadHtml(spineHrefs[s]));
                if (extraText.trim().isNotEmpty) {
                  buf.writeln();
                  buf.writeln(extraText.trim());
                }
              }
            }
          }
          extractedText = buf.toString().trim();
        }

        if (extractedText.isEmpty) continue;
        sections.add((
          title: cur.title,
          volumeTitle: cur.volumeTitle,
          content: extractedText,
          imagePaths: const [],
        ));
      }
    }

    // 3.5 若无目录或目录提取有效章节太少，按 spine 文件遍历；若仍只有 1~2 个超大文件，运行智能目录识别！
    if (sections.length < 2) {
      sections.clear();
      final spineFiles = <ArchiveFile>[];
      for (final idref in spineIdRefs) {
        final item = manifestById[idref];
        if (item == null) continue;
        final f = lookupFile(item.href);
        if (f != null) spineFiles.add(f);
      }
      if (spineFiles.isEmpty) {
        final htmlKeys = entriesByNormPath.entries
            .where((e) {
              final k = e.key.toLowerCase();
              return (k.endsWith('.xhtml') ||
                      k.endsWith('.html') ||
                      k.endsWith('.htm')) &&
                  !k.contains('nav.') &&
                  !k.contains('toc.');
            })
            .map((e) => e.value)
            .toSet()
            .toList()
          ..sort((a, b) => a.name.compareTo(b.name));
        spineFiles.addAll(htmlKeys);
      }

      for (final sf in spineFiles) {
        final htmlStr = TextEncodingDecoder.decodeBytes(
          Uint8List.fromList(sf.content as List<int>),
        ).text;
        final extracted = _extractTitleAndTextFromHtml(htmlStr);
        if (extracted.text.trim().isEmpty) continue;
        sections.add((
          title: extracted.title.isNotEmpty
              ? extracted.title
              : '第 ${sections.length + 1} 章',
          volumeTitle: '',
          content: extracted.text,
          imagePaths: const [],
        ));
      }
    }

    // 关键保障：某些下载的整本 EPUB 把全书塞进 1~2 个超长 HTML 文件里 -> 二次运行智能目录识别！
    if (sections.length <= 2) {
      final merged = sections
          .map((s) => '${s.title}\n${s.content}')
          .join('\n\n');
      if (merged.length > 1500) {
        final rec = NovelTocRecognizer.recognize(
          bookId: bookId,
          fullText: merged,
          mode: NovelTocRuleMode.auto,
        );
        if (rec.chapters.length > sections.length) {
          return _packResult(
            title: title,
            author: author,
            format: BookFormat.epub,
            rec: rec,
            coverBytes: coverBytes,
            coverExtension: coverExt,
          );
        }
      }
    }

    if (sections.isEmpty) {
      final fallbackRec = NovelTocRecognizer.recognize(
        bookId: bookId,
        fullText: '',
      );
      return _packResult(
        title: title,
        author: author,
        format: BookFormat.epub,
        rec: fallbackRec,
        coverBytes: coverBytes,
        coverExtension: coverExt,
      );
    }

    final rec = NovelTocRecognizer.buildFromStructuredSections(
      bookId: bookId,
      sections: sections,
      strategyLabel: navEntries.length >= 2 ? 'EPUB 原生目录' : 'EPUB 章节解析',
      inferredTitle: title,
      inferredAuthor: author,
    );
    return _packResult(
      title: title,
      author: author,
      format: BookFormat.epub,
      rec: rec,
      coverBytes: coverBytes,
      coverExtension: coverExt,
    );
  }

  // ---- 4. MOBI / AZW3 ----
  static ParsedNovelDocument _parseMobi({
    required Uint8List bytes,
    required String bookId,
    required BookFormat format,
    required String fallbackTitle,
    required NovelTocRuleMode tocMode,
    String? customRegexPattern,
  }) {
    final mobi = MobiParser.parse(bytes, fallbackTitle: fallbackTitle);
    final html = mobi.htmlContent;

    // 自动模式下先尝试从 HTML 标题标签（h1/h2/h3）或 mbp:pagebreak 切分，若质量不佳则走智能文本目录识别
    if (tocMode == NovelTocRuleMode.auto) {
      final htmlSections = _splitHtmlByHeadings(html);
      if (htmlSections.length >= 3) {
        final avgLen = htmlSections.fold<int>(
              0,
              (s, e) => s + NovelTocRecognizer.countReadableChars(e.content),
            ) /
            htmlSections.length;
        if (avgLen >= 80) {
          final rec = NovelTocRecognizer.buildFromStructuredSections(
            bookId: bookId,
            sections: htmlSections,
            strategyLabel: '${format.badgeLabel} 结构目录',
            inferredTitle: mobi.title,
            inferredAuthor: mobi.author,
          );
          return _packResult(
            title: mobi.title.isNotEmpty ? mobi.title : fallbackTitle,
            author: mobi.author,
            format: format,
            rec: rec,
            coverBytes: mobi.coverBytes,
            coverExtension: mobi.coverExtension,
          );
        }
      }
    }

    final plainText = _htmlToPlainText(html);
    final rec = NovelTocRecognizer.recognize(
      bookId: bookId,
      fullText: plainText,
      mode: tocMode,
      customRegexPattern: customRegexPattern,
    );
    return _packResult(
      title: mobi.title.isNotEmpty ? mobi.title : fallbackTitle,
      author: mobi.author,
      format: format,
      rec: rec,
      coverBytes: mobi.coverBytes,
      coverExtension: mobi.coverExtension,
    );
  }

  // ---- 5. FB2 (FictionBook2) ----
  static ParsedNovelDocument _parseFb2({
    required Uint8List bytes,
    required String bookId,
    required String fallbackTitle,
    required NovelTocRuleMode tocMode,
    String? customRegexPattern,
  }) {
    final decoded = TextEncodingDecoder.decodeBytes(bytes).text;
    var title = fallbackTitle;
    var author = '';
    Uint8List? coverBytes;
    var coverExt = 'jpg';
    final sections =
        <
          ({
            String title,
            String volumeTitle,
            String content,
            List<String> imagePaths,
          })
        >[];

    try {
      final doc = XmlDocument.parse(decoded);
      final titleInfo = doc.descendants
          .whereType<XmlElement>()
          .where((e) => e.name.local == 'title-info')
          .firstOrNull;
      if (titleInfo != null) {
        final bt = titleInfo.findElements('book-title').firstOrNull?.innerText.trim();
        if (bt != null && bt.isNotEmpty) title = bt;
        final authorEl = titleInfo.findElements('author').firstOrNull;
        if (authorEl != null) {
          final parts = [
            authorEl.findElements('first-name').firstOrNull?.innerText.trim() ?? '',
            authorEl.findElements('middle-name').firstOrNull?.innerText.trim() ?? '',
            authorEl.findElements('last-name').firstOrNull?.innerText.trim() ?? '',
          ].where((s) => s.isNotEmpty).toList();
          if (parts.isNotEmpty) author = parts.join(' ');
        }
        final covImg = titleInfo
            .findAllElements('coverpage')
            .expand((c) => c.findAllElements('image'))
            .firstOrNull;
        final href = covImg?.attributes
            .where((a) => a.name.local == 'href')
            .firstOrNull
            ?.value
            .replaceFirst('#', '');
        if (href != null && href.isNotEmpty) {
          final bin = doc.descendants
              .whereType<XmlElement>()
              .where(
                (e) => e.name.local == 'binary' && e.getAttribute('id') == href,
              )
              .firstOrNull;
          if (bin != null) {
            final cleanB64 = bin.innerText.replaceAll(RegExp(r'\s+'), '');
            if (cleanB64.isNotEmpty) {
              coverBytes = Uint8List.fromList(base64Decode(cleanB64));
              coverExt = _extensionFromHref(href);
            }
          }
        }
      }

      void walkSection(XmlElement sec, {String volumeTitle = ''}) {
        final titleEl = sec.childElements
            .where((e) => e.name.local == 'title')
            .firstOrNull;
        final secTitle = titleEl == null
            ? ''
            : titleEl.innerText.replaceAll(RegExp(r'\s+'), ' ').trim();
        final childSections = sec.childElements
            .where((e) => e.name.local == 'section')
            .toList();
        if (childSections.isNotEmpty) {
          for (final sub in childSections) {
            walkSection(
              sub,
              volumeTitle: secTitle.isNotEmpty ? secTitle : volumeTitle,
            );
          }
          return;
        }
        final paras = <String>[];
        for (final el in sec.childElements) {
          if (el.name.local == 'title') continue;
          final txt = el.innerText.trim();
          if (txt.isNotEmpty) paras.add(txt);
        }
        final body = paras.join('\n');
        if (body.isNotEmpty) {
          sections.add((
            title: secTitle.isNotEmpty
                ? secTitle
                : '第 ${sections.length + 1} 章',
            volumeTitle: volumeTitle,
            content: body,
            imagePaths: const [],
          ));
        }
      }

      for (final bodyEl in doc.descendants
          .whereType<XmlElement>()
          .where((e) => e.name.local == 'body')) {
        for (final sec in bodyEl.childElements.where(
          (e) => e.name.local == 'section',
        )) {
          walkSection(sec);
        }
      }
    } catch (_) {}

    if (tocMode == NovelTocRuleMode.auto && sections.length >= 2) {
      final rec = NovelTocRecognizer.buildFromStructuredSections(
        bookId: bookId,
        sections: sections,
        strategyLabel: 'FB2 原生章节目录',
        inferredTitle: title,
        inferredAuthor: author,
      );
      return _packResult(
        title: title,
        author: author,
        format: BookFormat.fb2,
        rec: rec,
        coverBytes: coverBytes,
        coverExtension: coverExt,
      );
    }

    final plain = sections.isNotEmpty
        ? sections.map((s) => '${s.title}\n${s.content}').join('\n\n')
        : _htmlToPlainText(decoded);
    final rec = NovelTocRecognizer.recognize(
      bookId: bookId,
      fullText: plain,
      mode: tocMode,
      customRegexPattern: customRegexPattern,
    );
    return _packResult(
      title: title,
      author: author,
      format: BookFormat.fb2,
      rec: rec,
      coverBytes: coverBytes,
      coverExtension: coverExt,
    );
  }

  // ---- 6. HTML / HTM ----
  static ParsedNovelDocument _parseHtml({
    required Uint8List bytes,
    required String bookId,
    required String fallbackTitle,
    required NovelTocRuleMode tocMode,
    String? customRegexPattern,
  }) {
    final htmlStr = TextEncodingDecoder.decodeBytes(bytes).text;
    final doc = html_parser.parse(htmlStr);
    final docTitle = doc.querySelector('title')?.text.trim() ?? '';
    final title = docTitle.isNotEmpty && fallbackTitle.isEmpty
        ? docTitle
        : (fallbackTitle.isNotEmpty ? fallbackTitle : docTitle);

    if (tocMode == NovelTocRuleMode.auto) {
      final htmlSections = _splitHtmlByHeadings(htmlStr);
      if (htmlSections.length >= 3) {
        final rec = NovelTocRecognizer.buildFromStructuredSections(
          bookId: bookId,
          sections: htmlSections,
          strategyLabel: 'HTML 标题目录',
          inferredTitle: title,
        );
        return _packResult(
          title: title,
          author: '',
          format: BookFormat.html,
          rec: rec,
        );
      }
    }

    final plainText = _htmlToPlainText(htmlStr);
    final rec = NovelTocRecognizer.recognize(
      bookId: bookId,
      fullText: plainText,
      mode: tocMode,
      customRegexPattern: customRegexPattern,
    );
    return _packResult(
      title: title.isNotEmpty ? title : '未命名网页小说',
      author: rec.inferredAuthor,
      format: BookFormat.html,
      rec: rec,
    );
  }

  // ---- Helper Utilities ----

  static ParsedNovelDocument _packResult({
    required String title,
    required String author,
    required BookFormat format,
    required NovelTocRecognitionResult rec,
    Uint8List? coverBytes,
    String coverExtension = 'jpg',
  }) {
    final totalWords = rec.chapters.fold<int>(0, (s, c) => s + c.wordCount);
    return ParsedNovelDocument(
      title: title.trim().isEmpty ? '未命名书籍' : title.trim(),
      author: author.trim(),
      format: format,
      chapters: rec.chapters,
      tocNodes: rec.tocNodes,
      totalWords: totalWords,
      tocStrategyLabel: rec.strategyLabel,
      coverBytes: coverBytes,
      coverExtension: coverExtension,
    );
  }

  static List<_EpubNavEntry> _parseEpub3Nav(String xhtml, String baseDir) {
    final entries = <_EpubNavEntry>[];
    final doc = html_parser.parse(xhtml);
    final nav = doc.querySelector('nav[epub\\:type="toc"]') ??
        doc.querySelector('nav[type="toc"]') ??
        doc.querySelector('nav');
    if (nav == null) return entries;

    void walkList(html_dom.Element listEl, {String volume = ''}) {
      for (final li in listEl.children.where((c) => c.localName == 'li')) {
        final link = li.children
            .where((c) => c.localName == 'a' || c.localName == 'span')
            .firstOrNull;
        final label = link?.text.replaceAll(RegExp(r'\s+'), ' ').trim() ?? '';
        final rawHref = link?.attributes['href']?.trim() ?? '';
        final subList = li.children
            .where((c) => c.localName == 'ol' || c.localName == 'ul')
            .firstOrNull;
        if (subList != null && subList.children.isNotEmpty) {
          walkList(subList, volume: label.isNotEmpty ? label : volume);
          continue;
        }
        if (label.isEmpty || rawHref.isEmpty) continue;
        final split = _splitHrefAndFragment(rawHref);
        entries.add(
          _EpubNavEntry(
            title: label,
            href: _joinZipPath(baseDir, split.path),
            fragment: split.fragment,
            volumeTitle: volume,
          ),
        );
      }
    }

    final rootOl = nav.querySelector('ol') ?? nav.querySelector('ul');
    if (rootOl != null) walkList(rootOl);
    return entries;
  }

  static List<_EpubNavEntry> _parseEpub2Ncx(String ncxXml, String baseDir) {
    final entries = <_EpubNavEntry>[];
    try {
      final doc = XmlDocument.parse(ncxXml);
      final navMap = doc.descendants
          .whereType<XmlElement>()
          .where((e) => e.name.local == 'navMap')
          .firstOrNull;
      if (navMap == null) return entries;

      void walkPoint(XmlElement pt, {String volume = ''}) {
        final label = pt.childElements
                .where((e) => e.name.local == 'navLabel')
                .firstOrNull
                ?.innerText
                .replaceAll(RegExp(r'\s+'), ' ')
                .trim() ??
            '';
        final rawSrc = pt.childElements
                .where((e) => e.name.local == 'content')
                .firstOrNull
                ?.getAttribute('src')
                ?.trim() ??
            '';
        final subPoints = pt.childElements
            .where((e) => e.name.local == 'navPoint')
            .toList();

        if (subPoints.isNotEmpty) {
          // 如果父节点与首个子节点指向不同文件，父节点也可能包含有效卷首内容；否则纯做卷名
          for (final sub in subPoints) {
            walkPoint(sub, volume: label.isNotEmpty ? label : volume);
          }
          return;
        }
        if (label.isEmpty || rawSrc.isEmpty) return;
        final split = _splitHrefAndFragment(rawSrc);
        entries.add(
          _EpubNavEntry(
            title: label,
            href: _joinZipPath(baseDir, split.path),
            fragment: split.fragment,
            volumeTitle: volume,
          ),
        );
      }

      for (final pt in navMap.childElements.where(
        (e) => e.name.local == 'navPoint',
      )) {
        walkPoint(pt);
      }
    } catch (_) {}
    return entries;
  }

  static String _extractAllEpubPlainText({
    required List<String> spineIdRefs,
    required Map<String, ({String href, String mediaType, String props})>
    manifestById,
    required Map<String, ArchiveFile> entriesByNormPath,
    required ArchiveFile? Function(String) lookupFile,
  }) {
    final buf = StringBuffer();
    final files = <ArchiveFile>[];
    for (final idref in spineIdRefs) {
      final item = manifestById[idref];
      if (item != null) {
        final f = lookupFile(item.href);
        if (f != null) files.add(f);
      }
    }
    if (files.isEmpty) {
      files.addAll(
        entriesByNormPath.values
            .where((f) {
              final l = f.name.toLowerCase();
              return l.endsWith('.xhtml') ||
                  l.endsWith('.html') ||
                  l.endsWith('.htm');
            })
            .toSet(),
      );
    }
    for (final f in files) {
      final htmlStr = TextEncodingDecoder.decodeBytes(
        Uint8List.fromList(f.content as List<int>),
      ).text;
      final t = _htmlToPlainText(htmlStr);
      if (t.isNotEmpty) {
        buf.writeln(t);
        buf.writeln();
      }
    }
    return buf.toString();
  }

  /// 基于 DOM 提取同一个 HTML 文件中 `[startId, endId)` 区间的文本（支持同文件多章 EPUB）。
  static String _extractHtmlSliceByFragments(
    String htmlStr, {
    String startId = '',
    String endId = '',
  }) {
    if (startId.isEmpty && endId.isEmpty) return _htmlToPlainText(htmlStr);
    final doc = html_parser.parse(htmlStr);
    final body = doc.body ?? doc.documentElement;
    if (body == null) return _htmlToPlainText(htmlStr);

    var capturing = startId.isEmpty;
    var stopped = false;
    final buf = StringBuffer();

    void walk(html_dom.Node node) {
      if (stopped) return;
      if (node is html_dom.Element) {
        final tag = node.localName?.toLowerCase() ?? '';
        if (tag == 'script' || tag == 'style' || tag == 'head') return;
        final idAttr = node.attributes['id'] ?? node.attributes['name'] ?? '';
        if (!capturing && startId.isNotEmpty && idAttr == startId) {
          capturing = true;
        } else if (capturing && endId.isNotEmpty && idAttr == endId) {
          stopped = true;
          return;
        }
        if (tag == 'br') {
          if (capturing) buf.write('\n');
          return;
        }
        final isBlock = const {
          'p',
          'div',
          'h1',
          'h2',
          'h3',
          'h4',
          'h5',
          'h6',
          'li',
          'blockquote',
          'section',
          'article',
          'tr',
        }.contains(tag);
        for (final child in node.nodes) {
          walk(child);
          if (stopped) return;
        }
        if (capturing && isBlock) {
          buf.write('\n');
        }
      } else if (node is html_dom.Text && capturing) {
        final t = node.text.replaceAll('\u00A0', ' ');
        if (t.trim().isNotEmpty) {
          buf.write(t);
        }
      }
    }

    walk(body);
    final sliced = _cleanExtractedHtmlLines(buf.toString());
    if (sliced.isNotEmpty) return sliced;
    return _htmlToPlainText(htmlStr);
  }

  static ({String title, String text}) _extractTitleAndTextFromHtml(
    String htmlStr,
  ) {
    final doc = html_parser.parse(htmlStr);
    final heading =
        doc.querySelector('h1, h2, h3, h4')?.text.trim() ??
        doc.querySelector('title')?.text.trim() ??
        '';
    final text = _htmlToPlainText(htmlStr);
    return (title: heading.replaceAll(RegExp(r'\s+'), ' ').trim(), text: text);
  }

  static List<
    ({
      String title,
      String volumeTitle,
      String content,
      List<String> imagePaths,
    })
  >
  _splitHtmlByHeadings(String htmlStr) {
    final doc = html_parser.parse(htmlStr);
    final body = doc.body ?? doc.documentElement;
    if (body == null) return const [];

    final sections =
        <
          ({
            String title,
            String volumeTitle,
            String content,
            List<String> imagePaths,
          })
        >[];
    var currentVolume = '';
    var currentTitle = '';
    final buf = StringBuffer();

    void flush() {
      final text = _cleanExtractedHtmlLines(buf.toString());
      buf.clear();
      if (text.isEmpty) return;
      sections.add((
        title: currentTitle.isNotEmpty
            ? currentTitle
            : '第 ${sections.length + 1} 章',
        volumeTitle: currentVolume,
        content: text,
        imagePaths: const [],
      ));
    }

    void walk(html_dom.Node node) {
      if (node is html_dom.Element) {
        final tag = node.localName?.toLowerCase() ?? '';
        if (tag == 'script' || tag == 'style' || tag == 'head' || tag == 'nav') {
          return;
        }
        if (tag == 'h1' || tag == 'h2' || tag == 'h3') {
          final hText = node.text.replaceAll(RegExp(r'\s+'), ' ').trim();
          if (hText.isNotEmpty && hText.length <= 70) {
            flush();
            if (tag == 'h1' &&
                RegExp(r'(?:卷|部|篇|volume|book|part)', caseSensitive: false)
                    .hasMatch(hText)) {
              currentVolume = hText;
              currentTitle = '';
            } else {
              currentTitle = hText;
            }
            return;
          }
        }
        if (tag == 'br') {
          buf.write('\n');
          return;
        }
        final isBlock = const {
          'p',
          'div',
          'h4',
          'h5',
          'h6',
          'li',
          'blockquote',
          'tr',
        }.contains(tag);
        for (final child in node.nodes) {
          walk(child);
        }
        if (isBlock) buf.write('\n');
      } else if (node is html_dom.Text) {
        final t = node.text.replaceAll('\u00A0', ' ');
        if (t.trim().isNotEmpty) buf.write(t);
      }
    }

    walk(body);
    flush();
    return sections;
  }

  static String _htmlToPlainText(String htmlStr) {
    final doc = html_parser.parse(htmlStr);
    final body = doc.body ?? doc.documentElement;
    if (body == null) return '';

    final buf = StringBuffer();
    void walk(html_dom.Node node) {
      if (node is html_dom.Element) {
        final tag = node.localName?.toLowerCase() ?? '';
        if (tag == 'script' || tag == 'style' || tag == 'head') return;
        if (tag == 'br') {
          buf.write('\n');
          return;
        }
        final isBlock = const {
          'p',
          'div',
          'h1',
          'h2',
          'h3',
          'h4',
          'h5',
          'h6',
          'li',
          'blockquote',
          'section',
          'article',
          'tr',
        }.contains(tag);
        for (final child in node.nodes) {
          walk(child);
        }
        if (isBlock) buf.write('\n');
      } else if (node is html_dom.Text) {
        final t = node.text.replaceAll('\u00A0', ' ');
        if (t.trim().isNotEmpty) buf.write(t);
      }
    }

    walk(body);
    return _cleanExtractedHtmlLines(buf.toString());
  }

  static String _cleanExtractedHtmlLines(String raw) {
    final lines = raw.replaceAll('\r\n', '\n').replaceAll('\r', '\n').split('\n');
    final out = <String>[];
    var emptyRun = 0;
    for (final line in lines) {
      final t = line.trim();
      if (t.isEmpty) {
        emptyRun++;
        if (emptyRun <= 1 && out.isNotEmpty) out.add('');
      } else {
        emptyRun = 0;
        out.add(t);
      }
    }
    while (out.isNotEmpty && out.last.isEmpty) {
      out.removeLast();
    }
    return out.join('\n');
  }

  static ({String path, String fragment}) _splitHrefAndFragment(String raw) {
    final hashIdx = raw.indexOf('#');
    if (hashIdx < 0) return (path: raw, fragment: '');
    return (
      path: raw.substring(0, hashIdx),
      fragment: raw.substring(hashIdx + 1),
    );
  }

  static String _dirnameZip(String path) {
    final norm = _normalizeZipPath(path);
    final idx = norm.lastIndexOf('/');
    return idx < 0 ? '' : norm.substring(0, idx);
  }

  static String _joinZipPath(String dir, String relative) {
    final rel = relative.replaceAll('\\', '/').trim();
    if (rel.startsWith('/')) return _normalizeZipPath(rel.substring(1));
    if (dir.isEmpty) return _normalizeZipPath(rel);
    return _normalizeZipPath('$dir/$rel');
  }

  static String _normalizeZipPath(String raw) {
    final parts = raw.replaceAll('\\', '/').split('/');
    final stack = <String>[];
    for (final seg in parts) {
      if (seg.isEmpty || seg == '.') continue;
      if (seg == '..') {
        if (stack.isNotEmpty) stack.removeLast();
      } else {
        stack.add(seg);
      }
    }
    return stack.join('/');
  }

  static String _extensionFromHref(String href) {
    final low = href.toLowerCase();
    if (low.endsWith('.png')) return 'png';
    if (low.endsWith('.webp')) return 'webp';
    if (low.endsWith('.gif')) return 'gif';
    return 'jpg';
  }
}
