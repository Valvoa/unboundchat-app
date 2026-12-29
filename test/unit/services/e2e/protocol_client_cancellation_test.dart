// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/async/bounded.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/logging/log_fields.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final fixture = protocolMap(
    jsonDecode(File('test/fixtures/protocol/e2e-v1.json').readAsStringSync()),
  );
  final device = fixture['keys']['devices'][0];
  late List<String> logs;

  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
    logs = [];
    AppLogger.instance.installSessionSink(logs.add);
  });
  tearDown(AppLogger.instance.clearSessionSink);

  Future<ProtocolClient> client(SecureProtocolStore store) async =>
      ProtocolClient(
        store: store,
        endpoint: device['id'],
        recipientKey: await HpkeRecipient.fromSeed(unhex(device['enc_seed'])),
        sign: (_) => throw StateError('unused_signer'),
        validatePayload: (_, _) {},
      );

  for (final typedCancellation in [true, false]) {
    test(
      'in-flight receive preserves retirement classification typed=$typedCancellation',
      () async {
        var retired = false;
        final cause = typedCancellation
            ? const HermesBindingCancelledException('binding_retired')
            : const FormatException('operation_cancelled');
        final store = SecureProtocolStore(
          identity: const LocalDataIdentity.guest(),
          binding: 'gw-vector',
          requireCurrent: () {
            if (retired) throw cause;
          },
        );
        final receiver = await client(store);
        final entered = Completer<void>();
        final release = Completer<void>();
        // Queue receive behind an existing transaction, then retire its owner
        // while it is waiting, as removal does to a pending handshake.
        final holding = store.transaction((_) async {
          entered.complete();
          await release.future;
        });
        await entered.future;
        final holdingResult = expectLater(holding, throwsA(same(cause)));
        final receiving = bounded(
          receiver.receive(const []),
          within: const Duration(seconds: 1),
          onTimeout: LogEvents.apiHermesConnectTimedOut,
          fields: {'stage': LogValue.token('request_wait')},
        );
        final receiveResult = expectLater(
          receiving,
          throwsA(
            typedCancellation
                ? same(cause)
                : isA<E2eDecodeException>()
                      .having((e) => e.message, 'code', cause.message)
                      .having((e) => e.stage, 'stage', 'envelope'),
          ),
        );
        retired = true;
        release.complete();
        await holdingResult;
        await receiveResult;
        final waits = logs.where((line) => line.contains('stage=request_wait'));
        expect(waits, hasLength(1));
        if (typedCancellation) {
          expect(logs.where((line) => line.contains('ERROR')), isEmpty);
          expect(
            waits.single,
            contains('event=performance.bounded_operation.cancelled'),
          );
          expect(waits.single, contains('reason=binding_retired'));
          expect(waits.single, contains('errorCode=async_operation_cancelled'));
          expect(
            logs.where(
              (line) => line.contains('event=api.hermes_connect.degraded'),
            ),
            isEmpty,
          );
        } else {
          expect(waits.single, contains('ERROR'));
          expect(
            waits.single,
            contains('event=performance.bounded_operation.failed'),
          );
          expect(waits.single, isNot(contains('reason=binding_retired')));
        }
      },
    );
  }

  test('malformed envelope remains a logged decode failure', () async {
    final store = SecureProtocolStore(
      identity: const LocalDataIdentity.guest(),
      binding: 'gw-vector',
      requireCurrent: () {},
    );
    final receiver = await client(store);
    final list = protocolMap(fixture['list']);
    await receiver.installList(list, list['body']['owner_key']);
    await expectLater(
      bounded(
        receiver.receive(const []),
        within: const Duration(seconds: 1),
        onTimeout: LogEvents.apiHermesConnectTimedOut,
      ),
      throwsA(
        isA<E2eDecodeException>().having((e) => e.stage, 'stage', 'envelope'),
      ),
    );
    expect(logs.join(), contains('event=api.hermes_connect.degraded'));
    expect(logs.join(), contains('event=performance.bounded_operation.failed'));
    expect(logs.join(), contains('ERROR'));
    expect(
      logs.join(),
      isNot(contains('event=performance.bounded_operation.cancelled')),
    );
  });
}
