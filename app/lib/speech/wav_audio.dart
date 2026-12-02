import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// RIFF/WAVE PCM16/float32 reader. No compressed or disguised files accepted.
class WavAudio {
  const WavAudio(
    this.rate,
    this.channels,
    this.bits,
    this.format,
    this.offset,
    this.length,
  );
  final int rate, channels, bits, format, offset, length;
  int get frames => length ~/ (channels * bits ~/ 8);
  int get durationMs => frames * 1000 ~/ rate;

  static Future<WavAudio> inspect(File file) async {
    final f = await file.open();
    try {
      final size = await f.length();
      if (size < 44 || size > 350000000) {
        throw const FormatException("Unsupported WAV size");
      }
      final h = await f.read(12);
      if (ascii.decode(h.sublist(0, 4)) != 'RIFF' ||
          ascii.decode(h.sublist(8, 12)) != 'WAVE') {
        throw const FormatException("Choose standard PCM WAV audio");
      }
      int? rate, channels, bits, format;
      var at = 12;
      while (at + 8 <= size) {
        await f.setPosition(at);
        final chunk = await f.read(8);
        final n = ByteData.sublistView(chunk).getUint32(4, Endian.little);
        if (at + 8 + n > size) throw const FormatException("WAV file was not fully saved");
        final tag = ascii.decode(chunk.sublist(0, 4), allowInvalid: true);
        if (tag == 'fmt ') {
          if (n < 16 || n > 4096) throw const FormatException("Unsupported WAV format");
          final d = ByteData.sublistView(await f.read(n));
          format = d.getUint16(0, Endian.little);
          channels = d.getUint16(2, Endian.little);
          rate = d.getUint32(4, Endian.little);
          bits = d.getUint16(14, Endian.little);
        } else if (tag == 'data') {
          if (rate == null ||
              channels == null ||
              bits == null ||
              format == null ||
              rate < 8000 ||
              rate > 96000 ||
              channels < 1 ||
              channels > 2 ||
              !((format == 1 && bits == 16) || (format == 3 && bits == 32)) ||
              n == 0 ||
              n % (channels * bits ~/ 8) != 0) {
            throw const FormatException("Supports mono/stereo PCM16 or floating-point WAV");
          }
          final result = WavAudio(rate, channels, bits, format, at + 8, n);
          return result;
        }
        at += 8 + n + n % 2;
      }
      throw const FormatException("Audio has no readable data");
    } finally {
      await f.close();
    }
  }

  Float32List samples(Uint8List bytes) {
    final b = ByteData.sublistView(bytes);
    final stride = channels * bits ~/ 8;
    final out = Float32List(bytes.length ~/ stride);
    for (var i = 0; i < out.length; i++) {
      var sample = 0.0;
      for (var c = 0; c < channels; c++) {
        final pos = i * stride + c * bits ~/ 8;
        sample += format == 1
            ? b.getInt16(pos, Endian.little) / 32768
            : b.getFloat32(pos, Endian.little);
      }
      out[i] = (sample / channels).clamp(-1.0, 1.0);
    }
    return out;
  }

  /// Only recover a journalled, app-owned PCM16/16k/mono capture. Android's
  /// recorder reserves 44 zero bytes until stop(), unlike the Windows encoder.
  /// Create a corrected copy; never rewrite the interrupted original in place.
  static Future<File> recoverPending(File file) async {
    try {
      await inspect(file);
      return file;
    } on FormatException {
      // A known unfinished header may still have complete PCM frames.
    }
    final f = await file.open();
    late Uint8List h;
    late int size;
    try {
      size = await f.length();
      if (size <= 44 || size > 350000000 || (size - 44).isOdd) {
        throw const FormatException("Pending recording frames are incomplete or out of range. Original is retained.");
      }
      h = await f.read(44);
      final d = ByteData.sublistView(h);
      final emptyHeader = h.every((b) => b == 0);
      final knownHeader =
          ascii.decode(h.sublist(0, 4), allowInvalid: true) == 'RIFF' &&
          ascii.decode(h.sublist(8, 16), allowInvalid: true) == 'WAVEfmt ' &&
          ascii.decode(h.sublist(36, 40), allowInvalid: true) == 'data' &&
          d.getUint32(16, Endian.little) == 16 &&
          d.getUint16(20, Endian.little) == 1 &&
          d.getUint16(22, Endian.little) == 1 &&
          d.getUint32(24, Endian.little) == 16000 &&
          d.getUint16(34, Endian.little) == 16;
      if (!emptyHeader && !knownHeader) {
        throw const FormatException("Not a recognized pending recording from this app. Original is retained.");
      }
      h.setRange(0, 4, ascii.encode('RIFF'));
      h.setRange(8, 16, ascii.encode('WAVEfmt '));
      d.setUint32(16, 16, Endian.little);
      d.setUint16(20, 1, Endian.little);
      d.setUint16(22, 1, Endian.little);
      d.setUint32(24, 16000, Endian.little);
      d.setUint32(28, 32000, Endian.little);
      d.setUint16(32, 2, Endian.little);
      d.setUint16(34, 16, Endian.little);
      h.setRange(36, 40, ascii.encode('data'));
      d.setUint32(4, size - 8, Endian.little);
      d.setUint32(40, size - 44, Endian.little);
    } finally {
      await f.close();
    }
    final recovered = File('${file.path}.recovered.wav');
    final output = recovered.openWrite();
    try {
      output.add(h);
      await output.addStream(file.openRead(44, size));
      await output.flush();
    } finally {
      await output.close();
    }
    await inspect(recovered);
    return recovered;
  }
}
