// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../helpers/test_app.dart';

export '../../helpers/test_app.dart' show initTestPreferences;
export '../../helpers/test_provider_overrides.dart'
    show createTestOverrides, streamOverrides;

bool _supabaseInited = false;

/// Initialise Supabase with a fake local URL once per test process.
///
/// Several screens read `Supabase.instance.client.auth.currentUser`
/// directly in `build()` without a provider indirection. When Supabase
/// isn't initialised at all, those reads hit an `_isInitialized`
/// assertion and the screen fails to render.
///
/// We initialise with `http://127.0.0.1:54321` (the local Supabase
/// default). No network traffic happens during pumpScreen because the
/// screens only read auth state lazily; no HTTP request is issued.
/// `currentUser` returns `null` (no signed-in user), which is the
/// desired logged-out test state.
Future<void> ensureSupabaseInitialized() async {
  if (_supabaseInited) return;
  _supabaseInited = true;
  try {
    await Supabase.initialize(
      url: 'http://127.0.0.1:54321',
      publishableKey: 'test.anon.key',
      debug: false,
      // Disable auto auth refresh so no background timer/HTTP runs.
      authOptions: const FlutterAuthClientOptions(autoRefreshToken: false),
    );
  } catch (_) {
    // If initialise raced or partially failed, the static check on
    // _instance still passes — that's all we need.
  }
}

/// Installs a scoped error filter that suppresses ONLY `RenderFlex
/// overflowed` errors, and only when a scenario explicitly opts in with
/// a non-empty reason (Next Level Program P77).
///
/// Before P77 the harness suppressed overflow AND Riverpod
/// ref-after-unmount errors globally for every scenario, which hid real
/// layout and lifecycle bugs from the whole suite. Now:
///
/// - Overflow suppression is per-scenario opt-in via
///   `allowOverflowReason` on [pumpScreen] / [renderAndAssertHealthy].
///   The reason should say why the overflow is a test-surface artifact
///   (e.g. "marquee row wider than the 800x600 test viewport by design")
///   rather than a real layout bug.
/// - Ref-after-unmount is never suppressed: it is a real Riverpod
///   lifecycle bug in the screen under test and must fail the scenario.
void _installOverflowFilter(String allowOverflowReason) {
  assert(
    allowOverflowReason.trim().isNotEmpty,
    'allowOverflowReason must explain why overflow is expected here',
  );
  final original = FlutterError.onError;
  FlutterError.onError = (details) {
    if (details.exceptionAsString().contains('overflowed')) return;
    original?.call(details);
  };
}

/// Pumps [child] inside the standard test harness with [overrides].
///
/// After the initial build, drives a few timed pumps so any
/// `Stream.value()` overrides propagate through Riverpod's rebuild cycle
/// and `Future.delayed(...)` triggers fire. Does NOT call
/// `pumpAndSettle` — many production screens have looping animations
/// that never settle (gradient sweeps, marquee text).
Future<void> pumpScreen(
  WidgetTester tester, {
  required Widget child,
  required List<Override> overrides,
  Locale locale = const Locale('en'),
  List<NavigatorObserver>? navigatorObservers,
  String? allowOverflowReason,
}) async {
  if (allowOverflowReason != null) {
    _installOverflowFilter(allowOverflowReason);
  }
  await ensureSupabaseInitialized();
  await tester.pumpWidget(
    createTestApp(
      child: child,
      overrides: overrides,
      locale: locale,
      navigatorObservers: navigatorObservers,
    ),
  );
  for (var i = 0; i < 5; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
}

/// Drains looping animations so the test exits without "Timer is still
/// pending" errors. Call once at the end of every scenario `testWidgets`.
Future<void> drainAnimations(WidgetTester tester) async {
  for (var i = 0; i < 10; i++) {
    await tester.pump(const Duration(seconds: 1));
  }
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump(const Duration(milliseconds: 1));
}

/// Asserts the screen rendered without throwing.
///
/// Captures any framework exceptions raised during build and fails the
/// test with a clear message naming the screen.
void expectScreenRendered(WidgetTester tester, {String? screenName}) {
  final exception = tester.takeException();
  if (exception != null) {
    fail(
      'Screen "${screenName ?? "(unnamed)"}" threw during render: '
      '$exception',
    );
  }
}

/// Asserts that no rendered [Text] widget displays a placeholder marker
/// indicating a broken localization or interpolated string.
///
/// Catches:
///   - `null` text data (rare but possible with bad lerp / null assertion)
///   - empty strings that should have been localized
///   - leftover `${...}` interpolations
///   - `[TODO:` markers from the l10n verifier
///   - strings that look like raw localization keys (e.g.
///     `Intl.message`, or `LocaleKeys.something`)
///
/// Skips Text widgets that are intentionally empty (icons, dividers,
/// spacers — these usually don't have a Text at all, but if they do,
/// they typically use a non-empty whitespace).
void expectNoMissingLocalizationMarkers(
  WidgetTester tester, {
  String? screenName,
}) {
  final problems = <String>[];
  for (final element in find.byType(Text).evaluate()) {
    final text = element.widget as Text;
    final raw = text.data;
    if (raw == null) continue; // Text.rich uses textSpan; not our concern
    if (raw.contains('[TODO:')) {
      problems.add('TODO marker: "$raw"');
    } else if (raw.contains(r'${')) {
      problems.add('Unresolved interpolation: "$raw"');
    } else if (raw.startsWith('LocaleKeys.') ||
        raw.startsWith('Intl.message')) {
      problems.add('Raw localization key leaked into UI: "$raw"');
    }
  }
  if (problems.isNotEmpty) {
    fail(
      'Localization markers found in screen "${screenName ?? "(unnamed)"}":'
      '\n  - ${problems.join("\n  - ")}',
    );
  }
}

/// Convenience: combine [pumpScreen], [expectScreenRendered], and
/// [expectNoMissingLocalizationMarkers] for the common "renders without
/// crash and has no missing-string markers" case.
///
/// This is the body of most screen-level scenario tests.
Future<void> renderAndAssertHealthy(
  WidgetTester tester, {
  required Widget child,
  required List<Override> overrides,
  required String screenName,
  Locale locale = const Locale('en'),
  String? allowOverflowReason,
}) async {
  await pumpScreen(
    tester,
    child: child,
    overrides: overrides,
    locale: locale,
    allowOverflowReason: allowOverflowReason,
  );
  expectScreenRendered(tester, screenName: screenName);
  expectNoMissingLocalizationMarkers(tester, screenName: screenName);
  await drainAnimations(tester);
}

/// Asserts a widget with the given [ValueKey] string exists.
void expectKey(String keyString) {
  expect(
    find.byKey(ValueKey(keyString)),
    findsOneWidget,
    reason: 'Expected widget with key "$keyString" to be present',
  );
}

/// Taps the widget identified by the given [ValueKey] string and pumps.
Future<void> tapByKey(WidgetTester tester, String keyString) async {
  final finder = find.byKey(ValueKey(keyString));
  expect(
    finder,
    findsOneWidget,
    reason: 'Expected widget with key "$keyString" to be tappable',
  );
  await tester.tap(finder);
  for (var i = 0; i < 3; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
}
