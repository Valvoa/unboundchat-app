// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

/// Device-only agent diagnostics in the account's encrypted database.
/// There is deliberately no sync identity or pending-sync state.
@DataClassName('StoredAgentTraceRecord')
class AgentTraceRecords extends Table {
  /// Run identity shared with the runtime trace contract.
  TextColumn get runId => text()();

  /// Monotonic position within a run.
  IntColumn get seq => integer()();

  /// UTC wall time, used by retention.
  DateTimeColumn get at => dateTime()();

  /// Monotonic time since the run started.
  IntColumn get elapsedMs => integer()();

  /// Trace kind name.
  TextColumn get kind => text()();

  /// Optional outcome name.
  TextColumn get status => text().nullable()();

  /// Optional public tool or model name.
  TextColumn get name => text().nullable()();

  /// Optional call identity.
  TextColumn get callId => text().nullable()();

  /// Optional stable fault code.
  TextColumn get faultCode => text().nullable()();

  /// Local chat identity as supplied by the trace contract.
  TextColumn get conversationId => text().nullable()();

  /// Optional session identity.
  TextColumn get sessionId => text().nullable()();

  /// Parent run for delegated work.
  TextColumn get parentRunId => text().nullable()();

  /// UTF-8 size of the stored JSON, used for exact payload quotas.
  IntColumn get bytes => integer()();

  /// Complete bounded and redacted AgentTraceRecord.toJson().
  TextColumn get json => text()();

  @override
  Set<Column> get primaryKey => {runId, seq};
}
