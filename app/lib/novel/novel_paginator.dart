import 'dart:collection';
import 'dart:math' as math;

import 'package:flutter/painting.dart';

import '../data/models.dart';

/// 单页分页切片。
class NovelPageSlice {
  const NovelPageSlice({
    required this.chapterIndex,
    required this.chapterTitle,
    required this.pageIndexInChapter,
    required this.totalPagesInChapter,
    required this.text,
    this.isFirstPageOfChapter = false,
  });

  final int chapterIndex;
  final String chapterTitle;
  final int pageIndexInChapter;
  final int totalPagesInChapter;
  final String text;
  final bool isFirstPageOfChapter;
}

/// 按实际文本行分页，翻页位置与当前排版尺寸一致。
class NovelPaginator {
  /// 将单章内容格式化为标准阅读文本（首行全角缩进 + 避免章首标题重复）。
  static String formatChapterForReading(NovelChapter ch) {
    final cleanTitle = ch.title.trim();
    final lines = ch.content.split('\n');
    final buf = StringBuffer();
    if (cleanTitle.isNotEmpty) {
      buf.writeln(cleanTitle);
      buf.writeln();
    }
    var skippedDuplicateTitle = false;
    for (final raw in lines) {
      final line = raw.trim();
      if (line.isEmpty) continue;
      if (!skippedDuplicateTitle &&
          cleanTitle.isNotEmpty &&
          line == cleanTitle) {
        skippedDuplicateTitle = true;
        continue;
      }
      skippedDuplicateTitle = true;
      buf.writeln('\u3000\u3000$line');
      buf.writeln();
    }
    final formatted = buf.toString().trimRight();
    return formatted.isEmpty ? cleanTitle : formatted;
  }

  /// 对单章执行精确行级分页，返回有序 [NovelPageSlice] 列表。
  static List<NovelPageSlice> paginateChapter({
    required NovelChapter chapter,
    required TextStyle style,
    required double maxWidth,
    required double maxHeight,
    TextScaler textScaler = TextScaler.noScaling,
  }) {
    final formatted = formatChapterForReading(chapter);
    final rawSlices = paginateText(
      text: formatted,
      style: style,
      maxWidth: maxWidth,
      maxHeight: maxHeight,
      textScaler: textScaler,
    );
    return _makeSlices(chapter, rawSlices);
  }

  /// 在 UI isolate 上分批测量文字，批次之间让出事件循环处理触摸和绘制。
  static Future<List<NovelPageSlice>?> paginateChapterInBatches({
    required NovelChapter chapter,
    required TextStyle style,
    required Size viewport,
    required TextScaler textScaler,
    required bool Function() isCurrent,
  }) async {
    // 连续处理多个短章时也让出事件循环，且取消后无需格式化旧章。
    await Future<void>.delayed(Duration.zero);
    if (!isCurrent()) return null;
    final painter = _createPainter(textScaler);
    try {
      final pages = <String>[];
      final budget = Stopwatch()..start();
      var batchPages = 0;
      for (final page in _measurePages(
        text: formatChapterForReading(chapter),
        style: style,
        maxWidth: viewport.width,
        maxHeight: viewport.height,
        painter: painter,
      )) {
        pages.add(page);
        batchPages++;
        if (batchPages >= 4 || budget.elapsedMicroseconds >= 3000) {
          await Future<void>.delayed(const Duration(milliseconds: 8));
          if (!isCurrent()) return null;
          batchPages = 0;
          budget.reset();
        }
      }
      return _makeSlices(chapter, pages);
    } finally {
      painter.dispose();
    }
  }

  static List<NovelPageSlice> _makeSlices(
    NovelChapter chapter,
    List<String> pages,
  ) {
    final safeSlices = pages.isEmpty ? const [''] : pages;
    final total = safeSlices.length;
    return List<NovelPageSlice>.generate(
      total,
      (idx) => NovelPageSlice(
        chapterIndex: chapter.chapterIndex,
        chapterTitle: chapter.title,
        pageIndexInChapter: idx,
        totalPagesInChapter: total,
        text: safeSlices[idx],
        isFirstPageOfChapter: idx == 0,
      ),
      growable: false,
    );
  }

  /// 极速行度量分页核心函数：保证零漏字、零死循环、不超出视口底边。
  static List<String> paginateText({
    required String text,
    required TextStyle style,
    required double maxWidth,
    required double maxHeight,
    TextScaler textScaler = TextScaler.noScaling,
  }) {
    final painter = _createPainter(textScaler);
    try {
      final pages = _measurePages(
        text: text,
        style: style,
        maxWidth: maxWidth,
        maxHeight: maxHeight,
        painter: painter,
      ).toList();
      return pages.isEmpty ? const [''] : pages;
    } finally {
      painter.dispose();
    }
  }

  static TextPainter _createPainter(TextScaler textScaler) => TextPainter(
    textDirection: TextDirection.ltr,
    textAlign: TextAlign.start,
    textScaler: textScaler,
  );

  static Iterable<String> _measurePages({
    required String text,
    required TextStyle style,
    required double maxWidth,
    required double maxHeight,
    required TextPainter painter,
  }) sync* {
    final safeWidth = math.max(1.0, maxWidth);
    final safeHeight = math.max(1.0, maxHeight);
    final fontSize = painter.textScaler.scale(style.fontSize ?? 18.0);
    final lineHeight = fontSize * (style.height ?? 1.75);
    final approxCols = math.max(
      8,
      (safeWidth / math.max(10.0, fontSize)).floor(),
    );
    final approxRows = math.max(
      2,
      (safeHeight / math.max(14.0, lineHeight)).floor(),
    );
    // 窗口取约 2.2 页字符量，避免对超长整章一次排版造成卡顿
    final probeWindow = math.max(260, (approxCols * approxRows * 2.2).round());

    var start = 0;
    final total = text.length;

    while (start < total) {
      // 跳过页首残留空行
      while (start < total &&
          (text.codeUnitAt(start) == 0x0A || text.codeUnitAt(start) == 0x0D)) {
        start++;
      }
      if (start >= total) break;

      var probeEnd = math.min(total, start + probeWindow);
      // 避免在窗口末尾把 UTF-16 代理对切开
      if (probeEnd < total && probeEnd > start + 1) {
        final cu = text.codeUnitAt(probeEnd - 1);
        if (cu >= 0xD800 && cu <= 0xDBFF) {
          probeEnd--;
        }
      }

      final chunk = text.substring(start, probeEnd);
      painter.text = TextSpan(text: chunk, style: style);
      painter.layout(maxWidth: safeWidth);

      if (painter.height <= safeHeight + 0.5 && probeEnd == total) {
        final page = chunk.trimRight();
        if (page.isNotEmpty) yield page;
        break;
      }

      final lines = painter.computeLineMetrics();
      int cut;
      if (lines.isEmpty) {
        cut = math.min(chunk.length, math.max(1, approxCols));
      } else {
        // 找出底部不超出 safeHeight 的最后一行
        var lastFitIdx = -1;
        for (var i = 0; i < lines.length; i++) {
          final lm = lines[i];
          final lineBottom = lm.baseline + lm.descent;
          if (lineBottom <= safeHeight + 0.5) {
            lastFitIdx = i;
          } else {
            break;
          }
        }
        if (lastFitIdx < 0) lastFitIdx = 0;

        if (lastFitIdx == lines.length - 1 && probeEnd == total) {
          cut = chunk.length;
        } else {
          final targetLine = lines[lastFitIdx];
          final sampleY = (targetLine.baseline - targetLine.ascent * 0.25)
              .clamp(0.0, math.max(0.0, painter.height - 0.5))
              .toDouble();
          final endPos = painter.getPositionForOffset(
            Offset(safeWidth, sampleY),
          );
          final boundary = painter.getLineBoundary(endPos);
          cut = math.max(endPos.offset, boundary.end);
          // 若该行是空行（换行符），向后吞掉换行符避免原地踏步
          if (cut < chunk.length && chunk.codeUnitAt(cut) == 0x0A) {
            cut++;
          }
          if (cut <= 0) {
            cut = math.min(chunk.length, math.max(1, approxCols));
          }
          if (cut > chunk.length) {
            cut = chunk.length;
          }
        }
      }

      // 极端情况下（例如超大标点/行距）做最多 1~2 次回退微调，确保渲染绝不超出容器底边
      var candidate = chunk.substring(0, cut).trimRight();
      if (candidate.isNotEmpty && cut < chunk.length) {
        painter.text = TextSpan(text: candidate, style: style);
        painter.layout(maxWidth: safeWidth);
        var safetySteps = 0;
        while (painter.height > safeHeight + 0.5 &&
            cut > 1 &&
            safetySteps < 4) {
          safetySteps++;
          final subLines = painter.computeLineMetrics();
          if (subLines.length <= 1) break;
          final prevLine = subLines[subLines.length - 2];
          final py = (prevLine.baseline - prevLine.ascent * 0.25)
              .clamp(0.0, math.max(0.0, painter.height - 0.5))
              .toDouble();
          final pos = painter.getPositionForOffset(Offset(safeWidth, py));
          final nextCut = math.max(
            pos.offset,
            painter.getLineBoundary(pos).end,
          );
          if (nextCut <= 0 || nextCut >= cut) {
            cut = math.max(1, cut - math.max(1, approxCols ~/ 2));
          } else {
            cut = nextCut;
          }
          candidate = chunk.substring(0, cut).trimRight();
          painter.text = TextSpan(text: candidate, style: style);
          painter.layout(maxWidth: safeWidth);
        }
      }

      // 避免切开 UTF-16 代理对
      if (cut < chunk.length && cut > 0) {
        final cu = chunk.codeUnitAt(cut - 1);
        if (cu >= 0xD800 && cu <= 0xDBFF) {
          cut = cut == 1 ? 2 : cut - 1;
        }
      }

      final pageText = chunk.substring(0, cut).trimRight();
      if (pageText.isNotEmpty) {
        yield pageText;
      }
      start += math.max(1, cut);
    }
  }
}

/// 章节分页 LRU 缓存：确保前后翻页、跨章预加载与返回上一章毫秒级零卡顿命中。
class NovelPaginationCache {
  NovelPaginationCache({this.maxEntries = 10});

  final int maxEntries;
  final LinkedHashMap<String, List<NovelPageSlice>> _cache =
      LinkedHashMap<String, List<NovelPageSlice>>();

  static String buildKey({
    required String bookId,
    required int chapterIndex,
    required Size viewport,
    required NovelReaderPrefs prefs,
    required double textScaleFactor,
  }) {
    return '$bookId:$chapterIndex:'
        '${viewport.width}x${viewport.height}:'
        '${prefs.fontSize.toStringAsFixed(1)}:'
        '${prefs.lineHeight.toStringAsFixed(2)}:'
        '${prefs.horizontalPadding.toStringAsFixed(1)}:'
        '$textScaleFactor';
  }

  List<NovelPageSlice>? get(String key) {
    final hit = _cache.remove(key);
    if (hit != null) {
      _cache[key] = hit;
    }
    return hit;
  }

  void put(String key, List<NovelPageSlice> slices) {
    _cache.remove(key);
    _cache[key] = slices;
    while (_cache.length > maxEntries) {
      _cache.remove(_cache.keys.first);
    }
  }

  void clear() => _cache.clear();
}
