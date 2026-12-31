import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'package:crypto/crypto.dart';
import 'package:file_selector/file_selector.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:uuid/uuid.dart';
import 'nas_api.dart';
import 'transfer_folders.dart';
import 'backup_network.dart';

const blockSize = 4 * 1024 * 1024;

class _Stopped implements Exception {}

class Transfers extends ChangeNotifier {
  Transfers(this.api, {TransferFolders? folders, this.storage, this.refresh})
    : folders = folders ?? TransferFolders();
  final NasApi api;
  final TransferFolders folders;
  final Directory? storage;
  final VoidCallback? refresh;
  late final String _key;
  late final Directory _cache;
  final tasks = <Json>[];
  final rules = <Json>[];
  final history = <String, dynamic>{};
  Json? destination;
  String? notice;
  bool ready = false, closed = false, _scanning = false;
  bool _rescan = false;
  int downloadLimit = 2;
  Set<LinkType> _links = {};
  final _active = <String, Json>{};
  bool isActive(Json t) => _active.containsKey(t['id']);
  bool get busy => _active.isNotEmpty;
  BackupNetwork get defaultNetwork => Platform.isAndroid || Platform.isIOS
      ? BackupNetwork.wifi
      : BackupNetwork.lan;
  bool allows(Json rule) => _reachable && policyOf(rule).allows(_links);
  bool waitingForNetwork(Json t) {
    final rule = rules.where((r) => r['id'] == t['rule']).firstOrNull;
    return rule != null && rule['enabled'] == true && !allows(rule);
  }

  bool _eligible(Json t) {
    if (t['rule'] == null) return true;
    final rule = rules.where((r) => r['id'] == t['rule']).firstOrNull;
    return rule != null && rule['enabled'] == true && allows(rule);
  }

  void networkChanged(Set<LinkType> links) {
    if (closed || setEquals(links, _links)) return;
    _links = Set.of(links);
    _notify();
    wake();
  }

  Future<void> setDownloadLimit(int value) async {
    RangeError.checkValueInInterval(value, 1, 4);
    downloadLimit = value;
    await _save();
    unawaited(_work());
  }

  bool _foreground = true;
  bool _reachable = true;
  void setReachable(bool value) {
    if (closed || _reachable == value) return;
    _reachable = value;
    if (value) wake();
    _notify();
  }

  Timer? _timer;
  Future<void> _writes = Future.value();
  Completer<void>? _workerIdle;
  static const _uuid = Uuid();
  static final Map<String, Future<void>> _lastWrites = {};

  Future<void> initialize() async {
    try {
      _key =
          'nas.transfers.v1.${sha256.convert(utf8.encode(jsonEncode([api.server.toString(), api.account!.id])))}';
      await _lastWrites[_key];
      final base = storage ?? await getApplicationSupportDirectory();
      _cache = await Directory(
        p.join(base.path, 'transfers', _key),
      ).create(recursive: true);
      final journal = File(p.join(_cache.path, 'queue.json'));
      final data = await journal.exists() ? await journal.readAsString() : null;
      if (closed) return;
      if (data != null) {
        final state = jsonDecode(data);
        tasks.addAll(List<Json>.from(state['tasks']));
        rules.addAll(List<Json>.from(state['rules']));
        history.addAll(state['history']);
        destination = state['destination'];
        downloadLimit = (state['downloadLimit'] as int? ?? 2).clamp(1, 4);
        for (final rule in rules) {
          rule.putIfAbsent('network', () => BackupNetwork.any.name);
        }
      }
      if (closed) return;
      ready = true;
      _timer = Timer.periodic(const Duration(seconds: 30), (_) => wake());
      wake();
    } catch (e) {
      notice = '无法打开传输队列：${_message(e)}';
    }
    _notify();
  }

  String _message(Object e) => e is PlatformException
      ? (e.message ?? '目录授权已失效')
      : e is FileSystemException
      ? '本地文件操作失败：${e.message} ${e.path ?? ''}'
      : showError(e);
  void _notify() {
    if (!closed) notifyListeners();
  }

  Future<void> _save() {
    if (closed) return Future.value();
    final value = jsonEncode({
      'tasks': tasks,
      'rules': rules,
      'history': history,
      'destination': destination,
      'downloadLimit': downloadLimit,
    });
    final write = _writes.then((_) async {
      final staging = File(p.join(_cache.path, 'queue.tmp'));
      await staging.writeAsString(value, flush: true);
      await staging.rename(p.join(_cache.path, 'queue.json'));
    });
    _writes = write.catchError((Object e) {
      notice = '无法保存传输状态：$e';
      _notify();
    });
    _lastWrites[_key] = _writes;
    _notify();
    return write;
  }

  void foreground(bool value) {
    _foreground = value;
    if (value) wake();
  }

  void wake() {
    if (!ready || closed || !_foreground) return;
    unawaited(_work());
    unawaited(scan());
  }

  File _data(Json t) => File(p.join(_cache.path, t['id'] as String));
  bool _sameRoot(Json a, Json b) {
    final first = p.normalize(a['label']);
    final second = p.normalize(b['label']);
    return p.equals(first, second) ||
        p.isWithin(first, second) ||
        p.isWithin(second, first);
  }

  Future<bool> chooseDestination() async {
    final selected = await folders.choose();
    if (selected == null || closed) return false;
    if (rules.any((r) => _sameRoot(r['source'], selected))) {
      throw const NasException('下载目录与自动上传源目录重叠。');
    }
    destination = selected;
    for (final t in tasks.where(
      (t) =>
          t['kind'] == 'download' &&
          t['destination']['label'] == selected['label'],
    )) {
      t['destination'] = selected;
    }
    await _save();
    return true;
  }

  Future<void> saveRule({
    Json? previous,
    required Json source,
    required String parent,
    required String remote,
    required BackupNetwork network,
  }) async {
    if (closed || !ready) return;
    if (destination != null && _sameRoot(source, destination!)) {
      throw const NasException('备份目录与下载目录重叠。');
    }
    if (!await api.writable(parent)) {
      throw const NasException('该 NAS 目录没有写入权限。');
    }
    if (closed) return;
    if (previous != null && !rules.contains(previous)) {
      throw const NasException('备份项已移除。');
    }
    if (rules.any(
      (r) =>
          r != previous &&
          r['parent'] == parent &&
          r['source']['label'] == source['label'],
    )) {
      throw const NasException('已存在相同的备份源和目标。');
    }
    final changed =
        previous != null &&
        (previous['source']['label'] != source['label'] ||
            previous['parent'] != parent);
    final enabled = previous?['enabled'] ?? true;
    if (changed) _retire(previous);
    final rule = previous != null && !changed
        ? previous
        : <String, dynamic>{'id': _uuid.v4(), 'enabled': enabled};
    rule.addAll({
      'source': source,
      'parent': parent,
      'remote': remote,
      'network': network.name,
    });
    for (final t in tasks.where((t) => t['rule'] == rule['id'])) {
      t['source'] = source;
    }
    if (!rules.contains(rule)) rules.add(rule);
    await _save();
    if (changed) await _cleanRetired(previous);
    wake();
  }

  void _retire(Json rule) {
    rule['enabled'] = false;
    rules.remove(rule);
    for (final task in tasks.where(
      (t) => t['rule'] == rule['id'] && t['state'] != 'done',
    )) {
      task['state'] = 'skipped';
    }
    history.removeWhere((k, v) => (jsonDecode(k) as List).first == rule['id']);
  }

  Future<void> removeRule(Json rule) async {
    _retire(rule);
    await _save();
    await _cleanRetired(rule);
  }

  Future<void> _cleanRetired(Json rule) async {
    for (final task
        in tasks
            .where(
              (t) =>
                  t['rule'] == rule['id'] &&
                  !isActive(t) &&
                  t['state'] == 'skipped',
            )
            .toList()) {
      await _discardRetired(task);
    }
  }

  Future<void> _discardRetired(Json t) async {
    if (!closed && t['session'] != null) {
      try {
        await api.abandonUpload(t['session']);
      } on Exception {
        // Offline reservations also expire on the NAS.
      }
    }
    try {
      final file = _data(t);
      if (await file.exists()) await file.delete();
    } on FileSystemException {
      notice = '暂存文件清理失败。';
    }
  }

  Future<void> toggleRule(Json rule) async {
    rule['enabled'] = rule['enabled'] != true;
    for (final t in tasks.where((t) => t['rule'] == rule['id'])) {
      if (rule['enabled'] == false && t['state'] == 'queued') {
        t['state'] = 'paused';
        t['rulePaused'] = true;
      } else if (rule['enabled'] == true &&
          t.remove('rulePaused') == true &&
          t['state'] == 'paused') {
        t['state'] = 'queued';
      }
    }
    await _save();
    if (rule['enabled'] == true) wake();
  }

  Json _new(String kind, String parent, List<String> parts) => {
    'id': _uuid.v4(),
    'kind': kind,
    'parent': parent,
    'parts': parts,
    'state': 'queued',
    'offset': 0,
    'size': 0,
    'key': _uuid.v4(),
  };
  Future<void> addFiles(String parent, {List<XFile>? selected}) async {
    final files = selected ?? await openFiles();
    for (final file in files) {
      if (closed) return;
      final task = _new('upload', parent, checkedParts([file.name]));
      final snapshot = _data(task);
      try {
        await file.openRead().cast<List<int>>().pipe(snapshot.openWrite());
        task['size'] = await snapshot.length();
        if (closed) {
          await snapshot.delete();
          return;
        }
        tasks.add(task);
        await _save();
      } catch (_) {
        if (!tasks.contains(task) && await snapshot.exists()) {
          await snapshot.delete();
        }
        rethrow;
      }
      unawaited(_work());
    }
  }

  Future<void> enqueueDownload(NasEntry entry, List<String> parts) async {
    checkedParts(parts);
    if (destination == null && !await chooseDestination()) return;
    if (closed) return;
    if (tasks.any(
      (t) =>
          t['kind'] == 'download' &&
          t['parent'] == entry.id &&
          t['version'] == entry.version &&
          t['destination']['label'] == destination!['label'] &&
          t['state'] != 'done' &&
          t['state'] != 'skipped',
    )) {
      return;
    }
    final task = _new('download', entry.id, parts)
      ..['destination'] = destination
      ..['version'] = entry.version
      ..['size'] = entry.bytes ?? 0;
    tasks.add(task);
    await _save();
    unawaited(_work());
  }

  Future<void> scan() async {
    if (closed || !ready || !_foreground) return;
    if (_scanning) {
      _rescan = true;
      return;
    }
    _scanning = true;
    try {
      for (final rule in List.of(rules)) {
        if (rule['enabled'] != true || !allows(rule)) continue;
        try {
          final files = await folders.files(
            rule['source'],
            excludeTree: _cache.parent.path,
          );
          if (closed) return;
          rule.remove('error');
          for (final file in files) {
            if (closed ||
                rule['enabled'] != true ||
                !allows(rule) ||
                !_foreground) {
              break;
            }
            final parts = checkedParts(List<String>.from(file['parts']));
            final key = jsonEncode([rule['id'], parts]);
            final previous = history[key];
            if ((file['mtime'] as int) > 0 &&
                previous?['mtime'] == file['mtime'] &&
                previous?['size'] == file['size']) {
              continue;
            }
            final pending = tasks
                .where(
                  (t) =>
                      t['sourceKey'] == key &&
                      !['done', 'skipped'].contains(t['state']),
                )
                .firstOrNull;
            if (pending != null) {
              if (pending['state'] == 'error' &&
                  pending['digest'] == null &&
                  (pending['entry']['mtime'] != file['mtime'] ||
                      pending['entry']['size'] != file['size'])) {
                pending['entry'] = file;
                pending['state'] = 'queued';
                pending.remove('error');
              }
              continue;
            }
            final task = _new('upload', rule['parent'], parts)
              ..['size'] = max(0, file['size'] as int)
              ..['sourceKey'] = key
              ..['rule'] = rule['id']
              ..['entry'] = file
              ..['source'] = rule['source'];
            tasks.add(task);
          }
        } catch (e) {
          rule['error'] = _message(e);
        }
      }
      if (rules.isNotEmpty) await _save();
    } catch (e) {
      notice = _message(e);
    } finally {
      _scanning = false;
      unawaited(_work());
      if (_rescan) {
        _rescan = false;
        unawaited(scan());
      }
    }
  }

  void _check(Json t) {
    if (closed || !_foreground || t['state'] != 'queued' || !_eligible(t)) {
      throw _Stopped();
    }
  }

  Future<void> _work() async {
    if (closed || !ready || !_foreground) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    for (final t in List.of(tasks)) {
      if (closed || !_foreground) break;
      if (isActive(t) ||
          t['state'] != 'queued' ||
          !_eligible(t) ||
          (t['after'] ?? 0) > now) {
        continue;
      }
      final sameKind = _active.values.where((a) => a['kind'] == t['kind']);
      if (sameKind.length >= (t['kind'] == 'download' ? downloadLimit : 1)) {
        continue;
      }
      // Serialize writes to the same visible destination, including case aliases.
      if (t['kind'] == 'download' &&
          sameKind.any(
            (a) =>
                a['destination']['label'] == t['destination']['label'] &&
                (a['parts'] as List).join('/').toLowerCase() ==
                    (t['parts'] as List).join('/').toLowerCase(),
          )) {
        continue;
      }
      if (_active.isEmpty) _workerIdle = Completer<void>();
      _active[t['id']] = t;
      unawaited(_run(t));
    }
  }

  Future<void> _run(Json t) async {
    _notify();
    try {
      if (t['kind'] == 'upload') {
        await _upload(t);
      } else {
        await _download(t);
      }
      if (closed || t['state'] == 'skipped') return;
      t['state'] = 'done';
      t.remove('error');
      await _save();
      final file = _data(t);
      try {
        if (await file.exists()) await file.delete();
      } on FileSystemException {
        notice = '传输已完成，清理本地暂存文件失败。';
      }
      if (!closed) refresh?.call();
    } on _Stopped {
      /* Queue state already records the requested pause. */
    } catch (e) {
      if (closed) return;
      if (t['state'] == 'queued') {
        final status = e is NasException ? e.status : null;
        final transient =
            e is SocketException ||
            e is TimeoutException ||
            e is HttpException ||
            status == 429 ||
            (status != null && status >= 500);
        t['error'] = _message(e);
        final conflict =
            t['kind'] == 'upload' && (status == 409 || status == 412);
        t['state'] = transient ? 'queued' : (conflict ? 'conflict' : 'error');
        if (transient) {
          t['after'] = DateTime.now().millisecondsSinceEpoch + 30000;
        }
        await _save();
      }
    } finally {
      if (t['state'] == 'skipped') await _discardRetired(t);
      _active.remove(t['id']);
      if (_active.isEmpty) _workerIdle?.complete();
      _notify();
      unawaited(_work());
    }
  }

  Future<void> toggle(Json t) async {
    t.remove('rulePaused');
    if (t['state'] == 'queued') {
      t['state'] = 'paused';
    } else {
      t['state'] = 'queued';
      t.remove('after');
      t.remove('error');
    }
    await _save();
    unawaited(_work());
  }

  Future<void> _upload(Json t) async {
    final parts = List<String>.from(t['parts']);
    final file = _data(t);
    final previous = history[t['sourceKey']];
    if (t['digest'] == null) {
      if (t['source'] != null) {
        await folders.snapshot(t['source'], t['entry'], file);
        if (t['entry']['size'] >= 0 &&
            await file.length() != t['entry']['size']) {
          throw const NasException('源文件长度已改变，请跳过后重新扫描。');
        }
      }
      t['size'] = await file.length();
      t['digest'] = (await sha256.bind(file.openRead()).first).toString();
      if (previous != null && previous['digest'] == t['digest']) {
        history[t['sourceKey']] = {
          ...previous,
          'mtime': t['entry']['mtime'],
          'size': t['entry']['size'],
        };
        t['offset'] = t['size'];
        return;
      }
      await _save();
    }
    _check(t);
    if (t['resolved'] == null) {
      var parent = t['parent'] as String;
      for (final part in parts.take(parts.length - 1)) {
        _check(t);
        parent = await api.ensureDirectory(parent, part);
      }
      t['resolved'] = parent;
      if (previous != null && previous['node'] != null) {
        final current = await api.childNamed(parent, parts.last);
        if (current != null) {
          if (current.id != previous['node']) {
            throw const NasException('NAS 上的同名文件已更换。', 409);
          }
          t['target'] = current.id;
          t['etag'] = previous['etag'];
        }
      }
      await _save();
    }
    _check(t);
    Map<String, dynamic>? progress;
    if (t['session'] != null) {
      try {
        progress = await api.uploadStatus(t['session']);
      } on NasException catch (e) {
        if (e.status != 410 && e.status != 404) rethrow;
        t.remove('session');
        t['key'] = _uuid.v4();
        await _save();
      }
    }
    _check(t);
    progress ??= await api.beginUpload(
      t['target'] ?? t['resolved'],
      t['target'] == null ? parts.last : null,
      t['size'],
      t['digest'],
      t['key'],
      t['etag'],
    );
    t['session'] = progress['id'];
    t['offset'] = progress['offset'];
    await _save();
    final input = await file.open();
    try {
      while (t['offset'] < t['size']) {
        _check(t);
        final offset = t['offset'] as int;
        await input.setPosition(offset);
        final data = await input.read(
          min(blockSize, (t['size'] as int) - offset),
        );
        if (data.isEmpty) throw const NasException('上传快照不完整，请重新选择文件。');
        try {
          final next = await api.appendChunk(t['session'], offset, data);
          if (next != offset + data.length) {
            throw const NasException('服务端返回了错误的分块偏移。');
          }
          t['offset'] = next;
        } on NasException catch (e) {
          if (e.code != 'upload_offset_conflict') rethrow;
          t['offset'] = (await api.uploadStatus(t['session']))['offset'];
        }
        _notify();
      }
    } finally {
      await input.close();
    }
    _check(t);
    final (node, etag) = await api.finishUpload(t['session']);
    if (t['sourceKey'] != null) {
      history[t['sourceKey']] = {
        'mtime': t['entry']['mtime'],
        'size': t['entry']['size'],
        'digest': t['digest'],
        'node': node.id,
        'etag': etag,
      };
    }
  }

  Future<(NasEntry, String)> conflictTarget(Json t) async {
    final parent = t['resolved'];
    if (parent == null) throw const NasException('父目录有同名文件，请先在 NAS 处理。');
    final node = await api.childNamed(parent, (t['parts'] as List).last);
    if (node == null || node.directory) throw const NasException('目标不是可替换文件。');
    return api.node(node.id);
  }

  Future<void> replace(Json t, NasEntry node, String etag) async {
    if (t['session'] != null) {
      try {
        await api.abandonUpload(t['session']);
      } on NasException catch (e) {
        if (![404, 410].contains(e.status)) rethrow;
      }
    }
    t.remove('session');
    t['key'] = _uuid.v4();
    t['offset'] = 0;
    t['target'] = node.id;
    t['etag'] = etag;
    await toggle(t);
  }

  Future<void> skip(Json t) async {
    if (isActive(t)) return;
    if (t['session'] != null) {
      try {
        await api.abandonUpload(t['session']);
      } on NasException catch (e) {
        if (![404, 410].contains(e.status)) rethrow;
      }
    }
    t['state'] = 'skipped';
    if (t['sourceKey'] != null) {
      history[t['sourceKey']] = {
        ...?history[t['sourceKey']] as Map?,
        'mtime': t['entry']['mtime'],
        'size': t['entry']['size'],
      };
    }
    await _save();
    final file = _data(t);
    if (await file.exists()) await file.delete();
  }

  Future<void> _download(Json t) async {
    NasEntry item() => NasEntry(
      t['parent'],
      (t['parts'] as List).last,
      false,
      version: t['version'],
    );
    final head = await api.mediaResponse(item(), method: 'HEAD');
    final version = head.headers.value('x-file-version');
    final etag = head.headers.value('etag');
    final size = head.contentLength;
    await head.drain<void>();
    if (version == null || etag == null || size < 0) {
      throw const NasException('NAS 未返回完整的文件版本信息。');
    }
    if ((t['version'] != null && version != t['version']) ||
        (t['etag'] != null && etag != t['etag'])) {
      throw const NasException('NAS 文件版本已变化，请重新下载。');
    }
    t['version'] = version;
    t['etag'] = etag;
    t['size'] = size;
    final file = _data(t);
    await file.create();
    // Only persisted, fully flushed ranges are confirmed.
    var offset = min(await file.length(), t['offset'] as int);
    if (offset > size) offset = 0;
    final out = await file.open(mode: FileMode.append);
    try {
      await out.truncate(offset);
      await out.setPosition(offset);
      t['offset'] = offset;
      await _save();
      while (offset < size) {
        _check(t);
        final end = min(offset + blockSize, size) - 1;
        final resp = await api.mediaResponse(
          item(),
          range: 'bytes=$offset-$end',
        );
        if (resp.statusCode != 206 ||
            resp.headers.value('etag') != etag ||
            resp.headers.value('x-file-version') != version ||
            resp.contentLength != end - offset + 1 ||
            resp.headers.value('content-range') != 'bytes $offset-$end/$size') {
          await resp.listen(null).cancel();
          throw const NasException('NAS 返回的下载分块与请求不一致。');
        }
        var received = 0;
        await for (final bytes in resp.timeout(const Duration(seconds: 30))) {
          _check(t);
          await out.writeFrom(bytes);
          received += bytes.length;
        }
        if (received != end - offset + 1) throw const HttpException('下载分块不完整');
        await out.flush();
        offset += received;
        t['offset'] = offset;
        await _save();
      }
    } finally {
      await out.close();
    }
    _check(t);
    await folders.publish(
      t['destination'],
      List<String>.from(t['parts']),
      file,
    );
  }

  @override
  void dispose() {
    closed = true;
    if (ready && _workerIdle != null) {
      _lastWrites[_key] = Future.wait([
        _writes,
        _workerIdle!.future,
      ]).then((_) {});
    }
    _timer?.cancel();
    api.close();
    super.dispose();
  }
}
