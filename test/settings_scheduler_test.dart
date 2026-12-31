import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nas_app/backup_network.dart';
import 'package:nas_app/nas_api.dart';
import 'package:nas_app/transfers.dart';
import 'package:path/path.dart' as p;
import 'transfers_test.dart' show LocalFolders, eventually;

NasApi apiFor(Uri uri) => NasApi(uri)
  ..account = Account.fromJson({
    'username': 'test',
    'display_name': 'Test',
    'csrf_token': 'test',
  });

void main() {
  test(
    'download slots fill immediately and lowering the limit drains existing files',
    () async {
      final dir = await Directory.systemTemp.createTemp('nas-slots');
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final dest = await Directory(p.join(dir.path, 'out')).create();
      final api = apiFor(Uri.parse('http://127.0.0.1:${server.port}'));
      final queue = Transfers(
        api,
        storage: dir,
        folders: LocalFolders([dest.path]),
      );
      final gates = <String, Completer<void>>{};
      server.listen((req) async {
        final id = req.uri.pathSegments[3];
        req.response.headers.set('etag', '"v"');
        req.response.headers.set('x-file-version', 'v');
        req.response.contentLength = 1;
        if (req.method == 'GET') {
          final gate = gates[id] = Completer<void>();
          await gate.future;
          req.response.statusCode = 206;
          req.response.headers.set('content-range', 'bytes 0-0/1');
          req.response.add([42]);
        }
        await req.response.close();
      });
      addTearDown(() async {
        for (final gate in gates.values) {
          if (!gate.isCompleted) gate.complete();
        }
        queue.dispose();
        await server.close(force: true);
        await dir.delete(recursive: true);
      });
      await queue.initialize();
      await queue.chooseDestination();
      for (var i = 0; i < 5; i++) {
        await queue.enqueueDownload(NasEntry('$i', '$i', false, version: 'v'), [
          '$i',
        ]);
      }
      await eventually(() => gates.length == 2);
      expect(queue.tasks.where(queue.isActive).length, 2);
      await queue.setDownloadLimit(4);
      await eventually(() => gates.length == 4);
      await queue.setDownloadLimit(1);
      for (var i = 0; i < 3; i++) {
        gates['$i']!.complete();
      }
      await eventually(() => queue.tasks.where(queue.isActive).length == 1);
      expect(gates.containsKey('4'), false);
      gates['3']!.complete();
      await eventually(() => gates.containsKey('4'));
      gates['4']!.complete();
      await eventually(() => !queue.busy);
      expect(queue.tasks.every((t) => t['state'] == 'done'), true);
    },
  );

  test(
    'legacy queue preserves grants and backup policy across migration',
    () async {
      final dir = await Directory.systemTemp.createTemp('nas-migrate');
      addTearDown(() => dir.delete(recursive: true));
      final url = Uri.parse('https://nas.test');
      final key = sha256.convert(
        utf8.encode(jsonEncode([url.toString(), 'test'])),
      );
      final journal = File(
        p.join(dir.path, 'transfers', 'nas.transfers.v1.$key', 'queue.json'),
      );
      await journal.parent.create(recursive: true);
      final source = {'token': 'old-bookmark', 'label': '/backup'};
      final dest = {'token': 'download-grant', 'label': '/saved'};
      await journal.writeAsString(
        jsonEncode({
          'rules': [
            {
              'id': 'r',
              'enabled': false,
              'parent': 'folder',
              'remote': '照片',
              'source': source,
            },
          ],
          'destination': dest,
          'tasks': [],
          'history': {},
        }),
      );
      final queue = Transfers(apiFor(url), storage: dir);
      await queue.initialize();
      expect(queue.downloadLimit, 2);
      expect(queue.destination, dest);
      expect(queue.rules.single['source'], source);
      expect(policyOf(queue.rules.single), BackupNetwork.any);
      await queue.setDownloadLimit(3);
      queue.dispose();
      final restored = Transfers(apiFor(url), storage: dir);
      await restored.initialize();
      expect(restored.downloadLimit, 3);
      expect(restored.rules.single['id'], 'r');
      await restored.removeRule(restored.rules.single);
      expect(restored.rules, isEmpty);
      restored.dispose();
    },
  );

  test('network policy distinguishes mobile, ethernet, Wi-Fi and offline', () {
    expect(BackupNetwork.wifi.allows({LinkType.other}), false);
    expect(BackupNetwork.wifi.allows({LinkType.ethernet}), false);
    expect(BackupNetwork.lan.allows({LinkType.ethernet}), true);
    expect(BackupNetwork.wifi.allows({LinkType.wifi}), true);
    expect(BackupNetwork.any.allows({LinkType.other}), true);
    expect(BackupNetwork.any.allows({}), false);
  });
}
