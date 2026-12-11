import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

/// 文件落盘结果。
class StoredFile {
  const StoredFile({
    required this.relPath,
    required this.sha256,
    required this.byteSize,
    required this.existed,
  });

  /// 相对路径，形如 `pdf/ab/abcd….pdf`。
  /// 只存相对路径：应用容器目录在系统升级或迁移后可能变化，绝对路径会整体失效。
  final String relPath;
  final String sha256;
  final int byteSize;

  /// 同一内容此前已落盘（哈希命中），本次未复制。
  final bool existed;
}

/// PDF 文件仓库。
///
/// 设计要点（见 DESIGN.md §4）：
/// - 文件名即内容哈希，天然去重且可校验完整性；
/// - 两级目录分桶，避免单目录文件过多；
/// - 先落文件、后写数据库行：反序会留下"有行无文件"的悬空引用。
class FileStore {
  FileStore(this.root, {this.subdir = 'pdf'});

  final Directory root;
  final String subdir;

  static Future<FileStore> open() async {
    final base = await getApplicationSupportDirectory();
    final dir = Directory(p.join(base.path, 'library'));
    await dir.create(recursive: true);
    return FileStore(dir);
  }

  String absolutePath(String relPath) => p.join(root.path, relPath);

  /// 删掉整个 PDF 目录再重建。清库时一并清文件：留着旧 PDF 只会变成
  /// 无主孤儿，占着空间又永远查不到。
  Future<void> wipe() async {
    final dir = Directory(absolutePath(subdir));
    if (await dir.exists()) await dir.delete(recursive: true);
    await root.create(recursive: true);
  }

  String _relPathFor(String hash) =>
      '$subdir/${hash.substring(0, 2)}/$hash.pdf';

  Future<bool> exists(String relPath) => File(absolutePath(relPath)).exists();

  /// 摄入一个外部文件：流式哈希 → 必要时复制（临时文件 + rename）→ 返回相对路径。
  Future<StoredFile> ingest(File source) async {
    final size = await source.length();
    final hash = await _sha256OfFile(source);
    final relPath = _relPathFor(hash);
    final target = File(absolutePath(relPath));

    if (await target.exists()) {
      return StoredFile(
        relPath: relPath,
        sha256: hash,
        byteSize: size,
        existed: true,
      );
    }

    await target.parent.create(recursive: true);
    final temp = File('${target.path}.$pid.tmp');
    try {
      final sink = temp.openWrite();
      await source.openRead().pipe(sink);
      await temp.rename(target.path);
    } catch (_) {
      if (await temp.exists()) {
        await temp.delete();
      }
      rethrow;
    }

    return StoredFile(
      relPath: relPath,
      sha256: hash,
      byteSize: size,
      existed: false,
    );
  }

  /// 直接从字节写入（测试与分享入口使用）。
  Future<StoredFile> ingestBytes(List<int> bytes) async {
    final hash = sha256.convert(bytes).toString();
    final relPath = _relPathFor(hash);
    final target = File(absolutePath(relPath));
    if (await target.exists()) {
      return StoredFile(
        relPath: relPath,
        sha256: hash,
        byteSize: bytes.length,
        existed: true,
      );
    }
    await target.parent.create(recursive: true);
    await target.writeAsBytes(bytes, flush: true);
    return StoredFile(
      relPath: relPath,
      sha256: hash,
      byteSize: bytes.length,
      existed: false,
    );
  }

  Future<void> delete(String relPath) async {
    final f = File(absolutePath(relPath));
    if (await f.exists()) {
      await f.delete();
    }
  }

  /// 扫描磁盘上存在、但数据库中没有登记的文件（孤儿）。
  /// 只读，不删除；清理需用户确认。
  Future<List<String>> findOrphans(Set<String> knownRelPaths) async {
    final dir = Directory(p.join(root.path, subdir));
    if (!await dir.exists()) return const [];
    final orphans = <String>[];
    await for (final entity in dir.list(recursive: true, followLinks: false)) {
      if (entity is! File) continue;
      if (!entity.path.endsWith('.pdf')) continue;
      final rel = p.relative(entity.path, from: root.path).replaceAll('\\', '/');
      if (!knownRelPaths.contains(rel)) orphans.add(rel);
    }
    orphans.sort();
    return orphans;
  }

  Future<int> onDiskBytes() async {
    final dir = Directory(p.join(root.path, subdir));
    if (!await dir.exists()) return 0;
    var total = 0;
    await for (final entity in dir.list(recursive: true, followLinks: false)) {
      if (entity is File) total += await entity.length();
    }
    return total;
  }

  static Future<String> _sha256OfFile(File file) async {
    final output = _DigestCapture();
    final input = sha256.startChunkedConversion(output);
    await for (final chunk in file.openRead()) {
      input.add(chunk);
    }
    input.close();
    return output.value.toString();
  }
}

class _DigestCapture implements Sink<Digest> {
  late Digest value;

  @override
  void add(Digest data) => value = data;

  @override
  void close() {}
}

/// 调试用：把字节转十六进制片段。
String shortHash(String hash) => hash.length > 8 ? hash.substring(0, 8) : hash;

String utf8Preview(List<int> bytes) => utf8.decode(bytes, allowMalformed: true);
