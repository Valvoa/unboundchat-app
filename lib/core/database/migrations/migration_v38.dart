// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

import '../database.dart';

/// Migration from version 37 to 38 (P113, hub data model): personas absorb
/// model defaults — `system_prompts` gains a nullable `default_model_key`
/// ('providerId:modelId'). Purely additive; existing rows keep null (no
/// model preference), so behavior is unchanged until a user sets one.
Future<void> migrateToV38(Migrator m, AppDatabase db) async {
  if (!await db.tableExists('system_prompts')) return;

  if (!await db.columnExists('system_prompts', 'default_model_key')) {
    await m.addColumn(db.systemPrompts, db.systemPrompts.defaultModelKey);
  }
}
