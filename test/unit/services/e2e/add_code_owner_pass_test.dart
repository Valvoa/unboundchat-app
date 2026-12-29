// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:unboundchat/features/e2e/application/add_code_controller.dart';
import 'package:unboundchat/features/e2e/application/devices_controller.dart';
import 'package:unboundchat/services/e2e/add_code_deadline.dart';
import 'package:unboundchat/services/e2e/add_code_refresh.dart';
import 'package:unboundchat/services/e2e/add_code_owner.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../../support/add_code_app_harness.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _Harness h;
  late List<String> logs;
  setUp(() async {
    logs = [];
    AppLogger.instance.installSessionSink(logs.add);
    h = _Harness();
    await h.init();
  });
  tearDown(() async {
    await h.close();
    AddCodeDeadline.invalidateAll();
    AppLogger.instance.clearSessionSink();
  });

  test(
    'one acknowledged approval goes directly to prepare on an old connector',
    () async {
      await h.comparing();
      await h.confirmB();
      h.calls.clear();
      await h.a.match();
      expect(h.calls.take(2), ['trusted_add_approve', 'membership_prepare']);
      expect(h.calls.where((op) => op == 'trusted_add_approve'), hasLength(1));
      expect(h.a.view.phase, AddCodePhase.added);
      expect(h.approvals.toSet(), hasLength(1));
    },
  );

  test(
    'a stale Match leaves a live unknown offer available to check',
    () async {
      await h.comparing();
      await h.confirmB();
      expect(h.a.view.phase, AddCodePhase.comparing);
      final code = h.a.view.code;

      h.loseStatus = true;
      await h.a.check();
      final unknown = h.a.view;
      expect(unknown.phase, AddCodePhase.unknown);
      expect(unknown.isTerminal, isFalse);
      expect(unknown.remaining.inMilliseconds, greaterThan(0));
      final journal = h.a.journal;
      final fence = (await journal.readRecord()).snapshot;
      final start = logs.length;
      h.calls.clear();

      await h.a.match();

      final events = logs.skip(start).toList();
      final op = (await h.ownerStore.readSnapshot())['addCode'];
      expect(op['approval'], isNull);
      expect(op['localConsent'], isNull);
      expect((await journal.readRecord()).snapshot, fence);
      expect(h.calls, isEmpty);
      expect(h.approvals, isEmpty);
      expect(op['fence'], isNull);
      expect(
        h.a.view,
        same(unknown),
        reason: 'stale Match republished unknown',
      );
      _expectBlockedMatch(events);

      h.loseStatus = false;
      await h.a.check();
      expect(h.a.view.phase, AddCodePhase.comparing);
      expect(h.a.view.code, code);
      await h.a.match();
      await h.b.check();
      expect(h.approvals, hasLength(1));
      expect(h.a.view.phase, AddCodePhase.added);
      expect(h.b.view.phase, AddCodePhase.added);
      expect(h.installed, 1);
    },
  );

  test('Match only acts on the live comparing view', () async {
    var storageAccesses = 0;
    var deadlineReads = 0;
    var notifications = 0;
    final state = SecureProtocolStore(
      identity: h.identity('a'),
      binding: h.binding,
      requireCurrent: () => storageAccesses++,
    );
    final journal = state.related(ProtocolRecord.addCodeRejection);
    await h.a.close();
    final owner = h.a = AddCodeOwner(
      store: state,
      keys: BindingKeys(state.related(ProtocolRecord.authority)),
      journal: journal,
      port: h,
      origin: h.relayOrigin,
      now: () => h.now,
      monotonicNow: () {
        deadlineReads++;
        return 0;
      },
      automatic: false,
    );
    await owner.start();
    expect(owner.view.phase, AddCodePhase.showingCode);
    expect(owner.view.remaining.inMilliseconds, greaterThan(0));
    owner.onChanged = () => notifications++;
    final initialState = await state.readSnapshot();
    final initialFence = (await journal.readRecord()).snapshot;

    // Supply each owner projection directly so the same live deadline and
    // durable offer are exercised in every open-owner case.
    for (final phase in [
      AddCodePhase.creating,
      AddCodePhase.showingCode,
      AddCodePhase.comparingWaiting,
      AddCodePhase.waiting,
      AddCodePhase.unknown,
      AddCodePhase.unavailable,
      AddCodePhase.added,
      AddCodePhase.addedBeforeCancel,
      AddCodePhase.cancelled,
      AddCodePhase.comparing, // Closed while comparing.
    ]) {
      final closedWhileComparing = phase == AddCodePhase.comparing;
      if (closedWhileComparing) {
        await h.comparing();
        await h.confirmB();
        expect(owner.view.phase, AddCodePhase.comparing);
        expect(owner.view.remaining.inMilliseconds, greaterThan(0));
        await owner.close();
      }
      final view = closedWhileComparing
          ? owner.view
          : (owner.view = AddCodeView(phase));
      final before = closedWhileComparing
          ? await state.readSnapshot()
          : initialState;
      final fence = closedWhileComparing
          ? (await journal.readRecord()).snapshot
          : initialFence;
      if (closedWhileComparing) {
        expect(before['addCode']['approval'], isNull);
        expect(before['addCode']['localConsent'], isNull);
        expect(before['addCode']['fence'], isNull);
        notifications = 0;
      }
      final sends = h.bridgeCalls;
      final accesses = storageAccesses;
      final reads = deadlineReads;
      final start = logs.length;

      await owner.match();

      final events = logs.skip(start).toList();
      expect(owner.view, same(view), reason: phase.name);
      expect(notifications, 0, reason: phase.name);
      expect(h.bridgeCalls, sends, reason: phase.name);
      expect(h.approvals, isEmpty, reason: phase.name);
      expect(storageAccesses, accesses, reason: phase.name);
      expect(deadlineReads, reads, reason: phase.name);
      expect(await state.readSnapshot(), before, reason: phase.name);
      expect((await journal.readRecord()).snapshot, fence, reason: phase.name);
      _expectBlockedMatch(events);
    }
  });

  test('the owner reconciles deadline expiry without a Match tap', () async {
    final terminal = Completer<AddCodeView>();
    final wallStarted = h.now;
    await h.a.close();
    final owner = h.a = AddCodeOwner(
      store: h.ownerStore,
      keys: h.ownerKeys,
      journal: h.store('a', h.binding, ProtocolRecord.addCodeRejection),
      port: h,
      origin: h.relayOrigin,
      now: () => h.now,
      monotonicNow: () => h.now - wallStarted,
    );
    owner.onChanged = () {
      if (owner.view.isTerminal && !terminal.isCompleted) {
        terminal.complete(owner.view);
      }
    };
    await owner.start();
    expect(owner.view.phase, AddCodePhase.showingCode);

    await h.advance(600001);
    final view = await terminal.future;

    expect(view.phase, AddCodePhase.cancelled);
    expect(view.endReason, AddCodeEndReason.ownerExpired);
    expect(h.calls.where((call) => call == 'trusted_add_cancel'), hasLength(1));
    expect(h.approvals, isEmpty);
    expect(logs.join(), contains('state=consent_deadline_elapsed'));
  });

  for (final lost in [false, true]) {
    test(
      'negotiated approval queue preserves unknown until evidence: $lost',
      () async {
        await h.close();
        final queued = _QueuedHarness()..push = true;
        h = queued;
        await h.init();
        await h.comparing();
        await h.confirmB();
        final compared = await h.readStatus();
        AddCodeDelivery.authenticated(h.binding, compared['pair_id'], compared);
        await _until(() => h.a.view.phase == AddCodePhase.comparing);
        queued.loseQueue = lost;
        h.calls.clear();
        await h.a.match();
        expect(h.calls, ['trusted_add_approve']);
        expect(
          h.a.view.phase,
          lost ? AddCodePhase.unknown : AddCodePhase.waiting,
        );
        expect(
          (await h.ownerStore.readSnapshot())['addCode']['approvalAccepted'],
          isNot(true),
        );
        expect(h.a.view.isTerminal, isFalse);
        final before = logs
            .where((line) => line.contains('operation=reconcile state=waiting'))
            .length;
        AddCodeDelivery.authenticated(h.binding, compared['pair_id'], compared);
        await _until(
          () =>
              logs
                  .where(
                    (line) =>
                        line.contains('operation=reconcile state=waiting'),
                  )
                  .length >
              before,
        );
        expect(
          h.calls.where((op) => op == 'trusted_add_approve'),
          hasLength(1),
        );
        if (lost) {
          expect(logs.join(), contains('operation=approval state=unavailable'));
          expect(logs.join(), contains('event=api.add_code.timed_out'));
        }
        final status = await h.readStatus();
        AddCodeDelivery.authenticated(h.binding, status['pair_id'], status);
        await _until(() => h.a.view.phase == AddCodePhase.waiting);
        await _untilAsync(
          () async =>
              (await h.ownerStore
                  .readSnapshot())['addCode']['approvalAccepted'] ==
              true,
        );
        expect(
          h.calls.where((op) => op == 'trusted_add_approve'),
          hasLength(1),
        );
        expect(h.calls, isNot(contains('membership_prepare')));
      },
    );
  }

  test('a lost approval retries the exact action after catch-up', () async {
    await h.comparing();
    await h.confirmB();
    h.loseApproval = true;
    await h.a.match();
    expect(h.a.view.phase, AddCodePhase.unknown);
    expect(logs.join(), contains('event=api.add_code.timed_out'));
    await h.a.check();
    expect(h.a.view.phase, AddCodePhase.added);
    // Catch-up already proves acceptance, so there is no retransmission.
    expect(h.approvals, hasLength(1));
  });

  test('reconnected owner catches up a missed confirmation once', () async {
    await h.close();
    h = _QueuedHarness()..push = true;
    await h.init();
    await h.comparing();
    await h.confirmB();
    final status = await h.readStatus();
    expect(h.a.view.phase, isNot(AddCodePhase.comparing));
    h.calls.clear();
    AddCodeDelivery.reconnected(h.binding, status['pair_id']);
    await _until(() => h.a.view.phase == AddCodePhase.comparing);
    expect(h.calls, ['trusted_add_status']);
    expect(logs.join(), contains('state=reconnect_catch_up'));
    expect(logs.join(), contains('state=status_read_admitted'));
  });

  test(
    'authenticated comparison evidence advances without a status read',
    () async {
      await h.a.close();
      h.push = true;
      h.a = h.owner();
      await h.comparing();
      await h.b.match();
      await h.settle();
      final status = await h.readStatus();
      h.calls.clear();
      AddCodeDelivery.authenticated(h.binding, status['pair_id'], status);
      await _until(() => h.a.view.phase == AddCodePhase.comparing);
      expect(h.calls, isEmpty);
      expect(logs.join(), contains('state=evidence_received'));
    },
  );

  test(
    'counterfeit pushed evidence stays unknown and emits a diagnostic',
    () async {
      await h.a.close();
      h.push = true;
      h.a = h.owner();
      await h.comparing();
      await h.b.match();
      await h.settle();
      final status = await h.readStatus();
      status['comparison']['signature'] = '00' * 64;
      AddCodeDelivery.authenticated(h.binding, status['pair_id'], status);
      await _until(
        () => logs.any((line) => line.contains('state=evidence_unavailable')),
      );
      expect(h.a.view.phase, AddCodePhase.unknown);
      expect(logs.join(), contains('reason=invalid_signature'));
      expect(logs.join(), contains('errorCode='));
      expect(
        (await h.ownerStore.readSnapshot())['addCode']['approval'],
        isNull,
      );
    },
  );

  test(
    'verified receipt settles while membership reconnect is still pending',
    () async {
      await h.a.close();
      h.push = true;
      h.a = h.owner();
      await h.comparing();
      final comparing = Completer<void>();
      void observeComparison() {
        if (h.a.view.phase == AddCodePhase.comparing &&
            !comparing.isCompleted) {
          comparing.complete();
        }
      }

      final holdMembership = h.holdMembership = Completer<void>();
      final membershipReturned = h.membershipReturned = Completer<void>();
      try {
        h.a.onChanged = observeComparison;
        observeComparison();
        await h.confirmB();
        await comparing.future;

        final matching = h.a.match();
        await Future.any<void>([membershipReturned.future, matching]);
        expect(
          membershipReturned.isCompleted,
          isTrue,
          reason: 'Owner match() completed before membership returned',
        );
        final status = await h.readStatus();
        AddCodeDelivery.authenticated(h.binding, status['pair_id'], {
          for (final key in [
            'pair_id',
            'offer_hash',
            'plan_binding',
            'list',
            'receipt',
            'terminal',
          ])
            key: status[key],
        });
        await _until(() => h.a.view.phase == AddCodePhase.added);
        expect(logs.join(), contains('operation=receipt state=ok'));
        await matching.timeout(const Duration(seconds: 1));
        expect(holdMembership.isCompleted, isFalse);
      } finally {
        h.a.onChanged = () {};
        holdMembership.complete();
      }
      expect(h.a.view.phase, AddCodePhase.added);
    },
  );

  test(
    'idle catch-up cannot queue behind an active negotiated membership pass',
    () async {
      await h.close();
      h = _QueuedHarness()..push = true;
      await h.init();
      await h.comparing();
      await h.confirmB();
      final compared = await h.readStatus();
      AddCodeDelivery.authenticated(h.binding, compared['pair_id'], compared);
      await _until(() => h.a.view.phase == AddCodePhase.comparing);
      await h.a.match();
      final approved = await h.readStatus();
      await h.request('membership_prepare', {
        'clientActionId': approved['approval']['body']['approval_action_id'],
        'expectedEpoch': 1,
        'remove': <String>[],
        'pair_id': approved['pair_id'],
      });
      h.holdMembership = Completer<void>();
      h.membershipReturned = Completer<void>();
      final prepared = await h.readStatus();
      AddCodeDelivery.authenticated(h.binding, prepared['pair_id'], prepared);
      await h.membershipReturned!.future;
      try {
        h.calls.clear();
        // Exercise the real burst and its first idle fallback. No timer or read
        // budget is replaced; the active pass already owns mutation progress.
        await Future<void>.delayed(const Duration(seconds: 14));
        expect(h.calls, isNot(contains('trusted_add_status')));
        expect(h.a.view.isTerminal, isFalse);
        final committed = await h.readStatus();
        AddCodeDelivery.authenticated(
          h.binding,
          committed['pair_id'],
          committed,
        );
        await _until(() => h.a.view.phase == AddCodePhase.added);
        expect(logs.join(), contains('state=status_coalesced'));
      } finally {
        h.holdMembership!.complete();
      }
    },
  );

  for (final failedRead in [false, true]) {
    test(
      'retired evidence read cannot replace a new owner offer, failure=$failedRead',
      () => runZoned(
        () async {
          await h.close();
          final delayed = _EvidenceHarness()..push = true;
          h = delayed;
          await h.init();
          await h.comparing();
          await h.confirmB();
          final old = await h.readStatus();
          final entered = Completer<void>();
          final release = Completer<void>();
          delayed.evidenceStorage.entered = entered;
          delayed.evidenceStorage.release = release;
          delayed.evidenceStorage.failHeldRead = failedRead;
          AddCodeDelivery.authenticated(h.binding, old['pair_id'], old);
          await entered.future;
          try {
            await h.a.reject(mismatch: false);
            await h.a.newCode();
            final code = h.a.view.code;
            expect(h.a.view.phase, AddCodePhase.showingCode);
            final observed = logs.length;
            release.complete();
            await _until(
              () => logs
                  .skip(observed)
                  .any(
                    (line) =>
                        line.contains('state=evidence_unavailable') ||
                        line.contains('state=status_superseded'),
                  ),
            );
            expect(h.a.view.phase, AddCodePhase.showingCode);
            expect(h.a.view.code, code);
            expect(
              logs
                  .skip(observed)
                  .any(
                    (line) => line.contains(
                      failedRead
                          ? 'state=evidence_unavailable'
                          : 'state=status_superseded',
                    ),
                  ),
              isTrue,
            );
          } finally {
            if (!release.isCompleted) release.complete();
          }
        },
        zoneSpecification: ZoneSpecification(
          // The storage gate owns this interleaving. Automatic polling must not
          // consume the held read and deadlock rejection behind its own refresh.
          createTimer: (self, parent, zone, duration, callback) =>
              duration >= const Duration(seconds: 1)
              ? _HeldTimer()
              : parent.createTimer(zone, duration, callback),
          createPeriodicTimer: (self, parent, zone, duration, callback) =>
              _HeldTimer(),
        ),
      ),
    );
  }

  test('an older push cannot erase an already verified comparison', () async {
    await h.a.close();
    h.push = true;
    h.a = h.owner();
    await h.comparing();
    final beforeComparison = await h.readStatus();
    await h.b.match();
    await h.settle();
    final confirmed = await h.readStatus();
    AddCodeDelivery.authenticated(h.binding, confirmed['pair_id'], confirmed);
    await _until(() => h.a.view.phase == AddCodePhase.comparing);
    final observed = logs
        .where((l) => l.contains('state=evidence_received'))
        .length;
    AddCodeDelivery.authenticated(h.binding, confirmed['pair_id'], {
      ...beforeComparison,
      'proof': null,
      'readiness': null,
      'comparison': null,
    });
    await _until(
      () =>
          logs.where((l) => l.contains('state=evidence_received')).length >
          observed,
    );
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(h.a.view.phase, AddCodePhase.comparing);
    expect((await h.ownerStore.readSnapshot())['addCode']['approval'], isNull);
  });
}

void _expectBlockedMatch(Iterable<String> events) {
  expect(events.join(), isNot(contains('reason=pair_used')));
  expect(events, hasLength(1));
  expect(
    events.single,
    allOf(
      contains('event=api.add_code.observed'),
      contains('operation=approval state=blocked'),
      contains('side=owner'),
    ),
  );
}

Future<void> _until(bool Function() done) async {
  final watch = Stopwatch()..start();
  while (!done()) {
    if (watch.elapsed > const Duration(seconds: 5)) {
      fail('owner evidence was not projected');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

Future<void> _untilAsync(Future<bool> Function() done) async {
  final watch = Stopwatch()..start();
  while (!await done()) {
    if (watch.elapsed > const Duration(seconds: 5)) fail('evidence not saved');
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

class _QueuedHarness extends _Harness implements AddCodeOwnerPushPort {
  bool loseQueue = false;
  @override
  bool get ownerPassSupported => true;
  @override
  Future<void> queueApproval(Map<String, dynamic> approval) async {
    await request('trusted_add_approve', {
      'clientActionId': approval['body']['approval_action_id'],
      'approval': approval,
    });
    if (loseQueue) throw TimeoutException('approval_queue_unknown');
  }
}

class _Harness extends AddCodeAppHarness {
  bool push = false, loseApproval = false;
  int bridgeCalls = 0;
  final calls = <String>[], approvals = <String>[];
  Completer<void>? holdMembership, membershipReturned;
  @override
  bool get automatic => push;

  @override
  Future<Map<String, dynamic>> call(
    String operation, [
    Map<String, dynamic> body = const {},
  ]) {
    bridgeCalls++;
    return super.call(operation, body);
  }

  Future<Map<String, dynamic>> readStatus() async {
    final saved = (await ownerStore.readSnapshot())['addCodeOwner'];
    return super.request('trusted_add_status', {
      'clientActionId': hex(randomBytes(16)),
      'pair_id': saved['offer']['body']['invitation']['body']['qr']['pair_id'],
      'offer_hash': await _offerHash(saved),
    });
  }

  Future<String> _offerHash(dynamic saved) async =>
      hex(await sha256(canonical(saved['offer'])));

  @override
  Future<E2eDeviceChange> continueMembership(
    String pairId,
    Map<String, dynamic> device,
    Future<void> Function() authorize,
  ) async {
    final result = await super.continueMembership(pairId, device, authorize);
    membershipReturned?.complete();
    await holdMembership?.future;
    return result;
  }

  @override
  Future<Map<String, dynamic>> request(
    String operation,
    Map<String, dynamic> body,
  ) async {
    calls.add(operation);
    if (operation == 'trusted_add_approve') {
      approvals.add(body['clientActionId'] as String);
    }
    final result = await super.request(operation, body);
    if (operation == 'trusted_add_approve' && loseApproval) {
      loseApproval = false;
      throw TimeoutException('approval_reply_lost');
    }
    return result;
  }
}

class _EvidenceHarness extends _Harness {
  final evidenceStorage = _EvidenceStorage();

  @override
  SecureProtocolStore store(
    String partition,
    String id, [
    ProtocolRecord record = ProtocolRecord.state,
  ]) {
    if (partition != 'a' || record != ProtocolRecord.state) {
      return super.store(partition, id, record);
    }
    return SecureProtocolStore(
      identity: identity(partition),
      binding: id,
      record: record,
      storage: evidenceStorage,
      requireCurrent: () {},
    );
  }
}

class _EvidenceStorage extends FlutterSecureStorage {
  Completer<void>? entered, release;
  bool failHeldRead = false;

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
    final gate = release;
    if (gate != null) {
      release = null;
      entered!.complete();
      await gate.future;
      if (failHeldRead) throw StateError('synthetic_retired_evidence_read');
    }
    return super.read(
      key: key,
      iOptions: iOptions,
      aOptions: aOptions,
      lOptions: lOptions,
      webOptions: webOptions,
      mOptions: mOptions,
      wOptions: wOptions,
    );
  }
}

/// Regression tests explicitly drive peer events instead of wall-clock polls.
class _HeldTimer implements Timer {
  @override
  bool isActive = true;
  @override
  int get tick => 0;
  @override
  void cancel() => isActive = false;
}
