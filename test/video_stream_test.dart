import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nas_app/nas_api.dart';
import 'package:nas_app/video_stream.dart';

void main() {
  test(
    'video relay authenticates byte ranges, pins the version and hides cookies',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final api = NasApi(Uri.parse('http://127.0.0.1:${server.port}'));
      final client = HttpClient();
      addTearDown(() => server.close(force: true));
      addTearDown(api.close);
      addTearDown(() => client.close(force: true));
      final sourceRequests = <(String, String?, String?)>[];
      server.listen((request) async {
        final response = request.response;
        if (request.uri.path == '/api/v1/auth/login') {
          await request.drain<void>();
          response.cookies.add(Cookie('__Host-nas-session', 'testing'));
          response.write(
            jsonEncode({
              'display_name': '测试',
              'username': 'test',
              'csrf_token': 'csrf',
            }),
          );
        } else {
          expect(
            request.headers.value(HttpHeaders.cookieHeader),
            '__Host-nas-session=testing',
          );
          final range = request.headers.value(HttpHeaders.rangeHeader);
          final version = request.uri.queryParameters['version_id'];
          sourceRequests.add((request.uri.path, range, version));
          final probe = request.uri.path.endsWith('/preview');
          if (probe) expect(request.uri.queryParameters['kind'], 'proxy');
          response.headers
            ..set(HttpHeaders.acceptRangesHeader, 'bytes')
            ..set(HttpHeaders.contentTypeHeader, 'application/octet-stream')
            ..set('Set-Cookie', 'irrelevant=hidden');
          response.statusCode = 206;
          response.headers.set(
            HttpHeaders.contentRangeHeader,
            probe ? 'bytes 0-0/8' : 'bytes 3-5/8',
          );
          response.contentLength = probe ? 1 : 3;
          response.write(probe ? '0' : '345');
        }
        await response.close();
      });
      await api.signIn('test', 'password');
      const entry = NasEntry('clip', '中文 #.mkv', false, version: 'v1');
      final relay = await VideoStream.start(api, entry);
      addTearDown(relay.close);
      final wrong = await (await client.getUrl(
        relay.uri.replace(path: '/different'),
      )).close();
      expect(wrong.statusCode, 404);
      await wrong.drain<void>();

      final rangeRequest = await client.getUrl(relay.uri);
      rangeRequest.headers.set(HttpHeaders.rangeHeader, 'bytes=3-5');
      final range = await rangeRequest.close();
      expect(range.statusCode, 206);
      expect(
        range.headers.value(HttpHeaders.contentRangeHeader),
        'bytes 3-5/8',
      );
      expect(range.headers.value('Set-Cookie'), isNull);
      expect(await utf8.decoder.bind(range).join(), '345');

      final fallback = await VideoStream.start(api, entry, proxy: true);
      addTearDown(fallback.close);
      final head = await (await client.headUrl(fallback.uri)).close();
      expect(head.statusCode, 200);
      expect(head.contentLength, 8);
      expect(await utf8.decoder.bind(head).join(), isEmpty);
      expect(sourceRequests, [
        ('/api/v1/nodes/clip/content', 'bytes=3-5', 'v1'),
        ('/api/v1/nodes/clip/preview', 'bytes=0-0', 'v1'),
      ]);
    },
  );
}
