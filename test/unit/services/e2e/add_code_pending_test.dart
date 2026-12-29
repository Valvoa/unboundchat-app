// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/e2e/application/add_code_controller.dart';
import 'package:unboundchat/services/e2e/add_code_owner.dart';
import 'package:unboundchat/services/e2e/add_code_joiner.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../../support/add_code_app_harness.dart';

/// Models the hosted read queue without sockets or cross-stack servers. A POST
/// can return pending even though its immutable signed response is ready for
/// the next retrieval. The ordinary bridge supplies the real protocol evidence.
class _QueuedReadHarness extends AddCodeAppHarness {
  _QueuedReadHarness() : super(automatic: true);
  bool queueReads = false;
  bool holdResponse = false;
  bool automaticOwner = false;
  Completer<void>? readBarrier;
  Completer<void>? readEntered;
  final _responses = <String, Map<String, dynamic>>{};

  @override
  AddCodeOwner owner() => AddCodeOwner(
    store: ownerStore,
    keys: ownerKeys,
    journal: store('a', binding, ProtocolRecord.addCodeRejection),
    port: this,
    origin: relayOrigin,
    now: () => now,
    monotonicNow: () => now,
    automatic: automaticOwner,
  );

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
      now: configured.now,
      monotonicNow: () => now,
      automatic: configured.automatic,
    );
  }

  @override
  Future<Map<String, dynamic>> call(
    String operation, [
    Map<String, dynamic> body = const {},
  ]) async {
    if (queueReads && operation == 'http' && body['path'].endsWith('/status')) {
      final id = body['body']['request']['body']['request_id'] as String;
      final saved = _responses[id];
      if (saved != null && !holdResponse) {
        _responses.remove(id);
        return saved;
      }
      if (saved == null) _responses[id] = await super.call(operation, body);
      return {
        'status': 200,
        'body': {'type': 'add_code_read_pending', 'request_id': id},
      };
    }
    final result = await super.call(operation, body);
    if (operation == 'http' && body['path'].endsWith('/status')) {
      if (readEntered?.isCompleted == false) readEntered!.complete();
      await readBarrier?.future;
    }
    return result;
  }
}

void main() {
  test(
    'overlapping checks share an already fresh status observation',
    () async {
      final h = _QueuedReadHarness();
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      await h.init();
      final barrier = Completer<void>();
      try {
        await h.comparing();
        await h.settle();
        await h.b.presented();
        await Future<void>.delayed(const Duration(milliseconds: 30));
        h.readBarrier = barrier;
        final entered = h.readEntered = Completer<void>();
        final reading = h.b.check();
        await entered.future.timeout(const Duration(seconds: 30));
        final before = (await h.joining())['statusReads'];
        await h.b.check();
        barrier.complete();
        await reading;
        await h.settle();
        await Future<void>.delayed(const Duration(milliseconds: 30));
        expect((await h.joining())['statusReads'], before);
        expect(logs.join(), contains('state=status_coalesced'));
      } finally {
        if (!barrier.isCompleted) barrier.complete();
        await h.close();
      }
    },
  );

  for (final mode in [
    'joiner',
    'owner',
    'queued',
    'peer_cancel',
    'commit_wait',
  ]) {
    final queued = mode == 'queued', ownerBudget = mode == 'owner';
    final commitWait = mode == 'commit_wait';
    testWidgets(
      queued
          ? 'a queued commit read retries within seconds without another hint'
          : commitWait
          ? 'waiting for owner commit preserves reads for its receipt hint'
          : ownerBudget
          ? 'owner comparison checks preserve the later approval allowance'
          : mode == 'peer_cancel'
          ? 'a peer cancellation can use reserved comparison reads'
          : 'comparison checks preserve the later receipt read allowance',
      (tester) async {
        final h = _QueuedReadHarness();
        h.automaticOwner = ownerBudget;
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final scheduler = Zone.current;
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
        Future<void> settle() => tester.runAsync(() async {
          await h.settle();
          // Let the in-process reader finish its IPC microtasks. Only pump()
          // advances service timers; this wait cannot rescue a slow fallback.
          await Future<void>.delayed(const Duration(milliseconds: 30));
        });
        Future<void> observe(bool Function() ready) =>
            tester.runAsync(() async {
              final safety = Stopwatch()..start();
              while (!ready()) {
                if (safety.elapsed >= const Duration(seconds: 30)) {
                  throw TimeoutException('receipt_read_did_not_finish');
                }
                await Future<void>.delayed(const Duration(milliseconds: 1));
              }
            });

        await tester.runAsync(h.init);
        try {
          await io(h.comparing);
          await settle();
          if (ownerBudget || commitWait) await io(h.confirmB);
          if (commitWait) {
            await settle();
            await io(
              () => h.local.transaction((s) async {
                s['joining']['statusReads'] = 24;
                s['joining'].remove('statusReadBudget');
              }),
            );
          }
          if (!queued) {
            if (commitWait) {
              // A foreground check coalesces while a hinted read is running.
              // Wait for a completed reservation observation, rather than
              // assuming three 30ms settles drained its authenticated reply.
              final safety = Stopwatch()..start();
              while (!logs.any(
                (line) =>
                    line.contains('state=status_read_reserved') &&
                    line.contains('side=joiner'),
              )) {
                if (safety.elapsed >= const Duration(seconds: 30)) {
                  throw TimeoutException('reservation_read_did_not_finish');
                }
                await io(h.b.check);
                await settle();
              }
            } else {
              for (var i = 0; i < 40; i++) {
                await io(ownerBudget ? h.a.check : h.b.check);
                await settle();
                if (!ownerBudget) {
                  // Advance both injected consent clocks and the backend clock;
                  // pumping timers alone would flood the HTTP rate limiter.
                  await io(() => h.advance(5000));
                  await tester.pump(const Duration(seconds: 5));
                }
              }
            }
            final reads = ownerBudget
                ? (await io(h.ownerStore.readSnapshot))!['addCodeOwner']
                : (await io(h.joining))!;
            expect(
              reads['statusReads'],
              lessThanOrEqualTo(
                commitWait
                    ? 24
                    : ownerBudget
                    ? 22
                    : 18,
              ),
            );
            expect(logs.join(), contains('state=status_read_reserved'));
          }
          if (mode == 'peer_cancel') {
            await io(() => h.a.reject(mismatch: false));
            await observe(() => h.b.view.outcome == AddCodeOutcome.refused);
            expect(h.installed, 0);
            expect(logs.join(), contains('outcome=refused'));
            return;
          }
          if (!ownerBudget && !commitWait) await io(h.confirmB);
          // Drop the commit hint by retiring the observer before the peer
          // commits. Recovery must retrieve its queued response on its own.
          if (queued) await io(h.b.close);
          await io(h.a.match);
          expect(h.a.view.phase, AddCodePhase.added);
          if (queued) {
            h.queueReads = true;
            h.holdResponse = true;
            h.b = h.joiner();
            await io(h.b.start);
            // Replay the bridge's existing hints once before measuring
            // redundant page refreshes without any new peer transition.
            await settle();
            expect(h.installed, 0);
            final before = (await io(h.joining))!['statusReads'];
            for (var i = 0; i < 5; i++) {
              await io(h.b.check);
              await settle();
            }
            expect((await io(h.joining))!['statusReads'], before);
            expect(h.installed, 0);
            h.holdResponse = false;
            await tester.pump(const Duration(seconds: 1));
            await settle();
            await tester.pump(const Duration(seconds: 1));
            await settle();
          } else {
            await io(h.b.check);
            await settle();
          }
          await observe(() => h.b.view.phase == AddCodePhase.added);
          expect(h.b.view.phase, AddCodePhase.added);
          expect(h.installed, 1);
          if (queued) {
            expect(logs.join(), contains('state=status_pending'));
            expect(logs.join(), contains('state=queued_read_scheduled'));
          }
          final owner = (await io(h.ownerStore.readSnapshot))!['addCodeOwner'];
          final joining = (await io(h.joining))!;
          expect(owner['statusReads'] + joining['statusReads'], lessThan(64));
        } finally {
          await io(h.close);
        }
      },
    );
  }
}
