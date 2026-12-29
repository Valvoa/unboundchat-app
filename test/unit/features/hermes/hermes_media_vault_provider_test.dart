// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:drift/native.dart';
import 'package:unboundchat/features/hermes/hermes_media.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/e2e/data/e2e_gateway_providers.dart';
import 'package:unboundchat/features/hermes/hermes_messenger_provider.dart';

class _CollectingVault extends Fake implements HermesMediaVaultPort {
  int calls = 0;
  @override
  Future<void> collectUnused() async {
    calls++;
  }
}

void main() {
  test(
    'deleted media uses vault collection after its last link is removed',
    () async {
      final database = AppDatabase.forTesting(NativeDatabase.memory());
      final vault = _CollectingVault();
      final container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(database),
          hermesMediaVaultProvider.overrideWithValue(vault),
        ],
      );
      addTearDown(database.close);
      addTearDown(container.dispose);
      final collect = container.read(
        hermesDeletedConversationMediaCollectorProvider,
      );
      await collect();
      expect(vault.calls, 0);
      const id = '11111111-1111-4111-8111-111111111111';
      await database
          .into(database.hermesMediaAssets)
          .insert(
            HermesMediaAssetsCompanion.insert(
              assetId: id,
              generation: 1,
              direction: HermesMessageDirection.inbound,
              kind: HermesMediaKind.document,
              mimeType: 'application/octet-stream',
              displayName: 'private-canary',
              localName: '$id.uhm',
              state: HermesMediaAssetState.staging,
              createdAt: DateTime.utc(2026),
              updatedAt: DateTime.utc(2026),
            ),
          );
      await collect();
      expect(vault.calls, 1);
    },
  );

  test('account media owner survives E2E gateway discovery', () async {
    final identity = LocalDataIdentity.authenticated('synthetic-media-owner');
    final database = AppDatabase.forTesting(
      NativeDatabase.memory(),
      localDataIdentity: identity,
    );
    final discovery = Completer<Map<String, dynamic>>();
    final container = ProviderContainer(
      overrides: [
        databaseProvider.overrideWithValue(database),
        hermesE2eGatewaysProvider.overrideWith((_) => discovery.future),
      ],
    );
    addTearDown(database.close);
    addTearDown(container.dispose);
    container.read(localDataIdentityProvider.notifier).setForTesting(identity);
    container.listen(hermesE2eGatewaysProvider, (_, _) {});
    final vault = container.read(hermesMediaVaultProvider);
    expect(vault, isNotNull);

    // Discovery finishing must not cancel admitted account-media work.
    discovery.complete({});
    await container.pump();
    expect(container.read(hermesMediaVaultProvider), same(vault));
  });
}
