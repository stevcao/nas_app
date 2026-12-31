import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

class AppPreferences extends ChangeNotifier {
  ThemeMode theme = ThemeMode.system;
  bool startWithTransfers = false;
  Future<void> restore() async {
    try {
      final prefs = SharedPreferencesAsync();
      final name = await prefs.getString('nas.appearance');
      theme =
          ThemeMode.values.where((v) => v.name == name).firstOrNull ??
          ThemeMode.system;
      startWithTransfers = await prefs.getBool('nas.startTransfers') ?? false;
      notifyListeners();
    } catch (_) {
      /* Application defaults also work without a preferences store. */
    }
  }

  Future<void> setTheme(ThemeMode value) async {
    await SharedPreferencesAsync().setString('nas.appearance', value.name);
    theme = value;
    notifyListeners();
  }

  Future<void> setStartup(bool transfers) async {
    await SharedPreferencesAsync().setBool('nas.startTransfers', transfers);
    startWithTransfers = transfers;
    notifyListeners();
  }
}

class PreferencesScope extends InheritedNotifier<AppPreferences> {
  const PreferencesScope({
    super.key,
    required AppPreferences preferences,
    required super.child,
  }) : super(notifier: preferences);
  static AppPreferences read(BuildContext context) =>
      context.getInheritedWidgetOfExactType<PreferencesScope>()!.notifier!;
}
