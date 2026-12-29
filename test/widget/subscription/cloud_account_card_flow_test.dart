// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart';
import 'package:unboundchat/core/config/app_config.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/shared/providers/cloud_account_link_provider.dart';
import 'package:unboundchat/shared/providers/pending_identity_action.dart';
import 'package:unboundchat/shared/widgets/cloud_account_card.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/cta_button.dart';

import '../../helpers/test_app.dart';
import '../../helpers/silent_error_log_capture.dart';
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
  });
  for (final anonymous in [true, false]) {
    for (final result in PurchaseLinkResult.values) {
      testWidgets(
        '${anonymous ? 'anonymous' : 'sign in'} card result ${result.name}',
        (tester) async {
          final pending = Completer<PurchaseLinkResult>();
          final fixture = AccountGateFixture()
            ..pro = true
            ..link = () => pending.future;
          await pumpGateFixture(tester, fixture);
          final card = find.byType(CloudAccountCard);
          expect(card, findsOneWidget);
          expect(find.text('Subscription Linked'), findsNothing);
          await tester.tap(
            find.descendant(
              of: card,
              matching: find.text(
                anonymous ? 'Create Anonymous Account' : 'Sign In',
              ),
            ),
          );
          await tester.pump();
          await tester.pump();
          expect(fixture.links, 1);
          expect(find.text('Adding Pro to your account…'), findsOneWidget);
          expect(fixture.container.read(pendingIdentityActionProvider), isNull);
          pending.complete(result);
          await tester.pumpAndSettle();
          final phase = fixture.container.read(cloudAccountLinkProvider).phase;
          expect(phase, switch (result) {
            PurchaseLinkResult.done => CloudAccountPhase.done,
            PurchaseLinkResult.failed => CloudAccountPhase.failed,
            PurchaseLinkResult.unknown => CloudAccountPhase.unknown,
            PurchaseLinkResult.otherAccount => CloudAccountPhase.otherAccount,
          });
          expect(
            logs.lines.join('\n'),
            contains(
              'state=${phase == CloudAccountPhase.otherAccount ? 'other_account' : phase.name}',
            ),
          );
          if (result == PurchaseLinkResult.done) {
            expect(card, findsNothing);
            await tester.scrollUntilVisible(
              find.text('Manage Subscription'),
              250,
            );
            expect(
              tester
                  .widget<CtaButton>(
                    find.ancestor(
                      of: find.text('Manage Subscription'),
                      matching: find.byType(CtaButton),
                    ),
                  )
                  .variant,
              CtaVariant.primary,
            );
          } else {
            expect(card, findsOneWidget);
            if (result == PurchaseLinkResult.otherAccount) {
              expect(find.text('Use Another Account'), findsOneWidget);
              expect(find.text('Retry'), findsNothing);
            } else {
              expect(find.text('Retry'), findsOneWidget);
              fixture.link = () async => PurchaseLinkResult.done;
              await tester.tap(find.text('Retry'));
              await tester.pumpAndSettle();
              expect(card, findsNothing);
              expect(fixture.links, 2);
            }
          }
        },
      );
    }
  }
  testWidgets('ownership conflict opens auth and confirms the other account', (
    tester,
  ) async {
    final fixture = AccountGateFixture()
      ..pro = true
      ..link = () async => PurchaseLinkResult.otherAccount;
    await pumpGateFixture(tester, fixture);
    await tester.tap(find.text('Sign In'));
    await tester.pumpAndSettle();
    fixture.accountUser = const User(
      id: 'owning-account',
      appMetadata: {},
      userMetadata: {},
      aud: 'authenticated',
      createdAt: '2026-10-12T00:00:00Z',
    );
    fixture.link = () async => PurchaseLinkResult.done;
    await tester.tap(find.text('Use Another Account'));
    await tester.pumpAndSettle();
    expect(fixture.authCalls, 2);
    expect(fixture.links, 2);
    expect(
      fixture.container.read(cloudAccountLinkProvider).phase,
      CloudAccountPhase.done,
    );
    expect(find.byType(CloudAccountCard), findsNothing);
  });

  testWidgets('partition-rebuilt link continuation is consumed once', (
    tester,
  ) async {
    final fixture = AccountGateFixture()
      ..pro = true
      ..user = gateUser
      ..resumingAction = PendingIdentityAction(
        kind: PendingIdentityActionKind.linkSubscription,
        requestedFromIdentity: const LocalDataIdentity.guest(),
        requestedAt: DateTime.now(),
        accountGate: true,
      );
    await pumpGateFixture(tester, fixture);
    expect(fixture.links, 1);
    expect(fixture.container.read(resumingIdentityActionProvider), isNull);
    fixture.refresh();
    await tester.pumpAndSettle();
    expect(fixture.links, 1);
  });

  testWidgets('retained purchase presentation stops at the original term end', (
    tester,
  ) async {
    final fixture = AccountGateFixture()
      ..pro = true
      ..link = () async => PurchaseLinkResult.unknown;
    await pumpGateFixture(tester, fixture);
    await tester.tap(find.text('Sign In'));
    await tester.pumpAndSettle();
    expect(find.byType(CloudAccountCard), findsOneWidget);
    fixture.now = DateTime.utc(2031);
    fixture.container.invalidate(entitlementClockProvider);
    await tester.pumpAndSettle();
    expect(find.byType(CloudAccountCard), findsNothing);
    expect(
      fixture.container.read(cloudAccountLinkProvider).phase,
      CloudAccountPhase.unknown,
    );
  });

  testWidgets('cancelled account route keeps the offer and never links', (
    tester,
  ) async {
    final fixture = AccountGateFixture()
      ..pro = true
      ..authResult = false;
    await pumpGateFixture(tester, fixture);
    await tester.tap(find.text('Sign In'));
    await tester.pumpAndSettle();
    expect(fixture.links, 0);
    expect(find.text('Create Anonymous Account'), findsOneWidget);
    expect(fixture.container.read(pendingIdentityActionProvider), isNull);
  });
  testWidgets('card unknown does not mark subscription linked', (tester) async {
    final fixture = AccountGateFixture()
      ..pro = true
      ..link = () async => PurchaseLinkResult.unknown;
    await pumpGateFixture(tester, fixture);
    await tester.tap(find.text('Sign In'));
    await tester.pumpAndSettle();
    expect(find.text('Adding Pro to your account…'), findsOneWidget);
    expect(find.text('Retry'), findsOneWidget);
    expect(find.text('Subscription linked successfully'), findsNothing);
    expect(
      fixture.container.read(cloudAccountLinkProvider).deviceStatus?.isPro,
      true,
    );
  });
}
