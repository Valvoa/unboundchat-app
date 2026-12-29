// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:collection';
import 'dart:io';
import 'dart:async';
import 'dart:typed_data';
import 'package:dio/dio.dart';
import 'package:unboundchat/features/e2e/application/add_code_controller.dart';
import 'package:unboundchat/services/e2e/trusted_add_auto_joiner.dart';
import 'package:unboundchat/services/e2e/trusted_add_auto_relay.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/e2e/protocol/trusted_add_auto_terminal.dart';
import 'package:unboundchat/services/e2e/protocol/trusted_add_auto.dart';
import 'package:unboundchat/services/e2e/trusted_add_auto_session.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final v = protocolMap(
    jsonDecode(
      File(
        'protocol/vectors/trusted-add-auto-v1-r7-adapter.json',
      ).readAsStringSync(),
    )['group_terminal'],
  );
  Map<String, dynamic> copy(dynamic x) =>
      protocolMap(jsonDecode(jsonEncode(x)));
  late SecureProtocolStore store;
  late List<String> logs;
  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    await SecureProtocolStore.wipeIdentity(
      const LocalDataIdentity.guest(),
      const FlutterSecureStorage(),
    );
    store = SecureProtocolStore(
      identity: const LocalDataIdentity.guest(),
      binding: 'gw-terminal',
      requireCurrent: () {},
    );
    logs = [];
    AppLogger.instance.installSessionSink(logs.add);
    await store.transaction(
      (s) async => s['addAuto'] = {
        'group': v['ticket']['group_id'],
        'generation': 1,
        'intent': 1,
        'owner': false,
        'state': 'selected',
        'statusReads': 0,
        'ticketReads': 30,
        'packetDisposition': 'unresolved',
        'terminalAnchor': v['anchor'],
        'issued': v['ticket']['issued'],
        'expires': v['ticket']['expires'],
        'ticket': v['ticket'],
        'packet': v['anchor']['packet'],
      },
    );
  });
  tearDown(AppLogger.instance.clearSessionSink);
  TrustedAddAutoSession session() => TrustedAddAutoSession(
    store: store,
    owner: false,
    now: () => v['ticket']['issued'],
    sign: (_) async => throw StateError('no signer after erasure'),
  );
  for (final raw in v['scenarios']) {
    final scenario = protocolMap(raw);
    test(
      '${scenario['state']} verifies exact bytes after erasure and commits an immutable terminal',
      () async {
        final result = copy(scenario['response']['value']);
        expect(
          await TrustedAddAutoTerminal.verify(result, copy(v['anchor'])),
          scenario['notice']['value'],
        );
        await store.transaction((s) async {
          s['addAuto'].remove('ticket');
          s['addAuto'].remove('packet');
        });
        await session().groupTerminal(result, 1);
        final op = (await store.readSnapshot())['addAuto'];
        expect(op['state'], scenario['state']);
        expect(op['reason'], scenario['notice']['value']['body']['reason']);
        expect(op['terminalErasurePending'], true);
        expect(op['ticket'], isNull);
        await session().groupTerminal(result, 1);
        expect((await store.readSnapshot())['addAuto'], op);
        expect(
          logs.join(),
          contains(
            scenario['state'] == 'cancelled'
                ? 'add_auto.ticket.cancelled'
                : 'add_auto.ticket.ok',
          ),
        );
        expect(logs.join(), contains('phase=terminal_observed'));
        expect(logs.join(), isNot(contains(v['ticket']['ticket_key'])));
      },
    );
  }
  for (final disposition in ['admitted', 'reserved', 'refused', 'committed']) {
    test(
      'known $disposition cannot project group evidence or erase its packet keys',
      () async {
        await store.transaction(
          (s) async => s['addAuto']['packetDisposition'] = disposition,
        );
        await expectLater(
          session().groupTerminal(
            copy(v['scenarios'][0]['response']['value']),
            1,
          ),
          throwsFormatException,
        );
        final op = (await store.readSnapshot())['addAuto'];
        expect(op['state'], 'selected');
        expect(op['ticket'], v['ticket']);
        expect(logs.join(), contains('add_auto.read.blocked'));
        expect(logs.join(), contains('errorCode=packet_outcome_exists'));
      },
    );
  }
  for (final fault in [
    'group',
    'signature',
    'window',
    'packet',
    'policy',
    'generation',
  ]) {
    test('rejects $fault and diagnoses without terminal projection', () async {
      final result = copy(v['scenarios'][0]['response']['value']);
      switch (fault) {
        case 'group':
          result['notice']['body']['group_id'] = 'aa' * 16;
        case 'signature':
          result['notice']['signature'] = '00' * 64;
        case 'window':
          result['notice']['body']['expires'] -= 1;
        case 'packet':
          result['packet_hash'] = '00' * 32;
        case 'policy':
          result['notice']['body'].remove('disposition');
      }
      await expectLater(
        session().groupTerminal(result, fault == 'generation' ? 4 : 1),
        throwsFormatException,
      );
      expect((await store.readSnapshot())['addAuto']['state'], 'selected');
      expect(logs.join(), contains('add_auto.read.blocked'));
    });
  }
  final packetVectors = protocolMap(
    jsonDecode(
      File(
        'protocol/vectors/trusted-add-auto-v1-r7-adapter.json',
      ).readAsStringSync(),
    )['packet_terminal'],
  );
  for (final scenario in [
    ...v['scenarios'],
    for (final item in packetVectors['results'])
      {
        'packetTerminal': true,
        'state': item['value']['body']['state'],
        'now': item['value']['body']['state'] == 'expired'
            ? v['ticket']['expires']
            : v['ticket']['issued'],
        'notice': {'value': item['value']},
      },
  ]) {
    for (final rejected in [false, true]) {
      test(
        'flow packet=${scenario['packetTerminal'] == true} ${scenario['state']}, rejected=$rejected: public read after crash before erasure, terminal projection survives restart',
        () async {
          final local = SecureProtocolStore(
            identity: const LocalDataIdentity.guest(),
            binding: 'gw-local-terminal',
            requireCurrent: () {},
          );
          final keys = BindingKeys(store.related(ProtocolRecord.authority));
          await keys.create();
          if (rejected) await session().reject(1);
          // A process died after saving its irreversible erasure journal, before
          // retiring the separately persisted provisional authority record.
          await store.transaction(
            (s) async => s['addAuto']['terminalErasurePending'] = true,
          );
          await local.transaction(
            (s) async => s['r7Joining'] = {
              'group': v['ticket']['group_id'],
              'keyBinding': 'gw-terminal',
              'ticket': v['ticket'],
              'rejection': rejected ? 'user_cancelled' : null,
              'terminal': false,
            },
          );
          if (rejected) {
            FlutterSecureStorage.setMockInitialValues(
              _ErasureFailureValues(
                await const FlutterSecureStorage().readAll(),
              ),
            );
          }
          final remote = _TerminalRemote(copy(scenario['notice']['value']));
          final relay = TrustedAddAutoRelay(
            origin: Uri.parse(v['ticket']['origin']),
            enabled: false,
            dio: Dio()..httpClientAdapter = remote,
          );
          TrustedAddAutoJoiner joiner() => TrustedAddAutoJoiner(
            local: local,
            storeFor: (_) => store,
            keysFor: (_) => keys,
            relay: relay,
            connect: (_, _) async => throw StateError('terminal cannot pair'),
            install: (_, _, _) async =>
                throw StateError('terminal cannot install'),
            removeRevokedBinding: (_) async =>
                throw StateError('no membership'),
            now: () => scenario['now'],
            automatic: false,
          );
          final first = joiner();
          await first.start();
          expect(first.view.phase, AddCodePhase.cancelled);
          expect(first.view.isTerminal, true);
          expect(first.view.outcome, AddCodeOutcome.refused);
          expect(
            first.view.endReason,
            scenario['state'] == 'expired'
                ? AddCodeEndReason.ownerExpired
                : AddCodeEndReason.peerEnded,
          );
          if (rejected) {
            expect(
              (await store.readSnapshot())['addAuto']['terminalErasurePending'],
              true,
            );
            expect(logs.join(), contains('add_auto.cleanup.blocked'));
            expect(logs.join(), contains('errorCode=local_store_failed'));
            await first.check();
            expect(first.view.isTerminal, true);
          }
          expect(
            (await keys.store.readRecord()).state,
            ProtocolRecordState.retired,
          );
          var saved = (await store.readSnapshot())['addAuto'];
          expect(saved['terminalErasurePending'], false);
          expect(
            scenario['packetTerminal'] == true
                ? saved['groupTerminal']
                : saved['groupTerminal']['notice'],
            scenario['notice']['value'],
          );
          expect(saved['ticket'], isNull);
          expect(saved['packet'], isNull);
          expect((await local.readSnapshot())['r7Joining']['ticket'], isNull);
          expect(remote.reads, 1);
          await first.close();
          final restored = joiner();
          await restored.start();
          expect(restored.view.isTerminal, true);
          expect(restored.view.phase, AddCodePhase.cancelled);
          expect(restored.view.outcome, AddCodeOutcome.refused);
          expect(remote.reads, 1);
          saved = (await store.readSnapshot())['addAuto'];
          expect(saved['state'], scenario['state']);
          expect(saved['intent'], isNull);
          expect(logs.join(), contains('add_auto.cleanup.ok'));
          await session().reject(saved['generation']);
          await restored.check();
          expect(
            restored.view.endReason,
            scenario['state'] == 'expired'
                ? AddCodeEndReason.ownerExpired
                : AddCodeEndReason.peerEnded,
          );
          await restored.close();
          relay.close();
        },
      );
    }
  }
  test(
    'a pre-rejection callback cannot replace the newer recovery generation',
    () async {
      await session().reject(1);
      await expectLater(
        session().groupTerminal(
          copy(v['scenarios'][0]['response']['value']),
          1,
        ),
        throwsFormatException,
      );
      expect(
        (await store.readSnapshot())['addAuto']['state'],
        'rejection_pending',
      );
      await session().groupTerminal(
        copy(v['scenarios'][0]['response']['value']),
        2,
      );
      expect((await store.readSnapshot())['addAuto']['state'], 'cancelled');
    },
  );
  test(
    'round11 admitted packet proof verifies after rejection and erasure',
    () async {
      final fixture = protocolMap(
        jsonDecode(
          File(
            'protocol/vectors/trusted-add-auto-v1-r7-adapter.json',
          ).readAsStringSync(),
        )['packet_terminal'],
      );
      final result = copy(fixture['results'][0]['value']);
      await store.transaction((s) async {
        s['addAuto']['packetDisposition'] = 'admitted';
        s['addAuto'].remove('ticket');
        s['addAuto'].remove('packet');
      });
      await session().reject(1);
      await session().groupTerminal(result, 2);
      final op = (await store.readSnapshot())['addAuto'];
      expect(op['state'], 'cancelled');
      expect(op['groupTerminal'], result);
      expect(op['terminalErasurePending'], true);
      expect(logs.join(), contains('add_auto.ticket.cancelled'));
      await session().groupTerminal(result, 2);
    },
  );

  test(
    'round11 forged delegate proof stays nonterminal and logs failure',
    () async {
      final fixture = protocolMap(
        jsonDecode(
          File(
            'protocol/vectors/trusted-add-auto-v1-r7-adapter.json',
          ).readAsStringSync(),
        )['packet_terminal'],
      );
      final result = copy(fixture['results'][0]['value']);
      result['signature'] = '01' * 64;
      await expectLater(
        session().groupTerminal(result, 1),
        throwsFormatException,
      );
      expect((await store.readSnapshot())['addAuto']['state'], 'selected');
      expect(logs.join(), contains('add_auto.read.blocked'));
    },
  );
  for (final disposition in ['result', 'refused', 'committed']) {
    test('round11 packet proof cannot replace known $disposition', () async {
      final fixture = protocolMap(
        jsonDecode(
          File(
            'protocol/vectors/trusted-add-auto-v1-r7-adapter.json',
          ).readAsStringSync(),
        )['packet_terminal'],
      );
      await store.transaction((s) async {
        s['addAuto']['packetDisposition'] = disposition;
      });
      await expectLater(
        session().groupTerminal(copy(fixture['results'][0]['value']), 1),
        throwsFormatException,
      );
      final op = (await store.readSnapshot())['addAuto'];
      expect(op['state'], 'selected');
      expect(op['ticket'], isNotNull);
      expect(op['groupTerminal'], isNull);
      expect(logs.join(), contains('event=add_auto.read.blocked'));
      expect(logs.join(), contains('errorCode=packet_outcome_exists'));
    });
  }
}

class _TerminalRemote implements HttpClientAdapter {
  _TerminalRemote(this.notice);
  final Map<String, dynamic> notice;
  int reads = 0;
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? request,
    Future<void>? cancel,
  ) async {
    expect(options.uri.path, '/e2e/v7/add-auto/ticket/terminal');
    reads++;
    final packet = protocolMap(jsonDecode(options.data)['packet']);
    return ResponseBody.fromString(
      canonicalString(
        notice['type'] == 'add_auto_packet_terminal'
            ? notice
            : {
                'type': 'add_auto_ticket_terminal',
                'packet_hash': await TrustedAddAuto.hash(packet),
                'header': packet['header'],
                'notice': notice,
              },
      ),
      200,
    );
  }

  @override
  void close({bool force = false}) {}
}

final class _ErasureFailureValues extends MapBase<String, String> {
  _ErasureFailureValues(this.saved);
  final Map<String, String> saved;
  int failures = 2;
  @override
  String? operator [](Object? key) => saved[key];
  @override
  void operator []=(String key, String value) {
    if (key.endsWith('.authority') &&
        jsonDecode(value)['retired'] == true &&
        failures > 0) {
      failures--;
      throw StateError('synthetic_erasure_failure');
    }
    saved[key] = value;
  }

  @override
  Iterable<String> get keys => saved.keys;
  @override
  String? remove(Object? key) => saved.remove(key);
  @override
  void clear() => saved.clear();
}
