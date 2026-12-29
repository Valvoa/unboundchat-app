// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/e2e/application/add_code_controller.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/e2e/add_code_deadline.dart';
import 'package:unboundchat/services/e2e/add_code_joiner.dart';
import '../../../support/add_code_app_harness.dart';

class _SleepingJoinerHarness extends AddCodeAppHarness {
  _SleepingJoinerHarness() : super(automatic: true);
  int wallDrift = 0;

  @override
  AddCodeJoiner joiner() {
    final configured = super.joiner();
    return AddCodeJoiner(
      local: configured.local,
      storeFor: configured.storeFor,
      keysFor: configured.keysFor,
      journalFor: configured.journalFor,
      relay: configured.relay,
      connect: configured.connect,
      install: configured.install,
      removeRevokedBinding: configured.removeRevokedBinding,
      now: () => now + wallDrift,
      monotonicNow: () => now,
    );
  }
}

Future<void> _until(bool Function() ready, {int seconds = 7}) async {
  final watch = Stopwatch()..start();
  while (!ready()) {
    if (watch.elapsed > Duration(seconds: seconds)) {
      fail('Automatic ticket reconciliation did not converge');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

void main() {
  test('pending ticket wakes comparison before the idle fallback', () async {
    final h = AddCodeAppHarness(automatic: true)..holdTicketResult = true;
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    await h.init();
    try {
      await h.a.start();
      await h.b.submit(h.a.view.code);
      expect((await h.joining())['offer'], isNull);
      expect(h.b.view.phase, AddCodePhase.waiting);
      await Future<void>.delayed(const Duration(milliseconds: 1200));
      expect(h.ticketReads, greaterThanOrEqualTo(2));
      h.loseTicket = true;
      await h.releaseTicketResults();
      await _until(() => h.b.view.phase == AddCodePhase.comparing, seconds: 5);
      expect(h.ticketReads, inInclusiveRange(2, 5));
      expect(h.ticketPackets.toSet().length, 1);
      expect(logs.join(), contains('waitingFor=ticket_result'));
      expect(logs.join(), contains('event=api.add_code.timed_out'));
      expect(h.installed, 0);
    } finally {
      await h.close();
      AddCodeDeadline.invalidateAll();
    }
  });

  for (final archived in [false, true]) {
    test(
      'pre-session rejection reconciles exact abort archived=$archived',
      () async {
        final h = AddCodeAppHarness(automatic: true)..holdTicketResult = true;
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        await h.init();
        try {
          await h.a.start();
          await h.b.submit(h.a.view.code);
          expect((await h.joining())['offer'], isNull);
          await h.b.reject(mismatch: false);
          expect((await h.joining())['rejection'], 'user_cancelled');
          if (archived) {
            await h.b.newCode();
            await h.b.close();
            h.b = h.joiner();
            await h.b.start();
          }
          h.loseJoinStatus = true;
          h.failAbortReconnect = archived;
          await h.releaseTicketResults();
          await _until(
            () =>
                h.a.view.isTerminal &&
                logs.any((line) => line.contains('state=rejected_ticket_ok')),
          );
          expect(h.a.view.outcome, AddCodeOutcome.refused);
          expect(h.installed, 0);
          expect(h.ticketPackets.toSet().length, 1);
          expect(logs.join(), contains('state=abort_queued'));
          expect(logs.join(), contains('event=api.add_code.timed_out'));
          expect(logs.join(), contains('state=rejected_ticket_ok'));
          expect(h.pairFrames.length, archived ? 1 : greaterThanOrEqualTo(2));
          if (archived) {
            expect(
              logs.any(
                (line) =>
                    line.contains('operation=rejection') &&
                    line.contains('state=unavailable') &&
                    line.contains('waitingFor=rejected_ticket') &&
                    line.contains('errorCode='),
              ),
              true,
            );
          }
          expect(h.pairFrames.toSet().length, 1);
          final before = await h.ownerStore.readSnapshot();
          expect(before['list']['body']['devices'].length, 1);
          if (!archived) {
            expect(h.b.view.outcome, AddCodeOutcome.refused);
          }
          h.failConnections = 0;
          await h.a.newCode();
          await h.b.newCode();
          await h.b.submit(h.a.view.code);
          await h.b.presented();
          await h.confirmB();
          // Comparison delivery is independent of B's completed tap. Wait for
          // the same enabled owner action that a user must see before tapping.
          await _until(() => h.a.view.phase == AddCodePhase.comparing);
          await h.a.match();
          await _until(() => h.b.view.phase == AddCodePhase.added);
          expect(h.installed, 1);
        } finally {
          await h.close();
          AddCodeDeadline.invalidateAll();
        }
      },
    );
  }

  test(
    'archived pending rejection expires as an unknown remote outcome',
    () async {
      final h = AddCodeAppHarness()..holdTicketResult = true;
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      await h.init();
      try {
        await h.a.start();
        await h.b.submit(h.a.view.code);
        await h.b.reject(mismatch: false);
        await h.b.newCode();
        await h.advance(600001);
        await h.b.check();
        expect(
          (await h.local.readSnapshot())['rejectedJoins'][0]['terminal'],
          isNot(true),
        );
        expect(
          logs.any(
            (line) =>
                line.contains('state=bootstrap_retired') &&
                line.contains('event=api.add_code.timed_out') &&
                line.contains('errorCode='),
          ),
          true,
        );
        expect(h.installed, 0);
      } finally {
        await h.close();
        AddCodeDeadline.invalidateAll();
      }
    },
  );

  for (final archived in [false, true]) {
    test('verified abort cleanup survives expiry archived=$archived', () async {
      final h = AddCodeAppHarness()..holdTicketResult = true;
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      await h.init();
      try {
        await h.a.start();
        await h.b.submit(h.a.view.code);
        await h.b.reject(mismatch: false);
        if (archived) await h.b.newCode();
        // Restore the crash boundary after verified abort evidence was saved,
        // before provisional-key retirement and local terminal finalization.
        await h.local.transaction((s) async {
          final saved = archived ? s['rejectedJoins'][0] : s['joining'];
          saved['abortTerminal'] = true;
        });
        await h.advance(1200001);
        await h.b.check();
        final state = await h.local.readSnapshot();
        final saved = archived ? state['rejectedJoins'][0] : state['joining'];
        expect(saved['terminal'], isTrue);
        expect(saved['ticket'], isNull);
        expect(logs.join(), contains('state=rejected_ticket_ok'));
        expect(h.installed, 0);
      } finally {
        await h.close();
        AddCodeDeadline.invalidateAll();
      }
    });
  }

  test('completed peers no longer report loss of active consent', () async {
    final h = AddCodeAppHarness();
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    await h.init();
    try {
      await h.comparing();
      await h.confirmB();
      await h.a.match();
      await h.b.check();
      expect(h.installed, 1);
      logs.clear();
      AddCodeDeadline.invalidateAll();
      expect(logs.join(), isNot(contains('state=consent_witness_lost')));
    } finally {
      await h.close();
    }
  });

  for (final matched in [false, true]) {
    test(
      'joiner sleep sends abort within three seconds matched=$matched',
      () async {
        final h = _SleepingJoinerHarness();
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        await h.init();
        try {
          await h.comparing();
          if (matched) await h.confirmB();
          logs.clear();
          h.wallDrift = 6001;
          final watch = Stopwatch()..start();
          while (!h.a.view.isTerminal || !h.b.view.isTerminal) {
            if (watch.elapsed > const Duration(seconds: 3)) {
              fail(
                'Joiner suspension did not settle both peers within three seconds',
              );
            }
            await Future<void>.delayed(const Duration(milliseconds: 1));
          }
          expect(h.a.view.outcome, AddCodeOutcome.refused);
          expect(h.b.view.outcome, AddCodeOutcome.refused);
          expect(h.installed, 0);
          expect(logs.join(), contains('state=abort_queued'));
          expect(
            logs,
            isNot(
              contains(
                allOf(
                  contains('state=consent_refresh'),
                  contains('side=owner'),
                ),
              ),
            ),
          );
        } finally {
          await h.close();
          AddCodeDeadline.invalidateAll();
        }
      },
    );
  }

  test('a replacement owner offer still wakes on consent loss', () async {
    final h = AddCodeAppHarness(automatic: true);
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    await h.init();
    try {
      await h.a.start();
      await h.a.reject(mismatch: false);
      await h.a.newCode();
      expect(h.a.view.phase, AddCodePhase.showingCode);
      logs.clear();
      AddCodeDeadline.invalidateAll();
      final watch = Stopwatch()..start();
      while (!h.a.view.isTerminal) {
        if (watch.elapsed > const Duration(seconds: 3)) {
          fail('Replacement offer did not settle within three seconds');
        }
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
      expect(h.a.view.outcome, AddCodeOutcome.refused);
      expect(
        logs,
        contains(
          allOf(contains('state=consent_refresh'), contains('side=owner')),
        ),
      );
    } finally {
      await h.close();
    }
  });

  test('lost consent wakes both single readers within three seconds', () async {
    final h = AddCodeAppHarness(automatic: true);
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    await h.init();
    try {
      await h.comparing();
      final watch = Stopwatch()..start();
      AddCodeDeadline.invalidateAll();
      while (!h.a.view.isTerminal || !h.b.view.isTerminal) {
        if (watch.elapsed > const Duration(seconds: 3)) {
          fail('Lost consent did not settle both peers within three seconds');
        }
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
      expect(h.a.view.outcome, AddCodeOutcome.refused);
      expect(h.b.view.outcome, AddCodeOutcome.refused);
      expect(h.installed, 0);
      for (final side in ['owner', 'joiner']) {
        expect(
          logs,
          contains(
            allOf(contains('state=consent_refresh'), contains('side=$side')),
          ),
        );
      }
    } finally {
      await h.close();
    }
  });

  testWidgets(
    'sealed transition deliveries finish the real flow within three seconds per peer step',
    (tester) async {
      final h = AddCodeAppHarness(automatic: true);
      final clock = tester.binding.clock;
      final scheduler = Zone.current;
      final logs = <(DateTime, String)>[];
      AppLogger.instance.installSessionSink(
        (line) => logs.add((clock.now(), line)),
      );
      addTearDown(AppLogger.instance.clearSessionSink);

      // Keep IPC and its microtasks real, but put service timers on the same
      // controllable clock as add_code_refresh_test. Host load must not advance
      // the burst schedule or let the fallback poll rescue a missing delivery.
      final timers = ZoneSpecification(
        createTimer: (self, parent, zone, delay, callback) =>
            delay == Duration.zero
            ? parent.createTimer(zone, delay, callback)
            : scheduler.createTimer(delay, callback),
        createPeriodicTimer: (self, parent, zone, delay, callback) =>
            scheduler.createPeriodicTimer(delay, callback),
      );
      Future<T?> io<T>(Future<T> Function() action) => tester.runAsync(
        () => runZoned(
          action,
          zoneSpecification: timers,
        ).timeout(const Duration(seconds: 30)),
      );
      Future<void> observe(bool Function() ready) => tester.runAsync(() {
        // This is only a deadlock/IPC safety bound; latency uses clock.now().
        Future<void> wait() async {
          final safety = Stopwatch()..start();
          while (!ready()) {
            if (safety.elapsed >= const Duration(seconds: 30)) {
              throw TimeoutException('Peer transition did not finish');
            }
            await Future<void>.delayed(const Duration(milliseconds: 1));
          }
        }

        return wait().timeout(const Duration(seconds: 30));
      });
      int reads(String side) => logs
          .where(
            (entry) =>
                entry.$2.contains('state=status_read_admitted') &&
                entry.$2.contains('side=$side'),
          )
          .length;
      void deliveryRead(int since, String side, DateTime started) {
        final events = logs.skip(since).toList();
        final delivery = events.indexWhere(
          (entry) =>
              entry.$2.contains('state=delivery_refresh') &&
              entry.$2.contains('side=$side'),
        );
        expect(delivery, greaterThanOrEqualTo(0));
        final read = events.indexWhere(
          (entry) =>
              entry.$2.contains('state=status_read_admitted') &&
              entry.$2.contains('side=$side'),
          delivery + 1,
        );
        expect(read, greaterThan(delivery));
        expect(
          events[read].$1.difference(started),
          lessThanOrEqualTo(const Duration(seconds: 3)),
        );
        expect(
          clock.now().difference(started),
          lessThanOrEqualTo(const Duration(seconds: 3)),
        );
      }

      await tester.runAsync(h.init);
      try {
        await io(h.a.start);
        final burstStarted = clock.now();
        final initialReads = reads('owner');
        // Exercise the real burst before the peer acts, then stop between the
        // last burst read (8 s) and the fallback (33 s).
        for (final second in [1, 2, 3, 5, 8]) {
          final since = logs.length;
          await tester.pump(
            Duration(seconds: second) - clock.now().difference(burstStarted),
          );
          await observe(
            () => logs
                .skip(since)
                .any(
                  (entry) =>
                      entry.$2.contains('state=showing_code') &&
                      entry.$2.contains('side=owner'),
                ),
          );
          expect(
            reads('owner') - initialReads,
            [1, 2, 3, 5, 8].indexOf(second) + 1,
          );
        }
        expect(reads('owner') - initialReads, 5);
        await tester.pump(const Duration(milliseconds: 500));

        var since = logs.length;
        final redeemed = clock.now();
        final beforeRedemption = reads('owner');
        await io(() => h.b.submit(h.a.view.code));
        await io(h.b.presented);
        await io(h.settle);
        await observe(() => h.a.view.phase == AddCodePhase.comparingWaiting);
        deliveryRead(since, 'owner', redeemed);
        expect(reads('owner'), greaterThan(beforeRedemption));

        since = logs.length;
        final matched = clock.now();
        final beforeMatch = reads('owner');
        await io(h.b.match);
        await io(h.settle);
        await observe(() => h.a.view.phase == AddCodePhase.comparing);
        deliveryRead(since, 'owner', matched);
        expect(reads('owner'), greaterThan(beforeMatch));

        since = logs.length;
        final approved = clock.now();
        final beforeApproval = reads('joiner');
        await io(h.a.match);
        await observe(
          () =>
              h.a.view.phase == AddCodePhase.added &&
              h.b.view.phase == AddCodePhase.added,
        );
        deliveryRead(since, 'joiner', approved);
        expect(reads('joiner'), greaterThan(beforeApproval));
        await io(() async {
          final owner = (await h.ownerStore.readSnapshot())['addCodeOwner'];
          final joiner = (await h.local.readSnapshot())['joining'];
          expect(owner['statusReads'], reads('owner'));
          expect(joiner['statusReads'], reads('joiner'));
          expect(
            (owner['statusReads'] as int) + (joiner['statusReads'] as int),
            lessThanOrEqualTo(30),
          );
        });
      } finally {
        await io(h.close);
      }
    },
  );
}
