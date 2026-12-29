// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

/// Creates a test-ready widget tree with all required providers
/// and localization delegates configured.
///
/// This replaces the real `ChatApp` widget which initializes
/// platform singletons (WindowStateService, SystemTrayService, etc.)
/// that cannot run in the test environment.
///
/// [child] is the widget under test.
/// [overrides] are Riverpod provider overrides from
///   [createTestOverrides].
/// [locale] defaults to English.
Widget createTestApp({
  required Widget child,
  required List<Override> overrides,
  Locale locale = const Locale('en'),
  ThemeData? theme,
  List<NavigatorObserver>? navigatorObservers,
}) {
  return ProviderScope(
    overrides: overrides,
    child: MaterialApp(
      debugShowCheckedModeBanner: false,
      locale: locale,
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      // Use AppTheme.light() so the AppChroma extension is registered.
      // Falling back to ThemeData.light() leaves `context.chroma` null and
      // every widget that reads it crashes.
      theme: theme ?? AppTheme.light,
      navigatorObservers: navigatorObservers ?? [],
      home: child,
    ),
  );
}

/// Call once in setUp / setUpAll to initialise SharedPreferences
/// with safe defaults so providers that read prefs don't crash.
Future<void> initTestPreferences({
  Map<String, Object> values = const {},
}) async {
  SharedPreferences.setMockInitialValues(values);
}

/// Pump enough frames for animations to render and settle.
/// Reusable across widget tests to avoid duplicating pump logic.
Future<void> pumpFrames(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(seconds: 1));
}

/// Drain all pending timers (e.g., from looping animations) before
/// test cleanup. Call at the end of each testWidgets body.
Future<void> drainTimers(WidgetTester tester) async {
  for (var i = 0; i < 10; i++) {
    await tester.pump(const Duration(seconds: 1));
  }
}
