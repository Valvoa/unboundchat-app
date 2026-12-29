// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/e2e/data/e2e_gateway_providers.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final logs = <String>[];
  var current = true, installs = 0;
  SecureProtocolStore protocol(String binding) => SecureProtocolStore(
    identity: const LocalDataIdentity.guest(),
    binding: binding,
    requireCurrent: () {
      if (!current) throw StateError('private-owner-detail');
    },
  );
  late ConsolePairingInstallationJournal journal;
  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
    current = true;
    installs = 0;
    logs.clear();
    AppLogger.instance.installSessionSink(logs.add);
    journal = ConsolePairingInstallationJournal(
      journal: protocol('gw-console-pairing-local'),
      protocol: protocol,
      install: (_, _) async => installs++,
    );
  });
  tearDown(AppLogger.instance.clearSessionSink);

  Future<void> save() => journal.save(
    binding: 'gw-pending-console',
    pairId: '12' * 16,
    url: 'wss://mailbox.example/e2e/v1',
    routing: 'embedded',
  );
  Future<Map<String, dynamic>> entries() async =>
      protocolMap((await journal.journal.readSnapshot())['installations']);

  test('startup with no journal leaves all authority absent', () async {
    await journal.recover();
    expect(installs, 0);
    expect(
      (await journal.journal.readRecord()).state,
      ProtocolRecordState.absent,
    );
  });

  test('discovery without an exact committed receipt never installs', () async {
    await save();
    await protocol('gw-pending-console').transaction((state) async {
      state['pairs'] = [
        {'id': '34' * 16, 'state': 'paired'},
      ];
    });
    await journal.recover();
    expect(installs, 0);
    expect(await entries(), contains('gw-pending-console'));
    expect(logs.join(), contains('phase=console_registration count=0'));
  });

  test(
    'retired binding cannot be resurrected by its installation debt',
    () async {
      await save();
      await protocol('gw-pending-console').retire();
      await journal.recover();
      expect(installs, 0);
      expect(await entries(), isEmpty);
      expect(
        (await protocol('gw-pending-console').readRecord()).state,
        ProtocolRecordState.retired,
      );
    },
  );

  test(
    'foreground recovery reports retirement instead of pairing success',
    () async {
      await save();
      await protocol('gw-pending-console').retire();
      await expectLater(
        journal.recover(binding: 'gw-pending-console'),
        throwsA(isA<FormatException>()),
      );
      expect(installs, 0);
      expect(await entries(), isEmpty);
      expect(
        logs,
        contains(
          allOf(
            contains('event=api.hermes_pairing.failed'),
            contains('phase=console_registration'),
            contains('errorRuntimeType=FormatException'),
            contains('errorCode=async_read_failed'),
          ),
        ),
      );
    },
  );

  test(
    'a committed receipt cannot install with replacement local keys',
    () async {
      final fixture = protocolMap(
        jsonDecode(
          File('test/fixtures/protocol/e2e-v1.json').readAsStringSync(),
        ),
      );
      final list = protocolMap(fixture['list']);
      final binding = list['body']['binding'] as String;
      final state = protocol(binding);
      await BindingKeys(state.related(ProtocolRecord.authority)).create();
      await state.transaction((snapshot) async {
        await pinDeviceList(
          snapshot,
          list,
          list['body']['owner_key'] as String,
        );
        snapshot['pairs'] = [
          {'id': '12' * 16, 'state': 'paired', 'receipt': list},
        ];
      });
      await journal.save(
        binding: binding,
        pairId: '12' * 16,
        url: 'wss://mailbox.example/e2e/v1',
        routing: 'embedded',
      );
      await expectLater(journal.recover(), throwsA(isA<FormatException>()));
      expect(installs, 0);
      expect(await entries(), contains(binding));
      expect(
        logs,
        contains(
          allOf(
            contains('event=api.hermes_pairing.failed'),
            contains('phase=console_registration'),
            contains('errorRuntimeType=FormatException'),
            contains('errorCode=async_read_failed'),
          ),
        ),
      );
    },
  );

  for (final state in ['cancelled', 'expired']) {
    test(
      '$state attempts do not accumulate across new confirmations',
      () async {
        await save();
        await protocol('gw-pending-console').transaction((snapshot) async {
          snapshot['pairs'] = [
            {'id': '12' * 16, 'state': state},
          ];
        });
        await journal.save(
          binding: 'gw-next-console',
          pairId: '34' * 16,
          url: 'wss://mailbox.example/e2e/v1',
          routing: 'embedded',
        );
        expect((await entries()).keys, ['gw-next-console']);
        expect(installs, 0);
      },
    );
  }

  for (final failure in ['owner', 'corrupt', 'uncommitted']) {
    test(
      '$failure recovery reports its error and preserves the journal',
      () async {
        await save();
        if (failure == 'owner') current = false;
        if (failure == 'corrupt') {
          await journal.journal.transaction((state) async {
            state['installations']['gw-pending-console']['pairId'] = 'invalid';
          });
        }
        await expectLater(
          journal.recover(binding: 'gw-pending-console'),
          throwsA(
            failure == 'owner' ? isA<StateError>() : isA<FormatException>(),
          ),
        );
        expect(
          logs,
          contains(
            allOf(
              contains('event=api.hermes_pairing.failed'),
              contains('phase=console_registration'),
              contains('errorRuntimeType='),
              contains('errorCode=async_read_failed'),
            ),
          ),
        );
        current = true;
        expect(await entries(), contains('gw-pending-console'));
        expect(installs, 0);
        expect(logs.join(), isNot(contains('private-owner-detail')));
        expect(logs.join(), isNot(contains('wss://mailbox.example')));
      },
    );
  }
}
