// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:uuid/uuid.dart';

import '../../../../core/database/database.dart';
import '../../../../core/database/database_provider.dart';
import 'agent_memory_store_repository.dart';
import 'agent_skill_store_repository.dart';
import 'agent_run_repository.dart';
import '../../../../services/agent/runtime/contracts/session_store.dart';
import '../../../../services/agent/runtime/session/drift_session_store.dart';

final agentLearningJobRepositoryProvider = Provider<AgentLearningJobRepository>(
  (ref) => AgentLearningJobRepository(ref.watch(databaseProvider)),
);

/// Status strings stored in `agent_learning_jobs.status` (schema CHECK).
abstract final class LearningJobStatus {
  static const pending = 'pending';
  static const running = 'running';
  static const completed = 'completed';
  static const failed = 'failed';
  static const cancelled = 'cancelled';
  static const skipped = 'skipped';

  /// Jobs that a new live turn cancels and a restart may retry.
  static const active = {pending, running};
}

/// Device-local persisted background review, `/refine` and curator jobs.
///
/// Every status change is a compare-and-set on the current status so a
/// cancellation racing a finishing review can never be overwritten.
class AgentLearningJobRepository {
  AgentLearningJobRepository(this._db);

  final AppDatabase _db;
  static const _uuid = Uuid();

  /// Local receipt effects and their undo trail commit or roll back together.
  /// Future native/remote adapters must provide a durable effect protocol;
  /// they cannot borrow this SQL-only guarantee.
  Future<T> atomicReceipt<T>({
    required MemoryRepository memory,
    required SkillRepository skills,
    required void Function() requireCurrent,
    required Future<T> Function() action,
  }) {
    if (memory is! DriftMemoryRepository ||
        !memory.ownsDatabase(_db) ||
        skills is! DriftSkillRepository ||
        !skills.ownsDatabase(_db)) {
      throw StateError('Learning receipt stores do not share one SQL owner');
    }
    requireCurrent();
    return _db.transaction(() async {
      requireCurrent();
      final value = await action();
      requireCurrent();
      return value;
    });
  }

  /// Creation and linkage are one durable decision before fork dispatch.
  Future<T> createLinkedReview<T>({
    required int jobId,
    required int attempt,
    required AgentRunRepository runs,
    required SessionStore sessions,
    required Future<(int, T)> Function() create,
  }) {
    if (!runs.ownsDatabase(_db) ||
        sessions is! DriftSessionStore ||
        !sessions.ownsDatabase(_db)) {
      throw StateError('Learning fork stores do not share one SQL owner');
    }
    return _db.transaction(() async {
      final job = await byId(jobId);
      if (job.status != LearningJobStatus.running || job.attempts != attempt) {
        throw StateError('Learning attempt is no longer current');
      }
      final (runId, result) = await create();
      await setReviewRun(jobId, runId);
      return result;
    });
  }

  /// Writes the job as `pending` before anything starts (contract §3.19).
  Future<AgentLearningJob> insertPending({
    required String kind,
    int? conversationId,
    int? sessionId,
    int? turnRunId,
    int? snapshotThroughSeq,
    String? modelKey,
    bool reviewMemory = false,
    bool reviewSkills = false,
    String? focus,
    String status = LearningJobStatus.pending,
    Map<String, Object?>? result,
    String? errorCode,
    DateTime? now,
  }) async {
    final created = now ?? DateTime.now();
    final terminal = !LearningJobStatus.active.contains(status);
    final id = await _db
        .into(_db.agentLearningJobs)
        .insert(
          AgentLearningJobsCompanion.insert(
            jobUuid: _uuid.v4(),
            kind: kind,
            status: status,
            conversationId: Value(conversationId),
            sessionId: Value(sessionId),
            turnRunId: Value(turnRunId),
            snapshotThroughSeq: Value(snapshotThroughSeq),
            modelKey: Value(modelKey),
            reviewMemory: Value(reviewMemory),
            reviewSkills: Value(reviewSkills),
            focus: Value(focus),
            resultJson: Value(result == null ? null : jsonEncode(result)),
            errorCode: Value(errorCode),
            createdAt: Value(created),
            finishedAt: Value(terminal ? created : null),
          ),
        );
    return byId(id);
  }

  Future<AgentLearningJob> byId(int id) => (_db.select(
    _db.agentLearningJobs,
  )..where((t) => t.id.equals(id))).getSingle();

  Future<AgentLearningJob?> byUuid(String jobUuid) => (_db.select(
    _db.agentLearningJobs,
  )..where((t) => t.jobUuid.equals(jobUuid))).getSingleOrNull();

  /// `pending|running → running`, counting the attempt. False when the job
  /// was cancelled (or finished) in the meantime.
  Future<bool> markRunning(int id, {DateTime? now}) async {
    final job = await byId(id);
    if (!LearningJobStatus.active.contains(job.status)) return false;
    final changed =
        await (_db.update(_db.agentLearningJobs)..where(
              (t) =>
                  t.id.equals(id) &
                  t.status.isIn(LearningJobStatus.active) &
                  t.attempts.equals(job.attempts),
            ))
            .write(
              AgentLearningJobsCompanion(
                status: const Value(LearningJobStatus.running),
                attempts: Value(job.attempts + 1),
                startedAt: Value(now ?? DateTime.now()),
              ),
            );
    return changed == 1;
  }

  Future<void> setReviewRun(int id, int reviewRunId) =>
      (_db.update(_db.agentLearningJobs)..where((t) => t.id.equals(id))).write(
        AgentLearningJobsCompanion(reviewRunId: Value(reviewRunId)),
      );

  /// Moves an active job to a terminal [status]. The result is always stored,
  /// even when the job was already cancelled: a cancelled review may have
  /// written skills before it stopped and those writes still need receipts.
  Future<bool> finish(
    int id, {
    required String status,
    Map<String, Object?>? result,
    String? errorCode,
    DateTime? now,
  }) => _db.transaction(() async {
    final changed =
        await (_db.update(_db.agentLearningJobs)..where(
              (t) => t.id.equals(id) & t.status.isIn(LearningJobStatus.active),
            ))
            .write(
              AgentLearningJobsCompanion(
                status: Value(status),
                errorCode: Value(errorCode),
                finishedAt: Value(now ?? DateTime.now()),
              ),
            );
    if (result != null) await writeResult(id, result);
    return changed == 1;
  });

  Future<void> writeResult(int id, Map<String, Object?> result) =>
      (_db.update(_db.agentLearningJobs)..where((t) => t.id.equals(id))).write(
        AgentLearningJobsCompanion(resultJson: Value(jsonEncode(result))),
      );

  /// Active jobs of one conversation, oldest first.
  Future<List<AgentLearningJob>> activeForConversation(int conversationId) =>
      (_db.select(_db.agentLearningJobs)
            ..where(
              (t) =>
                  t.conversationId.equals(conversationId) &
                  t.status.isIn(LearningJobStatus.active),
            )
            ..orderBy([(t) => OrderingTerm.asc(t.id)]))
          .get();

  /// Jobs left `pending` or `running` by a previous process.
  Future<List<AgentLearningJob>> resumable() =>
      (_db.select(_db.agentLearningJobs)
            ..where((t) => t.status.isIn(LearningJobStatus.active))
            ..orderBy([(t) => OrderingTerm.asc(t.id)]))
          .get();

  Stream<List<AgentLearningJob>> watchForConversation(int conversationId) =>
      (_db.select(_db.agentLearningJobs)
            ..where((t) => t.conversationId.equals(conversationId))
            ..orderBy([
              (t) => OrderingTerm.asc(t.createdAt),
              (t) => OrderingTerm.asc(t.id),
            ]))
          .watch();

  /// Finished jobs with an unresolved staged memory proposal (D23), newest
  /// first across every chat. Filter before limiting so resolved receipts
  /// cannot permanently hide an older pending proposal. Keep the full result
  /// intact for receipts and undo; only the bounded pending page is read.
  Stream<List<AgentLearningJob>> watchStagedMemoryProposals({int limit = 50}) =>
      (_db.select(_db.agentLearningJobs)
            ..where(
              (t) =>
                  t.status.isNotIn(LearningJobStatus.active) &
                  const CustomExpression<bool>(r"""
                    CASE WHEN agent_learning_jobs.result_json
                      LIKE '%memoryProposalStaged%' THEN EXISTS (
                      SELECT 1 FROM json_each(
                        agent_learning_jobs.result_json, '$.actions'
                      ) AS action
                      WHERE CASE WHEN action.type = 'object' THEN
                        json_extract(action.value, '$.kind') =
                          'memoryProposalStaged'
                        AND json_type(action.value, '$.proposalJson') = 'object'
                        ELSE 0 END
                        AND NOT EXISTS (
                          SELECT 1 FROM json_each(
                            agent_learning_jobs.result_json, '$.resolved'
                          ) AS resolution
                          WHERE resolution.type = 'integer'
                            AND resolution.value = action.key
                        )
                    ) ELSE 0 END
                  """),
            )
            ..orderBy([
              (t) => OrderingTerm.desc(t.createdAt),
              (t) => OrderingTerm.desc(t.id),
            ])
            ..limit(limit))
          .watch();

  /// Curator jobs (no conversation), newest first.
  Stream<List<AgentLearningJob>> watchCurator({int limit = 20}) =>
      (_db.select(_db.agentLearningJobs)
            ..where(
              (t) => t.kind.isIn(const ['curatorDeterministic', 'curatorLlm']),
            )
            ..orderBy([(t) => OrderingTerm.desc(t.id)])
            ..limit(limit))
          .watch();

  Map<String, Object?> decodeResult(AgentLearningJob job) {
    final raw = job.resultJson;
    if (raw == null) return {};
    final decoded = jsonDecode(raw);
    return decoded is Map ? decoded.cast<String, Object?>() : {};
  }

  /// Newest v2 live turn of [conversationId] (or of any chat when null).
  /// [requireTools] keeps only runs whose model could call tools.
  Future<AgentRun?> latestLiveRun({
    int? conversationId,
    bool requireTools = false,
  }) async {
    final rows =
        await (_db.select(_db.agentRuns)
              ..where(
                (t) =>
                    t.runType.equals('agent_v2') &
                    t.isDeleted.equals(false) &
                    (conversationId == null
                        ? const Constant(true)
                        : t.conversationId.equals(conversationId)),
              )
              ..orderBy([
                (t) => OrderingTerm.desc(t.createdAt),
                (t) => OrderingTerm.desc(t.id),
              ])
              ..limit(requireTools ? 20 : 1))
            .get();
    for (final run in rows) {
      if (!requireTools) return run;
      final raw = run.metadata;
      if (raw == null) continue;
      final metadata = jsonDecode(raw);
      if (metadata is Map && metadata['modelSupportsTools'] == true) {
        return run;
      }
    }
    return null;
  }

  /// When the last v2 live turn was touched; the curator's idle clock after a
  /// restart, when no turn has finished in this process yet.
  Future<DateTime?> lastLiveTurnAt() async {
    final run = await latestLiveRun();
    return run?.updatedAt;
  }
}
