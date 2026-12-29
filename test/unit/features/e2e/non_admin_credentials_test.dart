// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/e2e/data/agent_credentials_provider.dart';
import 'package:unboundchat/features/e2e/data/e2e_gateway_providers.dart';
import 'package:unboundchat/features/e2e/data/e2e_runtime_provider.dart';
import 'package:unboundchat/features/hermes/hermes_model_access_summary.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_runtime.dart';

import '../../../helpers/hermes_runtime_fixture.dart';
import '../../../helpers/model_access_fake.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'admin summary recovers after pending role and runtime readiness',
    () async {
      final f = await runtimeTestFixture();
      addTearDown(() async {
        await f.runtime.close();
        await f.db.close();
      });
      final credentials = FakeModelCredentials();
      f.mailbox.credentialsRequest = credentials.request;
      final entered = Completer<void>();
      final releaseRole = Completer<void>();
      final ready = Completer<HermesE2eRuntime>();
      final store = SecureProtocolStore(
        identity: const LocalDataIdentity.guest(),
        binding: 'gw-vector',
        record: ProtocolRecord.authority,
        requireCurrent: () {},
      );
      final held = store.transaction((_) async {
        entered.complete();
        await releaseRole.future;
      });
      addTearDown(() async {
        if (!releaseRole.isCompleted) releaseRole.complete();
        await held;
      });
      await entered.future;
      final container = ProviderContainer(
        retry: (_, _) => null,
        overrides: [
          hermesE2eRuntimeProvider.overrideWith((_) => ready.future),
          hermesE2eGatewaysProvider.overrideWith(
            (_) async => runtimeTestRoutes,
          ),
        ],
      );
      addTearDown(container.dispose);
      final summary = container.listen(
        hermesModelAccessSummaryProvider('gw-vector'),
        (_, _) {},
      );
      addTearDown(summary.close);
      await pumpEventQueue();
      expect(summary.read(), isNull);
      expect(
        container
            .read(agentCredentialsAdministratorProvider('gw-vector'))
            .isLoading,
        isTrue,
      );
      expect(f.mailbox.credentialCommands, isEmpty);
      releaseRole.complete();
      await held;
      expect(
        await container.read(
          agentCredentialsAdministratorProvider('gw-vector').future,
        ),
        isTrue,
      );
      await pumpEventQueue();
      expect(summary.read(), isNull);
      expect(f.mailbox.credentialCommands, isEmpty);
      await f.runtime.start(runtimeTestRoutes);
      ready.complete(f.runtime);
      await container.read(agentCredentialsStatusProvider('gw-vector').future);
      await container.pump();
      expect(summary.read(), isA<HermesModelAccessReady>());
      expect(f.mailbox.credentialCommands, ['status']);
    },
  );
  test('untrusted local membership is diagnosed without owner reads', () async {
    final f = await runtimeTestFixture();
    addTearDown(() async {
      await f.runtime.close();
      await f.db.close();
    });
    final store = SecureProtocolStore(
      identity: const LocalDataIdentity.guest(),
      binding: 'gw-vector',
      requireCurrent: () {},
    );
    await store.transaction((state) async {
      state['listHash'] = '00' * 32;
    });
    final container = ProviderContainer(
      retry: (_, _) => null,
      overrides: [
        hermesE2eRuntimeProvider.overrideWith((_) async => f.runtime),
        hermesE2eGatewaysProvider.overrideWith((_) async => runtimeTestRoutes),
      ],
    );
    addTearDown(container.dispose);
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final sub = container.listen(
      hermesModelAccessSummaryProvider('gw-vector'),
      (_, _) {},
    );
    addTearDown(sub.close);
    await pumpEventQueue(times: 100);
    expect(sub.read(), isNull);
    expect(f.mailbox.credentialCommands, isEmpty);
    expect(
      logs,
      contains(
        allOf(
          contains('operation=model_access_membership'),
          contains('errorRuntimeType=FormatException'),
          contains('errorCode='),
        ),
      ),
    );
  });

  for (final direct in [true, false]) {
    test(
      'non-admin ${direct ? 'client' : 'summary'} sends no owner reads',
      () async {
        final f = await runtimeTestFixture(deviceIndex: 1);
        addTearDown(() async {
          await f.runtime.close();
          await f.db.close();
        });
        await f.runtime.start(runtimeTestRoutes);
        final container = ProviderContainer(
          retry: (_, _) => null,
          overrides: [
            hermesE2eRuntimeProvider.overrideWith((_) async => f.runtime),
            hermesE2eGatewaysProvider.overrideWith(
              (_) async => runtimeTestRoutes,
            ),
          ],
        );
        addTearDown(container.dispose);
        await container.read(hermesE2eGatewaysProvider.future);
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        if (direct) {
          final sub = container.listen(
            agentCredentialsClientProvider('gw-vector'),
            (_, _) {},
          );
          addTearDown(sub.close);
          await expectLater(
            sub.read().status(),
            throwsA(
              isA<AgentCredentialsException>().having(
                (e) => e.failure,
                'known local role',
                AgentCredentialsFailure.unauthorizedDevice,
              ),
            ),
          );
          expect(logs.join(), contains('api.agent_credentials.blocked'));
        } else {
          final sub = container.listen(
            hermesModelAccessSummaryProvider('gw-vector'),
            (_, _) {},
          );
          addTearDown(sub.close);
          await pumpEventQueue(times: 100);
          expect(sub.read(), isNull);
          expect(logs.join(), contains('administrator=false'));
        }
        expect(f.mailbox.credentialCommands, isEmpty);
      },
    );
  }
}
