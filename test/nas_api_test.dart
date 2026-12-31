import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nas_app/live_connection.dart';
import 'package:nas_app/nas_api.dart';

void main() {
  test('NAS address validation forbids credentials, paths and fragments', () {
    expect(parseServer('nas.local').toString(), 'https://nas.local');
    expect(parseServer('http://[fd00::1]:8090/').host, 'fd00::1');
    for (final value in [
      '',
      'ftp://nas.local',
      'https://name@nas.local',
      'https://nas.local/admin',
      'https://nas.local/#other',
    ]) {
      expect(() => parseServer(value), throwsA(isA<NasException>()));
    }
  });

  test(
    'login cookie authenticates directory requests and live reconnects',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final base = Uri.parse('http://127.0.0.1:${server.port}');
      final nas = NasApi(base);
      addTearDown(nas.close);
      addTearDown(() => server.close(force: true));
      const cookie = '__Host-nas-session=test-session';
      var connections = 0;
      final reconnect = Completer<void>();
      final expired = Completer<void>();
      final phases = <ConnectionStateNas>[];
      server.listen((request) async {
        if (request.uri.path == '/api/v1/live') {
          expect(request.headers.value('cookie'), cookie);
          final socket = await WebSocketTransformer.upgrade(request);
          connections++;
          socket.add('ready');
          socket.listen((message) {
            expect(message, 'ping');
            if (connections == 1) {
              unawaited(socket.close(WebSocketStatus.goingAway));
            } else {
              socket.add('pong');
            }
          });
          if (connections == 2) {
            await reconnect.future;
            await socket.close(4401);
          }
          return;
        }
        final response = request.response
          ..headers.contentType = ContentType.json;
        if (request.uri.path == '/api/v1/auth/login') {
          expect(
            jsonDecode(await utf8.decoder.bind(request).join())['username'],
            'test',
          );
          response.cookies.add(
            Cookie('__Host-nas-session', 'test-session')..secure = true,
          );
          response.write(
            jsonEncode({
              'username': 'test',
              'display_name': '测试',
              'csrf_token': 'csrf',
            }),
          );
        } else {
          expect(request.headers.value('cookie'), cookie);
          expect(request.uri.path, '/api/v1/nodes/root/children');
          expect(request.uri.queryParameters['cursor'], 'next');
          response.write(
            jsonEncode({
              'items': [
                {'id': 'nested', 'kind': 'directory', 'name': '目录'},
              ],
              'next_cursor': null,
            }),
          );
        }
        await response.close();
      });
      final account = await nas.signIn('test', 'password');
      expect(account.name, '测试');
      final page = await nas.list('root', false, 'next');
      expect(page.items.single.directory, isTrue);
      final live = LiveConnection(
        open: nas.liveSocket,
        heartbeat: const Duration(milliseconds: 40),
        deadline: const Duration(seconds: 1),
        retryBase: const Duration(milliseconds: 15),
        onState: (phase) {
          phases.add(phase);
          if (phase == ConnectionStateNas.online &&
              phases
                      .where((phase) => phase == ConnectionStateNas.online)
                      .length ==
                  2) {
            reconnect.complete();
          }
        },
        onExpired: expired.complete,
      );
      addTearDown(live.dispose);
      live.start();
      await expired.future.timeout(const Duration(seconds: 5));
      expect(
        phases,
        containsAllInOrder([
          ConnectionStateNas.online,
          ConnectionStateNas.retrying,
          ConnectionStateNas.online,
        ]),
      );
    },
  );
}
