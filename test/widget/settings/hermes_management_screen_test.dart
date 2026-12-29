// SPDX-License-Identifier: MIT
import 'package:unboundchat/features/chat/presentation/providers/chat_engine_ports.dart';
import 'dart:convert';
import 'package:unboundchat/services/hermes/hermes_e2e_gateway_store.dart';
import '../../helpers/test_provider_overrides.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_mailbox.dart';
import '../../helpers/hermes_runtime_fixture.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_runtime.dart';
import 'package:unboundchat/services/e2e/e2e_push_registration.dart';
import '../../unit/services/hermes/helpers/hermes_push_test_sources.dart';
import 'package:unboundchat/features/settings/presentation/screens/desktop_settings_shell.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/features/hermes/presentation/widgets/agent_rename_action.dart';
import 'package:unboundchat/features/e2e/application/agent_removal_controller.dart';
import 'package:unboundchat/features/settings/presentation/widgets/settings_row.dart';
import 'package:unboundchat/features/e2e/data/agent_profile_provider.dart';
import 'package:unboundchat/features/hermes/hermes_model_access_summary.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:unboundchat/features/e2e/data/e2e_gateway_providers.dart';
import 'package:unboundchat/features/e2e/data/hermes_migration_store.dart';
import 'package:unboundchat/features/e2e/data/add_code_availability_provider.dart';
import 'package:unboundchat/features/e2e/data/e2e_runtime_provider.dart';
import 'dart:async';
import 'dart:io';
import 'dart:ui' show Tristate;

import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/features/models/data/providers/model_settings_provider.dart';
import 'package:unboundchat/features/byoc/presentation/byoc_setup_screen.dart';
import '../../unit/features/byoc/fixtures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/legacy.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/accent_presets.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/shared/widgets/circular_icon_button.dart';
import 'package:unboundchat/features/hermes/hermes_management_controller.dart';
import 'package:unboundchat/features/hermes/hermes_management_models.dart';
import 'package:unboundchat/features/hermes/hermes_runtime_sync_status.dart';
import 'package:unboundchat/features/hermes/hermes_management_repository.dart';
import 'package:unboundchat/features/hermes/hermes_messenger_provider.dart';
import 'package:unboundchat/features/hermes/presentation/screens/hermes_management_screen.dart';
import 'package:unboundchat/features/hermes/presentation/widgets/hermes_command_block.dart';
import 'package:unboundchat/services/hermes/hermes_relay_providers.dart';
import 'package:unboundchat/services/hermes/hermes_ios_apns.dart';
import 'package:unboundchat/features/byoc/data/byoc_release_pins.dart';
import 'package:unboundchat/features/byoc/data/byoc_setup_providers.dart';
import 'package:unboundchat/shared/providers/pending_identity_action.dart';

import '../../helpers/test_app.dart';
import '../../helpers/service_failure_logs.dart';

Finder _code(String value) => find.text(value);

void main() {
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));
  for (final scenario in [
    'mounted',
    'retained',
    'two_bindings',
    'desktop_reentry',
  ]) {
    testWidgets('startup status independently observes evidence: $scenario', (
      tester,
    ) async {
      final logs = captureServiceFailureLogs();
      final setup = createTestOverrides();
      final first = (await tester.runAsync(() => runtimeTestFixture()))!;
      final second = scenario == 'two_bindings'
          ? await tester.runAsync(
              () => runtimeTestFixture(binding: 'gw-second', reset: false),
            )
          : null;
      final mailbox = _StartupCatchUpMailbox(first.mailbox);
      final held = mailbox.release;
      final routes = {
        ...runtimeTestRoutes,
        if (second != null) 'gw-second': runtimeTestRoutes['gw-vector'],
      };
      final runtime = HermesE2eRuntime(
        identity: const LocalDataIdentity.guest(),
        repository: first.runtime.repository,
        requireCurrent: () {},
        connect:
            ({
              required url,
              required binding,
              required endpoint,
              required sign,
              required epoch,
              required routing,
              pairId,
              now,
            }) async => binding == 'gw-vector' ? mailbox : second!.mailbox,
      );
      final startup = Completer<HermesE2eRuntime>();
      var cleaned = false;
      Future<void> cleanup() async {
        if (cleaned) return;
        cleaned = true;
        if (!held.isCompleted) held.complete();
        await _pumpStartupUntil(tester, () => startup.isCompleted);
        await tester.pumpWidget(const SizedBox.shrink());
        await _pumpStartupWork(tester, () async {
          await startup.future;
          await runtime.close();
          await first.runtime.close();
          await first.runtime.repository.settleIconAssignments();
          await first.db.close();
          await second?.runtime.close();
          await second?.db.close();
          await setup.db.close();
        });
      }

      addTearDown(cleanup);
      // Start the actual encrypted runtime and hold its mailbox catch-up. Only
      // the startup boundary is injected; the usable-ID gate remains real.
      unawaited(
        runtime.start(routes).then((_) {
          startup.complete(runtime);
        }, onError: startup.completeError),
      );
      await _pumpStartupUntil(tester, () => mailbox.entered.isCompleted);
      final target = second == null ? 'gw-vector' : 'gw-second';
      final evidence = HermesRuntimeConnectivity();
      addTearDown(evidence.dispose);
      if (scenario == 'retained') evidence.observe(target, true);
      await tester.pumpWidget(
        _subject(
          remote: _FakeRemote(
            topology: HermesRemoteManagementTopology(const []),
          ),
          reachabilityProbe: (_) async {
            await startup.future;
          },
          wrap: scenario == 'desktop_reentry'
              ? (child) => DesktopSettingsShell(
                  initialCategory: SettingsCategory.ai,
                  initialPaneBuilder: (_) => child,
                )
              : null,
          extraOverrides: [
            for (final override in setup.overrides)
              if (override.origin != databaseProvider) override,
            ...streamOverrides(),

            hermesRuntimeConnectivityProvider.overrideWithValue(evidence),
            databaseProvider.overrideWithValue(first.db),
            hermesMessengerRepositoryProvider.overrideWithValue(
              runtime.repository,
            ),
            cachedAgentProfilesProvider.overrideWithValue(const {}),
            hermesE2eGatewaysProvider.overrideWith((_) async => routes),
            hermesE2eRuntimeProvider.overrideWith((_) => startup.future),
          ],
        ),
      );
      await tester.pumpAndSettle();
      final screen = find.byType(HermesManagementScreen);
      final element = tester.element(screen);
      final container = ProviderScope.containerOf(element);
      final card = find.byKey(ValueKey('hermes-e2e-gateway-$target'));
      await _scrollIntoReach(tester, card, 200);
      final checkingBeforeEvidence = find
          .descendant(of: card, matching: find.text('Hermes · Checking...'))
          .evaluate()
          .length;
      expect(container.read(e2eUsableGatewayIdsProvider), isEmpty);
      container.read(hermesRuntimeConnectivityProvider).observe(target, true);
      await tester.pumpAndSettle();
      expect(
        find.descendant(of: card, matching: find.text('Hermes · Connected')),
        findsOneWidget,
      );
      if (scenario != 'retained') expect(checkingBeforeEvidence, 1);
      expect(
        logs,
        contains(
          allOf(
            contains('operation=agent_status'),
            contains('state=reachable'),
            contains('startupPending=true'),
          ),
        ),
      );
      expect(container.read(e2eUsableGatewayIdsProvider), isEmpty);
      expect(startup.isCompleted, isFalse);
      if (scenario == 'desktop_reentry') {
        Navigator.of(element).pop();
        await tester.pumpAndSettle();
        expect(screen, findsNothing);
      }
      held.complete();
      // Native Drift work needs real executor turns while the UI clock is fake.
      await _pumpStartupUntil(tester, () => startup.isCompleted);
      await startup.future;
      await tester.pumpAndSettle();
      if (scenario == 'desktop_reentry') {
        final shellContext = tester.element(find.byType(DesktopSettingsShell));
        final nav = find
            .descendant(
              of: find.byType(DesktopSettingsShell),
              matching: find.byType(Navigator),
            )
            .first;
        unawaited(
          tester
              .state<NavigatorState>(nav)
              .push<void>(
                MaterialPageRoute(
                  builder: (_) => const HermesManagementScreen(),
                ),
              ),
        );
        expect(shellContext.mounted, isTrue);
        await tester.pumpAndSettle();
      } else {
        expect(tester.element(screen), same(element));
      }
      expect(
        find.descendant(of: card, matching: find.text('Hermes · Connected')),
        findsOneWidget,
      );
      expect(logs.join(), contains('operation=runtime_connectivity'));
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      await cleanup();
    });
  }

  testWidgets(
    'Simple disclosure is explicit, logged, and cannot hide active setup',
    (tester) async {
      final lines = captureServiceFailureLogs();
      final semantics = tester.ensureSemantics();
      await tester.pumpWidget(
        _subject(
          remote: _FakeRemote(
            topology: HermesRemoteManagementTopology(const []),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final choice = find.byKey(const ValueKey('hermes-simple-choice'));
      expect(
        find.byKey(const ValueKey('hermes-enrollment-panel')),
        findsNothing,
      );
      final row = tester.widget<SettingsRow>(choice);
      expect(row.subtitleMaxLines, isNull);
      expect(row.semanticLabel, contains('technically read messages'));
      expect(
        tester.getSemantics(choice).flagsCollection.isExpanded,
        Tristate.isFalse,
      );
      await _tabTo(tester, find.byKey(const ValueKey('hermes-e2e-pair')));
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      expect(_hasPrimaryFocusWithin(choice), isTrue);
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pump();
      expect(
        tester.getSemantics(choice).flagsCollection.isExpanded,
        Tristate.isTrue,
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      expect(
        _hasPrimaryFocusWithin(
          find.byKey(const ValueKey('hermes-issue-enrollment-code')),
        ),
        isTrue,
      );
      await tester.tap(choice);
      await tester.pump();
      expect(
        find.byKey(const ValueKey('hermes-enrollment-panel')),
        findsNothing,
      );
      await _tapIssue(tester);
      await tester.pumpAndSettle();
      await tester.ensureVisible(choice);
      await tester.pump();
      await tester.tap(choice);
      await tester.pump();
      expect(
        find.byKey(const ValueKey('hermes-enrollment-panel')),
        findsOneWidget,
      );
      expect(
        tester.getSemantics(choice).flagsCollection.isExpanded,
        Tristate.isTrue,
      );
      final close = find.byKey(const ValueKey('hermes-close-setup'));
      await tester.ensureVisible(close);
      await tester.pump();
      await tester.tap(close);
      await tester.pump();
      expect(
        find.byKey(const ValueKey('hermes-enrollment-panel')),
        findsNothing,
      );
      expect(
        lines,
        contains(
          allOf(
            contains('hermes_simple_choice.observed'),
            contains('action=open'),
            contains('reason=user'),
          ),
        ),
      );
      expect(
        lines,
        contains(
          allOf(
            contains('hermes_simple_choice.observed'),
            contains('action=close'),
          ),
        ),
      );
      expect(lines, contains(contains('hermes_mode_cards.observed')));
      semantics.dispose();
    },
  );

  for (final paired in [false, true]) {
    testWidgets('Guest management hides legacy sign-in, paired=$paired', (
      tester,
    ) async {
      await initTestPreferences();
      await tester.pumpWidget(
        _subject(
          remote: _FakeRemote(
            topology: HermesRemoteManagementTopology(const []),
          ),
          access: HermesManagementAccess.signedOut,
          extraOverrides: [
            localDataIdentityProvider.overrideWith(
              () => _Identity(const LocalDataIdentity.guest()),
            ),
            hermesE2eGatewaysProvider.overrideWith(
              (_) async => paired ? {'guest-agent': <String, dynamic>{}} : {},
            ),
            e2eUsableGatewayIdsProvider.overrideWithValue(
              paired ? {'guest-agent'} : {},
            ),
          ],
        ),
      );
      await tester.pumpAndSettle();
      expect(
        find.text('Your Hermes session is no longer signed in.'),
        findsNothing,
      );
      expect(find.byKey(const ValueKey('hermes-e2e-pair')), findsOneWidget);
    });
  }

  for (final guest in [true, false]) {
    testWidgets('Empty Hermes agent list without topology: guest=$guest', (
      tester,
    ) async {
      await initTestPreferences();
      final remote = _FakeRemote(
        topology: HermesRemoteManagementTopology(const []),
      );
      // A failed automatic refresh leaves the signed-in user without topology.
      if (!guest) remote.refreshError = StateError('no remote observation');
      await tester.pumpWidget(
        _subject(
          remote: remote,
          access: guest
              ? HermesManagementAccess.signedOut
              : HermesManagementAccess.ready,
          extraOverrides: [
            localDataIdentityProvider.overrideWith(
              () => _Identity(
                guest
                    ? const LocalDataIdentity.guest()
                    : LocalDataIdentity.authenticated('legacy'),
              ),
            ),
            hermesE2eGatewaysProvider.overrideWith((_) async => {}),
            e2eUsableGatewayIdsProvider.overrideWithValue({}),
          ],
        ),
      );
      await tester.pumpAndSettle();
      final l10n = AppLocalizations.of(
        tester.element(find.byType(HermesManagementScreen)),
      )!;
      final sectionRefresh = find.byKey(
        const ValueKey('hermes-refresh-agents'),
      );
      final headerRefresh = find.byWidgetPredicate(
        (widget) =>
            widget is CircularIconButton &&
            widget.tooltip == l10n.hermesRefreshAgents,
      );
      final emptyCardText = find.byWidgetPredicate(
        (widget) =>
            widget is Text &&
            (widget.data == l10n.hermesRefreshToLoadAgents ||
                widget.data == l10n.agentsNone),
      );
      await _scrollIntoReach(tester, emptyCardText, 200);
      expect(
        tester.widget<TextButton>(sectionRefresh).onPressed,
        guest ? isNull : isNotNull,
      );
      expect(
        tester.widget<CircularIconButton>(headerRefresh).onPressed,
        guest ? isNull : isNotNull,
      );
      expect(remote.refreshCalls, guest ? 0 : 1);
      expect(
        find.text(l10n.hermesRefreshToLoadAgents),
        guest ? findsNothing : findsOneWidget,
      );
      expect(find.text(l10n.agentsNone), guest ? findsOneWidget : findsNothing);
    });
  }

  testWidgets('authenticated legacy management keeps sign-in warning', (
    tester,
  ) async {
    await initTestPreferences();
    await tester.pumpWidget(
      _subject(
        remote: _FakeRemote(topology: HermesRemoteManagementTopology(const [])),
        access: HermesManagementAccess.signedOut,
        extraOverrides: [
          localDataIdentityProvider.overrideWith(
            () => _Identity(LocalDataIdentity.authenticated('legacy')),
          ),
        ],
      ),
    );
    await tester.pumpAndSettle();
    expect(
      find.text('Your Hermes session is no longer signed in.'),
      findsOneWidget,
    );
  });

  group('signed-out Simple panel', () {
    const hint = 'Sign in to your own account to create a code.';
    const legacyNotice = 'Your Hermes session is no longer signed in.';
    final signIn = find.byKey(const ValueKey('hermes-enrollment-sign-in'));
    final create = find.byKey(const ValueKey('hermes-issue-enrollment-code'));

    for (final guest in [true, false]) {
      testWidgets('explains the disabled code button, guest=$guest', (
        tester,
      ) async {
        await initTestPreferences();
        await tester.pumpWidget(
          _subject(
            remote: _FakeRemote(
              topology: HermesRemoteManagementTopology(const []),
            ),
            access: HermesManagementAccess.signedOut,
            extraOverrides: [
              localDataIdentityProvider.overrideWith(
                () => _Identity(
                  guest
                      ? const LocalDataIdentity.guest()
                      : LocalDataIdentity.authenticated('legacy'),
                ),
              ),
            ],
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('hermes-simple-choice')));
        await tester.pumpAndSettle();

        expect(find.text(hint), findsOneWidget);
        expect(tester.widget<FilledButton>(signIn).onPressed, isNotNull);
        expect(tester.widget<FilledButton>(create).onPressed, isNull);
        expect(find.text(legacyNotice), findsNothing);
      });
    }

    for (final signedIn in [true, null]) {
      testWidgets('Sign In returning $signedIn moves focus', (tester) async {
        await initTestPreferences();
        final selectedRepository =
            StateProvider<HermesManagementRemoteRepository?>(
              (ref) => _FakeRemote(
                topology: HermesRemoteManagementTopology(const []),
              ),
            );
        final selectedAccess = StateProvider<HermesManagementAccess>(
          (ref) => HermesManagementAccess.signedOut,
        );
        var launches = 0;
        await tester.pumpWidget(
          _mutableSubject(
            selectedRepository: selectedRepository,
            selectedAccess: selectedAccess,
            extraOverrides: [
              localDataIdentityProvider.overrideWith(
                () => _Identity(const LocalDataIdentity.guest()),
              ),
              identityDialogLauncherProvider.overrideWithValue((context) async {
                launches++;
                if (signedIn == true) {
                  ProviderScope.containerOf(
                        context,
                      ).read(selectedAccess.notifier).state =
                      HermesManagementAccess.ready;
                }
                return signedIn;
              }),
            ],
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('hermes-simple-choice')));
        await tester.pumpAndSettle();
        await tester.ensureVisible(signIn);
        await tester.pumpAndSettle();
        await tester.tap(signIn);
        await tester.pumpAndSettle();

        expect(launches, 1);
        if (signedIn == true) {
          expect(find.text(hint), findsNothing);
          expect(signIn, findsNothing);
          expect(tester.widget<FilledButton>(create).onPressed, isNotNull);
          expect(_hasPrimaryFocusWithin(create), isTrue);
        } else {
          expect(find.text(hint), findsOneWidget);
          expect(tester.widget<FilledButton>(create).onPressed, isNull);
          expect(_hasPrimaryFocusWithin(signIn), isTrue);
        }
      });
    }

    testWidgets('offline shows neither the hint nor Sign In', (tester) async {
      await initTestPreferences();
      await tester.pumpWidget(
        _subject(
          remote: _FakeRemote(
            topology: HermesRemoteManagementTopology(const []),
          ),
          access: HermesManagementAccess.offline,
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('hermes-simple-choice')));
      await tester.pumpAndSettle();

      expect(create, findsOneWidget);
      expect(find.text(hint), findsNothing);
      expect(signIn, findsNothing);
      expect(find.textContaining('You are offline.'), findsOneWidget);
    });
  });

  testWidgets('encrypted storage quota is an error rather than disconnected', (
    tester,
  ) async {
    final logs = captureServiceFailureLogs();
    final store = SecureProtocolStore(
      identity: const LocalDataIdentity.guest(),
      binding: 'gw-full',
      requireCurrent: () {},
    );
    await expectLater(
      store.transaction((s) async {
        s['inbox'] = [
          {'payload': 'PRIVATE-QUOTA-CANARY' * 500000},
        ];
      }),
      throwsA(isA<ProtocolStateLimitException>()),
    );
    await tester.pumpWidget(
      _subject(
        remote: _FakeRemote(topology: HermesRemoteManagementTopology(const [])),
        extraOverrides: [
          localDataIdentityProvider.overrideWith(
            () => _Identity(const LocalDataIdentity.guest()),
          ),
          cachedAgentProfilesProvider.overrideWithValue({
            'gw-full': AgentProfile.hermesDefaults,
          }),
          hermesE2eGatewaysProvider.overrideWith(
            (ref) async => {'gw-full': <String, dynamic>{}},
          ),
          e2eUsableGatewayIdsProvider.overrideWithValue({}),
        ],
      ),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('Error: e2e_state_full'), findsOneWidget);
    expect(find.text('Hermes · Not connected'), findsNothing);
    expect(logs.join(), contains('errorCode=e2e_state_full'));
    expect(logs.join(), contains('stage=protocol_state'));
    expect(logs.join(), isNot(contains('PRIVATE-QUOTA-CANARY')));
    await store.transaction((s) async {});
    await tester.pumpAndSettle();
    expect(find.textContaining('Error: e2e_state_full'), findsNothing);
  });

  testWidgets('startup storage exhaustion uses the existing error notice', (
    tester,
  ) async {
    final logs = captureServiceFailureLogs();
    await tester.pumpWidget(
      _subject(
        remote: _FakeRemote(topology: HermesRemoteManagementTopology(const [])),
        extraOverrides: [
          hermesE2eGatewaysProvider.overrideWith(
            (ref) async => throw ProtocolStateLimitException(),
          ),
          e2eUsableGatewayIdsProvider.overrideWithValue({}),
        ],
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Error: e2e_state_full'), findsOneWidget);
    expect(logs.join(), contains('stage=protocol_state_status'));
    expect(logs.join(), contains('errorCode=e2e_state_full'));
    expect(logs.join(), contains('errorRuntimeType='));
  });

  testWidgets('OpenClaw row follows connector reachability and recovers', (
    tester,
  ) async {
    final reachability = StreamController<bool?>();
    final selected = StateProvider((ref) => AgentProfileState.ready);
    final usable = StateProvider((ref) => true);
    addTearDown(() {
      unawaited(reachability.close());
    });
    await tester.pumpWidget(
      _subject(
        remote: _FakeRemote(topology: HermesRemoteManagementTopology(const [])),
        extraOverrides: [
          cachedAgentProfilesProvider.overrideWith(
            (ref) => {
              'claw': AgentProfile(
                engine: AgentEngineKind.openclaw,
                state: ref.watch(selected),
                capabilities: AgentCapabilities.openclaw,
              ),
            },
          ),
          hermesE2eGatewaysProvider.overrideWith(
            (ref) async => {'claw': <String, dynamic>{}},
          ),
          e2eUsableGatewayIdsProvider.overrideWith(
            (ref) => ref.watch(usable) ? {'claw'} : {},
          ),
          agentReachabilityProvider(
            'claw',
          ).overrideWith((ref) => reachability.stream),
        ],
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('OpenClaw · Connected'), findsNothing);
    expect(find.text('OpenClaw · Checking...'), findsOneWidget);
    reachability.add(true);
    await tester.pumpAndSettle();
    expect(find.text('OpenClaw · Connected'), findsOneWidget);
    final container = ProviderScope.containerOf(
      tester.element(find.byType(HermesManagementScreen)),
    );
    // The connector still replies while its OpenClaw Gateway is stopped.
    container.read(selected.notifier).state = AgentProfileState.unreachable;
    await tester.pumpAndSettle();
    expect(find.text('OpenClaw · Not Connected'), findsOneWidget);
    container.read(selected.notifier).state = AgentProfileState.ready;
    await tester.pumpAndSettle();
    expect(find.text('OpenClaw · Connected'), findsOneWidget);
    reachability.add(null);
    await tester.pumpAndSettle();
    expect(find.text('OpenClaw · Unknown'), findsOneWidget);
    reachability.add(false);
    await tester.pumpAndSettle();
    expect(find.text('OpenClaw · Not Connected'), findsOneWidget);
    reachability.add(true);
    await tester.pumpAndSettle();
    expect(find.text('OpenClaw · Connected'), findsOneWidget);
    container.read(usable.notifier).state = false;
    await tester.pumpAndSettle();
    // Action readiness cannot replace authenticated status evidence.
    expect(find.text('OpenClaw · Connected'), findsOneWidget);
  });

  testWidgets('signedRemovalToMountedAgents', (tester) async {
    await signedRemovalToMountedAgents(tester, verifyEarlyStatus: true);
  });

  testWidgets('signed removal replays ordered mailbox traffic', (tester) async {
    await signedRemovalToMountedAgents(tester, verifyEarlyStatus: false);
  });

  testWidgets('retained C recovers on the mounted Agents card', (tester) async {
    await _retainedAgentRecovers(tester, verifyEarlyStatus: true);
  });
  testWidgets('signed successor handoff keeps native traffic and labels', (
    tester,
  ) async {
    await _retainedAgentRecovers(tester, verifyEarlyStatus: false);
  });

  for (final preReturn in [true, false]) {
    final schedule = preReturn
        ? 'before connect returns'
        : 'in the no-candidate gap';
    testWidgets('opening reader preserves first peer failure $schedule', (
      tester,
    ) async {
      await _openingReaderFailure(tester, preReturn: preReturn);
    });
  }

  for (final control in _PollRefusalControl.values) {
    testWidgets('mounted poll refusal control: ${control.name}', (
      tester,
    ) async {
      await _pollRefusalControl(tester, control);
    });
  }

  for (final embedded in [false, true]) {
    final branch = embedded
        ? 'embedded challenge ceiling'
        : 'hosted challenge registry loss';
    testWidgets('mounted native admission control: $branch', (tester) async {
      await _nativeAdmissionControl(tester, embedded: embedded);
    });
  }

  testWidgets('mounted connected Agents card reacts to admission failure', (
    tester,
  ) async {
    await tester.pumpWidget(
      _subject(
        remote: _FakeRemote(topology: HermesRemoteManagementTopology(const [])),
        extraOverrides: [
          cachedAgentProfilesProvider.overrideWithValue(const {
            'claw': AgentProfile(
              engine: AgentEngineKind.openclaw,
              state: AgentProfileState.ready,
              capabilities: AgentCapabilities.openclaw,
            ),
          }),
          hermesE2eGatewaysProvider.overrideWith(
            (_) async => {'claw': <String, dynamic>{}},
          ),
          e2eUsableGatewayIdsProvider.overrideWithValue({'claw'}),
        ],
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('OpenClaw · Connected'), findsOneWidget);
    final container = ProviderScope.containerOf(
      tester.element(find.byType(HermesManagementScreen)),
    );
    container.read(hermesRuntimeConnectivityProvider).observe('claw', false);
    await tester.pumpAndSettle();
    expect(find.text('OpenClaw · Not Connected'), findsOneWidget);
    expect(
      container.read(hermesE2eGatewaysProvider).requireValue.keys,
      contains('claw'),
    );
  });

  testWidgets(
    'mounted Agents card follows later runtime recovery and admission loss',
    (tester) async {
      await tester.pumpWidget(
        _subject(
          remote: _FakeRemote(
            topology: HermesRemoteManagementTopology(const []),
          ),
          reachabilityProbe: (_) async => throw StateError('initial_admission'),
          extraOverrides: [
            cachedAgentProfilesProvider.overrideWithValue(const {
              'claw': AgentProfile(
                engine: AgentEngineKind.openclaw,
                state: AgentProfileState.ready,
                capabilities: AgentCapabilities.openclaw,
              ),
            }),
            hermesE2eGatewaysProvider.overrideWith(
              (_) async => {'claw': <String, dynamic>{}},
            ),
            e2eUsableGatewayIdsProvider.overrideWithValue({'claw'}),
          ],
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('OpenClaw · Not Connected'), findsOneWidget);
      final container = ProviderScope.containerOf(
        tester.element(find.byType(HermesManagementScreen)),
      );
      final evidence = container.read(hermesRuntimeConnectivityProvider);
      evidence.observe('claw', true);
      await tester.pumpAndSettle();
      expect(find.text('OpenClaw · Connected'), findsOneWidget);
      evidence.observe('claw', false);
      await tester.pumpAndSettle();
      expect(find.text('OpenClaw · Not Connected'), findsOneWidget);
      expect(
        container.read(hermesE2eGatewaysProvider).requireValue.keys,
        contains('claw'),
      );
    },
  );

  testWidgets('refresh agents checks encrypted connector reachability', (
    tester,
  ) async {
    var connected = true, calls = 0;
    await tester.pumpWidget(
      _subject(
        remote: _FakeRemote(topology: HermesRemoteManagementTopology(const [])),
        reachabilityProbe: (_) async {
          calls++;
          if (!connected) throw StateError('connector stopped');
        },
        extraOverrides: [
          cachedAgentProfilesProvider.overrideWithValue(const {
            'claw': AgentProfile(
              engine: AgentEngineKind.openclaw,
              state: AgentProfileState.ready,
              capabilities: AgentCapabilities.openclaw,
            ),
          }),
          hermesE2eGatewaysProvider.overrideWith(
            (_) async => {'claw': <String, dynamic>{}},
          ),
          e2eUsableGatewayIdsProvider.overrideWithValue(const {'claw'}),
        ],
      ),
    );
    await tester.pumpAndSettle();
    expect(calls, 1);
    expect(find.text('OpenClaw · Connected'), findsOneWidget);
    connected = false;
    await _refresh(tester);
    expect(calls, 2);
    expect(find.text('OpenClaw · Not Connected'), findsOneWidget);
    connected = true;
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(calls, 3);
    expect(find.text('OpenClaw · Connected'), findsOneWidget);
  });

  for (final control in ['model-access', 'import-history']) {
    testWidgets('OpenClaw hides $control capability', (tester) async {
      await tester.pumpWidget(
        _subject(
          remote: _FakeRemote(
            topology: HermesRemoteManagementTopology(const []),
          ),
          extraOverrides: [
            cachedAgentProfilesProvider.overrideWithValue(const {
              'claw': AgentProfile(
                engine: AgentEngineKind.openclaw,
                state: AgentProfileState.ready,
                capabilities: AgentCapabilities.openclaw,
              ),
            }),
            hermesE2eGatewaysProvider.overrideWith(
              (ref) async => {'claw': <String, dynamic>{}},
            ),
            e2eUsableGatewayIdsProvider.overrideWithValue(const {'claw'}),
          ],
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(ValueKey('hermes-$control-claw')), findsNothing);
    });
  }

  for (final legacy in [false, true]) {
    testWidgets('Hermes capabilities remain visible, old connector=$legacy', (
      tester,
    ) async {
      await initTestPreferences();
      await tester.pumpWidget(
        _subject(
          remote: _FakeRemote(
            topology: HermesRemoteManagementTopology(const []),
          ),
          extraOverrides: [
            cachedAgentProfilesProvider.overrideWithValue(
              legacy ? const {} : const {'hermes': AgentProfile.hermesDefaults},
            ),
            hermesE2eGatewaysProvider.overrideWith(
              (ref) async => {'hermes': <String, dynamic>{}},
            ),
            e2eUsableGatewayIdsProvider.overrideWithValue(const {'hermes'}),
          ],
        ),
      );
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('hermes-model-access-hermes')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('hermes-import-history-hermes')),
        findsOneWidget,
      );
      expect(find.text('Hermes · Connected'), findsOneWidget);
    });
  }

  testWidgets(
    'legacy destination reveals its Simple card below a long agent list',
    (tester) async {
      await initTestPreferences();
      await tester.pumpWidget(
        _subject(
          initialGatewayId: 'simple-29',
          remote: _FakeRemote(
            topology: HermesRemoteManagementTopology([
              for (var i = 0; i < 30; i++)
                HermesRemoteManagementGateway(
                  gatewayId: 'simple-$i',
                  connected: false,
                  createdAt: DateTime.utc(2026, 11, 16),
                  channels: const [],
                ),
            ]),
          ),
          extraOverrides: [
            hermesE2eGatewaysProvider.overrideWith((_) async => {}),
            cachedAgentProfilesProvider.overrideWithValue(const {}),
            chatEngineCatalogProvider.overrideWith(
              (_) => Stream.value(const ChatEngineCatalog(agents: [])),
            ),
          ],
        ),
      );
      await tester.pumpAndSettle();
      final target = find.byKey(const ValueKey('agent-new-chat-simple-29'));
      expect(target, findsOneWidget);
      final rect = tester.getRect(target);
      expect(rect.top, greaterThanOrEqualTo(0));
      expect(rect.bottom, lessThanOrEqualTo(tester.view.physicalSize.height));
      final scroll = tester
          .widget<ListView>(
            find.byKey(const ValueKey('hermes-management-scroll')),
          )
          .controller!;
      expect(scroll.position.pixels, greaterThan(0));
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'OpenClaw approval card disappears when its live profile is ready',
    (tester) async {
      await initTestPreferences();
      final selected = StateProvider<AgentProfile>(
        (ref) => const AgentProfile(
          engine: AgentEngineKind.openclaw,
          displayName: 'studio',
          state: AgentProfileState.approvalRequired,
          approvalRequestId: 'request_123',
          capabilities: AgentCapabilities.openclaw,
        ),
      );
      await tester.pumpWidget(
        _subject(
          initialGatewayId: 'claw',
          remote: _FakeRemote(
            topology: HermesRemoteManagementTopology(const []),
          ),
          extraOverrides: [
            cachedAgentProfilesProvider.overrideWith(
              (ref) => {
                for (var i = 0; i < 25; i++)
                  'earlier-$i': const AgentProfile(
                    engine: AgentEngineKind.openclaw,
                    state: AgentProfileState.ready,
                    capabilities: AgentCapabilities.openclaw,
                  ),
                'claw': ref.watch(selected),
              },
            ),
            hermesE2eGatewaysProvider.overrideWith(
              (ref) async => {
                for (var i = 0; i < 25; i++) 'earlier-$i': <String, dynamic>{},
                'claw': <String, dynamic>{},
              },
            ),
            e2eUsableGatewayIdsProvider.overrideWithValue(const {'claw'}),
          ],
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Agents'), findsOneWidget);
      final position = tester
          .widget<ListView>(
            find.byKey(const ValueKey('hermes-management-scroll')),
          )
          .controller!
          .position;
      expect(
        find.text('studio').hitTestable(),
        findsWidgets,
        reason:
            '${position.pixels}/${position.maxScrollExtent}, viewport ${position.viewportDimension}',
      );
      expect(find.text('OpenClaw · Waiting for your approval'), findsOneWidget);
      expect(find.text('openclaw devices approve request_123'), findsOneWidget);
      final container = ProviderScope.containerOf(
        tester.element(find.byType(HermesManagementScreen)),
      );
      container.read(selected.notifier).state = const AgentProfile(
        engine: AgentEngineKind.openclaw,
        displayName: 'studio',
        state: AgentProfileState.ready,
        capabilities: AgentCapabilities.openclaw,
      );
      await tester.pumpAndSettle();
      expect(find.text('openclaw devices approve request_123'), findsNothing);
      expect(find.text('OpenClaw · Connected'), findsWidgets);
    },
  );

  late List<String> errorLogs;
  setUp(() {
    errorLogs = [];
    AppLogger.instance.installSessionSink(errorLogs.add);
  });
  tearDown(AppLogger.instance.clearSessionSink);

  for (final oneClick in [false, true]) {
    for (final connected in [false, true]) {
      for (final openClaw in [false, true]) {
        testWidgets(
          'remove row: one-click=$oneClick connected=$connected OpenClaw=$openClaw',
          (tester) async {
            await tester.pumpWidget(
              _subject(
                remote: _FakeRemote(
                  topology: HermesRemoteManagementTopology(const []),
                ),
                byocPins: oneClick
                    ? ByocReleasePins(
                        connectorVersion: '1.2.3',
                        connectorSha256: 'a' * 64,
                        hermesCommit: 'b' * 40,
                      )
                    : null,
                extraOverrides: [
                  cachedAgentProfilesProvider.overrideWithValue({
                    'agent': openClaw
                        ? const AgentProfile(
                            engine: AgentEngineKind.openclaw,
                            state: AgentProfileState.ready,
                            capabilities: AgentCapabilities.openclaw,
                          )
                        : AgentProfile.hermesDefaults,
                  }),
                  hermesE2eGatewaysProvider.overrideWith(
                    (ref) async => {
                      'agent': {'routing': 'hosted'},
                    },
                  ),
                  e2eUsableGatewayIdsProvider.overrideWithValue(
                    connected ? {'agent'} : {},
                  ),
                ],
              ),
            );
            await tester.pumpAndSettle();
            final row = find.byKey(const ValueKey('hermes-remove-agent-agent'));
            await _scrollIntoReach(tester, row, 200);
            await tester.pumpAndSettle();
            expect(row, findsOneWidget);
            final widget = tester.widget<SettingsRow>(row);
            expect(widget.title, 'Remove this agent');
            expect(widget.subtitle, isNull);
            expect(widget.danger, isTrue);
            expect(widget.showChevron, isFalse);
          },
        );
      }
    }
  }

  testWidgets('cancel agent removal does nothing', (tester) async {
    var calls = 0;
    await tester.pumpWidget(
      _subject(
        remote: _FakeRemote(topology: HermesRemoteManagementTopology(const [])),
        extraOverrides: [
          hermesE2eGatewaysProvider.overrideWith(
            (ref) async => {
              'agent': {'routing': 'hosted'},
            },
          ),
          e2eUsableGatewayIdsProvider.overrideWithValue(const {}),
          agentRemovalOperationProvider.overrideWithValue((_) async {
            calls++;
            return AgentRemovalOutcome.removedEverywhere;
          }),
        ],
      ),
    );
    await tester.pumpAndSettle();
    final row = find.byKey(const ValueKey('hermes-remove-agent-agent'));
    await tester.ensureVisible(row);
    await tester.pumpAndSettle();
    await tester.tap(row);
    await tester.pumpAndSettle();
    expect(find.text('Remove this agent?'), findsOneWidget);
    expect(
      find.text(
        'This device stops using this agent. Your chats stay here. The server is not changed — if you no longer need it, delete it in your cloud account.',
      ),
      findsOneWidget,
    );
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(calls, 0);
    expect(row, findsOneWidget);
  });

  for (final scenario in [
    for (final outcome in AgentRemovalOutcome.values) (outcome, false),
    (AgentRemovalOutcome.finishing, true),
  ]) {
    final (outcome, removalMarker) = scenario;
    testWidgets('agent removal busy then ${outcome.name} marker=$removalMarker', (
      tester,
    ) async {
      final finish = Completer<AgentRemovalOutcome>();
      const registry = 'unboundchat.guest.e2e_gateways_v1';
      const identity = LocalDataIdentity.guest();
      FlutterSecureStorage.setMockInitialValues({
        registry: jsonEncode({
          'gw-agent': {
            'mode': 'e2e_v1',
            'routing': 'hosted',
            'url': 'wss://mailbox.example/e2e/v1',
          },
        }),
        'unboundchat.guest.e2e_v1.gw-agent.state': jsonEncode({'v': 1}),
      });
      final catalog = HermesE2eGatewayStore(
        identity: identity,
        requireCurrent: () {},
      );
      var calls = 0;
      await tester.pumpWidget(
        _subject(
          remote: _FakeRemote(
            topology: HermesRemoteManagementTopology(const []),
          ),
          extraOverrides: [
            localDataIdentityProvider.overrideWith(() => _Identity(identity)),
            localDataPartitionAccessProvider.overrideWith(
              () => _PartitionAccess(LocalDataPartitionAccess.ready),
            ),
            // Real route discovery decides row presence from protected storage.
            hermesE2eGatewayStoreProvider.overrideWithValue(catalog),
            e2eUsableGatewayIdsProvider.overrideWithValue(const {}),
            agentRemovalOperationProvider.overrideWith(
              (ref) => (_) async {
                calls++;
                final result = await finish.future;
                if (result == AgentRemovalOutcome.failed) {
                  throw StateError('private-removal-canary');
                }
                if (result == AgentRemovalOutcome.removedEverywhere ||
                    result == AgentRemovalOutcome.removedHereOnly) {
                  await catalog.removeBinding('gw-agent');
                } else if (removalMarker) {
                  // Crash after the registry removal marker; production
                  // discovery must roll forward rather than force row presence.
                  await const FlutterSecureStorage().write(
                    key: registry,
                    value: jsonEncode({
                      'gw-agent': {'removing': true},
                    }),
                  );
                }
                ref.invalidate(hermesE2eGatewaysProvider);
                await ref.read(hermesE2eGatewaysProvider.future);
                return result;
              },
            ),
          ],
        ),
      );
      await tester.pumpAndSettle();
      final row = find.byKey(const ValueKey('hermes-remove-agent-gw-agent'));
      await tester.ensureVisible(row);
      await tester.pumpAndSettle();
      await tester.tap(row);
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, 'Remove'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      expect(tester.widget<SettingsRow>(row).enabled, isFalse);
      expect(
        find.descendant(
          of: row,
          matching: find.byType(CircularProgressIndicator),
        ),
        findsOneWidget,
      );
      final container = ProviderScope.containerOf(tester.element(row));
      final joined = container
          .read(agentRemovalControllerProvider.notifier)
          .remove('gw-agent');
      expect(calls, 1);
      finish.complete(outcome);
      await tester.pumpAndSettle();
      expect(await joined, outcome);
      expect(
        find.text(switch (outcome) {
          AgentRemovalOutcome.removedEverywhere => 'Agent removed',
          AgentRemovalOutcome.removedHereOnly =>
            'Removed from this phone. The phone that added it can remove it everywhere.',
          AgentRemovalOutcome.finishing =>
            'Removal is finishing. The app will try again when it restarts. Your chats stay here.',
          AgentRemovalOutcome.unconfirmed =>
            "Couldn't confirm the removal. Restart the app and check here again. Your chats stay here.",
          AgentRemovalOutcome.failed =>
            "Couldn't remove the agent. Check your connection and try again.",
        }),
        findsOneWidget,
      );
      if (outcome == AgentRemovalOutcome.failed) {
        expect(tester.widget<SettingsRow>(row).enabled, isTrue);
        expect(errorLogs.join(), contains('api.agent_removal.failed'));
        expect(errorLogs.join(), contains('errorCode=agent_removal_failed'));
        expect(errorLogs.join(), isNot(contains('private-removal-canary')));
      } else if ((outcome == AgentRemovalOutcome.finishing && !removalMarker) ||
          outcome == AgentRemovalOutcome.unconfirmed) {
        expect(
          find.byKey(const ValueKey('hermes-e2e-gateway-gw-agent')),
          findsOneWidget,
        );
      } else {
        expect(
          find.byKey(const ValueKey('hermes-e2e-gateway-gw-agent')),
          findsNothing,
        );
      }
      if (outcome == AgentRemovalOutcome.unconfirmed) {
        // A fresh app tree discovers the real retained catalog without stale
        // removal feedback from the previous process lifetime.
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
        await tester.pumpWidget(
          _subject(
            remote: _FakeRemote(
              topology: HermesRemoteManagementTopology(const []),
            ),
            extraOverrides: [
              localDataIdentityProvider.overrideWith(() => _Identity(identity)),
              localDataPartitionAccessProvider.overrideWith(
                () => _PartitionAccess(LocalDataPartitionAccess.ready),
              ),
              hermesE2eGatewayStoreProvider.overrideWithValue(catalog),
              e2eUsableGatewayIdsProvider.overrideWithValue(const {}),
            ],
          ),
        );
        await tester.pumpAndSettle();
        expect(
          find.text(
            "Couldn't confirm the removal. Restart the app and check here again. Your chats stay here.",
          ),
          findsNothing,
        );
        expect(
          find.byKey(const ValueKey('hermes-e2e-gateway-gw-agent')),
          findsOneWidget,
        );
      }
    });
  }

  for (final pinsPresent in [false, true]) {
    testWidgets('server setup row requires release pins: $pinsPresent', (
      tester,
    ) async {
      final pins = pinsPresent
          ? ByocReleasePins(
              connectorVersion: '1.2.3',
              connectorSha256: 'a' * 64,
              hermesCommit: 'b' * 40,
            )
          : null;
      await tester.pumpWidget(
        _subject(
          remote: _FakeRemote(
            topology: HermesRemoteManagementTopology(const []),
          ),
          byocPins: pins,
        ),
      );
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('hermes-byoc-setup')),
        pinsPresent ? findsOneWidget : findsNothing,
      );
      expect(
        errorLogs.any(
          (line) =>
              line.contains('byoc_entry_visibility') &&
              line.contains(pinsPresent ? 'shown' : 'hidden'),
        ),
        isTrue,
      );
      if (pinsPresent) {
        await tester.ensureVisible(
          find.byKey(const ValueKey('hermes-byoc-setup')),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('hermes-byoc-setup')));
        await tester.pumpAndSettle();
        final screen = tester.widget<ByocSetupScreen>(
          find.byType(ByocSetupScreen),
        );
        expect(find.text('I have a server'), findsOneWidget);
        expect(
          errorLogs.any(
            (line) => line.contains('byoc_setup') && line.contains('started'),
          ),
          isTrue,
        );
        screen.onConversations();
        await tester.pumpAndSettle();
        expect(find.byType(ByocSetupScreen), findsNothing);
      }
    });
  }

  setUp(() async {
    await initTestPreferences();
    PlatformUI.debugIsDesktopOverride = false;
  });

  tearDown(() {
    PlatformUI.debugIsDesktopOverride = null;
  });

  for (final granted in [false, true]) {
    testWidgets(
      'existing explicit enrollment joins native permission granted=$granted',
      (tester) async {
        final permission = Completer<Object?>();
        final native = _ApnsPermissionPlatform(permission);
        final bridge = HermesIosApnsBridge(platform: native);
        final remote = _FakeRemote(
          topology: HermesRemoteManagementTopology(const []),
        );
        await tester.pumpWidget(_subject(remote: remote, apns: bridge));
        await tester.pumpAndSettle();
        expect(native.calls, isEmpty);
        await _tapIssue(tester);
        await tester.pump();
        expect(native.calls, ['requestAuthorization']);
        expect(remote.enrollmentCalls, 0);
        permission.complete(granted);
        await tester.pumpAndSettle();
        expect(remote.enrollmentCalls, 1);
        expect(_code('opaque-code'), findsOneWidget);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        await tester.runAsync(bridge.dispose);
      },
    );
  }
  for (final loss in [
    'foreign-cover-return',
    'background-return',
    'disposed',
  ]) {
    testWidgets('native permission completion cannot enroll after $loss', (
      tester,
    ) async {
      final permission = Completer<Object?>();
      final native = _ApnsPermissionPlatform(permission);
      final bridge = HermesIosApnsBridge(platform: native);
      final remote = _FakeRemote(
        topology: HermesRemoteManagementTopology(const []),
      );
      await tester.pumpWidget(_subject(remote: remote, apns: bridge));
      await tester.pumpAndSettle();
      await _tapIssue(tester);
      await tester.pump();
      expect(native.calls, ['requestAuthorization']);
      expect(remote.enrollmentCalls, 0);
      if (loss == 'foreign-cover-return') {
        final navigator = Navigator.of(
          tester.element(find.byType(HermesManagementScreen)),
        );
        unawaited(
          navigator.push<void>(
            MaterialPageRoute(
              builder: (_) => const Scaffold(body: Text('Foreign fixture')),
            ),
          ),
        );
        await tester.pumpAndSettle();
        navigator.pop();
        await tester.pumpAndSettle();
      } else if (loss == 'background-return') {
        for (final state in [
          AppLifecycleState.inactive,
          AppLifecycleState.hidden,
          AppLifecycleState.paused,
          AppLifecycleState.hidden,
          AppLifecycleState.inactive,
          AppLifecycleState.resumed,
        ]) {
          tester.binding.handleAppLifecycleStateChanged(state);
          await tester.pump();
        }
      } else {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      }
      permission.complete(true);
      await tester.pumpAndSettle();
      expect(remote.enrollmentCalls, 0);
      expect(_code('opaque-code'), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      await tester.runAsync(bridge.dispose);
    });
  }

  testWidgets('opening and resuming the screen each load remote status once', (
    tester,
  ) async {
    final remote = _FakeRemote(topology: _oneGatewayTopology());
    await tester.pumpWidget(_subject(remote: remote));
    await tester.pumpAndSettle();

    expect(remote.refreshCalls, 1);
    await _scrollIntoReach(tester, _gatewaySections, 200);
    expect(find.text('General'), findsNothing);
    expect(find.textContaining('Last refreshed'), findsOneWidget);
    expect(find.byKey(const ValueKey('hermes-last-result')), findsNothing);

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pumpAndSettle();
    expect(remote.refreshCalls, 1);

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(remote.refreshCalls, 2);

    final blocked = _FakeRemote(topology: _oneGatewayTopology());
    await tester.pumpWidget(
      _subject(remote: blocked, access: HermesManagementAccess.offline),
    );
    await tester.pumpAndSettle();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pumpAndSettle();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(blocked.refreshCalls, 0);
  });

  testWidgets('an automatic refresh never overlaps a running operation', (
    tester,
  ) async {
    final hold = Completer<void>();
    final remote = _FakeRemote(
      topology: _oneGatewayTopology(),
      heldOperation: HermesManagementOperation.refresh,
      hold: hold,
    );
    await tester.pumpWidget(_subject(remote: remote, cache: _coldCache()));
    await tester.pump();
    expect(remote.refreshCalls, 1);

    // Cold rows are being probed, so they must not claim an unknown status.
    await _scrollIntoReach(tester, find.text('Hermes · Checking...'), 200);
    expect(find.text('Hermes · Checking...'), findsOneWidget);
    expect(find.text('Unknown'), findsNothing);

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pump();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();

    expect(remote.refreshCalls, 1);
    expect(find.byKey(const ValueKey('hermes-last-result')), findsNothing);

    hold.complete();
    await tester.pumpAndSettle();
    expect(find.text('Hermes · Checking...'), findsNothing);
  });

  testWidgets('before any applied list a saved agent without relay status '
      'keeps its card actions, as on master (rule 1)', (tester) async {
    final hold = Completer<void>();
    final remote = _FakeRemote(
      topology: _oneGatewayTopology(),
      heldOperation: HermesManagementOperation.refresh,
      hold: hold,
    );
    await tester.pumpWidget(_subject(remote: remote, cache: _coldCache()));
    await tester.pump();
    await _scrollIntoReach(tester, _gatewayOneCard, 200);

    expect(_gatewayOneCard, findsOneWidget);
    expect(find.text('Hermes · Checking...'), findsOneWidget);
    for (final key in [
      'hermes-gateway-actions-gateway-one',
      'hermes-simple-mode-gateway-one',
    ]) {
      expect(find.byKey(ValueKey(key)), findsOneWidget, reason: key);
    }

    hold.complete();
    await tester.pumpAndSettle();
    await _scrollIntoReach(tester, _gatewaySections, 200);
    expect(
      find.byKey(const ValueKey('hermes-gateway-actions-gateway-one')),
      findsOneWidget,
    );
  });

  testWidgets('leaving and returning lists one agent with a loaded status', (
    tester,
  ) async {
    final remote = _FakeRemote(topology: _oneGatewayTopology());
    await tester.pumpWidget(_subject(remote: remote, cache: _coldCache()));
    await tester.pumpAndSettle();
    expect(remote.refreshCalls, 1);
    await _scrollIntoReach(tester, _gatewaySections, 200);
    expect(_gatewaySections, findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();

    await tester.pumpWidget(_subject(remote: remote, cache: _coldCache()));
    await tester.pumpAndSettle();

    expect(remote.refreshCalls, 2);
    await _scrollIntoReach(tester, _gatewaySections, 200);
    expect(_gatewaySections, findsOneWidget);
    expect(find.text('General'), findsNothing);
    expect(find.textContaining('Unknown'), findsNothing);
    expect(find.textContaining('Connected'), findsOneWidget);
    expect(find.textContaining('Last refreshed'), findsOneWidget);
  });

  testWidgets('shows five agents without any channel controls at scale', (
    tester,
  ) async {
    final remote = _FakeRemote(topology: _stressTopology());
    await tester.pumpWidget(_subject(remote: remote));
    await tester.pumpAndSettle();
    for (var index = 1; index <= 5; index++) {
      final menu = find.byKey(
        ValueKey('hermes-gateway-actions-gateway-shared-$index'),
      );
      await _scrollIntoReach(tester, menu, 200);
      _expectActionReachable(tester, menu);
    }
    expect(find.text('Create channel'), findsNothing);
    expect(
      find.byWidgetPredicate(
        (widget) => widget.key.toString().contains('hermes-channel-actions'),
      ),
      findsNothing,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('all pending dialogs reject a replacement repository', (
    tester,
  ) async {
    for (final action in _PendingDialogAction.values) {
      await _runPendingDialogScenario(
        tester,
        action: action,
        authorityChange: _DialogAuthorityChange.repository,
      );
    }
  });

  testWidgets('all pending dialogs reject departure then ready', (
    tester,
  ) async {
    for (final action in _PendingDialogAction.values) {
      await _runPendingDialogScenario(
        tester,
        action: action,
        authorityChange: _DialogAuthorityChange.departureThenReady,
      );
    }
  });

  testWidgets('all unchanged dialog scopes mutate exactly once', (
    tester,
  ) async {
    for (final action in _PendingDialogAction.values) {
      await _runPendingDialogScenario(
        tester,
        action: action,
        authorityChange: _DialogAuthorityChange.none,
      );
    }
  });

  testWidgets('successful refresh does not claim a change was saved', (
    tester,
  ) async {
    final remote = _FakeRemote(topology: _oneGatewayTopology());
    await tester.pumpWidget(_subject(remote: remote));

    await _refresh(tester);

    expect(find.byKey(const ValueKey('hermes-last-result')), findsNothing);
    expect(find.textContaining('Last refreshed'), findsOneWidget);
    expect(remote.synchronizeCalls, 2);
  });

  testWidgets('refresh reports local chat synchronization still pending', (
    tester,
  ) async {
    final remote = _FakeRemote(
      topology: _oneGatewayTopology(),
      synchronizeResult: false,
    );
    await tester.pumpWidget(_subject(remote: remote));

    await _refresh(tester);

    expect(find.text('General'), findsNothing);
    expect(find.textContaining('Last refreshed'), findsOneWidget);
    expect(
      find.text(
        'The agent list was refreshed, but local chats have not finished '
        'syncing yet.',
      ),
      findsOneWidget,
    );
    expect(remote.synchronizeCalls, 2);
  });

  const reasons = {
    HermesRuntimeSyncStatus.noSession:
        "Agents are listed, but chats can't sync until the relay connects.",
    HermesRuntimeSyncStatus.signingOut:
        'Signing out. Chats will stop syncing on this device.',
    HermesRuntimeSyncStatus.failed:
        'Agents are listed, but syncing chats failed.',
  };
  for (final MapEntry(key: reason, value: message) in reasons.entries) {
    testWidgets('a pending sync banner names its reason: ${reason.name}', (
      tester,
    ) async {
      final remote = _FakeRemote(
        topology: _oneGatewayTopology(),
        synchronizeResult: false,
      );
      await tester.pumpWidget(_subject(remote: remote));
      _recordSync(tester, reason);
      await _refresh(tester);

      final banner = find.byKey(const ValueKey('hermes-last-result'));
      expect(
        find.descendant(of: banner, matching: find.text(message)),
        findsOneWidget,
      );
    });
  }

  testWidgets('an owner change clears the pending sync banner silently', (
    tester,
  ) async {
    final remote = _FakeRemote(
      topology: _oneGatewayTopology(),
      synchronizeResult: false,
    );
    await tester.pumpWidget(_subject(remote: remote));
    _recordSync(tester, HermesRuntimeSyncStatus.ownerChanged);
    await _refresh(tester);

    expect(find.byKey(const ValueKey('hermes-last-result')), findsNothing);
  });

  testWidgets('a later sync through another path clears the pending banner '
      'while the screen stays open (H9)', (tester) async {
    final remote = _FakeRemote(
      topology: _oneGatewayTopology(),
      synchronizeResult: false,
    );
    await tester.pumpWidget(_subject(remote: remote));
    _recordSync(tester, HermesRuntimeSyncStatus.failed);
    await _refresh(tester);
    expect(find.byKey(const ValueKey('hermes-last-result')), findsOneWidget);

    // The home shell, push coordinator or a background send syncs the session.
    _recordSync(tester, HermesRuntimeSyncStatus.synchronized);
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('hermes-last-result')), findsNothing);
    expect(remote.synchronizeCalls, 2);
  });

  testWidgets('mutation keeps its accepted but refresh pending message', (
    tester,
  ) async {
    final remote = _FakeRemote(
      topology: _oneGatewayTopology(),
      synchronizeResult: false,
    );
    await tester.pumpWidget(_subject(remote: remote));
    await _refresh(tester);

    await _controller(tester).createChannel('gateway-one', 'Mutation result');
    await tester.pumpAndSettle();

    expect(
      find.text(
        'The relay accepted the change, but the full list could not be '
        'refreshed yet.',
      ),
      findsOneWidget,
    );
    expect(remote.createdNames, ['Mutation result']);
    expect(remote.synchronizeCalls, 3);
  });

  for (final replaced in [false, true]) {
    testWidgets('recovery block keeps cleanup available, replaced=$replaced', (
      tester,
    ) async {
      final remote = _FakeRemote(topology: _oneGatewayTopology(archived: true));
      final cache = HermesCachedManagementTopology([
        HermesCachedManagementGateway(
          gatewayId: 'gateway-one',
          availability: HermesManagementGatewayAvailability.available,
          recoveryBlocked: true,
          channels: const [],
        ),
      ]);
      await tester.pumpWidget(
        _subject(
          remote: remote,
          cache: cache,
          extraOverrides: [
            hermesMigrationsProvider.overrideWith(
              (_) async => replaced ? {'gateway-one': 'connector'} : {},
            ),
          ],
        ),
      );
      await _refresh(tester);

      expect(find.text('Message recovery needs attention'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('hermes-simple-mode-gateway-one')),
        replaced ? findsNothing : findsOneWidget,
      );
      await _openGatewayMenu(tester);
      expect(find.text('Create channel'), findsNothing);
      _expectMenuItemEnabled(tester, 'Remove this agent', true);
    });
  }

  testWidgets('setup clipboard failure writes a safe event', (tester) async {
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          throw PlatformException(code: 'private_clipboard_failure');
        }
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );
    final now = DateTime.utc(2026, 9, 7, 12);
    final remote = _FakeRemote(
      topology: _oneGatewayTopology(),
      enrollment: HermesRemoteEnrollmentCode(
        code: 'private-enrollment-code',
        expiresAt: now.add(const Duration(seconds: 83)),
      ),
    );
    await tester.pumpWidget(_subject(remote: remote, now: () => now));
    await tester.pumpAndSettle();
    await _confirmIssueEnrollmentCode(tester);
    await tester.pumpAndSettle();
    final copyMessage = find.text('Copy message');
    await _scrollIntoReach(tester, copyMessage, 300);
    await tester.tap(copyMessage);
    await tester.pumpAndSettle();
    expect(
      errorLogs,
      contains(
        allOf(
          contains('event=ui.hermes_setup_copy.failed'),
          contains('errorType=ApplicationError'),
          contains('errorCode=clipboard_write_failed'),
        ),
      ),
    );
    expect(errorLogs.join(), isNot(contains('private-enrollment-code')));
    expect(errorLogs.join(), isNot(contains('hermes gateway enroll')));
    expect(errorLogs.join(), isNot(contains('private_clipboard_failure')));
  });

  testWidgets('shows the real code lifetime and keeps it through refresh', (
    tester,
  ) async {
    final clipboardCalls = <MethodCall>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') clipboardCalls.add(call);
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );
    final now = DateTime.utc(2026, 9, 7, 12);
    final remote = _FakeRemote(
      topology: _oneGatewayTopology(),
      enrollment: HermesRemoteEnrollmentCode(
        code: 'opaque-enrollment-code',
        expiresAt: now.add(const Duration(seconds: 83)),
      ),
    );
    await tester.pumpWidget(_subject(remote: remote, now: () => now));
    await tester.pumpAndSettle();
    await _confirmIssueEnrollmentCode(tester);
    await tester.pumpAndSettle();

    expect(find.text('Expires in 1:23'), findsWidgets);
    expect(_code('opaque-enrollment-code'), findsOneWidget);
    final copyMessage = find.text('Copy message');
    expect(copyMessage, findsOneWidget);
    expect(find.text('Copy'), findsNothing);
    for (final shown in [
      find.text(
        "Your agent uses this one-time code to join your account. It's already in the message below, so you don't need to type it. Send it only to your own agent, not to a group chat.",
      ),
      find.text('One-time code'),
      find.text('Waiting for your agent'),
      find.byKey(const ValueKey('hermes-pairing-after-send')),
      find.byKey(const ValueKey('hermes-pairing-terminal-hint')),
    ]) {
      expect(shown, findsOneWidget);
    }
    for (final old in [
      'Short-lived enrollment code',
      'Run this in POSIX shell or PowerShell',
      'Then restart Hermes separately',
      'After the command and restart finish, choose Refresh agents once.',
    ]) {
      expect(find.text(old), findsNothing);
    }
    expect(find.textContaining('cmd.exe'), findsNothing);

    final message = tester
        .widget<SelectableText>(
          find.descendant(
            of: find.byKey(const ValueKey('hermes-pairing-message')),
            matching: find.byType(SelectableText),
          ),
        )
        .data!;
    expect(
      message.split('\n'),
      containsAllInOrder([
        "hermes config set --force gateway.idp.token_url 'https://relay.example.test/api/relay/idp'",
        "hermes gateway enroll --token 'opaque-enrollment-code' "
            "--connector-url 'wss://relay.example.test/api/relay'",
      ]),
    );
    expect(message, isNot(contains('; hermes')));
    expect(message, isNot(contains('gateway restart')));
    expect(
      tester
          .widget<Text>(find.byKey(const ValueKey('hermes-pairing-after-send')))
          .data,
      allOf(
        contains('/${String.fromCharCode(0x2060)}restart'),
        contains('hermes gateway restart'),
      ),
    );
    expect(clipboardCalls, isEmpty);

    await _scrollIntoReach(tester, copyMessage, 300);
    await tester.tap(copyMessage);
    await tester.pump();
    expect(clipboardCalls, hasLength(1));
    expect(clipboardCalls.single.arguments, containsPair('text', message));

    await _scrollIntoReach(
      tester,
      find.byKey(const ValueKey('hermes-refresh-agents')),
      300,
    );
    await tester.tap(find.byKey(const ValueKey('hermes-refresh-agents')));
    await tester.pumpAndSettle();
    await _scrollIntoReach(tester, _code('opaque-enrollment-code'), -300);
    expect(_code('opaque-enrollment-code'), findsOneWidget);

    final close = find.byKey(const ValueKey('hermes-close-setup'));
    await _scrollIntoReach(tester, close, 300);
    await tester.tap(close);
    await tester.pump();
    expect(_code('opaque-enrollment-code'), findsNothing);
  });

  for (final (name, relay) in [
    ('unusable', 'http://relay.example.test/api'),
    ('missing', null),
  ]) {
    testWidgets('explains the code when the relay address is $name', (
      tester,
    ) async {
      final clipboardCalls = <MethodCall>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') clipboardCalls.add(call);
          return null;
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        ),
      );
      final now = DateTime.utc(2026, 9, 7, 12);
      final remote = _FakeRemote(
        topology: _oneGatewayTopology(),
        enrollment: HermesRemoteEnrollmentCode(
          code: 'opaque-enrollment-code',
          expiresAt: now.add(const Duration(seconds: 83)),
        ),
      );
      await tester.pumpWidget(
        _subject(remote: remote, now: () => now, relay: relay),
      );
      await tester.pumpAndSettle();
      await _confirmIssueEnrollmentCode(tester);
      await tester.pumpAndSettle();

      expect(
        find.text('Your agent uses this one-time code to join your account.'),
        findsOneWidget,
      );
      expect(find.text('One-time code'), findsOneWidget);
      expect(find.text('Waiting for your agent'), findsOneWidget);
      expect(find.text('Waiting'), findsNothing);
      expect(
        tester
            .widget<Text>(
              find.byKey(const ValueKey('hermes-enrollment-countdown')),
            )
            .data,
        'Expires in 1:23',
      );
      expect(
        find.text(
          'The enrollment command is unavailable because the Hermes relay address is missing or invalid.',
        ),
        findsOneWidget,
      );
      expect(find.textContaining('hermes gateway'), findsNothing);
      expect(find.textContaining('hermes config'), findsNothing);
      for (final key in [
        'hermes-tool-progress-tip',
        'hermes-pairing-message',
        'hermes-pairing-after-send',
        'hermes-pairing-terminal-hint',
      ]) {
        expect(find.byKey(ValueKey(key)), findsNothing);
      }

      expect(find.text('Copy'), findsOneWidget);
      await tester.ensureVisible(find.text('Copy'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Copy'));
      await tester.pump();
      expect(
        clipboardCalls.single.arguments,
        containsPair('text', 'opaque-enrollment-code'),
      );
      expect(errorLogs.join(), isNot(contains('opaque-enrollment-code')));

      final close = find.byKey(const ValueKey('hermes-close-setup'));
      await tester.ensureVisible(close);
      await tester.pumpAndSettle();
      await tester.tap(close);
      await tester.pump();
      expect(_code('opaque-enrollment-code'), findsNothing);
    });
  }

  testWidgets('a command block without a copy callback offers no action', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    for (final responsive in [false, true]) {
      await tester.pumpWidget(
        createTestApp(
          overrides: const [],
          child: Material(
            child: HermesCommandBlock(
              label: 'One-time code',
              command: 'opaque-enrollment-code',
              copyLabel: 'Copy',
              copySemanticLabel: 'Copy the code',
              responsiveHeader: responsive,
            ),
          ),
        ),
      );
      expect(find.text('One-time code'), findsOneWidget);
      expect(_code('opaque-enrollment-code'), findsOneWidget);
      expect(find.byType(TextButton), findsNothing);
      expect(find.text('Copy'), findsNothing);
      expect(find.bySemanticsLabel('Copy the code'), findsNothing);
      expect(
        find.semantics.byPredicate((node) => node.flagsCollection.isButton),
        findsNothing,
      );
    }
    semantics.dispose();
  });

  testWidgets('a real length enrollment token stays selectable and readable', (
    tester,
  ) async {
    final token = 'a' * 180;
    final now = DateTime.utc(2026, 9, 7, 12);
    final remote = _FakeRemote(
      topology: _oneGatewayTopology(),
      enrollment: HermesRemoteEnrollmentCode(
        code: token,
        expiresAt: now.add(const Duration(minutes: 5)),
      ),
    );
    await tester.pumpWidget(_subject(remote: remote, now: () => now));
    await tester.pumpAndSettle();
    await _confirmIssueEnrollmentCode(tester);
    await tester.pumpAndSettle();

    final code = find.byWidgetPredicate(
      (widget) => widget is SelectableText && widget.data == token,
    );
    expect(code, findsOneWidget);
    final text = tester.widget<SelectableText>(code);
    expect(text.style?.fontSize, greaterThanOrEqualTo(12));
    expect(tester.getSize(code).height, greaterThan(20));
    expect(tester.takeException(), isNull);
  });

  testWidgets('expiry removes the code without waiting in real time', (
    tester,
  ) async {
    final now = DateTime.utc(2026, 9, 7, 12);
    late void Function() expire;
    final remote = _FakeRemote(
      topology: _oneGatewayTopology(),
      enrollment: HermesRemoteEnrollmentCode(
        code: 'expiring-code',
        expiresAt: now.add(const Duration(seconds: 83)),
      ),
    );
    await tester.pumpWidget(
      _subject(
        remote: remote,
        now: () => now,
        timerFactory: (duration, callback) {
          expect(duration, const Duration(seconds: 83));
          expire = callback;
          return _TestTimer();
        },
      ),
    );
    await tester.pumpAndSettle();
    await _confirmIssueEnrollmentCode(tester);
    await tester.pumpAndSettle();
    expect(_code('expiring-code'), findsOneWidget);

    expire();
    await tester.pump();

    expect(_code('expiring-code'), findsNothing);
    expect(find.textContaining('This enrollment code expired'), findsOneWidget);
  });

  for (final (name, expired, relay) in [
    ('with an unused lifetime', false, 'https://relay.example.test/api'),
    ('after its code expired', true, 'https://relay.example.test/api'),
    ('without a relay address', false, null),
  ]) {
    testWidgets('a joined agent $name is restarted, not set up again', (
      tester,
    ) async {
      final clipboardCalls = <MethodCall>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') clipboardCalls.add(call);
          return null;
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        ),
      );
      final now = DateTime.utc(2026, 9, 7, 12);
      late void Function() expire;
      final remote = _FakeRemote(
        topology: _oneGatewayTopology(),
        enrollment: HermesRemoteEnrollmentCode(
          code: 'opaque-enrollment-code',
          expiresAt: now.add(const Duration(seconds: 83)),
        ),
      );
      await tester.pumpWidget(
        _subject(
          remote: remote,
          now: () => now,
          relay: relay,
          timerFactory: (_, callback) {
            expire = callback;
            return _TestTimer();
          },
        ),
      );
      await tester.pumpAndSettle();
      await _confirmIssueEnrollmentCode(tester);
      await tester.pumpAndSettle();
      expect(_code('opaque-enrollment-code'), findsOneWidget);
      if (expired) {
        expire();
        await tester.pump();
        expect(
          find.textContaining('This enrollment code expired'),
          findsOneWidget,
        );
      }

      final refresh = find.byKey(const ValueKey('hermes-refresh-agents'));
      remote.topology = _twoGatewayTopology();
      await _scrollIntoReach(tester, refresh, 300);
      await tester.tap(refresh);
      await tester.pumpAndSettle();

      final joined = find.byKey(const ValueKey('hermes-pairing-joined'));
      final chat = find.byKey(const ValueKey('hermes-restart-chat'));
      final computer = find.byKey(const ValueKey('hermes-restart-computer'));
      final agentError = find.text(
        "Did your agent report an error? Ask it to run both commands from your message again right away. If that doesn't work, choose Close setup and create a new code.",
      );
      await _scrollIntoReach(tester, joined, -300);
      for (final shown in [
        find.text(
          'Your agent has joined your account. One step is left: restart it so it can connect.',
        ),
        find.text('Waiting for your agent'),
        find.descendant(of: chat, matching: _code('/restart')),
        find.descendant(
          of: computer,
          matching: _code('hermes gateway restart'),
        ),
        find.text(
          "Then choose Refresh agents below. If your agent doesn't come back, start Hermes again on its computer.",
        ),
        agentError,
      ]) {
        expect(shown, findsOneWidget);
      }
      for (final gone in [
        find.textContaining('opaque-enrollment-code'),
        find.textContaining('hermes gateway enroll'),
        find.textContaining('This enrollment code expired'),
        find.textContaining('The enrollment command is unavailable'),
        find.text('Create enrollment code'),
        find.byKey(const ValueKey('hermes-issue-enrollment-code')),
        find.byKey(const ValueKey('hermes-enrollment-countdown')),
      ]) {
        expect(gone, findsNothing);
      }

      expect(clipboardCalls, isEmpty);
      for (final (block, command) in [
        (chat, '/restart'),
        (computer, 'hermes gateway restart'),
      ]) {
        clipboardCalls.clear();
        final copy = find.descendant(of: block, matching: find.text('Copy'));
        await _scrollIntoReach(tester, copy, 300);
        await tester.tap(copy);
        await tester.pump();
        expect(clipboardCalls.single.arguments, containsPair('text', command));
      }

      remote.topology = _twoGatewayTopology(secondConnected: true);
      await _scrollIntoReach(tester, refresh, 300);
      await tester.tap(refresh);
      await tester.pumpAndSettle();
      final connected = find.byKey(
        const ValueKey('hermes-enrollment-connected'),
      );
      await _scrollIntoReach(tester, connected, -300);
      expect(connected, findsOneWidget);
      for (final gone in [joined, chat, computer, agentError]) {
        expect(gone, findsNothing);
      }
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('close fences a late enrollment result', (tester) async {
    final pending = Completer<HermesRemoteEnrollmentCode>();
    final remote = _FakeRemote(
      topology: _oneGatewayTopology(),
      pendingEnrollment: pending,
    );
    await tester.pumpWidget(_subject(remote: remote));
    await tester.pumpAndSettle();
    await _confirmIssueEnrollmentCode(tester);
    // The mint never completes here, so the button keeps an endless spinner
    // and only bounded pumps can retire the dialog route.
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(find.byKey(const ValueKey('hermes-close-setup')));
    await tester.pump();
    expect(find.byKey(const ValueKey('hermes-enrollment-panel')), findsNothing);

    pending.complete(
      HermesRemoteEnrollmentCode(
        code: 'late-secret-code',
        expiresAt: DateTime.utc(2030),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('late-secret-code'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('an unknown issuance stays visibly uncertain', (tester) async {
    final remote = _FakeRemote(
      topology: _oneGatewayTopology(),
      enrollmentError: StateError('redacted'),
    );
    await tester.pumpWidget(_subject(remote: remote));
    await tester.pumpAndSettle();
    await _confirmIssueEnrollmentCode(tester);
    await tester.pumpAndSettle();

    expect(find.text('The code request is uncertain'), findsOneWidget);
    expect(find.textContaining('redacted'), findsNothing);
    expect(find.textContaining('hermes gateway enroll'), findsNothing);
  });

  testWidgets('a failed refresh keeps readable last-known remote data', (
    tester,
  ) async {
    final remote = _FakeRemote(topology: _oneGatewayTopology());
    await tester.pumpWidget(_subject(remote: remote));
    await _refresh(tester);
    expect(find.text('General'), findsNothing);

    remote.refreshError = StateError('private server detail');
    await _refresh(tester);

    expect(find.text('General'), findsNothing);
    expect(find.textContaining('Last known from'), findsOneWidget);
    expect(find.textContaining('private server detail'), findsNothing);
  });

  testWidgets('cold offline data omits unobserved remote dates', (
    tester,
  ) async {
    final cache = HermesCachedManagementTopology([
      HermesCachedManagementGateway(
        gatewayId: 'gateway-one',
        availability: HermesManagementGatewayAvailability.available,
        recoveryBlocked: false,
        channels: const [
          HermesCachedManagementChannel(
            gatewayId: 'gateway-one',
            channelId: 'cached-channel',
            displayName: 'Saved planning',
            availability: HermesManagementChannelAvailability.available,
            localConversationId: 42,
          ),
        ],
      ),
    ]);
    await tester.pumpWidget(
      _subject(
        remote: _FakeRemote(topology: _oneGatewayTopology()),
        access: HermesManagementAccess.offline,
        cache: cache,
      ),
    );
    await tester.pump();
    // The pairing row sits above the list; bring the saved channel into view.
    // A row without relay status has no actions, so find the card itself.
    await _scrollIntoReach(tester, _gatewayOneCard, 120);

    expect(find.text('Saved planning'), findsNothing);
    expect(
      find.text('Saved on this device · remote status unknown'),
      findsOneWidget,
    );
    expect(find.text('Hermes · Unknown'), findsOneWidget);
    expect(find.textContaining('Added'), findsNothing);
  });

  testWidgets('an empty successful refresh is explicit', (tester) async {
    final remote = _FakeRemote(
      topology: HermesRemoteManagementTopology(const []),
    );
    await tester.pumpWidget(_subject(remote: remote));
    await _refresh(tester);

    expect(find.text('No agents were found.'), findsOneWidget);
  });

  testWidgets('all access gates show bounded help without retrying', (
    tester,
  ) async {
    final expected = <HermesManagementAccess, String>{
      HermesManagementAccess.unconfigured:
          'Hermes relay is not configured for this app.',
      HermesManagementAccess.backendUnavailable:
          'Hermes could not complete this action right now.',
      HermesManagementAccess.signedOut:
          'Your Hermes session is no longer signed in.',
      HermesManagementAccess.partitionPreparing:
          'Your local account data is still getting ready.',
      HermesManagementAccess.partitionBlocked:
          'An account change is in progress.',
      HermesManagementAccess.departureFenced:
          'An account change is in progress.',
      HermesManagementAccess.accountDeleting: 'This account is being deleted.',
      HermesManagementAccess.offline: 'You are offline.',
    };

    for (final entry in expected.entries) {
      final remote = _FakeRemote(topology: _oneGatewayTopology());
      await tester.pumpWidget(
        _subject(
          remote: remote,
          access: entry.key,
          extraOverrides: [
            localDataIdentityProvider.overrideWith(
              () => _Identity(LocalDataIdentity.authenticated('legacy')),
            ),
          ],
        ),
      );
      await tester.pump();
      await _scrollIntoReach(
        tester,
        find.byKey(const ValueKey('hermes-refresh-agents')),
        200,
      );
      expect(find.textContaining(entry.value), findsOneWidget);
      expect(
        tester
            .widget<TextButton>(
              find.byKey(const ValueKey('hermes-refresh-agents')),
            )
            .onPressed,
        isNull,
      );
      expect(remote.refreshCalls, 0);
    }
  });

  testWidgets('renders all accents in light and dark with reduced motion', (
    tester,
  ) async {
    for (final brightness in Brightness.values) {
      for (final accent in AccentPresets.all) {
        final remote = _FakeRemote(topology: _oneGatewayTopology());
        await tester.pumpWidget(
          _subject(
            remote: remote,
            theme: AppTheme.fromSeed(accent.color, brightness),
            wrap: (child) => MediaQuery(
              data: const MediaQueryData(disableAnimations: true),
              child: child,
            ),
          ),
        );
        await _controller(tester).refresh();
        await tester.pump();
        await tester.scrollUntilVisible(
          _gatewaySections,
          200,
          scrollable: _managementScrollable,
        );
        expect(find.byType(HermesManagementScreen), findsOneWidget);
        expect(find.text('General'), findsNothing);
        expect(tester.takeException(), isNull);
      }
    }
  });

  testWidgets('narrow Arabic at 2x text keeps first and last controls usable', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(320, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final remote = _FakeRemote(topology: _oneGatewayTopology());
    await tester.pumpWidget(
      _subject(
        remote: remote,
        locale: const Locale('ar'),
        wrap: (child) => MediaQuery(
          data: const MediaQueryData(
            size: Size(320, 640),
            textScaler: TextScaler.linear(2),
            viewInsets: EdgeInsets.only(bottom: 240),
            disableAnimations: true,
          ),
          child: child,
        ),
      ),
    );
    await tester.pump();
    expect(tester.takeException(), isNull);

    await _openSimple(tester);
    await _scrollIntoReach(
      tester,
      find.byKey(const ValueKey('hermes-issue-enrollment-code')),
      200,
    );
    _expectReachable(
      tester,
      find.byKey(const ValueKey('hermes-issue-enrollment-code')),
    );
    await _scrollIntoReach(
      tester,
      find.byKey(const ValueKey('hermes-refresh-agents')),
      250,
    );
    _expectReachable(
      tester,
      find.byKey(const ValueKey('hermes-refresh-agents')),
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('dialog creation failure terminates the rename attempt in logs', (
    tester,
  ) async {
    await initTestPreferences();
    final lines = captureServiceFailureLogs();
    late WidgetRef renameRef;
    await tester.pumpWidget(
      _subject(
        remote: _FakeRemote(topology: _oneGatewayTopology()),
        wrap: (child) => Consumer(
          builder: (context, ref, _) {
            renameRef = ref;
            return child;
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    // This context has localization but no Navigator ancestor.
    final context = tester.element(find.byType(ScaffoldMessenger));
    await renameAgent(
      context,
      renameRef,
      'gateway-one',
      'private-name-sentinel',
    );
    expect(
      lines,
      contains(
        allOf(
          contains('event=model.agent_rename.failed'),
          contains('phase=dialog'),
          contains('gatewayRef='),
          contains('errorCode='),
          contains('errorRuntimeType='),
        ),
      ),
    );
    expect(lines.join(), isNot(contains('private-name-sentinel')));
  });

  testWidgets('Linux rename attempts log before dialog and on cancellation', (
    tester,
  ) async {
    await initTestPreferences();
    PlatformUI.debugIsDesktopOverride = true;
    addTearDown(() => PlatformUI.debugIsDesktopOverride = null);
    final lines = captureServiceFailureLogs();
    await tester.pumpWidget(
      _subject(remote: _FakeRemote(topology: _oneGatewayTopology())),
    );
    await tester.pumpAndSettle();
    await _openGatewayMenu(tester);
    await tester.tap(find.text('Rename'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('agent-rename-field')), findsOneWidget);
    expect(
      lines,
      contains(
        allOf(
          contains('event=model.agent_rename.started'),
          contains('gatewayRef='),
        ),
      ),
    );
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(
      lines,
      contains(
        allOf(
          contains('event=model.agent_rename.cancelled'),
          contains('reason=dismissed'),
        ),
      ),
    );
  });

  testWidgets(
    'rename save failure is visible and logs only the target and code',
    (tester) async {
      final lines = captureServiceFailureLogs();
      await tester.pumpWidget(
        _subject(
          remote: _FakeRemote(topology: _oneGatewayTopology()),
          extraOverrides: [
            localDataSharedPreferencesProvider.overrideWith((
              ref,
              identity,
            ) async {
              throw StateError('private-failure-content');
            }),
          ],
        ),
      );
      await tester.pumpAndSettle();
      await _openGatewayMenu(tester);
      await tester.tap(find.text('Rename'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('agent-rename-field')),
        'private-name-sentinel',
      );
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      expect(find.byType(MaterialBanner), findsOneWidget);
      expect(
        lines,
        contains(
          allOf(
            contains('event=model.agent_rename.failed'),
            contains('phase=save'),
            contains('gatewayRef='),
            contains('errorCode='),
            contains('errorRuntimeType='),
          ),
        ),
      );
      expect(lines, isNot(contains(contains('event=model.agent_rename.ok'))));
      expect(lines.join(), isNot(contains('private-name-sentinel')));
      expect(lines.join(), isNot(contains('private-failure-content')));
    },
  );

  for (final reloadSettings in [false, true]) {
    testWidgets(
      'rename survives background refreshes, settings reload=$reloadSettings',
      (tester) async {
        await initTestPreferences();
        final lines = captureServiceFailureLogs();
        final remote = _FakeRemote(topology: _oneGatewayTopology());
        await tester.pumpWidget(_subject(remote: remote));
        await tester.pumpAndSettle();
        final scope = ProviderScope.containerOf(
          tester.element(find.byType(HermesManagementScreen)),
        );
        await _openGatewayMenu(tester);
        await tester.tap(find.text('Rename'));
        await tester.pumpAndSettle();
        final field = find.byKey(const ValueKey('agent-rename-field'));
        await tester.enterText(field, 'private-refresh-name');
        if (reloadSettings) {
          scope.invalidate(modelSettingsProvider);
          await tester.pumpAndSettle();
        }
        remote.heldOperation = HermesManagementOperation.refresh;
        for (var refresh = 0; refresh < 3; refresh++) {
          remote.hold = Completer<void>();
          final pending = _controller(tester).refresh();
          await tester.pump();
          expect(field, findsOneWidget);
          expect(
            tester.widget<TextField>(field).controller!.text,
            'private-refresh-name',
          );
          if (refresh == 2) {
            // Save while another refresh still owns the management operation.
            await tester.tap(find.text('Save'));
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 300));
            expect(lines, contains(contains('event=model.agent_rename.ok')));
          }
          remote.hold!.complete();
          await pending;
          await tester.pumpAndSettle();
        }
        expect(
          scope
              .read(modelSettingsProvider.notifier)
              .agentPreferences
              .name('gateway-one'),
          'private-refresh-name',
        );
        scope.invalidate(modelSettingsProvider);
        await tester.pumpAndSettle();
        expect(find.text('private-refresh-name'), findsOneWidget);
        expect(lines, contains(contains('event=model.agent_rename.ok')));
        expect(
          lines,
          isNot(contains(contains('event=model.agent_rename.cancelled'))),
        );
        expect(lines.join(), isNot(contains('private-refresh-name')));
      },
    );
  }

  for (final switchAccount in [true, false]) {
    testWidgets(
      'rename rejects retired account authority, switch=$switchAccount',
      (tester) async {
        await initTestPreferences();
        final lines = captureServiceFailureLogs();
        await tester.pumpWidget(
          _subject(remote: _FakeRemote(topology: _oneGatewayTopology())),
        );
        await tester.pumpAndSettle();
        final scope = ProviderScope.containerOf(
          tester.element(find.byType(HermesManagementScreen)),
        );
        final identity = scope.read(localDataIdentityProvider);
        await _openGatewayMenu(tester);
        await tester.tap(find.text('Rename'));
        await tester.pumpAndSettle();
        await tester.enterText(
          find.byKey(const ValueKey('agent-rename-field')),
          'private-account-name',
        );
        if (switchAccount) {
          scope
              .read(localDataIdentityProvider.notifier)
              .setForTesting(
                LocalDataIdentity.authenticated('another-account'),
              );
        } else {
          final barrier = scope.read(localDataWorkAdmissionBarrierProvider);
          await barrier.closeAndWait();
          barrier.open(identity);
        }
        await tester.pumpAndSettle();
        await tester.tap(find.text('Save'));
        await tester.pumpAndSettle();
        expect(
          find.text(
            'An account change is in progress. Hermes management is paused.',
          ),
          findsOneWidget,
        );
        expect(
          scope
              .read(modelSettingsProvider.notifier)
              .agentPreferences
              .name('gateway-one'),
          isNull,
        );
        expect(
          lines,
          contains(
            allOf(
              contains('event=model.agent_rename.cancelled'),
              contains('reason=owner_changed'),
              contains('elapsedMs='),
            ),
          ),
        );
        expect(lines, isNot(contains(contains('event=model.agent_rename.ok'))));
        expect(lines.join(), isNot(contains('private-account-name')));
      },
    );
  }

  testWidgets('removed rename target cancels with visible feedback', (
    tester,
  ) async {
    await initTestPreferences();
    final lines = captureServiceFailureLogs();
    final remote = _FakeRemote(topology: _oneGatewayTopology());
    await tester.pumpWidget(_subject(remote: remote));
    await tester.pumpAndSettle();
    final scope = ProviderScope.containerOf(
      tester.element(find.byType(HermesManagementScreen)),
    );
    await _openGatewayMenu(tester);
    await tester.tap(find.text('Rename'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('agent-rename-field')),
      'private-removed-name',
    );
    remote.topology = HermesRemoteManagementTopology(const []);
    await _controller(tester).refresh();
    await tester.pumpAndSettle();
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(
      find.text('The selected relay item was already gone.'),
      findsOneWidget,
    );
    expect(
      scope
          .read(modelSettingsProvider.notifier)
          .agentPreferences
          .name('gateway-one'),
      isNull,
    );
    expect(
      lines,
      contains(
        allOf(
          contains('event=model.agent_rename.cancelled'),
          contains('reason=target_removed'),
          contains('gatewayRef='),
          contains('elapsedMs='),
        ),
      ),
    );
    expect(lines, isNot(contains(contains('event=model.agent_rename.ok'))));
    expect(lines.join(), isNot(contains('private-removed-name')));
  });

  testWidgets('relay menu rename updates the real settings heading and card', (
    tester,
  ) async {
    await initTestPreferences();
    PlatformUI.debugIsDesktopOverride = true;
    addTearDown(() => PlatformUI.debugIsDesktopOverride = null);
    final lines = captureServiceFailureLogs();
    final remote = _FakeRemote(topology: _oneGatewayTopology());
    await tester.pumpWidget(_subject(remote: remote));
    await tester.pumpAndSettle();
    final scope = ProviderScope.containerOf(
      tester.element(find.byType(HermesManagementScreen)),
    );
    await _openGatewayMenu(tester);
    await tester.tap(find.text('Rename'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('agent-rename-field')),
      'Travel agent',
    );
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(find.text('TRAVEL AGENT'), findsOneWidget);
    expect(find.text('Travel agent'), findsOneWidget);
    expect(
      scope
          .read(modelSettingsProvider.notifier)
          .agentPreferences
          .name('gateway-one'),
      'Travel agent',
    );
    expect(remote.revokedGateways, isEmpty);
    await _controller(tester).refresh();
    scope.invalidate(modelSettingsProvider);
    await tester.pumpAndSettle();
    expect(find.text('TRAVEL AGENT'), findsOneWidget);
    expect(lines, contains(contains('event=model.agent_rename.ok')));
    expect(lines.join(), isNot(contains('Travel agent')));
  });

  testWidgets('keyboard operates refresh and revoke and restores focus', (
    tester,
  ) async {
    PlatformUI.debugIsDesktopOverride = true;
    final remote = _FakeRemote(topology: _oneGatewayTopology());
    await tester.pumpWidget(_subject(remote: remote));
    await tester.pumpAndSettle();
    final refresh = find.byKey(const ValueKey('hermes-refresh-agents'));
    await _tabTo(tester, refresh);
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pumpAndSettle();
    expect(remote.refreshCalls, 2);

    final menu = find.byKey(
      const ValueKey('hermes-gateway-actions-gateway-one'),
    );
    await _tabTo(tester, menu);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(find.text('Create channel'), findsNothing);
    expect(find.text('Remove this agent'), findsOneWidget);
    expect(find.text('Rename'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('hermes-dialog-confirm')), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(_hasPrimaryFocusWithin(menu), isTrue);

    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    await _tabTo(tester, find.byKey(const ValueKey('hermes-dialog-confirm')));
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(remote.revokedGateways, ['gateway-one']);
    expect(tester.takeException(), isNull);
  });

  testWidgets('the first enrollment mints without a duplicate warning', (
    tester,
  ) async {
    final remote = _FakeRemote(
      topology: HermesRemoteManagementTopology(const []),
    );
    await tester.pumpWidget(_subject(remote: remote));
    await tester.pumpAndSettle();

    await _tapIssue(tester);
    await tester.pumpAndSettle();

    expect(find.text('Create a second agent?'), findsNothing);
    expect(remote.enrollmentCalls, 1);
    expect(_code('opaque-code'), findsOneWidget);
  });

  testWidgets(
    'session names an unreadable agent until a new empty read proves otherwise',
    (tester) async {
      final remote = _FakeRemote(
        topology: HermesRemoteManagementTopology(const []),
      );
      await tester.pumpWidget(_subject(remote: remote));
      await tester.pumpAndSettle();
      expect(remote.refreshCalls, 1);

      final container = ProviderScope.containerOf(
        tester.element(find.byType(HermesManagementScreen)),
      );
      // The session publishes names even when a channel read yields no row.
      container
          .read(hermesRelayObservationProvider.notifier)
          .markTopologyApplied({'gateway-one'});
      await tester.pumpAndSettle();
      expect(_gatewayOneCard, findsNothing);

      await _tapIssue(tester);
      await tester.pumpAndSettle();
      expect(remote.enrollmentCalls, 0);
      expect(find.text('Create a second agent?'), findsOneWidget);
      expect(remote.refreshCalls, 1);

      await tester.tap(
        find.byKey(const ValueKey('hermes-enroll-duplicate-cancel')),
      );
      await tester.pumpAndSettle();
      await _refresh(tester);
      expect(remote.refreshCalls, 2);

      await _tapIssue(tester);
      await tester.pumpAndSettle();
      expect(find.text('Create a second agent?'), findsNothing);
      expect(remote.enrollmentCalls, 1);
      expect(_code('opaque-code'), findsOneWidget);
    },
  );

  testWidgets('enrollment warns while replacing an earlier empty read', (
    tester,
  ) async {
    final remote = _FakeRemote(
      topology: HermesRemoteManagementTopology(const []),
    );
    await tester.pumpWidget(_subject(remote: remote));
    await tester.pumpAndSettle();
    expect(remote.refreshCalls, 1);

    final hold = Completer<void>();
    remote
      ..heldOperation = HermesManagementOperation.refresh
      ..hold = hold;
    final refresh = find.byKey(const ValueKey('hermes-refresh-agents'));
    await tester.ensureVisible(refresh);
    await tester.pumpAndSettle();
    await tester.tap(refresh);
    await tester.pump();
    expect(remote.refreshCalls, 2);
    expect(hold.isCompleted, isFalse);

    await _tapIssue(tester);
    // The pending list read keeps the progress indicator animating.
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Create a second agent?'), findsOneWidget);
    expect(remote.enrollmentCalls, 0);

    await tester.tap(
      find.byKey(const ValueKey('hermes-enroll-duplicate-cancel')),
    );
    hold.complete();
    await tester.pumpAndSettle();
  });

  for (final wasFresh in [false, true]) {
    testWidgets(
      'enrollment warns after a failed empty read (prior read=$wasFresh)',
      (tester) async {
        final logs = captureServiceFailureLogs();
        final remote = _FakeRemote(
          topology: HermesRemoteManagementTopology(const []),
        );
        final error = TimeoutException('management list');
        if (!wasFresh) remote.refreshError = error;
        await tester.pumpWidget(_subject(remote: remote));
        await tester.pumpAndSettle();
        if (wasFresh) {
          remote.refreshError = error;
          await _refresh(tester);
        }

        expect(remote.refreshCalls, wasFresh ? 2 : 1);
        expect(
          logs.join('\n'),
          contains('reason=retained_after_refresh_error'),
        );
        await _tapIssue(tester);
        await tester.pumpAndSettle();

        expect(find.text('Create a second agent?'), findsOneWidget);
        expect(remote.enrollmentCalls, 0);
      },
    );
  }

  testWidgets('enrollment warns after a partial read with no readable agents', (
    tester,
  ) async {
    final remote = _FakeRemote(
      topology: HermesRemoteManagementTopology(
        const [],
        gatewayListIsComplete: false,
      ),
    );
    await tester.pumpWidget(_subject(remote: remote));
    await tester.pumpAndSettle();
    expect(remote.refreshCalls, 1);

    await _tapIssue(tester);
    await tester.pumpAndSettle();

    expect(find.text('Create a second agent?'), findsOneWidget);
    expect(remote.enrollmentCalls, 0);
  });

  testWidgets(
    'enrollment warns when the remote agent is hidden from the list',
    (tester) async {
      final remote = _FakeRemote(topology: _oneGatewayTopology());
      await tester.pumpWidget(
        _subject(
          remote: remote,
          cache: HermesCachedManagementTopology(
            const [],
            excludedGatewayIds: const {'gateway-one'},
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(_gatewayOneCard, findsNothing);
      expect(remote.refreshCalls, 1);

      await _tapIssue(tester);
      await tester.pumpAndSettle();

      expect(find.text('Create a second agent?'), findsOneWidget);
      expect(remote.enrollmentCalls, 0);
    },
  );

  testWidgets('an existing agent warns before a second enrollment code', (
    tester,
  ) async {
    final remote = _FakeRemote(topology: _oneGatewayTopology());
    await tester.pumpWidget(_subject(remote: remote));
    await tester.pumpAndSettle();

    await _tapIssue(tester);
    await tester.pumpAndSettle();

    expect(find.text('Create a second agent?'), findsOneWidget);
    expect(
      find.textContaining('Every enrollment code creates a NEW agent'),
      findsOneWidget,
    );
    expect(remote.enrollmentCalls, 0);
  });

  testWidgets('cancelling or dismissing the warning mints nothing', (
    tester,
  ) async {
    final remote = _FakeRemote(topology: _oneGatewayTopology());
    await tester.pumpWidget(_subject(remote: remote));
    await tester.pumpAndSettle();

    await _tapIssue(tester);
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey('hermes-enroll-duplicate-cancel')),
    );
    await tester.pumpAndSettle();

    expect(find.text('Create a second agent?'), findsNothing);
    expect(remote.enrollmentCalls, 0);
    expect(_code('opaque-code'), findsNothing);
    expect(find.byKey(const ValueKey('hermes-last-result')), findsNothing);

    // A barrier dismiss or a back gesture answers with no value at all, which
    // must not read as consent.
    await _tapIssue(tester);
    await tester.pumpAndSettle();
    Navigator.of(
      tester.element(
        find.byKey(const ValueKey('hermes-enroll-duplicate-confirm')),
      ),
    ).pop();
    await tester.pumpAndSettle();

    expect(find.text('Create a second agent?'), findsNothing);
    expect(remote.enrollmentCalls, 0);
    expect(_code('opaque-code'), findsNothing);
    expect(find.byKey(const ValueKey('hermes-last-result')), findsNothing);
  });

  testWidgets('confirming the warning mints exactly one code', (tester) async {
    final remote = _FakeRemote(topology: _oneGatewayTopology());
    await tester.pumpWidget(_subject(remote: remote));
    await tester.pumpAndSettle();

    await _tapIssue(tester);
    await tester.pumpAndSettle();

    // A deliberate, slow press: an action that fired on pointer-down would
    // mint before the release and could mint twice.
    final gesture = await tester.startGesture(
      tester.getCenter(
        find.byKey(const ValueKey('hermes-enroll-duplicate-confirm')),
      ),
    );
    await tester.pump(const Duration(milliseconds: 80));
    await tester.pump(const Duration(milliseconds: 80));
    await gesture.up();
    await tester.pumpAndSettle();

    expect(remote.enrollmentCalls, 1);
    expect(_code('opaque-code'), findsOneWidget);
    expect(find.text('Create a second agent?'), findsNothing);
  });

  testWidgets('the removal offer needs exactly one proven offline agent', (
    tester,
  ) async {
    Future<void> check(
      String reason, {
      required _FakeRemote remote,
      required bool offered,
      HermesCachedManagementTopology? cache,
      Completer<void>? release,
    }) async {
      await tester.pumpWidget(_subject(remote: remote, cache: cache));
      if (release == null) {
        await tester.pumpAndSettle();
      } else {
        await tester.pump();
      }
      await _tapIssue(tester);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));

      expect(
        find.text('Create a second agent?'),
        findsOneWidget,
        reason: reason,
      );
      expect(
        find.byKey(const ValueKey('hermes-enroll-duplicate-revoke')),
        offered ? findsOneWidget : findsNothing,
        reason: reason,
      );
      expect(
        find.textContaining('currently not connected'),
        offered ? findsOneWidget : findsNothing,
        reason: reason,
      );

      await tester.tap(
        find.byKey(const ValueKey('hermes-enroll-duplicate-cancel')),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(remote.enrollmentCalls, 0, reason: reason);
      expect(remote.revokedGateways, isEmpty, reason: reason);
      release?.complete();
      await tester.pump();
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      expect(tester.takeException(), isNull, reason: reason);
    }

    await check(
      'one agent, freshly observed as disconnected',
      remote: _FakeRemote(topology: _oneGatewayTopology(connected: false)),
      offered: true,
    );
    await check(
      'one agent, freshly observed as connected',
      remote: _FakeRemote(topology: _oneGatewayTopology()),
      offered: false,
    );
    await check(
      'two agents make "which one?" ambiguous',
      remote: _FakeRemote(topology: _twoGatewayTopology()),
      offered: false,
    );
    await check(
      'a cold cache cannot prove the agent is disconnected',
      remote: _FakeRemote(topology: _oneGatewayTopology(connected: false))
        ..refreshError = StateError('no remote observation'),
      cache: _coldCache(),
      offered: false,
    );
    final hold = Completer<void>();
    await check(
      'a status probe still in flight is not an observation',
      remote: _FakeRemote(
        topology: _oneGatewayTopology(connected: false),
        heldOperation: HermesManagementOperation.refresh,
        hold: hold,
      ),
      cache: _coldCache(),
      offered: false,
      release: hold,
    );
  });

  testWidgets('an unreadable saved agent cannot be offered for revoke', (
    tester,
  ) async {
    final remote = _FakeRemote(
      topology: HermesRemoteManagementTopology(
        const [],
        unreadableGatewayIds: const {'gateway-one'},
      ),
    );
    await tester.pumpWidget(_subject(remote: remote, cache: _coldCache()));
    await tester.pumpAndSettle();
    ProviderScope.containerOf(
      tester.element(find.byType(HermesManagementScreen)),
    ).read(hermesRelayObservationProvider.notifier).markManagementListed({
      'gateway-one',
    });
    await tester.pumpAndSettle();
    expect(_gatewayOneCard, findsOneWidget);

    await _tapIssue(tester);
    await tester.pumpAndSettle();

    expect(find.text('Create a second agent?'), findsOneWidget);
    expect(
      find.byKey(const ValueKey('hermes-enroll-duplicate-revoke')),
      findsNothing,
    );
    await tester.tap(
      find.byKey(const ValueKey('hermes-enroll-duplicate-cancel')),
    );
    await tester.pumpAndSettle();
    await _openGatewayMenu(tester);
    final revoke = find.ancestor(
      of: find.text('Remove this agent'),
      matching: find.byWidgetPredicate((widget) => widget is PopupMenuItem),
    );
    expect(tester.widget<PopupMenuItem>(revoke).enabled, isFalse);
    expect(remote.revokedGateways, isEmpty);
  });

  testWidgets('taking the removal offer revokes instead of minting', (
    tester,
  ) async {
    final remote = _FakeRemote(topology: _oneGatewayTopology(connected: false));
    await tester.pumpWidget(_subject(remote: remote));
    await tester.pumpAndSettle();

    // Cancelling the existing revoke confirmation must leave both paths alone.
    await _tapIssue(tester);
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey('hermes-enroll-duplicate-revoke')),
    );
    await tester.pumpAndSettle();
    expect(
      find.textContaining('you need a new enrollment code'),
      findsOneWidget,
    );
    await tester.tap(find.byKey(const ValueKey('hermes-dialog-cancel')));
    await tester.pumpAndSettle();
    expect(remote.revokedGateways, isEmpty);
    expect(remote.enrollmentCalls, 0);

    await _tapIssue(tester);
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey('hermes-enroll-duplicate-revoke')),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('hermes-dialog-confirm')));
    await tester.pumpAndSettle();

    expect(remote.revokedGateways, ['gateway-one']);
    expect(remote.enrollmentCalls, 0);
    expect(_code('opaque-code'), findsNothing);
  });

  testWidgets('issued code keeps the literal tool-progress setting', (
    tester,
  ) async {
    final remote = _FakeRemote(topology: _oneGatewayTopology());
    await tester.pumpWidget(_subject(remote: remote));
    await tester.pumpAndSettle();
    await _confirmIssueEnrollmentCode(tester);
    await tester.pumpAndSettle();
    final literal = find.byKey(const ValueKey('hermes-tool-progress-setting'));
    expect(tester.widget<Text>(literal).data, 'display.tool_progress: verbose');
    expect(Directionality.of(tester.element(literal)), TextDirection.ltr);
  });

  testWidgets('leaving during every async action causes no stale UI error', (
    tester,
  ) async {
    for (final operation in HermesManagementOperation.values) {
      final hold = Completer<void>();
      final remote = _FakeRemote(
        topology: _oneGatewayTopology(),
        heldOperation: operation,
        hold: hold,
      );
      await tester.pumpWidget(_subject(remote: remote));
      await tester.pump();
      final controller = _controller(tester);
      final pending = switch (operation) {
        HermesManagementOperation.refresh => controller.refresh(),
        HermesManagementOperation.issueEnrollmentCode =>
          controller.issueEnrollmentCode(),
        HermesManagementOperation.createChannel => controller.createChannel(
          'gateway-one',
          'New',
        ),
        HermesManagementOperation.renameChannel => controller.renameChannel(
          'gateway-one',
          'channel-one',
          'New',
        ),
        HermesManagementOperation.archiveChannel => controller.setArchived(
          'gateway-one',
          'channel-one',
          true,
        ),
        HermesManagementOperation.restoreChannel => controller.setArchived(
          'gateway-one',
          'channel-one',
          false,
        ),
        HermesManagementOperation.deleteChannel => controller.deleteChannel(
          'gateway-one',
          'channel-one',
        ),
        HermesManagementOperation.revokeGateway => controller.revokeGateway(
          'gateway-one',
        ),
      };
      await tester.pump();
      await tester.pumpWidget(const SizedBox.shrink());
      hold.complete();
      await pending;
      await tester.pump();
      expect(tester.takeException(), isNull, reason: operation.name);
    }
  });
}

enum _PendingDialogAction { revoke }

enum _DialogAuthorityChange { none, repository, departureThenReady }

Future<void> _runPendingDialogScenario(
  WidgetTester tester, {
  required _PendingDialogAction action,
  required _DialogAuthorityChange authorityChange,
}) async {
  final original = _FakeRemote(topology: _oneGatewayTopology());
  final replacement = _FakeRemote(topology: _oneGatewayTopology());
  final selected = StateProvider<HermesManagementRemoteRepository?>(
    (ref) => original,
  );
  final access = StateProvider<HermesManagementAccess>(
    (ref) => HermesManagementAccess.ready,
  );
  await tester.pumpWidget(
    _mutableSubject(selectedRepository: selected, selectedAccess: access),
  );
  await _refresh(tester);
  await _openPendingDialog(tester, action);

  final container = ProviderScope.containerOf(
    tester.element(find.byType(HermesManagementScreen)),
  );
  switch (authorityChange) {
    case _DialogAuthorityChange.none:
      break;
    case _DialogAuthorityChange.repository:
      container.read(selected.notifier).state = replacement;
      await tester.pump();
    case _DialogAuthorityChange.departureThenReady:
      container.read(access.notifier).state =
          HermesManagementAccess.departureFenced;
      await tester.pump();
      container.read(access.notifier).state = HermesManagementAccess.ready;
      await tester.pump();
  }

  await tester.tap(_dialogConfirmation(action));
  await tester.pumpAndSettle();

  final shouldMutate = authorityChange == _DialogAuthorityChange.none;
  _expectDialogMutationCount(original, action, shouldMutate ? 1 : 0);
  _expectDialogMutationCount(replacement, action, 0);
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump();
  expect(tester.takeException(), isNull, reason: action.name);
}

Future<void> _openPendingDialog(
  WidgetTester tester,
  _PendingDialogAction action,
) async {
  switch (action) {
    case _PendingDialogAction.revoke:
      await _openGatewayMenu(tester);
      await tester.tap(find.text('Remove this agent'));
      await tester.pumpAndSettle();
  }
}

Finder _dialogConfirmation(_PendingDialogAction action) {
  final label = switch (action) {
    _PendingDialogAction.revoke => 'Remove this agent',
  };
  return find.text(label).last;
}

void _expectDialogMutationCount(
  _FakeRemote remote,
  _PendingDialogAction action,
  int expected,
) {
  final actual = switch (action) {
    _PendingDialogAction.revoke => remote.revokedGateways.length,
  };
  expect(actual, expected, reason: action.name);
  if (expected != 1) return;
  final target = switch (action) {
    _PendingDialogAction.revoke => remote.revokedGateways.single,
  };
  final expectedTarget = switch (action) {
    _PendingDialogAction.revoke => 'gateway-one',
  };
  expect(target, expectedTarget, reason: action.name);
}

Widget _subject({
  required _FakeRemote remote,
  HermesManagementAccess access = HermesManagementAccess.ready,
  HermesCachedManagementTopology? cache,
  DateTime Function()? now,
  Timer Function(Duration, void Function())? timerFactory,
  Future<void> Function(String)? reachabilityProbe,
  ThemeData? theme,
  Locale locale = const Locale('en'),
  Widget Function(Widget child)? wrap,
  HermesIosApnsBridge? apns,
  ByocReleasePins? byocPins,
  List<Override> extraOverrides = const [],
  String? initialGatewayId,
  String? relay = 'https://relay.example.test/api',
}) {
  final child = HermesManagementScreen(initialGatewayId: initialGatewayId);
  return createTestApp(
    locale: locale,
    theme: theme,
    overrides: [
      // Management scenarios own their remote fixtures; capability discovery
      // must not start an unrelated HTTP request while replacing widget trees.
      addCodeAvailabilityProvider.overrideWith((ref, binding) async => false),
      agentReachabilityProbeProvider.overrideWithValue(
        reachabilityProbe ?? (_) async {},
      ),
      e2ePushRegistrationProvider.overrideWithValue(null),
      hermesModelAccessSummaryProvider.overrideWith((ref, id) => null),
      ...extraOverrides,
      byocReleasePinsProvider.overrideWithValue(byocPins),
      if (byocPins != null) ...[
        localDataIdentityProvider.overrideWith(
          () => _Identity(LocalDataIdentity.authenticated('test-account')),
        ),
        localDataPartitionAccessProvider.overrideWith(
          () => _PartitionAccess(LocalDataPartitionAccess.ready),
        ),
        hermesRelayBaseUriProvider.overrideWithValue(
          Uri.parse('https://mailbox.example'),
        ),
        byocSetupControllerProvider.overrideWith((ref) {
          final controller = SetupFixture().controller();
          ref.onDispose(controller.dispose);
          return controller;
        }),
      ],
      if (apns != null) hermesIosApnsBridgeProvider.overrideWithValue(apns),
      hermesManagementAccessProvider.overrideWithValue(access),
      hermesManagementRemoteRepositoryProvider.overrideWithValue(remote),
      hermesManagementCacheRepositoryProvider.overrideWithValue(
        _FakeCache(cache ?? HermesCachedManagementTopology(const [])),
      ),
      hermesManagementRelayBaseUriProvider.overrideWithValue(
        relay == null ? null : Uri.parse(relay),
      ),
      if (now != null) hermesManagementNowProvider.overrideWithValue(now),
      if (timerFactory != null)
        hermesManagementTimerFactoryProvider.overrideWithValue(timerFactory),
    ],
    child: wrap?.call(child) ?? child,
  );
}

Widget _mutableSubject({
  required StateProvider<HermesManagementRemoteRepository?> selectedRepository,
  required StateProvider<HermesManagementAccess> selectedAccess,
  List<Override> extraOverrides = const [],
}) {
  return createTestApp(
    overrides: [
      ...extraOverrides,
      addCodeAvailabilityProvider.overrideWith((ref, binding) async => false),
      hermesManagementAccessProvider.overrideWith(
        (ref) => ref.watch(selectedAccess),
      ),
      hermesManagementRemoteRepositoryProvider.overrideWith(
        (ref) => ref.watch(selectedRepository),
      ),
      hermesManagementCacheRepositoryProvider.overrideWithValue(
        _FakeCache(HermesCachedManagementTopology(const [])),
      ),
      hermesManagementRelayBaseUriProvider.overrideWithValue(
        Uri.parse('https://relay.example.test/api'),
      ),
    ],
    child: const HermesManagementScreen(),
  );
}

void _recordSync(WidgetTester tester, HermesRuntimeSyncStatus status) =>
    ProviderScope.containerOf(
      tester.element(find.byType(HermesManagementScreen)),
    ).read(hermesRuntimeSyncStatusProvider.notifier).record(status);

HermesManagementController _controller(WidgetTester tester) {
  final scope = tester.element(find.byType(HermesManagementScreen));
  return ProviderScope.containerOf(
    scope,
  ).read(hermesManagementControllerProvider.notifier);
}

/// Every scenario with an agent already present now meets the duplicate
/// warning first, so these taps confirm through it.
Future<void> _confirmIssueEnrollmentCode(WidgetTester tester) async {
  await _tapIssue(tester);
  await tester.pumpAndSettle();
  expect(
    find.byKey(const ValueKey('hermes-enroll-duplicate-revoke')),
    findsNothing,
  );
  await tester.tap(
    find.byKey(const ValueKey('hermes-enroll-duplicate-confirm')),
  );
}

Future<void> _refresh(WidgetTester tester) async {
  await tester.ensureVisible(
    find.byKey(const ValueKey('hermes-refresh-agents')),
  );
  await tester.pumpAndSettle();
  await tester.tap(find.byKey(const ValueKey('hermes-refresh-agents')));
  await tester.pumpAndSettle();
}

Future<void> _openGatewayMenu(WidgetTester tester) async {
  final menu = find.byKey(const ValueKey('hermes-gateway-actions-gateway-one'));
  await tester.ensureVisible(menu);
  await tester.pumpAndSettle();
  await tester.tap(menu);
  await tester.pumpAndSettle();
}

Future<void> _tabTo(WidgetTester tester, Finder target) async {
  if (target.evaluate().isEmpty) await _scrollIntoReach(tester, target, 200);
  for (var press = 0; press < 30; press++) {
    if (_hasPrimaryFocusWithin(target)) return;
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
  }
  expect(_hasPrimaryFocusWithin(target), isTrue);
}

bool _hasPrimaryFocusWithin(Finder target) {
  final elements = target.evaluate();
  if (elements.isEmpty) return false;
  final targetElement = elements.single;
  Element? current = FocusManager.instance.primaryFocus?.context as Element?;
  while (current != null) {
    if (identical(current, targetElement)) return true;
    Element? parent;
    current.visitAncestorElements((ancestor) {
      parent = ancestor;
      return false;
    });
    current = parent;
  }
  return false;
}

Finder get _managementScrollable => find
    .descendant(
      of: find.byKey(const ValueKey('hermes-management-scroll')),
      matching: find.byWidgetPredicate(
        (widget) =>
            widget is Scrollable && widget.axisDirection == AxisDirection.down,
      ),
    )
    .first;

void _expectMenuItemEnabled(WidgetTester tester, String label, bool enabled) {
  final semantics = tester.getSemantics(find.text(label));
  expect(
    semantics.flagsCollection.isEnabled,
    enabled ? Tristate.isTrue : Tristate.isFalse,
  );
}

void _expectReachable(WidgetTester tester, Finder finder) {
  final rect = tester.getRect(finder);
  final media = MediaQuery.of(
    tester.element(find.byType(HermesManagementScreen)),
  );
  final viewport = tester
      .getRect(_managementScrollable)
      .intersect(
        Rect.fromLTWH(
          0,
          0,
          media.size.width,
          media.size.height - media.viewInsets.bottom,
        ),
      );
  expect(rect.left, greaterThanOrEqualTo(viewport.left));
  expect(rect.top, greaterThanOrEqualTo(viewport.top));
  expect(rect.right, lessThanOrEqualTo(viewport.right));
  expect(rect.bottom, lessThanOrEqualTo(viewport.bottom));
}

void _expectActionReachable(WidgetTester tester, Finder finder) {
  _expectReachable(tester, finder);
  final rect = tester.getRect(finder);
  expect(rect.width, greaterThanOrEqualTo(44));
  expect(rect.height, greaterThanOrEqualTo(44));
}

Future<void> _scrollIntoReach(
  WidgetTester tester,
  Finder finder,
  double step,
) async {
  await tester.scrollUntilVisible(
    finder,
    step,
    scrollable: _managementScrollable,
  );
  await tester.pump();
  for (var attempt = 0; attempt < 8; attempt++) {
    final media = MediaQuery.of(
      tester.element(find.byType(HermesManagementScreen)),
    );
    final viewport = tester
        .getRect(_managementScrollable)
        .intersect(
          Rect.fromLTWH(
            0,
            0,
            media.size.width,
            media.size.height - media.viewInsets.bottom,
          ),
        );
    final rect = tester.getRect(finder);
    if (rect.top >= viewport.top && rect.bottom <= viewport.bottom) return;
    final delta = rect.bottom > viewport.bottom
        ? -(rect.bottom - viewport.bottom + 16).clamp(16, step)
        : (viewport.top - rect.top + 16).clamp(16, step);
    await tester.drag(_managementScrollable, Offset(0, delta.toDouble()));
    await tester.pump();
  }
}

/// One finder per rendered agent: the gateway action button is unique per row.
Finder get _gatewaySections => find.byWidgetPredicate(
  (widget) =>
      widget.key is ValueKey<String> &&
      (widget.key! as ValueKey<String>).value.startsWith(
        'hermes-gateway-actions-',
      ),
);

final _gatewayOneCard = find.byKey(
  const ValueKey('hermes-gateway-gateway-one'),
);

HermesCachedManagementTopology _coldCache() => HermesCachedManagementTopology([
  HermesCachedManagementGateway(
    gatewayId: 'gateway-one',
    availability: HermesManagementGatewayAvailability.available,
    recoveryBlocked: false,
    channels: const [
      HermesCachedManagementChannel(
        gatewayId: 'gateway-one',
        channelId: 'channel-one',
        displayName: 'General',
        availability: HermesManagementChannelAvailability.available,
        localConversationId: null,
      ),
    ],
  ),
]);

HermesRemoteManagementTopology _oneGatewayTopology({
  bool archived = false,
  bool connected = true,
}) {
  return HermesRemoteManagementTopology([
    HermesRemoteManagementGateway(
      gatewayId: 'gateway-one',
      connected: connected,
      createdAt: DateTime.utc(2026, 9, 7, 12),
      channels: [
        HermesRemoteManagementChannel(
          gatewayId: 'gateway-one',
          channelId: 'channel-one',
          displayName: 'General',
          archived: archived,
          home: true,
          createdAt: DateTime.utc(2026, 9, 7, 12),
        ),
      ],
    ),
  ]);
}

/// One connected and one disconnected agent: the removal offer must stay away
/// because "remove the offline one" is no longer an unambiguous instruction.
HermesRemoteManagementTopology _twoGatewayTopology({
  bool secondConnected = false,
}) {
  return HermesRemoteManagementTopology([
    ..._oneGatewayTopology().gateways,
    HermesRemoteManagementGateway(
      gatewayId: 'gateway-two',
      connected: secondConnected,
      createdAt: DateTime.utc(2026, 9, 7, 12),
      channels: [
        HermesRemoteManagementChannel(
          gatewayId: 'gateway-two',
          channelId: 'channel-two',
          displayName: 'Second',
          archived: false,
          home: true,
          createdAt: DateTime.utc(2026, 9, 7, 12),
        ),
      ],
    ),
  ]);
}

HermesRemoteManagementTopology _stressTopology() {
  return HermesRemoteManagementTopology([
    for (var gatewayIndex = 1; gatewayIndex <= 5; gatewayIndex++)
      HermesRemoteManagementGateway(
        gatewayId: 'gateway-shared-$gatewayIndex',
        connected: gatewayIndex.isOdd,
        createdAt: DateTime.utc(2026, 9, 7, 12),
        channels: [
          for (var channelIndex = 1; channelIndex <= 32; channelIndex++)
            HermesRemoteManagementChannel(
              gatewayId: 'gateway-shared-$gatewayIndex',
              channelId: 'channel-$gatewayIndex-$channelIndex',
              displayName: channelIndex == 32
                  ? 'Agent $gatewayIndex channel $channelIndex '
                        '${List.filled(101, 'Z').join()}'
                  : 'Agent $gatewayIndex channel $channelIndex',
              archived: channelIndex.isEven,
              home: channelIndex == 1,
              createdAt: DateTime.utc(2026, 9, 7, 12),
            ),
        ],
      ),
  ]);
}

final class _FakeCache implements HermesManagementCacheRepository {
  const _FakeCache(this.topology);

  final HermesCachedManagementTopology topology;

  @override
  Stream<HermesCachedManagementTopology> watchManagementTopology() =>
      Stream.value(topology);
}

final class _TestTimer implements Timer {
  var _active = true;

  @override
  bool get isActive => _active;

  @override
  int get tick => 0;

  @override
  void cancel() => _active = false;
}

final class _FakeRemote implements HermesManagementRemoteRepository {
  _FakeRemote({
    required this.topology,
    this.enrollment,
    this.pendingEnrollment,
    this.enrollmentError,
    this.heldOperation,
    this.hold,
    this.synchronizeResult = true,
  });

  HermesRemoteManagementTopology topology;
  final HermesRemoteEnrollmentCode? enrollment;
  final Completer<HermesRemoteEnrollmentCode>? pendingEnrollment;
  final Object? enrollmentError;
  final Object? createError = null;
  final Object? archiveError = null;
  final Object? deleteError = null;
  Object? refreshError;
  HermesManagementOperation? heldOperation;
  Completer<void>? hold;
  final bool synchronizeResult;
  final List<String> createdNames = [];
  final List<String> createdTargets = [];
  final List<String> renamedNames = [];
  final List<String> renamedTargets = [];
  final List<bool> archiveValues = [];
  final List<String> archivedTargets = [];
  final List<String> deletedChannels = [];
  final List<String> deletedTargets = [];
  final List<String> revokedGateways = [];
  int enrollmentCalls = 0;
  int refreshCalls = 0;
  int synchronizeCalls = 0;

  @override
  HermesManagementRemoteOperation beginOperation() => _FakeOperation(this);

  Future<void> waitFor(HermesManagementOperation operation) async {
    if (heldOperation == operation) await hold!.future;
  }
}

final class _FakeOperation implements HermesManagementRemoteOperation {
  _FakeOperation(this.remote);

  final _FakeRemote remote;

  @override
  Future<HermesRemoteManagementTopology> refresh() async {
    remote.refreshCalls++;
    await remote.waitFor(HermesManagementOperation.refresh);
    if (remote.refreshError case final error?) throw error;
    return remote.topology;
  }

  @override
  Future<HermesRemoteEnrollmentCode> issueEnrollmentCode() async {
    remote.enrollmentCalls++;
    await remote.waitFor(HermesManagementOperation.issueEnrollmentCode);
    if (remote.enrollmentError case final error?) throw error;
    if (remote.pendingEnrollment case final pending?) return pending.future;
    return remote.enrollment ??
        HermesRemoteEnrollmentCode(
          code: 'opaque-code',
          expiresAt: DateTime.now().toUtc().add(const Duration(minutes: 5)),
        );
  }

  @override
  Future<HermesRemoteManagementChannel> createChannel({
    required String gatewayId,
    required String displayName,
  }) async {
    await remote.waitFor(HermesManagementOperation.createChannel);
    if (remote.createError case final error?) throw error;
    remote.createdNames.add(displayName);
    remote.createdTargets.add('$gatewayId/$displayName');
    final created = HermesRemoteManagementChannel(
      gatewayId: gatewayId,
      channelId: 'channel-created-${remote.createdNames.length}',
      displayName: displayName,
      archived: false,
      home: false,
      createdAt: DateTime.utc(2026, 9, 7, 12),
    );
    _replaceGateway(gatewayId, (gateway) => [...gateway.channels, created]);
    return created;
  }

  @override
  Future<HermesRemoteManagementChannel> renameChannel({
    required String gatewayId,
    required String channelId,
    required String displayName,
  }) async {
    await remote.waitFor(HermesManagementOperation.renameChannel);
    remote.renamedNames.add(displayName);
    remote.renamedTargets.add('$gatewayId/$channelId/$displayName');
    late HermesRemoteManagementChannel renamed;
    _replaceGateway(
      gatewayId,
      (gateway) => [
        for (final channel in gateway.channels)
          if (channel.channelId == channelId)
            renamed = _copyChannel(channel, displayName: displayName)
          else
            channel,
      ],
    );
    return renamed;
  }

  @override
  Future<HermesRemoteManagementChannel> setArchived({
    required String gatewayId,
    required String channelId,
    required bool archived,
  }) async {
    await remote.waitFor(
      archived
          ? HermesManagementOperation.archiveChannel
          : HermesManagementOperation.restoreChannel,
    );
    if (remote.archiveError case final error?) throw error;
    remote.archiveValues.add(archived);
    remote.archivedTargets.add('$gatewayId/$channelId/$archived');
    late HermesRemoteManagementChannel updated;
    _replaceGateway(
      gatewayId,
      (gateway) => [
        for (final channel in gateway.channels)
          if (channel.channelId == channelId)
            updated = _copyChannel(channel, archived: archived)
          else
            channel,
      ],
    );
    return updated;
  }

  @override
  Future<void> deleteChannel({
    required String gatewayId,
    required String channelId,
  }) async {
    await remote.waitFor(HermesManagementOperation.deleteChannel);
    if (remote.deleteError case final error?) throw error;
    remote.deletedChannels.add(channelId);
    remote.deletedTargets.add('$gatewayId/$channelId');
    _replaceGateway(
      gatewayId,
      (gateway) => gateway.channels
          .where((channel) => channel.channelId != channelId)
          .toList(),
    );
  }

  @override
  Future<void> revokeGateway(String gatewayId) async {
    await remote.waitFor(HermesManagementOperation.revokeGateway);
    remote.revokedGateways.add(gatewayId);
    remote.topology = HermesRemoteManagementTopology(
      remote.topology.gateways
          .where((gateway) => gateway.gatewayId != gatewayId)
          .toList(),
    );
  }

  void _replaceGateway(
    String gatewayId,
    List<HermesRemoteManagementChannel> Function(
      HermesRemoteManagementGateway gateway,
    )
    channels,
  ) {
    remote.topology = HermesRemoteManagementTopology([
      for (final gateway in remote.topology.gateways)
        if (gateway.gatewayId == gatewayId)
          HermesRemoteManagementGateway(
            gatewayId: gateway.gatewayId,
            connected: gateway.connected,
            createdAt: gateway.createdAt,
            channels: channels(gateway),
          )
        else
          gateway,
    ]);
  }

  @override
  Future<bool> synchronizeRuntime() async {
    remote.synchronizeCalls++;
    return remote.synchronizeResult;
  }

  @override
  void close() {}
}

HermesRemoteManagementChannel _copyChannel(
  HermesRemoteManagementChannel channel, {
  String? displayName,
  bool? archived,
}) {
  return HermesRemoteManagementChannel(
    gatewayId: channel.gatewayId,
    channelId: channel.channelId,
    displayName: displayName ?? channel.displayName,
    archived: archived ?? channel.archived,
    home: channel.home,
    createdAt: channel.createdAt,
  );
}

final class _ApnsPermissionPlatform implements HermesIosApnsPlatform {
  _ApnsPermissionPlatform(this.permission);
  final Completer<Object?> permission;
  final calls = <String>[];
  @override
  Stream<Object?> get events => const Stream.empty();
  @override
  Future<Object?> invokeMethod(String method, [Object? arguments]) {
    calls.add(method);
    return permission.future;
  }

  @override
  Future<void> dispose() async {}
}

class _PartitionAccess extends LocalDataPartitionAccessNotifier {
  _PartitionAccess(this.access);
  final LocalDataPartitionAccess access;
  @override
  LocalDataPartitionAccess build() => access;
}

class _Identity extends LocalDataIdentityNotifier {
  _Identity(this.identity);
  final LocalDataIdentity identity;
  @override
  LocalDataIdentity build() => identity;
}

Future<void> _openSimple(WidgetTester tester) async {
  if (find
      .byKey(const ValueKey('hermes-issue-enrollment-code'))
      .evaluate()
      .isNotEmpty) {
    return;
  }
  final choice = find.byKey(const ValueKey('hermes-simple-choice'));
  await tester.ensureVisible(choice);
  await tester.pump();
  await tester.tap(choice);
  await tester.pump();
}

Future<void> _tapIssue(WidgetTester tester) async {
  await _openSimple(tester);
  final issue = find.byKey(const ValueKey('hermes-issue-enrollment-code'));
  await tester.ensureVisible(issue);
  await tester.pump();
  await tester.tap(issue);
}

/// Holds the first mailbox batch, after list sync and before catch-up settles.
class _StartupCatchUpMailbox implements HermesMailboxSession {
  _StartupCatchUpMailbox(this.inner);
  final RuntimeTestMailbox inner;
  final release = Completer<void>();
  final entered = Completer<void>();
  bool held = false;

  @override
  void send(Map<String, dynamic> frame) {
    if (!held && frame['type'] == 'fetch') {
      held = true;
      inner.holdFetch = release;
      inner.fetchEntered = entered;
    }
    inner.send(frame);
  }

  @override
  Future<Map<String, dynamic>> next() => inner.next();
  @override
  Future<void> publish(List<int> envelope) => inner.publish(envelope);
  @override
  Future<List<int>?> blob(
    String method,
    String file,
    int index, {
    List<int>? sealed,
  }) => inner.blob(method, file, index, sealed: sealed);
  @override
  Future<void> close() => inner.close();
}

Future<void> _pumpStartupUntil(
  WidgetTester tester,
  bool Function() done,
) async {
  for (var step = 0; step < 400 && !done(); step++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 1)),
    );
    await tester.pump(const Duration(milliseconds: 10));
  }
  expect(done(), isTrue, reason: 'The controlled runtime boundary must settle');
}

Future<void> _pumpStartupWork(
  WidgetTester tester,
  Future<void> Function() work,
) async {
  var done = false;
  Object? failure;
  StackTrace? trace;
  unawaited(
    work().then(
      (_) => done = true,
      onError: (Object error, StackTrace stack) {
        failure = error;
        trace = stack;
        done = true;
      },
    ),
  );
  await _pumpStartupUntil(tester, () => done);
  if (failure != null) Error.throwWithStackTrace(failure!, trace!);
}

Future<void> signedRemovalToMountedAgents(
  WidgetTester tester, {
  required bool verifyEarlyStatus,
}) async {
  final logs = captureServiceFailureLogs();
  final setup = createTestOverrides();
  final fixture = (await tester.runAsync(
    () => runtimeTestFixture(publicationReceipts: true),
  ))!;
  final evidence = HermesRuntimeConnectivity();
  final trace = <String>[];
  final bridge = (await tester.runAsync(_AgentsRevokeBridge.start))!;
  final binding = runtimeTestRoutes.keys.single;
  final state = (await tester.runAsync(
    fixture.mailbox.connector.store.readSnapshot,
  ))!;
  final endpoint = state['list']['body']['devices'][0]['id'] as String;
  final admission = protocolMap(
    (await tester.runAsync(
      () => bridge.call('connect', {'peer': 'B', 'endpoint': endpoint}),
    ))!,
  );
  expect(admission['closes'], isEmpty);
  expect(
    jsonDecode((admission['frames'] as List).single as String)['type'],
    'authenticated',
  );
  trace.add('B GET /e2e/v1?binding=$binding&endpoint=$endpoint upgrade');
  trace.add('B send ${jsonEncode(admission['proof'])}');

  final socket = _AgentsRevokeSocket(fixture.mailbox, trace);
  final pushSocket = _AgentsRevokeSocket(fixture.mailbox, trace, peer: 'push');
  final pushSource = HangingPushSource()..pending.complete(null);
  final push = E2ePushRegistration(source: pushSource);
  final probeRelease = Completer<void>();
  var connections = 0;
  final runtime = HermesE2eRuntime(
    identity: const LocalDataIdentity.guest(),
    repository: fixture.runtime.repository,
    requireCurrent: () {},
    onConnectivity: evidence.observe,
    pushRegistration: push,
    connect:
        ({
          required url,
          required binding,
          required endpoint,
          required sign,
          required epoch,
          required routing,
          pairId,
          now,
        }) async {
          final attempt = connections++;
          if (attempt > 1) {
            trace.add(
              'B reconnect GET /e2e/v1?binding=$binding&endpoint=$endpoint upgrade',
            );
            final denial = protocolMap(
              await bridge.call('admission', {'endpoint': endpoint}),
            );
            trace.add('B upgrade denied ${denial['status']}');
            throw WebSocketException(
              'mailbox_upgrade_refused',
              denial['status'],
            );
          }
          if (attempt == 1) {
            trace.add('push upgrade $binding/$endpoint');
            trace.add('push auth $binding/$endpoint');
          }
          return HermesE2eMailbox.fromSocket(
            attempt == 0 ? socket : pushSocket,
            Uri.parse('https://mailbox.example'),
            binding,
            endpoint,
            sign,
            epoch,
            () => DateTime.now().millisecondsSinceEpoch,
          );
        },
  );
  try {
    await _pumpStartupWork(tester, () => runtime.start(runtimeTestRoutes));
    final actor = await runtime.gateway(binding);
    expect(
      pushSocket.trace.any((event) => event.startsWith('push send ')),
      isTrue,
    );
    expect(evidence.current[binding], isTrue);
    await _mountAgentsRuntime(
      tester,
      runtime,
      evidence,
      setup.overrides,
      fixture.db,
      probeRelease,
    );
    final screen = find.byType(HermesManagementScreen);
    final mounted = tester.element(screen);
    final card = find.byKey(ValueKey('hermes-e2e-gateway-$binding'));
    await _scrollIntoReach(tester, card, 200);
    final cardElement = tester.element(card);
    Finder label(String status) =>
        find.descendant(of: card, matching: find.text('Hermes · $status'));
    expect(label('Connected'), findsOneWidget);

    final retained = state['list']['body']['devices'][1]['id'] as String;
    if (verifyEarlyStatus) {
      await tester.runAsync(
        () => _expectAgentsAdmission(bridge, 'C', retained),
      );
    } else {
      final blobTraffic =
          (await tester.runAsync(
                () => bridge.call('blob_round_trip', {
                  'peer': 'B',
                  'endpoint': endpoint,
                }),
              ))!
              as List;
      expect(blobTraffic, [
        startsWith('connector send {"chunks":1,'),
        allOf(startsWith('connector PUT /e2e/v1/blobs/'), endsWith(' -> 201')),
        allOf(startsWith('B GET /e2e/v1/blobs/'), endsWith(' -> 200')),
      ]);
      trace.addAll(blobTraffic.cast<String>());
    }
    final successor = protocolMap(
      (await tester.runAsync(() => bridge.call('rotate', {})))!,
    );
    expect(successor['body']['epoch'], 2);
    expect(
      (successor['body']['devices'] as List).map((device) => device['id']),
      isNot(contains(endpoint)),
    );

    socket.holdFetch = true;
    // Advance one native periodic tick. Subsequent pumps use zero elapsed time
    // while the close is held and the card remains mounted.
    await tester.pump(const Duration(seconds: 3));
    await _pumpStartupUntil(tester, () => socket.fetches.isNotEmpty);
    if (verifyEarlyStatus) {
      expect(
        socket.fetches,
        hasLength(1),
        reason: 'The selected reader sends one fetch',
      );
    }
    final response = protocolMap(
      (await tester.runAsync(
        () => bridge.call('frame', {'peer': 'B', 'wire': socket.fetches.first}),
      ))!,
    );
    final raw = (response['frames'] as List).single as String;
    expect(raw, '{"code":"unauthenticated","type":"error"}');
    expect(response['closes'], [4401]);
    trace.add('B raw $raw');
    logs.clear();
    socket.input.add(raw);
    await tester.pump();
    await tester.pump();
    expect(socket.closeCalls, greaterThan(0));
    expect(logs.any((line) => line.contains('stage=tick ')), isFalse);
    if (verifyEarlyStatus) {
      expect(
        label('Not Connected'),
        findsOneWidget,
        reason:
            'The same mounted card must consume the refusal before native close completes',
      );
      final reply = logs.indexWhere(
        (line) =>
            line.contains('stage=mailbox_reply') &&
            line.contains('relayCode=unauthenticated'),
      );
      final loss = logs.indexWhere(
        (line) =>
            line.contains('operation=runtime_connectivity') &&
            line.contains('state=not_reachable'),
      );
      expect(reply, greaterThanOrEqualTo(0));
      expect(
        loss,
        greaterThan(reply),
        reason: 'Reply log precedes connectivity',
      );
      expect(tester.element(screen), same(mounted));
      expect(tester.element(card), same(cardElement));
      expect(logs.any((line) => line.contains('startupPending=false')), isTrue);
    }
    final swept = protocolMap(
      (await tester.runAsync(() => bridge.call('release', {})))!,
    );
    if (verifyEarlyStatus) expect(swept['C'], [4401]);
    socket.releaseClose.complete();
    await _pumpStartupWork(tester, runtime.tick);
    await tester.pump();
    expect(
      logs.any(
        (line) =>
            line.contains('stage=tick ') &&
            line.contains('errorRuntimeType=FormatException'),
      ),
      isTrue,
      reason: 'The original mailbox failure reaches the tick catch',
    );
    expect(
      logs.where((line) => line.contains('stage=mailbox_removed_commit')),
      isEmpty,
      reason: 'A socket refusal must never enter hosted HTTP 410 cleanup',
    );
    expect(runtime.gatewayGeneration(binding), isNull);
    expect(label('Not Connected'), findsOneWidget);
    final joining = runtime.gateway(binding);
    final denied = expectLater(joining, throwsA(isA<WebSocketException>()));
    await _pumpStartupWork(tester, () => denied);
    expect(bridge.lastResult, {
      'status': 401,
      'body': {'error': 'unauthenticated'},
    });
    expect(logs.any((line) => line.contains('runtime_stop')), isFalse);
    expect(runtime.ownsGateway(binding), isTrue);
    expect(actor.transport.protocol.store.isCurrentGeneration, isTrue);
    if (verifyEarlyStatus) {
      await tester.runAsync(() async {
        await _expectAgentsAdmission(bridge, 'C-successor', retained);
        final lists = protocolMap(
          (await bridge.call('frame', {
            'peer': 'C-successor',
            'wire': '{"after_epoch":1,"limit":32,"type":"lists"}',
          }))!,
        );
        expect(jsonDecode((lists['frames'] as List).single as String), {
          'type': 'list_batch',
          'lists': [successor],
          'more': false,
        });
      });
    }
  } finally {
    if (!socket.releaseClose.isCompleted) socket.releaseClose.complete();
    pushSocket.releaseClose.complete();
    await tester.pumpWidget(const SizedBox.shrink());
    await _pumpStartupWork(tester, () async {
      await runtime.close();
      await push.close();
      await pushSource.changes.close();
      await fixture.runtime.close();
      await fixture.runtime.repository.settleIconAssignments();
      await fixture.db.close();
      await setup.db.close();
    });
    probeRelease.complete();
    evidence.dispose();
    await tester.runAsync(bridge.close);
    if (!verifyEarlyStatus) {
      debugPrint('AGENTS TRACE ${jsonEncode(trace)}');
    }
  }
}

Future<void> _expectAgentsAdmission(
  _AgentsRevokeBridge bridge,
  String peer,
  String endpoint,
) async {
  final response = protocolMap(
    (await bridge.call('connect', {'peer': peer, 'endpoint': endpoint}))!,
  );
  expect(response['closes'], isEmpty);
  expect(
    jsonDecode((response['frames'] as List).single as String)['type'],
    'authenticated',
  );
}

Future<void> _retainedAgentRecovers(
  WidgetTester tester, {
  required bool verifyEarlyStatus,
}) async {
  final setup = createTestOverrides();
  final fixture = (await tester.runAsync(
    () => runtimeTestFixture(deviceIndex: 1, publicationReceipts: true),
  ))!;
  final bridge = (await tester.runAsync(_AgentsRevokeBridge.start))!;
  final evidence = HermesRuntimeConnectivity();
  final probeRelease = Completer<void>();
  final authEntered = Completer<void>();
  final releaseAuth = Completer<void>();
  final nextAuthEntered = Completer<void>();
  final releaseNextAuth = Completer<void>();
  final binding = runtimeTestRoutes.keys.single;
  final trace = <String>[];
  final labels = <String>[];
  final predecessor = _AgentsRevokeSocket(fixture.mailbox, trace, peer: 'C');
  final listSync = _AgentsRevokeSocket(fixture.mailbox, trace, peer: 'C-sync');
  final sockets = [predecessor, listSync];
  RuntimeTestMailbox? rotatedMailbox;
  var connects = 0;
  final runtime = HermesE2eRuntime(
    identity: const LocalDataIdentity.guest(),
    repository: fixture.runtime.repository,
    requireCurrent: () {},
    onConnectivity: evidence.observe,
    connect:
        ({
          required url,
          required binding,
          required endpoint,
          required sign,
          required epoch,
          required routing,
          pairId,
          now,
        }) async {
          final attempt = connects++;
          trace.add('C connect epoch=$epoch');
          if (attempt == 1) {
            authEntered.complete();
            await releaseAuth.future;
          }
          if (attempt == 2) {
            nextAuthEntered.complete();
            await releaseNextAuth.future;
            sockets.add(
              _AgentsRevokeSocket(rotatedMailbox!, trace, peer: 'C-successor')
                ..releaseClose.complete(),
            );
          }
          return HermesE2eMailbox.fromSocket(
            sockets[attempt],
            Uri.parse('https://mailbox.example'),
            binding,
            endpoint,
            sign,
            epoch,
            () => DateTime.now().millisecondsSinceEpoch,
          );
        },
  );
  try {
    await _pumpStartupWork(tester, () => runtime.start(runtimeTestRoutes));
    final actor = await runtime.gateway(binding);
    final protocol = actor.transport.protocol;
    final endpoint = protocol.endpoint;
    await _mountAgentsRuntime(
      tester,
      runtime,
      evidence,
      setup.overrides,
      fixture.db,
      probeRelease,
    );
    final card = find.byKey(ValueKey('hermes-e2e-gateway-$binding'));
    await _scrollIntoReach(tester, card, 200);
    final element = tester.element(card);
    Finder label(String status) =>
        find.descendant(of: card, matching: find.text('Hermes · $status'));
    expect(label('Connected'), findsOneWidget);
    labels.add('Connected');

    late Map<String, dynamic> successor;
    late String removed;
    await tester.runAsync(() async {
      final pinned = await protocol.store.readSnapshot();
      removed = pinned['list']['body']['devices'][0]['id'] as String;
      await _expectAgentsAdmission(bridge, 'B', removed);
      await _expectAgentsAdmission(bridge, 'C', endpoint);
      final proposal = await protocol.keys!.proposeRotation(
        '42' * 16,
        2,
        pinned['listHash'] as String,
      );
      successor = protocolMap(
        (await bridge.call('rotate', {
          'retainedKey': {
            'key_id': proposal['body']['key_id'],
            'enc_key': proposal['body']['enc_key'],
          },
        }))!,
      );
      final connector = fixture.mailbox.connector;
      final rotated = ProtocolClient(
        store: connector.store,
        endpoint: connector.endpoint,
        recipientKey: await HpkeRecipient.fromSeed(List.filled(32, 42)),
        sign: connector.sign,
        validatePayload: (_, _) {},
      );
      await rotated.installList(successor, pinned['owner'] as String);
      rotatedMailbox = RuntimeTestMailbox(rotated)..publicationReceipts = true;
      await rotatedMailbox!.reply('device_scope', {
        'endpoint': endpoint,
        'scope': mailboxScope,
      });
    });
    predecessor.holdFetch = true;
    await tester.pump(const Duration(seconds: 3));
    await _pumpStartupUntil(tester, () => predecessor.fetches.isNotEmpty);
    final (raw, sweep) = (await tester.runAsync(() async {
      final removedReply = protocolMap(
        (await bridge.call('frame', {
          'peer': 'B',
          'wire':
              '{"after":0,"epoch":1,"limit":32,"sender":"$removed","type":"fetch"}',
        }))!,
      );
      expect(removedReply['frames'], [
        '{"code":"unauthenticated","type":"error"}',
      ]);
      final response = protocolMap(
        (await bridge.call('frame', {
          'peer': 'C',
          'wire': predecessor.fetches.single,
        }))!,
      );
      final sweep = protocolMap((await bridge.call('release', {}))!);
      expect(await bridge.call('admission', {'endpoint': removed}), {
        'status': 401,
        'body': {'error': 'unauthenticated'},
      });
      return ((response['frames'] as List).single as String, sweep);
    }))!;
    expect(raw, '{"code":"unauthenticated","type":"error"}');
    expect(sweep.keys, contains('C'));
    predecessor.input.add(raw);
    await _pumpStartupUntil(tester, () => predecessor.closeCalls > 0);
    await tester.pump();
    if (verifyEarlyStatus) expect(label('Not Connected'), findsOneWidget);
    predecessor.releaseClose.complete();
    listSync.releaseClose.complete();
    await _pumpStartupWork(tester, runtime.tick);
    expect(runtime.gatewayGeneration(binding), isNull);

    final opening = runtime.gateway(binding);
    await _pumpStartupUntil(tester, () => authEntered.isCompleted);
    await tester.pump();
    expect(
      label('Not Connected'),
      findsOneWidget,
      reason: 'An admitted predecessor cannot stand in for held successor auth',
    );
    labels.add('Not Connected');
    expect(tester.element(card), same(element));
    await tester.runAsync(() async {
      // Fetch the successor through the real relay list reader before the
      // runtime consumes it and activates its already staged key.
      await _expectAgentsAdmission(bridge, 'C-sync', endpoint);
      final response = protocolMap(
        (await bridge.call('frame', {
          'peer': 'C-sync',
          'wire': '{"after_epoch":1,"limit":32,"type":"lists"}',
        }))!,
      );
      final lists = protocolMap(
        jsonDecode((response['frames'] as List).single as String),
      );
      expect(lists['lists'], [successor]);
      fixture.mailbox.offeredLists = [successor];
    });
    releaseAuth.complete();
    await _pumpStartupUntil(tester, () => nextAuthEntered.isCompleted);
    expect(
      label('Connected'),
      findsOneWidget,
      reason:
          'A deliberate list-sync close preserves native Connected evidence',
    );
    labels.add('Connected');
    expect(identical(tester.element(card), element), isTrue);
    await tester.runAsync(
      () => _expectAgentsAdmission(bridge, 'C-successor', endpoint),
    );
    releaseNextAuth.complete();
    await _pumpStartupWork(tester, () => opening);
    await tester.pump();
    expect(
      label('Connected'),
      findsOneWidget,
      reason: 'Releasing successor auth recovers the same mounted card',
    );
    labels.add('Connected');
    expect(tester.element(card), same(element));
    expect(trace.where((line) => line.startsWith('C connect')), [
      'C connect epoch=1',
      'C connect epoch=1',
      'C connect epoch=2',
    ]);
    final recovered = await opening;
    await _pumpStartupWork(tester, () async {
      final snapshot = await recovered.transport.protocol.store.readSnapshot();
      expect(snapshot['list'], successor);
      expect(runtime.ownsGateway(binding), isTrue);
    });
  } finally {
    if (!releaseAuth.isCompleted) releaseAuth.complete();
    if (!releaseNextAuth.isCompleted) releaseNextAuth.complete();
    for (final socket in sockets) {
      if (!socket.releaseClose.isCompleted) socket.releaseClose.complete();
    }
    await tester.pumpWidget(const SizedBox.shrink());
    await _pumpStartupWork(tester, () async {
      await runtime.close();
      await fixture.runtime.close();
      await fixture.runtime.repository.settleIconAssignments();
      await fixture.db.close();
      await setup.db.close();
    });
    probeRelease.complete();
    evidence.dispose();
    await tester.runAsync(bridge.close);
    if (!verifyEarlyStatus) {
      debugPrint('AGENTS HANDOFF ${jsonEncode([...labels, ...trace])}');
    }
  }
}

Future<void> _openingReaderFailure(
  WidgetTester tester, {
  required bool preReturn,
}) async {
  final logs = captureServiceFailureLogs();
  final fixture = (await tester.runAsync(
    () => runtimeTestFixture(publicationReceipts: true),
  ))!;
  final trace = <String>[];
  final socket = _AgentsRevokeSocket(fixture.mailbox, trace);
  final connectivity = <bool?>[];
  final binding = runtimeTestRoutes.keys.single;
  const refusal = '{"code":"unauthenticated","type":"error"}';
  late HermesE2eMailbox decoder;
  var closedByPeer = false;
  void closePeer() {
    closedByPeer = true;
    socket.input.add(refusal);
    unawaited(socket.input.close());
  }

  if (!preReturn) {
    socket.afterReply = (frame) {
      if (frame['type'] == 'stored' && !closedByPeer) closePeer();
    };
  }
  final releaseConnect = Completer<void>();
  final runtime = HermesE2eRuntime(
    identity: const LocalDataIdentity.guest(),
    repository: fixture.runtime.repository,
    requireCurrent: () {},
    onConnectivity: (_, value) => connectivity.add(value),
    connect:
        ({
          required url,
          required binding,
          required endpoint,
          required sign,
          required epoch,
          required routing,
          pairId,
          now,
        }) async {
          decoder = HermesE2eMailbox.fromSocket(
            socket,
            Uri.parse('https://mailbox.example'),
            binding,
            endpoint,
            sign,
            epoch,
            () => DateTime.now().millisecondsSinceEpoch,
          );
          if (preReturn) {
            final auth = decoder.next();
            socket.input.add(
              '{"expires":600000,"session":"${'11' * 32}","type":"authenticated"}',
            );
            expect((await auth)['type'], 'authenticated');
            closePeer();
            await releaseConnect.future;
          }
          return decoder;
        },
  );
  try {
    final startup = runtime.start(runtimeTestRoutes);
    await _pumpStartupUntil(
      tester,
      () => closedByPeer && socket.closeCalls != 0,
    );
    expect(connectivity, preReturn ? isEmpty : [true, false, false]);
    final failure = await decoder.next().then<Object>(
      (frame) => frame,
      onError: (Object error) => error,
    );
    expect(
      failure,
      isA<SocketException>().having(
        (error) => error.message,
        'first peer failure',
        'mailbox_closed',
      ),
    );
    expect(() => decoder.send({'type': 'lists'}), throwsA(same(failure)));
    expect(
      logs.where((line) => line.contains('stage=mailbox_reply')),
      isEmpty,
      reason: 'The close discarded the unread refusal',
    );
    if (preReturn) {
      expect(trace.where((line) => line.contains(' send ')), isEmpty);
    } else {
      final store = SecureProtocolStore(
        identity: const LocalDataIdentity.guest(),
        binding: binding,
        requireCurrent: () {},
      );
      final state = (await tester.runAsync(store.readSnapshot))!;
      expect(state['deviceChange'], isNull);
      expect(
        trace.where((line) => line.contains('"type":"publish"')),
        hasLength(1),
        reason: 'Peer close follows the opening delivery publication',
      );
    }
    releaseConnect.complete();
    socket.releaseClose.complete();
    await _pumpStartupWork(tester, () => startup);
    expect(connectivity.last, isFalse);
    expect(
      logs.where((line) => line.contains('stage=membership_revision_wait')),
      isEmpty,
    );
    expect(
      logs,
      contains(
        allOf(
          contains(preReturn ? 'stage=open_list_sync' : 'stage=open_protocol'),
          contains('errorRuntimeType=SocketException'),
        ),
      ),
    );
    expect(runtime.gatewayGeneration(binding), isNull);
  } finally {
    if (!releaseConnect.isCompleted) releaseConnect.complete();
    if (!socket.releaseClose.isCompleted) socket.releaseClose.complete();
    await _pumpStartupWork(tester, () async {
      await runtime.close();
      await fixture.runtime.close();
      await fixture.runtime.repository.settleIconAssignments();
      await fixture.db.close();
    });
  }
}

enum _PollRefusalControl {
  buffered,
  closeFirst,
  legacyCloseOnly,
  temporary,
  nested,
  malformed,
  scopeUpdate,
  supersededStore,
  stoppedOwner,
  hostedRegistryLoss,
}

Future<void> _pollRefusalControl(
  WidgetTester tester,
  _PollRefusalControl control,
) async {
  final logs = captureServiceFailureLogs();
  final setup = createTestOverrides();
  final fixture = (await tester.runAsync(
    () => runtimeTestFixture(publicationReceipts: true),
  ))!;
  final evidence = HermesRuntimeConnectivity();
  final socket = _AgentsRevokeSocket(fixture.mailbox, []);
  final probeRelease = Completer<void>();
  final binding = runtimeTestRoutes.keys.single;
  final runtime = HermesE2eRuntime(
    identity: const LocalDataIdentity.guest(),
    repository: fixture.runtime.repository,
    requireCurrent: () {},
    onConnectivity: evidence.observe,
    connect:
        ({
          required url,
          required binding,
          required endpoint,
          required sign,
          required epoch,
          required routing,
          pairId,
          now,
        }) async => HermesE2eMailbox.fromSocket(
          socket,
          Uri.parse('https://mailbox.example'),
          binding,
          endpoint,
          sign,
          epoch,
          () => DateTime.now().millisecondsSinceEpoch,
        ),
  );
  final registryLoss = control == _PollRefusalControl.hostedRegistryLoss;
  final bridge = registryLoss
      ? (await tester.runAsync(_AgentsRevokeBridge.start))!
      : null;
  try {
    await _pumpStartupWork(tester, () => runtime.start(runtimeTestRoutes));
    final actor = await runtime.gateway(binding);
    final generation = runtime.gatewayGeneration(binding);
    await _mountAgentsRuntime(
      tester,
      runtime,
      evidence,
      setup.overrides,
      fixture.db,
      probeRelease,
    );
    final card = find.byKey(ValueKey('hermes-e2e-gateway-$binding'));
    await _scrollIntoReach(tester, card, 200);
    Finder label(String status) =>
        find.descendant(of: card, matching: find.text('Hermes · $status'));
    expect(label('Connected'), findsOneWidget);

    const refusal = {'type': 'error', 'code': 'unauthenticated'};
    if (bridge != null) {
      final admitted = protocolMap(
        (await tester.runAsync(
          () => bridge.call('connect', {
            'peer': 'B',
            'endpoint': actor.transport.protocol.endpoint,
          }),
        ))!,
      );
      expect(admitted['closes'], isEmpty);
      expect(
        jsonDecode((admitted['frames'] as List).single as String)['type'],
        'authenticated',
      );
      await tester.runAsync(() => bridge.call('registry_down', {}));
    }
    final frame = switch (control) {
      _PollRefusalControl.temporary => {
        'type': 'error',
        'code': 'temporarily_unavailable',
      },
      _PollRefusalControl.nested => {
        'type': 'add_code_rpc_result',
        'request_id': '11' * 16,
        'response': refusal,
      },
      _PollRefusalControl.malformed => {...refusal, 'detail': 'extra'},
      _ => refusal,
    };
    final raw = utf8.decode(canonical(frame));
    bool loss(String line) =>
        line.contains('operation=runtime_connectivity') &&
        line.contains('state=not_reachable');
    logs.clear();

    final buffered =
        control == _PollRefusalControl.buffered ||
        control == _PollRefusalControl.closeFirst;
    if (buffered) {
      socket.input.add(raw);
      await tester.pump();
      await tester.pump();
      expect(
        logs.where(loss),
        isEmpty,
        reason: 'An unread frame gives no evidence',
      );
      expect(label('Connected'), findsOneWidget);
    }
    if (control == _PollRefusalControl.closeFirst ||
        control == _PollRefusalControl.legacyCloseOnly) {
      unawaited(socket.input.close());
      await tester.pump();
      await tester.pump();
      expect(label('Not Connected'), findsOneWidget);
      expect(logs.any((line) => line.contains('stage=mailbox_reply')), isFalse);
      if (control == _PollRefusalControl.legacyCloseOnly) {
        expect(logs.where(loss), hasLength(1));
        debugPrint(
          'AGENTS LEGACY CLOSE ${jsonEncode(['Connected', 'Not Connected', ...socket.trace])}',
        );
      }
      return;
    }
    if (control == _PollRefusalControl.scopeUpdate) {
      await _pumpStartupWork(tester, () async {
        final snapshot = await actor.transport.protocol.store.readSnapshot();
        await fixture.mailbox.reply('device_scope', {
          'endpoint': actor.transport.protocol.endpoint,
          'scope': {
            ...protocolMap(snapshot['appScope']),
            'capabilityRevision': 2,
          },
        });
        await actor.transport.receiveBatch([
          canonical(fixture.mailbox.envelopes.last),
        ]);
      });
      expect(runtime.gatewayGeneration(binding), same(generation));
    }
    socket.holdFetch = true;
    await tester.pump(const Duration(seconds: 3));
    await _pumpStartupUntil(tester, () => socket.fetches.isNotEmpty);
    if (control == _PollRefusalControl.scopeUpdate) {
      expect(runtime.gatewayGeneration(binding), isNot(same(generation)));
      expect(await runtime.gateway(binding), same(actor));
    }
    if (control == _PollRefusalControl.supersededStore) {
      await _pumpStartupWork(
        tester,
        () => SecureProtocolStore.wipeIdentity(
          const LocalDataIdentity.guest(),
          const FlutterSecureStorage(),
        ),
      );
      expect(actor.transport.protocol.store.isCurrentGeneration, isFalse);
      expect(runtime.gatewayGeneration(binding), same(generation));
    }
    if (!buffered) {
      expect(
        logs.where(loss),
        isEmpty,
        reason: 'Sending the fetch gives no refusal evidence',
      );
    }
    String consumed = raw;
    if (bridge != null) {
      final response = protocolMap(
        (await tester.runAsync(
          () => bridge.call('frame', {
            'peer': 'B',
            'wire': socket.fetches.single,
          }),
        ))!,
      );
      consumed = (response['frames'] as List).single as String;
      expect(consumed, raw);
      expect(response['closes'], [4401]);
      await tester.runAsync(() => bridge.call('registry_up', {}));
    }
    if (!buffered) socket.input.add(consumed);
    // The decoder hands the frame to an existing waiter synchronously. Stop
    // invalidates the connection before that waiter can re-enter the gateway.
    final stopping = control == _PollRefusalControl.stoppedOwner
        ? runtime.stopBinding(binding)
        : null;
    await tester.pump();
    await tester.pump();
    expect(socket.closeCalls, greaterThan(0));
    final early =
        control == _PollRefusalControl.scopeUpdate ||
        control == _PollRefusalControl.buffered ||
        control == _PollRefusalControl.hostedRegistryLoss;
    expect(
      logs.where(loss),
      hasLength(early ? 1 : 0),
      reason: '${control.name} has the expected early connectivity evidence',
    );
    expect(label(early ? 'Not Connected' : 'Connected'), findsOneWidget);
    expect(logs.any((line) => line.contains('stage=tick ')), isFalse);
    socket.releaseClose.complete();
    await _pumpStartupWork(tester, () => stopping ?? runtime.tick());
    await tester.pump();
    expect(label('Not Connected'), findsOneWidget);
    expect(
      logs.any((line) => line.contains('stage=mailbox_removed_commit')),
      isFalse,
    );
    if (control == _PollRefusalControl.malformed ||
        control == _PollRefusalControl.temporary) {
      expect(
        logs.any(
          (line) =>
              line.contains('stage=tick ') &&
              line.contains('errorRuntimeType=FormatException'),
        ),
        isTrue,
        reason: 'Master closes and propagates the original mailbox failure',
      );
    }
  } finally {
    if (!socket.releaseClose.isCompleted) socket.releaseClose.complete();
    await tester.pumpWidget(const SizedBox.shrink());
    await _pumpStartupWork(tester, () async {
      await runtime.close();
      await fixture.runtime.close();
      await fixture.runtime.repository.settleIconAssignments();
      await fixture.db.close();
      await setup.db.close();
    });
    probeRelease.complete();
    evidence.dispose();
    if (bridge != null) await tester.runAsync(bridge.close);
  }
}

Future<void> _mountAgentsRuntime(
  WidgetTester tester,
  HermesE2eRuntime runtime,
  HermesRuntimeConnectivity evidence,
  List<Override> overrides,
  AppDatabase db,
  Completer<void> probeRelease,
) async {
  await tester.pumpWidget(
    _subject(
      remote: _FakeRemote(topology: HermesRemoteManagementTopology(const [])),
      reachabilityProbe: (_) => probeRelease.future,
      extraOverrides: [
        for (final override in overrides)
          if (override.origin != databaseProvider) override,
        ...streamOverrides(),
        hermesRuntimeConnectivityProvider.overrideWithValue(evidence),
        databaseProvider.overrideWithValue(db),
        hermesMessengerRepositoryProvider.overrideWithValue(runtime.repository),
        cachedAgentProfilesProvider.overrideWithValue(const {}),
        hermesE2eGatewaysProvider.overrideWith((_) async => runtimeTestRoutes),
        hermesE2eRuntimeProvider.overrideWith((_) async => runtime),
      ],
    ),
  );
}

Future<void> _nativeAdmissionControl(
  WidgetTester tester, {
  required bool embedded,
}) async {
  final logs = captureServiceFailureLogs();
  final setup = createTestOverrides();
  final fixture = (await tester.runAsync(runtimeTestFixture))!;
  final bridge = (await tester.runAsync(_AgentsRevokeBridge.start))!;
  final evidence = HermesRuntimeConnectivity();
  final probeRelease = Completer<void>();
  final authEntered = Completer<void>();
  final releaseAuth = Completer<int>();
  final binding = runtimeTestRoutes.keys.single;
  var attempts = 0;
  final runtime = HermesE2eRuntime(
    identity: const LocalDataIdentity.guest(),
    repository: fixture.runtime.repository,
    requireCurrent: () {},
    onConnectivity: evidence.observe,
    connect:
        ({
          required url,
          required binding,
          required endpoint,
          required sign,
          required epoch,
          required routing,
          pairId,
          now,
        }) async {
          if (++attempts == 1) {
            authEntered.complete();
            final status = await releaseAuth.future;
            throw WebSocketException('mailbox_upgrade_refused', status);
          }
          return fixture.mailbox;
        },
  );
  try {
    // The old reader's authenticated evidence carries through deliberate handoff.
    await _pumpStartupWork(tester, () async {
      await fixture.runtime.start(runtimeTestRoutes);
      await fixture.runtime.gateway(binding);
      evidence.observe(binding, true);
      await fixture.runtime.close();
    });
    await _mountAgentsRuntime(
      tester,
      runtime,
      evidence,
      setup.overrides,
      fixture.db,
      probeRelease,
    );
    await tester.pumpAndSettle();
    final card = find.byKey(ValueKey('hermes-e2e-gateway-$binding'));
    await _scrollIntoReach(tester, card, 200);
    Finder label(String status) =>
        find.descendant(of: card, matching: find.text('Hermes · $status'));
    expect(label('Connected'), findsOneWidget);
    logs.clear();

    final startup = runtime.start(runtimeTestRoutes);
    await _pumpStartupUntil(tester, () => authEntered.isCompleted);
    int status;
    if (embedded) {
      final outcome = await tester.runAsync(
        () => bridge.call('embedded_ceiling', {}),
      );
      expect(outcome, {'refusal': 'work_budget_exhausted', 'recovered': true});
      // The local server maps a challenge exception to HTTP 403 before upgrade.
      status = 403;
    } else {
      final snapshot = (await tester.runAsync(
        fixture.mailbox.connector.store.readSnapshot,
      ))!;
      final endpoint = snapshot['list']['body']['devices'][0]['id'] as String;
      await tester.runAsync(() => bridge.call('registry_down', {}));
      final outcome = protocolMap(
        (await tester.runAsync(
          () => bridge.call('admission', {'endpoint': endpoint}),
        ))!,
      );
      expect(outcome, {
        'status': 401,
        'body': {'error': 'unauthenticated'},
      });
      await tester.runAsync(() => bridge.call('registry_up', {}));
      status = outcome['status'] as int;
    }
    await tester.pump();
    expect(label('Connected'), findsOneWidget);
    expect(
      logs.where((line) => line.contains('operation=runtime_connectivity')),
      isEmpty,
      reason: 'No publication before the native HTTP $status completes',
    );

    releaseAuth.complete(status);
    await _pumpStartupWork(tester, () => startup);
    await tester.pump();
    expect(label('Not Connected'), findsOneWidget);
    final nativeDenial = logs.indexWhere(
      (line) => line.contains('upgradeStatus=http_$status'),
    );
    final reportedLoss = logs.indexWhere(
      (line) =>
          line.contains('operation=runtime_connectivity') &&
          line.contains('state=not_reachable'),
    );
    expect(nativeDenial, greaterThanOrEqualTo(0));
    expect(
      reportedLoss,
      greaterThan(nativeDenial),
      reason: 'Only native completion publishes HTTP $status admission loss',
    );
    await _pumpStartupWork(tester, runtime.tick);
    await tester.pump();
    expect(label('Connected'), findsOneWidget);
  } finally {
    if (!releaseAuth.isCompleted) releaseAuth.complete(403);
    await tester.pumpWidget(const SizedBox.shrink());
    await _pumpStartupWork(tester, () async {
      await runtime.close();
      await fixture.runtime.close();
      await fixture.runtime.repository.settleIconAssignments();
      await fixture.db.close();
      await setup.db.close();
    });
    probeRelease.complete();
    evidence.dispose();
    await tester.runAsync(bridge.close);
  }
}

final class _AgentsRevokeBridge {
  _AgentsRevokeBridge(this.process, this.output, this.errors);
  final Process process;
  final StreamIterator<String> output;
  final Future<String> errors;
  Object? lastResult;

  static Future<_AgentsRevokeBridge> start() async {
    final process = await Process.start('bun', [
      'test/support/agents_revoke_bridge.ts',
    ]);
    return _AgentsRevokeBridge(
      process,
      StreamIterator(
        process.stdout.transform(utf8.decoder).transform(const LineSplitter()),
      ),
      process.stderr.transform(utf8.decoder).join(),
    );
  }

  Future<Object?> call(String operation, Map<String, Object?> fields) async {
    process.stdin.writeln(jsonEncode({'operation': operation, ...fields}));
    await process.stdin.flush();
    if (!await output.moveNext()) {
      throw StateError('Agents bridge exited: ${await errors}');
    }
    final reply = protocolMap(jsonDecode(output.current));
    if (reply.containsKey('error')) throw StateError(reply['error'] as String);
    return lastResult = reply['result'];
  }

  Future<void> close() async {
    await process.stdin.close();
    await output.cancel();
    final exit = await process.exitCode;
    expect(exit, 0, reason: await errors);
  }
}

final class _AgentsRevokeSocket extends Stream<dynamic> implements WebSocket {
  _AgentsRevokeSocket(this.connector, this.trace, {this.peer = 'B'});
  final String peer;
  final RuntimeTestMailbox connector;
  final List<String> trace;
  final input = StreamController<String>(sync: true);
  final releaseClose = Completer<void>();
  bool holdFetch = false;
  void Function(Map<String, dynamic>)? afterReply;
  final fetches = <String>[];
  int closeCalls = 0;

  @override
  int get closeCode => 4401;

  @override
  String get closeReason => 'unauthenticated';

  @override
  StreamSubscription<dynamic> listen(
    void Function(dynamic)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => input.stream.listen(
    onData,
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );

  @override
  void add(dynamic data) {
    final wire = data as String;
    final frame = protocolMap(jsonDecode(wire));
    trace.add('$peer send ${_normaliseAgentsFrame(wire)}');
    if (holdFetch && frame['type'] == 'fetch') {
      fetches.add(wire);
      return;
    }
    if (frame['type'] == 'push_target') {
      input.add('{"type":"push_target_ok"}');
      return;
    }
    unawaited(() async {
      if (frame['type'] == 'publish') {
        await connector.publish(canonical(frame['envelope']));
      } else {
        connector.send(frame);
      }
      final reply = await connector.next();
      if (!input.isClosed) {
        input.add(utf8.decode(canonical(reply)));
        afterReply?.call(reply);
      }
    }());
  }

  @override
  Future<void> close([int? code, String? reason]) async {
    trace.add('$peer close ${code ?? '-'} ${reason ?? '-'}');
    closeCalls++;
    await releaseClose.future;
    if (!input.isClosed) unawaited(input.close());
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

String _normaliseAgentsFrame(String wire) {
  final frame = protocolMap(jsonDecode(wire));
  if (frame['type'] != 'publish') return wire;
  final envelope = protocolMap(frame['envelope']);
  final header = protocolMap(envelope['header']);
  for (final field in ['id', 'nonce', 'time']) {
    header[field] = 'generated';
  }
  if (header['epoch'] == 2) {
    for (final recipient in header['recipients'] as List) {
      recipient['key_id'] =
          'generated:${(recipient['key_id'] as String).length}';
    }
  }
  for (final wrap in envelope['wraps'] as List) {
    wrap['enc'] = 'generated:${(wrap['enc'] as String).length}';
    wrap['ct'] = 'generated:${(wrap['ct'] as String).length}';
  }
  for (final field in ['ciphertext', 'signature']) {
    envelope[field] = 'generated:${(envelope[field] as String).length}';
  }
  return utf8.decode(canonical(frame));
}
