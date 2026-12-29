// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/e2e/application/add_code_controller.dart';
import 'package:unboundchat/services/e2e/add_code_budget.dart';
import 'package:unboundchat/services/e2e/add_code_deadline.dart';
import 'package:unboundchat/services/e2e/add_code_owner.dart';
import 'package:unboundchat/services/e2e/add_code_joiner.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_mailbox.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/e2e/protocol/trusted_add_code.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../../support/add_code_app_harness.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late AddCodeAppHarness h;
  late List<String> logs;
  setUp(() async {
    logs = [];
    AppLogger.instance.installSessionSink(logs.add);
    h = AddCodeAppHarness();
    await h.init();
  });
  tearDown(() async {
    await h.close();
    AddCodeDeadline.invalidateAll();
    AppLogger.instance.clearSessionSink();
  });

  for (final boundary in ['challenge', 'proof', 'connect', 'storage']) {
    test('witness loss during $boundary stops positive work', () async {
      await expectConsentRace(boundary, expire: false);
    });
  }

  test('a consented commit still recovers after witness loss', () async {
    await h.comparing();
    await h.confirmB();
    await h.a.match();
    AddCodeDeadline.invalidateAll();
    await h.b.check();
    expect(h.b.view.phase, AddCodePhase.added);
    expect(h.installed, 1);
    expect(logs.join(), contains('operation=receipt state=ok'));
  });

  test(
    'receipt recovered during a blocked send keeps its added outcome',
    () async {
      await h.close();
      final race = _ConsentRaceHarness('comparison');
      h = race;
      await h.init();
      await h.comparing();
      final work = h.b.match();
      await race.paused.future.timeout(const Duration(seconds: 10));
      try {
        // Another delivery of the exact consented packet can win remotely while
        // this sender still awaits its storage durability acknowledgement.
        final saved = await h.store('b', h.binding).readSnapshot();
        await h.call(
          'pair',
          protocolMap(saved['addCodePackets']['comparison']['frame']),
        );
        await h.a.check();
        await h.a.match();
        AddCodeDeadline.invalidateAll();
      } finally {
        race.resume.complete();
      }
      await work;
      expect(h.installed, 1);
      expect(h.b.view.phase, AddCodePhase.added);
    },
  );

  for (final entry in ['start', 'replace', 'submit']) {
    test('orphan admission recovers through $entry without refund', () async {
      await h.a.start();
      final code = h.a.view.code;
      final budget = AddCodeBudget(store: h.local, now: () => h.now);
      // Process death during discovery/KDF: admission is durable, but no
      // joining journal or ticket mutation has been written or sent.
      await budget.submit(code);
      await h.b.close();
      h.b = h.joiner();
      if (entry == 'start') await h.b.start();
      if (entry == 'replace') await h.b.newCode();
      await h.b.submit(code);
      expect(h.b.view.phase, AddCodePhase.comparing);
      final saved = await h.joining();
      final active = (await budget.pending())!;
      expect(active.id, saved['submission']);
      final snapshot = (await h.local.readSnapshot())['addCodeBudget'];
      expect(snapshot['attempts'], hasLength(2));
      expect(snapshot['locators'], isEmpty);
      expect(logs.join(), contains('state=submission_orphan_recovered'));
      // A second startup must retain the exact submitted mutation and slot.
      await h.b.close();
      h.b = h.joiner();
      await h.b.start();
      expect((await h.joining())['packet'], saved['packet']);
      expect((await budget.pending())!.id, active.id);
    });
  }

  test('orphan recovery cannot reset the five-submission allowance', () async {
    await h.a.start();
    final budget = AddCodeBudget(store: h.local, now: () => h.now);
    for (var i = 0; i < 5; i++) {
      await budget.submit(h.a.view.code);
      await h.b.newCode();
    }
    await h.b.submit(h.a.view.code);
    expect(h.b.view.phase, AddCodePhase.unavailable);
    expect(await budget.pending(), isNull);
    expect(
      (await h.local.readSnapshot())['addCodeBudget']['attempts'],
      hasLength(5),
    );
    expect(logs.join(), contains('state=submission_blocked'));
    expect(logs.join(), contains('reason=limit_exceeded'));
  });

  test(
    'failed orphan recovery logs and retries without losing its charge',
    () async {
      await h.a.start();
      final budget = AddCodeBudget(store: h.local, now: () => h.now);
      final orphan = await budget.submit(h.a.view.code);
      h.failLocalWrites = 1;
      await h.b.start();
      expect((await budget.pending())!.id, orphan.id);
      expect(logs.join(), contains('state=budget_unavailable'));
      expect(logs.join(), contains('errorRuntimeType=StateError'));
      expect(logs.join(), contains('errorCode='));
      await h.b.start();
      await h.b.submit(h.a.view.code);
      expect(h.b.view.phase, AddCodePhase.comparing);
      expect(
        (await h.local.readSnapshot())['addCodeBudget']['attempts'],
        hasLength(2),
      );
    },
  );

  for (final expired in [false, true]) {
    test(
      'archived verified terminal resumes after key retirement expired=$expired',
      () async {
        await h.comparing();
        await h.b.newCode();
        await h.settle();
        await h.a.check();
        final saved = (await h.local.readSnapshot())['rejectedJoins'][0];
        final offer = protocolMap(saved['offer']);
        final hash = await TrustedAddCode.hash(offer);
        final state = h.store('b', saved['stateBinding']);
        final status = await h.request('trusted_add_status', {
          'clientActionId': hex(randomBytes(16)),
          'pair_id': offer['body']['invitation']['body']['qr']['pair_id'],
          'offer_hash': hash,
        });
        // Execute the real verification + retirement writes, then restart at the
        // boundary before local archive cleanup. No synthetic trusted marker.
        await verifyAddCodeTerminal(
          state,
          offer,
          protocolMap(status['terminal']),
          archivedOfferHash: hash,
        );
        await h.keys('b', saved['keyBinding']).retire();
        final before = await state.readSnapshot();
        expect(before['addCodeHistory'][hash]['fence'], isNotNull);
        if (expired) await h.advance(1200001);
        await h.b.close();
        h.b = h.joiner();
        h.loseJoinStatus = true;
        logs.clear();
        await h.b.start();
        final archived = (await h.local.readSnapshot())['rejectedJoins'][0];
        expect(archived['terminal'], isTrue);
        for (final field in ['ticket', 'packet', 'offer', 'statusRequest']) {
          expect(archived[field], isNull);
        }
        final op = (await state.readSnapshot())['addCodeHistory'][hash];
        expect(op['fence'], before['addCodeHistory'][hash]['fence']);
        expect(op['terminal'], before['addCodeHistory'][hash]['terminal']);
        expect(op['offer'], isNull);
        expect(h.loseJoinStatus, isTrue);
        expect(h.installed, 0);
        expect(logs.join(), contains('state=rejected_history_ok'));
        expect(
          logs.join(),
          isNot(contains('state=rejected_history_unavailable')),
        );
      },
    );
  }
}

/// Shared by the deadline tests so expiry exercises the same real app awaits.
Future<void> expectConsentRace(String boundary, {required bool expire}) async {
  final harness = _ConsentRaceHarness(boundary);
  final events = <String>[];
  AppLogger.instance.installSessionSink(events.add);
  await harness.init();
  try {
    await harness.a.start();
    final phases = <AddCodePhase>[];
    harness.b.onChanged = () => phases.add(harness.b.view.phase);
    final work = harness.b.submit(harness.a.view.code);
    await harness.paused.future.timeout(const Duration(seconds: 10));
    final before = harness.pairFrames.length;
    if (expire) {
      harness.elapsed += 600001;
      await harness.advance(600001);
    } else {
      AddCodeDeadline.invalidateAll();
    }
    harness.resume.complete();
    await work;
    await harness.settle();
    expect(phases, isNot(contains(AddCodePhase.comparing)));
    // Abort is the only permitted new packet after losing consent.
    final snapshot = await harness.store('b', harness.binding).readRecord();
    final abort = snapshot.snapshot?['addCodePackets']?['abort']?['frame'];
    expect(
      harness.pairFrames.skip(before),
      everyElement(abort == null ? isNull : canonicalString(abort)),
    );
    if (boundary == 'challenge') {
      expect(snapshot.snapshot?['addCode']?['proof'], isNull);
    }
    expect(
      events.join(),
      contains(
        expire
            ? 'state=consent_deadline_elapsed'
            : 'state=consent_witness_lost',
      ),
    );
    if (!expire) {
      expect((await harness.joining())['rejection'], isNotNull);
      expect(events.join(), contains('state=consent_unavailable'));
    }
  } finally {
    if (!harness.resume.isCompleted) harness.resume.complete();
    await harness.close();
    AddCodeDeadline.invalidateAll();
    AppLogger.instance.clearSessionSink();
  }
}

class _ConsentRaceHarness extends AddCodeAppHarness {
  _ConsentRaceHarness(this.boundary);
  final String boundary;
  final paused = Completer<void>(), resume = Completer<void>();
  bool triggered = false;
  int elapsed = 0;

  Future<void> pause(String at) async {
    if (triggered || boundary != at) return;
    triggered = true;
    paused.complete();
    await resume.future;
  }

  @override
  SecureProtocolStore store(
    String partition,
    String id, [
    ProtocolRecord record = ProtocolRecord.state,
  ]) => SecureProtocolStore(
    identity: identity(partition),
    binding: id,
    record: record,
    storage: _ConsentRaceStorage(this, partition),
    requireCurrent: () {},
  );

  @override
  AddCodeJoiner joiner() {
    final base = super.joiner();
    return AddCodeJoiner(
      local: base.local,
      storeFor: base.storeFor,
      keysFor: base.keysFor,
      journalFor: base.journalFor,
      relay: base.relay,
      connect: (qr, keys) async {
        final mailbox = await base.connect(qr, keys);
        await pause('connect');
        return _ConsentRaceMailbox(this, mailbox);
      },
      install: base.install,
      removeRevokedBinding: base.removeRevokedBinding,
      now: base.now,
      monotonicNow: () => elapsed,
      automatic: false,
    );
  }
}

class _ConsentRaceStorage extends FlutterSecureStorage {
  _ConsentRaceStorage(this.harness, this.partition);
  final _ConsentRaceHarness harness;
  final String partition;

  @override
  Future<void> write({
    required String key,
    required String? value,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    await super.write(
      key: key,
      value: value,
      iOptions: iOptions,
      aOptions: aOptions,
      lOptions: lOptions,
      webOptions: webOptions,
      mOptions: mOptions,
      wOptions: wOptions,
    );
    if (partition != 'b' || value == null || !key.endsWith('.state')) return;
    final state = jsonDecode(value) as Map;
    if (state['addCodePackets']?['comparison'] != null) {
      await harness.pause('comparison');
    } else if (state['addCodePackets']?['proof'] != null) {
      await harness.pause('storage');
    } else if (state['addCode']?['proof'] != null) {
      await harness.pause('proof');
    }
  }
}

class _ConsentRaceMailbox implements HermesMailboxSession {
  _ConsentRaceMailbox(this.harness, this.inner);
  final _ConsentRaceHarness harness;
  final HermesMailboxSession inner;
  int reads = 0;
  @override
  Future<Map<String, dynamic>> next() async {
    final frame = await inner.next();
    if (++reads == 2) await harness.pause('challenge');
    return frame;
  }

  @override
  void send(Map<String, dynamic> frame) => inner.send(frame);
  @override
  Future<void> close() => inner.close();
  @override
  Future<void> publish(List<int> envelope) => inner.publish(envelope);
  @override
  Future<List<int>?> blob(
    String method,
    String file,
    int index, {
    List<int>? sealed,
  }) => inner.blob(method, file, index, sealed: sealed);
}
