import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nas_app/app_preferences.dart';
import 'package:nas_app/nas_api.dart';
import 'package:nas_app/settings_page.dart';
import 'package:nas_app/transfers.dart';
import 'package:shared_preferences_platform_interface/in_memory_shared_preferences_async.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_async_platform_interface.dart';

void main() {
  testWidgets(
    'settings lets a phone user choose dark appearance and next startup tab',
    (tester) async {
      final previous = SharedPreferencesAsyncPlatform.instance;
      SharedPreferencesAsyncPlatform.instance =
          InMemorySharedPreferencesAsync.empty();
      addTearDown(() => SharedPreferencesAsyncPlatform.instance = previous);
      tester.view.physicalSize = const Size(375, 810);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final queue = Transfers(NasApi(Uri.parse('https://nas.test')));
      addTearDown(queue.dispose);
      final prefs = AppPreferences();
      await tester.pumpWidget(
        PreferencesScope(
          preferences: prefs,
          child: ListenableBuilder(
            listenable: prefs,
            builder: (_, __) => MaterialApp(
              themeMode: prefs.theme,
              darkTheme: ThemeData.dark(),
              home: Scaffold(body: SettingsPage(queue: queue)),
            ),
          ),
        ),
      );
      for (final section in ['基础设置', '下载设置', '备份设置']) {
        expect(find.text(section), findsOneWidget);
      }
      await tester.tap(find.byType(DropdownButton<ThemeMode>));
      await tester.pumpAndSettle();
      await tester.tap(find.text('深色').last);
      await tester.pumpAndSettle();
      expect(
        Theme.of(tester.element(find.text('基础设置'))).brightness,
        Brightness.dark,
      );
      await tester.tap(find.byType(DropdownButton<bool>));
      await tester.pumpAndSettle();
      await tester.tap(find.text('传输').last);
      await tester.pumpAndSettle();
      final restored = AppPreferences();
      await restored.restore();
      expect(restored.theme, ThemeMode.dark);
      expect(restored.startWithTransfers, true);
      expect(tester.takeException(), isNull);
    },
  );
}
