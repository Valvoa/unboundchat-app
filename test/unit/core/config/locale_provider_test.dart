// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/types.dart';
import 'package:unboundchat/core/config/locale_provider.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/l10n/app_localizations_zh.dart';
import 'package:unboundchat/shared/providers/app_localizations_provider.dart';

import '../../../helpers/service_failure_logs.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<ProviderContainer> loadLocale(WidgetTester tester) async {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    container.read(localeProvider);
    await tester.pump();
    return container;
  }

  Future<void> mountLocalizations(
    WidgetTester tester,
    ProviderContainer container,
  ) => tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: Consumer(
        builder: (context, ref, child) => MaterialApp(
          locale: ref.watch(localeProvider),
          supportedLocales: AppLocales.supportedLocales,
          localeListResolutionCallback: AppLocales.resolvePreferredLocales,
          localizationsDelegates: const [
            AppLocalizations.delegate,
            GlobalMaterialLocalizations.delegate,
            GlobalWidgetsLocalizations.delegate,
            GlobalCupertinoLocalizations.delegate,
          ],
          home: Builder(
            builder: (context) => Text(
              AppLocalizations.of(context)!.localeName,
              textDirection: TextDirection.ltr,
            ),
          ),
        ),
      ),
    ),
  );

  for (final saved in [false, true]) {
    testWidgets('Traditional Chinese delegate loads (saved: $saved)', (
      tester,
    ) async {
      SharedPreferences.setMockInitialValues(
        saved ? {'app_locale': 'zh', 'app_locale_script': 'Hant'} : {},
      );
      final container = await loadLocale(tester);
      if (!saved) {
        await container
            .read(localeProvider.notifier)
            .setLocale(
              const Locale.fromSubtags(languageCode: 'zh', scriptCode: 'Hant'),
            );
      }
      await mountLocalizations(tester, container);
      await tester.pumpAndSettle();
      expect(find.text('zh_TW'), findsOneWidget);
      expect(
        container.read(appLocalizationsProvider),
        isA<AppLocalizationsZhTw>(),
      );
      expect(
        await AppLocalizations.delegate.load(container.read(localeProvider)!),
        isA<AppLocalizationsZhTw>(),
      );
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('app_locale'), 'zh');
      expect(prefs.getString('app_locale_script'), 'Hant');

      await container
          .read(localeProvider.notifier)
          .setLocale(const Locale('zh'));
      await tester.pumpAndSettle();
      expect(find.text('zh'), findsOneWidget);
      expect(
        container.read(appLocalizationsProvider),
        isA<AppLocalizationsZh>(),
      );
      expect(prefs.getString('app_locale_script'), isNull);
    });
  }

  testWidgets(
    'background and UI resolve secondary system preferences equally',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      tester.binding.platformDispatcher.localesTestValue = const [
        Locale('zz'),
        Locale('de', 'DE'),
      ];
      addTearDown(tester.binding.platformDispatcher.clearLocalesTestValue);
      final container = await loadLocale(tester);
      final notifier = container.read(localeProvider.notifier);
      expect(notifier.getEffectiveLocale(), const Locale('de'));
      expect(notifier.isSystemLocaleSupported(), isTrue);
      await mountLocalizations(tester, container);
      await tester.pumpAndSettle();
      expect(
        find.text(container.read(appLocalizationsProvider).localeName),
        findsOneWidget,
      );
      expect(find.text('de'), findsOneWidget);
      expect(
        AppLocales.getEnglishName(notifier.getEffectiveLocale()),
        'German',
      );

      await notifier.setLocale(const Locale('ja'));
      expect(notifier.getEffectiveLocale(), const Locale('ja'));
      await notifier.setLocale(null);
      expect(notifier.getEffectiveLocale(), const Locale('de'));

      tester.binding.platformDispatcher.localesTestValue = const [Locale('zz')];
      expect(notifier.getEffectiveLocale(), const Locale('en'));
      expect(notifier.isSystemLocaleSupported(), isFalse);
    },
  );

  for (final locale in const [
    Locale.fromSubtags(languageCode: 'zh', scriptCode: 'Hant'),
    Locale('zh', 'TW'),
    Locale('zh', 'HK'),
    Locale.fromSubtags(
      languageCode: 'zh',
      scriptCode: 'Hans',
      countryCode: 'HK',
    ),
    Locale('zh', 'CN'),
  ]) {
    testWidgets('system Chinese delegate matches background for $locale', (
      tester,
    ) async {
      SharedPreferences.setMockInitialValues({});
      tester.binding.platformDispatcher.localesTestValue = [locale];
      addTearDown(tester.binding.platformDispatcher.clearLocalesTestValue);
      final container = await loadLocale(tester);
      await mountLocalizations(tester, container);
      await tester.pumpAndSettle();
      final traditional =
          locale.scriptCode == 'Hant' ||
          (locale.scriptCode == null &&
              (locale.countryCode == 'TW' || locale.countryCode == 'HK'));
      expect(find.text(traditional ? 'zh_TW' : 'zh'), findsOneWidget);
      expect(
        container.read(appLocalizationsProvider).localeName,
        traditional ? 'zh_TW' : 'zh',
      );
    });
  }

  test('an unreadable preference store logs the locale load failure', () async {
    SharedPreferences.setMockInitialValues({});
    final store = SharedPreferencesStorePlatform.instance;
    SharedPreferencesStorePlatform.instance = _UnreadablePreferences();
    addTearDown(() => SharedPreferencesStorePlatform.instance = store);
    final lines = captureServiceFailureLogs();
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final uncaught = <Object>[];

    await runZonedGuarded(() async {
      container.read(localeProvider);
      await pumpEventQueue();
    }, (error, stack) => uncaught.add(error));

    expect(uncaught, isEmpty);
    expect(container.read(localeProvider), isNull);
    final records = lines
        .where(
          (line) => line.contains('event=settings.persist_override.failed'),
        )
        .toList();
    expect(records, hasLength(1), reason: lines.join('\n'));
    expect(records.single, contains('phase=locale_load'));
    expect(records.single, contains('errorType=FormatException'));
    expect(lines.join('\n'), isNot(contains('private-canary')));
  });
}

/// A preference file that cannot be decoded, as on a corrupt desktop store.
final class _UnreadablePreferences extends InMemorySharedPreferencesStore {
  _UnreadablePreferences() : super.empty();

  @override
  Future<Map<String, Object>> getAllWithParameters(
    GetAllParameters parameters,
  ) async => throw const FormatException('private-canary');
}
