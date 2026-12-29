// SPDX-License-Identifier: MIT
import 'package:unboundchat/services/agent/runtime/contracts/turn_analytics.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/services/agent/trace/agent_fault_classifier.dart';
import 'dart:async';
import 'package:unboundchat/home_shell_gate.dart';
import 'package:unboundchat/services/agent/runtime/facade/startup_reconciler.dart';
import 'package:unboundchat/services/agent/runtime/contracts/capability_gateway.dart';
import 'dart:convert';
import 'dart:io';
import 'package:dio/dio.dart';
import 'package:sqlite3/sqlite3.dart' show SqliteException;
import 'dart:typed_data';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show debugPrint;

import 'package:drift/drift.dart' show Value;
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:platform_api/diagnostic_projection.dart';
import 'package:sentry_flutter/sentry_flutter.dart' as sentry;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart'
    show AgentRunStatus, MessageRole, MessageStatus;
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_schedule_job_repository.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_schedule_repository.dart';
import 'package:unboundchat/features/agent/domain/runtime/session_message.dart';
import 'package:unboundchat/features/chat/data/repositories/message_repository_impl.dart';
import 'package:unboundchat/features/chat/data/repositories/conversation_repository_impl.dart';
import 'package:unboundchat/services/sync/sync_queue_manager.dart';
import 'package:unboundchat/features/workspace/data/drift_workspace_file_store.dart';
import 'package:unboundchat/features/workspace/domain/workspace_file_store.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/services/agent/agent_run_lifecycle.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/agent/runtime/schedule/schedule_engine.dart';
import 'package:unboundchat/services/agent/runtime/contracts/turn_types.dart';
import 'package:unboundchat/services/agent/runtime/contracts/session_store.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/services/agent/runtime/schedule/schedule_diagnostics.dart';
import 'package:unboundchat/services/agent/runtime/schedule/schedule_migration.dart';
import 'package:unboundchat/services/agent/runtime/schedule/schedule_headless.dart';
import 'package:unboundchat/services/agent/runtime/schedule/schedule_provider.dart';
import 'package:unboundchat/services/agent/runtime/schedule/schedule_headless_context.dart';
import 'package:unboundchat/services/agent/runtime/schedule/schedule_parser.dart';
import 'package:unboundchat/services/agent/runtime/schedule/schedule_run_ownership.dart';
import 'package:unboundchat/services/agent/runtime/session/drift_session_store.dart';

import '../../../../../helpers/runtime_privacy_fixture.dart';
import '../../../../../helpers/test_data_builders.dart';
import '../../../../../helpers/test_database.dart';
import '../../../../../support/sentry_boundary_harness.dart';

import '../../../../features/workspace/data/workspace_document_snapshot_test.dart';
import '../identity/runtime_context_snapshot_test.dart'
    show CountingWorkspaceReader;

part 'schedule_update_regression_fixtures.dart';
part 'schedule_effect_join_fixtures.dart';
part 'schedule_bounded_text_fixtures.dart';
part 'schedule_cold_start_fixtures.dart';
part 'schedule_failure_fixtures.dart';
part 'schedule_preprocessing_fixtures.dart';
part 'schedule_claim_fixtures.dart';
part 'schedule_deletion_fixtures.dart';

class _Files extends Fake
    implements WorkspaceFileStore, WorkspaceSnapshotReader {
  final values = <String, String>{};
  final pageOffsets = <int>[];
  final pageLimits = <int>[];
  Future<void> Function(WorkspacePath, int)? beforePage;
  String Function(WorkspaceTextPage)? pageText;
  int snapshotReadCount = 0;
  Future<void> Function(WorkspacePath)? beforeSnapshot;
  String? snapshotFailure;

  @override
  Future<Uint8List> readBytes(
    WorkspaceScopeBinding scope,
    WorkspacePath path, {
    int maxBytes = 26214400,
  }) async {
    final bytes = Uint8List.fromList(utf8.encode(values[path.display]!));
    if (bytes.length > maxBytes) {
      throw const FormatException('fixture byte cap');
    }
    return bytes;
  }

  @override
  Future<WorkspaceTextRevision> readTextSnapshot(
    WorkspaceScopeBinding scope,
    WorkspacePath path, {
    String? expectedFileUuid,
    int? expectedRevision,
    int? historicalRevision,
    void Function()? checkCurrent,
  }) async {
    checkCurrent?.call();
    final value = values[path.display];
    if (value == null) {
      throw const WorkspaceException(AppErrorCode.workspaceNotFound);
    }
    final entry = _entry(path, value);
    snapshotReadCount++;
    await beforeSnapshot?.call(path);
    checkCurrent?.call();
    if (values[path.display] != value) {
      throw const WorkspaceException(AppErrorCode.workspaceRevisionConflict);
    }
    if ((expectedFileUuid != null && expectedFileUuid != entry.fileUuid) ||
        (expectedRevision != null && expectedRevision != entry.revision) ||
        historicalRevision != null) {
      throw const WorkspaceException(AppErrorCode.workspaceRevisionConflict);
    }
    return WorkspaceTextRevision(
      entry: entry,
      headRevision: entry.revision,
      source: WorkspaceSnapshotSource.physicalVerified,
      text: snapshotFailure == null ? value : '',
      extractionFailureCode: snapshotFailure,
    );
  }

  @override
  Future<WorkspaceEntry?> stat(
    WorkspaceScopeBinding scope,
    WorkspacePath path,
  ) async {
    final value = values[path.display];
    return value == null ? null : _entry(path, value);
  }

  WorkspaceEntry _entry(WorkspacePath path, String text) => WorkspaceEntry(
    fileUuid: 'script',
    path: path,
    kind: WorkspaceEntryKind.file,
    sizeBytes: utf8.encode(text).length,
    contentHash: sha256.convert(utf8.encode(text)).toString(),
    revision: 1,
    updatedAt: DateTime.utc(2026),
  );

  @override
  Future<WorkspaceEntry> writeText(
    WorkspaceScopeBinding scope,
    WorkspacePath path,
    String content, {
    required WorkspaceActor actor,
    WorkspaceFileExpectation expectation = const WorkspaceFileExpectation.any(),
    int? expectedRevision,
    bool createOnly = false,
    void Function()? beforePublication,
    int? originRunId,
    String? mimeType,
  }) async {
    values[path.display] = content;
    return _entry(path, content);
  }

  @override
  Future<WorkspaceTextPage> readText(
    WorkspaceScopeBinding scope,
    WorkspacePath path, {
    int offset = 1,
    int limit = 500,
    Future<void>? cancellationSignal,
    void Function()? checkCurrent,
  }) async {
    if (limit > 2000) throw const FormatException('fixture native page cap');
    checkCurrent?.call();
    pageOffsets.add(offset);
    pageLimits.add(limit);
    await beforePage?.call(path, offset);
    checkCurrent?.call();
    final value = values[path.display]!;
    final lines = value.split('\n');
    final end = (offset + limit - 1).clamp(offset - 1, lines.length);
    final page = WorkspaceTextPage(
      entry: _entry(path, value),
      text: lines.sublist(offset - 1, end).join('\n'),
      startLine: offset,
      endLine: end,
      totalLines: lines.length,
      truncated: end < lines.length,
    );
    return pageText == null
        ? page
        : WorkspaceTextPage(
            entry: page.entry,
            text: pageText!(page),
            startLine: page.startLine,
            endLine: page.endLine,
            totalLines: page.totalLines,
            truncated: page.truncated,
          );
  }
}

class _Fire implements ScheduleFireDelegate {
  int agentCalls = 0;
  int scriptCalls = 0;
  String? receivedScript;
  String? receivedPrompt;
  String output = 'Done';
  String? observedPrompt;
  String? observedScript;
  ScheduledFireResult? resultOverride;
  ScheduledFireResult? scriptResultOverride;
  Future<void> Function()? beforeScript;
  Completer<void>? gate;
  Future<void> Function()? beforeResult;

  @override
  Future<ScheduledFireResult> runAgent({
    required AgentScheduleJob job,
    required AgentScheduleOccurrence occurrence,
    required dynamic session,
    required AgentRun run,
    required ScheduledRunOwner owner,
    required String prompt,
    required List<String> skills,
    required String continuityPath,
  }) async {
    agentCalls++;
    observedPrompt = prompt;
    receivedPrompt = prompt;
    await gate?.future;
    await beforeResult?.call();
    return resultOverride ?? ScheduledFireResult.completed(output);
  }

  @override
  Future<ScheduledFireResult> runScript({
    required AgentScheduleJob job,
    required AgentScheduleOccurrence occurrence,
    required dynamic session,
    required AgentRun run,
    required ScheduledRunOwner owner,
    required String script,
  }) async {
    scriptCalls++;
    observedScript = script;
    receivedScript = script;
    await beforeScript?.call();
    return scriptResultOverride ??
        resultOverride ??
        ScheduledFireResult.completed(output);
  }
}

class _StartupGateway extends Fake implements RuntimeCapabilityGateway {}

class _Notifier implements ScheduleDeliveryNotifier {
  int count = 0;
  final entered = Completer<void>();
  Future<void>? held;
  @override
  Future<void> notify({
    required AgentScheduleJob job,
    required AgentScheduleOccurrence occurrence,
    required int messageId,
  }) async {
    count++;
    if (!entered.isCompleted) entered.complete();
    await held;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  _registerScheduleEffectJoinTests();
  _registerScheduleColdStartTests();
  _registerUnstartedClaimRecoveryTests();
  final now = DateTime.utc(2026, 9, 28, 12);

  test('Exact cron-fire IDs project missing and unknown phases', () async {
    final boundary = SentryBoundaryHarness();
    await boundary.start();
    const events = [
      'agent.runtime_cron_fire.cancelled',
      'agent.runtime_cron_fire.failed',
      'agent.runtime_cron_fire.timed_out',
    ];
    const raw = {'job_id': 41, 'operation_id': 42};
    const expected = {'phase': 'malformed'};
    final embedded = <sentry.Breadcrumb>[];
    for (final event in events) {
      for (final data in [
        raw,
        {...raw, 'phase': 'private_canary'},
      ]) {
        expect(projectDiagnosticBreadcrumb(event, data), expected);
        final crumb = sentry.Breadcrumb(
          message: event,
          category: 'app',
          type: 'default',
          data: data,
        );
        await sentry.Sentry.addBreadcrumb(crumb);
        embedded.add(crumb);
      }
    }
    expect(projectDiagnosticBreadcrumb('${events.first}.other', raw), isNull);
    expect(
      projectDiagnosticBreadcrumb(events[1], {
        'phase': 'owner_cleanup',
        'errorCode': AppErrorCode.agentCronNativeCleanupUnproved,
      }),
      {
        'phase': 'owner_cleanup',
        'errorCode': AppErrorCode.agentCronNativeCleanupUnproved,
      },
    );
    await sentry.Sentry.configureScope((scope) async {
      expect(scope.breadcrumbs.map((crumb) => crumb.data), [
        for (final _ in embedded) expected,
      ]);
      await scope.clearBreadcrumbs();
    });
    await sentry.Sentry.captureEvent(
      sentry.SentryEvent(
        message: sentry.SentryMessage('application_error'),
        breadcrumbs: embedded,
      ),
    );
    final event = await boundary.transport.singleEvent();
    final crumbs = (event['breadcrumbs'] as List).cast<Map>();
    expect(crumbs.map((crumb) => crumb['data']), [
      for (final _ in embedded) expected,
    ]);
  });

  test('Hermes five forms use the device time zone', () {
    final recurring = parseSchedule('30m', timeZone: 'Europe/Zagreb', now: now);
    expect(recurring.kind, 'interval');
    expect(
      recurring.nextAfter(now, anchor: now),
      now.add(const Duration(minutes: 30)),
    );
    final delay = parseSchedule('in 2h', timeZone: 'Europe/Zagreb', now: now);
    expect(delay.onceAt, now.add(const Duration(hours: 2)));
    final day = parseSchedule(
      'weekdays at 9am',
      timeZone: 'Europe/Zagreb',
      now: now,
    );
    expect(day.kind, 'dayTime');
    expect(day.nextAfter(now), DateTime.utc(2026, 9, 29, 7));
    final cron = parseSchedule(
      '0 9 * * *',
      timeZone: 'Europe/Zagreb',
      now: now,
    );
    expect(cron.nextAfter(now), DateTime.utc(2026, 9, 29, 7));
    final once = parseSchedule(
      '2026-10-01T09:00:00',
      timeZone: 'Europe/Zagreb',
      now: now,
    );
    expect(once.onceAt, DateTime.utc(2026, 10, 1, 7));
  });

  test('leap-day cron rules survive more than one year without a fire', () {
    final rule = parseSchedule(
      '0 9 29 2 *',
      timeZone: 'Europe/Zagreb',
      now: DateTime.utc(2025, 3, 1),
    );
    expect(
      rule.nextAfter(DateTime.utc(2025, 3, 1)),
      DateTime.utc(2028, 2, 29, 8),
    );
    expect(
      rule.latestDue(DateTime.utc(2024, 2, 29, 8), DateTime.utc(2028, 3, 1)),
      DateTime.utc(2028, 2, 29, 8),
    );
  });

  late AppDatabase db;
  late AgentScheduleJobRepository jobs;
  late _Files files;
  late _Fire fire;
  late _Notifier notifier;
  late DriftScheduleEngine engine;
  late int conversationId;

  setUp(() async {
    db = createTestDatabase();
    addTearDown(db.close);
    conversationId = (await insertTestConversation(db)).id;
    jobs = AgentScheduleJobRepository(db, clock: () => now);
    files = _Files();
    fire = _Fire();
    notifier = _Notifier();
    engine = DriftScheduleEngine(
      authority: ScheduleRunAuthority(
        privacyPolicy: runtimePrivacyPolicyFixture,
        identity: db.localDataIdentity,
        barrier: LocalDataWorkAdmissionBarrier(db.localDataIdentity),
        generation: 0,
        beginTransfer: () => null,
      ),
      registerOwner: (_, _, _) {},
      database: db,
      jobs: jobs,
      sessions: DriftSessionStore(db),
      runs: AgentRunRepository(db),
      messages: MessageRepositoryImpl(db),
      files: files,
      fire: fire,
      notifier: notifier,
      timeZone: () => 'Europe/Zagreb',
      clock: () => now,
    );
  });

  Future<AgentScheduleJob> makeJob({
    DateTime? due,
    bool attach = false,
    bool noAgent = false,
    String? script,
  }) => jobs.create(
    prompt: noAgent ? '' : 'Check the site',
    scheduleExpr: 'every 1h',
    scheduleKind: 'interval',
    timeZone: 'Europe/Zagreb',
    nextDueAt: due ?? now,
    conversationId: conversationId,
    attachToSession: attach,
    noAgent: noAgent,
    scriptPath: noAgent ? '/home/cron/script.js' : null,
  );

  test('Schedule execution and overlap omit database references', () async {
    final boundary = SentryBoundaryHarness();
    boundary.watchBreadcrumbSink(await boundary.start());
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);

    final overlapping = await makeJob();
    final claim = (await jobs.claim(
      job: overlapping,
      dueAt: now,
      nextDueAt: now.add(const Duration(hours: 1)),
      trigger: 'foregroundTick',
      now: now,
    ))!;
    expect(claim.shouldRun, isTrue);
    await jobs.markStarted(
      claim.occurrence.id,
      claimToken: claim.occurrence.claimToken!,
    );
    final overlap = (await jobs.claim(
      job: (await jobs.find(overlapping.jobUuid))!,
      dueAt: now.add(const Duration(hours: 1)),
      nextDueAt: now.add(const Duration(hours: 2)),
      trigger: 'foregroundTick',
      now: now.add(const Duration(hours: 1)),
    ))!;
    expect(overlap.shouldRun, isFalse);

    final script = await makeJob(noAgent: true);
    files.values[script.scriptPath!] = 'void 0';
    fire.scriptResultOverride = const ScheduledFireResult.unknown(
      'unreviewed_outcome',
    );
    await engine.runDue(trigger: ScheduleRunTrigger.foregroundTick);
    expect((await jobs.occurrences(script.id)).single.status, 'unknown');

    await makeJob();
    final entered = Completer<void>();
    final release = Completer<void>();
    fire.beforeResult = () {
      entered.complete();
      return release.future;
    };
    final scan = expectLater(
      engine.runDue(trigger: ScheduleRunTrigger.appResume),
      throwsA(isA<AgentRunCancelledException>()),
    );
    await entered.future;
    final stopping = engine.stop();
    release.complete();
    await scan;
    await stopping;

    final local = logs.where(
      (line) =>
          line.contains('phase=schedule_script') ||
          line.contains('phase=schedule_claim') ||
          line.contains('phase=fire'),
    );
    expect(local.length, greaterThanOrEqualTo(4));
    expect(
      local.any((line) => line.contains('operationId=')),
      isFalse,
      reason: 'schedule producers must omit the local occurrence reference',
    );

    final wire = await boundary.captureEmbeddedBreadcrumbs();
    final messages = [
      'agent.runtime_cron_fire.cancelled',
      'agent.capability_execution.started',
      'agent.runtime_observation.degraded',
      'agent.runtime_cron_fire.cancelled',
    ];
    void check(List<(Object?, Map)> all) {
      final relevant = all
          .where(
            (entry) =>
                messages.contains(entry.$1) &&
                (entry.$2['phase'] == 'fire' ||
                    entry.$2['phase'] == 'schedule_script' ||
                    entry.$2['phase'] == 'schedule_claim'),
          )
          .toList();
      expect(relevant.map((entry) => entry.$1), messages);
      expect(relevant.map((entry) => entry.$2), [
        {
          'phase': 'schedule_claim',
          'reason': 'overlap',
          'errorCode': AppErrorCode.agentRunCancelled,
        },
        {'phase': 'schedule_script'},
        {
          'phase': 'schedule_script',
          'status': 'unknown',
          'reason': 'malformed',
          'stdoutChars': 0,
          'durationMs': isA<int>(),
          'errorCode': AppErrorCode.agentCronFailureUnclassified,
        },
        {'phase': 'fire', 'errorCode': AppErrorCode.agentRunCancelled},
      ]);
    }

    check(boundary.sink.map((b) => (b.message, b.data ?? {})).toList());
    check(boundary.ingress.map((b) => (b.message, b.data ?? {})).toList());
    check(
      (wire['breadcrumbs'] as List)
          .cast<Map>()
          .map((b) => (b['message'], (b['data'] as Map?) ?? {}))
          .toList(),
    );
  });

  for (final runtimePass in [true, false]) {
    test(
      'live headless run survives foreground ${runtimePass ? "runtime" : "repository"} reconciliation',
      () async {
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        await makeJob();
        AgentRunStatus? observedStatus;
        int? observedActiveRunId;
        int? expectedRunId;
        fire.beforeResult = () async {
          // Separate foreground graph: it has no local active-run registration.
          final foregroundRuns = AgentRunRepository(db);
          final live = (await foregroundRuns.getActiveRuns()).single;
          final sessions = DriftSessionStore(db);
          final uuid =
              foregroundRuns.decodeMetadata(live.metadata)['sessionUuid']
                  as String;
          final session = (await sessions.getSessionByUuid(uuid))!;
          await sessions.patchSession(
            session.id,
            AgentSessionStatePatch(activeTurnRunId: live.id),
          );
          if (runtimePass) {
            await RuntimeStartupReconciler(
              runs: foregroundRuns,
              sessions: sessions,
              gateway: _StartupGateway(),
            ).reconcile();
          } else {
            await foregroundRuns.reconcileInterruptedActiveRuns(
              safeMessage: AgentRunLifecycle.interruptedSafeMessage,
            );
          }
          observedStatus = (await foregroundRuns.getRun(live.id)).status;
          observedActiveRunId = (await sessions.getSession(
            session.id,
          ))!.activeTurnRunId;
          expectedRunId = live.id;
        };
        await engine.runDue(trigger: ScheduleRunTrigger.androidWorker);
        expect(fire.agentCalls, 1);
        expect(observedStatus, AgentRunStatus.running);
        expect(observedActiveRunId, expectedRunId);
        expect(
          logs,
          contains(contains('event=agent.runtime_execution_owner.observed')),
        );
        expect(
          (await jobs.occurrences((await jobs.list()).single.id)).single.status,
          'completed',
        );
      },
    );
  }

  for (final runtimePass in [true, false]) {
    test(
      'foreground startup recovers an abandoned scheduled run (runtime=$runtimePass)',
      () async {
        final runs = AgentRunRepository(db);
        final session = await DriftSessionStore(db).createSession(
          kind: AgentSessionKind.scheduled,
          conversationId: conversationId,
        );
        final abandoned = await runs.createRun(
          query: 'request',
          title: 'abandoned',
          runType: 'agent_v2_scheduled',
          metadata: {
            'agentRuntimeVersion': 2,
            'sessionUuid': session.sessionUuid,
          },
        );
        // A released owner leaves a permanent inode, as process death does.
        final lease = (await runs.tryAcquireExecutionLease(abandoned.syncId!))!;
        await lease.close();
        final result = await reconcileHomeShellAgentRuns(
          repository: runs,
          reconcileCosts: () async => 0,
          isCurrent: () => true,
          reconcileRuntimeV2: !runtimePass
              ? null
              : () => RuntimeStartupReconciler(
                  runs: runs,
                  sessions: DriftSessionStore(db),
                  gateway: _StartupGateway(),
                ).reconcile(),
        );
        expect(result.interrupted, runtimePass ? 0 : 1);
        final recovered = await runs.getRun(abandoned.id);
        expect(recovered.status, AgentRunStatus.failed);
        expect(
          runs.decodeMetadata(recovered.metadata)['statusReason'],
          'interrupted',
        );
      },
    );
  }

  test('execution lease admission failure is terminal and diagnosed', () async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final originalRoot = AgentRunRepository.executionLeaseDirectoryForTesting!;
    addTearDown(
      () => AgentRunRepository.executionLeaseDirectoryForTesting = originalRoot,
    );
    AgentRunRepository.executionLeaseDirectoryForTesting = Directory(
      '${originalRoot.path}/missing',
    );
    final job = await makeJob();
    await engine.runDue(trigger: ScheduleRunTrigger.androidWorker);
    expect(fire.agentCalls, 0);
    expect((await jobs.occurrences(job.id)).single.status, 'failed');
    expect(
      logs,
      contains(
        allOf(
          contains('event=agent.runtime_cron_fire.failed'),
          contains('errorCode=agent_cron_file_not_found'),
        ),
      ),
    );
  });

  _registerBoundedScheduledTextTests(
    () => (
      db: db,
      jobs: jobs,
      files: files,
      fire: fire,
      engine: engine,
      makeJob: (bool noAgent) => makeJob(noAgent: noAgent),
    ),
  );

  registerScheduleFailureTests(
    () => (db: db, jobs: jobs, fire: fire, engine: engine, makeJob: makeJob),
  );

  _registerPreprocessingTests(
    () => (db: db, jobs: jobs, files: files, fire: fire, engine: engine),
    () => makeJob(),
  );

  _registerExclusiveClaimTests(
    () => (db: db, jobs: jobs, files: files, fire: fire, notifier: notifier),
    () => makeJob(),
    now,
  );

  _registerScheduleDeletionTests(
    () => (db: db, jobs: jobs, files: files, fire: fire, notifier: notifier),
    () => makeJob(),
    now,
  );

  _registerUpdateRegressions(
    () => (
      db: db,
      jobs: jobs,
      files: files,
      engine: engine,
      fire: fire,
      makeJob: makeJob,
    ),
  );

  test('exactly one repository claim under two concurrent calls', () async {
    final job = await makeJob();
    final claims = await Future.wait([
      jobs.claim(
        job: job,
        dueAt: now,
        nextDueAt: now.add(const Duration(hours: 1)),
        trigger: 'foregroundTick',
        now: now,
      ),
      jobs.claim(
        job: job,
        dueAt: now,
        nextDueAt: now.add(const Duration(hours: 1)),
        trigger: 'foregroundTick',
        now: now,
      ),
    ]);
    expect(claims.where((claim) => claim?.shouldRun == true).length, 1);
    expect((await jobs.occurrences(job.id)).length, 1);
  });

  test(
    'exactly one claim per occurrence under two concurrent runDue calls',
    () async {
      final job = await makeJob();
      await Future.wait([
        engine.runDue(trigger: ScheduleRunTrigger.appResume),
        engine.runDue(trigger: ScheduleRunTrigger.androidWorker),
      ]);
      expect(fire.agentCalls, 1);
      expect((await jobs.occurrences(job.id)).length, 1);
    },
  );

  test('stopped fire is cancelled rather than timed out', () async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    await makeJob();
    final release = Completer<void>();
    fire.gate = release;
    final scan = expectLater(
      engine.runDue(trigger: ScheduleRunTrigger.appResume),
      throwsA(isA<AgentRunCancelledException>()),
    );
    final waiting = Stopwatch()..start();
    while (fire.agentCalls == 0 &&
        waiting.elapsed < const Duration(seconds: 3)) {
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
    expect(fire.agentCalls, 1);
    final stopping = engine.stop();
    release.complete();
    await scan;
    await stopping;
    expect(
      logs.where((line) => line.contains('agent.runtime_cron_fire.timed_out')),
      isEmpty,
    );
    expect(
      logs.where((line) => line.contains('agent.runtime_cron_fire.cancelled')),
      hasLength(1),
    );
  });

  test('stopping foreground ticks keeps OS wake registration', () async {
    var removed = 0;
    engine = DriftScheduleEngine(
      authority: ScheduleRunAuthority(
        privacyPolicy: runtimePrivacyPolicyFixture,
        identity: db.localDataIdentity,
        barrier: LocalDataWorkAdmissionBarrier(db.localDataIdentity),
        generation: 0,
        beginTransfer: () => null,
      ),
      registerOwner: (_, _, _) {},
      database: db,
      jobs: jobs,
      sessions: DriftSessionStore(db),
      runs: AgentRunRepository(db),
      messages: MessageRepositoryImpl(db),
      files: files,
      fire: fire,
      notifier: notifier,
      timeZone: () => 'Europe/Zagreb',
      clock: () => now,
      unregisterPlatform: () async => removed++,
    );
    await engine.start();
    await engine.stop();
    expect(removed, 0);
  });

  test('arms the next OS wake before a fire can block', () async {
    await makeJob();
    final gate = Completer<void>();
    fire.gate = gate;
    var registrations = 0;
    engine = DriftScheduleEngine(
      authority: ScheduleRunAuthority(
        privacyPolicy: runtimePrivacyPolicyFixture,
        identity: db.localDataIdentity,
        barrier: LocalDataWorkAdmissionBarrier(db.localDataIdentity),
        generation: 0,
        beginTransfer: () => null,
      ),
      registerOwner: (_, _, _) {},
      database: db,
      jobs: jobs,
      sessions: DriftSessionStore(db),
      runs: AgentRunRepository(db),
      messages: MessageRepositoryImpl(db),
      files: files,
      fire: fire,
      notifier: notifier,
      timeZone: () => 'Europe/Zagreb',
      clock: () => now,
      registerPlatform: () async => registrations++,
    );
    final running = engine.runDue(trigger: ScheduleRunTrigger.appResume);
    final wait = Stopwatch()..start();
    while (fire.agentCalls == 0 && wait.elapsed < const Duration(seconds: 3)) {
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
    expect(fire.agentCalls, 1);
    expect(registrations, 1);
    gate.complete();
    await running;
  });

  test('catch-up collapses and overlap skips a new fire', () async {
    final job = await makeJob(due: now.subtract(const Duration(hours: 3)));
    final claim = await jobs.claim(
      job: job,
      dueAt: now.subtract(const Duration(hours: 1)),
      nextDueAt: now.add(const Duration(hours: 1)),
      trigger: 'foregroundTick',
      now: now,
      missedFromAt: now.subtract(const Duration(hours: 3)),
      missedThroughAt: now.subtract(const Duration(hours: 2)),
      missedCount: 2,
    );
    expect(claim!.shouldRun, true);
    expect((await jobs.occurrences(job.id)).map((row) => row.status), [
      'claimed',
    ]);
    await jobs.markStarted(
      claim.occurrence.id,
      claimToken: claim.occurrence.claimToken!,
    );
    final overlap = await jobs.claim(
      job: (await jobs.find(job.jobUuid))!,
      dueAt: now.add(const Duration(hours: 1)),
      nextDueAt: now.add(const Duration(hours: 2)),
      trigger: 'foregroundTick',
      now: now.add(const Duration(hours: 1)),
    );
    expect(overlap!.shouldRun, false);
    expect(overlap.occurrence.status, 'skipped');
    final token = AgentRunCancellationToken(
      runId: 1,
      syncId: 'overlap',
      localDataIdentity: db.localDataIdentity,
    );
    addTearDown(token.dispose);
    final response = await engine.manage(
      CronJobCommand('run', {'job_id': job.jobUuid}),
      origin: _ManageOrigin(
        token,
        await DriftSessionStore(
          db,
        ).createSession(kind: AgentSessionKind.scheduled),
      ),
    );
    expect(response['success'], false);
    expect(response['status'], 'skipped');
    final result = AgentCapabilityResult.ok(response);
    expect(result.hasError, false);
    expect(AgentFaultClassifier.capability(result, 'cronjob_manage'), isNull);
  });

  test('late Android wake records its due time and unknown OS delay', () async {
    final logs = <String>[];
    final previousPrint = debugPrint;
    debugPrint = (String? message, {int? wrapWidth}) {
      if (message != null) logs.add(message);
    };
    addTearDown(() => debugPrint = previousPrint);
    final due = now.subtract(const Duration(minutes: 2));
    await makeJob(due: due);
    await engine.runDue(trigger: ScheduleRunTrigger.androidWorker);
    final late = logs.where(
      (line) => line.contains('event=agent.schedule_deadline.degraded'),
    );
    expect(late, hasLength(1));
    expect(late.single, contains('trigger=android_worker'));
    expect(late.single, contains('dueAtMs=${due.millisecondsSinceEpoch}'));
    expect(late.single, contains('lateByMs=120000'));
    expect(late.single, contains('errorCode=agent_cron_failure_unclassified'));
    expect(late.single, contains('errorRuntimeType=none'));
    expect(late.single, contains('reason=os_dispatch_time_not_guaranteed'));
    expect(logs.join(), isNot(contains('Check the site')));
    expect(fire.agentCalls, 1);
  });

  test('coalesced wake still explains earlier missed deadlines', () async {
    final logs = <String>[];
    final previousPrint = debugPrint;
    debugPrint = (String? message, {int? wrapWidth}) {
      if (message != null) logs.add(message);
    };
    addTearDown(() => debugPrint = previousPrint);
    final firstDue = now.subtract(const Duration(hours: 3));
    await makeJob(due: firstDue);
    await engine.runDue(trigger: ScheduleRunTrigger.androidWorker);
    final late = logs.where(
      (line) => line.contains('event=agent.schedule_deadline.degraded'),
    );
    expect(late, hasLength(1));
    expect(
      late.single,
      contains('firstDueAtMs=${firstDue.millisecondsSinceEpoch}'),
    );
    expect(late.single, contains('lateByMs=10800000'));
    expect(late.single, contains('latestDueLateByMs=0'));
    expect(fire.agentCalls, 1);
  });

  test('long sleep keeps catch-up work and ledger bounded', () async {
    final job = await makeJob(due: now.subtract(const Duration(days: 366)));
    await engine.runDue(trigger: ScheduleRunTrigger.appResume);
    final rows = await jobs.occurrences(job.id);
    expect(rows, hasLength(1));
    expect(rows.single.dueAt.toUtc(), now.toUtc());
    expect(rows.single.missedCount, 366 * 24);
    expect(rows.single.missedFromAt?.toUtc(), job.nextDueAt?.toUtc());
    expect(
      rows.single.missedThroughAt?.toUtc(),
      now.toUtc().subtract(const Duration(hours: 1)),
    );
    final covered = await jobs.claim(
      job: job,
      dueAt: now.subtract(const Duration(days: 100)),
      nextDueAt: now,
      trigger: 'manualRun',
      now: now,
      force: true,
    );
    expect(covered, isNull);
    expect((await jobs.occurrences(job.id)).length, 1);
    expect(fire.agentCalls, 1);
  });

  test('engine catches up at the latest due instant', () async {
    final job = await makeJob(due: now.subtract(const Duration(hours: 3)));
    await engine.runDue(trigger: ScheduleRunTrigger.appResume);
    final rows = await jobs.occurrences(job.id);
    expect(rows.length, 1);
    expect(rows.single.missedCount, 3);
    expect(rows.last.dueAt.isAtSameMomentAs(now), true);
    expect(rows.last.status, 'completed');
  });

  test(
    'interrupted started occurrence becomes unknown and never re-runs',
    () async {
      final job = await makeJob();
      final claim = await jobs.claim(
        job: job,
        dueAt: now,
        nextDueAt: now.add(const Duration(hours: 1)),
        trigger: 'androidWorker',
        now: now,
      );
      await jobs.markStarted(
        claim!.occurrence.id,
        claimToken: claim.occurrence.claimToken!,
      );
      await (db.update(
        db.agentScheduleOccurrences,
      )..where((row) => row.id.equals(claim.occurrence.id))).write(
        AgentScheduleOccurrencesCompanion(
          claimedAt: Value(now.subtract(const Duration(minutes: 20))),
          startedAt: Value(now.subtract(const Duration(minutes: 20))),
        ),
      );
      expect(await jobs.markInterruptedUnknown(), 1);
      expect((await jobs.occurrences(job.id)).single.status, 'unknown');
      final retry = await jobs.claim(
        job: job,
        dueAt: now,
        nextDueAt: now.add(const Duration(hours: 1)),
        trigger: 'androidWorker',
        now: now,
      );
      expect(retry, isNull);
      await engine.runDue(trigger: ScheduleRunTrigger.androidWorker);
      expect(fire.agentCalls, 0);
      expect((await jobs.occurrences(job.id)).single.status, 'unknown');
    },
  );

  test('a live fire is not marked unknown by a second scheduler', () async {
    // Every timestamp comes from the repository's injected clock, so the
    // occurrence stays live however much real time has passed.
    final job = await makeJob();
    final claim = await jobs.claim(
      job: job,
      dueAt: now,
      nextDueAt: now.add(const Duration(hours: 1)),
      trigger: 'foregroundTick',
      now: now,
    );
    await jobs.markStarted(
      claim!.occurrence.id,
      claimToken: claim.occurrence.claimToken!,
    );
    expect(await jobs.markInterruptedUnknown(), 0);
    expect((await jobs.occurrences(job.id)).single.status, 'started');
  });

  test('blocked approval stays blocked with no delivered message', () async {
    final job = await makeJob();
    fire.resultOverride = const ScheduledFireResult.blocked('needs_approval');
    await engine.runDue(trigger: ScheduleRunTrigger.foregroundTick);
    expect((await jobs.occurrences(job.id)).single.status, 'blocked');
    expect(await db.select(db.messages).get(), isEmpty);
  });

  test(
    'queue failure rolls back the visible scheduled message and run link',
    () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final job = await makeJob(attach: true);
      await db.customStatement(
        "CREATE TEMP TRIGGER fail_delivery BEFORE INSERT ON agent_scheduled_deliveries BEGIN SELECT RAISE(ABORT, 'synthetic_queue_failure'); END",
      );
      await engine.runDue(trigger: ScheduleRunTrigger.foregroundTick);
      expect(await db.select(db.messages).get(), isEmpty);
      expect(await db.select(db.agentScheduledDeliveries).get(), isEmpty);
      expect((await jobs.occurrences(job.id)).single.status, 'failed');
      expect(
        (await db.select(db.agentRuns).get()).every(
          (r) => r.assistantMessageId == null,
        ),
        true,
      );
      expect(logs.join(), contains('event=agent.runtime_session_write.failed'));
      expect(logs.join(), contains('phase=scheduled_delivery'));
      expect(logs.join(), contains('errorCode=agent_session_sql_failed'));
      expect(logs.join(), contains('event=agent.runtime_cron_fire.failed'));
      expect(logs.join(), isNot(contains('synthetic_queue_failure')));
    },
  );

  test(
    'scheduled delivery waits for tool results and survives session store restart',
    () async {
      final store = DriftSessionStore(db);
      final chat = await store.openChatSession(conversationId);
      await store.append(chat.id, [
        const SessionMessageDraft(
          role: SessionRole.assistant,
          kind: SessionMessageKind.normal,
          content: [],
          toolCalls: [
            SessionToolCall(
              id: 'pending',
              name: 'read_file',
              argumentsJson: '{}',
            ),
          ],
        ),
      ]);
      await makeJob(attach: true);
      await engine.runDue(trigger: ScheduleRunTrigger.foregroundTick);
      expect(
        await store.activeMessages(chat.id),
        hasLength(1),
        reason: 'delivery must not hide the open tool call from tail repair',
      );
      final reopened = DriftSessionStore(db);
      await reopened.importChatHistory(chat.id, conversationId);
      expect(await reopened.activeMessages(chat.id), hasLength(1));
      await reopened.append(chat.id, [
        const SessionMessageDraft(
          role: SessionRole.tool,
          kind: SessionMessageKind.normal,
          content: [SessionTextPart('result')],
          toolCallId: 'pending',
          toolName: 'read_file',
        ),
      ]);
      final rows = await reopened.activeMessages(chat.id);
      expect(rows.map((r) => r.role), [
        SessionRole.assistant,
        SessionRole.tool,
        SessionRole.user,
        SessionRole.assistant,
      ]);
      expect(rows[1].text, 'result');
      expect(
        rows
            .skip(2)
            .every((r) => r.kind == SessionMessageKind.scheduledDelivery),
        true,
      );
      await reopened.importChatHistory(chat.id, conversationId);
      expect(await reopened.activeMessages(chat.id), hasLength(4));
    },
  );

  test(
    'delivery stores metadata, notifies, and attaches session rows',
    () async {
      final job = await makeJob(attach: true);
      await engine.runDue(trigger: ScheduleRunTrigger.foregroundTick);
      final occurrence = (await jobs.occurrences(job.id)).single;
      expect(occurrence.status, 'completed');
      expect(notifier.count, 1);
      final message = (await db.select(db.messages).get()).single;
      final metadata = jsonDecode(message.requestMetadata!) as Map;
      expect(metadata['agentCronJobUuid'], job.jobUuid);
      expect(metadata['occurrenceId'], occurrence.id);
      final session = await DriftSessionStore(
        db,
      ).getChatSession(conversationId);
      final rows = await DriftSessionStore(db).activeMessages(session!.id);
      expect(rows.map((row) => row.kind), [
        SessionMessageKind.scheduledDelivery,
        SessionMessageKind.scheduledDelivery,
      ]);
    },
  );

  test(
    'no_agent executes only JavaScript and silent output is not delivered',
    () async {
      final job = await makeJob(noAgent: true);
      files.values['/home/cron/script.js'] = 'console.log("ok")';
      fire.output = '[SILENT]';
      await engine.runDue(trigger: ScheduleRunTrigger.foregroundTick);
      expect(fire.agentCalls, 0);
      expect(fire.scriptCalls, 1);
      expect(notifier.count, 0);
      expect(await db.select(db.messages).get(), isEmpty);
      expect((await jobs.occurrences(job.id)).single.status, 'completed');
    },
  );

  test('legacy schedules migrate once and keep their due time', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final legacy = AgentScheduleRepository(
      preferences: prefs,
      identity: db.localDataIdentity,
    );
    final old = await legacy.create(
      conversationId: conversationId,
      conversationSyncId: null,
      title: 'Morning',
      prompt: 'Say hello',
      rule: const AgentScheduleRule.daily(time: '09:00'),
      timezone: 'Europe/Zagreb',
      now: now,
    );
    final migration = SchedulesToCronMigration(db, legacy, jobs);
    expect(await migration.run(), 1);
    expect(await migration.run(), 0);
    final job = (await jobs.list()).single;
    expect(job.legacyScheduleId, old.id);
    expect(job.nextDueAt!.isAtSameMomentAs(old.nextDueAt!), true);
  });
  Future<
    ({
      DocumentSnapshotFixture fixture,
      CountingWorkspaceReader reader,
      DriftWorkspaceFileStore files,
      AgentScheduleJobRepository jobs,
      DriftScheduleEngine engine,
    })
  >
  actualWorkspaceEngine() async {
    final fixture = DocumentSnapshotFixture();
    await fixture.open();
    final reader = CountingWorkspaceReader();
    final actualFiles = DriftWorkspaceFileStore(
      fixture.db,
      fixture.storage,
      reader: reader,
      legacyProjects: fixture.files.legacyProjects,
    );
    final actualJobs = AgentScheduleJobRepository(fixture.db, clock: () => now);
    final actualEngine = DriftScheduleEngine(
      authority: ScheduleRunAuthority(
        identity: fixture.db.localDataIdentity,
        barrier: fixture.admission,
        generation: fixture.admission.graphGeneration,
        privacyPolicy: runtimePrivacyPolicyFixture,
        beginTransfer: () => null,
      ),
      registerOwner: (_, _, _) {},
      database: fixture.db,
      jobs: actualJobs,
      sessions: DriftSessionStore(fixture.db),
      runs: AgentRunRepository(fixture.db),
      messages: MessageRepositoryImpl(fixture.db),
      files: actualFiles,
      fire: fire,
      notifier: notifier,
      timeZone: () => 'Europe/Zagreb',
      clock: () => now,
    );
    addTearDown(() async {
      await actualEngine.stop();
      await fixture.close();
    });
    return (
      fixture: fixture,
      reader: reader,
      files: actualFiles,
      jobs: actualJobs,
      engine: actualEngine,
    );
  }

  for (final kind in ['script', 'continuity']) {
    for (final count in [2105, 10000, 10001]) {
      test(
        'actual Drift schedule $kind count=$count preserves original10000 boundary',
        () async {
          final source = await actualWorkspaceEngine();
          final job = await source.jobs.create(
            prompt: 'ordinary prompt',
            scheduleExpr: 'every 1h',
            scheduleKind: 'interval',
            timeZone: 'Europe/Zagreb',
            nextDueAt: now,
            conversationId: 1,
            noAgent: kind == 'script',
            continuity: kind == 'continuity',
            scriptPath: kind == 'script' ? '/home/script.js' : null,
          );
          final path = kind == 'script'
              ? '/home/script.js'
              : '/home/cron/${job.jobUuid}/last-output.txt';
          final body = List.generate(count, (i) => 'line$i').join('\n');
          await source.fixture.write(path, utf8.encode(body));
          await source.engine.runDue(trigger: ScheduleRunTrigger.manualRun);
          final occurrence = (await source.jobs.occurrences(job.id)).single;
          if (count > 10000) {
            expect(fire.agentCalls, 0);
            expect(fire.scriptCalls, 0);
            expect(occurrence.status, 'failed');
          } else {
            expect(occurrence.status, 'completed');
            expect(
              kind == 'script' ? fire.observedScript : fire.observedPrompt,
              kind == 'script'
                  ? body
                  : 'Previous output:\n$body\n\nordinary prompt',
            );
            expect(kind == 'script' ? fire.scriptCalls : fire.agentCalls, 1);
          }
          expect(source.reader.calls, 1);
        },
      );
    }
  }

  test(
    'actual Drift missing continuity retains ordinary prompt without fabricating content',
    () async {
      final source = await actualWorkspaceEngine();
      final job = await source.jobs.create(
        prompt: 'ordinary prompt',
        continuity: true,
        scheduleExpr: 'every 1h',
        scheduleKind: 'interval',
        timeZone: 'Europe/Zagreb',
        nextDueAt: now,
        conversationId: 1,
      );
      await source.engine.runDue(trigger: ScheduleRunTrigger.manualRun);
      expect(fire.observedPrompt, 'ordinary prompt');
      expect(
        (await source.jobs.occurrences(job.id)).single.status,
        'completed',
      );
      expect(source.reader.calls, 0);
    },
  );

  test(
    'actual held scheduled extraction joins Stop and publishes no late script effect',
    () async {
      final source = await actualWorkspaceEngine();
      final job = await source.jobs.create(
        prompt: '',
        noAgent: true,
        scriptPath: '/home/script.js',
        scheduleExpr: 'every 1h',
        scheduleKind: 'interval',
        timeZone: 'Europe/Zagreb',
        nextDueAt: now,
        conversationId: 1,
      );
      await source.fixture.write('/home/script.js', utf8.encode('held script'));
      final entered = Completer<void>();
      final release = Completer<void>();
      source.reader.afterParse = () async {
        entered.complete();
        await release.future;
      };
      final running = expectLater(
        source.engine.runDue(trigger: ScheduleRunTrigger.manualRun),
        throwsA(isA<AgentRunCancelledException>()),
      );
      await entered.future;
      var stopped = false;
      final stopping = source.engine.stop().then<void>((_) => stopped = true);
      await Future<void>.value();
      expect(stopped, false);
      expect(fire.scriptCalls, 0);
      release.complete();
      await running;
      await stopping;
      expect(stopped, true);
      expect(fire.scriptCalls, 0);
      expect(notifier.count, 0);
      expect((await source.jobs.occurrences(job.id)).single.status, 'unknown');
    },
  );
}
