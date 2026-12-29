// SPDX-License-Identifier: MIT
import '../../../support/e2e_controller_fixture.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/e2e/application/devices_controller.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_devices.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_device_port.dart';
import 'package:unboundchat/services/e2e/device_profiles.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final fixture = protocolMap(
    jsonDecode(File('test/fixtures/protocol/e2e-v1.json').readAsStringSync()),
  );
  late SecureProtocolStore state, authority;
  late HermesE2eDevices actions;
  late E2eDevicesController controller;
  late E2eControllerFixture<E2eDevicesController, E2eDevicesState>
  controllerFixture;
  late List<String> logs;
  var requests = 0;
  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    SecureProtocolStore store(ProtocolRecord record) => SecureProtocolStore(
      identity: const LocalDataIdentity.guest(),
      binding: 'gw-vector',
      record: record,
      requireCurrent: () {},
    );
    state = store(ProtocolRecord.state);
    authority = store(ProtocolRecord.authority);
    final device = fixture['list']['body']['devices'][0];
    await authority.transaction(
      (s) async => s.addAll({
        'signing': base64Encode(
          unhex(fixture['keys']['devices'][0]['sign_seed']),
        ),
        'encryption': base64Encode(
          unhex(fixture['keys']['devices'][0]['enc_seed']),
        ),
        'ownerSeed': base64Encode(unhex(fixture['keys']['owner_seed'])),
        'endpoint': device['id'],
        'keyId': device['key_id'],
        'admin': device['admin'],
      }),
    );
    await state.transaction(
      (s) async => pinDeviceList(
        s,
        protocolMap(fixture['list']),
        fixture['list']['body']['owner_key'],
      ),
    );
    requests = 0;
    actions = HermesE2eDevices(
      store: state,
      keys: BindingKeys(authority),
      readLocalProfile: () async =>
          LocalDeviceProfile('PRIVATE LOCAL', 'linux'),
      gateway: () async {
        requests++;
        throw const SocketException('offline');
      },
      commitAndReconnect: (_) async => fail('No commit expected'),
    );
    logs = [];
    AppLogger.instance.installSessionSink(logs.add);
    controllerFixture =
        E2eControllerFixture<E2eDevicesController, E2eDevicesState>(
          () => E2eDevicesController((ref) => actions),
        );
    controller = controllerFixture.notifier;
  });
  tearDown(() async {
    controllerFixture.container.dispose();
    await Future<void>.delayed(Duration.zero);
    AppLogger.instance.clearSessionSink();
  });
  test('non-owner keeps device list but cannot start Add', () async {
    await authority.transaction((s) async => s.remove('ownerSeed'));
    await controller.refresh();
    expect(controller.devices, isNotEmpty);
    expect(controller.canAdd, isFalse);
    expect(controller.addAuthority, E2eAddAuthority.ownerRequired);
    expect(requests, 1);
    expect((await state.readSnapshot())['deviceAdd'], isNull);
    expect(logs.join(), contains('event=api.hermes_add_authority.blocked'));
    expect(logs.join(), contains('errorCode=e2e_owner_required'));
  });
  test('profile connection failure preserves fallback rows and logs', () async {
    await controller.refresh();
    await Future<void>.delayed(Duration.zero);
    expect(controller.unavailable, isFalse);
    expect(
      controller.devices.length,
      fixture['list']['body']['devices'].length,
    );
    expect(
      controller.devices.singleWhere((d) => d.current).name,
      'PRIVATE LOCAL',
    );
    expect(
      controller.devices.where((d) => !d.current).every((d) => d.name == null),
      isTrue,
    );
    expect(logs.join(), contains('api.device_profiles.degraded'));
    expect(logs.join(), contains('stage=connect'));
    expect(logs.join(), contains('errorRuntimeType='));
    expect(logs.join(), contains('errorCode='));
    expect(logs.join(), isNot(contains('PRIVATE LOCAL')));
  });
  test(
    'signed membership and authority publish before an offline gateway opens',
    () async {
      final gateway = Completer<HermesE2eDevicePort>();
      final manager = HermesE2eDevices(
        store: state,
        keys: BindingKeys(authority),
        gateway: () => gateway.future,
        readLocalProfile: () async =>
            LocalDeviceProfile('PRIVATE LOCAL', 'linux'),
        commitAndReconnect: (_) async => fail('No membership mutation'),
      );
      controllerFixture.container.dispose();
      controllerFixture =
          E2eControllerFixture<E2eDevicesController, E2eDevicesState>(
            () => E2eDevicesController((ref) => manager),
          );
      controller = controllerFixture.notifier;
      await controller.refresh();
      expect(controller.devices, hasLength(3));
      expect(controller.busy, isFalse);
      expect(controller.canAdd, isTrue);
      expect(controller.canRevoke, isTrue);
      expect(
        controller.devices
            .where((d) => !d.current)
            .every((d) => d.name == null),
        isTrue,
      );
      final enriched = Completer<void>();
      controllerFixture.listen((_, _) {
        if (controller.devices.any((d) => d.name == 'PRIVATE PEER') &&
            !enriched.isCompleted) {
          enriched.complete();
        }
      });
      gateway.complete(
        _ProfilesPort([
          for (final row in controller.devices.where((d) => !d.current))
            DeviceProfile(id: row.id, name: 'PRIVATE PEER'),
        ]),
      );
      await enriched.future;
      expect(controller.devices, hasLength(3));
      expect(
        controller.devices
            .where((d) => !d.current)
            .every((d) => d.name == 'PRIVATE PEER'),
        isTrue,
      );
      expect(controller.canAdd, isTrue);
      expect(controller.canRevoke, isTrue);
      expect(controller.unavailable, isFalse);
      expect(logs.join(), contains('api.device_profiles.ok stage=refresh'));
      expect(logs.join(), isNot(contains('PRIVATE')));
    },
  );
  test(
    'metadata joins only signed members and cannot override the local name',
    () async {
      final members = fixture['list']['body']['devices'] as List;
      final profiles = _ProfilesPort([
        for (final d in members)
          DeviceProfile(
            id: d['id'] as String,
            name: 'PRIVATE REMOTE',
            platform: 'ios',
          ),
        DeviceProfile(id: 'ff' * 16, name: 'FOREIGN'),
      ]);
      final manager = HermesE2eDevices(
        store: state,
        keys: BindingKeys(authority),
        gateway: () async => profiles,
        readLocalProfile: () async =>
            LocalDeviceProfile('PRIVATE LOCAL', 'linux'),
        commitAndReconnect: (_) async => fail('No membership mutation'),
      );
      await manager.refreshProfiles();
      final rows = await manager.load();
      expect(rows.map((d) => d.id), members.map((d) => d['id']));
      expect(rows.singleWhere((d) => d.current).name, 'PRIVATE LOCAL');
      expect(
        rows.where((d) => !d.current).every((d) => d.name == 'PRIVATE REMOTE'),
        isTrue,
      );
      expect(
        jsonEncode((await state.readSnapshot())['list']),
        isNot(contains('PRIVATE')),
      );
      expect(logs.join(), isNot(contains('PRIVATE')));
      profiles.rows = [];
      await manager.refreshProfiles();
      expect(
        (await manager.load())
            .where((d) => !d.current)
            .every((d) => d.name == 'PRIVATE REMOTE'),
        isTrue,
      );
    },
  );
  test('owner can Add and authority reacts to signer removal', () async {
    await controller.refresh();
    expect(controller.canAdd, isTrue);
    expect(controller.canRevoke, isTrue);
    final changed = controller.actions as E2eTrustedDeviceActions;
    final observed = changed.authorityChanges.first;
    await authority.transaction((s) async => s.remove('ownerSeed'));
    await observed;
    // Join the controller's asynchronous authority read.
    await controller.refreshAuthority();
    expect(controller.canAdd, isFalse);
    expect(controller.canRevoke, isFalse);
    expect(controller.addAuthority, E2eAddAuthority.ownerRequired);
  });
  test('pending Add does not hide verified owner Revoke controls', () async {
    final observed = actions.authorityChanges.first;
    await state.transaction(
      (s) async => s['deviceAdd'] = {'state': 'cancel_pending'},
    );
    await observed;
    await controller.refreshAuthority();
    expect(controller.canAdd, isFalse);
    expect(controller.canRevoke, isTrue);
  });
  test('authority refresh blocks conflicting work', () async {
    await controller.refresh();
    expect(controller.canAdd, isTrue);
    final observed = actions.authorityChanges.first;
    await state.transaction(
      (s) async => s['deviceAdd'] = {'state': 'cancel_pending'},
    );
    await observed;
    await controller.refreshAuthority();
    expect(controller.canAdd, isFalse);
    expect(controller.addAuthority, E2eAddAuthority.busy);
    expect(requests, 1);
    expect(logs.join(), contains('errorCode=e2e_authority_busy'));
  });
  test(
    'late signed list updates device rows without reopening Devices',
    () async {
      await controller.refresh();
      final before = controller.devices.length;
      expect(before, greaterThan(1));
      final revoked = controller.devices.firstWhere((row) => !row.current).id;
      await controller.revoke(revoked);
      expect(controller.result, E2eDeviceChange.unknown);
      final observed = actions.authorityChanges.first;
      final list = protocolMap(jsonDecode(jsonEncode(fixture['list'])));
      list['body']['devices'] = [list['body']['devices'][0]];
      list['signature'] = hex(
        (await BindingKeys(authority).sign([
          ...domain('device-list'),
          ...canonical({'body': list['body'], 'signer': list['signer']}),
        ], owner: true)).bytes,
      );
      await state.transaction((s) async {
        s['list'] = list;
        s['listHash'] = hex(await sha256(canonical(list)));
        s.remove('deviceChange');
        s['membershipConfirmed'] = s['listHash'];
      });
      await observed;
      await controller.refreshAuthority();
      expect(controller.devices, hasLength(1));
      expect(controller.canAdd, isTrue);
      expect(controller.result, E2eDeviceChange.applied);
      expect(controller.unavailable, isFalse);
      expect(logs.join(), contains('state=revoke_reconciled'));
    },
  );
  test('matching ID with changed keys is not verified membership', () async {
    await authority.transaction(
      (s) async => s['signing'] = base64Encode(List.filled(32, 7)),
    );
    await controller.refresh();
    expect(controller.canAdd, isFalse);
    expect(controller.addAuthority, E2eAddAuthority.ownerRequired);
  });
}

class _ProfilesPort
    implements HermesE2eDevicePort, HermesE2eDeviceProfilesPort {
  _ProfilesPort(this.rows);
  List<DeviceProfile> rows;
  @override
  Future<List<DeviceProfile>> loadDeviceProfiles() async => rows;
  @override
  Future<Map<String, dynamic>> request(
    String operation,
    Map<String, dynamic> body,
  ) async => throw StateError('No requests');
  @override
  Future<Map<String, dynamic>> pairOffer(
    String actionId, {
    Map<String, dynamic>? codeRequest,
  }) async => throw StateError('No offers');
}
