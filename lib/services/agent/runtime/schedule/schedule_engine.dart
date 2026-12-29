// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:uuid/uuid.dart';

import '../../../../core/database/database.dart';
import '../../../../core/database/tables.dart' show AgentRunStatus, MessageRole;
import '../../../../core/errors/exceptions.dart';
import '../../../../core/local_data/local_data_partition_controller.dart';
import '../../../../features/agent/data/repositories/agent_run_repository.dart';
import '../../../../features/agent/data/repositories/agent_schedule_job_repository.dart';
import '../../../../features/agent/domain/runtime/session_message.dart';
import '../../../../features/chat/domain/repositories/message_repository.dart';
import '../../../../features/workspace/domain/workspace_file_store.dart';
import '../../../../features/workspace/domain/workspace_path.dart';
import '../../../logging/app_logger.dart';
import '../../../logging/log_events.dart';
import '../../../logging/log_fields.dart';
import '../../../logging/failure_diagnosis.dart';
import '../../../privacy/ai_transfer_client_admission.dart';
import '../../agent_run_lifecycle.dart';
import '../contracts/session_store.dart';
import '../session/drift_session_store.dart';
import '../contracts/turn_types.dart';
import '../identity/runtime_context_file_reader.dart';
import 'schedule_parser.dart';
import 'schedule_diagnostics.dart';
import 'schedule_run_ownership.dart';

/// Source of a cron fire; the value is kept in its ledger row.
enum ScheduleRunTrigger {
  foregroundTick,
  appResume,
  androidWorker,
  iosBackgroundTask,
  notificationTap,
  manualRun,
}

/// A fire's observed result. Unknown effects are never retried.
enum CronOccurrenceStatus {
  due,
  claimed,
  started,
  completed,
  blocked,
  skipped,
  unknown,
  failed,
}

/// One Hermes cronjob action and its arguments.
final class CronJobCommand {
  const CronJobCommand(this.action, this.args);
  final String action;
  final Map<String, Object?> args;
}

/// Small UI projection that does not expose prompt or script content.
final class CronJobView {
  const CronJobView({
    required this.jobUuid,
    this.name,
    required this.scheduleExpr,
    required this.paused,
    this.nextDueAt,
    this.lastRunAt,
    this.lastOutcome,
    this.conversationId,
    required this.noAgent,
  });
  final String jobUuid;
  final String? name;
  final String scheduleExpr;
  final bool paused;
  final DateTime? nextDueAt;
  final DateTime? lastRunAt;
  final String? lastOutcome;
  final int? conversationId;
  final bool noAgent;
}

/// A completed model or JavaScript fire before user-visible delivery.
final class ScheduledFireResult {
  const ScheduledFireResult.completed(this.text)
    : status = CronOccurrenceStatus.completed,
      outcomeCode = null,
      admissionFailure = null;
  const ScheduledFireResult.blocked(this.outcomeCode, {this.admissionFailure})
    : status = CronOccurrenceStatus.blocked,
      text = null;
  const ScheduledFireResult.unknown(this.outcomeCode)
    : status = CronOccurrenceStatus.unknown,
      text = null,
      admissionFailure = null;
  const ScheduledFireResult.failed(this.outcomeCode)
    : status = CronOccurrenceStatus.failed,
      text = null,
      admissionFailure = null;

  final CronOccurrenceStatus status;
  final String? text;
  final String? outcomeCode;
  final AiTransferAdmissionFailure? admissionFailure;
}

/// Runs scripts and model turns in one fresh scheduled session.
abstract interface class ScheduleFireDelegate {
  Future<ScheduledFireResult> runAgent({
    required AgentScheduleJob job,
    required AgentScheduleOccurrence occurrence,
    required AgentSessionRecord session,
    required AgentRun run,
    required ScheduledRunOwner owner,
    required String prompt,
    required List<String> skills,
    required String continuityPath,
  });

  Future<ScheduledFireResult> runScript({
    required AgentScheduleJob job,
    required AgentScheduleOccurrence occurrence,
    required AgentSessionRecord session,
    required AgentRun run,
    required ScheduledRunOwner owner,
    required String script,
  });
}

/// Shows a local alert after a cron result has been stored.
abstract interface class ScheduleDeliveryNotifier {
  Future<void> notify({
    required AgentScheduleJob job,
    required AgentScheduleOccurrence occurrence,
    required int messageId,
  });
}

/// Manages jobs, claims fires, and records delivery without hidden retries.
abstract interface class ScheduleEngine {
  Future<void> start();
  Future<void> stop();
  Future<Map<String, Object?>> manage(
    CronJobCommand command, {
    required RuntimeTurnScope origin,
  });
  Future<void> runDue({required ScheduleRunTrigger trigger});
  Stream<List<CronJobView>> watchJobs();
}

/// Drift-backed scheduler. A platform runner calls [runDue] on wake.
final class DriftScheduleEngine implements ScheduleEngine {
  DriftScheduleEngine({
    required this.authority,
    required this.registerOwner,
    required this.database,
    required this.jobs,
    required this.sessions,
    required this.runs,
    required this.messages,
    required this.files,
    required this.fire,
    required this.notifier,
    required this.timeZone,
    DateTime Function()? clock,
    this.registerPlatform,
    this.unregisterPlatform,
    this.runMetadata,
  }) : clock = clock ?? DateTime.now;

  final ScheduleRunAuthority authority;
  final void Function(
    AgentRun run,
    AgentRunCancellationToken token,
    Future<void> completion,
  )
  registerOwner;
  final Set<ScheduledRunOwner> _owners = {};
  bool _stopped = false;
  Future<void>? _stopFuture;
  Future<void>? _startFuture;
  int _startIntent = 0;
  final AppDatabase database;
  final AgentScheduleJobRepository jobs;
  final SessionStore sessions;
  final AgentRunRepository runs;
  final MessageRepository messages;
  final WorkspaceFileStore files;
  final ScheduleFireDelegate fire;
  final ScheduleDeliveryNotifier notifier;
  final String Function() timeZone;
  final DateTime Function() clock;
  final Future<void> Function()? registerPlatform;
  final Future<void> Function()? unregisterPlatform;
  final Future<Map<String, Object?>> Function(AgentScheduleJob)? runMetadata;
  static const _uuid = Uuid();
  static const _home = WorkspaceScopeBinding();
  Timer? _ticker;

  @override
  Future<void> start() => _startFuture ??= _start(_startIntent);

  Future<void> _start(int intent) async {
    authority.requireCurrent();
    final stopping = _stopFuture;
    if (stopping != null) {
      await stopping;
      authority.requireCurrent();
    }
    if (intent != _startIntent) return;
    _stopped = false;
    _stopFuture = null;
    if (_ticker != null) return;
    final owner = _beginOwner();
    try {
      await owner.mutate(() => jobs.markInterruptedUnknown(now: clock()));
      await _ownedPlatformChanged(owner);
      owner.requireCurrent();
      _ticker ??= Timer.periodic(const Duration(minutes: 1), (_) {
        unawaited(_tick());
      });
      await runDue(trigger: ScheduleRunTrigger.appResume);
    } finally {
      await _settleOwner(owner);
    }
  }

  Future<void> _tick() async {
    try {
      await runDue(trigger: ScheduleRunTrigger.foregroundTick);
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        scheduleTickErrorEvent(error),
        fields: {
          'trigger': LogValue.name(ScheduleRunTrigger.foregroundTick),
          'phase': LogValue.token(scheduleErrorPhase(error, fallback: 'scan')),
          'reason': LogValue.token(scheduleFailureReason(error)),
          'errorCode': LogValue.errorCode(scheduleErrorCode(error)),
        },
        error: scheduleUnderlyingError(error),
        stackTrace: stackTrace,
      );
    }
  }

  @override
  Future<void> stop() {
    _startIntent++;
    _startFuture = null;
    final existing = _stopFuture;
    if (existing != null) return existing;
    _stopped = true;
    _ticker?.cancel();
    _ticker = null;
    final owners = _owners.toList();
    for (final owner in owners) {
      owner.cancel();
    }
    return _stopFuture = Future.wait(
      owners.map((owner) => owner.completion),
    ).then((_) {});
  }

  ScheduledRunOwner _beginOwner() {
    if (_stopped) throw const AgentRunCancelledException();
    final owner = ScheduledRunOwner(authority);
    _owners.add(owner);
    return owner;
  }

  Future<void> _settleOwner(ScheduledRunOwner owner) async {
    await owner.settle();
    // An uncertain terminal cleanup remains a drain obligation. A later Stop
    // or partition closure must see its same failed completion.
    _owners.remove(owner);
  }

  @override
  Stream<List<CronJobView>> watchJobs() =>
      jobs.watch().map((rows) => rows.map(_view).toList(growable: false));

  CronJobView _view(AgentScheduleJob row) => CronJobView(
    jobUuid: row.jobUuid,
    name: row.name,
    scheduleExpr: row.scheduleExpr,
    paused: row.paused,
    nextDueAt: row.nextDueAt,
    lastRunAt: row.lastRunAt,
    lastOutcome: row.lastOutcome,
    conversationId: row.conversationId,
    noAgent: row.noAgent,
  );

  @override
  Future<Map<String, Object?>> manage(
    CronJobCommand command, {
    required RuntimeTurnScope origin,
  }) async {
    if (origin.token.localDataIdentity != authority.identity) {
      throw const LocalDataWorkAdmissionException();
    }
    origin.token.throwIfCancelled();
    final owner = _beginOwner();
    unawaited(origin.token.cancelled.then((_) => owner.cancel()));
    try {
      return await _manage(command, origin, owner);
    } finally {
      await _settleOwner(owner);
    }
  }

  Future<Map<String, Object?>> _manage(
    CronJobCommand command,
    RuntimeTurnScope origin,
    ScheduledRunOwner owner,
  ) async {
    final args = command.args;
    switch (command.action) {
      case 'create':
        final schedule = _requiredString(args, 'schedule');
        final noAgent = args['no_agent'] == true;
        final prompt = args['prompt'] is String ? args['prompt'] as String : '';
        final script = args['script'];
        if ((!noAgent && prompt.trim().isEmpty) ||
            (noAgent && (script is! String || script.trim().isEmpty))) {
          throw const FormatException('Job needs a prompt or script');
        }
        final now = clock().toUtc();
        final parsed = parseSchedule(schedule, timeZone: timeZone(), now: now);
        final due = parsed.nextAfter(now, anchor: now);
        if (due == null || !due.isAfter(now)) {
          throw const FormatException('Schedule has no future due time');
        }
        final uuid = _uuid.v4();
        String? scriptPath;
        if (script is String && script.isNotEmpty) {
          final path = '/home/cron/$uuid/script.js';
          scriptPath = path;
          await owner.mutate(
            () => files.writeText(
              _home,
              WorkspacePath.parse(path),
              script,
              actor: WorkspaceActor.agent,
              mimeType: 'text/javascript',
            ),
          );
        }
        final repeat = _repeat(args['repeat'], once: parsed.kind == 'once');
        final job = await owner.mutate(
          () => jobs.create(
            jobUuid: uuid,
            name: args['name'] as String?,
            prompt: prompt,
            scheduleExpr: schedule,
            scheduleKind: parsed.kind,
            timeZone: parsed.timeZone,
            nextDueAt: due,
            conversationId: origin.session.conversationId,
            repeatRemaining: repeat,
            paused: args['paused'] == true,
            pausedReason: args['paused_reason'] as String?,
            skills: _strings(args['skills']),
            enabledToolsets: args.containsKey('enabled_toolsets')
                ? _strings(args['enabled_toolsets'])
                : null,
            attachToSession: args['attach_to_session'] == true,
            continuity: args['continuity'] == true,
            contextFrom: _strings(args['context_from']),
            noAgent: noAgent,
            scriptPath: scriptPath,
            pinnedModelKey: args['pinned'] == true
                ? origin.model.uniqueKey
                : null,
          ),
        );
        return {
          'success': true,
          'job': _jobJson(job),
          'wake_registered': await _ownedPlatformChanged(owner),
        };
      case 'list':
        return {
          'success': true,
          'jobs': (await owner.read(jobs.list)).map(_jobJson).toList(),
        };
      case 'update' || 'pause' || 'resume' || 'remove' || 'run':
        final id = _requiredString(args, 'job_id');
        final job = await owner.read(() => jobs.find(id));
        if (job == null) return {'success': false, 'error': 'Job not found.'};
        if (command.action == 'remove') {
          await owner.mutate(() => jobs.remove(job.id));
          return {
            'success': true,
            'removed_job': {'id': job.jobUuid},
            'wake_registered': await _ownedPlatformChanged(owner),
          };
        }
        if (command.action == 'run') {
          final now = clock().toUtc();
          final claim = await owner.mutate(
            () => jobs.claim(
              job: job,
              dueAt: now,
              nextDueAt: job.nextDueAt,
              trigger: ScheduleRunTrigger.manualRun.name,
              now: now,
              force: true,
            ),
          );
          if (claim == null) {
            return {'success': false, 'error': 'Already running.'};
          }
          if (claim.shouldRun) {
            unawaited(
              _fire(
                job,
                claim.occurrence,
                transientPrompt: args['prompt'] as String?,
              ).catchError((Object error, StackTrace stackTrace) {
                AppLogger.instance.event(
                  scheduleFireErrorEvent(error),
                  fields: {
                    'jobId': LogValue.token(job.jobUuid),
                    'phase': LogValue.token('manual_fire'),
                    'errorCode': LogValue.errorCode(scheduleErrorCode(error)),
                  },
                  error: error,
                  stackTrace: stackTrace,
                );
              }),
            );
          }
          return {
            'success': claim.shouldRun,
            'job_id': job.jobUuid,
            'occurrence_id': claim.occurrence.id,
            'status': claim.shouldRun ? 'started' : 'skipped',
          };
        }
        final updated = command.action == 'pause'
            ? await owner.mutate(
                () => jobs.update(
                  job,
                  AgentScheduleJobsCompanion(
                    paused: const Value(true),
                    pausedReason: Value(args['reason'] as String? ?? 'paused'),
                  ),
                ),
              )
            : command.action == 'resume'
            ? await owner.mutate(
                () => jobs.update(
                  job,
                  const AgentScheduleJobsCompanion(
                    paused: Value(false),
                    pausedReason: Value(null),
                  ),
                ),
              )
            : await _update(job, args, origin, owner);
        return {
          'success': true,
          'job': _jobJson(updated),
          'wake_registered': await _ownedPlatformChanged(owner),
        };
      default:
        return {'success': false, 'error': 'Unknown cron action.'};
    }
  }

  Future<bool> _ownedPlatformChanged(ScheduledRunOwner owner) {
    owner.requireCurrent();
    // Registration is a native side effect: join a dispatched call to its end.
    return _platformChanged();
  }

  Future<bool> _platformChanged() async {
    try {
      await registerPlatform?.call();
      return true;
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.agentRuntimeCronPlatformDegraded,
        fields: {
          'phase': LogValue.token('register'),
          'errorCode': LogValue.errorCode(scheduleErrorCode(error)),
        },
        error: error,
        stackTrace: stackTrace,
      );
      return false;
    }
  }

  Future<AgentScheduleJob> _update(
    AgentScheduleJob job,
    Map<String, Object?> args,
    RuntimeTurnScope origin,
    ScheduledRunOwner owner,
  ) async {
    ParsedSchedule? schedule;
    DateTime? due;
    if (args['schedule'] is String) {
      schedule = parseSchedule(
        args['schedule'] as String,
        timeZone: job.timeZone,
        now: clock(),
      );
      due = schedule.nextAfter(clock().toUtc(), anchor: clock().toUtc());
    }
    final script = args['script'];
    final scriptPath = script is String && script.isNotEmpty
        ? '/home/cron/${job.jobUuid}/script-${_uuid.v4()}.js'
        : null;
    final noAgent =
        args['no_agent'] == true || (args['no_agent'] == null && job.noAgent);
    final effectiveScript = args['script'] == ''
        ? null
        : scriptPath ?? job.scriptPath;
    final effectivePrompt = args['prompt'] is String
        ? args['prompt'] as String
        : job.prompt;
    if (noAgent && effectiveScript == null) {
      throw const FormatException('Script required for no_agent');
    }
    if (!noAgent && effectivePrompt.trim().isEmpty) {
      throw const FormatException('Prompt required for agent job');
    }
    final changes = AgentScheduleJobsCompanion(
      name: args.containsKey('name')
          ? Value(args['name'] as String?)
          : const Value.absent(),
      prompt: args.containsKey('prompt')
          ? Value(args['prompt'] as String)
          : const Value.absent(),
      scheduleExpr: schedule == null
          ? const Value.absent()
          : Value(schedule.expression),
      scheduleKind: schedule == null
          ? const Value.absent()
          : Value(schedule.kind),
      nextDueAt: schedule == null ? const Value.absent() : Value(due),
      repeatRemaining: args.containsKey('repeat')
          ? Value(
              _repeat(
                args['repeat'],
                once:
                    schedule?.kind == 'once' ||
                    (schedule == null && job.scheduleKind == 'once'),
              ),
            )
          : const Value.absent(),
      paused: args.containsKey('paused')
          ? Value(args['paused'] == true)
          : const Value.absent(),
      skillsJson: args.containsKey('skills')
          ? Value(jsonEncode(_strings(args['skills'])))
          : const Value.absent(),
      enabledToolsetsJson: args.containsKey('enabled_toolsets')
          ? Value(
              _strings(args['enabled_toolsets']).isEmpty
                  ? null
                  : jsonEncode(_strings(args['enabled_toolsets'])),
            )
          : const Value.absent(),
      attachToSession: args.containsKey('attach_to_session')
          ? Value(args['attach_to_session'] == true)
          : const Value.absent(),
      continuity: args.containsKey('continuity')
          ? Value(args['continuity'] == true)
          : const Value.absent(),
      contextFromJson: args.containsKey('context_from')
          ? Value(jsonEncode(_strings(args['context_from'])))
          : const Value.absent(),
      noAgent: args.containsKey('no_agent')
          ? Value(noAgent)
          : const Value.absent(),
      scriptPath: args.containsKey('script')
          ? Value(effectiveScript)
          : const Value.absent(),
      pinnedModelKey: args.containsKey('pinned')
          ? Value(args['pinned'] == true ? origin.model.uniqueKey : null)
          : const Value.absent(),
    );
    // Publish a new source only after every command field has validated. The
    // durable job pointer is the commit point; failed persistence cannot change
    // bytes referenced by the active job (or an already claimed occurrence).
    if (scriptPath != null) {
      await owner.mutate(
        () => files.writeText(
          _home,
          WorkspacePath.parse(scriptPath),
          script as String,
          actor: WorkspaceActor.agent,
          mimeType: 'text/javascript',
        ),
      );
    }
    return owner.mutate(() => jobs.update(job, changes));
  }

  @override
  Future<void> runDue({required ScheduleRunTrigger trigger}) async {
    final owner = _beginOwner();
    try {
      await owner.mutate(() => jobs.markInterruptedUnknown(now: clock()));
      final now = clock().toUtc();
      final pending = await owner.read(
        () =>
            (database.select(database.agentScheduleOccurrences)
                  ..where(
                    (row) =>
                        row.status.equals('due') &
                        row.dueAt.isSmallerOrEqualValue(now),
                  )
                  ..orderBy([(row) => OrderingTerm.asc(row.dueAt)]))
                .get(),
      );
      for (final occurrence in pending) {
        final reclaimed = await _reclaimUnstarted(
          owner,
          occurrence,
          trigger,
          now,
        );
        if (reclaimed != null) {
          await _dispatchClaim(owner, reclaimed.$1, reclaimed.$2);
        }
      }
      for (final job in await owner.read(jobs.list)) {
        if (job.paused ||
            job.nextDueAt == null ||
            job.nextDueAt!.isAfter(now)) {
          continue;
        }
        final schedule = parseSchedule(
          job.scheduleExpr,
          timeZone: job.timeZone,
          now: job.createdAt,
        );
        final due =
            schedule.latestDue(job.nextDueAt!, now, anchor: job.nextDueAt) ??
            job.nextDueAt!;
        final next = schedule.nextAfter(due, anchor: job.nextDueAt);
        final missed = schedule.missedBefore(job.nextDueAt!, due);

        final claim = await owner.mutate(
          () => jobs.claim(
            job: job,
            dueAt: due,
            nextDueAt: next,
            trigger: trigger.name,
            now: now,
            missedFromAt: missed.from,
            missedThroughAt: missed.through,
            missedCount: missed.count,
          ),
        );
        if (claim?.shouldRun == true) {
          await _dispatchClaim(owner, job, claim!.occurrence);
        }
      }
      owner.requireCurrent();
      await _platformChanged();
    } finally {
      await _settleOwner(owner);
    }
  }

  Future<(AgentScheduleJob, AgentScheduleOccurrence)?> _reclaimUnstarted(
    ScheduledRunOwner owner,
    AgentScheduleOccurrence pending,
    ScheduleRunTrigger trigger,
    DateTime now,
  ) => owner.mutate(
    () => jobs.reclaimUnstarted(pending, trigger: trigger.name, now: now),
  );

  Future<void> _dispatchClaim(
    ScheduledRunOwner owner,
    AgentScheduleJob job,
    AgentScheduleOccurrence occurrence,
  ) async {
    var dispatched = false;
    try {
      logScheduleDeadline(
        jobId: job.id,
        trigger: occurrence.trigger ?? 'unknown',
        dueAt: occurrence.dueAt,
        firstDueAt: job.nextDueAt ?? occurrence.dueAt,
        observedAt: clock().toUtc(),
        missedCount: occurrence.missedCount,
      );
      // Arm the next OS wake before a long fire, including Android one-offs.
      owner.requireCurrent();
      await _platformChanged();
      owner.requireCurrent();
      // There is no await between admission and _fire creating its owner.
      // Once fire preparation begins its effects may be unknown; never replay.
      dispatched = true;
      await _fire(job, occurrence);
    } on Object {
      if (!dispatched) {
        try {
          await schedulePhase('claim_release', () async {
            // This scan remains a close-hook drain owner until the write ends.
            // Cutover cannot close its captured DB while returning the claim.
            await (database.update(database.agentScheduleOccurrences)..where(
                  (row) =>
                      row.id.equals(occurrence.id) &
                      row.status.equals('claimed') &
                      row.claimToken.equals(occurrence.claimToken!) &
                      row.startedAt.isNull() &
                      row.runId.isNull() &
                      row.sessionId.isNull(),
                ))
                .write(
                  const AgentScheduleOccurrencesCompanion(
                    status: Value('due'),
                    claimToken: Value(null),
                  ),
                );
          });
        } catch (error, stack) {
          owner.cleanupFailed(error, stack);
          rethrow;
        }
      }
      rethrow;
    }
  }

  Future<void> _fire(
    AgentScheduleJob job,
    AgentScheduleOccurrence occurrence, {
    String? transientPrompt,
  }) async {
    final owner = _beginOwner();
    try {
      await _performFire(owner, job, occurrence, transientPrompt);
    } catch (error, stack) {
      owner.cleanupFailed(error, stack);
      rethrow;
    } finally {
      await _settleOwner(owner);
    }
  }

  Future<void> _performFire(
    ScheduledRunOwner owner,
    AgentScheduleJob job,
    AgentScheduleOccurrence occurrence,
    String? transientPrompt,
  ) async {
    AgentSessionRecord? session;
    AgentRun? run;
    Timer? heartbeat;
    try {
      final current = await owner.mutate(() => jobs.jobForDispatch(occurrence));
      if (current == null) return;
      job = current;
      owner.policy = await owner.read(
        () => owner.authority.privacyPolicy(owner.authority.identity),
      );
      owner.policy!.requireCurrent();
      session = await owner.mutate(
        () => sessions.createSession(
          kind: AgentSessionKind.scheduled,
          conversationId: job.conversationId,
          scheduleJobId: job.id,
        ),
      );
      final extraMetadata = await owner.read(
        () async => await runMetadata?.call(job) ?? const <String, Object?>{},
      );
      final executionSyncId = _uuid.v4();
      owner.executionLease = await owner.mutate(
        () => runs.tryAcquireExecutionLease(executionSyncId),
      );
      if (owner.executionLease == null) {
        throw StateError('Run identity collision');
      }
      run = await owner.mutate(
        () => runs.createRun(
          query: 'Scheduled agent request',
          title: job.name ?? 'Scheduled agent run',
          conversationId: job.conversationId,
          runType: 'agent_v2_scheduled',
          executionSyncId: executionSyncId,
          metadata: {
            'agentRuntimeVersion': 2,
            'agentCronJobUuid': job.jobUuid,
            'occurrenceId': occurrence.id,
            'sessionUuid': session!.sessionUuid,
            ...extraMetadata,
          },
        ),
      );
      final fireSession = session!;
      final fireRun = run!;
      final token = owner.bind(fireRun, scriptOnly: job.noAgent);
      registerOwner(fireRun, token, owner.completion);
      owner.requireCurrent();
      final started = await owner.mutate(
        () => jobs.markStarted(
          occurrence.id,
          claimToken: occurrence.claimToken!,
          runId: fireRun.id,
          sessionId: fireSession.id,
        ),
      );
      if (!started) throw const AgentRunCancelledException();
      heartbeat = Timer.periodic(const Duration(minutes: 1), (_) {
        if (owner.isCancelled) return;
        owner.track(
          jobs
              .heartbeat(occurrence.id, claimToken: occurrence.claimToken!)
              .then<void>((owned) {
                if (!owned) owner.cancel();
              })
              .catchError((Object error, StackTrace stackTrace) {
                AppLogger.instance.event(
                  scheduleTickErrorEvent(error),
                  fields: {
                    'trigger': LogValue.token('heartbeat'),
                    'phase': LogValue.token('heartbeat'),
                    'reason': LogValue.token(scheduleFailureReason(error)),
                    'errorCode': LogValue.errorCode(scheduleErrorCode(error)),
                  },
                  error: scheduleUnderlyingError(error),
                  stackTrace: stackTrace,
                );
              }),
        );
      });
      await owner.mutate(
        () => runs.updateRun(id: fireRun.id, status: AgentRunStatus.running),
      );
      ScheduledFireResult? scriptResult;
      if (job.scriptPath != null) {
        scriptResult = await _runScheduledScript(
          job: job,
          occurrence: occurrence,
          session: fireSession,
          run: fireRun,
          owner: owner,
          script: await owner.readJoined(
            () => _readScript(job.scriptPath!, owner.requireCurrent),
          ),
        );
      }
      // Unknown script effects are terminal for this occurrence. Never ask a
      // model to infer success from absent input, or retry the preprocessing.
      final result =
          job.noAgent ||
              scriptResult != null &&
                  scriptResult.status != CronOccurrenceStatus.completed
          ? scriptResult!
          : await fire.runAgent(
              job: job,
              occurrence: occurrence,
              session: fireSession,
              run: fireRun,
              owner: owner,
              prompt: await owner.readJoined(() async {
                final prompt = await _assembledPrompt(
                  job,
                  transientPrompt,
                  owner.requireCurrent,
                );
                if (await owner.mutate(
                      () => jobs.jobForDispatch(occurrence, started: true),
                    ) ==
                    null) {
                  throw const AgentRunCancelledException();
                }
                return scriptResult == null
                    ? prompt
                    : '$prompt\n\nPreprocessing output:\n${scriptResult.text ?? ''}';
              }),
              skills: _strings(jsonDecode(job.skillsJson)),
              continuityPath: '/home/cron/${job.jobUuid}/',
            );
      owner.authority.requireCurrent();
      var resultStatus = result.status;
      var deliveredId = <int?>[null];
      final output = result.text;
      if (resultStatus == CronOccurrenceStatus.completed &&
          output != null &&
          output.trim().isNotEmpty &&
          output.trim() != '[SILENT]') {
        await owner.mutate(() => _saveState(job, output));
      }
      if (resultStatus == CronOccurrenceStatus.completed &&
          output != null &&
          output.trim().isNotEmpty &&
          output.trim() != '[SILENT]') {
        deliveredId[0] = await owner.mutate(
          () => _deliver(job, occurrence, fireSession, fireRun, output),
        );
      }
      await owner.finish(
        () => jobs.finish(
          occurrence,
          status: resultStatus.name,
          outcomeCode: result.outcomeCode,
          deliveredMessageId: deliveredId[0],
        ),
      );
      await owner.finish(
        () async => runs.updateRun(
          id: fireRun.id,
          status: resultStatus == CronOccurrenceStatus.completed
              ? AgentRunStatus.completed
              : AgentRunStatus.failed,
          resultMarkdown: output,
          metadata: result.admissionFailure == null
              ? null
              : {
                  ...runs.decodeMetadata(
                    (await runs.getRun(fireRun.id)).metadata,
                  ),
                  'privacyAdmissionFailure': result.admissionFailure!.name,
                },
          markCompletedAt: true,
        ),
      );
      if (deliveredId[0] != null) {
        try {
          owner.requireCurrent();
          await notifier.notify(
            job: job,
            occurrence: occurrence,
            messageId: deliveredId[0]!,
          );
        } catch (error, stackTrace) {
          AppLogger.instance.event(
            LogEvents.agentRuntimeCronNotificationDegraded,
            fields: {
              'jobId': LogValue.token(job.jobUuid),
              'phase': LogValue.token('notify'),
              'errorCode': LogValue.errorCode(scheduleErrorCode(error)),
            },
            error: error,
            stackTrace: stackTrace,
          );
        }
      }
    } on AgentRunCancelledException {
      AppLogger.instance.event(
        LogEvents.agentRuntimeCronFireCancelled,
        fields: {
          'jobId': LogValue.count(job.id),
          'phase': LogValue.token('fire'),
          'errorCode': LogValue.errorCode(AppErrorCode.agentRunCancelled),
        },
      );
      await jobs.finish(
        occurrence,
        status: 'unknown',
        outcomeCode: 'interrupted',
      );
      if (run != null) {
        await runs.markRunTerminalIfActive(
          id: run.id,
          status: AgentRunStatus.cancelled,
          metadataPatch: const {AgentRunLifecycle.statusReason: 'interrupted'},
        );
      }
    } on LocalDataWorkAdmissionException {
      AppLogger.instance.event(
        LogEvents.agentRuntimeCronFireCancelled,
        fields: {
          'jobId': LogValue.count(job.id),
          'phase': LogValue.token('fire'),
          'errorCode': LogValue.errorCode(
            AppErrorCode.localDataWorkAdmissionBlocked,
          ),
        },
      );
      await jobs.finish(
        occurrence,
        status: 'unknown',
        outcomeCode: 'identity_changed',
      );
      if (run != null) {
        await runs.markRunTerminalIfActive(
          id: run.id,
          status: AgentRunStatus.cancelled,
          metadataPatch: const {
            AgentRunLifecycle.statusReason: 'identity_changed',
          },
        );
      }
    } on AiTransferAdmissionException catch (error) {
      AppLogger.instance.event(
        LogEvents.agentRuntimeCronFireFailed,
        fields: {
          'jobId': LogValue.count(job.id),
          'phase': LogValue.token('privacy_admission'),
          'reason': LogValue.token(error.reason.name),
          'errorCode': LogValue.errorCode(scheduleErrorCode(error)),
        },
      );
      await jobs.finish(
        occurrence,
        status: 'blocked',
        outcomeCode: 'privacy_${error.reason.name}',
      );
      if (run != null) {
        await runs.markRunTerminalIfActive(
          id: run.id,
          status: AgentRunStatus.failed,
          metadataPatch: {
            AgentRunLifecycle.statusReason: 'consent_blocked',
            'privacyAdmissionFailure': error.reason.name,
          },
        );
      }
    } on TimeoutException {
      AppLogger.instance.event(
        LogEvents.agentRuntimeCronFireTimedOut,
        fields: {
          'jobId': LogValue.count(job.id),
          'phase': LogValue.token('fire'),
          'errorCode': LogValue.errorCode(AppErrorCode.agentCronTimedOut),
        },
      );
      await jobs.finish(
        occurrence,
        status: 'unknown',
        outcomeCode: 'timed_out',
      );
      if (run != null) {
        await runs.updateRun(
          id: run.id,
          status: AgentRunStatus.failed,
          markCompletedAt: true,
        );
      }
    } catch (error, stackTrace) {
      // Report the execution cause before terminal writes: those can fail too,
      // and their original failure must remain visible to the scan owner.
      final timedOut = failureIsTimedOut(scheduleUnderlyingError(error));
      AppLogger.instance.event(
        scheduleFireErrorEvent(error),
        fields: {
          'jobId': LogValue.count(job.id),
          'phase': LogValue.token('fire'),
          'errorCode': LogValue.errorCode(scheduleErrorCode(error)),
        },
        error: scheduleUnderlyingError(error),
        stackTrace: stackTrace,
      );
      await jobs.finish(
        occurrence,
        status: timedOut ? 'unknown' : 'failed',
        outcomeCode: timedOut ? 'timed_out' : 'execution_failed',
      );
      if (run != null) {
        await runs.updateRun(
          id: run.id,
          status: AgentRunStatus.failed,
          markCompletedAt: true,
        );
      }
    } finally {
      heartbeat?.cancel();
    }
  }

  Future<ScheduledFireResult> _runScheduledScript({
    required AgentScheduleJob job,
    required AgentScheduleOccurrence occurrence,
    required AgentSessionRecord session,
    required AgentRun run,
    required ScheduledRunOwner owner,
    required String script,
  }) async {
    final timer = Stopwatch()..start();
    final phase = job.noAgent ? 'schedule_script' : 'schedule_preprocessing';
    AppLogger.instance.event(
      LogEvents.agentCapabilityExecutionStarted,
      fields: {'phase': LogValue.token(phase), 'jobId': LogValue.count(job.id)},
    );
    // Commit uncertainty before executing. Recovery already treats started
    // occurrences as unknown, so a crash cannot replay a script's effects.
    await owner.mutate(
      () => sessions.append(session.id, [
        SessionMessageDraft(
          role: SessionRole.notice,
          kind: SessionMessageKind.notice,
          content: const [],
          turnRunId: run.id,
          effect: SessionEffect.unknown,
          display: SessionDisplayMetadata(
            hidden: true,
            extra: {'schedulePhase': phase, 'status': 'started'},
          ),
        ),
      ]),
    );
    if (await owner.mutate(
          () => jobs.jobForDispatch(occurrence, started: true),
        ) ==
        null) {
      throw const AgentRunCancelledException();
    }
    final result = await fire.runScript(
      job: job,
      occurrence: occurrence,
      session: session,
      run: run,
      owner: owner,
      script: script,
    );
    await owner.finish(
      () => sessions.append(session.id, [
        SessionMessageDraft(
          role: SessionRole.notice,
          kind: SessionMessageKind.notice,
          content: [if (result.text != null) SessionTextPart(result.text!)],
          turnRunId: run.id,
          effect: result.status == CronOccurrenceStatus.completed
              ? SessionEffect.executed
              : SessionEffect.unknown,
          display: SessionDisplayMetadata(
            hidden: true,
            extra: {
              'schedulePhase': phase,
              'status': result.status.name,
              if (result.outcomeCode != null) 'outcomeCode': result.outcomeCode,
            },
          ),
        ),
      ]),
    );
    AppLogger.instance.event(
      switch (result.status) {
        CronOccurrenceStatus.completed => LogEvents.agentCapabilityExecutionOk,
        CronOccurrenceStatus.blocked =>
          LogEvents.agentCapabilityExecutionBlocked,
        CronOccurrenceStatus.unknown =>
          LogEvents.agentRuntimeObservationDegraded,
        _ => LogEvents.agentCapabilityExecutionFailed,
      },
      fields: {
        'phase': LogValue.token(phase),
        'jobId': LogValue.count(job.id),
        'status': LogValue.token(result.status.name),
        'stdoutChars': LogValue.count(result.text?.length ?? 0),
        'durationMs': LogValue.elapsed(timer.elapsed),
        if (result.status != CronOccurrenceStatus.completed) ...{
          'reason': LogValue.token(result.outcomeCode ?? 'unspecified'),
          'failureType': LogValue.errorType(null),
          'errorCode': LogValue.errorCode(
            AppErrorCode.agentCronFailureUnclassified,
          ),
        },
      },
    );
    return result;
  }

  Future<String> _assembledPrompt(
    AgentScheduleJob job,
    String? transientPrompt,
    void Function() checkCurrent,
  ) async {
    checkCurrent();
    final parts = <String>[];
    if (job.continuity) {
      final prior = await _readState(job.jobUuid, checkCurrent);
      if (prior != null) parts.add('Previous output:\n$prior');
    }
    for (final id in _strings(jsonDecode(job.contextFromJson))) {
      checkCurrent();
      final source = await jobs.find(id);
      checkCurrent();
      if (source == null) {
        throw const FormatException('Referenced job unavailable');
      }
      final prior = await _readState(source.jobUuid, checkCurrent);
      if (prior != null) {
        parts.add(
          'Previous output from ${source.name ?? source.jobUuid}:\n$prior',
        );
      }
    }
    parts.add(job.prompt);
    if (transientPrompt != null && transientPrompt.trim().isNotEmpty) {
      parts.add(transientPrompt);
    }
    checkCurrent();
    return parts.join('\n\n');
  }

  Future<String?> _readState(
    String jobUuid,
    void Function() checkCurrent,
  ) async {
    final path = WorkspacePath.parse('/home/cron/$jobUuid/last-output.txt');
    try {
      final source = await readRuntimeWorkspaceText(
        files,
        _home,
        path,
        checkCurrent: checkCurrent,
      );
      if (source.totalLines > 10000) {
        throw const FormatException('Prior output too large');
      }
      return source.prefix(10000);
    } on WorkspaceException catch (error) {
      if (error.errorCode == AppErrorCode.workspaceNotFound) return null;
      rethrow;
    }
  }

  Future<void> _saveState(AgentScheduleJob job, String output) async {
    final path = WorkspacePath.parse(
      '/home/cron/${job.jobUuid}/last-output.txt',
    );
    final prior = await files.stat(_home, path);
    await files.writeText(
      _home,
      path,
      output,
      actor: WorkspaceActor.agent,
      expectedRevision: prior?.revision,
      mimeType: 'text/plain',
    );
  }

  Future<String> _readScript(String path, void Function() checkCurrent) async {
    final source = await readRuntimeWorkspaceText(
      files,
      _home,
      WorkspacePath.parse(path),
      checkCurrent: checkCurrent,
    );
    if (source.totalLines > 10000) {
      throw const FormatException('Script too large');
    }
    return source.prefix(10000);
  }

  Future<int?> _deliver(
    AgentScheduleJob job,
    AgentScheduleOccurrence occurrence,
    AgentSessionRecord session,
    AgentRun run,
    String output,
  ) => database.transaction(() async {
    final conversationId = job.conversationId;
    if (conversationId == null || job.deliver == 'local') return null;
    final message = await messages.createMessage(
      conversationId: conversationId,
      content: output,
      role: MessageRole.assistant,
    );
    if (message == null) return null;
    await messages.updateRequestMetadata(
      message.id,
      jsonEncode({
        'agentRuntimeVersion': 2,
        'agentCronJobUuid': job.jobUuid,
        'occurrenceId': occurrence.id,
      }),
    );
    await runs.updateRun(id: run.id, assistantMessageId: message.id);
    if (job.attachToSession) {
      final writer = sessions;
      if (writer is! DriftSessionStore || !writer.ownsDatabase(database)) {
        throw StateError(
          'Scheduled delivery requires its database session writer',
        );
      }
      final chat = await writer.openChatSession(conversationId);
      await writer.enqueueScheduledDelivery(
        sessionId: chat.id,
        occurrenceId: occurrence.id,
        messageId: message.id,
        prompt: job.prompt,
        output: output,
      );
    }
    return message.id;
  });

  String _requiredString(Map<String, Object?> args, String key) {
    final value = args[key];
    if (value is! String || value.trim().isEmpty) {
      throw FormatException('$key is required');
    }
    return value.trim();
  }

  List<String> _strings(Object? value) {
    if (value == null) return const [];
    if (value is! List || value.any((entry) => entry is! String)) {
      throw const FormatException('Expected a list of names');
    }
    return value.cast<String>();
  }

  int? _repeat(Object? value, {required bool once}) {
    if (value == null) return once ? 1 : null;
    if (value is int) return value < 1 ? null : value;
    if (value is String) {
      final raw = value.trim().toLowerCase();
      if (const {'forever', 'infinite', 'inf', 'none', ''}.contains(raw)) {
        return null;
      }
      if (const {'once', 'one', '1x'}.contains(raw)) return 1;
      final parsed = int.tryParse(raw);
      if (parsed != null) return parsed < 1 ? null : parsed;
    }
    throw const FormatException('Invalid repeat value');
  }

  Map<String, Object?> _jobJson(AgentScheduleJob job) => {
    'id': job.jobUuid,
    'name': job.name,
    'schedule': job.scheduleExpr,
    'next_run_at': job.nextDueAt?.toUtc().toIso8601String(),
    'paused': job.paused,
    'repeat': job.repeatRemaining,
    'skills': _strings(jsonDecode(job.skillsJson)),
    'no_agent': job.noAgent,
    'last_outcome': job.lastOutcome,
  };
}
