// SPDX-License-Identifier: MIT
import 'package:supabase_flutter/supabase_flutter.dart';

import 'hermes_binding_migration_registry.dart';

/// Uses the caller's authenticated session and normal account-table RLS.
HermesBindingMigrationRegistry supabaseHermesBindingMigrationRegistry({
  required SupabaseClient client,
  required String ownerId,
  required void Function() requireCurrent,
}) => HermesBindingMigrationRegistry(
  ownerId: ownerId,
  requireCurrent: requireCurrent,
  loadRows: () async {
    requireCurrent();
    const pageSize = 200;
    final rows = <Map<String, dynamic>>[];
    for (var offset = 0; ; offset += pageSize) {
      requireCurrent();
      final page = await client
          .from('hermes_binding_migrations')
          .select(
            'user_id,legacy_binding_id,encrypted_binding_id,revision,state',
          )
          .eq('user_id', ownerId)
          .order('legacy_binding_id')
          .range(offset, offset + pageSize - 1);
      requireCurrent();
      rows.addAll(page);
      if (page.length < pageSize) return rows;
    }
  },
  seedRow: (legacy, encrypted) async {
    requireCurrent();
    // Never update on conflict: a retained retraction wins over every seed,
    // including a second device and a retry after an unknown write outcome.
    await client
        .from('hermes_binding_migrations')
        .upsert(
          {
            'user_id': ownerId,
            'legacy_binding_id': legacy,
            'encrypted_binding_id': encrypted,
            'revision': 1,
            'state': 'active',
          },
          onConflict: 'user_id,legacy_binding_id',
          ignoreDuplicates: true,
        );
  },
);
