import 'dart:convert';
import 'dart:typed_data';

import 'package:charset/charset.dart';

/// 小说/电子书文本自动编码探测与无乱码解码器。
///
/// 完整覆盖中文下载整本小说最常见的编码：
/// - UTF-8（含/不含 BOM）
/// - UTF-16 LE / UTF-16 BE（含/不含 BOM）
/// - GBK / GB2312 / GB18030 兼容子集
/// - Windows-1252 / Latin-1 兜底
abstract final class TextEncodingDecoder {
  static const GbkCodec _gbkStrict = GbkCodec(allowMalformed: false);
  static const GbkCodec _gbkLoose = GbkCodec(allowMalformed: true);
  static const Utf16Decoder _utf16Decoder = Utf16Decoder();

  /// 将原始字节流自动识别编码并规范化换行符（`\n`）与首部 BOM。
  static ({String text, String encodingName}) decodeBytes(Uint8List bytes) {
    if (bytes.isEmpty) {
      return (text: '', encodingName: 'utf-8');
    }

    // 1. BOM 精确判定
    if (bytes.length >= 3 &&
        bytes[0] == 0xEF &&
        bytes[1] == 0xBB &&
        bytes[2] == 0xBF) {
      final raw = utf8.decode(bytes.sublist(3), allowMalformed: true);
      return (text: normalizeLineEndings(raw), encodingName: 'utf-8-bom');
    }
    if (bytes.length >= 2 && bytes[0] == 0xFF && bytes[1] == 0xFE) {
      final raw = _utf16Decoder.decodeUtf16Le(bytes, 2);
      return (text: normalizeLineEndings(raw), encodingName: 'utf-16le');
    }
    if (bytes.length >= 2 && bytes[0] == 0xFE && bytes[1] == 0xFF) {
      final raw = _utf16Decoder.decodeUtf16Be(bytes, 2);
      return (text: normalizeLineEndings(raw), encodingName: 'utf-16be');
    }

    // 2. 无 BOM 的 UTF-16 启发式检测（前 4 KB 中大量 0x00 集中在奇/偶字节位）
    final sampleLen = bytes.length < 4096 ? bytes.length : 4096;
    var evenZeros = 0;
    var oddZeros = 0;
    for (var i = 0; i < sampleLen; i++) {
      if (bytes[i] == 0) {
        if (i.isEven) {
          evenZeros++;
        } else {
          oddZeros++;
        }
      }
    }
    if (sampleLen >= 16) {
      final threshold = sampleLen * 0.15;
      if (oddZeros > threshold && evenZeros < sampleLen * 0.03) {
        final raw = _utf16Decoder.decodeUtf16Le(bytes);
        return (text: normalizeLineEndings(raw), encodingName: 'utf-16le');
      }
      if (evenZeros > threshold && oddZeros < sampleLen * 0.03) {
        final raw = _utf16Decoder.decodeUtf16Be(bytes);
        return (text: normalizeLineEndings(raw), encodingName: 'utf-16be');
      }
    }

    // 3. 严格 UTF-8 验证（合法 UTF-8 几乎不会与 GBK 偶然碰撞）
    try {
      final raw = utf8.decode(bytes, allowMalformed: false);
      return (text: normalizeLineEndings(raw), encodingName: 'utf-8');
    } on FormatException {
      // 非严格 UTF-8，继续检测 GBK / GB18030
    }

    // 4. 严格 GBK 解码（国内下载 TXT 小说最常见编码）
    try {
      final raw = _gbkStrict.decode(bytes);
      return (text: normalizeLineEndings(raw), encodingName: 'gbk');
    } on FormatException {
      // 文件局部存在残缺字节，按样本质量在宽松 UTF-8 与宽松 GBK 间择优
    }

    final sample = bytes.length <= 16384 ? bytes : bytes.sublist(0, 16384);
    final utf8Sample = utf8.decode(sample, allowMalformed: true);
    final gbkSample = _gbkLoose.decode(sample);
    if (_scoreDecodedQuality(gbkSample) >= _scoreDecodedQuality(utf8Sample)) {
      return (
        text: normalizeLineEndings(_gbkLoose.decode(bytes)),
        encodingName: 'gbk',
      );
    }
    return (
      text: normalizeLineEndings(utf8.decode(bytes, allowMalformed: true)),
      encodingName: 'utf-8',
    );
  }

  /// 按声明编码解码（供 MOBI / HTML / XML 等显式指定编码的格式复用）。
  static String decodeWithHint(Uint8List bytes, {String? encodingHint}) {
    final hint = (encodingHint ?? '').trim().toLowerCase();
    if (hint == 'utf-8' || hint == 'utf8' || hint == '65001') {
      try {
        return normalizeLineEndings(utf8.decode(bytes, allowMalformed: false));
      } on FormatException {
        return decodeBytes(bytes).text;
      }
    }
    if (hint.contains('gbk') ||
        hint.contains('gb2312') ||
        hint.contains('gb18030')) {
      return normalizeLineEndings(_gbkLoose.decode(bytes));
    }
    if (hint == 'cp1252' || hint == 'windows-1252' || hint == '1252') {
      // 某些工具导出中文 MOBI 时头写 1252，实际塞的是 UTF-8 或 GBK，先检查高字节质量。
      try {
        final asUtf8 = utf8.decode(bytes, allowMalformed: false);
        if (_containsCjk(asUtf8)) return normalizeLineEndings(asUtf8);
      } catch (_) {}
      final asLatin = latin1.decode(bytes, allowInvalid: true);
      final sample = bytes.length <= 8192 ? bytes : bytes.sublist(0, 8192);
      final gbkSample = _gbkLoose.decode(sample);
      if (_cjkRatio(gbkSample) > 0.2 &&
          _scoreDecodedQuality(gbkSample) >
              _scoreDecodedQuality(
                latin1.decode(sample, allowInvalid: true),
              )) {
        return normalizeLineEndings(_gbkLoose.decode(bytes));
      }
      return normalizeLineEndings(asLatin);
    }
    return decodeBytes(bytes).text;
  }

  /// 统一换行符并移除不可见 BOM 控制字符。
  static String normalizeLineEndings(String input) {
    var out = input;
    if (out.startsWith('\uFEFF')) {
      out = out.substring(1);
    }
    if (out.contains('\r')) {
      out = out.replaceAll('\r\n', '\n').replaceAll('\r', '\n');
    }
    return out;
  }

  static bool _containsCjk(String s) {
    for (final rune in s.runes) {
      if (rune >= 0x4E00 && rune <= 0x9FFF) return true;
    }
    return false;
  }

  static double _cjkRatio(String s) {
    if (s.isEmpty) return 0;
    var cjk = 0;
    var total = 0;
    for (final rune in s.runes) {
      if (rune <= 0x20) continue;
      total++;
      if (rune >= 0x4E00 && rune <= 0x9FFF) cjk++;
    }
    return total == 0 ? 0 : cjk / total;
  }

  static double _scoreDecodedQuality(String text) {
    if (text.isEmpty) return -1e9;
    var good = 0;
    var bad = 0;
    for (final rune in text.runes) {
      if (rune == 0xFFFD || rune == 0xE7B3 || (rune < 0x20 && rune != 0x0A && rune != 0x09)) {
        bad += 4;
      } else if ((rune >= 0x4E00 && rune <= 0x9FFF) ||
          (rune >= 0x3000 && rune <= 0x303F) ||
          (rune >= 0xFF00 && rune <= 0xFFEF)) {
        good += 3;
      } else if (rune >= 0x20 && rune <= 0x7E) {
        good += 1;
      } else {
        // 非常见生僻区/拉丁扩展乱码扣分
        bad += 1;
      }
    }
    return (good - bad * 2.5).toDouble();
  }
}
