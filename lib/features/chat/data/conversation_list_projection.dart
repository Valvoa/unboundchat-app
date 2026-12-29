// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;

import '../../../core/database/database.dart';
import '../../../core/database/tables.dart';
import '../../../core/errors/exceptions.dart';
import '../../../services/logging/app_logger.dart';
import '../../../services/logging/log_events.dart';
import '../../../services/logging/log_fields.dart';
import '../domain/conversation_list_item.dart';
import '../../e2e/data/verified_engine_snapshot_diagnostics.dart';
import 'conversation_list_metrics.dart';
import 'conversation_list_visibility_sql.dart';
import 'conversation_list_preview_cache.dart';
import 'conversation_store_watch.dart';

/// Row failures already reported in this process, by `id:stage:field`. The list
/// re-emits on every write, so each bad row is logged once, not per frame.
final Set<String> _reportedRowFailures = <String>{};

void _reportInvalidField(QueryRow row, String field) {
  final key = '${row.data['id']}:fields:$field';
  if (!_reportedRowFailures.add(key)) return;
  final kind = row.data['kind'];
  AppLogger.instance.event(
    LogEvents.chatConversationListRowDegraded,
    fields: {
      'errorCode': LogValue.errorCode(
        AppErrorCode.conversationListFieldsInvalid,
      ),
      'stage': LogValue.token('fields'),
      'field': LogValue.token(field),
      'fieldType': LogValue.token(_storageType(row.data[field])),
      'kind': LogValue.token(
        kind == 'local' || kind == 'hermesRelay' ? kind as String : 'unknown',
      ),
      'activityType': LogValue.token(_storageType(row.data['activity_at'])),
      'idType': LogValue.token(_storageType(row.data['id'])),
      'titleType': LogValue.token(_storageType(row.data['title'])),
    },
    error: const ConversationListFieldsInvalidException(),
  );
}

// Optional metadata may be absent or from a newer writer. Do not cast a bad
// value and lose the entire saved chat; report its field and use its default.
String? _fieldText(
  QueryRow row,
  String field, {
  bool required = false,
  Set<String>? allowed,
}) {
  final value = row.data[field];
  if (value is String && (allowed == null || allowed.contains(value))) {
    return value;
  }
  if (value != null || required) {
    _reportInvalidField(row, field);
  }
  return null;
}

String _storageType(Object? value) => switch (value) {
  null => 'null',
  int() => 'int',
  double() => 'real',
  String() => 'text',
  List<int>() => 'blob',
  _ => 'other',
};

/// Activity is Unix seconds. Older or synced rows may hold a real or an
/// ISO-8601 text value; those still sort and show instead of vanishing.
DateTime _activityAt(Object? value) => switch (value) {
  int() => DateTime.fromMillisecondsSinceEpoch(value * 1000),
  double() => DateTime.fromMillisecondsSinceEpoch((value * 1000).round()),
  String() =>
    int.tryParse(value) != null
        ? DateTime.fromMillisecondsSinceEpoch(int.parse(value) * 1000)
        : DateTime.parse(value),
  _ => throw StateError('conversation_activity_missing'),
};

// Only a thread's date title reads this, so a bad stored value is reported
// and falls back to activity rather than hiding the saved chat.
DateTime _createdAt(QueryRow row, DateTime activityAt) {
  final value = row.data['created_at'];
  final parsed = switch (value) {
    int() => DateTime.fromMillisecondsSinceEpoch(value * 1000),
    double() => DateTime.fromMillisecondsSinceEpoch((value * 1000).round()),
    String() => switch (int.tryParse(value)) {
      final int seconds => DateTime.fromMillisecondsSinceEpoch(seconds * 1000),
      null => DateTime.tryParse(value),
    },
    _ => null,
  };
  if (parsed == null) _reportInvalidField(row, 'created_at');
  return parsed ?? activityAt;
}

/// One database projection; filters never merge separately sorted engine lists.
final class ConversationListProjection {
  ConversationListProjection(
    this.db, {
    @visibleForTesting PreviewRunner? runPreviews,
  }) : _runPreviews = runPreviews {
    AppLogger.instance.event(
      LogEvents.chatListProjectionStarted,
      fields: {
        'previewCache': LogValue.flag(true),
        'coalesced': LogValue.flag(true),
        'previewWorker': LogValue.flag(runPreviews == null),
      },
    );
  }
  final AppDatabase db;
  final _metrics = ConversationListMetrics();
  final _previews = ConversationListPreviewCache();
  final PreviewRunner? _runPreviews;

  /// Unfiltered by default so bookkeeping retains empty agent rows.
  /// Visible lists and search explicitly request [hideEmptyAgentChats].
  /// Search is a literal local substring, including archived saved messages.
  Stream<List<ConversationListItem>> watch({
    bool hideEmptyAgentChats = false,
    bool archived = false,
    bool includeArchived = false,
    String? search,
    Set<int> unread = const {},
    Map<int, String?> hermesPreviews = const {},
    Map<String, String> modelLabels = const {},
    Map<String, String> agentLabels = const {},
    bool favoritesOnly = false,
    int? folderId,
    int? projectId,
  }) {
    final searching = search != null && search.trim().isNotEmpty;
    final needle =
        '%${(search ?? '').trim().replaceAll('\\', '\\\\').replaceAll('%', '\\%').replaceAll('_', '\\_')}%';
    var queryDuration = Duration.zero;
    var triggerKind = 'subscription';
    var changedTables = 0;
    var tableKindsMask = 0;
    var emission = 0;
    // Activity always follows the latest row, even when its tool/system text
    // is ineligible for a preview. Healthy local rows reuse that same lookup.
    final query = db.customSelect(
      conversationListQuerySql(
        hideEmptyAgentChats: hideEmptyAgentChats,
        searching: searching,
        archived: archived,
        includeArchived: includeArchived,
        favoritesOnly: favoritesOnly,
        folderId: folderId,
        projectId: projectId,
      ),
      variables: [
        if (folderId != null) Variable(folderId),
        if (projectId != null) Variable(projectId),
        if (searching) ...[Variable(needle), Variable(needle)],
      ],
      readsFrom: {
        db.conversations,
        db.messages,
        db.hermesChannelBindings,
        db.hermesGatewayAccounts,
        db.conversationListStates,
        db.hermesConversationMutations,
      },
    );
    return watchConversationStore(
      db,
      TableUpdateQuery.onAllTables([
        db.conversations,
        db.messages,
        db.hermesChannelBindings,
        db.hermesGatewayAccounts,
        db.conversationListStates,
        db.hermesConversationMutations,
      ]),
      () async {
        final timer = Stopwatch()..start();
        try {
          return await query.get();
        } finally {
          queryDuration = timer.elapsed;
        }
      },
      coalesce: true,
      onRead: (changes) {
        triggerKind = changes.isEmpty ? 'subscription' : 'table_update';
        changedTables = changes.length;
        // Bit order: conversations, messages, bindings, gateways, list state,
        // mutations. Unknown names are never copied into exported diagnostics.
        final kinds = <TableInfo>[
          db.conversations,
          db.messages,
          db.hermesChannelBindings,
          db.hermesGatewayAccounts,
          db.conversationListStates,
          db.hermesConversationMutations,
        ];
        tableKindsMask = 0;
        for (var i = 0; i < kinds.length; i++) {
          if (changes.any(
            (change) => change.table == kinds[i].actualTableName,
          )) {
            tableKindsMask |= 1 << i;
          }
        }
      },
      equivalent: (previous, next) {
        final same = sameQueryRows(previous, next);
        if (same) {
          _metrics.unchanged(
            query: queryDuration,
            rows: next.length,
            trigger: triggerKind,
            changedTables: changedTables,
            tableKindsMask: tableKindsMask,
          );
        }
        return same;
      },
    ).asyncMap((rows) async {
      final computationsBefore = _previews.computations;
      final workerTimer = Stopwatch()..start();
      await _previews.prepare([
        for (final row in rows)
          if (row.data['kind'] == 'local' &&
              row.data['id'] is int &&
              row.data['preview'] is String)
            (
              id: row.read<int>('id'),
              messageId: row.readNullable<int>('preview_id'),
              raw: row.read<String>('preview'),
            ),
      ], run: _runPreviews);
      workerTimer.stop();
      final mappingTimer = Stopwatch()..start();
      final previewTimer = Stopwatch();
      final items = <ConversationListItem>[];
      for (final row in rows) {
        var stage = 'id';
        try {
          final id = row.read<int>('id');
          stage = 'kind';
          final kind = _fieldText(
            row,
            'kind',
            required: true,
            allowed: const {'local', 'hermesRelay'},
          );
          final hermes = kind == 'hermesRelay';
          stage = 'preview';
          final raw = row.readNullable<String>('preview');
          previewTimer.start();
          // The shared Hermes reader owns lookback. While it loads, keep the
          // existing empty state instead of exposing the unclassified raw row.
          final preview = hermes
              ? hermesPreviews[id]
              : raw == null
              ? null
              : _previews.preview(
                  id,
                  row.readNullable<int>('preview_id'),
                  raw,
                  hermes: hermes,
                );
          previewTimer.stop();
          stage = 'activity';
          final activityAt = _activityAt(row.data['activity_at']);
          stage = 'fields';
          final createdAt = _createdAt(row, activityAt);
          final model = _fieldText(row, 'model_id');
          final provider = _fieldText(row, 'provider_id');
          final gatewayId = hermes ? _fieldText(row, 'gateway_id') : null;
          items.add(
            ConversationListItem(
              localConversationId: id,
              kind: hermes
                  ? ConversationKind.hermesRelay
                  : ConversationKind.local,
              title: _fieldText(row, 'title', required: true) ?? '',
              engineLabel: hermes
                  ? _agentEngineLabel(row, agentLabels[gatewayId])
                  : modelLabels['$provider:$model'] ?? model ?? '',
              agentGatewayId: gatewayId,
              activityAt: activityAt,
              createdAt: createdAt,
              preview: preview,
              unread: unread.contains(id),
              archived: row.data['archived_at'] != null,
              availability: !hermes
                  ? kind == 'local'
                        ? ConversationListAvailability.available
                        : ConversationListAvailability.unknown
                  : switch (_fieldText(
                      row,
                      'binding_availability',
                      allowed: const {
                        'missing',
                        'archived',
                        'available',
                        'unknown',
                      },
                    )) {
                      'missing' => ConversationListAvailability.missing,
                      'archived' => ConversationListAvailability.unavailable,
                      _
                          when _fieldText(
                                row,
                                'gateway_availability',
                                allowed: const {
                                  'available',
                                  'unavailable',
                                  'unknown',
                                },
                              ) ==
                              'unavailable' =>
                        ConversationListAvailability.unavailable,
                      'available' => ConversationListAvailability.available,
                      _ => ConversationListAvailability.unknown,
                    },
              origin: switch (_fieldText(
                row,
                'origin',
                allowed: const {'legacy', 'user', 'agent_thread', 'cron'},
              )) {
                'legacy' => ConversationListOrigin.legacy,
                'user' => ConversationListOrigin.user,
                'agent_thread' => ConversationListOrigin.agentThread,
                'cron' => ConversationListOrigin.cron,
                _ => null,
              },
              pendingMutation: switch (_fieldText(
                row,
                'mutation_kind',
                allowed: const {'rename', 'delete'},
              )) {
                'rename' => ConversationListPendingMutation.rename,
                'delete' => ConversationListPendingMutation.delete,
                _ => null,
              },
              parentConversationId: row.data['parent_id'] is int
                  ? row.data['parent_id'] as int
                  : null,
            ),
          );
        } catch (error) {
          previewTimer.stop();
          // Keep healthy saved chats reachable; never rewrite the bad row.
          final key = '${row.data['id']}:$stage:';
          if (_reportedRowFailures.add(key)) {
            final kind = row.data['kind'];
            AppLogger.instance.event(
              LogEvents.chatConversationListRowDegraded,
              fields: {
                'errorCode': LogValue.errorCode(
                  AppErrorCode.conversationListRowInvalid,
                ),
                'stage': LogValue.token(stage),
                'kind': LogValue.token(
                  kind == 'local' || kind == 'hermesRelay'
                      ? kind as String
                      : 'unknown',
                ),
                'activityType': LogValue.token(
                  _storageType(row.data['activity_at']),
                ),
                'idType': LogValue.token(_storageType(row.data['id'])),
                'titleType': LogValue.token(_storageType(row.data['title'])),
              },
              error: error,
            );
          }
        }
      }
      _metrics.record(
        query: queryDuration,
        preview: previewTimer.elapsed,
        mapping: mappingTimer.elapsed,
        rows: rows.length,
        computed: _previews.computations - computationsBefore,
        worker: workerTimer.elapsed,
        trigger: emission++ == 0 ? 'subscription' : triggerKind,
        changedTables: changedTables,
        tableKindsMask: tableKindsMask,
      );
      return List.unmodifiable(items);
    });
  }

  /// Archive changes only device-local list state, never activity or sync.
  Future<void> setArchived(int id, {required bool archived}) =>
      db.transaction(() async {
        final conversation =
            await (db.select(db.conversations)
                  ..where((t) => t.id.equals(id) & t.isDeleted.equals(false)))
                .getSingleOrNull();
        if (conversation == null) throw StateError('conversation_not_found');
        await db
            .into(db.conversationListStates)
            .insertOnConflictUpdate(
              ConversationListStatesCompanion.insert(
                conversationId: Value(id),
                archivedAt: Value(archived ? DateTime.now() : null),
              ),
            );
      });
}

String _agentEngineLabel(QueryRow row, String? label) =>
    label ??
    readVerifiedEngineSnapshot(
      _fieldText(row, 'agent_settings'),
    )?.presentationProfile.label ??
    _fieldText(row, 'display_label') ??
    'Hermes';

/// SQL shared by Home and search; exposed so query-plan contracts inspect the
/// production statement rather than a simplified copy.
///
/// An agent or scheduled thread with no saved parent falls back to its root
/// chat: the relay opens every agent thread under its root, and clears the
/// parent when a scheduled job's first delivery takes the thread over.
@visibleForTesting
String conversationListQuerySql({
  bool hideEmptyAgentChats = false,
  bool searching = false,
  bool archived = false,
  bool includeArchived = false,
  bool favoritesOnly = false,
  int? folderId,
  int? projectId,
}) =>
    '''
SELECT c.id, c.kind, c.title, c.model_id, c.provider_id, c.agent_settings,
  c.created_at,
  CASE WHEN c.kind = 'local' THEN COALESCE(latest.created_at, c.created_at)
       ELSE c.updated_at END AS activity_at,
  s.archived_at, g.display_label, g.gateway_id, g.availability AS gateway_availability,
  b.availability AS binding_availability, b.origin, pc.id AS parent_id,
  (SELECT mu.kind FROM hermes_conversation_mutations mu
   WHERE mu.conversation_id=c.id AND mu.last_outcome IN ('pending','unknown')
   ORDER BY mu.created_at DESC, mu.client_action_id DESC LIMIT 1) AS mutation_kind,
  preview.id AS preview_id, preview.content AS preview
FROM conversations c
LEFT JOIN messages latest ON latest.id = (
  SELECT m.id FROM messages m WHERE m.conversation_id=c.id AND m.is_deleted=0
  ORDER BY m.created_at DESC, m.id DESC LIMIT 1
)
LEFT JOIN messages preview ON preview.id = CASE
  WHEN c.kind='hermesRelay' THEN NULL
  WHEN latest.role IN ('user', 'assistant')
    AND NOT (latest.role='assistant' AND latest.tool_calls IS NOT NULL
      AND trim(latest.content)='') THEN latest.id
  ELSE (
  SELECT m.id FROM messages m WHERE m.conversation_id=c.id AND m.is_deleted=0
    AND m.role IN ('user', 'assistant')
    AND NOT (m.role='assistant' AND m.tool_calls IS NOT NULL AND trim(m.content)='')
  ORDER BY m.created_at DESC, m.id DESC LIMIT 1
) END
LEFT JOIN hermes_channel_bindings b ON b.conversation_id=c.id
LEFT JOIN hermes_gateway_accounts g ON g.id=b.gateway_account_id
LEFT JOIN hermes_channel_bindings pb ON b.remote_parent_known=1
  AND pb.gateway_account_id=b.gateway_account_id
  AND pb.channel_id=COALESCE(b.remote_parent_channel_id,
    CASE WHEN b.route_kind='thread' AND b.origin IN ('agent_thread','cron')
      THEN b.root_channel_id END)
  AND pb.channel_id<>b.channel_id
  AND pb.remote_deleted_at IS NULL
LEFT JOIN conversations pc ON pc.id=pb.conversation_id AND pc.is_deleted=0
LEFT JOIN conversation_list_states s ON s.conversation_id=c.id
WHERE c.is_deleted=0 AND b.remote_deleted_at IS NULL
  ${hideEmptyAgentChats ? 'AND $visibleConversationSql' : ''}
  ${searching || includeArchived
        ? ''
        : archived
        ? 'AND s.archived_at IS NOT NULL'
        : 'AND s.archived_at IS NULL'}
  ${favoritesOnly ? 'AND c.is_bookmarked=1' : ''}
  ${folderId != null ? 'AND c.folder_id=?' : ''}
  ${projectId != null ? "AND c.project_id=? AND c.kind='local'" : ''}
  ${searching ? "AND (c.title LIKE ? ESCAPE '\\' OR EXISTS (SELECT 1 FROM messages found WHERE found.conversation_id=c.id AND found.is_deleted=0 AND found.content LIKE ? ESCAPE '\\'))" : ''}
ORDER BY activity_at DESC, c.id DESC
''';
