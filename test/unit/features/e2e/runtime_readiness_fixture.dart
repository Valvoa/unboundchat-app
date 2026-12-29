// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/features/e2e/data/e2e_gateway_providers.dart';
import 'package:unboundchat/features/e2e/data/e2e_runtime_provider.dart';
import 'package:unboundchat/features/e2e/data/agent_credentials_provider.dart';
import 'package:unboundchat/features/e2e/data/agent_profile_provider.dart';
import 'package:unboundchat/features/hermes/hermes_messenger_provider.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_runtime.dart';
import 'package:unboundchat/services/hermes/hermes_android_fcm.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_mailbox.dart';
import 'package:unboundchat/services/hermes/hermes_relay_providers.dart';
import 'package:unboundchat/services/hermes/hermes_relay_session.dart';
import 'package:unboundchat/services/e2e/e2e_push_registration.dart';
import 'package:unboundchat/services/security/app_lock_service.dart';

import '../../../helpers/test_provider_overrides.dart';
import '../../services/hermes/hermes_e2e_runtime_test.dart' as fixtures;

/// Real partition owner, encrypted actor and database; only route discovery and
/// the mailbox are controlled to reproduce the sign-in/startup interleaving.
final class RuntimeReadinessFixture {
  RuntimeReadinessFixture._(this.container, this.db, this._close);
  final ProviderContainer container;
  final AppDatabase db;
  final Future<void> Function() _close;
  bool routeReadFails = false;
  bool paired = true;
  Future<void>? pairingRead;
  Completer<void>? routeAdmission;
  Completer<void>? routeAdmissionEntered;
  int connections = 0;
  HermesE2eRuntime? runtime;

  static Future<RuntimeReadinessFixture> create({
    AgentCredentialsRequest? credentialsRequest,
    Future<void> Function(String)? reachabilityProbe,
  }) async {
    final identity = LocalDataIdentity.authenticated('readiness-test');
    final f = await fixtures.pairedProviderFixture(
      identity: identity,
      credentialsRequest: credentialsRequest,
    );
    final setup = createTestOverrides();
    final guestRepository = DriftHermesMessengerRepository(setup.db);
    late RuntimeReadinessFixture fixture;
    final push = _ReadinessPush(() async {
      final entered = fixture.routeAdmissionEntered;
      if (entered != null && !entered.isCompleted) entered.complete();
      await fixture.routeAdmission?.future;
    });
    final container = ProviderContainer(
      retry: (_, _) => null,
      overrides: [
        if (reachabilityProbe != null)
          agentReachabilityProbeProvider.overrideWithValue(reachabilityProbe),
        for (final override in setup.overrides)
          if (override.origin != databaseProvider) override,
        databaseProvider.overrideWith(
          (ref) =>
              ref.watch(localDataIdentityProvider).isGuest ? setup.db : f.db,
        ),
        hermesE2eRepositoryProvider.overrideWith(
          (ref) => ref.watch(localDataIdentityProvider).isGuest
              ? guestRepository
              : f.runtime.repository,
        ),
        hermesMessengerRepositoryProvider.overrideWith(
          (ref) => ref.watch(localDataIdentityProvider).isGuest
              ? guestRepository
              : f.runtime.repository,
        ),
        hermesRecoveryRepositoryProvider.overrideWith(
          (ref) => ref.watch(localDataIdentityProvider).isGuest
              ? guestRepository
              : f.runtime.repository,
        ),
        hermesRelaySessionProvider.overrideWith((_) async => null),
        e2ePushRegistrationProvider.overrideWithValue(push),
        hermesAndroidFcmBridgeProvider.overrideWithValue(null),
        isAppLockResolvedProvider.overrideWithValue(true),
        isAppLockedProvider.overrideWithValue(false),
        hermesE2eGatewaysProvider.overrideWith((ref) async {
          if (fixture.routeReadFails) throw StateError('private-route-read');
          if (!fixture.paired) return {};
          await fixture.pairingRead;
          return ref.watch(hermesE2eGatewayStoreProvider).gateways();
        }),
        hermesE2eMailboxConnectorProvider.overrideWithValue(({
          required url,
          required binding,
          required endpoint,
          required sign,
          required epoch,
          required routing,
          pairId,
          now,
        }) async {
          fixture.connections++;
          return f.mailbox;
        }),
      ],
    );
    fixture = RuntimeReadinessFixture._(container, f.db, () async {
      container.dispose();
      await fixture.runtime?.close();
      await push.close(readProtocolRecords: false);
      await f.runtime.close();
      await f.runtime.repository.settleIconAssignments();
      await f.db.close();
      await setup.db.close();
    });
    return fixture;
  }

  Future<void> signInWithFailedStartup() async {
    await _signIn(failRoutes: true);
  }

  Future<void> signInBeforePairing() async {
    paired = false;
    await _signIn();
    expect(runtime!.ownsGateway('gw-vector'), isFalse);
  }

  Future<void> _signIn({bool failRoutes = false}) async {
    // Guest startup completes with no bindings before the sign-in cutover.
    await container.read(hermesE2eRuntimeProvider.future);
    routeReadFails = failRoutes;
    container
        .read(localDataPartitionAccessProvider.notifier)
        .setAccess(LocalDataPartitionAccess.switching);
    final barrier = container.read(localDataWorkAdmissionBarrierProvider);
    await barrier.closeAndWait();
    container
        .read(localDataIdentityProvider.notifier)
        .setForTesting(LocalDataIdentity.authenticated('readiness-test'));
    container.invalidate(hermesE2eGatewaysProvider);
    barrier.open(LocalDataIdentity.authenticated('readiness-test'));
    container.invalidate(localDataPartitionControllerProvider);
    container
        .read(localDataPartitionAccessProvider.notifier)
        .setAccess(LocalDataPartitionAccess.ready);
    // Keep the app-root startup listener and readiness snapshot alive.
    container.listen(hermesE2eStartupProvider, (_, _) {});
    try {
      await container.read(hermesE2eRuntimeProvider.future);
    } on Object catch (error) {
      expect(routeReadFails, isTrue);
      expect(
        error is StateError || error is HermesRuntimeNotReadyException,
        isTrue,
      );
    }
    runtime = container.read(hermesE2eRuntimeOwnerProvider);
  }

  Future<void> recoverRoute() async {
    routeReadFails = false;
    container.invalidate(hermesE2eGatewaysProvider);
    await container.read(hermesE2eGatewaysProvider.future);
    // Wait for the existing owner's route-update queue, independently of the
    // possibly stale readiness future that the regression is checking.
    for (var i = 0; i < 200; i++) {
      if ((await runtime!.repository.findLatestE2eConversationId(
            'gw-vector',
          )) !=
          null) {
        await runtime!.tick();
        return;
      }
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    throw StateError('route recovery did not complete');
  }

  Future<void> close() => _close();
}

class _ReadinessPush extends E2ePushRegistration {
  _ReadinessPush(this.retain) : super(source: _NoPushToken());
  final Future<void> Function() retain;

  @override
  Future<void> retainBindings(Set<String> bindings) => retain();

  @override
  Future<void> authenticated(
    String binding,
    Future<HermesMailboxSession> Function() connect, {
    Object? session,
  }) async {}
}

class _NoPushToken implements HermesPushTokenSource {
  @override
  Stream<HermesPushToken?> get tokenChanges => const Stream.empty();
  @override
  Future<HermesPushToken?> currentToken() async => null;
}
