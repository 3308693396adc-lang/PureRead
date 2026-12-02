import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'cloud_drive_models.dart';

typedef CredentialsUpdatedCallback =
    Future<void> Function(CloudDriveCredentials updated);

/// 统一网盘操作接口，屏蔽 Google Drive、阿里云盘、夸克网盘底层协议差异。
abstract class CloudDriveClient {
  CloudDriveProvider get provider;

  /// 该网盘根目录父 ID（Google/阿里为 `root`，夸克为 `0`）。
  String get rootParentId;

  /// 校验当前凭证有效性并返回账号与空间信息。
  Future<CloudDriveAccountInfo> verifyAccount();

  /// 列举指定目录 ID 下的全部直接子文件与子目录。
  Future<List<CloudDriveRemoteEntry>> listFolder(String folderId);

  /// 确保父目录下存在指定名称的子目录，若不存在则自动创建并返回目录条目。
  Future<CloudDriveRemoteEntry> ensureFolder(
    String parentId,
    String folderName,
  );

  /// 上传内存字节为云端文件（用于 manifest.json / meta.json / knowledge.md）。
  Future<CloudDriveRemoteEntry> uploadBytes({
    required String parentId,
    required String fileName,
    required List<int> bytes,
    required String mimeType,
    String? existingFileId,
    void Function(int sent, int total)? onProgress,
  });

  /// 流式上传本地大文件（用于原书 PDF），支持分片上传与进度回调。
  Future<CloudDriveRemoteEntry> uploadFile({
    required String parentId,
    required String fileName,
    required File file,
    required String mimeType,
    String? existingFileId,
    void Function(int sent, int total)? onProgress,
  });

  /// 下载小文件到内存字节（用于 manifest.json / meta.json）。
  Future<Uint8List> downloadBytes(String fileId);

  /// 流式下载云端大文件到本地路径（原子写入 .tmp 再替换）。
  Future<void> downloadToFile(
    String fileId,
    File destination, {
    void Function(int received, int total)? onProgress,
  });

  /// 删除（或安全移入回收站）指定云端文件/文件夹。
  Future<void> deleteEntry(String fileId);

  /// 释放底层网络资源。
  void close();
}

/// 取消令牌（支持用户手动取消耗时同步）。
class CloudSyncCancelToken {
  bool _cancelled = false;

  bool get isCancelled => _cancelled;

  void cancel() {
    _cancelled = true;
  }

  void throwIfCancelled() {
    if (_cancelled) {
      throw const CloudSyncException('已取消网盘同步');
    }
  }
}

/// 通用安全脱敏与 HTTP 工具集。
abstract final class CloudHttpUtils {
  static String sanitizeError(
    Object error, {
    Iterable<String> secrets = const [],
  }) {
    var text = '$error'.trim();
    for (final prefix in const [
      'Exception: ',
      'Bad state: ',
      'StateError: ',
      'FormatException: ',
    ]) {
      if (text.startsWith(prefix)) {
        text = text.substring(prefix.length).trim();
      }
    }
    for (final secret in secrets) {
      final clean = secret.trim();
      if (clean.length >= 6 && text.contains(clean)) {
        text = text.replaceAll(clean, '***');
      }
    }
    // 兜底脱敏常见 Bearer / Cookie 敏感片段
    text = text.replaceAll(
      RegExp(r'Bearer\s+[A-Za-z0-9._\-+/=]+', caseSensitive: false),
      'Bearer ***',
    );
    text = text.replaceAll(
      RegExp(r'__puus=[^;\s]+', caseSensitive: false),
      '__puus=***',
    );
    if (error is SocketException) {
      return '无法连接网盘服务器，请检查网络连接或代理设置。';
    }
    if (error is HandshakeException) {
      return '网盘安全连接握手失败，请检查系统时间或网络环境。';
    }
    if (error is TimeoutException) {
      return '网盘请求超时，请检查网络后重试。';
    }
    return text.isEmpty ? '网盘操作失败，请稍后重试。' : text;
  }

  /// 生成 RFC 1123 格式 GMT 时间戳，供阿里云 OSS 签名头 `x-oss-date` 使用。
  static String formatHttpGmtDate(DateTime utc) {
    const weekdays = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
    const months = [
      'Jan',
      'Feb',
      'Mar',
      'Apr',
      'May',
      'Jun',
      'Jul',
      'Aug',
      'Sep',
      'Oct',
      'Nov',
      'Dec',
    ];
    final t = utc.toUtc();
    String two(int n) => n.toString().padLeft(2, '0');
    return '${weekdays[t.weekday - 1]}, ${two(t.day)} ${months[t.month - 1]} '
        '${t.year} ${two(t.hour)}:${two(t.minute)}:${two(t.second)} GMT';
  }

  static Future<Uint8List> readResponseBytes(Stream<List<int>> stream) async {
    final builder = BytesBuilder(copy: false);
    await for (final chunk in stream) {
      builder.add(chunk);
    }
    return builder.takeBytes();
  }

  static Future<String> readResponseText(Stream<List<int>> stream) async {
    final bytes = await readResponseBytes(stream);
    return utf8.decode(bytes, allowMalformed: true);
  }

  static Future<void> streamResponseToFile(
    HttpClientResponse resp,
    File destination, {
    int? expectedTotal,
    void Function(int received, int total)? onProgress,
  }) async {
    await destination.parent.create(recursive: true);
    final tmp = File('${destination.path}.cloud_tmp');
    final total = resp.contentLength > 0
        ? resp.contentLength
        : (expectedTotal ?? 0);
    var received = 0;
    final sink = tmp.openWrite();
    try {
      await for (final chunk in resp) {
        sink.add(chunk);
        received += chunk.length;
        onProgress?.call(received, total);
      }
      await sink.flush();
    } catch (_) {
      await sink.close();
      if (await tmp.exists()) {
        try {
          await tmp.delete();
        } catch (_) {}
      }
      rethrow;
    }
    await sink.close();
    if (await destination.exists()) {
      await destination.delete();
    }
    await tmp.rename(destination.path);
  }

  static String mimeTypeForName(String fileName) {
    final lower = fileName.toLowerCase();
    if (lower.endsWith('.pdf')) return 'application/pdf';
    if (lower.endsWith('.json')) return 'application/json';
    if (lower.endsWith('.md')) return 'text/markdown';
    if (lower.endsWith('.txt')) return 'text/plain';
    return 'application/octet-stream';
  }
}
