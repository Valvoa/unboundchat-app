// SPDX-License-Identifier: MIT
import '../../../support/e2e_controller_fixture.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/e2e/application/devices_controller.dart';
import 'package:unboundchat/features/e2e/presentation/devices_screen.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/e2e/device_profiles.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_device_port.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_devices.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late SecureProtocolStore store;
  late BindingKeys keys;
  late _Profiles port;
  late List<String> logs;
  final vectors = protocolMap(
    jsonDecode(
      File('protocol/vectors/trusted-add-code-v1.json').readAsStringSync(),
    ),
  );
  final peer = vectors['predecessor']['body']['devices'][0]['id'] as String;
  final added = DateTime(2026, 4, 12);
  final seen = DateTime(2026, 11, 4, 18, 40);

  HermesE2eDevices manager({
    Future<LocalDeviceProfile> Function()? readLocal,
  }) => HermesE2eDevices(
    store: store,
    keys: keys,
    gateway: () async => port,
    commitAndReconnect: (_) async {},
    readLocalProfile:
        readLocal ?? () async => LocalDeviceProfile('PRIVATE LOCAL', 'linux'),
  );

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    logs = [];
    AppLogger.instance.installSessionSink(logs.add);
    store = SecureProtocolStore(
      identity: const LocalDataIdentity.guest(),
      binding: vectors['predecessor']['body']['binding'],
      requireCurrent: () {},
    );
    keys = BindingKeys(
      SecureProtocolStore(
        identity: const LocalDataIdentity.guest(),
        binding: store.binding,
        record: ProtocolRecord.authority,
        requireCurrent: () {},
      ),
    );
    await keys.create();
    await store.transaction(
      (s) async => pinDeviceList(
        s,
        protocolMap(vectors['predecessor']),
        vectors['predecessor']['body']['owner_key'],
      ),
    );
    port = _Profiles([
      DeviceProfile(
        id: peer,
        name: 'PRIVATE PEER',
        platform: 'android',
        addedAt: added,
        lastSeenAt: seen,
      ),
    ]);
  });
  tearDown(() => AppLogger.instance.clearSessionSink());

  test(
    'new manager loads protected cached names and dates before network',
    () async {
      await manager().refreshProfiles();
      final restored = manager();
      final rows = await restored.load();
      expect(rows.singleWhere((r) => r.id == peer).name, 'PRIVATE PEER');
      expect(rows.singleWhere((r) => r.id == peer).addedAt, added);
      expect(rows.singleWhere((r) => r.id == peer).lastSeenAt, seen);
      expect(rows.singleWhere((r) => r.id == peer).presenceFresh, isFalse);
      final restoredLog = logs.lastWhere(
        (line) =>
            line.contains('event=api.device_profiles.observed') &&
            line.contains('stage=rows'),
      );
      expect(restoredLog, contains('cachedCount='));
      expect(restoredLog, contains('freshCount=0'));
      expect(port.reads, 1);
      port.pending = Completer<List<DeviceProfile>>();
      final refreshing = restored.refreshProfiles();
      expect(
        (await restored.load()).singleWhere((r) => r.id == peer).name,
        'PRIVATE PEER',
      );
      port.pending!.completeError(TimeoutException('fixture_profiles_unknown'));
      await refreshing;
      expect(
        (await manager().load()).singleWhere((r) => r.id == peer).name,
        'PRIVATE PEER',
      );
      expect(logs.join(), contains('api.device_profiles.timed_out'));
      expect(logs.join(), isNot(contains('PRIVATE')));
    },
  );

  test(
    'verified r7 metadata survives profile refresh and names the adding device',
    () async {
      final automatic = protocolMap(
        jsonDecode(
          File(
            'protocol/vectors/trusted-add-auto-v1-r7.json',
          ).readAsStringSync(),
        ),
      );
      await store.transaction((state) async {
        state.clear();
        state['v'] = 1;
        await pinDeviceList(
          state,
          protocolMap(automatic['predecessor']),
          automatic['request']['body']['owner_key'],
        );
        await pinDeviceList(
          state,
          protocolMap(automatic['successor']),
          automatic['request']['body']['owner_key'],
        );
        state['r7DeviceMetadata'] = {
          automatic['device']['id']: automatic['metadata'],
        };
        state['deviceProfiles'] = [
          {
            'id': automatic['requester'],
            'signKey':
                automatic['predecessor']['body']['devices'][0]['sign_key'],
            'name': 'PRIVATE ADDING DEVICE',
          },
        ];
      });
      final row = (await manager().load()).singleWhere(
        (r) => r.id == automatic['device']['id'],
      );
      expect(row.name, automatic['label']['body']['name']);
      expect(row.addedFromDevice, 'PRIVATE ADDING DEVICE');
      expect(
        row.addedFromFingerprint,
        hex(
          await sha256(
            unhex(automatic['predecessor']['body']['devices'][0]['sign_key']),
          ),
        ),
      );
      expect(
        row.addedAt?.millisecondsSinceEpoch,
        automatic['metadata']['body']['added_at'],
      );
      expect(logs.join(), isNot(contains('PRIVATE ADDING DEVICE')));
    },
  );

  test('failed refresh preserves metadata but expires live presence', () async {
    final actions = manager();
    await actions.refreshProfiles();
    expect(
      (await actions.load()).singleWhere((row) => row.id == peer).presenceFresh,
      isTrue,
    );
    port.pending = Completer<List<DeviceProfile>>();
    final refresh = actions.refreshProfiles();
    port.pending!.completeError(TimeoutException('fixture_profiles_unknown'));
    await refresh;
    final row = (await actions.load()).singleWhere((row) => row.id == peer);
    expect(row.name, 'PRIVATE PEER');
    expect(row.presenceFresh, isFalse);
    expect(logs.join(), contains('api.device_profiles.timed_out'));
  });

  test('cached rows do not await a stalled OS profile lookup', () async {
    await manager().refreshProfiles();
    final os = Completer<LocalDeviceProfile>();
    final restored = manager(readLocal: () => os.future);
    try {
      final rows = await restored.load().timeout(
        const Duration(milliseconds: 500),
      );
      expect(rows.singleWhere((row) => row.id == peer).name, 'PRIVATE PEER');
    } finally {
      os.complete(LocalDeviceProfile('PRIVATE LOCAL', 'linux'));
    }
  });

  testWidgets(
    'second screen and refresh render cached names without fingerprint flash',
    (tester) async {
      await tester.runAsync(() => manager().refreshProfiles());
      final actions = manager();
      final controllerFixture =
          E2eControllerFixture<E2eDevicesController, E2eDevicesState>(
            () => E2eDevicesController((ref) => actions),
          );
      final controller = controllerFixture.notifier;

      port.pending = Completer<List<DeviceProfile>>();
      await tester.runAsync(controller.refresh);
      await tester.pumpWidget(
        controllerFixture.scope(
          MaterialApp(
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: E2eDevicesScreen(
              controllerProvider: controllerFixture.provider,
              now: () => seen,
            ),
          ),
        ),
      );
      await tester.runAsync(controller.refresh);
      await tester.pump();
      expect(find.text('PRIVATE PEER'), findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(ValueKey(peer)),
          matching: find.textContaining('Device '),
        ),
        findsNothing,
      );
      expect(find.text('● Online'), findsNothing);
      await tester.runAsync(controller.refresh);
      await tester.pump();
      expect(find.text('PRIVATE PEER'), findsOneWidget);
      port.pending!.complete(const []);
      await tester.pump();
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}

final class _Profiles
    implements HermesE2eDevicePort, HermesE2eDeviceProfilesPort {
  _Profiles(this.profiles);
  final List<DeviceProfile> profiles;
  int reads = 0;
  Completer<List<DeviceProfile>>? pending;
  @override
  Future<List<DeviceProfile>> loadDeviceProfiles() async {
    reads++;
    return pending == null ? profiles : pending!.future;
  }

  @override
  Future<Map<String, dynamic>> request(
    String operation,
    Map<String, dynamic> body,
  ) async => throw StateError('Unexpected mutation');
  @override
  Future<Map<String, dynamic>> pairOffer(
    String actionId, {
    Map<String, dynamic>? codeRequest,
  }) async => throw StateError('Unexpected offer');
}
