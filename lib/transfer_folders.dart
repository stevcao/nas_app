import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:file_selector/file_selector.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';
import 'nas_api.dart';

typedef Json = Map<String, dynamic>;
const _channel = MethodChannel('nas/transfer-folders');

List<String> checkedParts(Iterable<String> names) {
  final parts = names.toList();
  for (final name in parts) {
    if (name.isEmpty ||
        name == '.' ||
        name == '..' ||
        name.contains(RegExp(r'[/\\\x00-\x1f]')) ||
        (Platform.isWindows &&
            (name.contains(RegExp(r'[<>:"|?*]|[. ]$')) ||
                RegExp(
                  r'^(con|prn|aux|nul|com[1-9]|lpt[1-9])(\.|$)',
                  caseSensitive: false,
                ).hasMatch(name)))) {
      throw NasException('本地文件系统无法保存名称：$name');
    }
  }
  if (parts.isEmpty) throw const NasException('文件路径为空。');
  return parts;
}

class TransferFolders {
  Future<Json?> choose() async {
    if (Platform.isWindows) {
      final path = await getDirectoryPath();
      return path == null ? null : {'token': path, 'label': path};
    }
    return await _channel.invokeMapMethod<String, dynamic>('pick');
  }

  Future<T> withPath<T>(
    Json folder,
    Future<T> Function(String path) body,
  ) async {
    if (Platform.isWindows) return body(folder['token']);
    final path = await _channel.invokeMethod<String>('access', folder);
    if (path == null) throw const NasException('目录授权已失效，请重新选择。');
    try {
      return await body(path);
    } finally {
      await _channel.invokeMethod<void>('release', {'path': path});
    }
  }

  Future<List<Json>> files(Json folder, {String? excludeTree}) async {
    if (Platform.isAndroid) {
      final list = await _channel.invokeListMethod('list', folder);
      return (list ?? []).map((v) => Json.from(v as Map)).toList();
    }
    return withPath(folder, (root) async {
      final result = <Json>[];
      final pending = [Directory(root)];
      final excluded = excludeTree == null
          ? null
          : await Directory(excludeTree).resolveSymbolicLinks();
      while (pending.isNotEmpty) {
        final dir = pending.removeLast();
        if (excluded != null) {
          final actual = await dir.resolveSymbolicLinks();
          if (p.equals(excluded, actual) || p.isWithin(excluded, actual)) {
            continue;
          }
        }
        await for (final entry in dir.list(followLinks: false)) {
          if (entry is Directory) {
            pending.add(entry);
            continue;
          }
          if (entry is! File) continue;
          final stat = await entry.stat();
          result.add({
            'parts': p.split(p.relative(entry.path, from: root)),
            'size': stat.size,
            'mtime': stat.modified.microsecondsSinceEpoch,
          });
        }
      }
      return result;
    });
  }

  Future<File> _safeFile(
    String root,
    List<String> parts, {
    bool createParents = false,
  }) async {
    var dir = Directory(await Directory(root).resolveSymbolicLinks());
    for (final part in parts.take(parts.length - 1)) {
      dir = Directory(p.join(dir.path, part));
      final type = await FileSystemEntity.type(dir.path, followLinks: false);
      if (type == FileSystemEntityType.notFound && createParents) {
        await dir.create();
      } else if (type != FileSystemEntityType.directory) {
        throw const NasException('目录不存在或包含符号链接。');
      }
    }
    final file = File(p.join(dir.path, parts.last));
    if (await FileSystemEntity.isLink(file.path)) {
      throw const NasException('无法写入或读取符号链接。');
    }
    return file;
  }

  Future<void> snapshot(Json folder, Json entry, File output) async {
    final parts = checkedParts(List<String>.from(entry['parts']));
    if (Platform.isAndroid) {
      await _channel.invokeMethod<void>('snapshot', {
        ...folder,
        'doc': entry['doc'],
        'mtime': entry['mtime'],
        'size': entry['size'],
        'file': output.path,
      });
      return;
    }
    await withPath(folder, (root) async {
      final source = await _safeFile(root, parts);
      final before = await source.stat();
      await source.copy(output.path);
      final after = await source.stat();
      if (before.size != after.size ||
          before.modified != after.modified ||
          after.modified.microsecondsSinceEpoch != entry['mtime']) {
        throw const NasException('复制期间文件已修改，下次扫描时重试。');
      }
    });
  }

  Future<void> publish(Json folder, List<String> names, File source) async {
    final parts = checkedParts(names);
    if (Platform.isAndroid) {
      await _channel.invokeMethod<void>('publish', {
        ...folder,
        'parts': parts,
        'file': source.path,
      });
      return;
    }
    await withPath(folder, (root) async {
      final target = await _safeFile(root, parts, createParents: true);
      if (await target.exists()) {
        if (await target.length() == await source.length() &&
            await sha256.bind(target.openRead()).first ==
                await sha256.bind(source.openRead()).first) {
          return;
        }
        throw const NasException('下载目录已有内容不同的同名文件，请移走该文件后重试。');
      }
      // Exclusive creation preserves unrelated local files, including case aliases.
      final temp = File(
        p.join(target.parent.path, '.nas-${const Uuid().v4()}.tmp'),
      );
      try {
        await source.copy(temp.path);
        await target.create(exclusive: true);
        try {
          await temp.rename(target.path);
        } catch (_) {
          if (await target.exists() && await target.length() == 0) {
            await target.delete();
          }
          rethrow;
        }
      } finally {
        if (await temp.exists()) await temp.delete();
      }
    });
  }
}
