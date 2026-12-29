// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/database/database_provider.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import '../storage/secure_storage_provider.dart';
import '../subscription/subscription_providers.dart';
import '../sync/sync_providers.dart';

/// Read-only access to selected provider, Drift, and prefs state for the
/// agent harness. Whitelisted by design — we never expose secret values
/// (only key NAMES from SecureStorage so the agent can confirm credentials
/// are present without learning them).
class StateInspector {
  StateInspector(this.container);
  final ProviderContainer container;

  /// Whitelist of providers exposed by name. Add entries here as the agent
  /// surfaces new state it needs to inspect.
  Map<String, Object?> _readWhitelistedProvider(String name) {
    switch (name) {
      case 'effectiveProProvider':
        return {'value': container.read(effectiveProProvider)};
      case 'subscriptionStatusProvider':
        final state = container.read(subscriptionStatusProvider);
        return {
          'value': state.maybeWhen(
            data: (s) => {
              'planId': s.planId,
              'status': s.status.name,
              'isPro': s.isPro,
              'expiresAt': s.expiresAt?.toIso8601String(),
            },
            orElse: () => null,
          ),
          'isLoading': state.isLoading,
          'hasError': state.hasError,
        };
      case 'isSyncAuthenticatedProvider':
        return {'value': container.read(isSyncAuthenticatedProvider)};
      case 'isSyncReadyProvider':
        return {'value': container.read(isSyncReadyProvider)};
      case 'syncUserEmailProvider':
        // The synthetic anon-account email itself is non-secret (no
        // recovery info derivable), so it's safe to expose for the
        // sync-lifecycle scenario invariants.
        return {'value': container.read(syncUserEmailProvider)};
      case 'isSyncEncryptionReadyProvider':
        return {'value': container.read(isSyncEncryptionReadyProvider)};
      case 'attachmentSyncEnabledProvider':
        return {'value': container.read(attachmentSyncEnabledProvider)};
      case 'syncStatusProvider':
        final svc = container.read(syncServiceProvider);
        final s = svc.currentStatus;
        return {
          'value': {
            'state': s.state.name,
            'progress': s.progress,
            'pendingChanges': s.pendingChanges,
            'pendingFolders': s.pendingFolders,
            'pendingConversations': s.pendingConversations,
            'pendingMessages': s.pendingMessages,
            'pendingAttachments': s.pendingAttachments,
            'totalItems': s.totalItems,
            'completedItems': s.completedItems,
            'lastSyncTime': s.lastSyncTime?.toIso8601String(),
            'errorMessage': s.errorMessage,
          },
        };
      default:
        throw 'provider not whitelisted: $name';
    }
  }

  Future<Map<String, dynamic>> readProvider(String name) async {
    return {'name': name, ...(_readWhitelistedProvider(name))};
  }

  // Tables we are willing to dump for inspection. Anything containing PII
  // or credentials stays off this list.
  static const _allowedTables = {
    'folders',
    'system_prompts',
    'conversations',
    'messages',
    'attachments',
    'sync_state',
    'sync_queue',
    'subscription_cache',
    'tool_data',
    'cost_events',
    'agent_runs',
    'agent_run_steps',
  };

  Future<List<Map<String, dynamic>>> queryDb(
    String table, {
    int limit = 50,
  }) async {
    if (!_allowedTables.contains(table)) {
      throw 'table not whitelisted: $table';
    }
    final db = container.read(databaseProvider);
    final clamped = limit.clamp(1, 500);
    final rows = await db
        .customSelect('SELECT * FROM $table LIMIT $clamped')
        .get();
    return rows.map((r) => r.data).toList();
  }

  Future<Object?> readPref(String key) async {
    final prefs = await SharedPreferences.getInstance();
    if (!prefs.containsKey(key)) return null;
    final raw = prefs.get(key);
    return raw;
  }

  /// Targeted query of the ToolData table with optional filters that the
  /// agentic-tools scenario uses to verify a memory_store / task_create /
  /// etc. actually persisted what it expected.
  ///
  /// Filters compose with AND semantics. `tags` does an any-match against
  /// the JSON tag list (matches `ToolDataRepository.queryRecords`).
  Future<List<Map<String, dynamic>>> readToolData({
    int? conversationId,
    String? category,
    bool includeDeleted = false,
    int limit = 50,
  }) async {
    final db = container.read(databaseProvider);
    final clamped = limit.clamp(1, 500);
    final clauses = <String>[];
    final variables = <Variable>[];
    if (conversationId != null) {
      clauses.add('conversation_id = ?');
      variables.add(Variable.withInt(conversationId));
    }
    if (category != null) {
      clauses.add('category = ?');
      variables.add(Variable.withString(category));
    }
    if (!includeDeleted) {
      clauses.add('is_deleted = 0');
    }
    final where = clauses.isEmpty ? '' : 'WHERE ${clauses.join(' AND ')}';
    final sql =
        'SELECT * FROM tool_data $where '
        'ORDER BY created_at DESC LIMIT $clamped';
    final rows = await db.customSelect(sql, variables: variables).get();
    return rows.map((r) => r.data).toList();
  }

  /// Targeted query of the CostEvents table for the pricing-usage scenario.
  /// Lets the agent verify that a specific message produced a cost event,
  /// or that a `generationId` was correctly deduplicated.
  Future<List<Map<String, dynamic>>> readCostEvents({
    String? conversationSyncId,
    String? messageSyncId,
    String? generationId,
    String? modelId,
    int limit = 50,
  }) async {
    final db = container.read(databaseProvider);
    final clamped = limit.clamp(1, 500);
    final clauses = <String>[];
    final variables = <Variable>[];
    if (conversationSyncId != null) {
      clauses.add('conversation_sync_id = ?');
      variables.add(Variable.withString(conversationSyncId));
    }
    if (messageSyncId != null) {
      clauses.add('message_sync_id = ?');
      variables.add(Variable.withString(messageSyncId));
    }
    if (generationId != null) {
      clauses.add('generation_id = ?');
      variables.add(Variable.withString(generationId));
    }
    if (modelId != null) {
      clauses.add('model_id = ?');
      variables.add(Variable.withString(modelId));
    }
    final where = clauses.isEmpty ? '' : 'WHERE ${clauses.join(' AND ')}';
    final sql =
        'SELECT * FROM cost_events $where '
        'ORDER BY created_at DESC LIMIT $clamped';
    final rows = await db.customSelect(sql, variables: variables).get();
    return rows.map((r) => r.data).toList();
  }

  /// Sum authoritative cost and report search_cost as a separate breakdown.
  /// Useful for the pricing-usage scenario's "spent X since baseline" check.
  Future<Map<String, dynamic>> sumCostEvents({
    String? conversationSyncId,
    DateTime? sinceCreatedAt,
  }) async {
    final db = container.read(databaseProvider);
    final clauses = <String>[];
    final variables = <Variable>[];
    if (conversationSyncId != null) {
      clauses.add('conversation_sync_id = ?');
      variables.add(Variable.withString(conversationSyncId));
    }
    if (sinceCreatedAt != null) {
      clauses.add('created_at >= ?');
      variables.add(Variable.withDateTime(sinceCreatedAt));
    }
    final where = clauses.isEmpty ? '' : 'WHERE ${clauses.join(' AND ')}';
    final sql =
        'SELECT '
        'COALESCE(SUM(cost), 0.0) AS total_cost, '
        'COALESCE(SUM(search_cost), 0.0) AS total_search_cost, '
        'COUNT(*) AS event_count '
        'FROM cost_events $where';
    final row = await db.customSelect(sql, variables: variables).getSingle();
    return {
      'totalCost': row.read<double>('total_cost'),
      'totalSearchCost': row.read<double>('total_search_cost'),
      'eventCount': row.read<int>('event_count'),
    };
  }

  /// SecureStorage exposes only the names of configured API providers,
  /// never the underlying values. The agent can confirm credentials are
  /// configured without learning them.
  Future<List<String>> listConfiguredProviders() async {
    try {
      final svc = container.read(secureStorageProvider);
      final providers = await svc.getConfiguredProviders();
      return providers.map((p) => p.name).toList()..sort();
    } catch (e) {
      AppLogger.instance.event(
        LogEvents.toolsHarnessDegraded,
        fields: {
          'operation': LogValue.token('state_inspect'),
          'phase': LogValue.token('configured_providers'),
        },
        error: e,
        localErrorDetail: true,
      );
      return const [];
    }
  }
}
