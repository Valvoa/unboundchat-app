// SPDX-License-Identifier: MIT
import 'package:unboundchat/core/database/database.dart' show AgentScheduleJob;
// Genuine production document generators; callers must own the PathProvider root.
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/services/agent/agent_capability_kernel.dart';
import 'package:unboundchat/services/document/agent_document_service.dart';
import 'research_evaluation_harness.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_schedule_job_repository.dart';
import 'package:unboundchat/features/chat/data/repositories/message_repository_impl.dart';
import 'package:unboundchat/features/agent/domain/runtime/runtime_settings.dart';
import 'package:unboundchat/services/agent/agent_orchestrator_service.dart';
import 'package:unboundchat/services/agent/runtime/code/code_rpc_bridge.dart';
import 'package:unboundchat/services/agent/runtime/contracts/turn_types.dart';
import 'package:unboundchat/services/agent/runtime/prompt/hermes_prompt_texts_adapter.dart';
import 'package:unboundchat/services/agent/runtime/prompt/prompt_assembler.dart';
import 'package:unboundchat/services/agent/runtime/schedule/cron_tool_family.dart';
import 'package:unboundchat/services/agent/runtime/schedule/schedule_engine.dart';
import 'package:unboundchat/services/agent/runtime/schedule/schedule_notifier.dart';
import 'package:unboundchat/services/agent/runtime/schedule/schedule_run_ownership.dart';
import 'package:unboundchat/services/agent/runtime/schedule/schedule_runtime_fire.dart';
import 'package:unboundchat/services/agent/runtime/schedule/scheduled_gateway.dart';
import '../runtime_privacy_fixture.dart';
import 'evaluation_tool_binding_turn.dart';

List<AgentCapabilityExecutor> evaluationLocalDocumentBindings(
  ResearchEvaluationDependencies dependencies,
) {
  const documents = AgentDocumentService();
  return [
    AgentWriteDocxArtifactCapability(dependencies.runFiles, documents),
    AgentWritePdfArtifactCapability(dependencies.runFiles, documents),
    AgentWriteXlsxArtifactCapability(dependencies.runFiles, documents),
    AgentWritePptxArtifactCapability(dependencies.runFiles, documents),
  ];
}

/// Existing service/executors; OS transport must be a declared controlled boundary.
List<AgentCapabilityExecutor> evaluationLocalReminderBindings(
  ResearchEvaluationDependencies dependencies,
) {
  final service = dependencies.reminders;
  if (service == null) {
    throw StateError('evaluation_reminder_service_required');
  }
  return [
    AgentCurrentTimeCapability(),
    AgentScheduleReminderCapability(service),
    AgentListRemindersCapability(service),
    AgentCancelReminderCapability(service),
    AgentNotifyCapability(service),
  ];
}

/// Controlled composition of the real persisted scheduler and scheduled runtime.
class EvaluationLocalCronBindings {
  EvaluationLocalCronBindings({
    required this.notifications,
    required this.clock,
    this.registerPlatform,
    this.runMetadata,
  });
  final FlutterLocalNotificationsPlugin notifications;
  final DateTime Function() clock;
  final Future<void> Function()? registerPlatform;
  final Future<Map<String, Object?>> Function(AgentScheduleJob)? runMetadata;
  final _forwarding = _DeferredNativeScheduleEngine();
  DriftScheduleEngine? _native;

  DriftScheduleEngine get nativeEngine =>
      _native ?? (throw StateError('evaluation_cron_not_composed'));

  List<AgentCapabilityExecutor> executors(
    ResearchEvaluationDependencies dependencies,
  ) => [CronJobCapability(_forwarding, dependencies.contexts)];

  Future<void> compose(
    EvaluationComposedGraph graph,
    void Function(Future<void> Function()) registerCleanup,
  ) async {
    if (_native != null) throw StateError('evaluation_cron_already_composed');
    final sandbox = graph.codeSandbox;
    if (sandbox == null) throw StateError('evaluation_cron_sandbox_required');
    final h = graph.harness;
    final scheduledGateway = ScheduledCapabilityGateway(graph.gateway);
    const texts = HermesPromptTextsAdapter();
    final scheduled = createScheduledTurnLoop(
      sessions: h.sessions,
      registry: h.registry,
      files: h.files,
      models: graph.models,
      gateway: scheduledGateway,
      texts: texts,
    );
    final engine = _native = DriftScheduleEngine(
      authority: ScheduleRunAuthority(
        identity: h.db.localDataIdentity,
        barrier: graph.barrier,
        generation: graph.generation,
        beginTransfer: () => null,
        privacyPolicy: runtimePrivacyPolicyFixture,
      ),
      registerOwner: (run, token, completion) {
        h.orchestrator.runtimeV2Register(
          runId: run.id,
          syncId: run.syncId ?? run.id.toString(),
          token: token,
          completion: completion,
        );
      },
      database: h.db,
      jobs: AgentScheduleJobRepository(h.db, clock: clock),
      sessions: h.sessions,
      runs: h.runs,
      messages: MessageRepositoryImpl(h.db),
      files: h.files,
      fire: RuntimeScheduleFireDelegate(
        models: graph.models,
        modelForJob: (job) async =>
            job.pinnedModelKey == null ||
                job.pinnedModelKey == evaluationModel.uniqueKey
            ? evaluationModel
            : null,
        sessions: h.sessions,
        registry: h.registry,
        promptInputs: graph.inputs,
        assembler: const PromptAssembler(texts),
        contexts: h.contexts,
        gateway: scheduledGateway,
        loop: EvaluationToolBindingTurnLoop(scheduled.loop),
        code: CodeRpcBridgeImpl(sandbox, scheduled.dispatcher),
        skills: graph.skills,
        settings: () =>
            const AgentRuntimeSettings(backgroundLearningEnabled: false),
      ),
      notifier: LocalScheduleDeliveryNotifier(
        title: () => 'Controlled cron delivery',
        body: (_) => 'Controlled native scheduled result',
        notifications: notifications,
      ),
      timeZone: () => 'UTC',
      clock: clock,
      registerPlatform: registerPlatform,
      runMetadata: runMetadata,
    );
    registerCleanup(() async {
      _forwarding.ready = false;
      await engine.stop();
    });
    await engine.start();
    _forwarding.engine = engine;
    _forwarding.ready = true;
  }
}

/// Forwards only after real initialization; never synthesizes native results.
class _DeferredNativeScheduleEngine implements ScheduleEngine {
  DriftScheduleEngine? engine;
  bool ready = false;
  DriftScheduleEngine get _delegate {
    if (!ready || engine == null) {
      throw StateError('evaluation_cron_not_initialized');
    }
    return engine!;
  }

  @override
  Future<void> start() => _delegate.start();
  @override
  Future<void> stop() => _delegate.stop();
  @override
  Future<Map<String, Object?>> manage(
    CronJobCommand command, {
    required RuntimeTurnScope origin,
  }) => _delegate.manage(command, origin: origin);
  @override
  Future<void> runDue({required ScheduleRunTrigger trigger}) =>
      _delegate.runDue(trigger: trigger);
  @override
  Stream<List<CronJobView>> watchJobs() => _delegate.watchJobs();
}
