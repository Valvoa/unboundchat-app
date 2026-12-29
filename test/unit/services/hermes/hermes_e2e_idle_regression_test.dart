// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:collection';
import 'dart:convert';

import 'package:drift/drift.dart' show TableUpdateQuery;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/storage/secure_storage_read_cache.dart';

import '../../../helpers/hermes_runtime_fixture.dart';
import '../../../helpers/overgrown_protocol_state_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'near-cap legacy binding reconnects without pairing or losing pins',
    () async {
      final f = await runtimeTestFixture();
      addTearDown(() async {
        await f.runtime.close();
        await f.db.close();
      });
      final appStore = SecureProtocolStore(
        identity: const LocalDataIdentity.guest(),
        binding: 'gw-vector',
        requireCurrent: () {},
      );
      final original = await appStore.readSnapshot();
      final endpoint = original['list']['body']['devices'][0]['id'] as String;
      // Seed the peer's durable cursor to the same synthetic legacy prefix.
      final appHistory = ReplayState(epoch: 1);
      for (var i = 1; i <= 1338; i++) {
        appHistory.accept(
          1,
          i,
          i.toRadixString(16).padLeft(32, '0'),
          'cd' * 32,
        );
      }
      await f.mailbox.connector.store.transaction((s) async {
        s['outbox'] = <Object?>[];
        s['sentIds'] = <String>[];
        s['sendThrough'] = 2723;
        s['streams'] = {endpoint: appHistory.toJson()};
      });
      f.mailbox.envelopes.clear();
      await f.mailbox.reply('device_scope', {
        'endpoint': endpoint,
        'scope': mailboxScope,
      });
      final records = await const FlutterSecureStorage().readAll();
      records['unboundchat.guest.e2e_v1.gw-vector.state'] =
          overgrownProtocolStateFixture(original);
      FlutterSecureStorage.setMockInitialValues(records);
      SecureStorageReadCache.clearAll();
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      await f.runtime.start(runtimeTestRoutes);
      final actor = await f.runtime.gateway('gw-vector');
      expect(actor, isNotNull);
      expect(f.connections(), 1);
      expect(
        f.mailbox.requests.any((p) => p['operation'] == 'protocol'),
        isTrue,
      );
      final healed = await appStore.readSnapshot();
      expect(healed['list'], original['list']);
      expect(healed['owner'], original['owner']);
      expect(healed['sendThrough'], greaterThan(1338));
      expect(utf8.encode(jsonEncode(healed)).length, lessThan(400000));
      expect(logs.join(), contains('operation=protocol_state_compaction'));
      expect(logs.join(), contains('state=ok'));
      final before = f.mailbox.requests.length;
      for (var i = 0; i < 5; i++) {
        await f.runtime.tick();
      }
      expect(
        f.mailbox.requests.length,
        before,
        reason: 'Idle ticks do not request unchanged events or topology',
      );
    },
  );

  test(
    'bootstrap admits scope before draining the reconnect backlog',
    () async {
      final f = await runtimeTestFixture();
      addTearDown(() async {
        await f.runtime.close();
        await f.db.close();
      });
      // The fixture already queued scope as its first encrypted envelope.
      // Populate a replay tail using the same authenticated device scope.
      for (var i = 0; i < 8; i++) {
        await f.mailbox.reply('events_result', {
          'protocolVersion': 3,
          'deviceGeneration': mailboxGeneration,
          'kind': 'empty',
          'events': <Object?>[],
          'nextCursor': 0,
        });
      }
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      await f.runtime.start(runtimeTestRoutes);
      final ready = logs.indexWhere(
        (line) =>
            line.contains('stage=open_snapshot') && line.contains('state=ok'),
      );
      expect(ready, greaterThan(0));
      final batches = logs
          .take(ready)
          .where((line) => line.contains('stage=mailbox_batch'));
      expect(batches, hasLength(1));
      expect(batches.single, contains('count=1'));
      expect(batches.single, contains('batchLimit=1'));
      expect(
        logs,
        contains(
          allOf(
            contains('replyKind=snapshot'),
            contains('repositoryApplyAttempted=true'),
            contains('inboxDisposition=consumed'),
          ),
        ),
      );
    },
  );

  test(
    'fifty empty polls do not read authority or persist secure records',
    () async {
      final f = await runtimeTestFixture();
      addTearDown(() async {
        await f.runtime.close();
        await f.db.close();
      });
      await f.runtime.start(runtimeTestRoutes);
      final actor = await f.runtime.gateway('gw-vector');
      final records = _CountingValues(
        await const FlutterSecureStorage().readAll(),
      );
      FlutterSecureStorage.setMockInitialValues(records);
      // Settle the time-batched delivery ACK before measuring idle work.
      await Future<void>.delayed(const Duration(milliseconds: 1100));
      await actor.poll();
      final beforeReads = records.guestReads;
      final beforeWrites = records.guestWrites;
      for (var i = 0; i < 50; i++) {
        await actor.poll();
      }
      expect(records.guestReads, beforeReads);
      expect(records.guestWrites, beforeWrites);
    },
  );

  test(
    'replayed scope does not write tables; envelope uses one authority read',
    () async {
      final f = await runtimeTestFixture();
      addTearDown(() async {
        await f.runtime.close();
        await f.db.close();
      });
      // Only the explicit poll owns the injected envelope and read interval.
      // A real runtime timer could consume it before the counter snapshot.
      await runZoned(
        () => f.runtime.start(runtimeTestRoutes),
        zoneSpecification: ZoneSpecification(
          createPeriodicTimer: (self, parent, zone, duration, callback) {
            expect(duration, const Duration(seconds: 3));
            return _ManualPollTimer();
          },
        ),
      );
      final actor = await f.runtime.gateway('gw-vector');
      final state = await actor.transport.protocol.store.readSnapshot();
      final values = _CountingValues(
        await const FlutterSecureStorage().readAll(),
      );
      FlutterSecureStorage.setMockInitialValues(values);
      var writes = 0;
      final subscription = f.db
          .tableUpdates(
            TableUpdateQuery.onAllTables([
              f.db.hermesGatewayAccounts,
              f.db.hermesChannelBindings,
              f.db.conversations,
            ]),
          )
          .listen((_) => writes++);
      addTearDown(subscription.cancel);
      final initialAcks = f.mailbox.deliveryAcks;
      for (var i = 0; i < 3; i++) {
        await f.mailbox.reply('device_scope', {
          'endpoint': actor.transport.protocol.endpoint,
          'scope': state['appScope'],
        });
        final before = values.authorityReads;
        final beforeAcks = f.mailbox.deliveryAcks;
        if (i == 1) {
          // Reproduce a descheduled caller: the prior envelope's delivery ACK
          // is now due and must sign with fresh authority in this same poll.
          await Future<void>.delayed(const Duration(milliseconds: 1100));
        }
        await actor.poll();
        expect(
          values.authorityReads - before,
          1 + f.mailbox.deliveryAcks - beforeAcks,
          reason:
              'One fresh OS read per incoming agreement and per outgoing ACK '
              'signature, no repeated activation or public descriptor read',
        );
      }
      expect(f.mailbox.deliveryAcks, greaterThan(initialAcks));
      expect(writes, 0, reason: 'Identical scopes must not invalidate lists');
      values.remove('unboundchat.guest.e2e_v1.gw-vector.authority');
      await f.mailbox.reply('device_scope', {
        'endpoint': actor.transport.protocol.endpoint,
        'scope': state['appScope'],
      });
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      await expectLater(actor.poll(), throwsA(isA<Exception>()));
      expect(logs.join(), contains('api.hermes_connect.degraded'));
    },
  );
}

final class _CountingValues extends MapBase<String, String> {
  _CountingValues(this.records);
  final Map<String, String> records;
  int authorityReads = 0, guestReads = 0, guestWrites = 0;
  @override
  String? operator [](Object? key) {
    if (key is String && key.startsWith('unboundchat.guest.')) guestReads++;
    if (key == 'unboundchat.guest.e2e_v1.gw-vector.authority') authorityReads++;
    return records[key];
  }

  @override
  void operator []=(String key, String value) {
    if (key.startsWith('unboundchat.guest.')) guestWrites++;
    records[key] = value;
  }

  @override
  Iterable<String> get keys => records.keys;
  @override
  void clear() => records.clear();
  @override
  String? remove(Object? key) => records.remove(key);
}

// runtime.tick is explicit in the measured interval; close still cancels it.
class _ManualPollTimer implements Timer {
  @override
  bool isActive = true;
  @override
  int get tick => 0;
  @override
  void cancel() => isActive = false;
}
