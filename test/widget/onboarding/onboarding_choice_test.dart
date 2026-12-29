// SPDX-License-Identifier: MIT
import '../settings/api_key_route_fixtures.dart';
import 'package:unboundchat/features/settings/presentation/providers/api_key_provider.dart';
import 'package:unboundchat/services/storage/secure_storage_provider.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';
import 'package:unboundchat/shared/providers/connectivity_provider.dart';
import 'package:unboundchat/features/chat/domain/engine_ref.dart';
import 'package:unboundchat/features/agent/data/providers/agent_engagement_provider.dart';
import 'dart:async';
import 'dart:ui' show Tristate;

import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/byoc/boot_admission.dart';
import 'package:unboundchat/services/byoc/boot_admission_providers.dart';
import 'package:unboundchat/services/byoc/byoc_models.dart';
import 'package:unboundchat/services/hermes/hermes_relay_providers.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_gateway_store.dart';
import 'package:unboundchat/features/e2e/application/manual_pairing_controller.dart';
import 'package:unboundchat/features/e2e/data/manual_pairing_provider.dart';
import 'manual_pairing_fixture.dart';
import 'package:unboundchat/core/config/locale_provider.dart';
import 'package:unboundchat/features/onboarding/presentation/widgets/onboarding_pages.dart';
import 'package:unboundchat/core/config/app_icons.dart';
import 'package:unboundchat/features/byoc/data/byoc_setup_controller.dart';
import 'package:unboundchat/features/settings/presentation/screens/api_key_setup_screen.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/features/byoc/data/agent_setup_policy.dart';
import 'package:unboundchat/features/byoc/data/byoc_release_pins.dart';
import 'package:unboundchat/features/byoc/data/byoc_setup_providers.dart';
import 'package:unboundchat/features/byoc/presentation/byoc_setup_screen.dart';
import 'package:unboundchat/features/e2e/data/e2e_gateway_providers.dart';
import 'package:unboundchat/features/e2e/presentation/pairing_page.dart';
import 'package:unboundchat/features/hermes/presentation/widgets/hermes_command_block.dart';
import 'package:unboundchat/features/onboarding/presentation/screens/onboarding_screen.dart';
import 'package:unboundchat/features/onboarding/presentation/widgets/onboarding_admission_notice.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/e2e/device_key_store.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/cta_button.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/option_card.dart';
import 'package:unboundchat/features/e2e/application/add_code_controller.dart';
import 'package:unboundchat/features/e2e/data/add_code_provider.dart';
import 'package:unboundchat/features/e2e/data/add_code_availability_provider.dart';
import 'package:unboundchat/features/e2e/presentation/add_code_page.dart';
import '../../support/add_code_actions.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';
import '../../unit/features/byoc/fixtures.dart';

void main() {
  late List<String> logs;
  late List<String> choices;
  var completed = 0;
  var paired = <String, dynamic>{};
  late ByocSetupController controller;
  Completer<Map<String, dynamic>>? pairingRead;
  final pins = ByocReleasePins(
    connectorVersion: '0.2.8',
    connectorSha256: List.filled(64, 'a').join(),
    hermesCommit: List.filled(40, 'b').join(),
  );
  setUp(() async {
    await initTestPreferences(values: {'app_locale': 'en'});
    completed = 0;
    paired = {};
    pairingRead = null;
    logs = [];
    choices = [];
    AppLogger.instance.installSessionSink(logs.add);
  });
  tearDown(AppLogger.instance.clearSessionSink);

  Future<void> pump(
    WidgetTester tester, {
    bool? offered = true,
    int page = 1,
    bool pinsAvailable = true,
    bool supported = true,
    bool freeTier = true,
    bool guestEnabled = true,
    bool signedIn = false,
    Completer<bool>? admission,
    Future<bool> Function()? readAdmission,
    BootAdmission? bootAdmission,
    ManualPairingController? manual,
    AddCodeController? addCode,
    RouteKeyFixture? keys,
  }) async {
    tester.view.physicalSize = const Size(412, 892);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final (:overrides, :db) = createTestOverrides(onboardingCompleted: false);
    addTearDown(db.close);
    controller = SetupFixture().controller();
    addTearDown(controller.dispose);

    final manualController =
        manual ??
        ManualPairingController(
          mailboxUrl: 'wss://mailbox.example/e2e/v1',
          ownerForOperation: (_) =>
              throw const ByocException(ByocFailure.invalidToken),
          mailbox: (_, _, _, _) async => {},
          onPaired: (_) async {},
        );
    if (manual == null) addTearDown(manualController.dispose);
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          ...overrides.where(
            (override) =>
                keys == null ||
                (override.origin != secureStorageProvider &&
                    override.origin != isSyncReadyProvider),
          ),
          if (keys != null) ...[
            apiKeyRepositoryProvider.overrideWithValue(keys.repository),
            secureStorageProvider.overrideWithValue(keys.storage),
            isSyncReadyProvider.overrideWithValue(false),
            networkStatusProvider.overrideWithValue(NetworkStatus.online),
          ],
          onboardingChoiceAnalyticsProvider.overrideWithValue(choices.add),
          if (addCode != null) ...[
            addCodeAvailabilityProvider.overrideWith(
              (ref, binding) async => true,
            ),
            addCodeControllerProvider.overrideWith2((binding) => addCode),
          ],
          if (signedIn)
            localDataIdentityProvider.overrideWith(_SignedInIdentity.new),
          guestAdmissionEnabledProvider.overrideWithValue(guestEnabled),
          if (bootAdmission == null)
            bootAdmissionKeyAvailableProvider.overrideWith(
              (_) =>
                  readAdmission?.call() ??
                  admission?.future ??
                  Future.value(true),
            )
          else ...[
            bootAdmissionProvider.overrideWithValue(bootAdmission),
            hermesRelayBaseUriProvider.overrideWithValue(bootAdmission.origin),
            if (addCode == null)
              addCodeAvailabilityProvider.overrideWith((_, _) async => false),
          ],
          if (!supported) localeProvider.overrideWith(_UnsupportedLocale.new),
          if (offered != null)
            agentSetupOfferedProvider.overrideWithValue(offered),
          if (admission == null)
            byocEntryPinsProvider.overrideWithValue(pinsAvailable ? pins : null)
          else ...[
            byocReleasePinsProvider.overrideWithValue(pins),
            hermesRelayBaseUriProvider.overrideWithValue(
              Uri.parse('https://mailbox.example'),
            ),
          ],
          manualPairingControllerProvider(
            null,
          ).overrideWithValue(manualController),
          byocSetupControllerProvider.overrideWith((_) {
            return controller;
          }),
          hermesE2eGatewaysProvider.overrideWith(
            (_) async =>
                pairingRead == null ? paired : await pairingRead!.future,
          ),
        ],
        child: Builder(
          builder: (context) => MediaQuery(
            data: MediaQuery.of(context).copyWith(disableAnimations: true),
            child: OnboardingScreen(
              initialPage: page,
              debugServerFreeTierEnabled: freeTier,
              onComplete: () => completed++,
            ),
          ),
        ),
      ),
    );
    if (admission != null) {
      ProviderScope.containerOf(tester.element(find.byType(OnboardingScreen)))
          .read(localDataPartitionAccessProvider.notifier)
          .setAccess(LocalDataPartitionAccess.ready);
    }
    await tester.pumpAndSettle();
  }

  Finder getCta() => find.widgetWithText(OptionCard, 'Connect my agent');

  for (final delete in [true, false]) {
    testWidgets(
      'real API key ${delete ? 'deletion stays incomplete' : 'validated save completes onboarding'}',
      (tester) async {
        final keys = RouteKeyFixture(timesOut: delete);
        await pump(tester, keys: keys);
        final link = find.text('I already have an API key');
        await tester.ensureVisible(link);
        await tester.tap(link);
        await tester.pumpAndSettle();
        await tester.enterText(find.byType(TextField), 'synthetic-route-key');
        await tester.tap(find.text('Save & Validate'));
        await tester.pumpAndSettle();
        if (delete) {
          expect(find.text('Key saved. Not yet verified.'), findsWidgets);
          expect(completed, 0);
          await deleteRouteKey(tester);
          expect(keys.saved, isNull);
        }
        expect(
          completed,
          delete ? 0 : 1,
          reason: 'Deletion must not complete onboarding',
        );
        final container = ProviderScope.containerOf(
          tester.element(find.byType(OnboardingScreen)),
        );
        expect(container.read(onboardingNotifierProvider), !delete);
        expect(
          logs,
          contains(
            allOf(
              contains(
                delete
                    ? 'event=ui.onboarding_choice.cancelled'
                    : 'event=ui.onboarding_choice.ok',
              ),
              contains('choice=api_key'),
            ),
          ),
        );
      },
    );
  }

  testWidgets('free Start chatting is first and completes onboarding', (
    tester,
  ) async {
    await pump(tester);
    final cards = tester
        .widgetList<OptionCard>(find.byType(OptionCard))
        .toList();
    expect(cards.map((card) => card.title), [
      'Start chatting',
      'Connect my agent',
    ]);
    expect(
      cards.first.description,
      'A few free messages to try. Add your own key any time.',
    );
    expect(find.text('I already have an API key'), findsOneWidget);
    expect(find.text('Set up a server for me'), findsNothing);
    await tester.tap(find.widgetWithText(OptionCard, 'Start chatting'));
    await tester.pumpAndSettle();
    expect(completed, 1);
    expect(choices, ['chat']);
    expect(
      logs,
      contains(
        allOf(
          contains('event=ui.onboarding_choice.ok'),
          contains('choice=start_chat'),
        ),
      ),
    );
  });

  for (final success in [false, true]) {
    testWidgets('key-only Start chatting routes and success=$success', (
      tester,
    ) async {
      await pump(tester, freeTier: false);
      final card = tester.widget<OptionCard>(find.byType(OptionCard).first);
      expect(card.title, 'Start chatting');
      expect(
        card.description,
        'Use your own API key from OpenRouter, OpenAI or Google.',
      );
      expect(find.text('I already have an API key'), findsNothing);
      expect(find.text('Set up a server for me'), findsNothing);
      await tester.tap(find.byType(OptionCard).first);
      await tester.pumpAndSettle();
      expect(find.byType(ApiKeySetupScreen), findsOneWidget);
      Navigator.of(tester.element(find.byType(ApiKeySetupScreen))).pop(success);
      await tester.pumpAndSettle();
      expect(completed, success ? 1 : 0);
      expect(
        logs,
        contains(
          allOf(
            contains(
              success
                  ? 'event=ui.onboarding_choice.ok'
                  : 'event=ui.onboarding_choice.cancelled',
            ),
            contains('choice=api_key'),
          ),
        ),
      );
    });
  }

  testWidgets('verified add-code pairing completes onboarding', (tester) async {
    final actions = TestAddCodeActions();
    final addCode = AddCodeController((ref) => actions);

    await pump(tester, addCode: addCode);
    final row = find.text('Connect an agent you use on another device');
    await tester.ensureVisible(row);
    await tester.tap(row);
    await tester.pumpAndSettle();
    expect(find.byType(AddCodePage), findsOneWidget);
    expect(
      tester.widget<AddCodePage>(find.byType(AddCodePage)).onPaired,
      isNotNull,
    );
    expect(completed, 0);
    actions.view = const AddCodeView(AddCodePhase.added);
    actions.onChanged();
    await tester.pumpAndSettle();
    expect(find.byType(AddCodePage), findsNothing);
    expect(completed, 1, reason: logs.join('\n'));
    expect(
      logs,
      contains(
        allOf(
          contains('event=ui.onboarding_choice.ok'),
          contains('choice=agent_add_code'),
        ),
      ),
    );
  });

  testWidgets('signed-out Guest off offers only the API-key path', (
    tester,
  ) async {
    await pump(tester, guestEnabled: false, pinsAvailable: false);
    expect(find.byType(OptionCard), findsOneWidget);
    expect(find.byType(CtaButton), findsNothing);
    expect(find.text('I already have an API key'), findsNothing);
    expect(
      logs.where((line) => line.contains('event=ui.onboarding_start.observed')),
      [
        allOf(
          contains('manualOffered=false'),
          contains('freeChatOffered=false'),
          contains('chatOffered=true'),
          contains('reason=guest_disabled'),
        ),
      ],
    );
  });

  testWidgets('signed-in users can connect while Guest admission is off', (
    tester,
  ) async {
    await pump(tester, guestEnabled: false, signedIn: true);
    expect(find.byType(OptionCard), findsNWidgets(2));
    expect(find.byType(CtaButton), findsNothing);
    expect(logs.join(), contains('reason=signed_in'));
  });

  testWidgets(
    'start opens pairing directly without a selected card or duplicate CTA',
    (tester) async {
      await pump(tester);
      expect(find.byType(OptionCard), findsNWidgets(2));
      expect(
        tester.widget<OptionCard>(find.byType(OptionCard).first).selected,
        isFalse,
      );
      expect(find.byType(CtaButton), findsNothing);
      await tester.tap(getCta());
      await tester.pumpAndSettle();
      expect(find.byType(E2ePairingPage), findsOneWidget);
      expect(find.byType(HermesCommandBlock), findsOneWidget);
      expect(find.byKey(const ValueKey('byoc-choose-hetzner')), findsNothing);
      Navigator.of(tester.element(find.byType(E2ePairingPage))).pop();
      await tester.pumpAndSettle();
      expect(completed, 0);
    },
  );

  for (final platform in [TargetPlatform.iOS, TargetPlatform.macOS]) {
    testWidgets('Apple $platform offers only connect and opens pairing', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = platform;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      await pump(tester, offered: null);
      expect(find.text('I already have an API key'), findsNothing);
      expect(find.text('Set up a server for me'), findsNothing);
      expect(find.byType(OptionCard), findsOneWidget);
      expect(find.byType(CtaButton), findsNothing);
      expect(tester.widget<OptionCard>(getCta()).title, 'Connect my agent');
      expect(find.text('Skip'), findsOneWidget);
      expect(find.text('Back'), findsOneWidget);
      expect(find.text('Terms of Service'), findsOneWidget);
      expect(find.text('Privacy Policy'), findsOneWidget);
      expect(
        logs.where(
          (line) => line.contains('event=ui.onboarding_start.observed'),
        ),
        [
          allOf(
            contains('manualOffered=true'),
            contains('freeChatOffered=false'),
            contains('chatOffered=false'),
            contains(
              'platform=${platform == TargetPlatform.iOS ? 'i_os' : 'mac_os'}',
            ),
          ),
        ],
      );
      await tester.tap(getCta());
      await tester.pumpAndSettle();
      expect(find.byType(E2ePairingPage), findsOneWidget);
      expect(find.byType(ApiKeySetupScreen), findsNothing);
      expect(find.byType(ByocSetupScreen), findsNothing);
      expect(find.text('I already have an API key'), findsNothing);
      expect(find.text('Set up a server for me'), findsNothing);
      Navigator.of(tester.element(find.byType(E2ePairingPage))).pop();
      await tester.pumpAndSettle();
      expect(completed, 0);
      debugDefaultTargetPlatformOverride = null;
      expect(
        logs,
        contains(
          allOf(
            contains('event=ui.onboarding_choice.cancelled'),
            contains('choice=agent_pairing'),
            contains('elapsedMs='),
          ),
        ),
      );
    });
  }

  for (final platform in [TargetPlatform.iOS, TargetPlatform.macOS]) {
    testWidgets('Apple $platform retains the chat API-key welcome benefit', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = platform;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      await pump(tester, offered: null, page: 0);
      expect(find.text('Or chat with your own API key'), findsOneWidget);
      await tester.tap(find.text('Continue'));
      await tester.pumpAndSettle();
      expect(find.text('I already have an API key'), findsNothing);
      debugDefaultTargetPlatformOverride = null;
    });
  }

  for (final platform in [
    TargetPlatform.android,
    TargetPlatform.linux,
    TargetPlatform.windows,
  ]) {
    testWidgets('$platform offers chat first, agent pairing and API-key link', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = platform;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      await pump(tester, offered: null);
      expect(find.byType(OptionCard), findsNWidgets(2));
      expect(find.text('Set up a server for me'), findsNothing);
      expect(find.text('I already have an API key'), findsOneWidget);
      expect(find.byType(CtaButton), findsNothing);
      expect(logs.join(), contains('chatOffered=true'));
      debugDefaultTargetPlatformOverride = null;
    });
  }

  testWidgets('back from nested pairing never completes onboarding', (
    tester,
  ) async {
    await pump(tester);
    await tester.tap(getCta());
    await tester.pumpAndSettle();

    Navigator.of(tester.element(find.byType(E2ePairingPage))).pop();
    await tester.pumpAndSettle();
    expect(find.byType(OptionCard), findsNWidgets(2));
    expect(completed, 0);
    expect(logs.join(), contains('event=ui.onboarding_choice.cancelled'));
  });

  testWidgets(
    'back from pairing does not complete for an already paired Guest',
    (tester) async {
      paired = {
        'saved-agent': <String, dynamic>{'routing': 'hosted'},
      };
      await pump(tester, offered: false);
      await tester.tap(getCta());
      await tester.pumpAndSettle();
      Navigator.of(tester.element(find.byType(E2ePairingPage))).pop();
      await tester.pumpAndSettle();
      expect(completed, 0);
      expect(find.byType(OptionCard), findsOneWidget);
      expect(logs.join(), contains('event=ui.onboarding_choice.cancelled'));
    },
  );

  testWidgets('real nested manual pairing completes onboarding', (
    tester,
  ) async {
    final fixture = (await tester.runAsync(manualPairingFixture))!;
    final manual = fixture.controller;
    await pump(tester, manual: manual);
    await tester.tap(getCta());
    await tester.pumpAndSettle();

    await tester.pump(const Duration(milliseconds: 500));
    await tester.runAsync(fixture.pair);
    await tester.pumpAndSettle();
    expect(manual.state, isA<ManualPairingPaired>());
    paired = (await tester.runAsync(
      () => HermesE2eGatewayStore(
        identity: const LocalDataIdentity.guest(),
        requireCurrent: () {},
      ).gateways(),
    ))!;
    await tester.tap(find.text('Start chatting'));
    await tester.pumpAndSettle();
    expect(completed, 1);
    expect(find.byType(ByocSetupScreen), findsNothing);
    expect(find.byType(E2ePairingPage), findsNothing);
    expect(logs.join(), contains('choice=agent_pairing'));
    expect(logs.join(), contains('event=ui.onboarding_choice.ok'));
    expect(
      ProviderScope.containerOf(
        tester.element(find.byType(OnboardingScreen)),
      ).read(onboardingNotifierProvider),
      isTrue,
    );
  });

  testWidgets(
    'admitted signed-out Guest gets a command and completes pairing',
    (tester) async {
      final fixture = (await tester.runAsync(
        () => manualPairingFixture(guestAdmission: true),
      ))!;
      await tester.runAsync(fixture.commandReady);
      await pump(tester, pinsAvailable: false, manual: fixture.controller);
      expect(find.byType(OptionCard), findsNWidgets(2));
      await tester.tap(getCta());
      await tester.pumpAndSettle();
      expect(find.byType(E2ePairingPage), findsOneWidget);
      expect(fixture.controller.state, isA<ManualPairingWaitingForServer>());
      final command = tester
          .widget<HermesCommandBlock>(find.byType(HermesCommandBlock))
          .command;
      expect(command.contains('--pair'), isTrue);
      expect(fixture.guestRequests, ['grant', 'reserve']);
      await tester.runAsync(fixture.pair);
      expect(fixture.controller.state, isA<ManualPairingPaired>());
      paired = (await tester.runAsync(
        () => HermesE2eGatewayStore(
          identity: const LocalDataIdentity.guest(),
          requireCurrent: () {},
        ).gateways(),
      ))!;
      await tester.pumpAndSettle();
      await tester.tap(find.text('Start chatting'));
      await tester.pumpAndSettle();
      expect(completed, 1);
      expect(find.byType(E2ePairingPage), findsNothing);
      expect(logs.join(), contains('reason=guest_ready'));
      expect(logs.join(), contains('event=ui.onboarding_choice.ok'));
      expect(logs.any((line) => line.contains(command)), isFalse);
    },
  );

  for (final available in [true, false]) {
    testWidgets('delayed Guest admission resolves to $available', (
      tester,
    ) async {
      final admission = Completer<bool>();
      await pump(tester, admission: admission);
      expect(find.byType(OptionCard), findsOneWidget);
      expect(find.byType(CtaButton), findsNothing);
      expect(
        logs.where((s) => s.contains('event=ui.onboarding_start.')),
        isEmpty,
      );
      admission.complete(available);
      await tester.pumpAndSettle();
      expect(
        find.byType(OptionCard),
        available ? findsNWidgets(2) : findsOneWidget,
      );
      expect(
        logs.where(
          (s) =>
              s.contains('event=ui.onboarding_start.observed') &&
              s.contains('freeChatOffered=$available'),
        ),
        hasLength(1),
      );
      expect(logs.join(), contains('manualOffered=$available'));
      expect(
        logs.join(),
        contains(
          available ? 'reason=guest_ready' : 'reason=guest_key_unavailable',
        ),
      );
    });
  }

  testWidgets('failed Guest key resolution logs and offers only API-key chat', (
    tester,
  ) async {
    final admission = Completer<bool>();
    await pump(tester, admission: admission);
    admission.completeError(StateError('protected key unavailable'));
    await tester.pump();
    await tester.pump();
    expect(find.byType(OptionCard), findsOneWidget);
    expect(find.byType(CtaButton), findsNothing);
    expect(find.byType(OnboardingAdmissionNotice), findsNothing);
    expect(find.text('Try again'), findsNothing);
    expect(logs.join(), contains('event=ui.onboarding_start.degraded'));
    expect(logs.join(), contains('errorCode=boot_proof_invalid'));
    expect(logs.join(), contains('freeChatOffered=false'));
    expect(logs.join(), contains('reason=guest_key_failed'));
  });

  for (final (fault, code) in [
    (DeviceKeyReadFailure.recordInvalid, AppErrorCode.deviceKeyRecordInvalid),
    (
      DeviceKeyReadFailure.versionUnsupported,
      AppErrorCode.deviceKeyVersionUnsupported,
    ),
  ]) {
    testWidgets('Start explains ${fault.name} without offering Retry', (
      tester,
    ) async {
      final semantics = tester.ensureSemantics();
      await pump(
        tester,
        readAdmission: () async => throw DeviceKeyStoreException(fault),
      );

      final l10n = AppLocalizations.of(
        tester.element(find.byType(OnboardingScreen)),
      )!;
      expect(find.text(l10n.onboardingKeyUnusableTitle), findsOneWidget);
      expect(find.text(l10n.onboardingKeyUnusableBody), findsOneWidget);
      expect(find.byIcon(AppIcons.shieldAlert), findsOneWidget);
      expect(find.text(l10n.startupTryAgain), findsNothing);
      expect(find.byType(OptionCard), findsOneWidget);
      _expectNoticeSemantics(
        tester,
        title: l10n.onboardingKeyUnusableTitle,
        body: l10n.onboardingKeyUnusableBody,
      );
      expect(
        logs.singleWhere(
          (line) => line.contains('event=ui.onboarding_start.degraded'),
        ),
        contains('errorCode=$code'),
      );
      semantics.dispose();
    });
  }

  testWidgets(
    'Start retains a busy Retry, restores focus on failure and shows cards on success',
    (tester) async {
      final semantics = tester.ensureSemantics();
      final failedRetry = Completer<bool>();
      final successfulRetry = Completer<bool>();
      var reads = 0;
      await pump(
        tester,
        readAdmission: () async {
          return switch (++reads) {
            1 => throw DeviceKeyStoreException(DeviceKeyReadFailure.readFailed),
            2 => failedRetry.future,
            _ => successfulRetry.future,
          };
        },
      );
      final l10n = AppLocalizations.of(
        tester.element(find.byType(OnboardingScreen)),
      )!;
      final retry = find.widgetWithText(OutlinedButton, l10n.startupTryAgain);
      final title = l10n.onboardingKeyReadTemporaryTitle;
      final body = l10n.onboardingKeyReadTemporaryBody;
      expect(find.text(title), findsOneWidget);
      expect(find.text(body), findsOneWidget);
      final idleLabel = _expectNoticeSemantics(
        tester,
        title: title,
        body: body,
      );
      final retryLabel = find.bySemanticsLabel(l10n.startupTryAgain);
      final retryNode = tester.getSemantics(retryLabel);
      final retryData = retryNode.getSemanticsData();
      _expectOutsideLiveRegion(retryNode);
      expect(retryData.label, l10n.startupTryAgain);
      expect(retryData.value, isEmpty);
      expect(retryData.flagsCollection.isButton, isTrue);
      expect(retryData.flagsCollection.isEnabled, Tristate.isTrue);
      expect(tester.getSize(retry).height, 44);

      await tester.ensureVisible(retry);
      await tester.tap(retry);
      await tester.pump();
      expect(tester.widget<OutlinedButton>(retry).onPressed, isNull);
      final busyNode = tester.getSemantics(retryLabel);
      final busyData = busyNode.getSemanticsData();
      _expectOutsideLiveRegion(busyNode);
      expect(busyData.label, l10n.startupTryAgain);
      expect(busyData.flagsCollection.isButton, isTrue);
      expect(busyData.value, l10n.loading);
      expect(busyData.flagsCollection.isEnabled, Tristate.isFalse);
      final busyLabel = _expectNoticeSemantics(
        tester,
        title: title,
        body: body,
      );
      expect(busyLabel, idleLabel);
      final ring = find.descendant(
        of: retry,
        matching: find.byType(CircularProgressIndicator),
      );
      expect(tester.getSize(ring), const Size.square(12));
      expect(tester.widget<CircularProgressIndicator>(ring).value, 0.75);
      await tester.tap(retry);
      await tester.pump();
      expect(reads, 2);

      failedRetry.completeError(
        DeviceKeyStoreException(DeviceKeyReadFailure.readTimedOut),
      );
      await tester.pumpAndSettle();
      expect(tester.widget<OutlinedButton>(retry).focusNode?.hasFocus, isTrue);
      expect(tester.widget<OutlinedButton>(retry).onPressed, isNotNull);
      expect(ring, findsNothing);

      await tester.tap(retry);
      await tester.pump();
      successfulRetry.complete(true);
      await tester.pumpAndSettle();
      expect(reads, 3);
      expect(find.byType(OnboardingAdmissionNotice), findsNothing);
      expect(find.byType(OptionCard), findsNWidgets(2));

      final degraded = logs.where(
        (line) => line.contains('event=ui.onboarding_start.degraded'),
      );
      expect(degraded, [
        contains('errorCode=secure_storage_read_failed'),
        contains('errorCode=secure_storage_read_timed_out'),
      ]);
      final events = logs
          .where(
            (line) => line.contains('event=ui.onboarding_admission_retry.'),
          )
          .toList();
      expect(events, [
        contains('event=ui.onboarding_admission_retry.started'),
        allOf(
          contains('event=ui.onboarding_admission_retry.failed'),
          contains('errorCode=secure_storage_read_timed_out'),
          contains('elapsedMs='),
        ),
        contains('event=ui.onboarding_admission_retry.started'),
        allOf(
          contains('event=ui.onboarding_admission_retry.ok'),
          contains('elapsedMs='),
        ),
      ]);
      String id(String entry) =>
          RegExp(r'operationId=(\d+)').firstMatch(entry)!.group(1)!;
      expect(id(events[1]), id(events[0]));
      expect(id(events[3]), id(events[2]));
      expect(id(events[0]), isNot(id(events[2])));
      semantics.dispose();
    },
  );

  testWidgets(
    'Retry reports unavailable if partition access changes mid-read',
    (tester) async {
      final storage = _PendingRetryStorage();
      await pump(
        tester,
        bootAdmission: BootAdmission(
          keys: DeviceKeyStore(
            identity: const LocalDataIdentity.guest(),
            storage: storage,
          ),
          origin: Uri.parse('https://relay.example'),
        ),
      );
      final container = ProviderScope.containerOf(
        tester.element(find.byType(OnboardingScreen)),
      );
      final retry = find.widgetWithText(OutlinedButton, 'Try again');
      final apiKeyChat = find.widgetWithText(OptionCard, 'Start chatting');
      expect(apiKeyChat, findsOneWidget);
      expect(find.byType(OptionCard), findsOneWidget);
      await tester.ensureVisible(retry);
      await tester.tap(retry);
      await tester.pump();
      expect(storage.readCount, 2);
      expect(tester.widget<OutlinedButton>(retry).onPressed, isNull);

      container
          .read(localDataPartitionAccessProvider.notifier)
          .setAccess(LocalDataPartitionAccess.switching);
      await tester.pumpAndSettle();
      // The rebuilt provider settles before the superseded read completes.
      expect(storage.pendingRead.isCompleted, isFalse);
      expect(
        container.read(bootAdmissionKeyAvailableProvider).asData?.value,
        isFalse,
      );
      expect(find.byType(OnboardingAdmissionNotice), findsNothing);
      expect(apiKeyChat, findsOneWidget);
      expect(find.byType(OptionCard), findsOneWidget);

      storage.pendingRead.completeError(
        PlatformException(
          code: 'fake_read_failure',
          message: 'fake late failure',
        ),
      );
      await tester.pumpAndSettle();
      final events = logs
          .where(
            (line) => line.contains('event=ui.onboarding_admission_retry.'),
          )
          .toList();
      expect(events, [
        contains('event=ui.onboarding_admission_retry.started'),
        allOf(
          contains('event=ui.onboarding_admission_retry.failed'),
          contains('reason=admission_unavailable'),
          contains('elapsedMs='),
        ),
      ]);
      final operationId = RegExp(r'operationId=(\d+)');
      expect(
        operationId.firstMatch(events.last)!.group(1),
        operationId.firstMatch(events.first)!.group(1),
      );
    },
  );

  testWidgets('Skip jumps from welcome to start and then completes', (
    tester,
  ) async {
    await pump(tester, page: 0);
    await tester.tap(find.text('Skip'));
    await tester.pumpAndSettle();
    expect(find.byType(OptionCard), findsNWidgets(2));
    expect(completed, 0);
    await tester.tap(find.text('Skip'));
    await tester.pumpAndSettle();
    expect(completed, 1);
  });

  testWidgets(
    'choice diagnostics record offering, cancellation and completion',
    (tester) async {
      await pump(tester);
      expect(
        logs.where(
          (line) =>
              line.contains('event=ui.onboarding_start.observed') &&
              line.contains('freeChatOffered=true'),
        ),
        hasLength(1),
      );
      await tester.tap(getCta());
      await tester.pumpAndSettle();
      Navigator.of(tester.element(find.byType(E2ePairingPage))).pop();
      await tester.pumpAndSettle();
      expect(
        logs,
        contains(
          allOf(
            contains('event=ui.onboarding_choice.observed'),
            contains('choice=agent_pairing'),
          ),
        ),
      );
      expect(
        logs,
        contains(
          allOf(
            contains('event=ui.onboarding_choice.cancelled'),
            contains('choice=agent_pairing'),
            contains('elapsedMs='),
          ),
        ),
      );
      await tester.tap(find.text('Skip'));
      await tester.pumpAndSettle();
      expect(
        logs,
        contains(
          allOf(
            contains('event=ui.onboarding_choice.ok'),
            contains('choice=skip'),
            contains('elapsedMs='),
          ),
        ),
      );
    },
  );
  testWidgets('welcome preserves benefit order, icons and no-account line', (
    tester,
  ) async {
    await pump(tester, page: 0);
    expect(
      find.text(
        'A private app for your own agent, Hermes or OpenClaw. And for chatting with the models you choose.',
      ),
      findsOneWidget,
    );
    final benefits = [
      ('Your agent, in your pocket', AppIcons.server),
      ('End-to-end encrypted, on your server', AppIcons.lockOutline),
      ('Or chat with your own API key', AppIcons.keyOutlined),
    ];
    var previous = double.negativeInfinity;
    for (final (text, icon) in benefits) {
      final label = find.text(text);
      final row = find.ancestor(of: label, matching: find.byType(Row)).first;
      expect(
        find.descendant(of: row, matching: find.byIcon(icon)),
        findsOneWidget,
      );
      final y = tester.getTopLeft(label).dy;
      expect(y, greaterThan(previous));
      previous = y;
    }
    expect(find.text('No account required to begin.'), findsOneWidget);
    expect(find.byIcon(AppIcons.userX), findsOneWidget);
  });

  for (final success in [false, true]) {
    testWidgets(
      'API key route ${success ? 'completes' : 'cancels'} onboarding',
      (tester) async {
        await pump(tester);
        final link = find.widgetWithText(
          TextButton,
          'I already have an API key',
        );
        await tester.ensureVisible(link);
        await tester.tap(link);
        await tester.pumpAndSettle();
        expect(find.byType(ApiKeySetupScreen), findsOneWidget);
        Navigator.of(
          tester.element(find.byType(ApiKeySetupScreen)),
        ).pop(success ? true : null);
        await tester.pumpAndSettle();
        expect(completed, success ? 1 : 0);
        expect(
          logs,
          contains(
            allOf(
              contains('event=ui.onboarding_choice.observed'),
              contains('choice=api_key'),
            ),
          ),
        );
        expect(
          logs,
          contains(
            allOf(
              contains(
                success
                    ? 'event=ui.onboarding_choice.ok'
                    : 'event=ui.onboarding_choice.cancelled',
              ),
              contains('choice=api_key'),
              contains('elapsedMs='),
            ),
          ),
        );
        if (!success) expect(find.byType(OptionCard), findsNWidgets(2));
      },
    );
  }

  testWidgets(
    'missing pins uses pairing and completes only after a paired agent exists',
    (tester) async {
      await pump(tester, pinsAvailable: false);
      expect(find.byType(OptionCard), findsNWidgets(2));
      await tester.tap(getCta());
      await tester.pumpAndSettle();
      expect(find.byType(E2ePairingPage), findsOneWidget);
      paired = {
        'representative-binding': <String, dynamic>{'routing': 'hosted'},
      };
      Navigator.of(
        tester.element(find.byType(E2ePairingPage)),
      ).pop(const HermesEngine(gatewayId: 'representative-binding'));
      await tester.pumpAndSettle();
      expect(completed, 1);
      expect(
        logs,
        contains(
          allOf(
            contains('event=ui.onboarding_choice.ok'),
            contains('choice=agent_pairing'),
            contains('elapsedMs='),
          ),
        ),
      );
    },
  );

  for (final supported in [false, true]) {
    for (final freeTier in [false, true]) {
      testWidgets(
        'steps supported=$supported freeTier=$freeTier are language-if-needed, welcome, start',
        (tester) async {
          await pump(tester, page: 0, supported: supported, freeTier: freeTier);
          OnboardingPageKind current() => tester
              .widget<OnboardingPage>(find.byType(OnboardingPage).first)
              .kind;
          if (!supported) {
            expect(current(), OnboardingPageKind.language);
            await tester.tap(find.text('Continue'));
            await tester.pumpAndSettle();
          }
          expect(current(), OnboardingPageKind.welcome);
          await tester.tap(find.text('Continue'));
          await tester.pumpAndSettle();
          expect(current(), OnboardingPageKind.start);
          expect(find.text('Continue'), findsNothing);
        },
      );
    }
  }

  testWidgets(
    'pairing-status timeout stays unknown and keeps onboarding actionable',
    (tester) async {
      await pump(tester, offered: false);
      pairingRead = Completer<Map<String, dynamic>>();
      await tester.tap(getCta());
      await tester.pumpAndSettle();
      Navigator.of(
        tester.element(find.byType(E2ePairingPage)),
      ).pop(const HermesEngine(gatewayId: 'representative-binding'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 6));
      await tester.pumpAndSettle();
      expect(completed, 0);
      expect(
        logs,
        contains(
          allOf(
            contains('event=ui.guarded_action.timed_out'),
            contains('errorType=TimeoutException'),
            contains('errorCode=onboarding_choice_failed'),
          ),
        ),
      );
      expect(
        logs.where((line) => line.contains('event=ui.guarded_action.failed')),
        isEmpty,
      );
      expect(tester.widget<OptionCard>(getCta()).busy, isFalse);
      pairingRead!.complete({});
      await tester.pumpAndSettle();
      expect(completed, 0);
    },
  );
}

String _expectNoticeSemantics(
  WidgetTester tester, {
  required String title,
  required String body,
}) {
  final liveRegions = find.descendant(
    of: find.byType(OnboardingAdmissionNotice),
    matching: find.byWidgetPredicate(
      (widget) => widget is Semantics && widget.properties.liveRegion == true,
    ),
  );
  expect(liveRegions, findsOneWidget);
  final live = tester.getSemantics(liveRegions);
  final liveData = live.getSemanticsData();
  expect(liveData.label, '$title\n$body');
  expect(liveData.flagsCollection.isLiveRegion, isTrue);
  expect(liveData.flagsCollection.isHeader, isFalse);

  final heading = tester.getSemantics(find.bySemanticsLabel(title));
  expect(heading.parent, same(live));
  expect(heading.getSemanticsData().label, title);
  expect(heading.getSemanticsData().flagsCollection.isHeader, isTrue);
  final copy = tester.getSemantics(find.bySemanticsLabel(body));
  expect(copy.parent, same(live));
  expect(copy.getSemanticsData().flagsCollection.isHeader, isFalse);
  return liveData.label;
}

void _expectOutsideLiveRegion(SemanticsNode node) {
  for (
    SemanticsNode? ancestor = node;
    ancestor != null;
    ancestor = ancestor.parent
  ) {
    expect(ancestor.getSemanticsData().flagsCollection.isLiveRegion, isFalse);
  }
}

class _PendingRetryStorage extends FlutterSecureStorage {
  final pendingRead = Completer<String?>();
  int readCount = 0;

  @override
  Future<String?> read({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    if (++readCount == 1) {
      throw PlatformException(
        code: 'fake_read_failure',
        message: 'fake startup read failure',
      );
    }
    return pendingRead.future;
  }
}

class _UnsupportedLocale extends LocaleNotifier {
  @override
  bool isSystemLocaleSupported() => false;
}

class _SignedInIdentity extends LocalDataIdentityNotifier {
  @override
  LocalDataIdentity build() =>
      LocalDataIdentity.authenticated('fixture-account');
}
