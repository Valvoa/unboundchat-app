// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:uuid/uuid.dart';

import '../../../../core/database/database.dart';
import '../../../../core/errors/exceptions.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';

/// The durable result of claiming one scheduled fire.
final class ScheduleClaim {
  const ScheduleClaim(this.occurrence, {required this.shouldRun});
  final AgentScheduleOccurrence occurrence;
  final bool shouldRun;
}

/// Persists local cron jobs and their exactly-once occurrence ledger.
final class AgentScheduleJobRepository {
  AgentScheduleJobRepository(this.database, {DateTime Function()? clock})
    : _clock = clock ?? DateTime.now;

  // Every timestamp and staleness check uses one clock, so the engine and
  // tests see the same time.
  final DateTime Function() _clock;
  final AppDatabase database;
  static const _uuid = Uuid();

  /// Returns jobs in creation order, including paused jobs.
  Future<List<AgentScheduleJob>> list() => (database.select(
    database.agentScheduleJobs,
  )..orderBy([(j) => OrderingTerm.asc(j.id)])).get();

  /// Watches the job list after each committed change.
  Stream<List<AgentScheduleJob>> watch() => (database.select(
    database.agentScheduleJobs,
  )..orderBy([(j) => OrderingTerm.asc(j.id)])).watch();

  /// Looks up only a real UUID or exact name; an ambiguous name is rejected.
  Future<AgentScheduleJob?> find(String idOrName) async {
    final rows =
        await (database.select(database.agentScheduleJobs)..where(
              (j) => j.jobUuid.equals(idOrName) | j.name.equals(idOrName),
            ))
            .get();
    if (rows.length > 1) throw const FormatException('Ambiguous job name');
    return rows.firstOrNull;
  }

  /// Creates a job with its first due time already computed.
  Future<AgentScheduleJob> create({
    required String prompt,
    required String scheduleExpr,
    required String scheduleKind,
    required String timeZone,
    required DateTime nextDueAt,
    required int? conversationId,
    String? jobUuid,
    String? name,
    int? repeatRemaining,
    bool paused = false,
    String? pausedReason,
    List<String> skills = const [],
    List<String>? enabledToolsets,
    String deliver = 'origin',
    bool attachToSession = false,
    bool continuity = false,
    List<String> contextFrom = const [],
    bool noAgent = false,
    String? scriptPath,
    String? pinnedModelKey,
    String? legacyScheduleId,
    String createdBy = 'agent',
  }) async {
    final now = _clock().toUtc();
    final uuid = jobUuid ?? _uuid.v4();
    final id = await database
        .into(database.agentScheduleJobs)
        .insert(
          AgentScheduleJobsCompanion.insert(
            jobUuid: uuid,
            name: Value(name),
            prompt: prompt,
            scheduleExpr: scheduleExpr,
            scheduleKind: scheduleKind,
            timeZone: timeZone,
            repeatRemaining: Value(repeatRemaining),
            paused: Value(paused),
            pausedReason: Value(pausedReason),
            skillsJson: Value(jsonEncode(skills)),
            enabledToolsetsJson: Value(
              enabledToolsets == null ? null : jsonEncode(enabledToolsets),
            ),
            conversationId: Value(conversationId),
            deliver: Value(deliver),
            attachToSession: Value(attachToSession),
            continuity: Value(continuity),
            contextFromJson: Value(jsonEncode(contextFrom)),
            noAgent: Value(noAgent),
            scriptPath: Value(scriptPath),
            pinnedModelKey: Value(pinnedModelKey),
            nextDueAt: Value(nextDueAt.toUtc()),
            legacyScheduleId: Value(legacyScheduleId),
            createdBy: Value(createdBy),
            createdAt: Value(now),
            updatedAt: Value(now),
          ),
        );
    return (database.select(
      database.agentScheduleJobs,
    )..where((j) => j.id.equals(id))).getSingle();
  }

  /// Updates the editable fields without touching the claim ledger.
  Future<AgentScheduleJob> update(
    AgentScheduleJob job,
    AgentScheduleJobsCompanion changes,
  ) async {
    await (database.update(database.agentScheduleJobs)
          ..where((j) => j.id.equals(job.id)))
        .write(changes.copyWith(updatedAt: Value(_clock().toUtc())));
    return (database.select(
      database.agentScheduleJobs,
    )..where((j) => j.id.equals(job.id))).getSingle();
  }

  /// Removes a job and its occurrence rows.
  Future<void> remove(int jobId) async {
    await (database.delete(
      database.agentScheduleJobs,
    )..where((j) => j.id.equals(jobId))).go();
  }

  /// Inserts the unique claim before any model, script, or notification work.
  ///
  /// An overlap is claimed too, then marked skipped. The second caller for
  /// the same due instant receives null and must not run it.
  Future<ScheduleClaim?> claim({
    required AgentScheduleJob job,
    required DateTime dueAt,
    required DateTime? nextDueAt,
    required String trigger,
    required DateTime now,
    DateTime? missedFromAt,
    DateTime? missedThroughAt,
    int missedCount = 0,
    bool force = false,
  }) => database.transaction(() async {
    final current = await (database.select(
      database.agentScheduleJobs,
    )..where((j) => j.id.equals(job.id))).getSingleOrNull();
    if (current == null ||
        (!force &&
            (current.paused ||
                current.nextDueAt == null ||
                current.nextDueAt!.isAfter(now)))) {
      return null;
    }
    final blocked = await _dispatchBlockReason(current, manual: force);
    if (blocked != null) {
      _logRefusal(phase: 'schedule_claim', reason: blocked);
      return null;
    }
    if (missedCount < 0 ||
        (missedCount == 0 &&
            (missedFromAt != null || missedThroughAt != null)) ||
        (missedCount > 0 &&
            (missedFromAt == null ||
                missedThroughAt == null ||
                missedFromAt.isAfter(missedThroughAt) ||
                !missedThroughAt.isBefore(dueAt)))) {
      throw ArgumentError('Invalid missed schedule range');
    }
    final covered =
        await (database.select(database.agentScheduleOccurrences)
              ..where(
                (row) =>
                    row.jobId.equals(job.id) &
                    row.missedFromAt.isSmallerOrEqualValue(dueAt) &
                    row.missedThroughAt.isBiggerOrEqualValue(dueAt),
              )
              ..limit(1))
            .getSingleOrNull();
    if (covered != null) return null;
    final inserted = await database
        .into(database.agentScheduleOccurrences)
        .insert(
          AgentScheduleOccurrencesCompanion.insert(
            jobId: job.id,
            dueAt: dueAt.toUtc(),
            status: 'claimed',
            missedFromAt: Value(missedFromAt?.toUtc()),
            missedThroughAt: Value(missedThroughAt?.toUtc()),
            missedCount: Value(missedCount),
            trigger: Value(trigger),
            claimToken: Value(_uuid.v4()),
            claimedAt: Value(now.toUtc()),
          ),
          mode: InsertMode.insertOrIgnore,
        );
    final changes = await database
        .customSelect('SELECT changes() AS n')
        .getSingle();
    if (changes.read<int>('n') != 1) return null;
    final overlap = await _hasReservation(job.id, excluding: inserted);
    final spent = current.repeatRemaining;
    final remaining = spent == null ? null : (spent - 1).clamp(0, spent);
    if (!force) {
      await (database.update(
        database.agentScheduleJobs,
      )..where((j) => j.id.equals(job.id))).write(
        AgentScheduleJobsCompanion(
          nextDueAt: Value(remaining == 0 ? null : nextDueAt),
          repeatRemaining: Value(remaining),
          updatedAt: Value(now.toUtc()),
        ),
      );
    }
    if (overlap) {
      await _skipOverlap(inserted, now, phase: 'schedule_claim');
    }
    final occurrence = await (database.select(
      database.agentScheduleOccurrences,
    )..where((o) => o.id.equals(inserted))).getSingle();
    return ScheduleClaim(occurrence, shouldRun: !overlap);
  });

  /// Reclaims only preparation that was explicitly returned before dispatch.
  /// The original claim already spent the repeat and advanced nextDueAt.
  Future<(AgentScheduleJob, AgentScheduleOccurrence)?> reclaimUnstarted(
    AgentScheduleOccurrence pending, {
    required String trigger,
    required DateTime now,
  }) => database.transaction(() async {
    final job = await (database.select(
      database.agentScheduleJobs,
    )..where((row) => row.id.equals(pending.jobId))).getSingleOrNull();
    if (job == null || job.paused) return null;
    final blocked = await _dispatchBlockReason(job);
    if (blocked != null) {
      _logRefusal(phase: 'schedule_reclaim', reason: blocked);
      return null;
    }
    final changed =
        await (database.update(database.agentScheduleOccurrences)..where(
              (row) =>
                  row.id.equals(pending.id) &
                  row.status.equals('due') &
                  row.dueAt.isSmallerOrEqualValue(now) &
                  row.startedAt.isNull() &
                  row.runId.isNull() &
                  row.sessionId.isNull(),
            ))
            .write(
              AgentScheduleOccurrencesCompanion(
                status: const Value('claimed'),
                claimToken: Value(_uuid.v4()),
                claimedAt: Value(now.toUtc()),
                trigger: Value(trigger),
              ),
            );
    if (changed != 1) return null;
    if (await _hasReservation(job.id, excluding: pending.id)) {
      await _skipOverlap(pending.id, now, phase: 'schedule_reclaim');
      return null;
    }
    final claimed = await (database.select(
      database.agentScheduleOccurrences,
    )..where((row) => row.id.equals(pending.id))).getSingle();
    return (job, claimed);
  });

  // Both callers hold a write transaction before checking. Exclude the row
  // just reserved, so preparation itself owns the job without self-overlap.
  Future<bool> _hasReservation(int jobId, {required int excluding}) async =>
      await (database.select(database.agentScheduleOccurrences)
            ..where(
              (row) =>
                  row.jobId.equals(jobId) &
                  row.id.equals(excluding).not() &
                  row.status.isIn(['claimed', 'started']),
            )
            ..limit(1))
          .getSingleOrNull() !=
      null;

  Future<void> _skipOverlap(
    int id,
    DateTime now, {
    required String phase,
  }) async {
    await (database.update(
      database.agentScheduleOccurrences,
    )..where((row) => row.id.equals(id))).write(
      AgentScheduleOccurrencesCompanion(
        status: const Value('skipped'),
        finishedAt: Value(now.toUtc()),
        outcomeCode: const Value('overlap'),
      ),
    );
    _logRefusal(phase: phase, reason: 'overlap');
  }

  void _logRefusal({required String phase, required String reason}) {
    AppLogger.instance.event(
      LogEvents.agentRuntimeCronFireCancelled,
      fields: {
        'phase': LogValue.token(phase),
        'reason': LogValue.token(reason),
        'errorCode': LogValue.errorCode(AppErrorCode.agentRunCancelled),
        'errorRuntimeType': LogValue.errorType(null),
      },
    );
  }

  Future<String?> _dispatchBlockReason(
    AgentScheduleJob job, {
    bool manual = false,
  }) async {
    // Manual runs may execute an ordinary paused job, but deletion revoked
    // the parent authority before detaching it and must never be overridden.
    if (job.pausedReason == 'conversation_deleted') {
      return 'conversation_deleted';
    }
    if (job.paused && !manual) return 'job_paused';
    final conversationId = job.conversationId;
    if (conversationId == null) return null;
    final parent = await (database.select(
      database.conversations,
    )..where((row) => row.id.equals(conversationId))).getSingleOrNull();
    return parent == null || parent.isDeleted ? 'conversation_deleted' : null;
  }

  /// Rechecks live execution authority after asynchronous preparation.
  /// A refused, still-owned claim keeps its ledger evidence as a skipped fire.
  Future<AgentScheduleJob?> jobForDispatch(
    AgentScheduleOccurrence occurrence, {
    bool started = false,
  }) => database.transaction(() async {
    final current = await (database.select(
      database.agentScheduleOccurrences,
    )..where((row) => row.id.equals(occurrence.id))).getSingleOrNull();
    if (current == null ||
        current.status != (started ? 'started' : 'claimed') ||
        current.claimToken == null ||
        current.claimToken != occurrence.claimToken) {
      _logRefusal(phase: 'schedule_dispatch', reason: 'claim_lost');
      return null;
    }
    final job = await (database.select(
      database.agentScheduleJobs,
    )..where((row) => row.id.equals(current.jobId))).getSingleOrNull();
    final blocked = job == null
        ? 'job_removed'
        : await _dispatchBlockReason(
            job,
            manual: current.trigger == 'manualRun',
          );
    if (blocked == null) return job;
    await (database.update(
      database.agentScheduleOccurrences,
    )..where((row) => row.id.equals(current.id))).write(
      AgentScheduleOccurrencesCompanion(
        // Started preprocessing may already have effects; never certify it
        // as skipped or replayable merely because the parent was deleted.
        status: Value(started ? 'unknown' : 'skipped'),
        finishedAt: Value(_clock().toUtc()),
        outcomeCode: Value(blocked),
      ),
    );
    _logRefusal(phase: 'schedule_dispatch', reason: blocked);
    return null;
  });

  /// Marks a claimed occurrence as executing and links its run/session.
  /// False fences a worker whose preparation outlived its claim.
  Future<bool> markStarted(
    int id, {
    required String claimToken,
    int? runId,
    int? sessionId,
  }) => database.transaction(() async {
    final occurrence = await (database.select(
      database.agentScheduleOccurrences,
    )..where((row) => row.id.equals(id))).getSingleOrNull();
    if (occurrence == null || occurrence.claimToken != claimToken) {
      _logRefusal(phase: 'schedule_start', reason: 'claim_lost');
      return false;
    }
    if (await jobForDispatch(occurrence) == null) return false;
    final changed =
        await (database.update(database.agentScheduleOccurrences)..where(
              (o) =>
                  o.id.equals(id) &
                  o.status.equals('claimed') &
                  o.claimToken.equals(claimToken),
            ))
            .write(
              AgentScheduleOccurrencesCompanion(
                status: const Value('started'),
                startedAt: Value(_clock().toUtc()),
                runId: Value(runId),
                sessionId: Value(sessionId),
              ),
            );
    if (changed != 1) {
      _logRefusal(phase: 'schedule_start', reason: 'claim_lost');
    }
    return changed == 1;
  });

  /// Keeps a live fire from looking like an interrupted worker.
  Future<bool> heartbeat(int id, {required String claimToken}) async {
    final changed =
        await (database.update(database.agentScheduleOccurrences)..where(
              (o) =>
                  o.id.equals(id) &
                  o.status.equals('started') &
                  o.claimToken.equals(claimToken),
            ))
            .write(
              AgentScheduleOccurrencesCompanion(
                claimedAt: Value(_clock().toUtc()),
              ),
            );
    if (changed != 1) {
      _logRefusal(phase: 'schedule_heartbeat', reason: 'claim_lost');
    }
    return changed == 1;
  }

  /// Records the observed result, without retrying unknown effects.
  Future<void> finish(
    AgentScheduleOccurrence occurrence, {
    required String status,
    String? outcomeCode,
    int? deliveredMessageId,
  }) => database.transaction(() async {
    final now = _clock().toUtc();
    final claimToken = occurrence.claimToken;
    if (claimToken == null) {
      _logRefusal(phase: 'schedule_finish', reason: 'claim_lost');
      return;
    }
    final changed =
        await (database.update(database.agentScheduleOccurrences)..where(
              (o) =>
                  o.id.equals(occurrence.id) &
                  o.claimToken.equals(claimToken) &
                  o.status.isIn(['claimed', 'started']),
            ))
            .write(
              AgentScheduleOccurrencesCompanion(
                status: Value(status),
                outcomeCode: Value(outcomeCode),
                deliveredMessageId: Value(deliveredMessageId),
                finishedAt: Value(now),
              ),
            );
    if (changed != 1) {
      _logRefusal(phase: 'schedule_finish', reason: 'claim_lost');
      return;
    }
    await (database.update(
      database.agentScheduleJobs,
    )..where((j) => j.id.equals(occurrence.jobId))).write(
      AgentScheduleJobsCompanion(
        lastRunAt: Value(now),
        lastOutcome: Value(status),
        updatedAt: Value(now),
      ),
    );
  });

  /// An expired 10-minute worker's effects become unknown, never replayed.
  /// A fresh claim can belong to another still-running app isolate.
  Future<int> markInterruptedUnknown({DateTime? now}) async {
    final at = (now ?? _clock()).toUtc();
    final staleBefore = at.subtract(const Duration(minutes: 11));
    final count =
        await (database.update(database.agentScheduleOccurrences)..where(
              (o) =>
                  o.status.isIn(['claimed', 'started']) &
                  o.claimedAt.isSmallerThanValue(staleBefore),
            ))
            .write(
              AgentScheduleOccurrencesCompanion(
                status: const Value('unknown'),
                outcomeCode: const Value('process_interrupted'),
                finishedAt: Value(at),
              ),
            );
    return count;
  }

  /// Lists the evidence for a job, oldest first.
  Future<List<AgentScheduleOccurrence>> occurrences(int jobId) =>
      (database.select(database.agentScheduleOccurrences)
            ..where((o) => o.jobId.equals(jobId))
            ..orderBy([(o) => OrderingTerm.asc(o.dueAt)]))
          .get();
}
