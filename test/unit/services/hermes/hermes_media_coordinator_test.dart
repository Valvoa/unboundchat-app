// SPDX-License-Identifier: MIT
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_media.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_runtime.dart';
import 'package:unboundchat/services/hermes/src/hermes_e2e_media_coordinator.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../../helpers/hermes_runtime_fixture.dart';

const _file = HermesPendingMediaFile(
  receiptId: 7,
  transferFence: 1,
  gatewayId: 'gw-vector',
  asset: HermesStoredMedia(
    version: HermesMediaAssetVersion('22222222-2222-4222-8222-222222222222', 1),
    direction: HermesMessageDirection.inbound,
    kind: HermesMediaKind.image,
    mimeType: 'image/jpeg',
    displayName: 'synthetic.jpg',
    state: HermesMediaAssetState.ready,
    size: 3,
    sha256: null,
    ciphertextSize: null,
    ciphertextSha256: null,
  ),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'cancellation after construction refuses before gateway or caller',
    () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final repository = DriftHermesMessengerRepository(db);
      var current = true;
      var checks = 0;
      var gatewayCalls = 0;
      const cancellation = HermesBindingCancelledException('binding_retired');
      void requireCurrent() {
        checks++;
        if (!current) throw cancellation;
      }

      final runtime = HermesE2eRuntime(
        identity: const LocalDataIdentity.guest(),
        repository: repository,
        requireCurrent: requireCurrent,
      );
      addTearDown(runtime.close);
      final coordinator = HermesE2eMediaCoordinator(
        repository: repository,
        mediaVault: null,
        requireCurrent: requireCurrent,
        gateway: (_) {
          gatewayCalls++;
          throw StateError('cancelled_call_reached_gateway');
        },
        tick: () async => fail('cancelled call reached tick'),
      );
      expect(checks, 0);
      expect(gatewayCalls, 0);
      current = false;
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      for (final update in [
        coordinator.updateMediaReceipt,
        runtime.updateMediaReceipt,
      ]) {
        await expectLater(
          update(
            _file,
            decline: true,
            requireCaller: () => fail('caller reached'),
          ),
          throwsA(
            isA<HermesBindingCancelledException>()
                .having(
                  (e) => e.runtimeType,
                  'exact type',
                  HermesBindingCancelledException,
                )
                .having((e) => e.message, 'message', 'operation_cancelled')
                .having((e) => e.reason, 'reason', 'binding_retired'),
          ),
        );
      }
      expect(checks, 2);
      expect(gatewayCalls, 0);
      // Receipt controls propagate refusal; they have no diagnostic owner here.
      expect(logs, isEmpty);
    },
  );

  test('gateway callback observes binding replacement at use time', () async {
    final f = await runtimeTestFixture();
    addTearDown(() async {
      await f.runtime.close();
      await f.db.close();
    });
    var binding = 'gw-vector';
    var calls = 0;
    final sentinel = StateError('binding_probe');
    final coordinator = HermesE2eMediaCoordinator(
      repository: f.runtime.repository,
      mediaVault: null,
      requireCurrent: () {},
      gateway: (id) {
        calls++;
        expect(binding, 'replacement');
        expect(id, 'gw-vector');
        throw sentinel;
      },
      tick: () async => fail('unexpected tick'),
    );
    expect(calls, 0);
    binding = 'replacement';
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    await expectLater(
      coordinator.updateMediaReceipt(
        _file,
        decline: false,
        requireCaller: () {},
      ),
      throwsA(same(sentinel)),
    );
    expect(calls, 1);
    expect(logs, isEmpty);
  });

  test(
    'gateway admitted before close is refused at later receipt use',
    () async {
      final f = await runtimeTestFixture();
      addTearDown(() async {
        await f.runtime.close();
        await f.db.close();
      });
      await f.runtime.start(runtimeTestRoutes);
      var calls = 0;
      var admitted = 0;
      final sentinel = StateError('admitted_gateway_probe');
      final coordinator = HermesE2eMediaCoordinator(
        repository: f.runtime.repository,
        mediaVault: null,
        requireCurrent: () {},
        gateway: (id) async {
          calls++;
          await f.runtime.gateway(id);
          admitted++;
          throw sentinel;
        },
        tick: () async => fail('unexpected tick'),
      );
      expect(calls, 0);
      await expectLater(
        coordinator.updateMediaReceipt(
          _file,
          decline: true,
          requireCaller: () {},
        ),
        throwsA(same(sentinel)),
      );
      expect(calls, 1);
      expect(admitted, 1);
      await f.runtime.close();
      expect(f.runtime.ownsGateway('gw-vector'), isTrue);
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final refusal = isA<FormatException>()
          .having((e) => e.runtimeType, 'exact type', FormatException)
          .having((e) => e.message, 'message', 'forbidden');
      await expectLater(
        coordinator.updateMediaReceipt(
          _file,
          decline: true,
          requireCaller: () {},
        ),
        throwsA(refusal),
      );
      expect(calls, 2);
      expect(admitted, 1);
      await expectLater(
        f.runtime.updateMediaReceipt(
          _file,
          decline: true,
          requireCaller: () {},
        ),
        throwsA(refusal),
      );
      expect(logs, isEmpty);
    },
  );
}
