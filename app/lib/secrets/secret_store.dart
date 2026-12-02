import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'dpapi.dart';

class SecretStore {
  SecretStore({this.windowsStorageDirOverride});

  static const _channel = MethodChannel('app.pureread/secrets');
  static const _testIsolation = bool.fromEnvironment(
    'PUREREAD_TEST_ISOLATE_SECRETS',
  );

  final Directory? windowsStorageDirOverride;
  final Map<String, String> _subclassMemorySlots = <String, String>{};

  Future<String?> read() async {
    if (!kReleaseMode && _testIsolation) return null;
    if (Platform.isAndroid) {
      final value = await _channel.invokeMethod<String>('read');
      if (value == null || value.isEmpty) return null;
      return value;
    }
    if (Platform.isWindows) {
      final file = await _windowsFile();
      if (!await file.exists()) return null;
      final text = utf8.decode(unprotectData(await file.readAsBytes()));
      return text.isEmpty ? null : text;
    }
    return null;
  }

  Future<void> write(String? value) async {
    if (!kReleaseMode && _testIsolation) {
      throw UnsupportedError('Secure storage is isolated for this test run');
    }
    final trimmed = value?.trim() ?? '';
    if (Platform.isAndroid) {
      await _channel.invokeMethod<void>('write', {'value': trimmed});
      return;
    }
    if (Platform.isWindows) {
      final file = await _windowsFile();
      if (trimmed.isEmpty) {
        if (await file.exists()) await file.delete();
        return;
      }
      await file.parent.create(recursive: true);
      final tmp = File('${file.path}.tmp');
      await tmp.writeAsBytes(protectData(utf8.encode(trimmed)), flush: true);
      if (await file.exists()) await file.delete();
      await tmp.rename(file.path);
      return;
    }
    throw UnsupportedError('Secure storage is unavailable on this platform');
  }

  /// 读取命名加密槽位（如各网盘 OAuth Token / Cookie）。
  /// 若为测试环境中的自定义子类且未覆写本方法，则自动隔离在内存映射中，绝不触碰宿主磁盘。
  Future<String?> readSlot(String slot) async {
    final cleanSlot = _sanitizeSlot(slot);
    if (cleanSlot.isEmpty) return null;
    if (runtimeType != SecretStore) {
      final v = _subclassMemorySlots[cleanSlot];
      return (v == null || v.isEmpty) ? null : v;
    }
    if (!kReleaseMode && _testIsolation) return null;
    if (Platform.isAndroid) {
      final value = await _channel.invokeMethod<String>('read', {
        'key': cleanSlot,
      });
      if (value == null || value.isEmpty) return null;
      return value;
    }
    if (Platform.isWindows) {
      final file = await _windowsSlotFile(cleanSlot);
      if (!await file.exists()) return null;
      final text = utf8.decode(unprotectData(await file.readAsBytes()));
      return text.isEmpty ? null : text;
    }
    return null;
  }

  /// 写入或清除命名加密槽位（Android KeyStore AES-GCM / Windows DPAPI）。
  Future<void> writeSlot(String slot, String? value) async {
    final cleanSlot = _sanitizeSlot(slot);
    if (cleanSlot.isEmpty) {
      throw ArgumentError.value(slot, 'slot', '无效的密钥槽位名称');
    }
    final trimmed = value?.trim() ?? '';
    if (runtimeType != SecretStore) {
      if (trimmed.isEmpty) {
        _subclassMemorySlots.remove(cleanSlot);
      } else {
        _subclassMemorySlots[cleanSlot] = trimmed;
      }
      return;
    }
    if (!kReleaseMode && _testIsolation) {
      throw UnsupportedError('Secure storage is isolated for this test run');
    }
    if (Platform.isAndroid) {
      await _channel.invokeMethod<void>('write', {
        'key': cleanSlot,
        'value': trimmed,
      });
      return;
    }
    if (Platform.isWindows) {
      final file = await _windowsSlotFile(cleanSlot);
      if (trimmed.isEmpty) {
        if (await file.exists()) await file.delete();
        return;
      }
      await file.parent.create(recursive: true);
      final tmp = File('${file.path}.tmp');
      await tmp.writeAsBytes(protectData(utf8.encode(trimmed)), flush: true);
      if (await file.exists()) await file.delete();
      await tmp.rename(file.path);
      return;
    }
    throw UnsupportedError('Secure storage is unavailable on this platform');
  }

  static String _sanitizeSlot(String slot) =>
      slot.trim().replaceAll(RegExp(r'[^a-zA-Z0-9_\-]'), '');

  Future<Directory> _windowsBaseDir() async =>
      windowsStorageDirOverride ?? await getApplicationSupportDirectory();

  Future<File> _windowsFile() async {
    final dir = await _windowsBaseDir();
    return File(p.join(dir.path, 'pureread_deepseek.key'));
  }

  Future<File> _windowsSlotFile(String cleanSlot) async {
    final dir = await _windowsBaseDir();
    return File(p.join(dir.path, 'pureread_secret_$cleanSlot.bin'));
  }
}
