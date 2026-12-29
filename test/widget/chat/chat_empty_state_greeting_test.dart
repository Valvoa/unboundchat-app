// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_empty_state.dart';
import 'package:unboundchat/features/chat/presentation/widgets/animated_greeting.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/l10n/app_localizations_de.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';

Iterable<String> _richTexts(WidgetTester tester) => [
  ...tester
      .widgetList<Text>(find.byType(Text))
      .map((text) => text.textSpan?.toPlainText() ?? text.data ?? ''),
  ...tester
      .widgetList<AnimatedGreeting>(find.byType(AnimatedGreeting))
      .map((greeting) => greeting.greeting),
];

void main() {
  setUp(() async {
    await initTestPreferences();
    PlatformUI.debugIsDesktopOverride = false;
  });

  tearDown(() {
    PlatformUI.debugIsDesktopOverride = null;
  });

  /// 00:30, 08:00, 14:00 and 20:00 on the device's own clock.
  /// user actually sees, expressed the way the app reads them.
  const hoursToGreeting = <int, ChatGreetingPeriod>{
    0: ChatGreetingPeriod.night,
    5: ChatGreetingPeriod.morning,
    8: ChatGreetingPeriod.morning,
    14: ChatGreetingPeriod.afternoon,
    20: ChatGreetingPeriod.evening,
  };

  String greetingFor(AppLocalizations l10n, ChatGreetingPeriod period) =>
      switch (period) {
        ChatGreetingPeriod.night => l10n.greetingNight,
        ChatGreetingPeriod.morning => l10n.greetingMorning,
        ChatGreetingPeriod.afternoon => l10n.greetingAfternoon,
        ChatGreetingPeriod.evening => l10n.greetingEvening,
      };

  Future<void> pumpAt(
    WidgetTester tester, {
    required int hour,
    required Locale locale,
    required List<Override> overrides,
  }) async {
    await tester.pumpWidget(
      createTestApp(
        locale: locale,
        overrides: [
          ...overrides,
          chatNowProvider.overrideWithValue(DateTime(2026, 9, 21, hour)),
        ],
        child: const Scaffold(body: ChatEmptyState(hasModel: true)),
      ),
    );
    await tester.pumpAndSettle();
  }

  for (final (locale, l10n) in <(Locale, AppLocalizations)>[
    (const Locale('en'), AppLocalizationsEn()),
    (const Locale('de'), AppLocalizationsDe()),
  ]) {
    testWidgets('greets by local hour in ${locale.languageCode}', (
      tester,
    ) async {
      for (final entry in hoursToGreeting.entries) {
        final (:overrides, :db) = createTestOverrides();
        addTearDown(db.close);

        await pumpAt(
          tester,
          hour: entry.key,
          locale: locale,
          overrides: overrides,
        );

        final expected = greetingFor(l10n, entry.value);
        expect(
          _richTexts(tester),
          contains(expected),
          reason: '${locale.languageCode} at ${entry.key}:00',
        );

        // The other two greetings must not be on screen at the same time.
        for (final other in ChatGreetingPeriod.values) {
          if (other == entry.value) continue;
          final otherText = greetingFor(l10n, other);
          if (otherText == expected) continue;
          expect(
            _richTexts(tester),
            isNot(contains(otherText)),
            reason:
                '${locale.languageCode} at ${entry.key}:00 '
                'must not also show "$otherText"',
          );
        }
      }
    });
  }

  testWidgets('German greetings are translated, not the English source', (
    tester,
  ) async {
    final en = AppLocalizationsEn();
    final de = AppLocalizationsDe();

    expect(de.greetingMorning, isNot(en.greetingMorning));
    expect(de.greetingAfternoon, isNot(en.greetingAfternoon));
    expect(de.greetingEvening, isNot(en.greetingEvening));

    final (:overrides, :db) = createTestOverrides();
    addTearDown(db.close);

    await pumpAt(
      tester,
      hour: 20,
      locale: const Locale('de'),
      overrides: overrides,
    );

    expect(_richTexts(tester), contains(de.greetingEvening));
    expect(_richTexts(tester), isNot(contains(en.greetingEvening)));
  });

  testWidgets('00:30 is night; 05:00 returns to morning', (tester) async {
    expect(ChatGreetingPeriod.forHour(0), ChatGreetingPeriod.night);
    expect(ChatGreetingPeriod.forHour(4), ChatGreetingPeriod.night);
    expect(ChatGreetingPeriod.forHour(5), ChatGreetingPeriod.morning);

    final (:overrides, :db) = createTestOverrides();
    addTearDown(db.close);
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          ...overrides,
          chatNowProvider.overrideWithValue(DateTime(2026, 9, 21, 0, 30)),
          userDisplayNameProvider.overrideWith((ref) async => 'Marko'),
        ],
        child: const Scaffold(body: ChatEmptyState(hasModel: true)),
      ),
    );
    await tester.pumpAndSettle();
    final l10n = AppLocalizationsEn();
    expect(_richTexts(tester), contains(l10n.greetingNightNamed('Marko')));
    expect(_richTexts(tester), contains(l10n.greetingNightSubtitle));
  });

  testWidgets('named night greeting enters with glyph motion', (tester) async {
    final (:overrides, :db) = createTestOverrides();
    addTearDown(db.close);
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          ...overrides,
          chatNowProvider.overrideWithValue(DateTime(2026, 9, 21, 0, 30)),
          userDisplayNameProvider.overrideWith((ref) async => 'Marko'),
        ],
        child: const Scaffold(body: ChatEmptyState(hasModel: true)),
      ),
    );
    await tester.pump(const Duration(milliseconds: 1));
    final greeting = find.byType(AnimatedGreeting);
    expect(greeting, findsOneWidget);
    final paint = tester.widget<CustomPaint>(
      find.descendant(of: greeting, matching: find.byType(CustomPaint)),
    );
    expect(
      (paint.painter! as GreetingGlyphPainter).progress.first,
      lessThan(1),
    );
  });
}
