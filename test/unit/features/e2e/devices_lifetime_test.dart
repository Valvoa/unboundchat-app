// SPDX-License-Identifier: MIT
import 'package:unboundchat/features/e2e/data/e2e_gateway_providers.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/e2e/data/e2e_devices_provider.dart';
import 'package:unboundchat/features/e2e/application/devices_controller.dart';
import 'package:unboundchat/features/e2e/data/e2e_runtime_provider.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_runtime.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../../helpers/hermes_runtime_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('admitted profile refresh survives disposable screen owner', () async {
    final f = await runtimeTestFixture();
    addTearDown(() async {
      await f.runtime.close();
      await f.db.close();
    });
    await f.runtime.start(runtimeTestRoutes);
    final ready = Completer<HermesE2eRuntime>();
    final container = ProviderContainer(
      overrides: [hermesE2eRuntimeProvider.overrideWith((_) => ready.future)],
    );
    addTearDown(container.dispose);
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final provider = e2eDevicesControllerProvider('gw-vector').notifier;
    final subscription = container.listen(provider, (_, _) {});
    final controller = subscription.read();
    final actions = controller.actions;
    // Hold the runtime reopen while the Devices route releases its listener.
    final refresh = (actions as E2eDeviceProfileActions).refreshProfiles();
    await pumpEventQueue();
    subscription.close();
    await container.pump();
    ready.complete(f.runtime);
    await refresh;
    expect(
      logs.where(
        (line) =>
            line.contains('api.device_profiles.degraded') &&
            line.contains('stage=connect'),
      ),
      isEmpty,
      reason: logs.join('\n'),
    );
    expect(logs.join(), contains('api.device_profiles.ok'));
    final next = container.listen(provider, (_, _) {});
    addTearDown(next.close);
    await next.read().refresh();
    expect(next.read().devices, isNotEmpty);
  });

  test(
    're-entry reads the replacement generation after an idle owner',
    () async {
      final f = await runtimeTestFixture();
      addTearDown(() async {
        await f.runtime.close();
        await f.db.close();
      });
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final provider = e2eDevicesControllerProvider('gw-vector').notifier;
      final first = container.listen(provider, (_, _) {});
      final before = await first.read().actions.load();
      first.close();
      await container.pump();
      SecureProtocolStore store(ProtocolRecord record) => SecureProtocolStore(
        identity: const LocalDataIdentity.guest(),
        binding: 'gw-vector',
        record: record,
        requireCurrent: () {},
      );
      for (final record in ProtocolRecord.values) {
        await store(record).retire();
      }
      await store(ProtocolRecord.state).replaceRetiredForAddCode('ab' * 32);
      final replacement = await runtimeTestFixture(
        reset: false,
        deviceIndex: 1,
      );
      addTearDown(() async {
        await replacement.runtime.close();
        await replacement.db.close();
      });
      // Route refresh can finish while the Devices submenu has no subscriber.
      container.invalidate(hermesE2eGatewaysProvider);
      await container.read(hermesE2eGatewaysProvider.future);
      await container.pump();
      final next = container.listen(provider, (_, _) {});
      addTearDown(next.close);
      final after = await next.read().actions.load();
      expect(
        after.singleWhere((row) => row.current).id,
        isNot(before.singleWhere((row) => row.current).id),
      );
    },
  );

  test('authority read stops after disposal during local load', () async {
    final f = await runtimeTestFixture();
    addTearDown(() async {
      await f.runtime.close();
      await f.db.close();
    });
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final provider = e2eDevicesControllerProvider('gw-vector').notifier;
    final subscription = container.listen(provider, (_, _) {});
    final authority = SecureProtocolStore(
      identity: const LocalDataIdentity.guest(),
      binding: 'gw-vector',
      record: ProtocolRecord.authority,
      requireCurrent: () {},
    );
    final entered = Completer<void>();
    final release = Completer<void>();
    final blocked = authority.transaction((_) async {
      entered.complete();
      await release.future;
    });
    await entered.future;
    final work = subscription.read().refreshAuthority();
    subscription.close();
    await container.pump();
    release.complete();
    await blocked;
    await work;
    expect(
      logs.where(
        (line) =>
            line.contains('api.hermes_add_authority.blocked') &&
            line.contains('errorRuntimeType=StateError'),
      ),
      isEmpty,
      reason: logs.join('\n'),
    );
  });
}
