// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/features/e2e/application/manual_pairing_controller.dart';
import 'package:unboundchat/services/byoc/boot_pairing_coordinator.dart';
import 'package:unboundchat/services/byoc/byoc_models.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

class _Owner extends Mock implements ByocBootPairingOwner {}

void main() {
  testWidgets('unreadable authority at expiry preserves unknown recovery', (
    tester,
  ) async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final expires = tester.binding.clock.now().add(const Duration(seconds: 1));
    final setup = {
      'url': 'wss://mailbox.example/e2e/v1',
      'binding': 'gw-expiry-read',
      'expires': expires.millisecondsSinceEpoch,
    };
    final owner = _Owner();
    var unreadable = false;
    when(
      () => owner.prepare(
        operationId: any(named: 'operationId'),
        url: any(named: 'url'),
        provider: any(named: 'provider'),
      ),
    ).thenAnswer((_) async => {'setup': setup, 'secret': '33' * 32});
    when(owner.pending).thenAnswer((_) async {
      if (unreadable) throw StateError('private-key-store-detail');
      return {'state': 'pending', 'setup': setup};
    });
    when(() => owner.serverChallenge(any())).thenAnswer((_) async => {});
    when(owner.pollProof).thenAnswer((_) async => {});
    final poll = Completer<Map<String, dynamic>>();
    final controller = ManualPairingController(
      ownerForOperation: (_) => owner,
      mailboxUrl: setup['url'] as String,
      releaseBaseUrl: 'https://release.example',
      connectorVersion: '0.3.0',
      now: tester.binding.clock.now,
      mailbox: (_, _, operation, _) async {
        if (operation == 'grant') {
          return {
            'type': 'boot_grant',
            'grant': '31' * 32,
            'candidate_token': '32' * 32,
          };
        }
        if (operation == 'reserve') return {'type': 'reserved'};
        if (operation == 'poll') {
          unreadable = true;
          return poll.future;
        }
        return {};
      },
      onPaired: (_) async => fail('No verified receipt'),
    );
    addTearDown(controller.dispose);
    final running = controller.start();
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    await running;
    try {
      expect(controller.state, isA<ManualPairingTimedOut>());
      verifyNever(owner.retire);
      expect(
        logs,
        contains(
          allOf(
            contains('event=api.hermes_pairing.failed'),
            contains('phase=recovery_state'),
            contains('errorRuntimeType=StateError'),
            contains('errorCode=operation_invalid_state'),
          ),
        ),
      );
      expect(logs.join(), isNot(contains('private-key-store-detail')));
    } finally {
      poll.complete({'candidates': []});
      await tester.pump();
    }
  });

  for (final completes in [true, false]) {
    testWidgets(
      completes
          ? 'manual install survives eight minutes and background network loss'
          : 'manual wait expires at its original ten-minute signed deadline',
      (tester) async {
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final issued = tester.binding.clock.now();
        final expires = issued.add(const Duration(minutes: 10));
        final setup = {
          'url': 'wss://mailbox.example/e2e/v1',
          'binding': 'gw-lifetime',
          'expires': expires.millisecondsSinceEpoch,
        };
        final owner = _Owner();
        when(
          () => owner.prepare(
            operationId: any(named: 'operationId'),
            url: any(named: 'url'),
            provider: any(named: 'provider'),
          ),
        ).thenAnswer((_) async => {'setup': setup, 'secret': '33' * 32});
        when(
          () => owner.pending(),
        ).thenAnswer((_) async => {'state': 'pending', 'setup': setup});
        when(() => owner.serverChallenge(any())).thenAnswer((_) async => {});
        when(() => owner.pollProof()).thenAnswer((_) async => {});
        when(() => owner.finish({})).thenAnswer((_) async {});
        when(() => owner.retire()).thenAnswer((_) async {});
        when(() => owner.cancelProof()).thenAnswer((_) async => {});
        var ready = false, polls = 0, paired = false, cancelled = false;
        final controller = ManualPairingController(
          ownerForOperation: (_) => owner,
          mailboxUrl: setup['url'] as String,
          releaseBaseUrl: 'https://release.example',
          connectorVersion: '0.3.0',
          now: tester.binding.clock.now,
          pollInterval: const Duration(minutes: 1),
          mailbox: (_, _, operation, _) async {
            if (operation == 'grant') {
              return {
                'type': 'boot_grant',
                'grant': '31' * 32,
                'candidate_token': '32' * 32,
              };
            }
            if (operation == 'reserve') return {'type': 'reserved'};
            if (operation == 'cancel') cancelled = true;
            if (operation == 'poll') {
              if (++polls == 1) {
                throw const ByocException(ByocFailure.unknown, timedOut: true);
              }
              return ready
                  ? {'receipt': <String, dynamic>{}}
                  : {'candidates': []};
            }
            return {};
          },
          onPaired: (_) async => paired = true,
        );
        addTearDown(controller.dispose);
        final running = controller.start();
        await tester.pump();
        expect(polls, 1);
        // Eight minutes is the regression floor for a realistic fresh install.
        // It fits the existing ten-minute manual capability, without renewal.
        for (var minute = 0; minute < 7; minute++) {
          await tester.pump(const Duration(minutes: 1));
        }
        expect(controller.state, isA<ManualPairingWaitingForServer>());
        expect(cancelled, isFalse);
        ready = completes;
        await tester.pump(const Duration(minutes: 1));
        if (completes) {
          expect(controller.state, isA<ManualPairingPaired>());
          expect(paired, isTrue);
          expect(cancelled, isFalse);
          expect(logs.join(), contains('phase=paired'));
        } else {
          await tester.pump(const Duration(minutes: 1, seconds: 59));
          expect(controller.state, isA<ManualPairingWaitingForServer>());
          await tester.pump(const Duration(seconds: 1));
          expect(controller.state, isA<ManualPairingExpired>());
          expect(paired, isFalse);
          expect(cancelled, isTrue);
          expect(logs.join(), contains('errorCode=boot_pair_expired'));
        }
        await running;
        expect(logs.join(), contains('operation=boot_poll_retry'));
        expect(logs.join(), contains('errorCode=provider_timeout'));
        expect(logs.join(), isNot(contains('ubp1.')));
      },
    );
  }
}
