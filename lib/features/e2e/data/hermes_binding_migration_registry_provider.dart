// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/config/supabase_providers.dart';
import '../../../core/local_data/local_data_identity.dart';
import '../../../services/hermes/hermes_binding_migration_registry.dart';
import '../../../services/hermes/supabase_hermes_binding_migration_registry.dart';

/// Guest remains local; account changes retire in-flight reads and writers.
final hermesBindingMigrationRegistryProvider =
    Provider<HermesBindingMigrationRegistry?>((ref) {
      final identity = ref.watch(localDataIdentityProvider);
      if (identity.isGuest) return null;
      if (!ref.watch(supabaseReadyProvider)) {
        return HermesBindingMigrationRegistry(
          ownerId: identity.userId!,
          requireCurrent: () {},
          loadRows: () async =>
              throw StateError('Account registry unavailable'),
          seedRow: (_, _) async =>
              throw StateError('Account registry unavailable'),
        );
      }
      // The client reads its current JWT for each request. Token refresh must
      // not replace the protected gateway store or interrupt its runtimes.
      final client = ref.watch(supabaseClientProvider);
      var active = true;
      ref.onDispose(() => active = false);
      void requireCurrent() {
        if (!active ||
            !ref.mounted ||
            ref.read(localDataIdentityProvider) != identity ||
            ref.read(localDataPartitionAccessProvider) !=
                LocalDataPartitionAccess.ready ||
            client.auth.currentUser?.id != identity.userId) {
          throw StateError('Binding migration registry owner retired');
        }
      }

      return supabaseHermesBindingMigrationRegistry(
        client: client,
        ownerId: identity.userId!,
        requireCurrent: requireCurrent,
      );
    });
