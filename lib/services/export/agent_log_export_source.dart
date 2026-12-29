// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

import '../../core/database/database.dart';
import '../../core/errors/exceptions.dart';
import '../../features/workspace/domain/workspace_file_store.dart';
import '../../features/workspace/domain/workspace_path.dart';
import '../agent/trace/agent_trace.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';

/// Captures durable rows without changing the agent database or trace contract.
class AgentLogExportSource {
  /// Uses the caller's account-bound graph.
  const AgentLogExportSource(this.db, this.reader, this.files);

  /// Captured database owner.
  final AppDatabase db;

  /// Private trace reader, including delegated runs.
  final AgentTraceReader reader;

  /// Existing scoped file reader for spilled tool text.
  final Future<WorkspaceFileStore> Function() files;

  /// Reads a chat, or one run plus its descendants, at the current snapshot.
  Future<Map<String, Object?>> load({int? conversationId, int? runId}) async {
    if (conversationId == null && runId == null) {
      throw ArgumentError('A chat or run is required');
    }
    final runs = await db.transaction(() async {
      final roots =
          await (db.select(db.agentRuns)..where(
                (r) => runId != null
                    ? r.id.equals(runId)
                    : r.conversationId.equals(conversationId!),
              ))
              .get();
      if (runId == null) {
        final occurrences =
            await (db.select(db.agentScheduleOccurrences).join([
                  innerJoin(
                    db.agentScheduleJobs,
                    db.agentScheduleJobs.id.equalsExp(
                      db.agentScheduleOccurrences.jobId,
                    ),
                  ),
                ])..where(
                  db.agentScheduleJobs.conversationId.equals(conversationId!),
                ))
                .get();
        final scheduledIds = occurrences
            .map((row) => row.readTable(db.agentScheduleOccurrences).runId)
            .whereType<int>()
            .toSet();
        if (scheduledIds.isNotEmpty) {
          final scheduled = await (db.select(
            db.agentRuns,
          )..where((r) => r.id.isIn(scheduledIds))).get();
          final existing = roots.map((r) => r.id).toSet();
          roots.addAll(scheduled.where((r) => !existing.contains(r.id)));
        }
      }
      final result = [...roots];
      var frontier = roots.map((r) => r.id).toSet();
      while (frontier.isNotEmpty) {
        final children = await (db.select(
          db.agentRuns,
        )..where((r) => r.parentRunId.isIn(frontier))).get();
        final seen = result.map((r) => r.id).toSet();
        final fresh = children.where((r) => !seen.contains(r.id)).toList();
        result.addAll(fresh);
        frontier = fresh.map((r) => r.id).toSet();
      }
      return result;
    });
    var selectedChatId = conversationId ?? runs.firstOrNull?.conversationId;
    var ancestor = runs.firstOrNull;
    final ancestors = <int>{};
    while (selectedChatId == null) {
      final parentId = ancestor?.parentRunId;
      if (parentId == null || !ancestors.add(parentId)) break;
      ancestor = await (db.select(
        db.agentRuns,
      )..where((r) => r.id.equals(parentId))).getSingleOrNull();
      selectedChatId = ancestor?.conversationId;
    }
    if (selectedChatId == null && runs.isNotEmpty) {
      final links =
          await (db.select(db.agentScheduleOccurrences).join([
                innerJoin(
                  db.agentScheduleJobs,
                  db.agentScheduleJobs.id.equalsExp(
                    db.agentScheduleOccurrences.jobId,
                  ),
                ),
              ])..where(
                db.agentScheduleOccurrences.runId.isIn({
                  runs.first.id,
                  ...ancestors,
                }),
              ))
              .get();
      final chats = links
          .map((r) => r.readTable(db.agentScheduleJobs).conversationId)
          .whereType<int>()
          .toSet();
      if (chats.length == 1) selectedChatId = chats.single;
    }
    final chatId = selectedChatId;
    final conversation = chatId == null
        ? null
        : await (db.select(
            db.conversations,
          )..where((c) => c.id.equals(chatId))).getSingleOrNull();
    // Trace identifiers are opaque. Accept both the legacy local ID and the
    // durable sync ID until every writer has moved to the new trace store.
    final trace = <AgentTraceRecord>[];
    if (runId == null && chatId != null) {
      trace.addAll(await reader.forConversation('$chatId'));
      if (conversation?.syncId != null) {
        trace.addAll(await reader.forConversation(conversation!.syncId!));
      }
    }
    final mapped = <Map<String, Object?>>[];
    final captured = <String>{};
    for (final run in runs) {
      final id = run.syncId ?? '${run.id}';
      final records = <AgentTraceRecord>[
        ...trace.where((r) => r.runId == id || r.runId == '${run.id}'),
        ...await reader.forRun(id),
        if (id != '${run.id}') ...await reader.forRun('${run.id}'),
      ];
      trace.addAll(records);
      final queue = records
          .where((r) => r.kind == AgentTraceKind.childRun)
          .map((r) => r.data['childRunId'])
          .whereType<String>()
          .toList();
      final lookedUp = <String>{id};
      for (var index = 0; index < queue.length; index++) {
        final childId = queue[index];
        if (!lookedUp.add(childId)) continue;
        final childRecords = await reader.forRun(childId);
        trace.addAll(childRecords);
        queue.addAll(
          childRecords
              .where((r) => r.kind == AgentTraceKind.childRun)
              .map((r) => r.data['childRunId'])
              .whereType<String>(),
        );
      }
      final unique = <int, AgentTraceRecord>{for (final r in records) r.seq: r};
      captured.addAll([id, '${run.id}']);
      final steps =
          await (db.select(db.agentRunSteps)
                ..where((s) => s.runId.equals(run.id))
                ..orderBy([
                  (s) => OrderingTerm.asc(s.stepIndex),
                  (s) => OrderingTerm.asc(s.id),
                ]))
              .get();
      final messages =
          await (db.select(db.agentSessionMessages)
                ..where((m) => m.turnRunId.equals(run.id))
                ..orderBy([
                  (m) => OrderingTerm.asc(m.createdAt),
                  (m) => OrderingTerm.asc(m.seq),
                  (m) => OrderingTerm.asc(m.id),
                ]))
              .get();
      final parent = runs.where((r) => r.id == run.parentRunId).firstOrNull;
      mapped.add({
        'id': id,
        if (run.parentRunId != null)
          'parentRunId': parent?.syncId ?? '${run.parentRunId}',
        'start': run.createdAt.toUtc().toIso8601String(),
        'end': run.completedAt?.toUtc().toIso8601String(),
        'stopReason': run.status.name,
        'status': run.status.name,
        'query': run.query,
        'runType': run.runType,
        'answer': run.resultMarkdown,
        'error': run.errorMessage,
        'metadata': run.metadata,
        'records': [for (final record in unique.values) record.toJson()],
        'steps': [
          for (final s in steps)
            {
              'id': s.id,
              'capability': s.capability,
              'index': s.stepIndex,
              'name': s.capability ?? s.title,
              'status': s.status.name,
              'input': s.inputJson,
              'output': s.outputJson,
              'error': s.errorMessage,
              'start': s.startedAt?.toUtc().toIso8601String(),
              'end': s.completedAt?.toUtc().toIso8601String(),
              'createdAt': s.createdAt.toUtc().toIso8601String(),
            },
        ],
        'messages': [
          for (final m in messages)
            {
              'at': m.createdAt.toUtc().toIso8601String(),
              'seq': m.seq,
              'role': m.role,
              'content': m.contentJson,
              'toolCalls': m.toolCallsJson,
              'callId': m.toolCallId,
              'name': m.toolName,
              'reasoning': m.reasoningText,
              'display': m.displayJson,
              'effect': m.effect,
            },
        ],
      });
    }
    // Retained traces can outlive old run rows; do not silently drop them.
    for (final id in trace.map((r) => r.runId).toSet().difference(captured)) {
      final rows = <int, AgentTraceRecord>{
        for (final r in trace.where((r) => r.runId == id)) r.seq: r,
      }.values.toList()..sort((a, b) => a.seq.compareTo(b.seq));
      final parent = runs
          .where(
            (r) =>
                '${r.id}' == rows.first.parentRunId ||
                r.syncId == rows.first.parentRunId,
          )
          .firstOrNull;
      mapped.add({
        'id': id,
        'parentRunId': parent?.syncId ?? rows.first.parentRunId,
        'start': rows.first.at
            .subtract(Duration(milliseconds: rows.first.elapsedMs))
            .toUtc()
            .toIso8601String(),
        'end': rows
            .where((r) => r.kind == AgentTraceKind.runEnded)
            .lastOrNull
            ?.at
            .toUtc()
            .toIso8601String(),
        'records': [for (final r in rows) r.toJson()],
      });
    }
    final costs = runId != null || conversation?.syncId == null
        ? <CostEvent>[]
        : await (db.select(db.costEvents)
                ..where(
                  (c) => c.conversationSyncId.equals(conversation!.syncId!),
                )
                ..orderBy([
                  (c) => OrderingTerm.asc(c.createdAt),
                  (c) => OrderingTerm.asc(c.id),
                ]))
              .get();
    return {
      'chatId': conversation?.syncId ?? chatId?.toString(),
      'runs': mapped,
      'costs': [
        for (final c in costs)
          {
            'at': c.createdAt.toUtc().toIso8601String(),
            'model': c.modelId,
            'cost': c.cost,
            'searchCost': c.searchCost,
            'inputTokens': c.promptTokens,
            'outputTokens': c.completionTokens,
            'generationId': c.generationId,
          },
      ],
      'gaps': [
        if (chatId == null)
          'No chat link was retained; spilled results cannot be located.',
        if (costs.isNotEmpty)
          'Cost events are chat-level; no run attribution is inferred.',
        'Inactive, compressed or deleted transcript rows may be unavailable. Reconstructed tool outcomes without saved status are unknown.',
        'Transcript rows without a saved run link cannot be attributed to a run.',
      ],
      '_conversationId': chatId,
      '_wholeChat': runId == null,
    };
  }

  /// Reads only text spills referenced by the selected runs' calls.
  Future<List<Map<String, Object?>>> spills(
    Map<String, Object?> snapshot,
  ) async {
    final chatId = snapshot['_conversationId'] as int?;
    if (chatId == null) return [];
    final store = await files();
    final scope = WorkspaceScopeBinding(conversationId: chatId);
    final root = WorkspacePath.parse('/chat/.tool_results');
    if (await store.stat(scope, root) == null) return [];
    // The store permits at most 5001 entries and has no paging cursor. Reserve
    // one overflow entry so a bounded export can never claim completeness.
    const entryLimit = 5000;
    final entries = await store.list(scope, root, limit: entryLimit + 1);
    final ids = <String, String?>{};
    void remember(String id) {
      final safe = id.replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '_');
      final path = '/chat/.tool_results/$safe.txt';
      ids[path] = ids.containsKey(path) && ids[path] != id ? null : id;
    }

    for (final run in snapshot['runs'] as List) {
      for (final record in (run as Map)['records'] as List) {
        final id = (record as Map)['callId'];
        if (id is String) {
          remember(id);
        }
      }
      for (final message in run['messages'] as List? ?? []) {
        final id = (message as Map)['callId'];
        if (id is String) {
          remember(id);
        }
      }
    }
    final result = <Map<String, Object?>>[];
    // The scoped reader supports whole-file admission, not prefix reads. Omit
    // oversized spills instead of bypassing its ownership checks to read them.
    const perFileBytes = 64 * 1024 + 512;
    const snapshotBytes = 8 * 1024 * 1024;
    var retainedBytes = 0;
    var omittedCount = 0;
    for (final entry in entries.take(entryLimit)) {
      if (entry.kind != WorkspaceEntryKind.file) continue;
      if (snapshot['_wholeChat'] != true &&
          !ids.containsKey(entry.path.display)) {
        continue;
      }
      final remaining = snapshotBytes - retainedBytes;
      final readLimit = remaining < perFileBytes ? remaining : perFileBytes;
      if (entry.sizeBytes > readLimit || readLimit == 0) {
        omittedCount++;
        continue;
      }
      late final Uint8List bytes;
      try {
        bytes = await store.readBytes(scope, entry.path, maxBytes: readLimit);
      } on WorkspaceException catch (error) {
        // A spill can grow after listing. Only an admission refusal is an
        // omission; other failures propagate to the export's reporting owner.
        if (error.errorCode != AppErrorCode.workspaceTooLarge) rethrow;
        AppLogger.instance.event(
          LogEvents.agentLogExportDegraded,
          fields: {
            'phase': LogValue.token('spill_admission'),
            'errorRuntimeType': LogValue.errorType(error),
            'errorCode': LogValue.errorCode(error.errorCode),
          },
        );
        omittedCount++;
        continue;
      }
      retainedBytes += bytes.length;
      result.add({
        'path': entry.path.display,
        'callId': ids[entry.path.display],
        'content': bytes,
      });
    }
    if (omittedCount > 0) {
      snapshot['gaps'] = [
        ...snapshot['gaps'] as List? ?? const [],
        '$omittedCount saved results omitted by source byte limits '
            '($perFileBytes per file, $snapshotBytes total).',
      ];
      AppLogger.instance.event(
        LogEvents.agentLogExportDegraded,
        fields: {
          'phase': LogValue.token('spill_bytes'),
          'omittedCount': LogValue.count(omittedCount),
          'retainedBytes': LogValue.count(retainedBytes),
          'errorCode': LogValue.errorCode(AppErrorCode.workspaceTooLarge),
          'errorRuntimeType': LogValue.errorType(
            const WorkspaceException(AppErrorCode.workspaceTooLarge),
          ),
        },
      );
    }
    if (entries.length > entryLimit) {
      snapshot['gaps'] = [
        ...snapshot['gaps'] as List? ?? const [],
        'Spill listing capped at $entryLimit entries; '
            '${result.length} saved results included. '
            'Additional saved results may be omitted.',
      ];
      AppLogger.instance.event(
        LogEvents.agentLogExportDegraded,
        fields: {
          'phase': LogValue.token('spill_listing'),
          'entryLimit': LogValue.count(entryLimit),
          'includedCount': LogValue.count(result.length),
          'errorCode': LogValue.errorCode(AppErrorCode.workspaceTooLarge),
          'errorRuntimeType': LogValue.errorType(
            const WorkspaceException(AppErrorCode.workspaceTooLarge),
          ),
        },
      );
    }
    return result;
  }
}
