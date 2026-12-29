// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/e2e/protocol/trusted_add_auto.dart';
import 'package:unboundchat/services/e2e/trusted_add_auto_session.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final v = jsonDecode(
    File('protocol/vectors/trusted-add-auto-v1-r7.json').readAsStringSync(),
  );
  final a = jsonDecode(
    File(
      'protocol/vectors/trusted-add-auto-v1-r7-adapter.json',
    ).readAsStringSync(),
  );
  Map<String, dynamic> copy(dynamic x) =>
      protocolMap(jsonDecode(jsonEncode(x)));
  late SecureProtocolStore store;
  late List<String> logs;
  var clock = 0;
  var run = 0;
  Future<Signature> sign(List<int> bytes) async {
    final key = await Ed25519().newKeyPairFromSeed(unhex(v['seeds']['device']));
    try {
      return await Ed25519().sign(bytes, keyPair: key);
    } finally {
      key.destroy();
    }
  }

  TrustedAddAutoSession session() => TrustedAddAutoSession(
    store: store,
    sign: sign,
    owner: false,
    now: () => clock,
    deadlineNamespace: 'chain$run',
    nonce: () => v['device_nonce'],
  );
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
    clock = v['now'];
    run++;
    logs = [];
    AppLogger.instance.installSessionSink(logs.add);
    await session().select(copy(v['ticket']), copy(v['device']));
    final op = (await store.readSnapshot())['addAuto'];
    final body = {
      ...copy(a['chain_pagination']['ticket_result']['body']),
      'request_id': op['ticketRequest']['body']['request_id'],
    };
    await session().saveTicketContext({
      'body': body,
      'mac': await TrustedAddAuto.ticketResultMac(
        v['ticket']['ticket_key'],
        body,
      ),
    }, 1);
  });
  test(
    'creation rollback can decode saved ticket context but cannot create a nonce',
    () async {
      final provisional = SecureProtocolStore(
        identity: const LocalDataIdentity.guest(),
        binding: 'gw-recovery',
        requireCurrent: () {},
      );
      final recovery = TrustedAddAutoSession(
        store: provisional,
        sign: sign,
        owner: false,
        now: () => clock,
        deadlineNamespace: 'recovery$run',
      );
      await recovery.select(copy(v['ticket']), copy(v['device']));
      final saved = (await provisional.readSnapshot())['addAuto'];
      final body = {
        ...copy(v['ticket_result']['body']),
        'request_id': saved['ticketRequest']['body']['request_id'],
      };
      await recovery.disableCreation();
      await recovery.saveTicketContext({
        'body': body,
        'mac': await TrustedAddAuto.ticketResultMac(
          v['ticket']['ticket_key'],
          body,
        ),
      }, 1);
      expect(
        (await provisional.readSnapshot())['addAuto']['request'],
        v['request'],
      );
      await expectLater(recovery.chainRequest(1), throwsFormatException);
      expect((await provisional.readSnapshot())['addAuto']['nonce'], isNull);
      expect(logs.join(), contains('errorCode=upgrade_required'));
    },
  );
  tearDown(AppLogger.instance.clearSessionSink);
  test(
    'capability loss before the first chain page still reconciles a terminal',
    () async {
      await session().disableCreation();
      final request = await session().evidenceRequest(1);
      final context = (await store.readSnapshot())['addAuto'];
      final terminal = await TrustedAddAuto.signMessage('terminal-receipt', {
        ...copy(v['terminal']['body']),
        'pair_id': context['pairId'],
        'offer_hash': context['offerHash'],
        'predecessor_epoch': request['body']['predecessor_epoch'],
        'predecessor_hash': request['body']['predecessor_hash'],
        'transcript_hash': null,
        'plans': <Object?>[],
        'state': 'stale',
        'reason': 'stale_epoch',
      }, unhex(v['seeds']['connector']));
      final result = await TrustedAddAuto.signMessage('evidence-result', {
        ...copy(v['evidence_result']['body']),
        'request': request['body'],
        'state': 'noncommitted',
        'terminal': terminal,
        for (final key in [
          'acceptance',
          'approval',
          'start',
          'plan',
          'list',
          'receipt',
          'label',
          'metadata',
          'event',
        ])
          key: null,
      }, unhex(v['seeds']['connector']));
      expect(await session().evidence(result, 1), 'noncommitted');
      final op = (await store.readSnapshot())['addAuto'];
      expect(op['nonce'], isNull);
      expect(op['state'], 'noncommitted');
      expect(op['ticket'], isNull);
      expect(logs.join(), contains('event=add_auto.install.ok'));
    },
  );
  test(
    'rejection during existing-pin lookup never generates a nonce',
    () async {
      final readingPins = Completer<void>();
      final release = Completer<void>();
      var nonces = 0;
      final joiner = TrustedAddAutoSession(
        store: store,
        sign: sign,
        owner: false,
        now: () => clock,
        deadlineNamespace: 'chain$run',
        nonce: () {
          nonces++;
          return v['device_nonce'];
        },
        readPins: (_) async {
          readingPins.complete();
          await release.future;
          return null;
        },
      );
      final saved = (await store.readSnapshot())['addAuto'];
      final completing = joiner.ticketResult(
        copy(saved['result']),
        (a['chain_pagination']['chain'] as List).map(copy).toList(),
        1,
      );
      await readingPins.future;
      store.blockAddAuto();
      final failure = expectLater(completing, throwsFormatException);
      release.complete();
      await failure;
      expect(nonces, 0);
      expect((await store.readSnapshot())['addAuto']['hello'], isNull);
      expect(logs.join(), contains('errorCode=intent_invalidated'));
    },
  );
  Future<Map<String, dynamic>> page(
    Map<String, dynamic> frame, {
    int? count,
  }) async {
    final saved = (await store
        .readSnapshot())['addAuto']['chainRequest']['body'];
    final after = saved['after_epoch'] as int;
    final chain = a['chain_pagination']['chain'] as List;
    final lists = chain.skip(after).take(count ?? 32).toList();
    return {
      ...copy(saved)..remove('device'),
      'lists': lists,
      'more': after + lists.length < chain.length,
      'error': null,
    };
  }

  test(
    'complete paginated chain is durable before nonce, exact request/header ID',
    () async {
      final first = await session().chainRequest(1);
      expect((await store.readSnapshot())['addAuto']['nonce'], isNull);
      expect(
        first['envelope']['header']['id'],
        (await store
            .readSnapshot())['addAuto']['chainRequest']['body']['request_id'],
      );
      expect(await session().chainRequest(1), first);
      final p = await page(first);
      expect(await session().chainPage(p, 1), false);
      expect((await store.readSnapshot())['addAuto']['nonce'], isNull);
      expect(await session().chainPage(p, 1), false);
      final second = await session().chainRequest(1);
      expect(second, isNot(first));
      // Reconnect can replay a known earlier success before the current page.
      expect(await session().chainPage(p, 1), false);
      expect(await session().chainRequest(1), second);
      expect(await session().chainPage(await page(second), 1), true);
      expect(
        (await store.readSnapshot())['addAuto']['nonce'],
        v['device_nonce'],
      );
      expect((await store.readSnapshot())['addAuto']['chain'], hasLength(33));
    },
  );
  test(
    'bad pages block nonce and leave prefix unchanged with diagnostics',
    () async {
      final f = await session().chainRequest(1);
      final good = await page(f);
      for (final change in <void Function(Map<String, dynamic>)>[
        (p) => p['request_id'] = 'aa' * 16,
        (p) => p['group_id'] = 'aa' * 16,
        (p) => p['after_epoch'] = 1,
        (p) => p['lists'] = [],
        (p) => p['lists'].removeAt(0),
        (p) => p['lists'][1]['signature'] = '00' * 64,
        (p) => p['more'] = false,
      ]) {
        final bad = copy(good);
        change(bad);
        await expectLater(session().chainPage(bad, 1), throwsFormatException);
        final op = (await store.readSnapshot())['addAuto'];
        expect(op['nonce'], isNull);
        expect(op['chainPrefix'] ?? [], isEmpty);
      }
      expect(logs.join(), contains('event=add_auto.chain.blocked'));
      expect(logs.join(), isNot(contains(v['code'])));
      expect(logs.join(), isNot(contains(v['label']['body']['name'])));
    },
  );
  test(
    'unknown retry retains exact ID; only authenticated refusal permits fresh ID',
    () async {
      final first = await session().chainRequest(1);
      expect(await session().chainRequest(1), first);
      final refusal = await page(first);
      refusal.addAll({'lists': [], 'more': false, 'error': 'quota_exceeded'});
      expect(await session().chainPage(refusal, 1), false);
      final next = await session().chainRequest(1);
      expect(
        next['envelope']['header']['id'],
        isNot(first['envelope']['header']['id']),
      );
      await expectLater(session().chainPage(refusal, 1), throwsFormatException);
      expect((await store.readSnapshot())['addAuto']['nonce'], isNull);
    },
  );
  test(
    'original expiry, rejection and recovery fence prohibit nonce/proof',
    () async {
      final first = await session().chainRequest(1);
      final p = await page(first);
      await session().disableCreation();
      await expectLater(session().chainPage(p, 1), throwsFormatException);
      await expectLater(session().chainRequest(1), throwsFormatException);
      expect((await store.readSnapshot())['addAuto']['nonce'], isNull);
      expect(logs.join(), contains('errorCode=upgrade_required'));
    },
  );
}
