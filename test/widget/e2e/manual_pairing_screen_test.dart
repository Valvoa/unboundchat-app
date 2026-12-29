// SPDX-License-Identifier: MIT
import 'package:unboundchat/features/chat/domain/engine_ref.dart';
import '../../support/e2e_controller_fixture.dart';
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/backend_build_profile.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/services/byoc/byoc_models.dart';
import 'package:unboundchat/services/byoc/boot_admission.dart';
import 'package:unboundchat/features/e2e/application/manual_pairing_controller.dart';
import 'package:unboundchat/features/e2e/application/pairing_controller.dart';
import 'package:unboundchat/features/e2e/data/add_code_provider.dart';
import 'package:unboundchat/features/e2e/data/e2e_pairing_provider.dart';
import 'package:unboundchat/features/e2e/data/manual_pairing_provider.dart';
import 'package:unboundchat/features/e2e/presentation/pairing_page.dart';
import 'package:unboundchat/features/e2e/presentation/pairing_screen.dart';
import 'package:unboundchat/features/hermes/presentation/widgets/hermes_command_block.dart';
import 'package:unboundchat/features/settings/presentation/widgets/dialog_primitives.dart';
import 'package:unboundchat/features/settings/presentation/screens/auth_method_screen.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/e2e/manual_pairing_clock.dart';
import 'package:unboundchat/services/platform/screen_awake.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/cta_button.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/state_card.dart';
import 'package:unboundchat/shared/widgets/open_rail/wait_indicator.dart';

import '../../helpers/deployment_fixtures.dart';
import 'manual_pairing_design_capture_test.dart'
    show designManualPairingCommand;
import 'manual_pairing_test_support.dart';

void main() {
  final now = DateTime(2026, 10, 24, 12);
  ManualPairingWaitingForServer waiting([int minutes = 10]) =>
      ManualPairingWaitingForServer(
        designManualPairingCommand,
        now.add(Duration(minutes: minutes)),
      );
  final logs = <String>[];
  setUp(() {
    logs.clear();
    AppLogger.instance.installSessionSink(logs.add);
    BackendBuildProfile.debugSelectedOverride = BackendBuildProfile.fromValues(
      DeploymentFixtures.values('production')
        ..[BackendBuildProfileDefines.connectorReleaseBaseUrl] =
            'https://docs.example.test/setup/connector',
    );
  });
  tearDown(() {
    AppLogger.instance.clearSessionSink();
    BackendBuildProfile.debugSelectedOverride = null;
  });

  Future<void> pump(
    WidgetTester tester,
    ManualPairingSession session, {
    PasteActions? actions,
    DateTime Function()? clock,
    void Function(
      Object lease, {
      required bool enabled,
      required String reason,
    })?
    keepScreenAwake,
  }) async {
    final elapsedStart = tester.binding.clock.now();
    final pasteFixture = E2eControllerFixture<PairingController, PairingState>(
      () => PairingController((ref) => actions ?? PasteActions()),
    );

    await tester.pumpWidget(
      pasteFixture.scope(
        ProviderScope(
          child: MaterialApp(
            theme: AppTheme.buildLight(),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(context).copyWith(disableAnimations: true),
              child: child!,
            ),
            home: PairingScreen(
              controllerProvider: pasteFixture.provider,
              manualController: session,
              now: clock ?? () => now,
              elapsed: () =>
                  tester.binding.clock.now().difference(elapsedStart),
              keepScreenAwake: keepScreenAwake,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
      pasteFixture.container.dispose();
      if (session case final ChangeNotifier notifier) {
        notifier.dispose();
      }
    });
  }

  Future<void> revealPaste(WidgetTester tester) async {
    final l = await AppLocalizations.delegate.load(const Locale('en'));
    await tester.ensureVisible(find.text(l.e2eManualPairSelfHostedLink));
    await tester.tap(find.text(l.e2eManualPairSelfHostedLink));
    await tester.pumpAndSettle();
  }

  void backgroundAndResume(WidgetTester tester) {
    for (final state in [
      AppLifecycleState.inactive,
      AppLifecycleState.hidden,
      AppLifecycleState.paused,
      AppLifecycleState.hidden,
      AppLifecycleState.inactive,
      AppLifecycleState.resumed,
    ]) {
      tester.binding.handleAppLifecycleStateChanged(state);
    }
  }

  testWidgets(
    'waiting holds the shared screen-awake lease until it stops or closes',
    (tester) async {
      const channel = MethodChannel('com.marko.unboundchat/screen_awake');
      final messenger = tester.binding.defaultBinaryMessenger;
      final calls = <bool>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call.arguments as bool);
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final awake = ScreenAwake();
      final session = ManualSession(waiting());
      await pump(tester, session, keepScreenAwake: awake.setEnabled);
      expect(calls, [true]);
      session.show(const ManualPairingVerifying());
      await tester.pump();
      expect(calls, [true]);
      session.show(const ManualPairingExpired());
      await tester.pump();
      expect(calls, [true, false]);
      session.show(waiting());
      await tester.pump();
      expect(calls, [true, false, true]);
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
      expect(calls, [true, false, true, false]);
      // No lease is left: a lone probe lease switches the native flag again.
      final probe = Object();
      awake.setEnabled(probe, enabled: true, reason: 'probe');
      awake.setEnabled(probe, enabled: false, reason: 'probe');
      await tester.pump();
      expect(calls, [true, false, true, false, true, false]);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );

  testWidgets('the routed page shares the add-device screen-awake flag', (
    tester,
  ) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          manualPairingControllerProvider.overrideWith((ref, legacySource) {
            final controller = ManualPairingController(
              ownerForOperation: (_) => throw StateError('No owner'),
              mailbox: (_, _, _, _) async => throw StateError('No mailbox'),
              onPaired: (_) async {},
              mailboxUrl: 'wss://mailbox.example/e2e/v1',
            );
            ref.onDispose(controller.dispose);
            return controller;
          }),
          e2ePairingControllerProvider.overrideWith2((legacySource) {
            final controller = PairingController((ref) => PasteActions());
            return controller;
          }),
        ],
        child: MaterialApp(
          theme: AppTheme.buildLight(),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: const E2ePairingPage(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final screen = find.byType(PairingScreen);
    expect(
      tester.widget<PairingScreen>(screen).keepScreenAwake,
      ProviderScope.containerOf(
        tester.element(screen),
      ).read(addCodeScreenAwakeProvider).setEnabled,
    );
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  testWidgets('route exit preserves manual pairing for return', (tester) async {
    final session = ManualSession(waiting());
    await pump(tester, session);
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
    expect(session.cancels, 0);
  });

  testWidgets('background and screen lock resume the retained setup', (
    tester,
  ) async {
    final session = ManualSession(waiting());
    await pump(tester, session);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump();
    expect(session.cancels, 0);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(session.starts, 2);
    expect(session.state, isA<ManualPairingWaitingForServer>());
    expect(session.cancels, 0);
  });

  for (final state in <ManualPairingState>[
    const ManualPairingIdle(),
    const ManualPairingCancelled(),
    const ManualPairingExpired(),
    const ManualPairingPaired('fixture-binding'),
  ]) {
    testWidgets(
      'resume does not start hosted setup from ${state.runtimeType}',
      (tester) async {
        final session = ManualSession(state);
        await pump(tester, session);
        backgroundAndResume(tester);
        await tester.pump();
        expect(session.starts, 1);
        expect(logs.join(), contains('state=inactive'));
      },
    );
  }

  for (final (error, text) in <(LoggableError, String)>[
    (
      const ByocException(
        ByocFailure.agentLimitReached,
        httpStatus: 429,
        relayError: BootRelayError.quotaExceeded,
      ),
      'This account has reached its agent limit. Remove an agent you no longer use in Settings → Agents, then try again.',
    ),
    (
      const BootAdmissionException(BootAdmissionFailure.deviceQuota),
      'This phone has reached its limit for new agents. Remove an agent you no longer use, or try again tomorrow.',
    ),
    (
      const BootAdmissionException(BootAdmissionFailure.networkQuota),
      'Too many new agents were set up from this network. Try again later.',
    ),
    (
      const BootAdmissionException(BootAdmissionFailure.globalQuota),
      'Setting up agents without an account is paused for today. Try again tomorrow.',
    ),
  ]) {
    for (final result in [
      'ok',
      'rejected',
      'exception',
      'unconfigured',
      'missing',
    ]) {
      testWidgets('guide $result uses the deployment and logs the outcome', (
        tester,
      ) async {
        if (result == 'unconfigured') {
          BackendBuildProfile.debugSelectedOverride =
              BackendBuildProfile.unconfigured;
        } else if (result == 'missing') {
          BackendBuildProfile.debugSelectedOverride =
              BackendBuildProfile.fromValues(
                DeploymentFixtures.values('production')
                  ..[BackendBuildProfileDefines.connectorReleaseBaseUrl] = '',
              );
        }
        const channel = MethodChannel('plugins.flutter.io/url_launcher');
        final urls = <String>[];
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          channel,
          (call) async {
            if (call.method == 'launch') {
              urls.add((call.arguments as Map)['url'] as String);
              if (result == 'exception') {
                throw PlatformException(code: 'unavailable');
              }
              return result == 'ok';
            }
            return true;
          },
        );
        addTearDown(
          () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            channel,
            null,
          ),
        );
        final session = ManualSession(waiting());
        await pump(tester, session);
        expect(
          find.text('Hermes or OpenClaw must already run on this server.'),
          findsOneWidget,
        );
        await tester.tap(find.text('Step-by-step guide'));
        await tester.pumpAndSettle();
        expect(
          urls,
          result == 'unconfigured' || result == 'missing'
              ? isEmpty
              : ['https://docs.example.test/setup/connector'],
        );
        expect(logs.join(), contains('operation=pair_guide_link'));
        expect(logs.join(), contains('state=started'));
        expect(
          logs.join(),
          contains(result == 'ok' ? 'state=ok' : 'state=failed'),
        );
        if (result != 'ok') {
          expect(logs.join(), contains('errorCode=byoc_unknown'));
        }
        await tester.tap(
          find.text('Self-hosted connector? Paste its pairing text'),
        );
        await tester.pumpAndSettle();
        expect(find.text('Step-by-step guide'), findsNothing);
        expect(
          find.text('Hermes or OpenClaw must already run on this server.'),
          findsNothing,
        );
        session.show(const ManualPairingPaired('fixture-binding'));
        await tester.pumpAndSettle();
        expect(find.text('Step-by-step guide'), findsNothing);
      });
    }

    testWidgets('manual admission ${error.errorCode} shows specific recovery', (
      tester,
    ) async {
      final controller = ManualPairingController(
        ownerForOperation: (_) => throw error,
        mailbox: (_, _, _, _) async => {},
        mailboxUrl: 'wss://mailbox.example/e2e/v1',
        onPaired: (_) async {},
      );
      await pump(tester, controller);
      expect(find.text(text), findsOneWidget);
      expect(find.text('Pairing did not finish. Try again.'), findsNothing);
      expect(
        logs,
        contains(
          allOf(
            contains('api.hermes_pairing.failed'),
            contains('errorCode=${error.errorCode}'),
            contains('errorRuntimeType='),
          ),
        ),
      );
    });
  }

  for (final text in ['', '   ']) {
    testWidgets('empty Continue preserves the manual wait ($text)', (
      tester,
    ) async {
      final session = ManualSession(waiting());
      final actions = PasteActions();
      await pump(tester, session, actions: actions);
      await revealPaste(tester);
      await tester.enterText(find.byType(TextField), text);
      await tester.ensureVisible(find.text('Continue'));
      await tester.tap(find.text('Continue'));
      await tester.pumpAndSettle();
      expect(session.cancels, 0);
      expect(
        logs,
        contains(
          allOf(
            contains('ui.manual_pair_paste.blocked'),
            contains('reason=empty_input'),
          ),
        ),
      );
      expect(actions.starts, 0);
      expect(session.state, isA<ManualPairingWaitingForServer>());
      expect(find.text('Waiting for your server…'), findsOneWidget);
    });
  }

  testWidgets('guest refusal offers sign-in and secondary new command', (
    tester,
  ) async {
    final session = ManualSession(
      const ManualPairingFailed(AppErrorCode.guestAdmissionDisabled),
    );
    await pump(tester, session);
    final signIn = find.widgetWithText(CtaButton, 'Sign In');
    final retry = find.widgetWithText(CtaButton, 'Get a new command');
    expect(signIn, findsOneWidget);
    expect(tester.widget<CtaButton>(signIn).variant, CtaVariant.primary);
    expect(tester.widget<CtaButton>(retry).variant, CtaVariant.secondary);
    await tester.tap(signIn);
    await tester.pumpAndSettle();
    expect(find.byType(AuthMethodScreen), findsOneWidget);
    expect(find.text('Sign in or create account with email'), findsOneWidget);
    expect(session.retries, 0);
    Navigator.of(tester.element(find.byType(AuthMethodScreen))).pop();
    await tester.pumpAndSettle();
    await tester.tap(retry);
    await tester.pumpAndSettle();
    expect(session.retries, 1);
    expect(logs.join(), contains('event=ui.manual_pair_new_command.observed'));
  });

  for (final code in [
    AppErrorCode.bootUnauthenticated,
    AppErrorCode.byocInvalidToken,
  ]) {
    testWidgets('$code refusal offers sign-in and secondary new command', (
      tester,
    ) async {
      await pump(tester, ManualSession(ManualPairingFailed(code)));
      expect(
        find.text('Pairing requires sign-in. Sign in and try again.'),
        findsOneWidget,
      );
      final signIn = find.widgetWithText(CtaButton, 'Sign In');
      final retry = find.widgetWithText(CtaButton, 'Get a new command');
      expect(signIn, findsOneWidget);
      expect(tester.widget<CtaButton>(signIn).variant, CtaVariant.primary);
      expect(tester.widget<CtaButton>(retry).variant, CtaVariant.secondary);
    });
  }

  testWidgets('quota refusal offers only a primary new command', (
    tester,
  ) async {
    await pump(
      tester,
      ManualSession(const ManualPairingFailed(AppErrorCode.bootQuotaExceeded)),
    );
    expect(find.widgetWithText(CtaButton, 'Sign In'), findsNothing);
    final retry = find.widgetWithText(CtaButton, 'Get a new command');
    expect(tester.widget<CtaButton>(retry).variant, CtaVariant.primary);
  });

  testWidgets('waiting matches the approved order and starts on open', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    final session = ManualSession(waiting());
    await pump(tester, session);
    expect(session.starts, 1);
    expect(find.text('Waiting for your server…'), findsOneWidget);
    expect(find.text('Works for 10 min'), findsOneWidget);
    expect(find.byType(PixelHopIndicator), findsOneWidget);
    final command = tester.widget<HermesCommandBlock>(
      find.byType(HermesCommandBlock),
    );
    expect(command.command, designManualPairingCommand);
    expect(command.horizontalScroll, isTrue);
    final l = await AppLocalizations.delegate.load(const Locale('en'));
    expect(find.byType(TextField), findsNothing);
    expect(
      find.text(l.e2eManualPairSelfHostedHeader.toUpperCase()),
      findsNothing,
    );
    final link = find.bySemanticsLabel(l.e2eManualPairSelfHostedLink);
    expect(link, findsOneWidget);
    expect(tester.getSemantics(link).flagsCollection.isButton, isTrue);
    expect(tester.getSize(link).height, greaterThanOrEqualTo(44));
    expect(find.text(l.e2eManualPairAlreadyInstalled), findsOneWidget);
    await revealPaste(tester);
    expect(find.text(l.e2eManualPairSelfHostedLink), findsNothing);
    final paste = tester.widget<TextField>(find.byType(TextField));
    expect(paste.maxLength, 8192);
    expect(paste.autocorrect, isFalse);
    expect(paste.enableSuggestions, isFalse);
    expect(paste.enableIMEPersonalizedLearning, isFalse);
    expect(
      tester
          .widget<CtaButton>(find.widgetWithText(CtaButton, 'Continue'))
          .variant,
      CtaVariant.secondary,
    );
    final texts = [
      'Run this on your server. It installs Unbound Connector and pairs it with this phone.',
      'Unbound Connector',
      'Waiting for your server…',
      'SELF-HOSTED CONNECTOR',
      'Continue',
    ];
    final positions = texts
        .map((t) => tester.getTopLeft(find.text(t)).dy)
        .toList();
    expect(positions, orderedEquals([...positions]..sort()));
    semantics.dispose();
  });

  for (final (state, text, callout) in <(ManualPairingState, String, bool)>[
    (const ManualPairingReserving(), 'Preparing…', false),
    (const ManualPairingVerifying(), 'Checking your server…', false),
    (const ManualPairingExpired(), 'This command expired.', true),
    (
      const ManualPairingFailed('guest_admission_disabled'),
      'Pairing requires sign-in. Sign in and try again.',
      true,
    ),
    (
      const ManualPairingFailed('boot_unauthenticated'),
      'Pairing requires sign-in. Sign in and try again.',
      true,
    ),
    (
      const ManualPairingFailed('byoc_unknown'),
      'Pairing did not finish. Try again.',
      true,
    ),
    (
      const ManualPairingTimedOut('provider_timeout'),
      'Pairing did not finish. Try again.',
      true,
    ),
  ]) {
    testWidgets('renders ${state.runtimeType}', (tester) async {
      final session = ManualSession(waiting());
      await pump(tester, session);
      session.show(state);
      await tester.pumpAndSettle();
      expect(find.text(text), findsOneWidget);
      expect(find.text('Works for 10 min'), findsNothing);
      expect(find.byType(AppCallout), callout ? findsOneWidget : findsNothing);
      if (callout) {
        expect(find.text('Get a new command'), findsOneWidget);
        expect(
          tester.widget<AppCallout>(find.byType(AppCallout)).tone,
          state is ManualPairingExpired
              ? CalloutTone.warning
              : CalloutTone.error,
        );
      } else {
        expect(find.byType(PixelHopIndicator), findsOneWidget);
      }
      expect(find.byType(TextField), findsNothing);
      expect(tester.takeException(), isNull);
    });
  }

  for (final jump in [const Duration(hours: -1), const Duration(hours: 1)]) {
    testWidgets('countdown ignores live wall jump $jump', (tester) async {
      var wall = now;
      final session = ManualSession(waiting());
      await pump(tester, session, clock: () => wall);
      expect(find.text('Works for 10 min'), findsOneWidget);
      wall = wall.add(jump);
      await tester.pump(const Duration(minutes: 1));
      expect(find.text('Works for 9 min'), findsOneWidget);
      // Repeated wait notifications cannot capture the shifted wall epoch.
      session.show(waiting());
      await tester.pump(const Duration(minutes: 1));
      expect(find.text('Works for 8 min'), findsOneWidget);
      await tester.pump(const Duration(minutes: 8));
      expect(find.text('Works for 0 min'), findsOneWidget);
    });
  }

  for (final jump in [const Duration(hours: -1), const Duration(hours: 1)]) {
    testWidgets('reattached countdown uses the retained owner epoch $jump', (
      tester,
    ) async {
      var wall = now;
      var elapsed = Duration.zero;
      final clock = ManualPairingClock(
        wallNow: () => wall.millisecondsSinceEpoch,
        elapsed: () => elapsed,
      );
      final session = ManualSession(
        ManualPairingWaitingForServer(
          designManualPairingCommand,
          now.add(const Duration(minutes: 10)),
          now: () => DateTime.fromMillisecondsSinceEpoch(clock.now()),
        ),
      );
      wall = wall.add(jump);
      elapsed = const Duration(minutes: 5);
      await pump(tester, session, clock: () => wall);
      expect(find.text('Works for 5 min'), findsOneWidget);
      session.show(const ManualPairingVerifying());
      await tester.pump();
      elapsed += const Duration(minutes: 1);
      session.show(
        ManualPairingWaitingForServer(
          designManualPairingCommand,
          now.add(const Duration(minutes: 10)),
          now: () => DateTime.fromMillisecondsSinceEpoch(clock.now()),
        ),
      );
      await tester.pump();
      expect(find.text('Works for 4 min'), findsOneWidget);
      elapsed += const Duration(minutes: 1);
      await tester.pump(const Duration(minutes: 1));
      expect(find.text('Works for 3 min'), findsOneWidget);
    });
  }

  testWidgets('rounds up minutes and refreshes each minute', (tester) async {
    var clock = now;
    final session = ManualSession(
      ManualPairingWaitingForServer(
        designManualPairingCommand,
        now.add(const Duration(seconds: 61)),
      ),
    );
    await pump(tester, session, clock: () => clock);
    expect(find.text('Works for 2 min'), findsOneWidget);
    clock = now.add(const Duration(minutes: 1));
    await tester.pump(const Duration(minutes: 1));
    expect(find.text('Works for 1 min'), findsOneWidget);
  });

  testWidgets('poll notifications do not postpone the minute refresh', (
    tester,
  ) async {
    var clock = now;
    final session = ManualSession(waiting());
    await pump(tester, session, clock: () => clock);
    clock = now.add(const Duration(seconds: 30));
    await tester.pump(const Duration(seconds: 30));
    session.show(waiting());
    await tester.pump();
    clock = now.add(const Duration(minutes: 1));
    await tester.pump(const Duration(seconds: 30));
    expect(find.text('Works for 9 min'), findsOneWidget);
  });

  testWidgets(
    'expired composition copies the displayed command and logs the tap',
    (tester) async {
      String? copied;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') {
            copied = (call.arguments as Map)['text'] as String;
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
      final session = ManualSession(waiting());
      await pump(tester, session);
      session.show(const ManualPairingExpired());
      await tester.pumpAndSettle();
      await tester.tap(find.text('Copy'));
      await tester.pumpAndSettle();
      expect(copied, designManualPairingCommand);
      expect(
        logs.any(
          (s) =>
              s.contains('ui.manual_pair_copy.observed') &&
              s.contains('available=true'),
        ),
        isTrue,
      );
    },
  );

  testWidgets('copy deadline is logged as unknown with visible feedback', (
    tester,
  ) async {
    final write = Completer<Object?>();
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') return write.future;
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );
    await pump(tester, ManualSession(waiting()));
    await tester.tap(find.text('Copy'));
    await tester.pump(const Duration(seconds: 6));
    await tester.pumpAndSettle();
    expect(
      logs.any(
        (s) =>
            s.contains('ui.manual_pair_copy.timed_out') &&
            s.contains('errorCode=clipboard_write_failed') &&
            s.contains('errorRuntimeType=TimeoutException'),
      ),
      isTrue,
    );
    expect(logs.any((s) => s.contains('ui.manual_pair_copy.failed')), isFalse);
    final l = await AppLocalizations.delegate.load(const Locale('en'));
    expect(find.text(l.e2eKeysCopyFailed), findsOneWidget);
    write.complete(null);
    await tester.pump();
  });

  testWidgets(
    'expiry keeps the command and retry shows a fresh one with a safe tap log',
    (tester) async {
      final session = ManualSession(waiting());
      await pump(tester, session);
      session.show(const ManualPairingExpired());
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<HermesCommandBlock>(find.byType(HermesCommandBlock))
            .command,
        designManualPairingCommand,
      );
      session.retryState = ManualPairingWaitingForServer(
        'new-fixture-command',
        now.add(const Duration(minutes: 10)),
      );
      await tester.tap(find.text('Get a new command'));
      await tester.pumpAndSettle();
      expect(session.retries, 1);
      expect(find.text('Waiting for your server…'), findsOneWidget);
      expect(
        tester
            .widget<HermesCommandBlock>(find.byType(HermesCommandBlock))
            .command,
        'new-fixture-command',
      );
      expect(
        logs.any((s) => s.contains('ui.manual_pair_new_command.observed')),
        isTrue,
      );
      expect(logs.join(), isNot(contains('new-fixture-command')));
      expect(logs.join(), isNot(contains('ub1.')));
    },
  );

  testWidgets(
    'copy writes the exact command and shows success with no command in logs',
    (tester) async {
      String? copied;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') {
            copied = (call.arguments as Map)['text'] as String;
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
      await pump(tester, ManualSession(waiting()));
      await tester.tap(find.text('Copy'));
      await tester.pumpAndSettle();
      expect(copied, designManualPairingCommand);
      final l = await AppLocalizations.delegate.load(const Locale('en'));
      expect(find.text(l.copiedToClipboard), findsOneWidget);
      expect(
        logs.any((s) => s.contains('ui.manual_pair_copy.started')),
        isTrue,
      );
      expect(logs.any((s) => s.contains('ui.manual_pair_copy.ok')), isTrue);
      expect(logs.join(), isNot(contains('ub1.')));
    },
  );

  testWidgets(
    'copy failure is visible and logged without platform error text',
    (tester) async {
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') {
            throw PlatformException(code: 'private-clipboard-error');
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
      await pump(tester, ManualSession(waiting()));
      await tester.tap(find.text('Copy'));
      await tester.pumpAndSettle();
      final l = await AppLocalizations.delegate.load(const Locale('en'));
      expect(find.text(l.e2eKeysCopyFailed), findsOneWidget);
      expect(
        logs.any(
          (s) =>
              s.contains('ui.manual_pair_copy.failed') &&
              s.contains('errorCode=clipboard_write_failed') &&
              s.contains('errorRuntimeType=ApplicationError'),
        ),
        isTrue,
      );
      expect(logs.join(), isNot(contains('private-clipboard-error')));
      expect(logs.join(), isNot(contains('ub1.')));
    },
  );

  for (final timeout in [false, true]) {
    testWidgets(
      'real controller ${timeout ? 'timeout' : 'failure'} is visible and logged',
      (tester) async {
        final controller = ManualPairingController(
          ownerForOperation: (_) => throw timeout
              ? TimeoutException('private-reservation-error')
              : StateError('private-reservation-error'),
          mailbox: (_, binding, operation, body) async => {},
          mailboxUrl: 'wss://mailbox.example/e2e/v1',
          releaseBaseUrl: 'https://releases.example/connector',
          onPaired: (_) async {},
        );
        await pump(tester, controller);
        expect(find.text('Pairing did not finish. Try again.'), findsOneWidget);
        expect(
          logs.any(
            (s) =>
                s.contains(
                  timeout
                      ? 'api.hermes_pairing.timed_out'
                      : 'api.hermes_pairing.failed',
                ) &&
                s.contains(
                  timeout
                      ? 'errorCode=provider_timeout'
                      : 'errorCode=operation_invalid_state',
                ) &&
                s.contains(
                  timeout
                      ? 'errorRuntimeType=TimeoutException'
                      : 'errorRuntimeType=StateError',
                ),
          ),
          isTrue,
        );
        expect(logs.join(), isNot(contains('private-reservation-error')));
      },
    );
  }

  testWidgets(
    'paste joins manual cancellation before starting console pairing',
    (tester) async {
      final session = ManualSession(waiting());
      final retired = Completer<void>();
      session.onCancel = () => retired.future;
      final actions = PasteActions(
        onStart: () => expect(retired.isCompleted, isTrue),
      );
      await pump(tester, session, actions: actions);
      await revealPaste(tester);
      await tester.enterText(find.byType(TextField), 'public-paste-fixture');
      await tester.ensureVisible(find.text('Continue'));
      await tester.tap(find.text('Continue'));
      await tester.pump();
      expect(session.cancels, 1);
      expect(actions.starts, 0);
      backgroundAndResume(tester);
      await tester.pump();
      expect(session.starts, 1, reason: 'Paste already owns the screen');
      retired.complete();
      await tester.pumpAndSettle();
      expect(actions.starts, 1);
      expect(find.text('abcd'), findsOneWidget);
      expect(find.text('Waiting for your server…'), findsNothing);
      for (var cycle = 0; cycle < 2; cycle++) {
        backgroundAndResume(tester);
        await tester.pump();
      }
      expect(session.starts, 1, reason: 'SAS comparison owns the screen');
      expect(logs.join(), contains('state=console_owned'));
    },
  );

  testWidgets('paste waits for a pending retry to start, then cancels it', (
    tester,
  ) async {
    final session = ManualSession(const ManualPairingExpired());
    final oldRetired = Completer<void>();
    final retryFinished = Completer<void>();
    session.onRetry = () async {
      session.show(const ManualPairingCancelled());
      await oldRetired.future;
      session.show(const ManualPairingReserving());
      await retryFinished.future;
    };
    final actions = PasteActions(onStart: () => expect(session.cancels, 1));
    await pump(tester, session, actions: actions);
    await tester.tap(find.text('Get a new command'));
    await tester.pumpAndSettle();
    await revealPaste(tester);
    await tester.enterText(find.byType(TextField), 'public-paste-fixture');
    await tester.ensureVisible(find.text('Continue'));
    await tester.tap(find.text('Continue'));
    await tester.pump();
    expect(actions.starts, 0);
    expect(session.cancels, 0);
    oldRetired.complete();
    await tester.pumpAndSettle();
    expect(session.cancels, 1);
    expect(actions.starts, 1);
    retryFinished.complete();
    await tester.pump();
  });

  testWidgets(
    'closing during retry preserves the new reservation after it starts',
    (tester) async {
      final session = ManualSession(const ManualPairingExpired());
      final oldRetired = Completer<void>();
      final retryFinished = Completer<void>();
      session.onRetry = () async {
        session.show(const ManualPairingCancelled());
        await oldRetired.future;
        session.show(const ManualPairingReserving());
        await retryFinished.future;
      };
      await pump(tester, session);
      await tester.tap(find.text('Get a new command'));
      await tester.pumpAndSettle();
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
      oldRetired.complete();
      await tester.pumpAndSettle();
      expect(session.cancels, 0);
      retryFinished.complete();
      await tester.pump();
    },
  );

  testWidgets(
    'leaving during manual cancellation never starts pasted pairing',
    (tester) async {
      final session = ManualSession(waiting());
      final retired = Completer<void>();
      session.onCancel = () => retired.future;
      final actions = PasteActions();
      await pump(tester, session, actions: actions);
      await revealPaste(tester);
      await tester.enterText(find.byType(TextField), 'public-paste-fixture');
      await tester.ensureVisible(find.text('Continue'));
      await tester.tap(find.text('Continue'));
      await tester.pump();
      await tester.pumpWidget(const SizedBox());
      retired.complete();
      await tester.pumpAndSettle();
      expect(actions.starts, 0);
    },
  );

  testWidgets('a completed manual pairing wins a race with paste', (
    tester,
  ) async {
    final session = ManualSession(waiting());
    session.onCancel = () async =>
        session.show(const ManualPairingPaired('fixture-binding'));
    final actions = PasteActions();
    await pump(tester, session, actions: actions);
    await revealPaste(tester);
    await tester.enterText(find.byType(TextField), 'public-paste-fixture');
    await tester.ensureVisible(find.text('Continue'));
    await tester.tap(find.text('Continue'));
    await tester.pumpAndSettle();
    expect(actions.starts, 0);
    expect(find.byType(StateCard), findsOneWidget);
  });

  testWidgets(
    'closing the screen preserves hosted setup and cancels QR consent',
    (tester) async {
      final session = ManualSession(waiting());
      final actions = PasteActions();
      await pump(tester, session, actions: actions);
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
      expect(session.cancels, 0);
      expect(actions.cancels, 1);
    },
  );

  testWidgets('paired shows the approved card and hands off its exact agent', (
    tester,
  ) async {
    final session = ManualSession(const ManualPairingPaired('fixture-binding'));
    HermesEngine? selectedEngine;
    final pasteFixture = E2eControllerFixture<PairingController, PairingState>(
      () => PairingController((ref) => PasteActions()),
    );

    await tester.pumpWidget(
      pasteFixture.scope(
        ProviderScope(
          child: MaterialApp(
            theme: AppTheme.buildLight(),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Builder(
              builder: (context) => TextButton(
                onPressed: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => PairingScreen(
                      controllerProvider: pasteFixture.provider,
                      manualController: session,
                      onAgentPaired: (engine) {
                        selectedEngine = engine;
                        Navigator.of(context).pop();
                      },
                    ),
                  ),
                ),
                child: const Text('Conversations'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Conversations'));
    await tester.pumpAndSettle();
    final l = await AppLocalizations.delegate.load(const Locale('en'));
    expect(
      tester.widget<StateCard>(find.byType(StateCard)).tone,
      StateCardTone.ok,
    );
    expect(find.text(l.e2ePairingSuccess), findsOneWidget);
    expect(find.text(l.byocDoneSubtitle), findsOneWidget);
    expect(find.byType(HermesCommandBlock), findsNothing);
    expect(find.byType(TextField), findsNothing);
    await tester.tap(find.text(l.byocStartChatting));
    await tester.pumpAndSettle();
    expect(selectedEngine?.gatewayId, 'fixture-binding');
    expect(find.text('Conversations'), findsOneWidget);
    expect(find.byType(PairingScreen), findsNothing);
    await tester.pumpWidget(const SizedBox());
    pasteFixture.container.dispose();
    session.dispose();
  });
}
