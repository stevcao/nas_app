import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nas_app/image_browser.dart';
import 'package:nas_app/media_kind.dart';
import 'package:nas_app/nas_api.dart';
import 'package:nas_app/video_browser.dart';

void main() {
  test(
    'media classification excludes directories and folds extension case',
    () {
      expect(
        mediaKind(const NasEntry('1', 'vacation.PNG', false)),
        NasMediaKind.image,
      );
      expect(
        mediaKind(const NasEntry('2', 'clip.MkV', false)),
        NasMediaKind.video,
      );
      expect(mediaKind(const NasEntry('3', 'clip.mp4', true)), isNull);
      expect(mediaKind(const NasEntry('4', 'notes.txt', false)), isNull);
    },
  );

  testWidgets(
    'gallery swipes across pages and accepts the desktop previous shortcut',
    (tester) async {
      final api = _GalleryApi();
      addTearDown(api.close);
      final cursors = <String>[];
      await tester.pumpWidget(
        MaterialApp(
          home: ImageBrowser(
            api: api,
            images: const [NasEntry('1', 'one.png', false)],
            initial: 0,
            nextCursor: 'page2',
            listNext: (cursor) async {
              cursors.add(cursor);
              return NasPage.fromJson({
                'items': [
                  {'id': 'v', 'name': 'movie.mp4', 'kind': 'file'},
                  {'id': '2', 'name': 'two.png', 'kind': 'file'},
                ],
                'next_cursor': null,
              });
            },
          ),
        ),
      );
      await tester.pump();
      expect(find.text('one.png'), findsOneWidget);
      await tester.drag(
        find.byKey(const ValueKey('image-viewer-surface')),
        const Offset(-200, 0),
      );
      await tester.pump();
      await tester.pump();
      expect(cursors, ['page2']);
      expect(find.text('two.png'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await tester.pump();
      expect(find.text('one.png'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 350));
    },
  );

  testWidgets(
    'mobile fullscreen requests landscape and restores orientation on back',
    (tester) async {
      final api = _GalleryApi();
      addTearDown(api.close);
      final orientations = <Object?>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'SystemChrome.setPreferredOrientations') {
            orientations.add(call.arguments);
          }
          return null;
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        ),
      );
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => TextButton(
              child: const Text('打开视频'),
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => VideoBrowser(
                    api: api,
                    item: const NasEntry('1', 'video.mp4', false),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('打开视频'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      await tester.tap(find.byTooltip('全屏'));
      await tester.pump();
      expect(find.byTooltip('退出全屏'), findsOneWidget);
      expect(orientations.single, [
        'DeviceOrientation.landscapeLeft',
        'DeviceOrientation.landscapeRight',
      ]);
      await tester.binding.handlePopRoute();
      await tester.pump();
      expect(find.byTooltip('全屏'), findsOneWidget);
      expect(orientations.last, isEmpty);
    },
  );
}

class _GalleryApi extends NasApi {
  _GalleryApi() : super(Uri.parse('https://nas.test'));

  @override
  Future<Uint8List> imageBytes(NasEntry item) async => base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+a6V0AAAAASUVORK5CYII=',
  );
}
