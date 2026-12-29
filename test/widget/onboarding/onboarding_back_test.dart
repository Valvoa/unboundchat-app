// SPDX-License-Identifier: MIT
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/features/byoc/data/byoc_setup_providers.dart';
import 'package:unboundchat/features/byoc/data/byoc_release_pins.dart';
import 'package:unboundchat/features/e2e/application/manual_pairing_controller.dart';
import 'package:unboundchat/features/e2e/data/manual_pairing_provider.dart';
import 'package:unboundchat/features/settings/presentation/screens/api_key_setup_screen.dart';
import 'package:unboundchat/services/byoc/boot_admission_providers.dart';
import 'package:unboundchat/services/byoc/byoc_models.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/option_card.dart';
import 'package:unboundchat/features/e2e/presentation/pairing_page.dart';
import 'package:unboundchat/features/onboarding/presentation/screens/onboarding_screen.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';
import '../../unit/features/byoc/fixtures.dart';

void main() {
  for (final back in ['system', 'predictive', 'escape']) {
    for (final destination in ['pairing', 'existing', 'api_key']) {
      testWidgets(
        '$back Back returns from $destination in the startup router shell',
        (tester) async {
          tester.view.physicalSize = const Size(412, 892);
          tester.view.devicePixelRatio = 1;
          addTearDown(tester.view.reset);
          debugDefaultTargetPlatformOverride = back == 'escape'
              ? TargetPlatform.linux
              : TargetPlatform.android;
          addTearDown(() => debugDefaultTargetPlatformOverride = null);
          final logs = <String>[];
          AppLogger.instance.installSessionSink(logs.add);
          addTearDown(AppLogger.instance.clearSessionSink);
          final setup = SetupFixture().controller();
          addTearDown(setup.dispose);
          final manual = ManualPairingController(
            mailboxUrl: 'wss://mailbox.example/e2e/v1',
            ownerForOperation: (_) =>
                throw const ByocException(ByocFailure.invalidToken),
            mailbox: (_, _, _, _) async => {},
            onPaired: (_) async {},
          );
          addTearDown(manual.dispose);
          await initTestPreferences(values: {'app_locale': 'en'});
          final (:overrides, :db) = createTestOverrides(
            onboardingCompleted: false,
          );
          addTearDown(db.close);
          var completed = 0;
          var appPopped = false;
          tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            SystemChannels.platform,
            (call) async {
              if (call.method == 'SystemNavigator.pop') appPopped = true;
              return null;
            },
          );
          addTearDown(() {
            tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
              SystemChannels.platform,
              null,
            );
          });
          // HomeShellGate replaces its routed child with onboarding during first run.
          final router = GoRouter(
            routes: [
              ShellRoute(
                builder: (context, state, child) => MediaQuery(
                  data: MediaQuery.of(
                    context,
                  ).copyWith(disableAnimations: true),
                  child: OnboardingScreen(
                    initialPage: 1,
                    onComplete: () => completed++,
                  ),
                ),
                routes: [
                  GoRoute(path: '/', builder: (_, _) => const SizedBox()),
                ],
              ),
            ],
          );
          addTearDown(router.dispose);
          await tester.pumpWidget(
            ProviderScope(
              overrides: [
                ...overrides,
                byocEntryPinsProvider.overrideWithValue(
                  destination == 'pairing' ? null : _pins,
                ),
                guestAdmissionEnabledProvider.overrideWithValue(
                  destination != 'api_key',
                ),
                bootAdmissionKeyAvailableProvider.overrideWith(
                  (_) async => true,
                ),
                manualPairingControllerProvider(null).overrideWithValue(manual),
                byocSetupControllerProvider.overrideWithValue(setup),
              ],
              child: MaterialApp.router(
                routerConfig: router,
                theme: AppTheme.light,
                localizationsDelegates: AppLocalizations.localizationsDelegates,
                supportedLocales: AppLocalizations.supportedLocales,
              ),
            ),
          );
          await tester.pumpAndSettle();
          await tester.tap(
            find.widgetWithText(
              OptionCard,
              destination == 'api_key' ? 'Start chatting' : 'Connect my agent',
            ),
          );
          await tester.pumpAndSettle();
          final page = destination == 'api_key'
              ? find.byType(ApiKeySetupScreen)
              : find.byType(E2ePairingPage);
          expect(page, findsOneWidget);
          Future<void> pressBack() async {
            if (back == 'escape') {
              await tester.sendKeyEvent(LogicalKeyboardKey.escape);
            } else if (back == 'predictive') {
              await _backGesture(
                tester,
                const MethodCall('startBackGesture', {
                  'touchOffset': [5.0, 300.0],
                  'progress': 0.0,
                  'swipeEdge': 0,
                }),
              );
              await _backGesture(tester, const MethodCall('commitBackGesture'));
            } else {
              await tester.binding.handlePopRoute();
            }
            await tester.pumpAndSettle();
          }

          await pressBack();
          await tester.pumpAndSettle();
          expect(page, findsNothing);
          expect(find.text('Start chatting'), findsOneWidget);
          expect(completed, 0);
          expect(appPopped, isFalse);
          expect(logs.join(), contains('event=ui.onboarding_choice.cancelled'));
          expect(
            ProviderScope.containerOf(
              tester.element(find.byType(OnboardingScreen)),
            ).read(onboardingNotifierProvider),
            isFalse,
          );
          debugDefaultTargetPlatformOverride = null;
        },
      );
    }
  }
}

Future<void> _backGesture(WidgetTester tester, MethodCall call) async {
  await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
    'flutter/backgesture',
    const StandardMethodCodec().encodeMethodCall(call),
    (_) {},
  );
}

final _pins = ByocReleasePins(
  connectorVersion: '0.2.8',
  connectorSha256: 'a' * 64,
  hermesCommit: 'b' * 40,
);
