// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/e2e/add_code_deadline.dart';
import 'package:unboundchat/services/e2e/protocol/trusted_add_code.dart';

import 'add_matrix_boundaries.dart';

void main() {
  test(
    'showing requires a durable pending ticket without a verified offer',
    () {
      final joining = <String, dynamic>{
        'ticket': <String, dynamic>{},
        'packet': {
          'header': {},
          'enc': 'sealed-key',
          'ciphertext': 'sealed-body',
        },
      };
      requireMatrixPendingTicket({'joining': joining});
      for (final snapshot in <Map<String, dynamic>>[
        {},
        {'joining': <String, dynamic>{}},
        {
          'joining': {'ticket': {}},
        },
        {
          'joining': {'packet': {}},
        },
        {
          'joining': {...joining, 'packet': {}},
        },
        {
          'joining': {...joining, 'offer': {}},
        },
        {
          'joining': {...joining, 'terminal': true},
        },
        {
          'joining': {...joining, 'rejection': 'user_cancelled'},
        },
      ]) {
        expect(
          () => requireMatrixPendingTicket(snapshot),
          throwsA(
            isA<MatrixFailure>()
                .having((e) => e.invariant, 'invariant', 'setup')
                .having(
                  (e) => e.code,
                  'code',
                  'pending_ticket_boundary_unavailable',
                ),
          ),
        );
      }
    },
  );

  for (final ownerRestart in [false, true]) {
    test(
      'restart invalidates only selected peer (owner=$ownerRestart)',
      () async {
        final now = DateTime.now().millisecondsSinceEpoch;
        final expires = now + 600000;
        final ticket = <String, dynamic>{
          'expires': expires,
          'test': 'matrix-witness-$ownerRestart',
        };
        final ownerKey = 'matrix-owner-$ownerRestart';
        final owner = AddCodeDeadline.create(ownerKey, now, expires, () => now);
        final joiner = AddCodeDeadline.create(
          await TrustedAddCode.hash(ticket),
          now,
          expires,
          () => now,
        );
        await invalidateMatrixWitness({
          'addCodeCreation': {'id': ownerKey, 'expires': expires},
          'joining': {'ticket': ticket},
        }, owner: ownerRestart);
        final restarted = ownerRestart ? owner : joiner;
        final live = ownerRestart ? joiner : owner;
        expect(restarted.witnessLost, isTrue);
        expect(restarted.remaining, Duration.zero);
        expect(restarted.expired, isFalse);
        expect(live.witnessLost, isFalse);
        expect(live.remaining, greaterThan(Duration.zero));
        // Reopen/recovery cannot recreate positive consent for the same key.
        expect(
          AddCodeDeadline.recover(
            ownerRestart ? ownerKey : await TrustedAddCode.hash(ticket),
            expires,
            () => now,
          ).remaining,
          Duration.zero,
        );
        owner.complete();
        joiner.complete();
      },
    );
  }

  test('post-outcome activation cannot move the signed outcome timestamp', () {
    var now = 1000;
    final clock = MatrixOutcomeClock(() => now)..action();
    now += 60000;
    clock.observeTerminal();
    // Model slow runtime activation/membership I/O after signed convergence.
    now += 60001;
    clock.observeTerminal();
    expect(clock.within(60000), isTrue);
    expect(clock.terminalObservedMs, 61000);
    clock.action();
    expect(clock.terminalObservedMs, isNull);
    now += 60001;
    clock.observeTerminal();
    expect(clock.within(60000), isFalse);
  });

  test('the ten-second refusal bound remains strict', () {
    var now = 0;
    final clock = MatrixOutcomeClock(() => now)..action();
    now = 10001;
    clock.observeTerminal();
    expect(clock.within(10000), isFalse);
    now = 100000;
    expect(clock.within(10000), isFalse);
  });
}
