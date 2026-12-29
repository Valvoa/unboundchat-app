// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:collection';
import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../../helpers/hermes_runtime_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    '1056 stale replies exceed 32 pages and the open budget without reopening',
    (tester) async {
      final f = (await tester.runAsync(runtimeTestFixture))!;
      await tester.runAsync(() async {
        for (var i = 0; i < 1056; i++) {
          await f.mailbox.reply('app_ack_result', {
            'protocolVersion': 3,
            'deviceGeneration': mailboxGeneration,
            'throughCursor': i,
          });
        }
      });
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      f.mailbox.requireEraseBeforePublish = true;
      // Reproduce the desktop's slow protected-storage batches with fake time.
      f.mailbox.batchDelay = const Duration(seconds: 8);
      try {
        await _advance(tester, () => f.runtime.start(runtimeTestRoutes));
        expect(f.connections(), 1);
        expect(f.mailbox.firstRequestErasedThrough, greaterThanOrEqualTo(1057));
        expect(f.mailbox.requests.first['operation'], 'protocol');
        expect(f.mailbox.peakReaders, 1);
        expect(logs.join(), isNot(contains('api.hermes_connect.timed_out')));
        expect(logs.join(), contains('stage=open_mailbox_drain state=ok'));
        expect(logs.join(), contains('stage=open_protocol state=ok'));
        final actor = await f.runtime.gateway('gw-vector');
        expect(
          (await actor.transport.protocol.store.readSnapshot())['inbox'],
          [],
        );
        final peer = await f.mailbox.connector.store.readSnapshot();
        expect(
          (peer['acked'] as Map).values,
          contains(greaterThanOrEqualTo(1057)),
        );
      } finally {
        AppLogger.instance.clearSessionSink();
        await _advance(tester, f.runtime.close);
        await tester.runAsync(f.db.close);
      }
    },
  );

  for (final stall in ['empty', 'duplicate', 'hung']) {
    testWidgets(
      '$stall backlog fails bounded without publishing or capacity backoff',
      (tester) async {
        final f = (await tester.runAsync(runtimeTestFixture))!;
        f.mailbox.backlog = true;
        if (stall == 'empty') {
          f.mailbox.nextBatch = [f.mailbox.envelopes.single];
          f.mailbox.withhold = true;
        }
        if (stall == 'duplicate') {
          f.mailbox.repeatBatch = [f.mailbox.envelopes.single];
        }
        if (stall == 'hung') {
          f.mailbox.batchDelay = const Duration(seconds: 61);
        }
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        try {
          await _advance(tester, () => f.runtime.start(runtimeTestRoutes));
          expect(f.mailbox.requests, isEmpty);
          expect(f.mailbox.closes, greaterThan(0));
          expect(logs.join(), contains('api.hermes_connect.timed_out'));
          expect(logs.join(), contains('errorRuntimeType='));
          expect(logs.join(), contains('stage=mailbox_catch_up'));
          expect(
            logs.join(),
            contains('stage=open_mailbox_drain state=interrupted'),
          );
          expect(logs.join(), isNot(contains('stage=mailbox_backoff')));
          if (stall != 'hung') {
            expect(logs.join(), contains('reason=no_progress'));
          }
        } finally {
          AppLogger.instance.clearSessionSink();
          await _advance(tester, f.runtime.close);
          await tester.runAsync(f.db.close);
        }
      },
    );
  }

  test('stale request replies use one disposal write per batch', () async {
    final f = await runtimeTestFixture();
    addTearDown(() async {
      await f.runtime.close();
      await f.db.close();
    });
    await f.runtime.start(runtimeTestRoutes);
    final actor = await f.runtime.gateway('gw-vector');
    for (var i = 0; i < 32; i++) {
      await f.mailbox.reply('actions_result', {
        'protocolVersion': 3,
        'type': 'message_accepted',
        'gatewayId': 'gw-vector',
        'channelId': mailboxRoot,
        'conversationId': mailboxRoot,
        'messageId': mailboxGeneration,
        'bufferId': mailboxRoot,
        'eventId': mailboxRoot,
        'sequence': i + 1,
      });
    }
    final values = _CountingValues(
      await const FlutterSecureStorage().readAll(),
    );
    FlutterSecureStorage.setMockInitialValues(values);
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    await actor.poll();
    expect(values.stateWrites, lessThanOrEqualTo(36));
    expect(
      values.authorityReads,
      33,
      reason: '32 fresh agreements plus the delivery ACK signature',
    );
    expect((await actor.transport.protocol.store.readSnapshot())['inbox'], []);
    expect(
      logs.where((l) => l.contains('repositoryApplyAttempted=false')),
      hasLength(32),
    );
  });

  test(
    'failed batch disposal retains the inbox and cursor for reconnect',
    () async {
      final f = await runtimeTestFixture();
      addTearDown(() async {
        await f.runtime.close();
        await f.db.close();
      });
      await f.runtime.start(runtimeTestRoutes);
      final actor = await f.runtime.gateway('gw-vector');
      for (var i = 0; i < 32; i++) {
        await f.mailbox.reply('app_ack_result', {
          'protocolVersion': 3,
          'deviceGeneration': mailboxGeneration,
          'throughCursor': i,
        });
      }
      final values = _CountingValues(
        await const FlutterSecureStorage().readAll(),
      )..failDisposal = true;
      FlutterSecureStorage.setMockInitialValues(values);
      final erased = f.mailbox.erasedThrough;
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      await expectLater(actor.poll(), throwsStateError);
      expect(f.mailbox.erasedThrough, erased);
      final durable = await actor.transport.protocol.store.readSnapshot();
      expect(durable['inbox'], hasLength(32));
      expect(logs.join(), contains('stage=gateway_serial'));
      expect(logs.join(), contains('errorRuntimeType=StateError'));
      expect(logs.join(), isNot(contains('stage=mailbox_backoff')));
      // The first tick retires the failed actor; the next restores its journal.
      await f.runtime.tick();
      await f.runtime.tick();
      final reopened = await f.runtime.gateway('gw-vector');
      expect(
        (await reopened.transport.protocol.store.readSnapshot())['inbox'],
        [],
      );
      expect(f.mailbox.erasedThrough, greaterThanOrEqualTo(erased + 32));
      expect(f.connections(), 2);
    },
  );
}

Future<void> _advance(
  WidgetTester tester,
  Future<void> Function() action,
) async {
  var done = false;
  Object? fault;
  StackTrace? trace;
  unawaited(
    action().then(
      (_) => done = true,
      onError: (Object e, StackTrace s) {
        fault = e;
        trace = s;
        done = true;
      },
    ),
  );
  for (var tick = 0; tick < 2000 && !done; tick++) {
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pump(const Duration(milliseconds: 250));
  }
  if (fault != null) Error.throwWithStackTrace(fault!, trace!);
  expect(done, isTrue, reason: 'Work must finish within 500 fake seconds');
}

final class _CountingValues extends MapBase<String, String> {
  _CountingValues(this.valuesByKey);
  final Map<String, String> valuesByKey;
  int stateWrites = 0, authorityReads = 0;
  bool failDisposal = false;
  @override
  String? operator [](Object? key) {
    if (key == 'unboundchat.guest.e2e_v1.gw-vector.authority') authorityReads++;
    return valuesByKey[key];
  }

  @override
  void operator []=(String key, String value) {
    if (key == 'unboundchat.guest.e2e_v1.gw-vector.state') {
      stateWrites++;
      if (failDisposal && (jsonDecode(value)['inbox'] as List).isEmpty) {
        failDisposal = false;
        throw StateError('synthetic_disposal_failure');
      }
    }
    valuesByKey[key] = value;
  }

  @override
  Iterable<String> get keys => valuesByKey.keys;
  @override
  void clear() => valuesByKey.clear();
  @override
  String? remove(Object? key) => valuesByKey.remove(key);
}
