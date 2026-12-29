// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/byoc/data/agent_setup_policy.dart';
import 'package:unboundchat/features/byoc/data/byoc_setup_controller.dart';
import 'package:unboundchat/features/byoc/domain/byoc_setup.dart';
import 'package:unboundchat/features/byoc/presentation/byoc_setup_screen.dart';
import 'package:unboundchat/features/byoc/presentation/byoc_setup_forms.dart';
import 'package:unboundchat/services/byoc/byoc_models.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/cta_button.dart';

import '../../helpers/test_app.dart';
import '../../unit/features/byoc/fixtures.dart';

void main() {
  final logs = <String>[];
  setUp(() {
    logs.clear();
    AppLogger.instance.installSessionSink(logs.add);
  });
  tearDown(AppLogger.instance.clearSessionSink);
  testWidgets('a rejected cloud-account link still shows its error when done', (
    tester,
  ) async {
    const channel = MethodChannel('plugins.flutter.io/url_launcher');
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      channel,
      (_) async => false,
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        channel,
        null,
      ),
    );
    final f = SetupFixture();
    final c = f.controller();
    addTearDown(c.dispose);
    await c.initialize();
    c.choose(CloudChoice.hetzner);
    await c.validateToken('fixture-token', remember: false);
    await chooseFixtureModel(c);
    await c.confirmCreate(confirmed: true);
    expect(c.stage, SetupStage.done);
    await tester.pumpWidget(
      createTestApp(
        overrides: [agentSetupOfferedProvider.overrideWithValue(true)],
        child: ByocSetupScreen(controller: c, onConversations: () {}),
      ),
    );
    await tester.pumpAndSettle();
    final console = find.byKey(const ValueKey('byoc-console'));
    await tester.ensureVisible(console);
    await tester.tap(console);
    await tester.pumpAndSettle();
    expect(
      find.text(
        'We could not check the result. Check your cloud account before trying again.',
      ),
      findsOneWidget,
    );
    expect(
      logs.join(),
      allOf(
        contains('operation=byoc_external_link'),
        contains('state=failed'),
        contains('causeType='),
        contains('errorCode=byoc_unknown'),
      ),
    );
  });

  testWidgets(
    'relay limit appears above Create, reveals itself, and retry clears it',
    (tester) async {
      final f = SetupFixture();
      final retry = Completer<String>();
      var calls = 0;
      final c = ByocSetupController(
        store: f.store,
        clients: {CloudChoice.hetzner: f.cloud},
        tokens: f.tokens,
        reachability: f.reachability,
        modelStore: f.modelStore,
        bootstrap: (_, _) async {
          if (calls++ == 0) {
            throw const ByocException(
              ByocFailure.unknown,
              fromBootRelay: true,
              httpStatus: 429,
              relayError: BootRelayError.quotaExceeded,
            );
          }
          return retry.future;
        },
      );
      addTearDown(c.dispose);
      await c.initialize();
      c.choose(CloudChoice.hetzner);
      await c.validateToken('private-token-canary', remember: false);
      await chooseFixtureModel(c);
      tester.view.physicalSize = const Size(360, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        createTestApp(
          overrides: [agentSetupOfferedProvider.overrideWithValue(true)],
          child: MediaQuery(
            data: const MediaQueryData(
              size: Size(360, 800),
              disableAnimations: true,
            ),
            child: ByocSetupScreen(controller: c, onConversations: () {}),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final button = find.byKey(const ValueKey('byoc-confirm-create'));
      await tester.ensureVisible(button);
      await tester.tap(button);
      await tester.pumpAndSettle();
      expect(c.failure, SetupProblem.relayLimit);
      const title = 'UnboundChat setup is at its limit right now';
      final callout = find.text(title);
      expect(callout, findsOneWidget);
      expect(
        tester.getTopLeft(callout).dy,
        lessThan(tester.getTopLeft(button).dy),
      );
      expect(tester.widget<CtaButton>(button).onPressed, isNotNull);
      expect(
        logs.join(),
        allOf(
          contains('problem=relay_limit'),
          contains('origin=boot_relay'),
          contains('resourceCreated=false'),
          contains('httpStatusClass=4xx'),
          contains('relayError=quota_exceeded'),
          contains('event=ui.byoc_error.observed'),
          contains('state=revealed'),
        ),
      );
      expect(f.cloud.serverCreates, 0);
      await tester.ensureVisible(button);
      await tester.tap(button);
      await tester.pump();
      expect(find.text(title), findsNothing);
      expect(c.busy, isTrue);
      retry.completeError(
        const ByocException(
          ByocFailure.unknown,
          fromBootRelay: true,
          httpStatus: 503,
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('UnboundChat setup is not responding'), findsOneWidget);
      expect(logs.join(), contains('problem=relay_unavailable'));
      expect(logs.join(), isNot(contains('private-token-canary')));
    },
  );

  for (final stage in [
    'swap',
    'install',
    'gateway_enrollment',
    'untrusted-canary',
  ]) {
    testWidgets(
      'bootstrap $stage freezes the correct progress row and offers deletion',
      (tester) async {
        final f = SetupFixture();
        final c = f.controller();
        addTearDown(c.dispose);
        await c.initialize();
        c.choose(CloudChoice.hetzner);
        await c.validateToken('fixture-token', remember: false);
        await chooseFixtureModel(c);
        f.reachability.wait = () async =>
            throw ByocBootstrapException(stage, 'out_of_memory');
        await c.confirmCreate(confirmed: true);
        await tester.pumpWidget(
          createTestApp(
            overrides: [agentSetupOfferedProvider.overrideWithValue(true)],
            child: ByocSetupScreen(controller: c, onConversations: () {}),
          ),
        );
        await tester.pumpAndSettle();
        final progress = tester.widget<ByocProgressSteps>(
          find.byType(ByocProgressSteps),
        );
        expect(progress.active, isFalse);
        expect(progress.failed, SetupProblem.bootstrap);
        expect(
          progress.progress,
          stage == 'swap' ? SetupProgress.booting : SetupProgress.waiting,
        );
        expect(find.byKey(const ValueKey('byoc-retry')), findsNothing);
        expect(find.text('Delete and choose a bigger server'), findsOneWidget);
        expect(find.text('Send report'), findsOneWidget);
        expect(logs.join(), contains('event=ui.byoc_bootstrap.failed'));
        expect(logs.join(), isNot(contains('untrusted-canary')));
      },
    );
  }
}
