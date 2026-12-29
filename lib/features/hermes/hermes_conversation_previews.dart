// SPDX-License-Identifier: MIT
import 'dart:collection';
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter/foundation.dart' show mapEquals;
import 'package:drift/drift.dart';
import '../chat/data/conversation_store_watch.dart';
import '../../core/errors/exceptions.dart';
import '../e2e/data/history_import_provider.dart';
import '../../services/logging/log_events.dart';
import '../../services/logging/log_fields.dart';
import '../chat/domain/hermes_home_notice.dart';
import '../chat/data/conversation_list_metrics.dart';
import '../../core/performance/ui_work_context.dart';

import '../../core/database/database_provider.dart';
import '../../core/database/database.dart';
import '../../core/utils/markdown_plain_text.dart';
import '../../shared/providers/app_localizations_provider.dart';
import '../../l10n/app_localizations.dart';
import '../chat/domain/hermes_preview_body.dart';
import '../chat/domain/hermes_tool_activity.dart';
import '../chat/domain/math_preview_text.dart';

/// Provenance rides the existing list query, including imported empty chats.
/// Keeping the map interface preserves the existing preview consumers.
class HermesConversationPreviews extends UnmodifiableMapView<int, String?> {
  HermesConversationPreviews(super.map, Map<int, String> sources)
    : importedSources = Map.unmodifiable(sources);
  final Map<int, String> importedSources;
}

final hermesConversationImportedSourcesProvider =
    Provider.autoDispose<AsyncValue<Map<int, String>>>(
      (ref) => ref
          .watch(hermesConversationPreviewsProvider)
          .whenData(
            (data) => data is HermesConversationPreviews
                ? data.importedSources
                : const <int, String>{},
          ),
    );

/// One shared, bounded projection for the chat list and desktop sidebar.
/// Healthy channels read one text row. Progress-only tails look back in bounded
/// pages without retaining transcripts or loading media bytes. Ordering mirrors
/// the Hermes transcript's relay/device clock for both Simple and decrypted E2E.
final hermesConversationPreviewsProvider =
    StreamProvider.autoDispose<Map<int, String?>>((ref) {
      final db = ref.watch(databaseProvider);
      final diagnostics = ref.watch(hermesHistoryImportDiagnosticsProvider);
      final l10n = ref.watch(appLocalizationsProvider);
      final tables = <TableInfo>{
        db.conversations,
        db.messages,
        db.hermesMessageBindings,
        db.hermesChannelBindings,
        db.hermesMessageMedia,
        db.hermesMediaAssets,
      };
      var provenanceFailed = false;
      String? source(String? settings) {
        if (settings == null) return null;
        try {
          final history =
              (jsonDecode(settings) as Map<String, dynamic>)['historyImport'];
          if (history == null) return null;
          if (history is! Map ||
              history['readOnly'] is! bool ||
              history['importedFrom'] is! String) {
            throw const FormatException('history_import_provenance');
          }
          return history['readOnly'] == true
              ? history['importedFrom'] as String
              : null;
          // log-hygiene: ignore injected diagnostics emits api.history_import.failed below
        } catch (error) {
          if (!provenanceFailed) {
            provenanceFailed = true;
            diagnostics(
              LogEvents.apiHistoryImportFailed,
              fields: {
                'operation': LogValue.token('list_provenance'),
                'errorRuntimeType': LogValue.errorType(error),
                'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
              },
            );
          }
          return null;
        }
      }

      return watchConversationStore(
        db,
        TableUpdateQuery.onAllTables(tables),
        () => _readPreviews(db, l10n, tables, source),
        equivalent: (previous, next) =>
            mapEquals(previous, next) &&
            previous is HermesConversationPreviews &&
            next is HermesConversationPreviews &&
            mapEquals(previous.importedSources, next.importedSources),
        workKind: UiWorkKind.listProjection,
      ).handleError((Object error, StackTrace stack) {
        if (!provenanceFailed) {
          provenanceFailed = true;
          diagnostics(
            LogEvents.apiHistoryImportFailed,
            fields: {
              'operation': LogValue.token('list_provenance'),
              'errorRuntimeType': LogValue.errorType(error),
              'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
            },
          );
        }
        Error.throwWithStackTrace(error, stack);
      });
    });

Future<Map<int, String?>> _readPreviews(
  AppDatabase db,
  AppLocalizations l10n,
  Set<TableInfo> tables,
  String? Function(String?) source,
) async {
  final previews = <int, String?>{};
  final sources = <int, String>{};
  Set<int>? pending;
  var offset = 0;
  var limit = 1;
  var skipped = 0;
  final metrics = HermesPreviewMetrics();
  do {
    final rows = await db
        .customSelect(
          '''
SELECT c.id AS conversation_id, c.agent_settings, m.id AS message_id, m.content, m.role,
  COALESCE(b.relay_created_at_ms, m.created_at * 1000) AS preview_clock,
  b.sequence AS preview_sequence,
  (SELECT a.kind FROM hermes_message_media mm
   JOIN hermes_media_assets a ON a.asset_id = mm.asset_id
     AND a.generation = mm.asset_generation
   WHERE mm.message_binding_id = b.id
   ORDER BY (a.state = 'ready') DESC, mm.id DESC LIMIT 1) AS media_kind
FROM conversations c
LEFT JOIN messages m ON m.id IN (
  SELECT latest.id FROM messages latest
  JOIN hermes_message_bindings lb ON lb.local_message_id = latest.id
  JOIN hermes_channel_bindings cb ON cb.id = lb.channel_binding_id
    AND cb.conversation_id = c.id
  WHERE latest.conversation_id = c.id AND latest.is_deleted = 0
    AND latest.role IN ('user', 'assistant')
    AND NOT (latest.role = 'assistant' AND latest.tool_calls IS NOT NULL
      AND trim(latest.content) = '')
  ORDER BY COALESCE(lb.relay_created_at_ms, latest.created_at * 1000) DESC,
    (lb.sequence IS NULL) DESC, lb.sequence DESC, latest.id DESC
  LIMIT ? OFFSET ?
)
LEFT JOIN hermes_message_bindings b ON b.local_message_id = m.id
WHERE c.kind = 'hermesRelay' AND c.is_deleted = 0
  ${pending == null ? '' : 'AND c.id IN (${List.filled(pending.length, '?').join(',')})'}
ORDER BY c.id, COALESCE(b.relay_created_at_ms, m.created_at * 1000) DESC,
  (b.sequence IS NULL) DESC, b.sequence DESC, m.id DESC
''',
          variables: [
            Variable(limit),
            Variable(offset),
            if (pending != null) ...pending.map(Variable.new),
          ],
          readsFrom: tables,
        )
        .get();
    final counts = <int, int>{};
    final resolved = <int>{};
    for (final row in rows) {
      final id = row.read<int>('conversation_id');
      final importedFrom = source(row.readNullable<String>('agent_settings'));
      if (importedFrom != null) sources[id] = importedFrom;
      previews.putIfAbsent(id, () => null);
      if (row.readNullable<int>('message_id') == null) continue;
      counts.update(id, (n) => n + 1, ifAbsent: () => 1);
      if (resolved.contains(id)) continue;
      final raw = row.read<String>('content');
      final content = row.read<String>('role') == 'assistant'
          ? isStockHermesHomeNotice(raw)
                ? ''
                : hermesPreviewBody(
                    raw,
                    continuesTerminal:
                        hermesPreviewEnvelope(
                          raw,
                        ).trimLeft().startsWith('```') &&
                        await _continuesTerminal(db, row),
                  )
          : raw;
      final preview =
          chatPreviewText(content) ??
          switch (row.readNullable<String>('media_kind')) {
            'image' => l10n.hermesNotificationMediaImage,
            'video' => l10n.hermesNotificationMediaVideo,
            'audio' => l10n.hermesNotificationMediaAudio,
            'voice' => l10n.hermesNotificationMediaVoice,
            'document' => l10n.hermesNotificationMediaDocument,
            _ =>
              content.trim().isNotEmpty &&
                      markdownToPlainText(content, omitUiFences: true).isEmpty
                  ? l10n.message
                  : null,
          };
      if (preview != null) {
        previews[id] = preview;
        resolved.add(id);
      } else {
        skipped++;
      }
    }
    pending = {
      for (final entry in counts.entries)
        if (!resolved.contains(entry.key) && entry.value == limit) entry.key,
    };
    offset += limit;
    limit = 32;
  } while (pending.isNotEmpty);
  metrics.finish(rows: previews.length, skipped: skipped);
  return HermesConversationPreviews(previews, sources);
}

/// Matches the transcript's eight-message lookback across assistant prose,
/// stopping at the previous tool activity or the user's new turn.
Future<bool> _continuesTerminal(AppDatabase db, QueryRow current) async {
  final sequence = current.readNullable<int>('preview_sequence');
  final rows = await db
      .customSelect(
        '''
SELECT m.content, m.role FROM messages m
JOIN hermes_message_bindings b ON b.local_message_id=m.id
WHERE m.conversation_id=? AND m.is_deleted=0
  AND (COALESCE(b.relay_created_at_ms, m.created_at * 1000),
    (b.sequence IS NULL), COALESCE(b.sequence, 0), m.id) < (?, ?, ?, ?)
ORDER BY COALESCE(b.relay_created_at_ms, m.created_at * 1000) DESC,
  (b.sequence IS NULL) DESC, b.sequence DESC, m.id DESC LIMIT 8
''',
        variables: [
          Variable(current.read<int>('conversation_id')),
          Variable(current.read<int>('preview_clock')),
          Variable(sequence == null ? 1 : 0),
          Variable(sequence ?? 0),
          Variable(current.read<int>('message_id')),
        ],
        readsFrom: {db.messages, db.hermesMessageBindings},
      )
      .get();
  for (final row in rows) {
    if (row.read<String>('role') != 'assistant') return false;
    final activity = parseHermesToolActivity(
      hermesPreviewEnvelope(row.read<String>('content')),
    );
    if (activity != null) return activity.endsInTerminalFence;
  }
  return false;
}
