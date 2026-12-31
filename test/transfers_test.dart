import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'package:crypto/crypto.dart';
import 'package:file_selector/file_selector.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nas_app/nas_api.dart';
import 'package:nas_app/transfer_folders.dart';
import 'package:nas_app/transfers.dart';
import 'package:nas_app/backup_network.dart';
import 'package:path/path.dart' as p;

class LocalFolders extends TransferFolders {
  LocalFolders(this.selections);
  final List<String> selections;
  @override
  Future<Json?> choose() async {
    final path = selections.removeAt(0);
    return {'token': path, 'label': path};
  }

  @override
  Future<T> withPath<T>(Json folder, Future<T> Function(String) action) =>
      action(folder['token']);
}

Future<void> eventually(bool Function() predicate) async {
  final limit = DateTime.now().add(const Duration(seconds: 25));
  while (!predicate()) {
    if (DateTime.now().isAfter(limit)) fail('传输状态超时');
    await Future<void>.delayed(const Duration(milliseconds: 15));
  }
}

class OffsetServer {
  final bytes = BytesBuilder();
  final offsets = <int>[];
  var lost = false;
  var creates = 0;
}

class OffsetApi extends NasApi {
  OffsetApi(this.db) : super(Uri.parse('https://test.local')) {
    account = Account.fromJson({
      'username': 'test',
      'display_name': 'Test',
      'csrf_token': 'test',
    });
  }
  final OffsetServer db;
  @override
  Future<Json> beginUpload(
    String target,
    String? name,
    int size,
    String digest,
    String key,
    String? etag,
  ) async {
    db.creates++;
    return {'id': 'stable', 'offset': 0, 'status': 'open'};
  }

  @override
  Future<Json> uploadStatus(String id) async => {
    'id': id,
    'offset': db.bytes.length,
  };
  @override
  Future<int> appendChunk(String id, int offset, List<int> data) async {
    expect(offset, db.bytes.length);
    db.offsets.add(offset);
    db.bytes.add(data);
    if (!db.lost) {
      db.lost = true;
      throw const SocketException('lost acknowledgement');
    }
    return db.bytes.length;
  }

  @override
  Future<(NasEntry, String)> finishUpload(String id) async =>
      (const NasEntry('n', 'sample', false), 'e');
}

void main() {
  test(
    'lost upload acknowledgement resumes at NAS offset after restarting queue',
    () async {
      final temp = await Directory.systemTemp.createTemp('nas-resume-');
      addTearDown(() => temp.delete(recursive: true));
      final file = File(p.join(temp.path, 'sample'));
      await file.writeAsBytes(Uint8List(blockSize + 37)..last = 13);
      final db = OffsetServer();
      final first = Transfers(OffsetApi(db), storage: temp);
      await first.initialize();
      await first.addFiles('root', selected: [XFile(file.path)]);
      await eventually(
        () => !first.busy && first.tasks.single['after'] != null,
      );
      await first.toggle(first.tasks.single);
      first.dispose();
      final again = Transfers(OffsetApi(db), storage: temp);
      addTearDown(again.dispose);
      await again.initialize();
      expect(again.tasks.single['state'], 'paused');
      await again.toggle(again.tasks.single);
      await eventually(
        () => again.tasks.single['state'] == 'done' && !again.busy,
      );
      expect(db.creates, 1);
      expect(db.offsets, [0, blockSize]);
      expect(
        sha256.convert(db.bytes.toBytes()),
        await sha256.bind(file.openRead()).first,
      );
    },
  );

  test(
    'download tree preserves names, refuses traversal and local overwrite',
    () async {
      final temp = await Directory.systemTemp.createTemp('nas-folders-');
      addTearDown(() => temp.delete(recursive: true));
      final data = File(p.join(temp.path, 'src'));
      await data.writeAsString('first');
      final folders = LocalFolders([temp.path]);
      final root = (await folders.choose())!;
      final path = ['照片', '东京', '01.txt'];
      await folders.publish(root, path, data);
      await folders.publish(root, path, data);
      final file = File(p.joinAll([temp.path, ...path]));
      expect(await file.readAsString(), 'first');
      await data.writeAsString('other');
      await expectLater(
        folders.publish(root, path, data),
        throwsA(isA<NasException>()),
      );
      expect(await file.readAsString(), 'first');
      await expectLater(
        folders.publish(root, ['..', 'escape'], data),
        throwsA(isA<NasException>()),
      );
    },
  );

  final server = Platform.environment['NAS_TRANSFER_TEST_URL'];
  test(
    'live NAS: nested auto upload, version conflicts and resumed download',
    () async {
      final temp = await Directory.systemTemp.createTemp('nas-live-transfers-');
      addTearDown(() => temp.delete(recursive: true));
      final src = await Directory(p.join(temp.path, 'src')).create();
      final dest = await Directory(p.join(temp.path, 'dest')).create();
      final file = File(p.join(src.path, '相册', '2026', '图.bin'));
      await file.parent.create(recursive: true);
      await file.writeAsBytes(Uint8List(blockSize * 2 + 23)..last = 79);
      final api = NasApi(Uri.parse(server!));
      addTearDown(api.close);
      await api.signIn(
        'validation',
        Platform.environment['NAS_TRANSFER_TEST_PASSWORD']!,
      );
      final space = (await api.list(null, false, null)).items.single;
      final queue = Transfers(
        api.transferSession(),
        storage: temp,
        folders: LocalFolders([src.path, dest.path]),
      );
      await queue.initialize();
      queue.networkChanged({LinkType.other});
      await queue.saveRule(
        source: (await queue.folders.choose())!,
        parent: space.id,
        remote: space.name,
        network: BackupNetwork.wifi,
      );
      expect(queue.tasks, isEmpty);
      var switched = false;
      queue.addListener(() {
        if (!switched &&
            queue.tasks.isNotEmpty &&
            queue.tasks.first['offset'] == blockSize) {
          switched = true;
          queue.networkChanged({LinkType.other});
        }
      });
      queue.networkChanged({LinkType.wifi});
      await eventually(() => switched && !queue.busy);
      expect(queue.tasks.single['state'], 'queued');
      expect(queue.tasks.single['offset'], blockSize);
      final oldSession = queue.tasks.single['session'];
      queue.networkChanged({LinkType.wifi});
      await eventually(
        () =>
            queue.tasks.isNotEmpty &&
            queue.tasks.single['state'] == 'done' &&
            !queue.busy,
      );
      await queue.scan();
      expect(queue.tasks.single['session'], oldSession);
      expect(queue.tasks.length, 1);
      final album = await api.childNamed(space.id, '相册');
      final year = await api.childNamed(album!.id, '2026');
      final entry = (await api.childNamed(year!.id, '图.bin'))!;
      final parts = [space.name, '相册', '2026', '图.bin'];
      var paused = false;
      queue.addListener(() {
        if (queue.tasks.length != 2) return;
        final task = queue.tasks.last;
        if (task['offset'] == blockSize && !paused) {
          paused = true;
          unawaited(queue.toggle(task));
        }
      });
      await queue.enqueueDownload(entry, parts);
      await eventually(() => paused && !queue.busy);
      expect(queue.tasks.last['offset'], blockSize);
      queue.dispose();
      final again = Transfers(
        api.transferSession(),
        storage: temp,
        folders: LocalFolders([]),
      );
      addTearDown(again.dispose);
      await again.initialize();
      again.networkChanged({LinkType.wifi});
      expect(again.tasks.last['state'], 'paused');
      await again.toggle(again.tasks.last);
      await eventually(
        () => again.tasks.last['state'] == 'done' && !again.busy,
      );
      expect(
        await sha256
            .bind(File(p.joinAll([dest.path, ...parts])).openRead())
            .first,
        await sha256.bind(file.openRead()).first,
      );
      // Publish an independent remote revision before the next local edit.
      final (_, etag) = await api.node(entry.id);
      final data = [1, 2, 3];
      final session = await api.beginUpload(
        entry.id,
        null,
        3,
        sha256.convert(data).toString(),
        'remote-test',
        etag,
      );
      await api.appendChunk(session['id'], 0, data);
      await api.finishUpload(session['id']);
      await file.writeAsString('local edit');
      await again.scan();
      await eventually(
        () => again.tasks.last['state'] == 'conflict' && !again.busy,
      );
      final (target, latest) = await again.conflictTarget(again.tasks.last);
      await again.replace(again.tasks.last, target, latest);
      await eventually(
        () => again.tasks.last['state'] == 'done' && !again.busy,
      );
      final verified = File(p.join(temp.path, 'verified'));
      await api.download(entry, verified);
      expect(await verified.readAsString(), 'local edit');
    },
    skip: server == null
        ? 'Set NAS_TRANSFER_TEST_URL to an isolated storage server.'
        : false,
  );
}
