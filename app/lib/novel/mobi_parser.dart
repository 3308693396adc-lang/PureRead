import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'text_encoding_decoder.dart';

/// MOBI / AZW3 / PRC / KF8 解析结果。
class ParsedMobiPayload {
  const ParsedMobiPayload({
    required this.title,
    required this.author,
    required this.htmlContent,
    this.coverBytes,
    this.coverExtension = 'jpg',
    this.isKf8 = false,
  });

  final String title;
  final String author;
  final String htmlContent;
  final Uint8List? coverBytes;
  final String coverExtension;
  final bool isKf8;
}

/// 纯 Dart MOBI / AZW3 / AZW / PRC / KF8 电子书解析器。
///
/// 支持：
/// - PalmDB (PDB) 记录表解析
/// - 无压缩 (1)、PalmDOC LZ77 (2)、HUFF/CDIC (17480) 三种官方压缩模式
/// - EXTH 扩展头解析（书名、作者、封面索引、KF8 Boundary Combo 双格式跳转）
/// - Extra Data Flags（trailing entry / multibyte overlap）严格剥离，防止跨 record 中文截断乱码
/// - DRM 加密文件明确友好提示（避免吐出乱码）
abstract final class MobiParser {
  static ParsedMobiPayload parse(Uint8List bytes, {String fallbackTitle = ''}) {
    if (bytes.length < 86) {
      throw const FormatException('文件过短，不是有效的 MOBI / AZW3 电子书');
    }
    final bd = ByteData.sublistView(bytes);
    final pdbTitle = _readNullTrimmedAscii(bytes, 0, 32);
    final recordCount = bd.getUint16(76, Endian.big);
    if (recordCount < 2 || 78 + recordCount * 8 > bytes.length) {
      throw const FormatException('MOBI / AZW3 记录表损坏');
    }

    final offsets = List<int>.generate(
      recordCount,
      (i) => bd.getUint32(78 + i * 8, Endian.big),
    );

    Uint8List recordSlice(int index) {
      if (index < 0 || index >= recordCount) return Uint8List(0);
      final start = offsets[index];
      final end = (index + 1 < recordCount) ? offsets[index + 1] : bytes.length;
      if (start < 0 || start >= bytes.length || end <= start) {
        return Uint8List(0);
      }
      return Uint8List.sublistView(
        bytes,
        start,
        math.min(end, bytes.length),
      );
    }

    // 先读第 0 个头部；如果是 Combo MOBI+KF8，查看 EXTH 121 (KF8 boundary) 决定是否升级到 KF8 段
    var headerRecordIndex = 0;
    final rec0 = recordSlice(0);
    final initialHeader = _parseMobiHeader(rec0);
    if (initialHeader.kf8Boundary > 0 &&
        initialHeader.kf8Boundary < recordCount) {
      // Combo 文件优先尝试 KF8 部分，若 KF8 加密或解析失败则安全回退到基础 MOBI 部分
      final kf8Rec = recordSlice(initialHeader.kf8Boundary);
      final kf8Header = _parseMobiHeader(kf8Rec);
      if (kf8Header.isValid && kf8Header.encryptionType == 0) {
        headerRecordIndex = initialHeader.kf8Boundary;
      }
    }

    final activeHeaderRec = recordSlice(headerRecordIndex);
    final header = _parseMobiHeader(activeHeaderRec);
    if (!header.isValid) {
      throw const FormatException('未识别到合法的 MOBI / PalmDOC 头部');
    }
    if (header.encryptionType != 0) {
      throw const FormatException('该 MOBI / AZW3 文件受 DRM 加密保护，请先解除 DRM 后导入');
    }

    _HuffCdicDecoder? huffDecoder;
    if (header.compression == 17480) {
      if (header.huffRecordOffset <= 0 ||
          headerRecordIndex + header.huffRecordOffset >= recordCount) {
        throw const FormatException('HUFF/CDIC 字典记录缺失，无法解压该文件');
      }
      final huffRec = recordSlice(headerRecordIndex + header.huffRecordOffset);
      final cdicRecs = <Uint8List>[];
      final cdicCount = math.max(0, header.huffRecordCount - 1);
      for (var i = 1; i <= cdicCount; i++) {
        final idx = headerRecordIndex + header.huffRecordOffset + i;
        if (idx < recordCount) {
          cdicRecs.add(recordSlice(idx));
        }
      }
      huffDecoder = _HuffCdicDecoder.parse(huffRec, cdicRecs);
    }

    // 顺序解压全部正文记录
    final textOut = BytesBuilder(copy: false);
    final totalTextRecords = math.min(
      header.textRecordCount,
      recordCount - headerRecordIndex - 1,
    );
    for (var i = 1; i <= totalTextRecords; i++) {
      var rec = recordSlice(headerRecordIndex + i);
      if (rec.isEmpty) continue;
      if (header.extraDataFlags != 0) {
        rec = _stripExtraData(rec, header.extraDataFlags);
      }
      if (rec.isEmpty) continue;

      final Uint8List decoded;
      switch (header.compression) {
        case 1: // No compression
          decoded = rec;
          break;
        case 2: // PalmDOC LZ77
          decoded = _decompressPalmDoc(rec);
          break;
        case 17480: // HUFF/CDIC
          decoded = huffDecoder!.decompress(rec);
          break;
        default:
          throw FormatException('暂不支持的 MOBI 压缩算法代码: ${header.compression}');
      }
      textOut.add(decoded);
    }

    var allTextBytes = textOut.takeBytes();
    if (header.textLength > 0 && header.textLength < allTextBytes.length) {
      allTextBytes = Uint8List.sublistView(allTextBytes, 0, header.textLength);
    }

    final encodingHint = header.textEncoding == 65001
        ? 'utf-8'
        : (header.textEncoding == 1252 ? 'cp1252' : '');
    final htmlText = TextEncodingDecoder.decodeWithHint(
      allTextBytes,
      encodingHint: encodingHint,
    );

    // 尝试提取封面图（从主头或初始头的 firstImageIndex + coverOffset）
    Uint8List? coverBytes;
    var coverExt = 'jpg';
    final imgBase = initialHeader.firstImageIndex > 0
        ? initialHeader.firstImageIndex
        : header.firstImageIndex;
    final coverOff = header.coverOffset >= 0
        ? header.coverOffset
        : (initialHeader.coverOffset >= 0
              ? initialHeader.coverOffset
              : (header.thumbOffset >= 0
                    ? header.thumbOffset
                    : initialHeader.thumbOffset));
    if (imgBase > 0 && coverOff >= 0) {
      final imgIdx = imgBase + coverOff;
      if (imgIdx > 0 && imgIdx < recordCount) {
        final candidate = recordSlice(imgIdx);
        final detected = _detectImageExtension(candidate);
        if (detected != null) {
          coverBytes = Uint8List.fromList(candidate);
          coverExt = detected;
        }
      }
    }

    final title = _firstNonEmpty([
      header.exthTitle,
      initialHeader.exthTitle,
      header.fullName,
      initialHeader.fullName,
      pdbTitle,
      fallbackTitle,
    ]);
    final author = _firstNonEmpty([header.exthAuthor, initialHeader.exthAuthor]);

    return ParsedMobiPayload(
      title: title,
      author: author,
      htmlContent: htmlText,
      coverBytes: coverBytes,
      coverExtension: coverExt,
      isKf8: header.mobiVersion >= 8,
    );
  }

  static _MobiHeaderInfo _parseMobiHeader(Uint8List rec) {
    if (rec.length < 16) return const _MobiHeaderInfo.invalid();
    final bd = ByteData.sublistView(rec);
    final compression = bd.getUint16(0, Endian.big);
    final textLength = bd.getUint32(4, Endian.big);
    final textRecordCount = bd.getUint16(8, Endian.big);
    final encryptionType = bd.getUint16(12, Endian.big);

    var isMobi = false;
    var mobiHeaderLen = 0;
    var mobiVersion = 0;
    var textEncoding = 65001;
    var fullName = '';
    var firstImageIndex = -1;
    var huffRecordOffset = 0;
    var huffRecordCount = 0;
    var exthFlags = 0;
    var extraDataFlags = 0;
    var exthTitle = '';
    var exthAuthor = '';
    var coverOffset = -1;
    var thumbOffset = -1;
    var kf8Boundary = -1;

    if (rec.length >= 32 &&
        rec[16] == 0x4D && // M
        rec[17] == 0x4F && // O
        rec[18] == 0x42 && // B
        rec[19] == 0x49) {
      // I
      isMobi = true;
      mobiHeaderLen = bd.getUint32(20, Endian.big);
      textEncoding = bd.getUint32(28, Endian.big);
      if (rec.length >= 40) {
        mobiVersion = bd.getUint32(36, Endian.big);
      }
      if (rec.length >= 92) {
        final nameOff = bd.getUint32(84, Endian.big);
        final nameLen = bd.getUint32(88, Endian.big);
        if (nameOff > 0 && nameLen > 0 && nameOff + nameLen <= rec.length) {
          fullName = TextEncodingDecoder.decodeWithHint(
            Uint8List.sublistView(rec, nameOff, nameOff + nameLen),
            encodingHint: textEncoding == 65001 ? 'utf-8' : 'cp1252',
          ).trim();
        }
      }
      if (rec.length >= 112) {
        final rawImg = bd.getUint32(108, Endian.big);
        if (rawImg != 0xFFFFFFFF) firstImageIndex = rawImg;
      }
      if (rec.length >= 120) {
        huffRecordOffset = bd.getUint32(112, Endian.big);
        huffRecordCount = bd.getUint32(116, Endian.big);
      }
      if (rec.length >= 132) {
        exthFlags = bd.getUint32(128, Endian.big);
      }
      if (mobiHeaderLen >= 228 && rec.length >= 244) {
        extraDataFlags = bd.getUint16(242, Endian.big);
      }

      // 解析 EXTH 扩展元数据头
      final hasExth = (exthFlags & 0x40) != 0;
      final exthStart = 16 + mobiHeaderLen;
      if (hasExth &&
          exthStart + 12 <= rec.length &&
          rec[exthStart] == 0x45 && // E
          rec[exthStart + 1] == 0x58 && // X
          rec[exthStart + 2] == 0x54 && // T
          rec[exthStart + 3] == 0x48) {
        // H
        final exthCount = bd.getUint32(exthStart + 8, Endian.big);
        var pos = exthStart + 12;
        for (var i = 0; i < exthCount && pos + 8 <= rec.length; i++) {
          final type = bd.getUint32(pos, Endian.big);
          final len = bd.getUint32(pos + 4, Endian.big);
          if (len < 8 || pos + len > rec.length) break;
          final data = Uint8List.sublistView(rec, pos + 8, pos + len);
          switch (type) {
            case 100: // Author
              final v = TextEncodingDecoder.decodeWithHint(
                data,
                encodingHint: textEncoding == 65001 ? 'utf-8' : 'cp1252',
              ).trim();
              if (v.isNotEmpty) {
                exthAuthor = exthAuthor.isEmpty ? v : '$exthAuthor / $v';
              }
              break;
            case 503: // Updated title
              final v = TextEncodingDecoder.decodeWithHint(
                data,
                encodingHint: textEncoding == 65001 ? 'utf-8' : 'cp1252',
              ).trim();
              if (v.isNotEmpty) exthTitle = v;
              break;
            case 201: // Cover offset
              if (data.length >= 4) {
                coverOffset = ByteData.sublistView(data).getUint32(0, Endian.big);
              }
              break;
            case 202: // Thumbnail offset
              if (data.length >= 4) {
                thumbOffset = ByteData.sublistView(data).getUint32(0, Endian.big);
              }
              break;
            case 121: // KF8 boundary
              if (data.length >= 4) {
                final v = ByteData.sublistView(data).getUint32(0, Endian.big);
                if (v != 0xFFFFFFFF) kf8Boundary = v;
              }
              break;
          }
          pos += len;
        }
      }
    }

    final validCompression =
        compression == 1 || compression == 2 || compression == 17480;
    return _MobiHeaderInfo(
      isValid: (isMobi || validCompression) && textRecordCount > 0,
      compression: compression,
      textLength: textLength,
      textRecordCount: textRecordCount,
      encryptionType: encryptionType,
      mobiVersion: mobiVersion,
      textEncoding: textEncoding,
      fullName: fullName,
      firstImageIndex: firstImageIndex,
      huffRecordOffset: huffRecordOffset,
      huffRecordCount: huffRecordCount,
      extraDataFlags: extraDataFlags,
      exthTitle: exthTitle,
      exthAuthor: exthAuthor,
      coverOffset: coverOffset,
      thumbOffset: thumbOffset,
      kf8Boundary: kf8Boundary,
    );
  }

  /// 按 MOBI 规范剥离每个正文记录尾部的 Extra Data（trailing entries + multibyte overlap）。
  static Uint8List _stripExtraData(Uint8List data, int flags) {
    var end = data.length;
    // 高位标志位（bit 1..15）：每个置位对应末尾一个反向变长整数指示的字节数
    for (var bit = 15; bit >= 1; bit--) {
      if ((flags & (1 << bit)) != 0) {
        final size = _readTrailingVarInt(data, end);
        if (size <= 0 || size > end) break;
        end -= size;
      }
    }
    // bit 0：多字节字符重叠尾部（低 2 位 + 1 表示尾部附加字节数）
    if ((flags & 1) != 0 && end > 0) {
      final overlap = (data[end - 1] & 0x03) + 1;
      if (overlap <= end) {
        end -= overlap;
      }
    }
    return Uint8List.sublistView(data, 0, math.max(0, end));
  }

  static int _readTrailingVarInt(Uint8List data, int end) {
    var value = 0;
    var shift = 0;
    for (var i = end - 1; i >= math.max(0, end - 4); i--) {
      final b = data[i];
      value |= (b & 0x7F) << shift;
      shift += 7;
      if ((b & 0x80) != 0) {
        return value;
      }
    }
    return value;
  }

  /// 标准 PalmDOC LZ77 解压算法。
  static Uint8List _decompressPalmDoc(Uint8List src) {
    final out = <int>[];
    var i = 0;
    final len = src.length;
    while (i < len) {
      final b = src[i++];
      if (b == 0x00 || (b >= 0x09 && b <= 0x7F)) {
        out.add(b);
      } else if (b >= 0x01 && b <= 0x08) {
        // 紧跟 b 个原始字面字节
        final count = math.min(b, len - i);
        for (var j = 0; j < count; j++) {
          out.add(src[i++]);
        }
      } else if (b >= 0xC0) {
        // 空格 + (b ^ 0x80)
        out.add(0x20);
        out.add(b ^ 0x80);
      } else {
        // 0x80..0xBF: 2 字节 LZ77 (distance, length)
        if (i >= len) break;
        final next = src[i++];
        final combined = (b << 8) | next;
        final distance = (combined >> 3) & 0x07FF;
        final copyLen = (combined & 0x07) + 3;
        if (distance <= 0 || distance > out.length) continue;
        for (var j = 0; j < copyLen; j++) {
          out.add(out[out.length - distance]);
        }
      }
    }
    return Uint8List.fromList(out);
  }

  static String _readNullTrimmedAscii(Uint8List bytes, int offset, int length) {
    final end = math.min(bytes.length, offset + length);
    var actualEnd = offset;
    while (actualEnd < end && bytes[actualEnd] != 0) {
      actualEnd++;
    }
    return latin1
        .decode(Uint8List.sublistView(bytes, offset, actualEnd), allowInvalid: true)
        .trim();
  }

  static String? _detectImageExtension(Uint8List b) {
    if (b.length < 12) return null;
    if (b[0] == 0xFF && b[1] == 0xD8 && b[2] == 0xFF) return 'jpg';
    if (b[0] == 0x89 && b[1] == 0x50 && b[2] == 0x4E && b[3] == 0x47) {
      return 'png';
    }
    if (b[0] == 0x47 && b[1] == 0x49 && b[2] == 0x46) return 'gif';
    if (b[0] == 0x52 &&
        b[1] == 0x49 &&
        b[2] == 0x46 &&
        b[3] == 0x46 &&
        b[8] == 0x57 &&
        b[9] == 0x45 &&
        b[10] == 0x42 &&
        b[11] == 0x50) {
      return 'webp';
    }
    return null;
  }

  static String _firstNonEmpty(List<String> candidates) {
    for (final c in candidates) {
      final t = c.trim();
      if (t.isNotEmpty) return t;
    }
    return '';
  }
}

class _MobiHeaderInfo {
  const _MobiHeaderInfo({
    required this.isValid,
    required this.compression,
    required this.textLength,
    required this.textRecordCount,
    required this.encryptionType,
    required this.mobiVersion,
    required this.textEncoding,
    required this.fullName,
    required this.firstImageIndex,
    required this.huffRecordOffset,
    required this.huffRecordCount,
    required this.extraDataFlags,
    required this.exthTitle,
    required this.exthAuthor,
    required this.coverOffset,
    required this.thumbOffset,
    required this.kf8Boundary,
  });

  const _MobiHeaderInfo.invalid()
    : isValid = false,
      compression = 0,
      textLength = 0,
      textRecordCount = 0,
      encryptionType = 0,
      mobiVersion = 0,
      textEncoding = 65001,
      fullName = '',
      firstImageIndex = -1,
      huffRecordOffset = 0,
      huffRecordCount = 0,
      extraDataFlags = 0,
      exthTitle = '',
      exthAuthor = '',
      coverOffset = -1,
      thumbOffset = -1,
      kf8Boundary = -1;

  final bool isValid;
  final int compression;
  final int textLength;
  final int textRecordCount;
  final int encryptionType;
  final int mobiVersion;
  final int textEncoding;
  final String fullName;
  final int firstImageIndex;
  final int huffRecordOffset;
  final int huffRecordCount;
  final int extraDataFlags;
  final String exthTitle;
  final String exthAuthor;
  final int coverOffset;
  final int thumbOffset;
  final int kf8Boundary;
}

/// HUFF/CDIC 解压器（支持高压缩率 MOBI / AZW3 文件）。
class _HuffCdicDecoder {
  _HuffCdicDecoder({
    required this.dict1,
    required this.minCode,
    required this.maxCode,
    required this.dictionary,
  });

  final List<({int codelen, bool term, int maxcode})> dict1;
  final List<int> minCode;
  final List<int> maxCode;
  final List<({Uint8List slice, bool flag})> dictionary;

  static _HuffCdicDecoder parse(Uint8List huff, List<Uint8List> cdics) {
    if (huff.length < 24 ||
        huff[0] != 0x48 ||
        huff[1] != 0x55 ||
        huff[2] != 0x46 ||
        huff[3] != 0x46) {
      throw const FormatException('HUFF 头部无效');
    }
    final hbd = ByteData.sublistView(huff);
    final off1 = hbd.getUint32(8, Endian.big);
    final off2 = hbd.getUint32(12, Endian.big);
    if (off1 + 256 * 4 > huff.length || off2 + 64 * 4 > huff.length) {
      throw const FormatException('HUFF 查表区域损坏');
    }

    final dict1 = List<({int codelen, bool term, int maxcode})>.generate(256, (
      i,
    ) {
      final v = hbd.getUint32(off1 + i * 4, Endian.big);
      final codelen = v & 0x1F;
      final term = (v & 0x80) != 0;
      var maxc = v >> 8;
      if (!term) {
        maxc = ((maxc + 1) << (32 - codelen)) - 1;
      }
      return (codelen: codelen, term: term, maxcode: maxc);
    });

    final minCode = List<int>.filled(33, 0);
    final maxCode = List<int>.filled(33, 0);
    for (var codelen = 1; codelen <= 32; codelen++) {
      final base = off2 + (codelen - 1) * 8;
      final mn = hbd.getUint32(base, Endian.big);
      final mx = hbd.getUint32(base + 4, Endian.big);
      minCode[codelen] = mn << (32 - codelen);
      maxCode[codelen] = ((mx + 1) << (32 - codelen)) - 1;
    }

    final dictionary = <({Uint8List slice, bool flag})>[];
    for (final cdic in cdics) {
      if (cdic.length < 16 ||
          cdic[0] != 0x43 ||
          cdic[1] != 0x44 ||
          cdic[2] != 0x49 ||
          cdic[3] != 0x43) {
        continue;
      }
      final cbd = ByteData.sublistView(cdic);
      final phrases = cbd.getUint32(8, Endian.big);
      final bits = cbd.getUint32(12, Endian.big);
      final n = math.min(1 << bits, phrases - dictionary.length);
      for (var i = 0; i < n; i++) {
        if (16 + i * 2 + 2 > cdic.length) break;
        final off = cbd.getUint16(16 + i * 2, Endian.big);
        final absOff = 16 + off;
        if (absOff + 2 > cdic.length) {
          dictionary.add((slice: Uint8List(0), flag: true));
          continue;
        }
        final blen = cbd.getUint16(absOff, Endian.big);
        final sliceLen = blen & 0x7FFF;
        final flag = (blen & 0x8000) != 0;
        final sliceEnd = math.min(cdic.length, absOff + 2 + sliceLen);
        dictionary.add((
          slice: Uint8List.sublistView(cdic, absOff + 2, sliceEnd),
          flag: flag,
        ));
      }
    }

    return _HuffCdicDecoder(
      dict1: dict1,
      minCode: minCode,
      maxCode: maxCode,
      dictionary: dictionary,
    );
  }

  Uint8List decompress(Uint8List data) {
    final out = BytesBuilder(copy: false);
    _unpack(data, out, depth: 0);
    return out.takeBytes();
  }

  void _unpack(Uint8List data, BytesBuilder out, {required int depth}) {
    if (depth > 32 || data.isEmpty) return;
    var bitsLeft = data.length * 8;
    var pos = 0;
    var x = _read64(data, 0);
    var n = 32;

    while (bitsLeft > 0) {
      if (n <= 0) {
        pos += 4;
        x = _read64(data, pos);
        n += 32;
      }
      final code = (x >>> n) & 0xFFFFFFFF;
      final d = dict1[(code >>> 24) & 0xFF];
      var codelen = d.codelen;
      var maxcode = d.maxcode;
      if (!d.term) {
        while (codelen < 32 && code < minCode[codelen]) {
          codelen++;
        }
        maxcode = maxCode[codelen];
      }
      if (codelen <= 0) break;
      n -= codelen;
      bitsLeft -= codelen;
      if (bitsLeft < 0) break;

      final r = (maxcode - code) >>> (32 - codelen);
      if (r < 0 || r >= dictionary.length) continue;
      final entry = dictionary[r];
      if (entry.flag) {
        out.add(entry.slice);
      } else {
        _unpack(entry.slice, out, depth: depth + 1);
      }
    }
  }

  static int _read64(Uint8List data, int offset) {
    var val = 0;
    for (var i = 0; i < 8; i++) {
      val = (val << 8) | (offset + i < data.length ? data[offset + i] : 0);
    }
    return val;
  }
}
