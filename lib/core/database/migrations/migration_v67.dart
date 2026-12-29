// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

import '../database.dart';

/// Retains storage identities and uses only authenticated parent evidence.
Future<void> migrateToV67(Migrator m, AppDatabase db) async {
  final bindings = db.hermesChannelBindings;
  final gateways = db.hermesGatewayAccounts;
  for (final column in [
    gateways.displayLabel,
    gateways.conversationTopologyRevision,
  ]) {
    if (!await db.columnExists(gateways.actualTableName, column.$name)) {
      await m.addColumn(gateways, column);
    }
  }
  for (final column in [
    bindings.rootChannelId,
    bindings.threadId,
    bindings.legacyChannelId,
    bindings.routeKind,
    bindings.origin,
    bindings.jobId,
    bindings.remoteRevision,
    bindings.remoteDeletedAt,
    bindings.requestedModelId,
    bindings.requestedProviderId,
    bindings.requestedModelMessageId,
  ]) {
    if (!await db.columnExists(bindings.actualTableName, column.$name)) {
      await m.addColumn(bindings, column);
    }
  }
  await db.customStatement('''
    UPDATE hermes_channel_bindings SET
      legacy_channel_id = channel_id,
      root_channel_id = CASE WHEN remote_parent_known = 1
        THEN COALESCE(remote_parent_channel_id, channel_id) ELSE NULL END,
      thread_id = CASE WHEN remote_parent_known = 1
        AND remote_parent_channel_id IS NOT NULL THEN channel_id ELSE NULL END,
      route_kind = CASE WHEN remote_parent_known = 0 THEN 'legacyUnresolved'
        WHEN remote_parent_channel_id IS NULL THEN 'legacyRoot'
        ELSE 'legacyChild' END
    WHERE remote_revision = 0 AND route_kind = 'legacyUnresolved'
      AND legacy_channel_id IS NULL
  ''');
  if (!await db.tableExists('conversation_list_states')) {
    await m.createTable(db.conversationListStates);
  }
  if (!await db.tableExists('hermes_conversation_mutations')) {
    await m.createTable(db.hermesConversationMutations);
  }
  await db.createConversationListIndexes();
}
