// SPDX-License-Identifier: MIT
import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/features/byoc/data/byoc_release_pins.dart';
import 'package:unboundchat/features/byoc/data/byoc_setup_providers.dart';
import 'package:unboundchat/services/byoc/boot_admission_providers.dart';
import 'package:unboundchat/services/e2e/device_key_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/locale_provider.dart';
import 'package:unboundchat/core/config/spacing.dart';
import 'package:unboundchat/features/onboarding/presentation/screens/onboarding_screen.dart';
import 'package:unboundchat/features/onboarding/presentation/widgets/onboarding_admission_notice.dart';
import 'package:unboundchat/features/onboarding/presentation/widgets/onboarding_pages.dart';
import 'package:unboundchat/features/e2e/data/add_code_availability_provider.dart';
import 'package:unboundchat/features/settings/presentation/widgets/settings_row.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/option_card.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/open_rail_golden_harness.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';

void main() {
  setUpAll(loadDesignGoldenFonts);

  for (final brightness in Brightness.values) {
    for (final formFactor in DesignGoldenFormFactor.values) {
      testWidgets(
        '${brightness.name} ${formFactor.name} onboarding welcome golden',
        (tester) async {
          prepareDesignGoldenViewport(tester, formFactor);
          await initTestPreferences(values: {'app_locale': 'en'});
          final (:overrides, :db) = createTestOverrides(
            onboardingCompleted: false,
          );
          addTearDown(db.close);

          await pumpDesignGolden(
            tester,
            brightness: brightness,
            formFactor: formFactor,
            overrides: overrides,
            tickerModeEnabled: true,
            home: const OnboardingScreen(onComplete: _noop),
          );

          final root = find.byType(OnboardingScreen);
          expect(root, findsOneWidget);
          expect(find.text('Continue'), findsOneWidget);
          await expectLater(
            root,
            matchesGoldenFile(
              'goldens/onboarding_welcome_${brightness.name}_${formFactor.name}.png',
            ),
          );
        },
      );
    }
  }

  for (final kind in [OnboardingPageKind.language, OnboardingPageKind.start]) {
    for (final freeTier
        in kind == OnboardingPageKind.start ? [false, true] : [true]) {
      for (final brightness in Brightness.values) {
        for (final formFactor in DesignGoldenFormFactor.values) {
          testWidgets(
            '${kind.name} ${brightness.name} ${formFactor.name} freeTier=$freeTier golden',
            (tester) async {
              prepareDesignGoldenViewport(tester, formFactor);
              await initTestPreferences(values: {'app_locale': 'en'});
              final (:overrides, :db) = createTestOverrides(
                onboardingCompleted: false,
              );
              addTearDown(db.close);
              final extraOverrides = kind == OnboardingPageKind.language
                  ? [
                      localeProvider.overrideWith(
                        _UnsupportedLocaleNotifier.new,
                      ),
                    ]
                  : [];
              await pumpDesignGolden(
                tester,
                brightness: brightness,
                formFactor: formFactor,
                overrides: [
                  ...overrides,
                  ...extraOverrides,
                  // This specimen represents admitted Guest setup, independent of
                  // the production rollout flag or platform secure storage.
                  guestAdmissionEnabledProvider.overrideWithValue(true),
                  bootAdmissionKeyAvailableProvider.overrideWithValue(
                    const AsyncData(true),
                  ),
                  if (kind == OnboardingPageKind.start)
                    byocEntryPinsProvider.overrideWithValue(_pins),
                ],
                home: OnboardingScreen(
                  onComplete: _noop,
                  initialPage: kind == OnboardingPageKind.language ? 0 : 1,
                  debugServerFreeTierEnabled: freeTier,
                ),
              );
              await expectLater(
                find.byType(OnboardingScreen),
                matchesGoldenFile(
                  'goldens/onboarding_${kind.name}_${formFactor.name}_${brightness.name}${kind == OnboardingPageKind.start ? (freeTier ? '_free' : '_key') : ''}.png',
                ),
              );
            },
          );
        }
      }
    }
  }
  testWidgets('start Apple mobile light golden', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    prepareDesignGoldenViewport(tester, DesignGoldenFormFactor.mobile);
    await initTestPreferences(values: {'app_locale': 'en'});
    final (:overrides, :db) = createTestOverrides(onboardingCompleted: false);
    addTearDown(db.close);
    await pumpDesignGolden(
      tester,
      brightness: Brightness.light,
      formFactor: DesignGoldenFormFactor.mobile,
      overrides: [
        ...overrides,
        byocEntryPinsProvider.overrideWithValue(_pins),
        guestAdmissionEnabledProvider.overrideWithValue(true),
        bootAdmissionKeyAvailableProvider.overrideWithValue(
          const AsyncData(true),
        ),
      ],
      home: const OnboardingScreen(initialPage: 1, onComplete: _noop),
    );
    await expectLater(
      find.byType(OnboardingScreen),
      matchesGoldenFile('goldens/onboarding_start_apple_mobile_light.png'),
    );
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets(
    'start Russian iOS 412-pixel dark golden',
    (tester) async {
      tester.view.physicalSize = const Size(824, 1830);
      tester.view.devicePixelRatio = 2;
      addTearDown(tester.view.reset);
      await initTestPreferences(values: {'app_locale': 'ru'});
      final (:overrides, :db) = createTestOverrides(onboardingCompleted: false);
      addTearDown(db.close);

      await pumpDesignGolden(
        tester,
        brightness: Brightness.dark,
        formFactor: DesignGoldenFormFactor.mobile,
        locale: const Locale('ru'),
        overrides: overrides,
        home: const OnboardingScreen(
          initialPage: 1,
          debugServerFreeTierEnabled: false,
          onComplete: _noop,
        ),
      );
      await expectLater(
        find.byType(OnboardingScreen),
        matchesGoldenFile('goldens/onboarding_start_ios_ru_412_dark.png'),
      );
    },
    variant: TargetPlatformVariant.only(TargetPlatform.iOS),
  );

  for (final (label, fault) in [
    ('temporary', DeviceKeyReadFailure.readFailed),
    ('structural', DeviceKeyReadFailure.recordInvalid),
  ]) {
    for (final (formFactor, brightness) in const [
      (DesignGoldenFormFactor.mobile, Brightness.light),
      (DesignGoldenFormFactor.mobile, Brightness.dark),
      (DesignGoldenFormFactor.desktop, Brightness.light),
    ]) {
      testWidgets('start $label ${formFactor.name} ${brightness.name} golden', (
        tester,
      ) async {
        debugDefaultTargetPlatformOverride =
            fault == DeviceKeyReadFailure.readFailed
            ? (formFactor.isDesktop ? TargetPlatform.macOS : TargetPlatform.iOS)
            : (formFactor.isDesktop
                  ? TargetPlatform.linux
                  : TargetPlatform.android);
        try {
          prepareDesignGoldenViewport(tester, formFactor);
          await initTestPreferences(values: {'app_locale': 'en'});
          final (:overrides, :db) = createTestOverrides(
            onboardingCompleted: false,
          );
          addTearDown(db.close);
          await pumpDesignGolden(
            tester,
            brightness: brightness,
            formFactor: formFactor,
            overrides: [
              ...overrides,
              guestAdmissionEnabledProvider.overrideWithValue(true),
              bootAdmissionKeyAvailableProvider.overrideWithValue(
                AsyncError<bool>(
                  DeviceKeyStoreException(fault),
                  StackTrace.empty,
                ),
              ),
              addCodeAvailabilityProvider.overrideWith(
                (ref, binding) async => true,
              ),
            ],
            home: const OnboardingScreen(initialPage: 1, onComplete: _noop),
          );
          expect(find.byType(OnboardingAdmissionNotice), findsOneWidget);
          await expectLater(
            find.byType(OnboardingScreen),
            matchesGoldenFile(
              'goldens/onboarding_start_${label}_${formFactor.name}_${brightness.name}.png',
            ),
          );
        } finally {
          debugDefaultTargetPlatformOverride = null;
        }
      });
    }
  }

  testWidgets('start temporary Arabic mobile light golden', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    try {
      await initTestPreferences(values: {'app_locale': 'ar'});
      final (:overrides, :db) = createTestOverrides(onboardingCompleted: false);
      addTearDown(db.close);
      await pumpOpenRailGolden(
        tester,
        brightness: Brightness.light,
        locale: const Locale('ar'),
        textDirection: TextDirection.rtl,
        overrides: [
          ...overrides,
          guestAdmissionEnabledProvider.overrideWithValue(true),
          bootAdmissionKeyAvailableProvider.overrideWithValue(
            AsyncError<bool>(
              DeviceKeyStoreException(DeviceKeyReadFailure.readFailed),
              StackTrace.empty,
            ),
          ),
          addCodeAvailabilityProvider.overrideWith(
            (ref, binding) async => true,
          ),
        ],
        home: const OnboardingScreen(initialPage: 1, onComplete: _noop),
      );
      final banner = find.byType(OnboardingAdmissionNotice);
      expect(banner, findsOneWidget);
      expect(Directionality.of(tester.element(banner)), TextDirection.rtl);
      expect(
        find.text('تعذّرت قراءة مفتاح الأمان لهذا الجهاز'),
        findsOneWidget,
      );
      await expectLater(
        find.byType(OnboardingScreen),
        matchesGoldenFile(
          'goldens/onboarding_start_temporary_mobile_light_ar.png',
        ),
      );
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });

  // chatapp-uzfu6: desktop platforms draw a vertical scrollbar at the end
  // edge of the 440 px copy column. The cards must keep a clear AppSpacing.m
  // gap before the bar, and their end edge must still line up with "Back".
  const desktopPlatforms = TargetPlatformVariant({
    TargetPlatform.windows,
    TargetPlatform.linux,
    TargetPlatform.macOS,
  });
  for (final viewport in const [Size(1270, 710), Size(1270, 560)]) {
    final label = '${viewport.width.toInt()}x${viewport.height.toInt()}';
    testWidgets(
      'start choices keep a gap before the scrollbar at $label',
      (tester) async {
        await _pumpDesktopStart(tester, viewport);
        final scrollable = _startScrollable();
        final viewRight = tester.getRect(scrollable).right;
        final theme = Theme.of(tester.element(scrollable)).scrollbarTheme;
        final barLeft =
            viewRight -
            (theme.crossAxisMargin ?? 2) -
            theme.thickness!.resolve(const {})!;
        final backRight = tester
            .getRect(find.widgetWithText(TextButton, 'Back'))
            .right;
        final position = tester.state<ScrollableState>(scrollable).position;
        for (final offset in [0.0, position.maxScrollExtent]) {
          position.jumpTo(offset);
          await tester.pump();
          final cards = find.descendant(
            of: scrollable,
            matching: find.byWidgetPredicate(
              (widget) =>
                  widget is OptionCard ||
                  widget is SettingsRow ||
                  widget is TextButton,
            ),
          );
          // Apple builds withhold the chat choices (and the API-key link).
          expect(
            cards,
            findsNWidgets(
              defaultTargetPlatform == TargetPlatform.macOS ? 2 : 4,
            ),
          );
          var widestRight = double.negativeInfinity;
          for (final card in cards.evaluate()) {
            final right = tester.getRect(find.byWidget(card.widget)).right;
            expect(right, lessThanOrEqualTo(barLeft - AppSpacing.m));
            widestRight = math.max(widestRight, right);
          }
          // The full-width choice cards end exactly where "Back" ends.
          expect(widestRight, moreOrLessEquals(backRight));
        }
      },
      variant: desktopPlatforms,
    );
  }

  for (final viewport in const [Size(1270, 710), Size(1270, 560)]) {
    final label = '${viewport.width.toInt()}x${viewport.height.toInt()}';
    for (final brightness in Brightness.values) {
      final theme = brightness.name;
      for (final edge in const ['top', 'bottom']) {
        testWidgets(
          'start windows $label scrolled to $edge $theme golden',
          (tester) async {
            await _pumpDesktopStart(tester, viewport, brightness: brightness);
            if (edge == 'bottom') {
              final position = tester
                  .state<ScrollableState>(_startScrollable())
                  .position;
              position.jumpTo(position.maxScrollExtent);
              await tester.pump(const Duration(seconds: 1));
            }
            await expectLater(
              find.byType(OnboardingScreen),
              matchesGoldenFile(
                'goldens/onboarding_start_windows_${label}_${edge}_$theme.png',
              ),
            );
          },
          variant: TargetPlatformVariant.only(TargetPlatform.windows),
        );
      }
      // The bar while its thumb is held and dragged part-way down. At
      // 1270x710 the copy fits, so that page has no bar to drag.
      if (viewport.height > 600) continue;
      testWidgets(
        'start windows $label dragging the scrollbar $theme golden',
        (tester) async {
          await _pumpDesktopStart(tester, viewport, brightness: brightness);
          final scrollable = _startScrollable();
          final view = tester.getRect(scrollable);
          final position = tester.state<ScrollableState>(scrollable).position;
          final gesture = await tester.startGesture(
            Offset(view.right - 6, view.top + 8),
            kind: PointerDeviceKind.mouse,
          );
          addTearDown(gesture.removePointer);
          await tester.pump(const Duration(milliseconds: 100));
          await gesture.moveBy(const Offset(0, 4));
          await tester.pump();
          await gesture.moveBy(const Offset(0, 12));
          await tester.pump(const Duration(milliseconds: 300));
          expect(position.pixels, greaterThan(0));
          expect(position.pixels, lessThan(position.maxScrollExtent));
          await expectLater(
            find.byType(OnboardingScreen),
            matchesGoldenFile(
              'goldens/onboarding_start_windows_${label}_dragging_$theme.png',
            ),
          );
          await gesture.up();
          await tester.pump(const Duration(seconds: 1));
        },
        variant: TargetPlatformVariant.only(TargetPlatform.windows),
      );
    }
  }

  testWidgets('welcome rtl phone golden', (tester) async {
    prepareDesignGoldenViewport(tester, DesignGoldenFormFactor.mobile);
    await initTestPreferences(values: {'app_locale': 'en'});
    final (:overrides, :db) = createTestOverrides(onboardingCompleted: false);
    addTearDown(db.close);
    await pumpDesignGolden(
      tester,
      brightness: Brightness.light,
      formFactor: DesignGoldenFormFactor.mobile,
      overrides: overrides,
      home: const Directionality(
        textDirection: TextDirection.rtl,
        child: OnboardingScreen(onComplete: _noop),
      ),
    );
    await expectLater(
      find.byType(OnboardingScreen),
      matchesGoldenFile('goldens/onboarding_welcome_rtl_phone.png'),
    );
  });
}

void _noop() {}

/// The vertical scrollable of the 02/02 start page (not the outer PageView).
Finder _startScrollable() => find
    .descendant(
      of: find.byWidgetPredicate(
        (widget) =>
            widget is OnboardingPage && widget.kind == OnboardingPageKind.start,
      ),
      matching: find.byWidgetPredicate(
        (widget) => widget is Scrollable && widget.axis == Axis.vertical,
      ),
    )
    .first;

/// The 02/02 start page with every option offered, at a desktop window size.
Future<void> _pumpDesktopStart(
  WidgetTester tester,
  Size viewport, {
  Brightness brightness = Brightness.light,
}) async {
  tester.view.physicalSize = viewport * 2;
  tester.view.devicePixelRatio = 2;
  addTearDown(tester.view.reset);
  await initTestPreferences(values: {'app_locale': 'en'});
  final (:overrides, :db) = createTestOverrides(onboardingCompleted: false);
  addTearDown(db.close);
  await pumpDesignGolden(
    tester,
    brightness: brightness,
    formFactor: DesignGoldenFormFactor.desktop,
    overrides: [
      ...overrides,
      guestAdmissionEnabledProvider.overrideWithValue(true),
      bootAdmissionKeyAvailableProvider.overrideWithValue(
        const AsyncData(true),
      ),
      byocEntryPinsProvider.overrideWithValue(_pins),
      // The owner's build offers all four choices, including the add-code row.
      addCodeAvailabilityProvider.overrideWith((ref, binding) async => true),
    ],
    // The desktop scrollbar fades in on a ticker; let it reach full opacity.
    tickerModeEnabled: true,
    home: const OnboardingScreen(
      onComplete: _noop,
      initialPage: 1,
      debugServerFreeTierEnabled: true,
    ),
  );
  await tester.pump(const Duration(seconds: 1));
}

class _UnsupportedLocaleNotifier extends LocaleNotifier {
  @override
  bool isSystemLocaleSupported() => false;
}

final _pins = ByocReleasePins(
  connectorVersion: '0.2.8',
  connectorSha256: List.filled(64, 'a').join(),
  hermesCommit: List.filled(40, 'b').join(),
);
