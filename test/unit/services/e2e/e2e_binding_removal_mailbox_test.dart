// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/e2e/e2e_binding_removal_mailbox.dart';
import 'package:unboundchat/services/e2e/e2e_binding_removal.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_gateway_store.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_mailbox.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

class _Mailbox extends Mock implements HermesMailboxSession {}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const identity = LocalDataIdentity.guest();
  late SecureProtocolStore store;
  late BindingKeys keys;
  late _Mailbox mailbox;
  late Map<String, dynamic> list;
  late List<Map<String, dynamic>> frames;
  late List<String> logs;
  var clock = 1792972800000;

  Future<void> provision({bool owner = true}) async {
    store = SecureProtocolStore(
      identity: identity,
      binding: 'gw-test',
      requireCurrent: () {},
    );
    keys = BindingKeys(
      SecureProtocolStore(
        identity: identity,
        binding: 'gw-test',
        record: ProtocolRecord.authority,
        requireCurrent: () {},
      ),
    );
    final device = await keys.create(owner: owner, admin: true);
    final body = {
      'v': 1,
      'binding': 'gw-test',
      'epoch': 1,
      'previous': '00' * 32,
      'owner_key': await keys.ownerPublicKey() ?? '11' * 32,
      'connector': {...device, 'id': '22' * 16, 'admin': false},
      'devices': [device],
    };
    list = {
      'body': body,
      'signer': 'owner',
      'signature': owner
          ? hex(
              (await keys.sign([
                ...domain('device-list'),
                ...canonical({'body': body, 'signer': 'owner'}),
              ], owner: true)).bytes,
            )
          : '33' * 64,
    };
    await store.transaction((s) async {
      s['mode'] = 'e2e_v1';
      s['list'] = list;
      s['owner'] = body['owner_key'];
    });
  }

  E2eBindingMailboxDeletion deletion({
    Future<HermesMailboxSession> Function()? connect,
    Duration deadline = const Duration(seconds: 1),
  }) => E2eBindingMailboxDeletion(
    store: store,
    keys: keys,
    requireCurrent: () {},
    connect: connect ?? () async => mailbox,
    deadline: deadline,
    now: () => clock,
  );

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    frames = [];
    logs = [];
    AppLogger.instance.installSessionSink(logs.add);
    mailbox = _Mailbox();
    when(() => mailbox.close()).thenAnswer((_) async {});
    when(() => mailbox.send(any())).thenAnswer((call) {
      frames.add(protocolMap(call.positionalArguments.single));
    });
    when(
      () => mailbox.next(),
    ).thenAnswer((_) async => {'type': 'binding_delete_ok'});
    await provision();
  });
  tearDown(AppLogger.instance.clearSessionSink);

  test(
    'sends exactly one owner-signed frame and durably acknowledges it',
    () async {
      expect(await deletion().delete(), isTrue);
      final frame = frames.single;
      exact(frame, ['type', 'body', 'signature']);
      expect(frame['type'], 'binding_delete');
      final proof = protocolMap(frame['body']);
      exact(proof, ['binding', 'epoch', 'list_hash', 'time', 'nonce']);
      expect(proof['binding'], 'gw-test');
      expect(proof['epoch'], 1);
      expect(proof['list_hash'], hex(await sha256(canonical(list))));
      expect(
        await verifySignature(list['body']['owner_key'], [
          ...domain('binding-delete'),
          ...canonical(proof),
        ], frame['signature']),
        isTrue,
      );
      expect(
        await verifySignature((await keys.publicDevice())['sign_key'], [
          ...domain('binding-delete'),
          ...canonical(proof),
        ], frame['signature']),
        isFalse,
      );
      expect(
        (await store.readSnapshot())['pendingMailboxDelete']['acknowledged'],
        isTrue,
      );
      // A crash after acknowledgement but before local erasure sends no second frame.
      expect(await deletion().delete(), isTrue);
      expect(frames, hasLength(1));
      expect(logs.join(), contains('api.e2e_mailbox_delete.ok'));
    },
  );

  test(
    'hosted removal sends one signed delete before erasing local keys',
    () async {
      final pins = HermesE2eGatewayStore(
        identity: identity,
        requireCurrent: () {},
      );
      await pins.paired(
        store,
        url: 'wss://mailbox.example/e2e/v1',
        routing: 'hosted',
      );
      final order = <String>[];
      final removal = E2eBindingRemoval(
        store: pins,
        protocolStoreFor: (_) => store,
        requireCurrent: () {},
        stopBinding: (_) async => order.add('stop'),
        deleteHostedMailbox: (_) async {
          expect(await keys.ownerPublicKey(), list['body']['owner_key']);
          final result = await deletion().delete();
          expect(
            (await store
                .readSnapshot())['pendingMailboxDelete']['acknowledged'],
            isTrue,
          );
          order.add('deleted');
          expect(await keys.ownerPublicKey(), list['body']['owner_key']);
          return result;
        },
        clearPushTarget: (_) async =>
            fail('deleted mailbox already cleared targets'),
        publishRemoval: () async {
          expect(await pins.gateways(), isEmpty);
          await expectLater(keys.ownerPublicKey(), throwsFormatException);
          order.add('local');
        },
      );
      await Future.wait([
        removal.removeHostedBinding('gw-test'),
        removal.removeHostedBinding('gw-test'),
      ]);
      expect(order, ['stop', 'deleted', 'local']);
      final frame = frames.single;
      expect(
        await verifySignature(list['body']['owner_key'], [
          ...domain('binding-delete'),
          ...canonical(frame['body']),
        ], frame['signature']),
        isTrue,
      );
    },
  );

  for (final timeout in [false, true]) {
    test(
      'acknowledged hosted removal retires locally after close timeout=$timeout',
      () async {
        final held = Completer<void>();
        when(() => mailbox.close()).thenAnswer(
          (_) =>
              timeout ? held.future : Future.error(StateError('close-canary')),
        );
        final pins = HermesE2eGatewayStore(
          identity: identity,
          requireCurrent: () {},
        );
        await pins.paired(
          store,
          url: 'wss://mailbox.example/e2e/v1',
          routing: 'hosted',
        );
        var published = false;
        final removal = E2eBindingRemoval(
          store: pins,
          protocolStoreFor: (_) => store,
          requireCurrent: () {},
          stopBinding: (_) async {},
          deleteHostedMailbox: (_) => deletion().delete(),
          clearPushTarget: (_) async =>
              fail('deleted mailbox owns push cleanup'),
          publishRemoval: () async {
            published = true;
          },
        );
        await removal.removeHostedBinding('gw-test');
        expect(published, isTrue);
        expect(await pins.gateways(), isEmpty);
        await expectLater(keys.ownerPublicKey(), throwsFormatException);
        expect(frames, hasLength(1));
        expect(
          logs,
          contains(
            allOf(
              contains('stage=socket_close'),
              contains(
                timeout
                    ? 'api.e2e_mailbox_delete.timed_out'
                    : 'api.e2e_binding_removal.degraded',
              ),
              contains('errorCode=e2e_delete_failed'),
            ),
          ),
        );
        if (timeout) held.complete();
      },
    );
  }

  test(
    'relay failure persists exact proof and owner authority for restart retry',
    () async {
      when(() => mailbox.next()).thenThrow(StateError('private-canary'));
      await expectLater(deletion().delete(), throwsStateError);
      final pending = (await store.readSnapshot())['pendingMailboxDelete'];
      expect(pending['acknowledged'], isFalse);
      expect(await keys.ownerPublicKey(), list['body']['owner_key']);
      expect(logs.join(), contains('api.e2e_mailbox_delete.failed'));
      expect(logs.join(), contains('errorCode=e2e_delete_failed'));
      expect(logs.join(), isNot(contains('private-canary')));
      when(
        () => mailbox.next(),
      ).thenAnswer((_) async => {'type': 'binding_delete_ok'});
      clock += 120000;
      expect(await deletion().delete(), isTrue);
      expect(frames, hasLength(2));
      expect(
        frames.last,
        frames.first,
        reason: 'recover lost acknowledgement with exact proof',
      );
    },
  );

  test(
    'non-owner removes only locally without connecting or persisting proof',
    () async {
      FlutterSecureStorage.setMockInitialValues({});
      await provision(owner: false);
      expect(
        await deletion(
          connect: () async => fail('non-owner connected'),
        ).delete(),
        isFalse,
      );
      expect(
        (await store.readSnapshot()).containsKey('pendingMailboxDelete'),
        isFalse,
      );
      expect(frames, isEmpty);
      expect(logs.join(), contains('owner=false'));
    },
  );

  test(
    'timeout retains proof and closes an eventually connected socket without sending',
    () async {
      final opening = Completer<HermesMailboxSession>();
      await expectLater(
        deletion(
          connect: () => opening.future,
          deadline: const Duration(milliseconds: 5),
        ).delete(),
        throwsA(isA<TimeoutException>()),
      );
      expect(
        (await store.readSnapshot())['pendingMailboxDelete']['acknowledged'],
        isFalse,
      );
      expect(logs.join(), contains('api.e2e_mailbox_delete.timed_out'));
      expect(logs.join(), contains('errorCode=e2e_delete_failed'));
      opening.complete(mailbox);
      await pumpEventQueue();
      verify(() => mailbox.close()).called(1);
      expect(frames, isEmpty);
    },
  );

  test(
    'socket cleanup failure logs degradation and preserves acknowledged success',
    () async {
      when(() => mailbox.close()).thenThrow(StateError('close-canary'));
      expect(await deletion().delete(), isTrue);
      expect(logs.join(), contains('stage=socket_close'));
      expect(logs.join(), contains('api.e2e_binding_removal.degraded'));
      expect(logs.join(), contains('errorRuntimeType=StateError'));
      expect(logs.join(), contains('errorCode=e2e_delete_failed'));
      expect(logs.join(), isNot(contains('close-canary')));
      expect(
        (await store.readSnapshot())['pendingMailboxDelete']['acknowledged'],
        isTrue,
      );
      expect(await deletion().delete(), isTrue);
      expect(frames, hasLength(1));
    },
  );

  for (final code in ['delete_expired', 'stale_epoch', 'unknown_operation']) {
    test('explicit $code refusal logs and keeps authority for retry', () async {
      when(
        () => mailbox.next(),
      ).thenAnswer((_) async => {'type': 'error', 'code': code});
      await expectLater(
        deletion().delete(),
        throwsA(isA<E2eMailboxDeleteException>()),
      );
      final snapshot = await store.readSnapshot();
      expect(
        snapshot.containsKey('pendingMailboxDelete'),
        code == 'unknown_operation',
      );
      expect(await keys.ownerPublicKey(), list['body']['owner_key']);
      expect(logs.join(), contains('api.e2e_mailbox_delete.failed'));
      when(
        () => mailbox.next(),
      ).thenAnswer((_) async => {'type': 'binding_delete_ok'});
      expect(await deletion().delete(), isTrue);
      expect(
        canonicalString(frames.last) == canonicalString(frames.first),
        code == 'unknown_operation',
      );
    });
  }
}
