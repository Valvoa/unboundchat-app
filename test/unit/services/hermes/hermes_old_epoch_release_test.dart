// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_gateway.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_mailbox.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_transport.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

const _scope = {
  'deviceId': '11111111-1111-4111-8111-111111111111',
  'deviceGeneration': '22222222-2222-4222-8222-222222222222',
  'capabilityRevision': 1,
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final vectors = protocolMap(
    jsonDecode(File('test/fixtures/protocol/e2e-v1.json').readAsStringSync()),
  );
  late _Fixture f;
  late List<String> logs;
  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    logs = [];
    AppLogger.instance.installSessionSink(logs.add);
    f = await _Fixture.create(vectors);
  });
  tearDown(() async {
    await f.actor.close();
    AppLogger.instance.clearSessionSink();
  });

  test(
    'rotation releases retired copies only after durable reconciliation',
    () async {
      await f.actor.poll();
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(f.backend.oldCopies, hasLength(65));
      expect(f.backend.background, isEmpty);
      await f.reply('conversations_result', {
        ..._scope,
        'topologyRevision': 1,
        'conversations': [],
        'nextAfter': 100,
      });
      await f.reply('events_result', {
        'deviceGeneration': _scope['deviceGeneration'],
        'kind': 'empty',
        'events': [],
        'nextCursor': 0,
      });
      await f.actor.poll();
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(
        f.backend.background,
        isEmpty,
        reason: 'Partial snapshot is not completion',
      );
      await f.reconcile();
      final before = await f.store.readSnapshot();
      final applied = List.of(f.applied);
      await _until(() => f.backend.closed == 1);
      expect(f.backend.oldCopies, hasLength(33));
      expect(f.backend.erases, [32]);
      await f.cycle(2);
      expect(f.backend.oldCopies, hasLength(1));
      await f.cycle(3);
      expect(f.backend.oldCopies, isEmpty);
      expect(f.backend.erases, [32, 64, 65]);
      final after = await f.store.readSnapshot();
      for (final key in [
        'streams',
        'acked',
        'ackReceipts',
        'pendingAck',
        'sendThrough',
      ]) {
        expect(after[key], before[key], reason: '$key is not storage progress');
      }
      expect(f.applied, applied, reason: 'No retired payload reaches apply');
      expect(after['oldEpochRelease']['epoch'], 2);
      await f.actor.poll();
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(f.backend.background, hasLength(3));
      expect(logs.join(), contains('event=sync.old_epoch_release.started'));
      expect(logs.join(), contains('event=sync.old_epoch_release.ok'));
      expect(logs.join(), isNot(contains('private-old-content-canary')));
    },
  );

  test(
    'restart retries the exact journaled erase after a lost reply',
    () async {
      f.backend.loseEraseReply = true;
      await f.reconcile();
      await _until(() => f.backend.closed == 1);
      final interrupted = await f.store.readSnapshot();
      expect(interrupted['oldEpochRelease']['pendingThrough'], 32);
      expect(f.backend.oldCopies, hasLength(33));
      expect(logs.join(), contains('event=sync.old_epoch_release.failed'));
      expect(logs.join(), contains('errorCode=async_read_failed'));
      await f.actor.close();
      f.reopen();
      await f.cycle(2);
      expect(f.backend.erases, [32, 32]);
      expect(f.backend.oldCopies, hasLength(33));
      expect(f.backend.background.last.sent.first['type'], 'erase');
      await f.cycle(3);
      await f.cycle(4);
      expect(f.backend.oldCopies, isEmpty);
      final resumed = await f.store.readSnapshot();
      expect(resumed['streams'], interrupted['streams']);
      expect(resumed['oldEpochRelease']['epoch'], 2);
    },
  );

  for (final unavailable in [false, true]) {
    test(
      'expired stream or unavailable indexes do not fabricate a cursor ($unavailable)',
      () async {
        f.backend.oldCopies.clear();
        f.backend.emptyHasMore = unavailable;
        await f.reconcile();
        await _until(() => f.backend.closed == 1);
        expect(f.backend.erases, isEmpty);
        final state = await f.store.readSnapshot();
        expect(state['oldEpochRelease']?['epoch'] ?? 1, unavailable ? 1 : 2);
        expect(
          logs.join(),
          contains(
            unavailable
                ? 'event=sync.old_epoch_release.failed'
                : 'event=sync.old_epoch_release.ok',
          ),
        );
        if (unavailable) {
          expect(logs.join(), contains('errorRuntimeType=FormatException'));
          expect(logs.join(), contains('errorCode=async_read_failed'));
        }
      },
    );
  }

  test(
    'foreground current epoch progresses while retired fetch is blocked',
    () async {
      f.backend.hold = Completer<void>();
      await f.reconcile();
      await _until(() => f.backend.background.isNotEmpty);
      final before = f.applied.length;
      await f.reply('live', {'type': 'private-current-traffic'});
      await f.actor.poll().timeout(const Duration(seconds: 1));
      expect(f.applied.length, before + 1);
      expect(f.backend.closed, 0);
      expect(f.backend.oldCopies, hasLength(65));
      f.backend.hold!.complete();
      await _until(() => f.backend.closed == 1);
      expect(f.backend.oldCopies, hasLength(33));
    },
  );

  test(
    'sparse expired copies use observed storage cursors without receipts',
    () async {
      f.backend.oldCopies.removeRange(0, 64);
      await f.reconcile();
      await _until(() => f.backend.closed == 1);
      expect(f.backend.erases, [65]);
      expect(f.backend.oldCopies, isEmpty);
      expect(
        (await f.store.readSnapshot())['streams'][f.sender.endpoint]['through'],
        2,
      );
      expect(f.applied, ['conversations_result', 'events_result']);
    },
  );

  test(
    'a retired fetch deadline is unknown and leaves its checkpoint unchanged',
    () async {
      f.backend.hold = Completer<void>();
      await f.reconcile();
      await _until(() => f.backend.background.isNotEmpty);
      await Future<void>.delayed(const Duration(milliseconds: 5100));
      await _until(() => f.backend.closed == 1);
      expect(f.backend.erases, isEmpty);
      expect((await f.store.readSnapshot())['oldEpochRelease'], isNull);
      expect(logs.join(), contains('event=sync.old_epoch_release.timed_out'));
      expect(logs.join(), contains('errorCode=provider_timeout'));
      f.backend.hold!.complete();
    },
  );

  test(
    'closing an actor while fetching cannot write or erase afterward',
    () async {
      f.backend.hold = Completer<void>();
      await f.reconcile();
      await _until(() => f.backend.background.isNotEmpty);
      await f.actor.close();
      f.backend.hold!.complete();
      await _until(() => f.backend.closed == 1);
      expect(f.backend.erases, isEmpty);
      expect((await f.store.readSnapshot())['oldEpochRelease'], isNull);
      expect(logs.join(), contains('event=sync.old_epoch_release.failed'));
    },
  );

  test(
    'completed explicit snapshot and history pagination unlock release',
    () async {
      f.backend.onPublish = (wire) async {
        final request = await f.sender.receive(wire);
        if (request == null || request['kind'] == 'delivery_ack') return;
        final operation = request['operation'] as String;
        final after = request['body']['query']['after'] as int;
        await f.reply(
          '${operation}_result',
          operation == 'conversations'
              ? {
                  ..._scope,
                  'topologyRevision': 7,
                  'conversations': [],
                  'nextAfter': after == 0 ? 100 : null,
                }
              : {
                  'deviceGeneration': _scope['deviceGeneration'],
                  'kind': 'empty',
                  'events': [],
                  'nextCursor': after,
                },
          requestId: request['request_id'] as String,
        );
      };
      // A terminal page fetched without its predecessor does not reconcile a snapshot.
      await f.actor.request('conversations', {
        'query': {..._scope, 'after': 100},
      });
      await f.actor.request('events', {
        'query': {..._scope, 'after': 0},
      });
      await f.actor.poll();
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(f.backend.background, isEmpty);
      await f.actor.request('conversations', {
        'query': {..._scope, 'after': 0},
      });
      await f.actor.request('conversations', {
        'query': {..._scope, 'after': 100},
      });
      await f.actor.request('events', {
        'query': {..._scope, 'after': 0},
      });
      await f.cycle(1);
      expect(f.backend.erases, [32]);
    },
  );

  test('scope revision changes require fresh reconciliation', () async {
    await f.reconcile();
    await _until(() => f.backend.closed == 1);
    await f.store.transaction((s) async {
      s['appScope'] = {..._scope, 'capabilityRevision': 2};
    });
    await f.actor.poll();
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(f.backend.background, hasLength(1));
    await f.reply('conversations_result', {
      ..._scope,
      'capabilityRevision': 2,
      'topologyRevision': 1,
      'conversations': [],
      'nextAfter': null,
    });
    await f.reply('events_result', {
      'deviceGeneration': _scope['deviceGeneration'],
      'kind': 'empty',
      'events': [],
      'nextCursor': 0,
    });
    await f.cycle(2);
    expect(f.backend.erases, [32, 64]);
  });

  for (final epoch in [1, 2]) {
    test(
      'only current recovery quarantine can block release (epoch=$epoch)',
      () async {
        await f.store.transaction((s) async {
          s['quarantinedEvents'] = [
            {'epoch': epoch, 'blocksRecovery': true},
          ];
        });
        await f.reconcile();
        if (epoch == 1) {
          await _until(() => f.backend.closed == 1);
          expect(f.backend.erases, [32]);
        } else {
          await Future<void>.delayed(const Duration(milliseconds: 10));
          expect(f.backend.background, isEmpty);
        }
      },
    );
  }

  test(
    'malformed retired batch is logged without erasing or admitting',
    () async {
      f.backend.oldCopies.first['header']['epoch'] = 2;
      await f.reconcile();
      await _until(() => f.backend.closed == 1);
      expect(f.backend.erases, isEmpty);
      expect(f.backend.oldCopies, hasLength(65));
      expect(logs.join(), contains('event=sync.old_epoch_release.failed'));
      expect(logs.join(), contains('reason=invalid_shape'));
      expect(logs.join(), contains('errorCode=async_read_failed'));
    },
  );

  for (final code in ['replay_rejected', 'private-old-content-canary']) {
    test(
      'erase refusal keeps the journal and sanitizes relay code ($code)',
      () async {
        f.backend.eraseError = code;
        await f.reconcile();
        await _until(() => f.backend.closed == 1);
        expect(f.backend.oldCopies, hasLength(65));
        expect(
          (await f.store.readSnapshot())['oldEpochRelease']['pendingThrough'],
          32,
        );
        expect(logs.join(), contains('event=sync.old_epoch_release.failed'));
        expect(logs.join(), contains('errorCode=async_read_failed'));
        expect(
          logs.join(),
          contains(
            'reason=${code == 'replay_rejected' ? code : 'mailbox_unavailable'}',
          ),
        );
        expect(logs.join(), isNot(contains('private-old-content-canary')));
      },
    );
  }

  test(
    'connection failure is started and diagnosed without touching foreground',
    () async {
      f.backend.connectError = true;
      await f.reconcile();
      await _until(
        () =>
            logs.any((l) => l.contains('event=sync.old_epoch_release.failed')),
      );
      expect(logs.join(), contains('event=sync.old_epoch_release.started'));
      expect(logs.join(), contains('reason=mailbox_unavailable'));
      expect(f.backend.oldCopies, hasLength(65));
      await f.reply('live', {'type': 'current-traffic'});
      await f.actor.poll();
      expect(f.applied.last, 'live');
    },
  );

  test('failed repository apply never authorizes old epoch release', () async {
    f.failApply = true;
    await expectLater(f.reconcile(), throwsStateError);
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(f.backend.background, isEmpty);
    expect((await f.store.readSnapshot())['epochReconciliation'], isNull);
    expect(logs.join(), contains('stage=gateway_serial'));
  });

  test(
    'new rotation invalidates reconciliation without resetting release journal',
    () async {
      await f.reconcile();
      await _until(() => f.backend.closed == 1);
      final before = await f.store.readSnapshot();
      await f.store.transaction((s) async {
        // Exercise the actual verified pin transition again from its predecessor.
        s['list'] = vectors['list'];
        s['listHash'] = hex(await sha256(canonical(vectors['list'])));
        s['streams'] = <String, dynamic>{};
        await pinDeviceList(
          s,
          protocolMap(vectors['newEpoch']['list']),
          vectors['list']['body']['owner_key'] as String,
        );
      });
      final after = await f.store.readSnapshot();
      expect(after['epochReconciliation'], isNull);
      expect(after['oldEpochRelease'], before['oldEpochRelease']);
      expect(f.store.oldEpochReleaseReady(after), isFalse);
    },
  );
}

Future<void> _until(bool Function() predicate) async {
  for (var i = 0; i < 1000 && !predicate(); i++) {
    await Future<void>.delayed(const Duration(milliseconds: 1));
  }
  expect(predicate(), isTrue, reason: 'Background cycle must complete');
}

class _Fixture {
  _Fixture(this.store, this.receiver, this.sender, this.backend);
  final SecureProtocolStore store;
  final ProtocolClient receiver, sender;
  final _Backend backend;
  late HermesE2eGateway actor;
  final applied = <String>[];
  bool failApply = false;

  static Future<_Fixture> create(Map<String, dynamic> v) async {
    final initial = protocolMap(v['list']);
    final next = protocolMap(v['newEpoch']['list']);
    final device = v['keys']['devices'][0];
    SecureProtocolStore store(String user) => SecureProtocolStore(
      identity: LocalDataIdentity.authenticated(user),
      binding: 'gw-vector',
      requireCurrent: () {},
    );
    Future<ProtocolClient> client(bool connector, bool rotated) async {
      final id = connector ? initial['body']['connector']['id'] : device['id'];
      final pair = await Ed25519().newKeyPairFromSeed(
        unhex(
          connector
              ? v['keys']['connector_sign_seed'] as String
              : device['sign_seed'] as String,
        ),
      );
      final seed = connector
          ? List<int>.filled(32, 31)
          : unhex(
              (v['newEpoch']['seeds'] as List).singleWhere(
                    (d) => d['id'] == id,
                  )['seed']
                  as String,
            );
      return ProtocolClient(
        store: store(connector ? 'sender' : 'receiver'),
        endpoint: id as String,
        recipientKey: await HpkeRecipient.fromSeed(
          rotated
              ? seed
              : unhex(
                  connector
                      ? v['keys']['connector_enc_seed'] as String
                      : device['enc_seed'] as String,
                ),
        ),
        sign: (bytes) => Ed25519().sign(bytes, keyPair: pair),
        validatePayload: (_, _) {},
      );
    }

    final old = await client(true, false);
    await old.installList(initial, initial['body']['owner_key'] as String);
    final backend = _Backend();
    for (var i = 0; i < 65; i++) {
      backend.oldCopies.add(
        protocolMap(
          parseCanonical(
            await old.queue({
              'kind': 'app_v3',
              'operation': 'live',
              'request_id': hex(randomBytes(16)),
              'scope': null,
              'preview': null,
              'body': {'content': 'private-old-content-canary-$i'},
            }, now: 1),
          ),
        ),
      );
    }
    final sender = await client(true, true);
    await sender.installList(next, initial['body']['owner_key'] as String);
    final receiver = await client(false, true);
    await receiver.installList(initial, initial['body']['owner_key'] as String);
    await receiver.installList(next, initial['body']['owner_key'] as String);
    await receiver.store.transaction((s) async {
      s['appScope'] = _scope;
      s['mailbox'] = {
        'url': 'wss://example.invalid/e2e/v1',
        'routing': 'hosted',
      };
    });
    final f = _Fixture(receiver.store, receiver, sender, backend);
    f.reopen();
    return f;
  }

  void reopen() {
    final session = _Session(backend, false);
    actor = HermesE2eGateway(
      transport: HermesE2eTransport(protocol: receiver, mailbox: session),
      mailbox: session,
      requireCurrent: () {},
      oldEpochConnect:
          ({
            required url,
            required binding,
            required endpoint,
            required sign,
            required epoch,
            required routing,
            pairId,
            now,
          }) async {
            if (backend.connectError) {
              throw const FormatException('mailbox_unavailable');
            }
            final session = _Session(backend, true);
            backend.background.add(session);
            return session;
          },
      apply: (payload) async {
        if (failApply) throw StateError('synthetic_repository_failure');
        applied.add(payload['operation'] as String);
        return null;
      },
    );
  }

  Future<void> reply(
    String operation,
    Map<String, dynamic> body, {
    String? requestId,
  }) async {
    backend.current.add(
      protocolMap(
        parseCanonical(
          await sender.queue({
            'kind': 'app_v3',
            'operation': operation,
            'request_id': requestId ?? hex(randomBytes(16)),
            'scope': null,
            'preview': null,
            'body': body,
          }, now: 1),
        ),
      ),
    );
  }

  Future<void> reconcile() async {
    await reply('conversations_result', {
      ..._scope,
      'topologyRevision': 1,
      'conversations': [],
      'nextAfter': null,
    });
    await reply('events_result', {
      'deviceGeneration': _scope['deviceGeneration'],
      'kind': 'empty',
      'events': [],
      'nextCursor': 0,
    });
    await actor.poll();
  }

  Future<void> cycle(int number) async {
    await actor.poll();
    await _until(() => backend.closed == number);
  }
}

class _Backend {
  final oldCopies = <Map<String, dynamic>>[];
  final current = <Map<String, dynamic>>[];
  final background = <_Session>[];
  final erases = <int>[];
  final published = <String>{};
  int closed = 0, erased = 0;
  String? eraseError;
  bool connectError = false;
  bool loseEraseReply = false, emptyHasMore = false;
  Completer<void>? hold;
  Future<void> Function(List<int>)? onPublish;
}

class _Session implements HermesMailboxSession {
  _Session(this.backend, this.background);
  final _Backend backend;
  final bool background;
  final sent = <Map<String, dynamic>>[];
  final frames = <Map<String, dynamic>>[];
  bool lost = false;
  @override
  void send(Map<String, dynamic> frame) {
    sent.add(frame);
    if (frame['type'] == 'fetch') {
      final source = background ? backend.oldCopies : backend.current;
      final rows = source
          .where((e) => e['header']['seq'] > frame['after'])
          .toList();
      frames.add({
        'type': 'batch',
        'envelopes': rows.take(frame['limit'] as int).toList(),
        'more':
            rows.length > (frame['limit'] as int) ||
            background && backend.emptyHasMore,
      });
    } else if (frame['type'] == 'erase') {
      if (background) {
        if (backend.eraseError != null) {
          frames.add({'type': 'error', 'code': backend.eraseError});
          return;
        }
        final through = frame['through'] as int;
        expect(through, inInclusiveRange(backend.erased, 65));
        backend.erased = through;
        backend.erases.add(through);
        backend.oldCopies.removeWhere((e) => e['header']['seq'] <= through);
        if (backend.loseEraseReply) {
          backend.loseEraseReply = false;
          lost = true;
        }
      }
      frames.add({'type': 'erased'});
    } else {
      throw StateError('Unexpected operation');
    }
  }

  @override
  Future<Map<String, dynamic>> next() async {
    if (background && backend.hold != null) await backend.hold!.future;
    if (lost) throw StateError('synthetic_reply_lost');
    return frames.removeAt(0);
  }

  @override
  Future<void> publish(List<int> envelope) async {
    final id = protocolMap(parseCanonical(envelope))['header']['id'] as String;
    if (backend.published.add(id)) await backend.onPublish?.call(envelope);
  }

  @override
  Future<List<int>?> blob(
    String method,
    String file,
    int index, {
    List<int>? sealed,
  }) => throw UnimplementedError();
  @override
  Future<void> close() async {
    if (background) backend.closed++;
  }
}
