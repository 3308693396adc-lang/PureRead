import 'dart:async';
import 'dart:io';
import 'dart:ffi';
import 'dart:isolate';
import 'dart:math' as math;

import 'package:path/path.dart' as p;

import 'package:sherpa_onnx/sherpa_onnx.dart' as sherpa;

import 'wav_audio.dart';

class TranscriptionResult {
  const TranscriptionResult(this.text, this.cancelled);
  final String text;
  final bool cancelled;
}

class OfflineTranscriber {
  SendPort? _control;
  bool _cancelled = false;
  void cancel() {
    _cancelled = true;
    _control?.send('cancel');
  }

  Future<TranscriptionResult> transcribe({
    required String audioPath,
    required String modelDirectory,
    required void Function(double, String) onProgress,
    String? libraryPath,
  }) async {
    final results = ReceivePort();
    final errors = ReceivePort();
    final done = Completer<TranscriptionResult>();
    final sub = results.listen((message) {
      if (message is SendPort) {
        _control = message;
        if (_cancelled) _control!.send('cancel');
      } else if (message is List && message[0] == 'progress') {
        onProgress(message[1] as double, message[2] as String);
      } else if (message is List && message[0] == 'done') {
        if (!done.isCompleted) {
          done.complete(TranscriptionResult(message[1], message[2]));
        }
      } else if (message is List && message[0] == 'error') {
        if (!done.isCompleted) done.completeError(StateError(message[1]));
      }
    });
    final errorSub = errors.listen((_) {
      if (!done.isCompleted) {
        done.completeError(StateError("Offline transcription did not finish. Retain the recording and retry."));
      }
    });
    try {
      await Isolate.spawn(
        _recognize,
        (results.sendPort, audioPath, modelDirectory, libraryPath),
        onError: errors.sendPort,
        errorsAreFatal: true,
      );
      return await done.future;
    } finally {
      _control = null;
      await sub.cancel();
      await errorSub.cancel();
      results.close();
      errors.close();
    }
  }
}

Future<void> _recognize((SendPort, String, String, String?) args) async {
  final (send, audioPath, folder, libraryPath) = args;
  final control = ReceivePort();
  var cancelled = false;
  control.listen((_) => cancelled = true);
  send.send(control.sendPort);
  sherpa.OfflineRecognizer? recognizer;
  RandomAccessFile? source;
  try {
    final info = await WavAudio.inspect(File(audioPath));
    await Future<void>.delayed(Duration.zero);
    if (cancelled) {
      send.send(['done', '', true]);
      return;
    }
    if (Platform.isWindows) {
      final native = libraryPath ?? p.dirname(Platform.resolvedExecutable);
      // Windows also ships an older DLL with this name in System32. Load the
      // matching, packaged runtime explicitly before resolving dependencies.
      DynamicLibrary.open(p.join(native, 'onnxruntime.dll'));
      sherpa.initBindings(native);
    } else {
      sherpa.initBindings(libraryPath);
    }
    recognizer = sherpa.OfflineRecognizer(
      sherpa.OfflineRecognizerConfig(
        model: sherpa.OfflineModelConfig(
          senseVoice: sherpa.OfflineSenseVoiceModelConfig(
            model: '$folder/model.int8.onnx',
            language: 'auto',
            useInverseTextNormalization: true,
          ),
          tokens: '$folder/tokens.txt',
          numThreads: 2,
          debug: false,
          modelType: 'sense_voice',
        ),
      ),
    );
    source = await File(audioPath).open();
    await source.setPosition(info.offset);
    final parts = <String>[];
    var read = 0;
    final stride = info.channels * info.bits ~/ 8;
    while (read < info.length && !cancelled) {
      final length = math.min(info.rate * stride * 25, info.length - read);
      final bytes = await source.read(length);
      if (bytes.length != length) throw const FormatException("Audio read is incomplete");
      final samples = info.samples(bytes);
      // Silence should never be turned into invented text.
      var energy = 0.0;
      for (final v in samples) {
        energy += v * v;
      }
      if (energy / samples.length > 0.000005) {
        final stream = recognizer.createStream();
        try {
          stream.acceptWaveform(samples: samples, sampleRate: info.rate);
          recognizer.decode(stream);
          final text = recognizer
              .getResult(stream)
              .text
              .replaceAll(RegExp(r'<\|[^|]+\|>'), '')
              .trim();
          if (text.isNotEmpty) parts.add(text);
        } finally {
          stream.free();
        }
      }
      read += length;
      send.send(['progress', read / info.length, parts.join('\n')]);
      await Future<void>.delayed(Duration.zero);
    }
    send.send(['done', parts.join('\n'), cancelled]);
  } catch (error) {
    send.send([
      'error',
      libraryPath == null ? "Unable to complete local transcription. Check the offline model and WAV audio. Original recording is retained." : '$error',
    ]);
  } finally {
    await source?.close();
    recognizer?.free();
    control.close();
  }
}
