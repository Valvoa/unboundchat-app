// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/e2e/protocol/trusted_add_auto.dart';
import 'package:unboundchat/services/e2e/trusted_add_auto_survivor.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_payload.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_devices.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_device_port.dart';
import 'package:unboundchat/features/e2e/application/devices_controller.dart';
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
  late List<String> logs;
  Map<String, dynamic> plan({bool embedded = true}) => {
    'plan_id': v['start']['body']['plan_id'],
    'clientActionId': 'ab' * 16,
    'next_epoch': v['start']['body']['next_epoch'],
    'previous': v['start']['body']['predecessor_hash'],
    'remove': <dynamic>[],
    'added': copy(v['start']['body']['device']),
    'proposals': <dynamic>[],
    'candidate_hash': null,
    if (embedded) 'add_auto_start': copy(v['start']),
  };
  test('shared membership plans preserve canonical legacy and r7 bytes', () {
    final wire = protocolMap(
      jsonDecode(
        File(
          'protocol/vectors/membership-plan-start-r7.json',
        ).readAsStringSync(),
      ),
    );
    expect(plan(embedded: false), wire['ordinary']);
    expect(plan(), wire['r7']);
    expect(hex(canonical(plan(embedded: false))), wire['ordinary_bytes']);
    expect(hex(canonical(plan())), wire['r7_bytes']);
  });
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
    await store.transaction((s) async {
      await pinDeviceList(
        s,
        copy(v['predecessor']),
        v['predecessor']['body']['owner_key'],
      );
      s['r7AcceptedIdentity'] = {'endpoint': v['requester']};
      s['r7Negotiated'] = {'list_hash': s['listHash']};
    });
    logs = [];
    AppLogger.instance.installSessionSink(logs.add);
  });
  tearDown(AppLogger.instance.clearSessionSink);

  test(
    'ordinary QR plan after r7 acceptance immediately admits ordinary staging',
    () async {
      final p = plan(embedded: false);
      expect(await saveAddAutoSurvivorPlan(store, p, enabled: true), true);
      final state = await store.readSnapshot();
      expect(
        requireAddAutoStaging(store, state, p['plan_id'], enabled: true),
        true,
      );
      expect(state['r7WaitingPlans'], isNull);
      expect(state['r7Survivors'], isNull);
    },
  );
  test(
    'ordinary QR enrollment stages fresh keys and completes after r7 acceptance',
    () async {
      final keys = BindingKeys(store.related(ProtocolRecord.authority));
      final frozen = protocolMap(
        jsonDecode(File('protocol/vectors/e2e-v1.json').readAsStringSync()),
      );
      final members = [
        v['predecessor']['body']['connector'],
        ...v['predecessor']['body']['devices'],
      ];
      Map<String, dynamic> seedFor(dynamic member) => protocolMap(
        [
          {
            'id': members.first['id'],
            'sign_seed': frozen['keys']['connector_sign_seed'],
            'enc_seed': frozen['keys']['connector_enc_seed'],
          },
          ...frozen['keys']['devices'],
        ].singleWhere((seed) => seed['id'] == member['id']),
      );
      final self = members.singleWhere(
        (member) => member['id'] == v['requester'],
      );
      final seed = seedFor(self);
      await keys.store.transaction(
        (s) async => s.addAll({
          'signing': base64Encode(unhex(seed['sign_seed'])),
          'encryption': base64Encode(unhex(seed['enc_seed'])),
          'ownerSeed': base64Encode(unhex(v['seeds']['owner'])),
          'endpoint': self['id'],
          'keyId': self['key_id'],
          'admin': true,
        }),
      );
      final p = plan(embedded: false);
      var proposalsSent = 0;
      final port = _PlanPort((operation, body) async {
        if (operation == 'membership_prepare') {
          p['clientActionId'] = body['clientActionId'];
          return p;
        }
        expect(operation, 'key_proposal');
        proposalsSent++;
        expect((await keys.store.readSnapshot())['staged'], isNotNull);
        final proposals = <Map<String, dynamic>>[protocolMap(body['proposal'])];
        for (final member in members.where(
          (member) => member['id'] != self['id'],
        )) {
          final encryption = await X25519().newKeyPair();
          final proposal = {
            'plan_id': p['plan_id'],
            'binding': store.binding,
            'next_epoch': p['next_epoch'],
            'previous': p['previous'],
            'endpoint_id': member['id'],
            'key_id': hex(randomBytes(16)),
            'enc_key': hex((await encryption.extractPublicKey()).bytes),
          };
          final signing = await Ed25519().newKeyPairFromSeed(
            unhex(seedFor(member)['sign_seed']),
          );
          proposals.add({
            'body': proposal,
            'signature': hex(
              (await Ed25519().sign([
                ...domain('key-proposal'),
                ...canonical(proposal),
              ], keyPair: signing)).bytes,
            ),
          });
        }
        return {...p, 'proposals': proposals};
      });
      final devices = HermesE2eDevices(
        store: store,
        keys: keys,
        gateway: () async => port,
        addAutoEnabled: true,
        commitAndReconnect: (commit) async {
          final next = protocolMap(commit['list']);
          await verifyDeviceList(
            next,
            v['predecessor']['body']['owner_key'],
            copy(v['predecessor']),
          );
          await store.transaction((s) async {
            await pinDeviceList(s, next, s['owner']);
            await keys.activate(next, s['owner']);
            s['membershipConfirmed'] = s['listHash'];
          });
        },
      );
      expect(
        await devices.addCode(
          v['start']['body']['pair_id'],
          protocolMap(p['added']),
          () async {},
        ),
        E2eDeviceChange.applied,
      );
      expect(proposalsSent, 1);
      expect((await store.readSnapshot())['list']['body']['epoch'], 2);
      expect((await keys.store.readSnapshot())['staged'], isNull);
    },
  );
  for (final noticeFirst in [false, true]) {
    test(
      'embedded start saves before staging; notice idempotent before=$noticeFirst',
      () async {
        if (noticeFirst) await saveAddAutoPlanStart(store, copy(v['start']));
        final p = plan();
        expect(await saveAddAutoSurvivorPlan(store, p, enabled: true), true);
        var state = await store.readSnapshot();
        expect(state['r7Survivors'][p['plan_id']]['start'], v['start']);
        expect(state['r7Survivors'][p['plan_id']]['state'], 'staging');
        expect(
          requireAddAutoStaging(store, state, p['plan_id'], enabled: true),
          true,
        );
        await saveAddAutoPlanStart(store, copy(v['start']));
        await saveAddAutoPlanStart(store, copy(v['start']));
        state = await store.readSnapshot();
        expect(state['r7Survivors'][p['plan_id']]['state'], 'staging');
      },
    );
  }
  for (final bad in [
    'signature',
    'plan_id',
    'predecessor',
    'epoch',
    'device',
    'removal',
  ]) {
    test(
      'embedded start refuses $bad before saving or staging with diagnostics',
      () async {
        final p = plan();
        switch (bad) {
          case 'signature':
            p['add_auto_start']['signature'] = '00' * 64;
          case 'plan_id':
            p['plan_id'] = 'cd' * 16;
          case 'predecessor':
            p['previous'] = 'ef' * 32;
          case 'epoch':
            p['next_epoch'] = 3;
          case 'device':
            p['added']['enc_key'] = 'ee' * 32;
          case 'removal':
            p['remove'] = [v['requester']];
        }
        await expectLater(
          saveAddAutoSurvivorPlan(store, p, enabled: true),
          throwsFormatException,
        );
        final state = await store.readSnapshot();
        expect(state['r7Survivors'], isNull);
        expect(state['r7WaitingPlans'], isNull);
        expect(logs.join(), contains('event=add_auto.plan.blocked'));
      },
    );
  }
  for (final field in [
    'binding',
    'predecessor_hash',
    'predecessor_epoch',
    'next_epoch',
  ]) {
    test(
      'connector-signed start with wrong $field is refused atomically',
      () async {
        final p = plan();
        final body = copy(v['start']['body']);
        body[field] = switch (field) {
          'binding' => 'gw-other',
          'predecessor_hash' => 'ef' * 32,
          'predecessor_epoch' => 2,
          _ => 3,
        };
        if (field == 'predecessor_epoch') body['next_epoch'] = 3;
        if (field == 'next_epoch') body['predecessor_epoch'] = 2;
        p['add_auto_start'] = await TrustedAddAuto.signMessage(
          'plan-start',
          body,
          unhex(v['seeds']['connector']),
        );
        await expectLater(
          saveAddAutoSurvivorPlan(store, p, enabled: true),
          throwsFormatException,
        );
        expect((await store.readSnapshot())['r7Survivors'], isNull);
        expect(logs.join(), contains('event=add_auto.plan.blocked'));
      },
    );
  }
  test(
    'payload shape admits signed embedded start but refuses null and r6 gating',
    () {
      final connector = v['predecessor']['body']['connector']['id'] as String;
      void validate(Map<String, dynamic> body, {bool enabled = true}) =>
          validateHermesE2ePayload(
            {
              'kind': 'app_v3',
              'operation': 'membership_plan',
              'request_id': 'aa' * 16,
              'scope': null,
              'body': body,
              'preview': null,
            },
            sender: connector,
            endpoint: v['requester'],
            connector: connector,
            binding: store.binding,
            addAutoEnabled: enabled,
          );
      validate(plan());
      expect(
        () => validate({...plan(), 'add_auto_start': null}),
        throwsFormatException,
      );
      expect(() => validate(plan(), enabled: false), throwsFormatException);
      validate(plan(embedded: false), enabled: false);
    },
  );
}

final class _PlanPort implements HermesE2eDevicePort {
  _PlanPort(this.send);
  final Future<Map<String, dynamic>> Function(String, Map<String, dynamic>)
  send;
  @override
  Future<Map<String, dynamic>> request(
    String operation,
    Map<String, dynamic> body,
  ) => send(operation, body);
  @override
  Future<Map<String, dynamic>> pairOffer(
    String actionId, {
    Map<String, dynamic>? codeRequest,
  }) => throw UnimplementedError();
}
