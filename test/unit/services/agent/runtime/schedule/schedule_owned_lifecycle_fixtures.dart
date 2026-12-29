// SPDX-License-Identifier: MIT
part of 'schedule_paid_composition_regression_test.dart';

class _NoScheduleNotification extends Fake
    implements ScheduleDeliveryNotifier {}

class _RefuseTerminalRuns extends AgentRunRepository {
  _RefuseTerminalRuns(super.db);
  bool refuse = false;

  @override
  Future<bool> markRunTerminalIfActive({
    required int id,
    required AgentRunStatus status,
    String? progressLabel,
    String? resultMarkdown,
    String? errorMessage,
    Map<String, dynamic>? metadataPatch,
    bool clearProgressLabel = true,
  }) {
    if (refuse) throw StateError('Synthetic terminal storage refusal');
    return super.markRunTerminalIfActive(
      id: id,
      status: status,
      progressLabel: progressLabel,
      resultMarkdown: resultMarkdown,
      errorMessage: errorMessage,
      metadataPatch: metadataPatch,
      clearProgressLabel: clearProgressLabel,
    );
  }
}

class _HeldScheduleFixture {
  _HeldScheduleFixture(
    this.db, {
    bool holdModelLookup = true,
    bool toolsEnabled = false,
    bool allowPaid = false,
    bool privacyEnabled = false,
    ScriptedModel? scriptedProvider,
    Object? cleanupError,
    TurnLoop? turnLoop,
    CodeRpcBridge? scriptBridge,
  }) : provider =
           scriptedProvider ?? ScriptedModel([textReply('must not dispatch')]) {
    browser.error = cleanupError;
    barrier = LocalDataWorkAdmissionBarrier(db.localDataIdentity);
    privacy = RuntimePrivacyFixture(
      db.localDataIdentity,
      barrier: barrier,
      enabled: privacyEnabled,
    );
    runs = _RefuseTerminalRuns(db);
    jobs = AgentScheduleJobRepository(db);
    orchestrator = AgentOrchestratorService(
      runRepository: runs,
      lifecycleRegistry: registry,
      budgetAdmissionReader: ({required model, required identity}) async {
        admissions++;
        if (!allowPaid) {
          throw StateError('Cancelled schedule must not reach admission');
        }
        final value = GenerationAdmissionReservation(
          identity: identity,
          reservationId: 'synthetic-held-provider',
          release: () => releasedAdmissions++,
          dispatch: () async => dispatchedAdmissions++,
        );
        paidAdmission = value;
        return value;
      },
    );
    final models = _Models(provider, toolsEnabled: toolsEnabled);
    final gateway = ScheduledCapabilityGateway(
      OrchestratorRuntimeGateway(
        orchestrator: orchestrator,
        models: models,
        kernel: AgentCapabilityKernel(
          [],
          runRepository: runs,
          permissionService: AgentPermissionService(runs),
        ),
      ),
    );
    final sessions = DriftSessionStore(db);
    final files = _Files();
    final tools = RuntimeToolRegistry(
      schemas: const HermesToolSchemaCatalog(),
      families: [],
    );
    const texts = HermesPromptTextsAdapter();
    final scheduled = createScheduledTurnLoop(
      sessions: sessions,
      registry: tools,
      files: files,
      models: models,
      gateway: gateway,
      texts: texts,
    );
    fire = RuntimeScheduleFireDelegate(
      browserCleanup: browser,
      models: models,
      modelForJob: (_) {
        entered.complete();
        return holdModelLookup ? release.future : Future.value(harnessModel);
      },
      sessions: sessions,
      registry: tools,
      promptInputs: _Inputs(),
      assembler: const PromptAssembler(texts),
      contexts: contexts,
      gateway: gateway,
      loop: turnLoop ?? scheduled.loop,
      code: scriptBridge ?? _Code(),
      skills: DriftSkillRepository(db, admission: barrier),
      settings: () => const AgentRuntimeSettings(),
    );
    engine = DriftScheduleEngine(
      authority: ScheduleRunAuthority(
        privacyPolicy: privacy.read,
        identity: db.localDataIdentity,
        barrier: barrier,
        generation: barrier.graphGeneration,
        beginTransfer: () => null,
      ),
      registerOwner: (run, token, completion) {
        orchestrator.runtimeV2Register(
          runId: run.id,
          syncId: run.syncId!,
          token: token,
          completion: completion,
        );
        browser.openRuns.add(run.id);
        registered.complete(run);
      },
      database: db,
      jobs: jobs,
      sessions: sessions,
      runs: runs,
      messages: MessageRepositoryImpl(db),
      files: files,
      fire: fire,
      notifier: _NoScheduleNotification(),
      timeZone: () => 'UTC',
      clock: () => now,
    );
    barrier.addCloseHook(engine.stop);
  }

  final browser = _BrowserCleanup();
  final AppDatabase db;
  final now = DateTime.utc(2026, 10);
  final registry = AgentRunLifecycleRegistry();
  final ScriptedModel provider;
  final contexts = InMemoryRuntimeRunContextRegistry();
  final registered = Completer<AgentRun>();
  final entered = Completer<void>();
  final release = Completer<UnifiedModel?>();
  late final LocalDataWorkAdmissionBarrier barrier;
  late final RuntimePrivacyFixture privacy;
  late final _RefuseTerminalRuns runs;
  late final AgentScheduleJobRepository jobs;
  late final AgentOrchestratorService orchestrator;
  late final DriftScheduleEngine engine;
  late final RuntimeScheduleFireDelegate fire;
  int admissions = 0;
  int dispatchedAdmissions = 0;
  int releasedAdmissions = 0;
  GenerationAdmissionReservation? paidAdmission;

  Future<AgentScheduleJob> createJob() => jobs.create(
    prompt: 'Synthetic scheduled request',
    scheduleExpr: 'every 1h',
    scheduleKind: 'interval',
    timeZone: 'UTC',
    nextDueAt: now,
    conversationId: null,
  );
}

void _registerScheduleOwnedLifecycleTests() {
  _registerBrowserCleanupTests();
  _registerDispatchedScheduleProviderTests();
  test(
    'saved scheduled ZDR refuses an unqualified recipient and persists the exact reason',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final fixture = _HeldScheduleFixture(
        db,
        holdModelLookup: false,
        allowPaid: true,
        privacyEnabled: true,
      );
      final job = await fixture.createJob();
      await fixture.engine.runDue(trigger: ScheduleRunTrigger.appResume);
      final run = await fixture.registered.future;
      final stored = await fixture.runs.getRun(run.id);
      expect(stored.status, AgentRunStatus.failed);
      expect(
        fixture.runs.decodeMetadata(stored.metadata)['privacyAdmissionFailure'],
        'retentionUnavailable',
      );
      final occurrence = (await fixture.jobs.occurrences(job.id)).single;
      expect(occurrence.status, 'blocked');
      expect(occurrence.outcomeCode, 'privacy_retentionUnavailable');
      expect(fixture.provider.seen, isEmpty);
      expect(fixture.admissions, 0);
      expect(fixture.registry.activeEntries, isEmpty);
      expect(fixture.contexts.lookup(run.id), isNull);
      await fixture.barrier.closeAndWait();
    },
  );
  for (final closePartition in [false, true]) {
    for (final lateError in [false, true]) {
      test(
        '${closePartition ? 'partition drain' : 'Stop'} joins scheduled startup before held model ${lateError ? 'failure' : 'success'}',
        () async {
          final db = createTestDatabase();
          addTearDown(db.close);
          final fixture = _HeldScheduleFixture(db);
          final job = await fixture.createJob();
          final running = fixture.engine.runDue(
            trigger: ScheduleRunTrigger.appResume,
          );
          final failedScan = expectLater(
            running,
            throwsA(
              anyOf(
                isA<AgentRunCancelledException>(),
                isA<LocalDataWorkAdmissionException>(),
              ),
            ),
          );
          await fixture.entered.future.timeout(const Duration(seconds: 2));
          final run = await fixture.registered.future;
          final entry = fixture.registry.bySyncId(run.syncId!)!;
          await (closePartition
                  ? fixture.barrier.closeAndWait()
                  : fixture.engine.stop())
              .timeout(const Duration(seconds: 2));
          await failedScan;
          await entry.completion.timeout(const Duration(seconds: 2));
          expect(
            (await fixture.runs.getRun(run.id)).status,
            AgentRunStatus.cancelled,
          );
          expect(
            (await fixture.jobs.occurrences(job.id)).single.status,
            'unknown',
          );
          expect(fixture.contexts.lookup(run.id), isNull);
          expect(fixture.provider.seen, isEmpty);
          expect(fixture.admissions, 0);
          if (lateError) {
            fixture.release.completeError(
              StateError('Synthetic late model failure'),
            );
          } else {
            fixture.release.complete(harnessModel);
          }
          await Future<void>.delayed(Duration.zero);
          expect(fixture.registry.activeEntries, isEmpty);
          expect(fixture.provider.seen, isEmpty);
          expect(fixture.admissions, 0);
          if (!closePartition) await fixture.barrier.closeAndWait();
        },
      );
    }
  }

  test(
    'terminal cleanup refusal retains lifecycle debt and blocks partition drain',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final fixture = _HeldScheduleFixture(db);
      await fixture.createJob();
      final running = fixture.engine.runDue(
        trigger: ScheduleRunTrigger.appResume,
      );
      final failedRun = expectLater(running, throwsStateError);
      await fixture.entered.future.timeout(const Duration(seconds: 2));
      final run = await fixture.registered.future;
      final entry = fixture.registry.bySyncId(run.syncId!)!;
      final failedCompletion = expectLater(entry.completion, throwsStateError);
      fixture.runs.refuse = true;
      await expectLater(
        fixture.barrier.closeAndWait().timeout(const Duration(seconds: 2)),
        throwsA(isA<LocalDataWorkAdmissionCloseException>()),
      );
      await failedRun;
      await failedCompletion;
      expect(fixture.registry.bySyncId(run.syncId!), same(entry));
      expect(fixture.registry.activeEntries, hasLength(1));
      expect(
        (await fixture.runs.getRun(run.id)).status,
        AgentRunStatus.running,
      );
      expect(fixture.provider.seen, isEmpty);
      await expectLater(fixture.engine.stop(), throwsStateError);
      fixture.release.completeError(StateError('Synthetic late model failure'));
      await Future<void>.delayed(Duration.zero);
      expect(fixture.registry.activeEntries, hasLength(1));
    },
  );
}
