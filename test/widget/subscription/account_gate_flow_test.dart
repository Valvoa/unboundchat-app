// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/app_config.dart';
import 'package:unboundchat/core/config/page_transitions.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/shared/widgets/pending_identity_action_resumer.dart';
import 'package:unboundchat/shared/providers/account_checkout_provider.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/shared/utils/app_overlays.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/cta_button.dart';
import 'package:unboundchat/features/subscription/presentation/screens/subscription_screen.dart';
import 'package:unboundchat/services/subscription/subscription_status.dart';
import 'package:unboundchat/shared/providers/pending_identity_action.dart';
import 'package:unboundchat/shared/widgets/account_gate_flow.dart';
import 'package:unboundchat/shared/widgets/account_gate_sheet.dart';
import 'package:unboundchat/shared/widgets/upgrade_prompt_sheet.dart';

import '../../helpers/silent_error_log_capture.dart';
import '../../helpers/test_app.dart';
import 'account_gate_fixture.dart';

void main() {
  final logs = SilentErrorLogCapture();
  setUp(() async {
    await initTestPreferences();
    AppConfig.debugApplePureByokOverride = false;
    logs.lines.clear();
    logs.install();
  });
  tearDown(() {
    logs.clear();
    AppConfig.debugApplePureByokOverride = null;
    PlatformUI.debugIsDesktopOverride = null;
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('signed-out unknown keeps plans and only gates the buy tap', (
    tester,
  ) async {
    final fixture = AccountGateFixture();
    await pumpGateFixture(tester, fixture);
    expect(
      find.text('Choose your plan'),
      findsNothing,
    ); // Section is uppercase.
    expect(find.text('Monthly'), findsOneWidget);
    expect(find.text('Yearly'), findsOneWidget);
    expect(find.text('Cross-Device Sync'), findsNothing);
    await tapPageBuy(tester);
    expect(find.byType(AccountGateSheet), findsOneWidget);
    expect(find.text('Pro needs an account'), findsOneWidget);
    expect(fixture.authCalls, 0);
    expect(
      fixture.container.read(pendingIdentityActionProvider)?.packageIdentifier,
      'yearly',
    );
    expect(
      logs.lines.join('\n'),
      contains('subscription.account_gate.observed'),
    );
    await tester.tap(find.bySemanticsLabel('Close'));
    await tester.pumpAndSettle();
    expect(fixture.container.read(pendingIdentityActionProvider), isNull);
    expect(logs.lines.join('\n'), contains('dismissed'));
  });

  testWidgets('monthly survives anonymous account then opens checkout once', (
    tester,
  ) async {
    final fixture = AccountGateFixture();
    await pumpGateFixture(tester, fixture);
    await tester.tap(find.text('Monthly'));
    await tapPageBuy(tester);
    await tester.tap(find.text('Create Anonymous Account'));
    await tester.pumpAndSettle();
    expect(fixture.anonymousCalls, 1);
    expect(fixture.preparations, 1);
    expect(find.byType(UpgradePromptSheet), findsOneWidget);
    expect(
      tester
          .widget<UpgradePromptSheet>(find.byType(UpgradePromptSheet))
          .selectedPlanId,
      'monthly',
    );
    expect(fixture.purchases, 0);
    expect(fixture.container.read(pendingIdentityActionProvider), isNull);
    expect(logs.lines.join('\n'), contains('continued_to_checkout'));
  });

  for (final upgrade in [false, true]) {
    testWidgets('repeated buy activation opens one gate upgrade=$upgrade', (
      tester,
    ) async {
      final fixture = AccountGateFixture();
      await pumpGateFixture(tester, fixture, upgrade: upgrade);
      if (!upgrade) {
        await tester.scrollUntilVisible(
          find.byType(CtaButton),
          250,
          scrollable: find.byType(Scrollable).first,
        );
      }
      final activate = tester
          .widget<CtaButton>(find.byType(CtaButton))
          .onPressed!;
      activate();
      activate();
      await tester.pumpAndSettle();
      expect(find.byType(AccountGateSheet), findsOneWidget);
      expect(
        logs.lines.where((line) => line.contains('phase=shown')).length,
        1,
      );
      await tester.tap(find.bySemanticsLabel('Close'));
      await tester.pumpAndSettle();
      expect(fixture.container.read(pendingIdentityActionProvider), isNull);
    });
  }

  for (final timedOut in [false, true]) {
    testWidgets(
      'identity ${timedOut ? 'timeout' : 'failure'} is visible, logged, and retryable',
      (tester) async {
        final pending = Completer<bool>();
        final fixture = AccountGateFixture()..prepare = () => pending.future;
        await pumpGateFixture(tester, fixture);
        await tapPageBuy(tester);
        await tester.tap(find.text('Sign In'));
        await tester.pump();
        await tester.pump();
        expect(find.text('Preparing checkout…'), findsOneWidget);
        expect(
          find.text('Signed in with your anonymous account'),
          findsOneWidget,
        );
        if (timedOut) {
          await tester.pump(const Duration(seconds: 21));
        } else {
          pending.completeError(StateError('private-canary'));
          await tester.pump();
        }
        await tester.pumpAndSettle();
        expect(
          find.text(
            'Your account is ready, but checkout could not connect to it. Nothing was charged.',
          ),
          findsOneWidget,
        );
        expect(find.byType(UpgradePromptSheet), findsNothing);
        final export = logs.lines.join('\n');
        expect(
          export,
          contains(
            timedOut
                ? 'subscription.checkout_identity.timed_out'
                : 'subscription.checkout_identity.failed',
          ),
        );
        expect(export, contains('errorRuntimeType='));
        expect(
          export,
          contains(
            timedOut
                ? 'account_checkout_identity_timed_out'
                : 'account_checkout_identity_failed',
          ),
        );
        expect(export, isNot(contains('private-canary')));
        fixture.prepare = () async => false;
        await tester.tap(find.text('Retry'));
        await tester.pumpAndSettle();
        expect(fixture.preparations, 2);
        expect(find.byType(UpgradePromptSheet), findsOneWidget);
        if (timedOut) {
          pending.complete(false);
          await tester.pumpAndSettle();
        }
        expect(fixture.purchases, 0);
      },
    );
  }

  testWidgets('existing account Pro skips checkout', (tester) async {
    final fixture = AccountGateFixture()..prepare = () async => true;
    await pumpGateFixture(tester, fixture);
    await tapPageBuy(tester);
    await tester.tap(find.text('Sign In'));
    await tester.pumpAndSettle();
    expect(find.text('Pro Plan'), findsOneWidget);
    expect(find.byType(UpgradePromptSheet), findsNothing);
    expect(fixture.purchases, 0);
    expect(logs.lines.join('\n'), contains('already_pro'));
  });

  testWidgets(
    'email account return uses the specified strip without logging it',
    (tester) async {
      final pending = Completer<bool>();
      final fixture = AccountGateFixture()
        ..accountUser = gateEmailUser
        ..prepare = () => pending.future;
      await pumpGateFixture(tester, fixture);
      await tapPageBuy(tester);
      await tester.tap(find.text('Sign In'));
      await tester.pump();
      await tester.pump();
      expect(find.text('Signed in as reader@example.org'), findsOneWidget);
      expect(find.text('Preparing checkout…'), findsOneWidget);
      pending.complete(false);
      await tester.pumpAndSettle();
      expect(find.byType(UpgradePromptSheet), findsOneWidget);
      expect(logs.lines.join('\n'), isNot(contains('reader@example.org')));
    },
  );

  for (final failed in [false, true]) {
    testWidgets(
      'account route ${failed ? 'failure logs' : 'cancel clears'} pending work',
      (tester) async {
        final fixture = AccountGateFixture()..authResult = false;
        if (failed) fixture.authError = StateError('private-canary');
        await pumpGateFixture(tester, fixture);
        await tapPageBuy(tester);
        await tester.tap(find.text('Sign In'));
        await tester.pumpAndSettle();
        expect(fixture.container.read(pendingIdentityActionProvider), isNull);
        expect(fixture.preparations, 0);
        expect(find.byType(UpgradePromptSheet), findsNothing);
        expect(
          logs.lines.join('\n'),
          contains(failed ? 'subscription.account_gate.failed' : 'cancelled'),
        );
        expect(logs.lines.join('\n'), isNot(contains('private-canary')));
      },
    );
  }

  for (final upgrade in [false, true]) {
    for (final desktop in [false, true]) {
      testWidgets(
        'signed-out ${desktop ? 'desktop' : 'store'} upgrade=$upgrade restore gates recovery',
        (tester) async {
          final fixture = AccountGateFixture();
          await pumpGateFixture(
            tester,
            fixture,
            desktop: desktop,
            upgrade: upgrade,
          );
          if (!upgrade) {
            await tester.scrollUntilVisible(
              find.text('Restore Purchases'),
              250,
              scrollable: find.byType(Scrollable).first,
            );
          }
          await tester.tap(find.text('Restore Purchases'));
          await tester.pumpAndSettle();
          expect(find.text('Restore Pro from your account'), findsOneWidget);
          expect(
            find.textContaining('No purchase was found'),
            desktop ? findsNothing : findsOneWidget,
          );
          expect(fixture.restores, desktop ? 0 : 1);
          await tester.tap(find.text('Recover Existing Account'));
          await tester.pumpAndSettle();
          expect(fixture.recoveryCalls, 1);
          expect(
            desktop ? fixture.webRestores : fixture.restores,
            desktop ? 1 : 2,
          );
          expect(find.text('No purchases to restore'), findsOneWidget);
        },
      );
    }
  }

  testWidgets('App Store restore uses its own not-found copy', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    final fixture = AccountGateFixture();
    await pumpGateFixture(tester, fixture);
    await tester.scrollUntilVisible(
      find.text('Restore Purchases'),
      250,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.tap(find.text('Restore Purchases'));
    await tester.pumpAndSettle();
    expect(fixture.restores, 1);
    expect(
      find.text('No purchase was found on this App Store account.'),
      findsOneWidget,
    );
    expect(logs.lines.join('\n'), contains('store_none'));
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('store restore found retains Pro without an account', (
    tester,
  ) async {
    final fixture = AccountGateFixture()
      ..restoreResult = PurchaseSuccess(SubscriptionStatus.free());
    await pumpGateFixture(tester, fixture);
    final restore = find.text('Restore Purchases');
    await tester.scrollUntilVisible(
      restore,
      300,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.tap(restore);
    await tester.pumpAndSettle();
    expect(fixture.restores, 1);
    expect(find.text('Pro Plan'), findsOneWidget);
    expect(find.byType(AccountGateSheet), findsNothing);
    expect(fixture.user, isNull);
    expect(logs.lines.join('\n'), contains('store_found'));
  });

  testWidgets('partition replacement resumes the selected checkout only once', (
    tester,
  ) async {
    final authDone = Completer<bool?>();
    final fixture = AccountGateFixture();
    fixture.authenticate = (_) {
      fixture.user = gateUser;
      fixture.refresh();
      return authDone.future;
    };
    PlatformUI.debugIsDesktopOverride = false;
    await tester.pumpWidget(
      createTestApp(
        child: const _PartitionGateHost(),
        overrides: fixture.overrides,
      ),
    );
    fixture.container = ProviderScope.containerOf(
      tester.element(find.byType(Scaffold).first),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Monthly'));
    await tapPageBuy(tester);
    await tester.tap(find.text('Sign In'));
    await tester.pumpAndSettle();
    expect(find.text('partition-ready'), findsOneWidget);
    expect(find.byType(UpgradePromptSheet), findsOneWidget);
    expect(fixture.preparations, 1);
    authDone.complete(true);
    await tester.pumpAndSettle();
    expect(fixture.preparations, 1);
    expect(fixture.purchases, 0);
    expect(
      logs.lines
          .where((line) => line.contains('event=ui.pending_identity_action.ok'))
          .length,
      1,
    );
  });

  testWidgets(
    'a subscription screen opened elsewhere leaves the staged link to the '
    'resumer screen',
    (tester) async {
      final fixture = AccountGateFixture()
        ..pro = true
        ..user = gateUser;
      final action = PendingIdentityAction(
        kind: PendingIdentityActionKind.linkSubscription,
        requestedFromIdentity: const LocalDataIdentity.guest(),
        requestedAt: DateTime.now(),
        accountGate: true,
      );
      await tester.pumpWidget(
        createTestApp(
          child: const PendingIdentityActionResumer(
            child: Scaffold(body: Text('shell')),
          ),
          overrides: fixture.overrides,
        ),
      );
      final shell = tester.element(find.text('shell'));
      fixture.container = ProviderScope.containerOf(shell);
      await tester.pumpAndSettle();

      // Staged as the resumer stages it before it opens its own screen; the
      // screen Cloud Sync's upgrade banner reaches is handed no action.
      fixture.container
          .read(resumingIdentityActionProvider.notifier)
          .stage(action);
      unawaited(
        Navigator.of(
          shell,
        ).push(platformPageRoute(builder: (_) => const SubscriptionScreen())),
      );
      await tester.pumpAndSettle();
      expect(find.byType(SubscriptionScreen), findsOneWidget);
      expect(
        fixture.container.read(resumingIdentityActionProvider),
        same(action),
      );
      expect(fixture.links, 0);
      // Closing it uncovers the shell, whose resumer then opens its own.
      Navigator.of(tester.element(find.byType(SubscriptionScreen))).pop();
      await tester.pumpAndSettle();
      expect(find.byType(SubscriptionScreen), findsNothing);
      expect(
        fixture.container.read(resumingIdentityActionProvider),
        same(action),
      );

      fixture.container
          .read(pendingIdentityActionProvider.notifier)
          .record(action);
      await tester.pumpAndSettle();
      expect(find.byType(SubscriptionScreen), findsOneWidget);
      expect(fixture.container.read(resumingIdentityActionProvider), isNull);
      expect(fixture.links, 1);
    },
  );

  for (final newerDismissed in [false, true]) {
    testWidgets(
      newerDismissed
          ? 'an older gate continues once the newer gate was dismissed'
          : 'an older gate answering late leaves the newer launch pending',
      (tester) async {
        final auth = <Completer<bool?>>[];
        final continued = <String>[];
        final fixture = AccountGateFixture()
          ..authenticate = (_) {
            final done = Completer<bool?>();
            auth.add(done);
            return done.future;
          };
        PlatformUI.debugIsDesktopOverride = false;
        Widget gate(String name, String plan) => Expanded(
          child: Navigator(
            key: ValueKey(name),
            onGenerateRoute: (_) => MaterialPageRoute<void>(
              builder: (_) => Scaffold(
                body: Consumer(
                  builder: (context, ref, _) => TextButton(
                    onPressed: () => showAccountGate(
                      context: context,
                      ref: ref,
                      entryPoint: 'screen',
                      selectedPlanId: plan,
                      continueAction: () => continued.add(plan),
                    ),
                    child: Text('open $name'),
                  ),
                ),
              ),
            ),
          ),
        );
        Finder inGate(String name, Finder finder) =>
            find.descendant(of: find.byKey(ValueKey(name)), matching: finder);
        await tester.pumpWidget(
          createTestApp(
            overrides: fixture.overrides,
            child: Row(
              children: [gate('older', 'monthly'), gate('newer', 'yearly')],
            ),
          ),
        );
        fixture.container = ProviderScope.containerOf(
          tester.element(find.byType(Scaffold).first),
        );
        await tester.tap(find.text('open older'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('open newer'));
        await tester.pumpAndSettle();
        expect(find.byType(AccountGateSheet), findsNWidgets(2));
        final newer = fixture.container.read(pendingIdentityActionProvider);
        expect(newer?.packageIdentifier, 'yearly');
        if (newerDismissed) {
          await tester.tap(inGate('newer', find.bySemanticsLabel('Close')));
        } else {
          await tester.tap(inGate('newer', find.text('Sign In')));
        }
        await tester.pumpAndSettle();
        await tester.tap(inGate('older', find.text('Sign In')));
        await tester.pumpAndSettle();
        expect(
          fixture.container.read(pendingIdentityActionProvider),
          newerDismissed
              ? isA<PendingIdentityAction>().having(
                  (action) => action.packageIdentifier,
                  'packageIdentifier',
                  'monthly',
                )
              : same(newer),
        );
        expect(
          logs.lines.where((line) => line.contains('phase=superseded')).length,
          newerDismissed ? 0 : 1,
        );
        if (!newerDismissed) {
          // The stand-down names the older launch and how long it was open.
          String? operationIdOf(String line) =>
              RegExp(r'\boperationId=(\d+)').firstMatch(line)?.group(1);
          final shown = [
            for (final line in logs.lines)
              if (line.contains('phase=shown')) operationIdOf(line),
          ];
          final superseded = logs.lines.singleWhere(
            (line) => line.contains('phase=superseded'),
          );
          expect(shown, hasLength(2));
          expect(shown, everyElement(isNotNull));
          expect(
            operationIdOf(superseded),
            allOf(equals(shown.first), isNot(shown.last)),
          );
          expect(superseded, contains(RegExp(r'\belapsedMs=\d+')));
        }
        expect(
          logs.lines
              .where(
                (line) => line.contains(
                  'errorCode=pending_identity_action_superseded',
                ),
              )
              .length,
          1,
        );
        expect(fixture.authCalls, 1);
        fixture.user = gateUser;
        fixture.refresh();
        auth.single.complete(true);
        await tester.pumpAndSettle();
        expect(continued, [newerDismissed ? 'monthly' : 'yearly']);
        expect(fixture.container.read(pendingIdentityActionProvider), isNull);
      },
    );
  }

  for (final code in [
    AppErrorCode.accountCheckoutAccountMissing,
    AppErrorCode.accountCheckoutIdentityUnsettled,
    AppErrorCode.accountCheckoutIdentityChanged,
    AppErrorCode.accountCheckoutStatusUnverified,
  ]) {
    testWidgets('checkout failure $code has a visible and exported diagnosis', (
      tester,
    ) async {
      final fixture = AccountGateFixture()
        ..prepare = () async => throw AccountCheckoutUnavailable(code);
      await pumpGateFixture(tester, fixture);
      await tapPageBuy(tester);
      await tester.tap(find.text('Sign In'));
      await tester.pumpAndSettle();
      expect(find.byType(AccountGateCheckoutWarning), findsOneWidget);
      expect(logs.lines.join('\n'), contains('errorCode=$code'));
      expect(
        logs.lines.join('\n'),
        contains('subscription.checkout_identity.failed'),
      );
      expect(fixture.purchases, 0);
    });
  }

  for (final desktop in [false, true]) {
    for (final locale in ['en', 'ar']) {
      testWidgets('gate scrolls at 200% text desktop=$desktop locale=$locale', (
        tester,
      ) async {
        tester.view.physicalSize = Size(desktop ? 720 : 360, 600);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        PlatformUI.debugIsDesktopOverride = desktop;
        await tester.pumpWidget(
          createTestApp(
            locale: Locale(locale),
            overrides: const [],
            child: Builder(
              builder: (context) => MediaQuery(
                data: MediaQuery.of(context).copyWith(
                  textScaler: const TextScaler.linear(2),
                  disableAnimations: true,
                ),
                child: Scaffold(
                  body: Builder(
                    builder: (context) => FilledButton(
                      onPressed: () => showAppSheet<void>(
                        context: context,
                        isScrollControlled: true,
                        builder: (_) => const AccountGateSheet(),
                      ),
                      child: const Text('open'),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('open'));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        final primary = find
            .descendant(
              of: find.byType(AccountGateSheet),
              matching: find.byType(CtaButton),
            )
            .first;
        await tester.ensureVisible(primary);
        await tester.pumpAndSettle();
        expect(tester.getSize(primary).height, greaterThanOrEqualTo(44));
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
      });
    }
  }

  testWidgets(
    'upgrade sheet signed-out buy gates before purchase or key setup',
    (tester) async {
      final fixture = AccountGateFixture();
      await pumpGateFixture(tester, fixture, upgrade: true);
      await tester.tap(find.textContaining('Subscribe Yearly'));
      await tester.pumpAndSettle();
      expect(find.byType(AccountGateSheet), findsOneWidget);
      expect(fixture.purchases, 0);
      await tester.tap(find.text('Create Anonymous Account'));
      await tester.pumpAndSettle();
      expect(fixture.preparations, 1);
      expect(fixture.purchases, 1);
      expect(fixture.purchasedPackage, gateYearly.identifier);
    },
  );

  testWidgets('a missing chosen package after sign-in is visible and logged', (
    tester,
  ) async {
    final fixture = AccountGateFixture();
    await pumpGateFixture(tester, fixture, upgrade: true);
    await tester.tap(find.textContaining('Subscribe Yearly'));
    await tester.pumpAndSettle();
    fixture.packageAvailable = false;
    fixture.container.updateOverrides(fixture.overrides);
    await tester.tap(find.text('Sign In'));
    await tester.pumpAndSettle();
    expect(find.text('Price shown at checkout'), findsWidgets);
    expect(fixture.purchases, 0);
    expect(
      logs.lines.join('\n'),
      contains('errorCode=pending_identity_action_package_unavailable'),
    );
  });

  testWidgets('a consumed gate resume failure retains its exported diagnosis', (
    tester,
  ) async {
    final fixture = AccountGateFixture()
      ..user = gateUser
      ..checkoutIdentityError = StateError('private-canary')
      ..resumingAction = PendingIdentityAction(
        kind: PendingIdentityActionKind.purchase,
        requestedFromIdentity: const LocalDataIdentity.guest(),
        requestedAt: DateTime.now(),
        packageIdentifier: 'yearly',
        accountGate: true,
        accountGateFromUpgrade: true,
      );
    await pumpGateFixture(tester, fixture, upgrade: true);
    expect(fixture.container.read(resumingIdentityActionProvider), isNull);
    expect(fixture.purchases, 0);
    expect(
      logs.lines.join('\n'),
      contains('errorCode=pending_identity_action_resume_failed'),
    );
    expect(logs.lines.join('\n'), contains('errorRuntimeType='));
    expect(logs.lines.join('\n'), isNot(contains('private-canary')));
  });

  testWidgets(
    'gate initial keyboard focus and traversal are primary, secondary, close',
    (tester) async {
      final fixture = AccountGateFixture();
      await pumpGateFixture(tester, fixture, desktop: true, upgrade: true);
      await tester.tap(find.text('Upgrade to Pro'));
      await tester.pumpAndSettle();
      expect(
        Focus.of(
          tester.element(find.text('Create Anonymous Account')),
        ).hasFocus,
        true,
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      expect(Focus.of(tester.element(find.text('Sign In'))).hasFocus, true);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.byType(AccountGateSheet), findsNothing);
      expect(fixture.container.read(pendingIdentityActionProvider), isNull);
    },
  );
}

class _PartitionGateHost extends ConsumerWidget {
  const _PartitionGateHost();
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final identity = ref.watch(localDataIdentityProvider);
    return PendingIdentityActionResumer(
      child: identity.isGuest
          ? const SubscriptionScreen()
          : const Scaffold(body: Text('partition-ready')),
    );
  }
}
