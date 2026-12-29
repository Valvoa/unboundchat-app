// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:drift/drift.dart';

import '../../../core/database/database.dart' show AppDatabase;
import 'agent_trace.dart';

/// Reads private traces from the same account-encrypted database as chats.
final class DriftAgentTraceReader implements AgentTraceReader {
  /// Binds this reader to one database partition.
  const DriftAgentTraceReader(this._db);

  final AppDatabase _db;

  @override
  Future<List<AgentTraceRecord>> forRun(String runId) async {
    final rows =
        await (_db.select(_db.agentTraceRecords)
              ..where((row) => row.runId.equals(runId))
              ..orderBy([(row) => OrderingTerm.asc(row.seq)]))
            .get();
    return rows.map((row) => _decode(row.json)).toList();
  }

  @override
  Future<List<AgentTraceRecord>> forConversation(String conversationId) async {
    // A child may only carry parentRunId. Walk links even if that parent
    // finished before the child was opened; every child is still its own run.
    final rows = await _db
        .customSelect(
          'WITH RECURSIVE runs(run_id) AS ('
          'SELECT run_id FROM agent_trace_records WHERE conversation_id = ? '
          'UNION SELECT child.run_id FROM agent_trace_records child '
          'JOIN runs parent ON child.parent_run_id = parent.run_id), '
          r"starts AS (SELECT run_id, json_extract(json, '$.at') AS started "
          'FROM agent_trace_records WHERE (run_id, seq) IN ('
          'SELECT run_id, MIN(seq) FROM agent_trace_records GROUP BY run_id)) '
          'SELECT trace.json FROM agent_trace_records trace '
          'JOIN starts ON starts.run_id = trace.run_id '
          'WHERE trace.run_id IN (SELECT run_id FROM runs) '
          'ORDER BY starts.started, trace.run_id, trace.seq',
          variables: [Variable(conversationId)],
          readsFrom: {_db.agentTraceRecords},
        )
        .get();
    return rows.map((row) => _decode(row.read<String>('json'))).toList();
  }

  static AgentTraceRecord _decode(String json) => AgentTraceRecord.fromJson(
    (jsonDecode(json) as Map).cast<String, Object?>(),
  );
}
