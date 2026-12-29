// SPDX-License-Identifier: MIT
import 'package:supabase_flutter/supabase_flutter.dart';

import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import '../logging/recovery_diagnostics.dart';
import 'sync_identity_guard.dart';

/// Check if the cloud has any sync data for this user
Future<bool> hasCloudData({
  required SupabaseClient supabase,
  required User? Function() currentUser,
  required SyncIdentityGuard ownershipGuard,
  required Future<bool> Function() ensureCurrentResetGeneration,
}) async {
  final userId = currentUser()?.id;
  if (userId == null) return false;
  ownershipGuard.requireOwnedAuthenticatedPartition();
  if (!await ensureCurrentResetGeneration()) return false;

  try {
    // Check if any non-deleted conversations exist
    final result = await supabase
        .from('sync_conversations')
        .select('id')
        .eq('user_id', userId)
        .eq('is_deleted', false)
        .limit(1);

    return (result as List).isNotEmpty;
  } catch (e) {
    AppLogger.instance.event(
      LogEvents.syncCloudAccountDegraded,
      fields: {'stage': LogValue.token('data_presence')},
      error: e,
    );
    return false;
  }
}

/// Authoritatively checks every remotely synced data table for this account.
///
/// Unlike [hasCloudData], this includes tombstones and fails closed: network,
/// authorization, or schema errors are surfaced to the caller instead of
/// being misreported as an empty account.
Future<bool> hasAnyRemoteSyncRows({
  required SupabaseClient supabase,
  required User? Function() currentUser,
  required SyncIdentityGuard ownershipGuard,
  required Future<bool> Function({
    required bool signOutOnMismatch,
    required bool allowSameIdentityTransition,
  })
  ensureCurrentResetGeneration,
  required Future<T> Function<T>(
    Future<T> Function() operation, {
    required String operationName,
    Duration? within,
  })
  boundedAuthRead,
  required Duration Function() readBudget,
  required AppLogger? diagnosticLogger,
}) async {
  final elapsed = Stopwatch()..start();
  if (currentUser() == null) {
    throw StateError('Remote sync inventory requires authentication');
  }
  final userId = ownershipGuard
      .requirePartitionOwnerDuringSameIdentityTransition();
  if (!await ensureCurrentResetGeneration(
    signOutOnMismatch: false,
    allowSameIdentityTransition: true,
  )) {
    return false;
  }

  const tables = <String>[
    'sync_folders',
    'sync_conversations',
    'sync_messages',
    'sync_tool_data',
    'sync_cost_events',
    'sync_agent_memories',
    'sync_agent_runs',
    'sync_agent_skills',
    'sync_conversation_preferences',
    'sync_agent_skill_files',
    'sync_tasks',
    'sync_workspace_files',
    'sync_attachments',
  ];
  for (final table in tables) {
    final rows = await traceRecoveryStage<List<dynamic>>(
      operation: RecoveryDiagnosticOperation.legacyGuestSyncConfirmation,
      stage: 'inventory_$table',
      totalElapsed: elapsed,
      logger: diagnosticLogger,
      action: () => boundedAuthRead(
        () => supabase.from(table).select('id').eq('user_id', userId).limit(1),
        operationName: 'remote_inventory_$table',
        // Guest-workspace confirmation is an interactive cutover. Preserve
        // its former five-second per-table ceiling when policy is looser.
        within: readBudget(),
      ),
    );
    if (rows.isNotEmpty) return true;
  }

  final profile = await traceRecoveryStage<Map<String, dynamic>?>(
    operation: RecoveryDiagnosticOperation.legacyGuestSyncConfirmation,
    stage: 'inventory_user_sync_profiles',
    totalElapsed: elapsed,
    logger: diagnosticLogger,
    action: () => boundedAuthRead(
      () => supabase
          .from('user_sync_profiles')
          .select(
            'encrypted_api_keys, encrypted_model_settings, '
            'encrypted_web_search_settings, encrypted_title_gen_settings, '
            'encrypted_system_prompts, encrypted_chat_retention_settings',
          )
          .eq('id', userId)
          .maybeSingle(),
      operationName: 'remote_inventory_profile',
      // Keep the interactive confirmation probe's existing five-second cap.
      within: readBudget(),
    ),
  );
  if (profile == null) return false;
  return const [
    'encrypted_api_keys',
    'encrypted_model_settings',
    'encrypted_web_search_settings',
    'encrypted_title_gen_settings',
    'encrypted_system_prompts',
    'encrypted_chat_retention_settings',
  ].any((column) => profile[column] != null);
}
