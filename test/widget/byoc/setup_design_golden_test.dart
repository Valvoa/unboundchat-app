// SPDX-License-Identifier: MIT
import 'package:unboundchat/features/chat/domain/engine_ref.dart';
import '../../support/e2e_controller_fixture.dart';
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/features/e2e/application/manual_pairing_controller.dart';
import 'package:unboundchat/features/e2e/application/pairing_controller.dart';
import 'package:unboundchat/features/e2e/presentation/pairing_screen.dart';
import 'package:unboundchat/features/e2e/data/e2e_gateway_providers.dart';
import 'package:unboundchat/services/byoc/provisioning_state.dart';
import 'package:unboundchat/services/byoc/byoc_models.dart';
import 'package:unboundchat/features/onboarding/presentation/screens/onboarding_screen.dart';
import 'package:unboundchat/features/byoc/data/byoc_release_pins.dart';
import 'package:unboundchat/features/byoc/data/byoc_setup_providers.dart';
import 'package:unboundchat/services/byoc/boot_admission_providers.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';
import '../e2e/manual_pairing_test_support.dart';
import '../e2e/manual_pairing_design_capture_test.dart'
    show designManualPairingCommand;
import 'package:unboundchat/features/byoc/domain/byoc_setup.dart';
import 'package:unboundchat/features/byoc/presentation/byoc_setup_screen.dart';
import 'package:unboundchat/features/onboarding/presentation/widgets/onboarding_pages.dart';

import '../../helpers/design_golden_harness.dart';
import '../../unit/features/byoc/fixtures.dart';

void main() {
  setUpAll(loadDesignGoldenFonts);
  for (final locale in ['en', 'ru']) {
    for (final brightness in Brightness.values) {
      for (final desktop in [false, true]) {
        for (final state in [
          'chooser',
          'pair-waiting',
          'pair-expired',
          'pair-failed',
          'token-error',
          'model-error',
          'relay-limit',
          'relay-unavailable',
          'before-create',
          'boot-memory',
          'boot-disk',
          'boot-download',
          'boot-timeout',
          'boot-other',
          'boot-swap',
          'boot-connect',
          'start',
          'start-busy',
        ]) {
          final name =
              '${state}_${locale}_${brightness.name}_${desktop ? '1280' : '360'}';
          testWidgets('approved setup $name', (tester) async {
            final f = SetupFixture();
            if (state.startsWith('boot-')) {
              f.store.state = ProvisioningState(
                plan: ProvisioningPlan(
                  operationId: '0123456789abcdef',
                  provider: ByocProvider.hetzner,
                  location: 'fsn1',
                  serverType: 'compact',
                  image: 'ubuntu-24.04',
                ),
              );
            }
            final c = f.controller();
            addTearDown(c.dispose);
            await c.initialize();
            final start = state.startsWith('start');
            final pair = state.startsWith('pair-');
            final manual = ManualSession(
              ManualPairingWaitingForServer(
                designManualPairingCommand,
                DateTime(2026, 10, 31, 12, 10),
              ),
            );
            final pasteFixture =
                E2eControllerFixture<PairingController, PairingState>(
                  () => PairingController((ref) => PasteActions()),
                );

            addTearDown(manual.dispose);

            if (!start && !pair && state != 'chooser') {
              c.choose(CloudChoice.hetzner);
              if (state == 'token-error') {
                f.cloud.failure = const ByocException(ByocFailure.invalidToken);
                await c.validateToken('fixture-token', remember: false);
              } else {
                await c.validateToken('fixture-token', remember: false);
                if (state != 'model-error') await chooseFixtureModel(c);
              }
              if (state == 'model-error') {
                c.failure = SetupProblem.stoppedBeforeCreate;
              } else if (state.startsWith('boot-')) {
                // An authenticated backend report is a separate producer. Here
                // the actual screen consumes the allowlisted UI projection.
                f.reachability.wait = () async =>
                    throw StateError('fixture wait');
                await c.confirmCreate(confirmed: true);
                c.failure = SetupProblem.bootstrap;
                c.bootstrapFailure = SetupBootstrapFailure(
                  state == 'boot-swap'
                      ? 'swap'
                      : state == 'boot-connect'
                      ? 'gateway_enrollment'
                      : state == 'boot-other'
                      ? 'unknown'
                      : 'install',
                  switch (state) {
                    'boot-memory' => 'out_of_memory',
                    'boot-disk' => 'disk_full',
                    'boot-timeout' => 'timed_out',
                    'boot-other' => 'unknown',
                    _ => 'download_failed',
                  },
                );
              } else if (state != 'token-error') {
                c.failure = switch (state) {
                  'relay-limit' => SetupProblem.relayLimit,
                  'relay-unavailable' => SetupProblem.relayUnavailable,
                  _ => SetupProblem.stoppedBeforeCreate,
                };
              }
            }
            tester.view.physicalSize = Size(desktop ? 1280 : 360, 800);
            tester.view.devicePixelRatio = 1;
            addTearDown(tester.view.reset);
            final factor = desktop
                ? DesignGoldenFormFactor.desktop
                : DesignGoldenFormFactor.mobile;
            PlatformUI.debugIsDesktopOverride = desktop;
            await initTestPreferences(values: {'app_locale': locale});
            final (:overrides, :db) = createTestOverrides(
              onboardingCompleted: false,
            );
            addTearDown(db.close);
            final pairingRead = Completer<Map<String, dynamic>>();
            BuildContext? routeContext;
            final screen = pair
                ? pasteFixture.scope(
                    PairingScreen(
                      controllerProvider: pasteFixture.provider,
                      manualController: manual,
                      now: () => DateTime(2026, 10, 31, 12),
                    ),
                  )
                : start
                ? OnboardingScreen(initialPage: 1, onComplete: () {})
                : ByocSetupScreen(controller: c, onConversations: () {});
            await pumpDesignGolden(
              tester,
              brightness: brightness,
              formFactor: factor,
              locale: Locale(locale),
              overrides: [
                ...overrides,
                hermesE2eGatewaysProvider.overrideWith(
                  (_) => pairingRead.future,
                ),
                guestAdmissionEnabledProvider.overrideWithValue(true),
                bootAdmissionKeyAvailableProvider.overrideWithValue(
                  const AsyncData(true),
                ),
                byocEntryPinsProvider.overrideWithValue(
                  ByocReleasePins.current,
                ),
              ],
              home: start
                  ? screen
                  : Builder(
                      builder: (context) {
                        routeContext = context;
                        return const SizedBox.shrink();
                      },
                    ),
            );
            if (!start) {
              // Setup is pushed over onboarding/settings in production. Keep
              // that route history so the real header includes its Back action.
              unawaited(
                Navigator.of(routeContext!).push<void>(
                  PageRouteBuilder(
                    transitionDuration: Duration.zero,
                    reverseTransitionDuration: Duration.zero,
                    pageBuilder: (_, _, _) => screen,
                  ),
                ),
              );
              for (var frame = 0; frame < 4; frame++) {
                await tester.pump(const Duration(milliseconds: 1));
              }
            }
            if (state == 'start-busy') {
              // A successful navigation is awaiting the verified-store read.
              // The actual first-run page remains visible in its routing state.
              final page = find.byType(OnboardingPage).last;
              tester.widget<OnboardingPage>(page).onConnect!();
              Navigator.of(
                tester.element(page),
              ).pop(const HermesEngine(gatewayId: 'representative-binding'));
              await tester.pump();
              await tester.pump();
            }
            if (state == 'pair-expired' || state == 'pair-failed') {
              manual.show(
                state == 'pair-expired'
                    ? const ManualPairingExpired()
                    : const ManualPairingFailed('byoc_unknown'),
              );
              await tester.pump();
            }
            if (state.contains('limit') ||
                state.contains('unavailable') ||
                state == 'before-create') {
              await tester.ensureVisible(
                find.byKey(const ValueKey('byoc-confirm-create')),
              );
              await tester.pump();
            }
            if (state == 'model-error') {
              await tester.ensureVisible(
                find.byKey(const ValueKey('byoc-model-continue')),
              );
              await tester.pump();
            }
            expect(tester.takeException(), isNull);
            await expectLater(
              find.byType(Scaffold).first,
              matchesGoldenFile('goldens/setup_$name.png'),
            );
            pairingRead.complete({});
            await tester.pump();
          });
        }
      }
    }
  }
}
