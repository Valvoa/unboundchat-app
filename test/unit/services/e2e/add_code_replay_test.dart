// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/e2e/application/add_code_controller.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../../support/add_code_app_harness.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late AddCodeAppHarness h;
  late List<String> logs;
  setUp(() async {
    logs = [];
    AppLogger.instance.installSessionSink(logs.add);
    h = AddCodeAppHarness()..traceBootstrapFrames = true;
    await h.init();
  });
  tearDown(() async {
    await h.close();
    AppLogger.instance.clearSessionSink();
  });

  test(
    'acknowledged comparison is not republished by progress refresh',
    () async {
      await h.comparing();
      await h.confirmB();
      await h.b.check();
      await h.settle();
      final comparisons = h.bootstrapFrames['comparison']!.length;
      for (var i = 0; i < 3; i++) {
        await h.b.check();
        await h.settle();
      }
      expect(h.bootstrapFrames['comparison'], hasLength(comparisons));
      expect(logs.join(), contains('state=comparison_acknowledged'));
      await h.a.match();
      await h.b.check();
      expect(h.installed, 1);
    },
  );

  test('lost readiness replays exact frame and advances connector', () async {
    h.dropPairOperations.add('ready');
    await h.comparing();
    expect(h.a.view.phase, AddCodePhase.showingCode);
    final before = (await h.store('b', h.binding).readSnapshot())['addCode'];
    h.dropPairOperations.clear();
    await h.b.check();
    await h.settle();
    await h.a.check();
    expect(h.a.view.phase, AddCodePhase.comparingWaiting);
    for (var i = 0; i < 3; i++) {
      await h.b.check();
      await h.settle();
    }
    expect(h.bootstrapFrames['ready']!.length, 2);
    expect(h.bootstrapFrames['ready']!.toSet(), hasLength(1));
    expect(h.bootstrapFrames['proof']!.toSet(), hasLength(1));
    // Duplicate delivery reaches the real connector, including its persistent
    // packet deduplication. It must not create another display or confirmation.
    for (var i = 0; i < 2; i++) {
      await h.call('pair', jsonDecode(h.bootstrapFrames['proof']!.first));
      await h.call('pair', jsonDecode(h.bootstrapFrames['ready']!.first));
    }
    await h.a.check();
    expect(h.a.view.phase, AddCodePhase.comparingWaiting);
    final after = (await h.store('b', h.binding).readSnapshot())['addCode'];
    expect(after['ready'], before['ready']);
    expect(after['proof'], before['proof']);
    expect(after['localConsent'], isNull);
    expect(logs.join(), contains('state=bootstrap_replay_queued'));
    await h.confirmB();
    await h.a.match();
    await h.b.check();
    expect(h.installed, 1);
  });

  test('lost proof recovers without manufacturing readiness', () async {
    h.dropPairOperations.add('proof');
    await h.a.start();
    await h.b.submit(h.a.view.code);
    await h.settle();
    h.dropPairOperations.clear();
    await h.b.check();
    await h.settle();
    expect(h.bootstrapFrames['proof']!.toSet(), hasLength(1));
    expect(h.bootstrapFrames['proof']!.length, greaterThan(1));
    expect(h.bootstrapFrames['ready'], isNull);
    expect(
      (await h.store('b', h.binding).readSnapshot())['addCode']['ready'],
      isNull,
    );
    await h.b.presented();
    await h.settle();
    await h.a.check();
    expect(h.a.view.phase, AddCodePhase.comparingWaiting);
    await h.confirmB();
    await h.a.match();
    await h.b.check();
    expect(h.installed, 1);
  });

  test('readiness discarded before proof recovers on a later read', () async {
    h.dropPairOperations.addAll(['proof', 'ready']);
    await h.comparing();
    // Model the 0.3.4 inbox: deliver readiness before proof to the production
    // precondition checker, then discard the rejected frame permanently.
    final ready = h.bootstrapFrames['ready']!.first;
    await expectLater(
      h.call('pair', jsonDecode(ready)),
      throwsA(isA<FormatException>()),
    );
    await h.call('pair', jsonDecode(h.bootstrapFrames['proof']!.first));
    h.dropPairOperations.clear();
    await h.b.check();
    await h.settle();
    await h.a.check();
    expect(h.a.view.phase, AddCodePhase.comparingWaiting);
    expect(h.bootstrapFrames['ready']!.toSet().length, 1);
    await h.confirmB();
    await h.a.match();
    await h.b.check();
    expect(h.installed, 1);
  });

  test('recovery after the match tap preserves the original consent', () async {
    h.dropPairOperations.add('ready');
    await h.comparing();
    await h.confirmB();
    final before = (await h.store('b', h.binding).readSnapshot())['addCode'];
    expect(before['localConsent'], isNotNull);
    h.dropPairOperations.clear();
    // The first read repairs readiness; the next can deliver comparison after
    // that prerequisite, as with a connector that discarded both early frames.
    for (var i = 0; i < 2; i++) {
      await h.b.check();
      await h.settle();
    }
    await h.a.check();
    expect(h.a.view.phase, AddCodePhase.comparing);
    final after = (await h.store('b', h.binding).readSnapshot())['addCode'];
    expect(after['localConsent'], before['localConsent']);
    expect(after['comparison'], before['comparison']);
    expect(after['ready'], before['ready']);
    expect(h.bootstrapFrames['ready']!.toSet().length, 1);
    await h.a.match();
    await h.b.check();
    expect(h.installed, 1);
  });

  test('replay allowance is bounded and survives reopening', () async {
    h.dropPairOperations.add('ready');
    await h.comparing();
    for (var i = 0; i < 12; i++) {
      await h.b.check();
      await h.settle();
    }
    await h.b.close();
    h.b = h.joiner();
    await h.b.start();
    for (var i = 0; i < 3; i++) {
      await h.b.check();
      await h.settle();
    }
    expect(h.bootstrapFrames['ready']!.length, 6);
    expect(h.bootstrapFrames['ready']!.toSet(), hasLength(1));
    expect((await h.joining())['bootstrapReplayCounts'], {
      'proof': 5,
      'ready': 5,
    });
    expect(
      logs,
      contains(
        allOf(
          contains('operation=ready'),
          contains('state=bootstrap_replay_exhausted'),
          contains('count=5'),
          contains('errorRuntimeType='),
          contains('errorCode=e2e_code_unavailable'),
        ),
      ),
    );
    expect(h.installed, 0);
  });

  for (final terminal in [
    'remote_cancel',
    'local_reject',
    'expiry',
    'commit',
  ]) {
    test('no bootstrap replay after $terminal', () async {
      if (terminal != 'commit') h.dropPairOperations.add('ready');
      await h.comparing();
      if (terminal == 'remote_cancel') {
        await h.a.reject(mismatch: false);
      } else if (terminal == 'local_reject') {
        await h.b.reject(mismatch: true);
      } else if (terminal == 'expiry') {
        await h.advance(600001);
      } else {
        await h.confirmB();
        await h.a.match();
      }
      await h.settle();
      final proofs = h.bootstrapFrames['proof']!.length;
      final readiness = h.bootstrapFrames['ready']!.length;
      for (var i = 0; i < 3; i++) {
        await h.b.check();
        await h.settle();
      }
      expect(h.bootstrapFrames['proof'], hasLength(proofs));
      expect(h.bootstrapFrames['ready'], hasLength(readiness));
      if (terminal != 'local_reject') expect(h.b.view.isTerminal, isTrue);
    });
  }

  test(
    'replay reconnect failure is logged and the next read recovers',
    () async {
      h.dropPairOperations.add('ready');
      await h.comparing();
      h.dropPairOperations.clear();
      // A transport failure closes the current socket while preserving the
      // original consent witness and exact outstanding status request.
      h.loseJoinStatus = true;
      await h.b.check();
      logs.clear();
      h.failConnections = 1;
      await h.b.check();
      expect(logs.join(), contains('state=bootstrap_replay_started'));
      expect(
        logs,
        contains(
          allOf(
            contains('event=api.add_code.timed_out'),
            contains('operation=reconcile'),
            contains('state=unavailable'),
            contains('errorCode=e2e_pair_unknown'),
          ),
        ),
      );
      await h.b.check();
      await h.settle();
      await h.a.check();
      expect(h.a.view.phase, AddCodePhase.comparingWaiting);
      expect(h.bootstrapFrames['ready']!.toSet(), hasLength(1));
    },
  );

  test('automatic fast refresh recovers lost readiness', () async {
    await h.close();
    h = AddCodeAppHarness(automatic: true)..traceBootstrapFrames = true;
    await h.init();
    h.dropPairOperations.add('ready');
    await h.comparing();
    final readiness = h.bootstrapFrames['ready']!.length;
    h.dropPairOperations.clear();
    final watch = Stopwatch()..start();
    while (h.bootstrapFrames['ready']!.length <= readiness ||
        h.a.view.phase != AddCodePhase.comparingWaiting) {
      if (watch.elapsed > const Duration(seconds: 7)) {
        fail('Fast refresh did not replay readiness');
      }
      await h.a.check();
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    await h.a.check();
    expect(h.a.view.phase, AddCodePhase.comparingWaiting);
    expect(h.bootstrapFrames['ready']!.toSet(), hasLength(1));
  });
}
