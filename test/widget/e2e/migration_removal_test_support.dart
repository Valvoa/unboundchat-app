// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:unboundchat/features/e2e/data/e2e_gateway_providers.dart';
import 'package:unboundchat/services/hermes/hermes_relay_providers.dart';
import 'package:unboundchat/features/hermes/hermes_management_models.dart';
import 'package:unboundchat/features/hermes/hermes_management_repository.dart';
import 'package:unboundchat/features/hermes/hermes_messenger_provider.dart';

const migrationSource = 'gw-b0000000-0000-4000-8000-000000000000';
const otherSimple = 'gw-a0000000-0000-4000-8000-000000000000';

List<Override> migrationManagementOverrides(
  MigrationRemote remote, {
  HermesManagementAccess access = HermesManagementAccess.ready,
}) => [
  hermesE2eGatewaysProvider.overrideWith((_) async => {}),
  hermesManagementAccessProvider.overrideWithValue(access),
  hermesManagementRemoteRepositoryProvider.overrideWithValue(remote),
  hermesManagementCacheRepositoryProvider.overrideWithValue(MigrationCache()),
];

class MigrationCache implements HermesManagementCacheRepository {
  @override
  Stream<HermesCachedManagementTopology> watchManagementTopology() =>
      Stream.value(
        HermesCachedManagementTopology([
          for (final id in [migrationSource, otherSimple])
            HermesCachedManagementGateway(
              gatewayId: id,
              availability: HermesManagementGatewayAvailability.available,
              recoveryBlocked: false,
              channels: const [],
            ),
        ]),
      );
}

class MigrationRemote
    implements
        HermesManagementRemoteRepository,
        HermesManagementRemoteOperation {
  final revoked = <String>[];
  Object? failure;
  Completer<void>? pending;

  @override
  HermesManagementRemoteOperation beginOperation() => this;

  @override
  Future<HermesRemoteManagementTopology> refresh() async =>
      HermesRemoteManagementTopology([
        for (final id in [migrationSource, otherSimple])
          if (!revoked.contains(id))
            HermesRemoteManagementGateway(
              gatewayId: id,
              connected: false,
              createdAt: DateTime.utc(2026, 10, 30),
              channels: const [],
            ),
      ]);

  @override
  Future<void> revokeGateway(String gatewayId) async {
    if (failure case final error?) throw error;
    await pending?.future;
    revoked.add(gatewayId);
  }

  @override
  Future<bool> synchronizeRuntime() async => true;

  @override
  void close() {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
