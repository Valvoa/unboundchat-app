// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/e2e/trusted_add_auto_evidence_reader.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final v = protocolMap(
    jsonDecode(
      File('protocol/vectors/trusted-add-auto-v1-r7.json').readAsStringSync(),
    ),
  );
  Map<String, dynamic> copy(dynamic value) =>
      protocolMap(jsonDecode(jsonEncode(value)));
  late SecureProtocolStore store;
  late TrustedAddAutoEvidenceReader reader;
  late List<String> logs;
  var elapsed = 0, ordinal = 0, wallBase = 0;
  final original = protocolMap(v['evidence_request']);
  final endpoint = original['body']['device_id'] as String;
  final group = original['body']['group_id'] as String;
  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    await SecureProtocolStore.wipeIdentity(
      const LocalDataIdentity.guest(),
      const FlutterSecureStorage(),
    );
    store = SecureProtocolStore(
      identity: const LocalDataIdentity.guest(),
      binding: 'gw-vector',
      requireCurrent: () {},
    );
    await store.transaction(
      (s) async =>
          s['addAuto'] = <String, dynamic>{'group': group, 'statusReads': 0},
    );
    elapsed = 0;
    wallBase = DateTime.now().millisecondsSinceEpoch;
    ordinal = 0;
    reader = TrustedAddAutoEvidenceReader(
      elapsed: () => elapsed,
      wallNow: () => wallBase + elapsed,
      boot: 'test',
    );
    logs = [];
    AppLogger.instance.installSessionSink(logs.add);
  });
  tearDown(AppLogger.instance.clearSessionSink);

  Future<Map<String, dynamic>> request({String? target}) => store.transaction(
    (s) => reader.request(
      s,
      endpoint: endpoint,
      group: target ?? group,
      create: () async => copy(original)
        ..['body'].addAll({
          'group_id': target ?? group,
          'request_id': (++ordinal).toRadixString(16).padLeft(32, '0'),
        }),
    ),
  );

  for (final lost in [false, true]) {
    test('matching push overtakes an active read, late loss=$lost', () async {
      final saved = await request();
      final entered = Completer<void>();
      final release = Completer<void>();
      var finished = false;
      var fetches = 0;
      final reading = reader
          .read(
            store: store,
            request: saved,
            side: 'owner',
            acceptPushedEvidence: true,
            fetch: () async {
              fetches++;
              entered.complete();
              await release.future;
              if (lost) throw const FormatException('temporarily_unavailable');
              return null;
            },
          )
          .then((value) {
            finished = true;
            return value;
          });
      await entered.future;
      final evidence = copy(v['evidence_result']);
      evidence['body']['request'] = saved['body'];
      final unrelated = copy(evidence);
      unrelated['body']['request']['request_id'] = 'fe' * 16;
      await store.transaction((s) async {
        s['addAuto']['evidenceRequest'] = saved;
        s['addAuto']['notices'] = {
          'evidence': {'body': unrelated},
        };
      });
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(
        finished,
        false,
        reason: 'a push for another signed request cannot complete the read',
      );
      await store.transaction((s) async {
        s['addAuto']['evidenceRequest'] = saved;
        s['addAuto']['notices'] = {
          'evidence': {'body': evidence},
        };
      });
      await Future<void>.delayed(const Duration(milliseconds: 50));
      try {
        expect(
          finished,
          true,
          reason: 'an exact pushed result must reach the session verifier',
        );
        expect(await reading, evidence);
        elapsed = 100000;
        expect(
          await request(),
          saved,
          reason: 'the overtaken read still owns its unresolved lease',
        );
        final joined = reader.read(
          store: store,
          request: saved,
          side: 'survivor',
          fetch: () async {
            fetches++;
            return null;
          },
        );
        release.complete();
        if (lost) {
          await expectLater(joined, throwsFormatException);
          expect(logs.join(), contains('event=add_auto.read.blocked'));
          expect(logs.join(), contains('errorRuntimeType=FormatException'));
          expect(logs.join(), contains('errorCode=temporarily_unavailable'));
        } else {
          await joined;
        }
        expect(fetches, 1);
      } finally {
        if (!release.isCompleted) release.complete();
        // Original read errors remain observed even when the assertion fails.
        await reading;
      }
    });
  }

  test(
    'idle survivor yields to a held owner read without delaying commit',
    () async {
      final saved = await request();
      final entered = Completer<void>(), release = Completer<void>();
      var fetches = 0, idleFinished = false;
      final owner = reader.read(
        store: store,
        request: saved,
        side: 'owner',
        fetch: () async {
          fetches++;
          entered.complete();
          await release.future;
          return null;
        },
      );
      await entered.future;
      final survivor = reader
          .read(
            store: store,
            request: saved,
            side: 'survivor',
            idle: true,
            fetch: () async {
              fetches++;
              return null;
            },
          )
          .then((result) {
            idleFinished = true;
            return result;
          });
      try {
        await Future<void>.delayed(Duration.zero);
        expect(
          idleFinished,
          isTrue,
          reason: 'the runtime tick must release commit',
        );
        expect(await survivor, isNull);
        expect(fetches, 1);
        elapsed = 100000;
        expect(
          await request(),
          saved,
          reason: 'the owner retains the exact lease',
        );
        expect((await store.readSnapshot())['addAuto']['statusReads'], 1);
        expect(logs.join(), contains('event=add_auto.read.degraded'));
        expect(logs.join(), contains('errorRuntimeType=FormatException'));
        expect(logs.join(), contains('errorCode=work_busy'));
      } finally {
        release.complete();
        await Future.wait([owner, survivor]);
      }
    },
  );

  test(
    'slow first admission starts renewal wait after pending response',
    () async {
      final first = await request();
      final gate = Completer<void>(), entered = Completer<void>();
      final fetching = reader.read(
        store: store,
        request: first,
        side: 'owner',
        fetch: () async {
          entered.complete();
          await gate.future;
          return null;
        },
      );
      await entered.future;
      elapsed = 100000;
      expect(
        await request(),
        first,
        reason: 'in-flight request retains the only slot',
      );
      gate.complete();
      await fetching;
      elapsed = 160999;
      expect(await request(), first);
      elapsed = 161000;
      expect(
        (await request())['body']['request_id'],
        isNot(first['body']['request_id']),
      );
      expect(logs.join(), contains('errorCode=idle_timeout'));
    },
  );

  test(
    'pending retrieval stops before TTL so the old ID cannot re-admit work',
    () async {
      final first = await request();
      var fetches = 0;
      Future<void> read(Map<String, dynamic> signed) async {
        await reader.read(
          store: store,
          request: signed,
          side: 'owner',
          fetch: () async {
            fetches++;
            return null;
          },
        );
      }

      await read(first);
      elapsed = 44999;
      await read(first);
      expect(fetches, 2);
      elapsed = 45000;
      await read(first);
      expect(fetches, 2);
      elapsed = 60000;
      expect(await request(), first);
      await read(first);
      expect(fetches, 2);
      elapsed = 61000;
      final next = await request();
      expect(next['body']['request_id'], isNot(first['body']['request_id']));
      await read(next);
      expect(fetches, 3);
      expect(logs.join(), contains('errorCode=idle_timeout'));
    },
  );

  for (final jump in [-120000, 120000]) {
    test('clock divergence withdraws old-ID polling, jump=$jump', () async {
      final first = await request();
      await store.transaction((s) async {
        s['r7EvidenceReads'][endpoint]['wallSample'] = wallBase + jump;
      });
      var fetches = 0;
      await reader.read(
        store: store,
        request: first,
        side: 'owner',
        fetch: () async {
          fetches++;
          return null;
        },
      );
      expect(fetches, 0);
      expect(await request(), first, reason: 'no early lease renewal');
      elapsed = 65000;
      expect(
        (await request())['body']['request_id'],
        isNot(first['body']['request_id']),
      );
      expect(logs.join(), contains('errorCode=idle_timeout'));
    });
  }

  test(
    'another group defers observation without submitting a competing read',
    () async {
      final first = await request();
      final other = await request(target: 'ff' * 16);
      var fetches = 0;
      expect(
        await reader.read(
          store: store,
          request: other,
          side: 'owner',
          fetch: () async {
            fetches++;
            return null;
          },
        ),
        isNull,
      );
      expect(fetches, 0);
      expect(await request(), first);
      expect(logs.join(), contains('errorCode=work_busy'));
    },
  );

  test(
    'request renewal and consumer changes never refund the shared allowance',
    () async {
      var fetches = 0;
      for (var i = 0; i < 35; i++) {
        final saved = await request();
        await reader.read(
          store: store,
          request: saved,
          side: i.isEven ? 'owner' : 'survivor',
          fetch: () async {
            fetches++;
            return null;
          },
        );
        elapsed += 65000;
      }
      expect(fetches, 30);
      expect((await store.readSnapshot())['addAuto']['statusReads'], 30);
      expect(logs.join(), contains('status_budget_exhausted'));
    },
  );

  test(
    'live observation preserves six reads for expiry and cancellation',
    () async {
      var fetches = 0;
      final saved = await request();
      Future<void> read(int reserve) async {
        await reader.read(
          store: store,
          request: saved,
          side: 'owner',
          reserve: reserve,
          fetch: () async {
            fetches++;
            return null;
          },
        );
      }

      for (var i = 0; i < 30; i++) {
        await read(6);
      }
      expect(fetches, 24);
      for (var i = 0; i < 10; i++) {
        await read(0);
      }
      expect(fetches, 30);
      expect(logs.join(), contains('status_read_reserved'));
    },
  );
}
