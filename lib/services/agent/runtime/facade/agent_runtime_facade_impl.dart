// SPDX-License-Identifier: MIT
import '../contracts/turn_analytics.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io' show File;

import 'package:crypto/crypto.dart' show sha256;
import 'package:drift/native.dart' show SqliteException;

import '../../../../core/database/database.dart'
    show AgentRun, Conversation, Message;
import '../../../../core/database/tables.dart';
import '../../../../core/errors/exceptions.dart';
import '../../../../core/local_data/local_data_partition_controller.dart';
import '../../../../core/local_data/local_data_identity.dart';
import '../../../../features/agent/data/repositories/agent_run_repository.dart';
import '../../../../features/agent/domain/agent_chat_settings.dart';
import '../../../../features/agent/domain/agent_permission.dart';
import '../../../../features/agent/domain/agent_failure_taxonomy.dart';
import '../../../../features/agent/domain/memory_store/memory_store.dart';
import '../../../../features/agent/domain/skills/skill_batch_planner.dart';
import '../../../../features/agent/domain/skills/skill_read_models.dart';
import '../../../../features/agent/data/repositories/agent_skill_store_repository.dart';
import '../../../../features/agent/domain/runtime/runtime_route.dart';
import '../../../../features/agent/domain/runtime/runtime_settings.dart';
import '../../../../features/agent/domain/runtime/session_message.dart';
import '../../../../features/agent/domain/runtime/turn_event.dart';
import '../../../../features/agent/data/runtime/agent_runtime_api.dart';
import '../../../../features/chat/data/repositories/attachment_repository.dart';
import '../../../../features/chat/domain/agent_message_metadata.dart';
import '../../../../features/chat/domain/message_sentinels.dart';
import '../../../../features/chat/domain/provider_failover_notice.dart'
    show providerFailoverBrandName;
import '../../../../features/chat/domain/repositories/conversation_repository.dart';
import '../../../../features/chat/domain/repositories/message_repository.dart';
import '../../../../features/models/data/repositories/model_repository.dart';
import '../../../../features/workspace/domain/workspace_file_store.dart';
import '../../../../features/workspace/domain/workspace_path.dart';
import '../../../../l10n/app_localizations.dart';
import '../../../../core/async/bounded.dart';
import '../../trace/agent_trace.dart';
import '../research/turn_work_budget.dart';
import '../research/turn_stop_report.dart';
import '../../../logging/app_logger.dart';
import '../../../logging/log_events.dart';
import '../../../logging/log_fields.dart';
import '../../../background/background_streaming_service.dart';
import '../../../api/openrouter/openrouter_client.dart'
    show AgentModelService, OpenRouterService;
import '../../../cost/cost_reservation_ledger.dart';
import '../../../privacy/ai_transfer_client_admission.dart';
import '../../../privacy/privacy_settings_provider.dart';
import '../../agent_run_lifecycle.dart';
import '../../browser/browser_run_cleanup.dart';
import '../contracts/capability_gateway.dart';
import '../contracts/learning.dart';
import '../contracts/model_call.dart';
import '../contracts/run_context_registry.dart';
import '../contracts/session_store.dart';
import '../session/drift_session_store.dart';
import '../contracts/turn_types.dart';
import '../contracts/prompt_types.dart';
import '../loop/steering_queue.dart';
import '../learning/learning_commands.dart';
import '../prompt/hermes_prompt_texts_adapter.dart';
import '../provider/runtime_privacy_admission.dart';
import 'startup_reconciler.dart';
import 'turn_bootstrap.dart';
import 'citation_persistence.dart';
import 'runtime_route_selection.dart';
import 'settled_parked_release.dart';

export 'runtime_route_selection.dart';

part 'runtime_turn_ownership.dart';
part 'runtime_chat_resend.dart';
part 'runtime_turn_follow.dart';
part 'runtime_turn_watchdog.dart';
part 'runtime_skill_preload.dart';
part 'runtime_text_buffer.dart';

/// Session state key naming the run the chat can continue from its saved
/// transcript: a turn the app closed under (startup reconciliation) or a turn
/// that failed on a model or provider error.
const _resumableRunKey = 'interruptedRunSyncId';

class _ActiveRuntimeTurn {
  _ActiveRuntimeTurn(
    this.scope,
    this.steering,
    this.state, {
    Completer<void>? completion,
    this.titleClient,
    this.onFreeTierTurnSettled,
  }) : completion = completion ?? Completer<void>() {
    _observeRuntimeCompletion(this.completion.future, 'active_cleanup');
  }
  final AgentModelService? titleClient;
  final RuntimeTurnScope scope;
  final SteeringQueueImpl steering;
  RuntimeTurnState state;
  TurnHandle? handle;
  final Completer<void> completion;
  void Function()? removeCloseHook;
  bool fenced = false;
  String? deliveredAnswer;
  bool followerReleased = false;
  final void Function()? onFreeTierTurnSettled;
  bool modelCallStarted = false;
  bool _quotaRefreshed = false;

  void refreshFreeTierStatusOnce() {
    if (_quotaRefreshed || !modelCallStarted) return;
    _quotaRefreshed = true;
    onFreeTierTurnSettled?.call();
  }

  void requireOwned() {
    if (fenced) throw const AgentRunCancelledException();
  }

  void update(RuntimeTurnState next) {
    if (!fenced) state = next;
  }
}

/// Owns one visible chat turn while the durable loop owns its model transcript.
class AgentRuntimeFacadeImpl implements AgentRuntimeFacade {
  AgentRuntimeFacadeImpl({
    required this.sessions,
    required this.runs,
    required this.messages,
    required this.conversations,
    required this.attachments,
    required this.files,
    required this.bootstrap,
    required this.loop,
    required this.gateway,
    required this.browserCleanup,
    required this.contexts,
    required this.models,
    required this.barrier,
    required this.settings,
    required this.chatSettings,
    required this.consentCurrent,
    required this.budgetBlocked,
    this.budgetBlockedForAdmission,
    required this.privacyPolicy,
    required this.localizations,
    this.acquireBackgroundLease,
    this.triggerTitleGeneration,
    this.learning,
    this.skills,
    this.loadBundledSkills,
    this.onWorkSettled,
    this.onFreeTierTurnSettled,
    this.now,
    this.budgetTimer = Timer.new,
  }) : _graphGeneration = barrier.graphGeneration;

  /// Injectable active clock, shared with the loop for watchdog tests.
  final DateTime Function()? now;

  /// Injectable deadline timer factory, paired with [now].
  final Timer Function(Duration, void Function()) budgetTimer;
  final int _graphGeneration;
  bool _disposed = false;
  final SessionStore sessions;
  final AgentRunRepository runs;
  final MessageRepository messages;
  final ConversationRepository conversations;
  final AttachmentRepository attachments;
  final WorkspaceFileStore files;
  final TurnBootstrap bootstrap;
  final TurnLoop loop;
  final RuntimeCapabilityGateway gateway;
  final BrowserRunCleanup browserCleanup;
  final RuntimeRunContextRegistry contexts;
  final AgentModelResolver models;
  final LocalDataWorkAdmissionBarrier barrier;
  final AgentRuntimeSettings Function() settings;
  final Future<AgentChatSettings> Function(String?) chatSettings;
  final bool Function(AiTransferConsentOperation?) consentCurrent;
  final PrivacyPolicySource privacyPolicy;
  final Future<bool> Function() budgetBlocked;
  final Future<bool> Function(GenerationAdmissionReservation)?
  budgetBlockedForAdmission;
  final AppLocalizations Function() localizations;
  final Future<BackgroundStreamingLease?> Function(
    String runSyncId,
    String modelName,
    int? conversationId,
  )?
  acquireBackgroundLease;
  final RuntimeTitleGeneration? triggerTitleGeneration;
  final LearningCoordinator? learning;
  final SkillRepository? skills;
  final Future<void> Function()? loadBundledSkills;
  final Map<int, _ActiveRuntimeTurn> _active = {};
  final Map<int, _RuntimeStartReservation> _starting = {};
  final Map<int, int> _following = {};
  // Terminal model rows may precede title settlement and queued handoffs.
  // Keep their exact cancellation owners reachable independently of _active.
  final Set<_ActiveRuntimeTurn> _liveFollowers = {};
  final Map<int, RuntimeTurnState> _last = {};
  final Map<int, StreamController<RuntimeTurnState>> _changes = {};

  /// Called after turn cleanup, including any queued follow-up sends.
  void Function()? onWorkSettled;

  /// Refreshes the UI quota after a free-tier model turn has settled.
  final void Function()? onFreeTierTurnSettled;

  void Function()? _freeTierSettlement(AgentModelService? service) =>
      service is OpenRouterService && service.isFreeTier
      ? onFreeTierTurnSettled
      : null;

  /// Releases stream controllers when an idle graph is retired.
  void dispose() {
    _disposed = true;
    for (final start in _starting.values) {
      start.cancel();
    }
    for (final turn in {..._active.values, ..._liveFollowers}) {
      turn.scope.token.cancel();
    }
    for (final controller in _changes.values) {
      unawaited(controller.close());
    }
    _changes.clear();
    _last.clear();
  }

  /// Lets the stable UI adapter keep a replaced graph until its turns settle.
  bool get hasActiveTurns => liveConversationIds.isNotEmpty;

  /// Chats with a turn starting, running or finishing.
  Set<int> get liveConversationIds => {
    for (final turns in [_starting, _active, _following]) ...turns.keys,
  };

  /// Includes terminal persistence and bootstrap of queued follow-up sends.
  bool isTurnInProgress(int conversationId) =>
      isTurnActive(conversationId) ||
      _starting.containsKey(conversationId) ||
      _following.containsKey(conversationId);

  @override
  RuntimeRoute routeFor({
    required Conversation? conversation,
    required UnifiedModel model,
  }) => selectAgentRuntimeRoute(
    conversation: conversation,
    model: model,
    profile: () => models.profileFor(model),
  );

  @override
  Future<RuntimeSendResult> send(RuntimeSendRequest request) =>
      _sendWithStartup(request);

  Future<RuntimeSendResult> _send(
    RuntimeSendRequest request,
    _RuntimeStartReservation start, {
    required bool queuedInput,
  }) async {
    // Queued steers and first audio sends reuse persisted user rows without
    // replacing history. Replays arrive tool-free with their saved files.
    final replacing =
        request.existingUserMessageId != null &&
        !request.adoptExistingUserMessage &&
        !queuedInput;
    if (!consentCurrent(request.transferOperation)) {
      return const RuntimeSendResult(status: RuntimeSendStatus.blockedConsent);
    }
    final policy = await start.read(privacyPolicy(request.identity));
    start.privacyPolicy = policy;
    policy.requireCurrent();
    final admission = request.admissionReservation;
    if (await _budgetBlocksStartup(request, start)) {
      return const RuntimeSendResult(status: RuntimeSendStatus.blockedBudget);
    }
    final service = await start.read(models.serviceFor(request.model));
    if (service == null) {
      return const RuntimeSendResult(
        status: RuntimeSendStatus.serviceUnavailable,
      );
    }
    policy.requireRecipient(
      zeroRetentionQualified: isRuntimeRetentionQualified(
        request.model,
        service,
      ),
    );
    final conversation = await conversations.getConversation(
      request.conversationId,
    );
    if (conversation == null ||
        !{RuntimeRoute.v2Agent, RuntimeRoute.v2Plain}.contains(
          routeFor(conversation: conversation, model: request.model),
        )) {
      return const RuntimeSendResult(
        status: RuntimeSendStatus.unsupportedModel,
      );
    }
    if (request.command case RuntimeRefineCommand(:final focus)) {
      final coordinator = learning;
      if (coordinator == null) {
        return const RuntimeSendResult(
          status: RuntimeSendStatus.serviceUnavailable,
        );
      }
      final user = await messages.createMessage(
        conversationId: request.conversationId,
        content: request.text,
        role: MessageRole.user,
      );
      if (user == null) {
        return const RuntimeSendResult(
          status: RuntimeSendStatus.persistenceFailed,
        );
      }
      await coordinator.refine(
        conversationId: request.conversationId,
        focus: focus,
      );
      return RuntimeSendResult(
        status: RuntimeSendStatus.started,
        userMessageId: user.id,
      );
    }
    if (_active.containsKey(request.conversationId)) {
      if (replacing) {
        return const RuntimeSendResult(
          status: RuntimeSendStatus.persistenceFailed,
        );
      }
      final queued = queuedInput && request.existingUserMessageId != null
          ? await _steerHandedOffRow(request)
          : await steer(
              conversationId: request.conversationId,
              text: request.text,
              identity: request.identity,
              plainWebSearch: request.plainWebSearch,
            );
      return RuntimeSendResult(
        status: queued
            ? RuntimeSendStatus.queuedAsSteer
            : RuntimeSendStatus.persistenceFailed,
      );
    }
    await learning?.cancelForConversation(request.conversationId);
    start.requireCurrent();
    final session = await sessions.openChatSession(request.conversationId);
    await _settleParkedBeforeSend(session);
    start.requireCurrent();
    // Import before inserting the current user row: the store imports every
    // newer Messages row, so inserting first would duplicate the new input.
    if (request.existingUserMessageId == null) {
      await sessions.importChatHistory(session.id, request.conversationId);
      start.requireCurrent();
    }
    final user = request.existingUserMessageId == null
        ? await messages.createMessage(
            conversationId: request.conversationId,
            content: request.text.isEmpty && request.attachments.isNotEmpty
                ? agentAttachmentOnlyMessageSentinel
                : request.text,
            role: MessageRole.user,
          )
        : await messages.getMessage(request.existingUserMessageId!);
    start.requireCurrent();
    if (user == null ||
        user.isDeleted ||
        user.conversationId != request.conversationId ||
        user.role != MessageRole.user) {
      return const RuntimeSendResult(
        status: RuntimeSendStatus.persistenceFailed,
      );
    }
    if (request.adoptExistingUserMessage) {
      await sessions.importChatHistory(
        session.id,
        request.conversationId,
        beforeMessageId: user.id,
      );
      start.requireCurrent();
    }
    final userMetadata = jsonEncode({
      'agentRuntimeVersion': 2,
      'modelKey': request.model.uniqueKey,
      'attachmentCount': request.attachments.length,
    });
    if (!replacing) {
      await messages.updateRequestMetadata(user.id, userMetadata);
    }
    final turnText = switch (request.command) {
      RuntimeLearnCommand(:final topicOrUrl) => learnTurnText(
        const HermesPromptTextsAdapter(),
        topicOrUrl,
      ),
      _ => request.text,
    };
    final parts = <SessionContentPart>[
      if (turnText.isNotEmpty) SessionTextPart(turnText),
    ];
    final existingAttachments = request.existingUserMessageId == null
        ? const <String>{}
        : {
            for (final row in await attachments.getAttachmentsForMessage(
              user.id,
            ))
              row.filePath,
          };
    final copies = replacing
        ? await _resendCopies(session.id, user.id, request.attachments)
        : null;
    try {
      for (final input in request.attachments) {
        start.requireCurrent();
        final scope = WorkspaceScopeBinding(
          conversationId: request.conversationId,
          projectId: conversation.projectId,
        );
        final saved = existingAttachments.contains(input.sourcePath);
        // A replay sends only the files its own rows name.
        if (replacing && !saved) throw StateError('Resend file not saved');
        final entry = await _attachmentCopy(start, scope, input, copies);
        final file = WorkspaceFileRef(
          fileUuid: entry.fileUuid,
          path: entry.path,
          revision: entry.revision,
        );
        parts.add(
          input.isImage
              ? SessionImagePart(file: file, mimeType: input.mimeType)
              : SessionAttachmentPart(
                  file: file,
                  fileName: input.fileName,
                  mimeType: input.mimeType,
                  sizeBytes: input.sizeBytes,
                ),
        );
        final localPath = await files.localPathFor(scope, entry.path);
        if (localPath == null) {
          throw StateError('Imported attachment has no local path');
        }
        if (!saved) {
          await attachments.createAttachment(
            messageId: user.id,
            filePath: localPath,
            fileName: input.fileName,
            type: input.isImage
                ? AttachmentType.image
                : input.mimeType.toLowerCase().startsWith('audio/')
                ? AttachmentType.audio
                : AttachmentType.document,
            fileSize: input.sizeBytes,
            mimeType: input.mimeType,
          );
        }
      }
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.agentOrchestratorRunDegraded,
        fields: {'phase': LogValue.token('attachment_import')},
        error: error,
        stackTrace: stackTrace,
      );
      return _dropFailedSend(request, user.id, conversation.projectId, parts);
    }
    start.requireCurrent();
    final assistant = await messages.createMessage(
      conversationId: request.conversationId,
      content: '',
      role: MessageRole.assistant,
      status: MessageStatus.streaming,
      modelId: request.model.id,
    );
    start.assistantId = assistant?.id;
    start.requireCurrent();
    if (assistant == null) {
      return RuntimeSendResult(
        status: RuntimeSendStatus.persistenceFailed,
        userMessageId: user.id,
      );
    }
    await messages.updateRequestMetadata(
      assistant.id,
      jsonEncode({'agentRuntimeVersion': 2}),
    );
    late RuntimePreparedTurn prepared;
    late final List<SessionMessage> preloadedSkills;
    try {
      start.assistantId = assistant.id;
      final chat = await start.read(chatSettings(conversation.agentSettings));
      prepared = await bootstrap.prepare(
        zdrEnabled: policy.zdrEnabled,
        session: session,
        conversation: conversation,
        model: request.model,
        service: service,
        chatSettings: chat,
        settings: settings(),
        assistantMessageId: assistant.id,
        userText: request.text,
        analyticsAsked:
            request.command != null ||
            request.preloadSkills.isNotEmpty ||
            request.plainWebSearch,
        tokenFor: (run) {
          final token = start.bind(
            AgentRunCancellationToken(
              runId: run.id,
              syncId: run.syncId ?? run.id.toString(),
              initialMaxToolIterations: TurnPolicy.live.maxIterations,
              localDataIdentity: request.identity,
              admissionBarrier: barrier,
              transferOperation: request.transferOperation,
              acquireBackgroundLease: acquireBackgroundLease == null
                  ? null
                  : () => acquireBackgroundLease!(
                      run.syncId ?? run.id.toString(),
                      request.model.name,
                      request.conversationId,
                    ),
            ),
          );
          token.bindPrivacyPolicy(policy);
          if (admission != null) {
            token.replaceBudgetAdmissionReservation(admission);
          }
          return token;
        },
        requireCurrent: start.requireCurrent,
        cancelled: start.cancelled.future,
      );
      start.requireCurrent();
      await _registerPreparedOwner(start, prepared.scope);
      if (request.command is RuntimeLearnCommand) {
        final scope = withUserRequestedSkillEdit(prepared.scope);
        contexts.bind(scope.run.id, scope);
        prepared = RuntimePreparedTurn(
          scope: scope,
          prompt: prepared.prompt,
          cache: prepared.cache,
        );
      }
      preloadedSkills = await _preloadSkills(request, prepared.scope, start);
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        agentOrchestratorFailureEvent(error),
        fields: {
          ...failureReasonFields(
            error,
            fallbackCode: AppErrorCode.agentOrchestratorFailed,
          ),
          'phase': LogValue.token('bootstrap'),
        },
        error: error,
        stackTrace: stackTrace,
      );
      await _finishVisibleRow(
        assistant.id,
        status: MessageStatus.failed,
        phase: 'bootstrap',
        text: localizations().agentRuntimeTurnFailed,
      );
      return RuntimeSendResult(
        status: error is AiTransferAdmissionException
            ? RuntimeSendStatus.blockedConsent
            : RuntimeSendStatus.persistenceFailed,
        admissionFailure: error is AiTransferAdmissionException
            ? error.reason
            : null,
        userMessageId: user.id,
        assistantMessageId: assistant.id,
      );
    }
    start.requireCurrent();
    final run = prepared.scope.run;
    await messages.updateRequestMetadata(
      assistant.id,
      jsonEncode({
        'agentRuntimeVersion': 2,
        'agentRunSyncId': run.syncId,
        'modelKey': request.model.uniqueKey,
      }),
    );
    start.requireCurrent();
    await runs.updateRun(id: run.id, status: AgentRunStatus.running);
    try {
      await start.read(prepared.scope.token.resumeBackgroundLease());
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        agentOrchestratorFailureEvent(error),
        fields: {
          ...failureReasonFields(
            error,
            fallbackCode: AppErrorCode.agentOrchestratorFailed,
          ),
          'phase': LogValue.token('background_lease'),
        },
        error: error,
        stackTrace: stackTrace,
      );
      await _finishVisibleRow(
        assistant.id,
        status: MessageStatus.failed,
        phase: 'background_lease',
      );
      await runs.markRunTerminalIfActive(
        id: run.id,
        status: AgentRunStatus.failed,
        metadataPatch: const {
          AgentRunLifecycle.statusReason: 'background_lease',
        },
      );
      contexts.unbind(run.id);
      return RuntimeSendResult(
        status: error is AiTransferAdmissionException
            ? RuntimeSendStatus.blockedConsent
            : RuntimeSendStatus.persistenceFailed,
        admissionFailure: error is AiTransferAdmissionException
            ? error.reason
            : null,
        userMessageId: user.id,
        assistantMessageId: assistant.id,
      );
    }
    if (!replacing) {
      // A new turn supersedes Retry/Resume of an earlier failed turn.
      final current = await sessions.getSession(session.id);
      if (current?.state.containsKey(_resumableRunKey) ?? false) {
        await sessions.patchSession(
          session.id,
          const AgentSessionStatePatch(stateRemovals: {_resumableRunKey}),
        );
      }
    }
    start.requireCurrent();
    final steering = SteeringQueueImpl();
    final active = _ActiveRuntimeTurn(
      prepared.scope,
      steering,
      RuntimeTurnState(
        conversationId: request.conversationId,
        active: true,
        runId: run.id,
        runSyncId: run.syncId,
      ),
      completion: start.runCompletion,
      titleClient: service,
      onFreeTierTurnSettled: _freeTierSettlement(service),
    );
    _active[request.conversationId] = active;
    _publish(active.state);
    start.handedOff = true;
    final started = await _startOwnedTurn(
      active,
      assistant.id,
      prepared.prompt,
      registered: start.registered,
      build: () async {
        return TurnRequest(
          scope: prepared.scope,
          prompt: prepared.prompt,
          newInput: [
            SessionMessageDraft(
              role: SessionRole.user,
              kind: SessionMessageKind.normal,
              content: parts.isEmpty ? const [SessionTextPart('')] : parts,
              turnRunId: run.id,
              chatMessageId: user.id,
            ),
          ],
          policy: TurnPolicy.live,
          steering: steering,
          ephemeralPrefix: preloadedSkills,
          fallbackModel: await models.fallbackFor(request.model),
          cacheDirectives: prepared.cache,
          plainWebSearch: request.plainWebSearch,
        );
      },
      beforeStart: !replacing
          ? null
          : () => _acceptResend(
              request,
              start,
              session,
              user,
              userMetadata,
              prepared.prompt,
            ),
      titleUserText: request.isNewConversation ? request.text : null,
    );
    if (!started) {
      return RuntimeSendResult(
        status: RuntimeSendStatus.persistenceFailed,
        userMessageId: user.id,
        assistantMessageId: assistant.id,
      );
    }
    return RuntimeSendResult(
      status: RuntimeSendStatus.started,
      userMessageId: user.id,
      assistantMessageId: assistant.id,
      runSyncId: run.syncId,
    );
  }

  /// Settles a finished turn's visible row.
  ///
  /// The repository reports a write that changed nothing (the row was
  /// deleted, or another writer moved its revision) as `false`. Dropping that
  /// result could leave the row `streaming` after its turn ended, so the
  /// write is logged and retried once against a fresh read.
  Future<void> _finishVisibleRow(
    int id, {
    String? text,
    required MessageStatus status,
    required String phase,
    void Function()? requireCurrent,
  }) async {
    for (var attempt = 1; ; attempt++) {
      requireCurrent?.call();
      bool written;
      try {
        written = await _writeVisibleRow(
          id,
          text: text,
          status: status,
          requireCurrent: requireCurrent,
        );
      } catch (error, stackTrace) {
        requireCurrent?.call();
        AppLogger.instance.event(
          LogEvents.agentOrchestratorRunDegraded,
          fields: {
            'phase': LogValue.token('visible_row_write'),
            'settlePhase': LogValue.token(phase),
            'attempt': LogValue.count(attempt),
          },
          error: error,
          stackTrace: stackTrace,
        );
        written = false;
      }
      requireCurrent?.call();
      if (written) return;
      final row = await messages.getMessage(id);
      final missing = row == null || row.isDeleted;
      final retry = !missing && attempt == 1;
      AppLogger.instance.event(
        LogEvents.agentOrchestratorRunDegraded,
        fields: {
          'phase': LogValue.token('visible_row_settle'),
          'settlePhase': LogValue.token(phase),
          'attempt': LogValue.count(attempt),
          'targetStatus': LogValue.token(status.name),
          'rowMissing': LogValue.flag(missing),
          'stillStreaming': LogValue.flag(
            row?.status == MessageStatus.streaming,
          ),
          'willRetry': LogValue.flag(retry),
        },
      );
      if (!retry) {
        if (missing) return;
        throw StateError('Visible runtime row could not reach terminal state');
      }
    }
  }

  /// Writes what [id] still lacks of its terminal [text] and [status].
  Future<bool> _writeVisibleRow(
    int id, {
    String? text,
    required MessageStatus status,
    void Function()? requireCurrent,
  }) async {
    requireCurrent?.call();
    final Message? row = await messages.getMessage(id);
    requireCurrent?.call();
    if (row == null || row.isDeleted) return false;
    final hasText = text == null || row.content == text;
    if (row.status == status && hasText) return true;
    if (status == MessageStatus.sent) {
      return messages.completeStreamingMessage(id, text ?? row.content);
    }
    // Content first, while the row is still streaming and therefore
    // local-only; a retry rewrites only what is still missing.
    final contentWritten =
        text == null ||
        row.content == text ||
        await messages.updateContent(id, text);
    requireCurrent?.call();
    final statusWritten =
        row.status == status || await messages.updateStatus(id, status);
    return contentWritten && statusWritten;
  }

  Future<void> _generateTitle(
    _ActiveRuntimeTurn active,
    String userText,
  ) async {
    final token = active.scope.token;
    try {
      token.requirePrivacyCurrent();
      final privacyPolicy = token.privacyPolicy;
      if (privacyPolicy == null) {
        throw const AiTransferAdmissionException(
          AiTransferAdmissionFailure.contextChanged,
        );
      }
      await triggerTitleGeneration!(
        active.state.conversationId,
        userText,
        (model: active.scope.model, client: active.titleClient!),
        token.transferOperation,
        token.budgetAdmissionReservation,
        privacyPolicy,
        () => token.requestIsCurrent,
        token.cancelled,
      );
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.agentOrchestratorRunDegraded,
        fields: {'phase': LogValue.token('title_generation')},
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  String _notice(
    TurnStopReason reason, [
    AiTransferAdmissionFailure? admissionFailure,
  ]) {
    if (admissionFailure == AiTransferAdmissionFailure.retentionUnavailable) {
      return localizations().zeroRetentionRequestBlocked;
    }
    return switch (reason) {
      TurnStopReason.cancelled => localizations().agentRuntimeTurnCancelled,
      TurnStopReason.interrupted ||
      TurnStopReason.outputLimit => localizations().agentRuntimeTurnInterrupted,
      TurnStopReason.networkInterrupted =>
        localizations().agentFailureCategoryNetwork,
      TurnStopReason.budgetExhausted ||
      TurnStopReason.watchdogSettled ||
      TurnStopReason.timeCapNoSummary =>
        localizations().agentRuntimeTimeCapNoSummary,
      TurnStopReason.iterationCapNoSummary =>
        localizations().agentRuntimeIterationCapNoSummary,
      _ => localizations().agentRuntimeTurnFailed,
    };
  }

  Future<void> _settleParkedBeforeSend(AgentSessionRecord session) async {
    final runId = session.activeTurnRunId;
    if (runId == null) return;
    final pause = await runs.pauses.get(runId);
    if (pause == null) return releaseSettledParkedRun(sessions, runs, session);
    await runs.pauses.delete(runId);
    await runs.markRunTerminalIfActive(
      id: runId,
      status: AgentRunStatus.cancelled,
      metadataPatch: const {
        AgentRunLifecycle.statusReason: 'superseded_by_user',
      },
    );
    await sessions.append(session.id, [
      SessionMessageDraft(
        role: SessionRole.tool,
        kind: SessionMessageKind.syntheticToolResult,
        content: const [
          SessionTextPart(
            '{"skipped":true,"note":"Not run: the user sent a new message instead of approving it."}',
          ),
        ],
        toolCallId:
            pause.continuation?['toolCallId'] as String? ?? pause.toolCallId,
        toolName:
            pause.continuation?['toolName'] as String? ?? pause.capability,
        turnRunId: runId,
      ),
    ]);
    await sessions.patchSession(
      session.id,
      const AgentSessionStatePatch(clearActiveTurn: true),
    );
  }

  @override
  Future<bool> steer({
    required int conversationId,
    required String text,
    required LocalDataIdentity identity,
    bool plainWebSearch = false,
  }) async {
    final active = _active[conversationId];
    if (active == null) return false;
    barrier.acquire(identity).release();
    final row = await messages.createMessage(
      conversationId: conversationId,
      content: text,
      role: MessageRole.user,
    );
    return row != null &&
        active.steering.push(
          text,
          chatMessageId: row.id,
          plainWebSearch: plainWebSearch,
        );
  }

  @override
  Future<void> stop(int conversationId) async {
    _starting[conversationId]?.cancel();
    final owners = {
      ?_active[conversationId],
      ..._liveFollowers.where(
        (turn) => turn.state.conversationId == conversationId,
      ),
    };
    for (final owner in owners) {
      owner.scope.token.cancel();
      owner.handle?.cancel();
    }
    for (final owner in owners) {
      await gateway.cancelTurn(
        owner.scope.run.syncId ?? owner.scope.run.id.toString(),
      );
    }
    await Future.wait([for (final owner in owners) owner.completion.future]);
  }

  @override
  bool isTurnActive(int conversationId) => _active.containsKey(conversationId);

  @override
  Stream<RuntimeTurnState> watchTurn(int conversationId) {
    if (_disposed) {
      return Stream.value(
        RuntimeTurnState(conversationId: conversationId, active: false),
      );
    }
    // Register before the initial state, so a synchronous publication cannot
    // disappear between async*'s first yield and its next subscription.
    return Stream.multi((listener) {
      if (_disposed) {
        listener.add(
          RuntimeTurnState(conversationId: conversationId, active: false),
        );
        listener.close();
        return;
      }
      final controller = _changes.putIfAbsent(conversationId, () {
        late StreamController<RuntimeTurnState> created;
        created = StreamController<RuntimeTurnState>.broadcast(
          onCancel: () {
            if (!created.hasListener &&
                identical(_changes[conversationId], created)) {
              _changes.remove(conversationId);
              unawaited(created.close());
              _retireObservation(conversationId);
            }
          },
        );
        return created;
      });
      RuntimeTurnState? pendingSnapshot;
      void publishSnapshot(RuntimeTurnState state) {
        if (listener.isPaused) {
          // This is a latest-state observation, not the durable turn event
          // stream. Keep consuming so a pause cannot retain every full prefix.
          pendingSnapshot = state;
        } else {
          listener.addSync(state);
        }
      }

      final subscription = controller.stream.listen(
        publishSnapshot,
        onError: listener.addError,
        onDone: () {
          final pending = pendingSnapshot;
          pendingSnapshot = null;
          if (pending != null) listener.add(pending);
          listener.close();
        },
      );
      listener.onResume = () {
        final pending = pendingSnapshot;
        pendingSnapshot = null;
        if (pending != null) publishSnapshot(pending);
      };
      listener.onCancel = () {
        pendingSnapshot = null;
        return subscription.cancel();
      };
      listener.add(
        _last[conversationId] ??
            RuntimeTurnState(conversationId: conversationId, active: false),
      );
    });
  }

  void _retireObservation(int conversationId) {
    if (!isTurnInProgress(conversationId) &&
        !(_changes[conversationId]?.hasListener ?? false)) {
      // Answers live in the durable message row. An unobserved idle graph has
      // no reason to retain a second transcript or a stream controller.
      _last.remove(conversationId);
    }
  }

  void _publish(RuntimeTurnState state) {
    if (_disposed) return;
    if (state.active ||
        isTurnInProgress(state.conversationId) ||
        (_changes[state.conversationId]?.hasListener ?? false)) {
      _last[state.conversationId] = state;
    }
    _changes[state.conversationId]?.add(state);
  }

  @override
  Future<RuntimeSendResult> resumeInterrupted(
    int conversationId, {
    required LocalDataIdentity identity,
    AiTransferConsentOperation? transferOperation,
  }) => _withStartup(
    conversationId,
    identity,
    (start) => _resumeInterrupted(
      conversationId,
      start,
      identity: identity,
      transferOperation: transferOperation,
    ),
  );

  Future<RuntimeSendResult> _resumeInterrupted(
    int conversationId,
    _RuntimeStartReservation start, {
    required LocalDataIdentity identity,
    AiTransferConsentOperation? transferOperation,
  }) async {
    final session = await sessions.getChatSession(conversationId);
    if (session == null ||
        session.activeTurnRunId != null ||
        isTurnActive(conversationId)) {
      return const RuntimeSendResult(
        status: RuntimeSendStatus.unsupportedModel,
      );
    }
    final previousSyncId = session.state[_resumableRunKey];
    if (previousSyncId is! String) {
      return const RuntimeSendResult(
        status: RuntimeSendStatus.unsupportedModel,
      );
    }
    final previous = await runs.getRunBySyncId(previousSyncId);
    if (previous == null) {
      return const RuntimeSendResult(
        status: RuntimeSendStatus.unsupportedModel,
      );
    }
    final conversation = await conversations.getConversation(conversationId);
    if (conversation == null) {
      return const RuntimeSendResult(
        status: RuntimeSendStatus.persistenceFailed,
      );
    }
    final metadata = runs.decodeMetadata(previous.metadata);
    final modelId = metadata['modelId'];
    if (modelId is! String) {
      return const RuntimeSendResult(
        status: RuntimeSendStatus.unsupportedModel,
      );
    }
    final provider = ApiProviderType.values
        .where((p) => p.name == metadata['modelProvider'])
        .firstOrNull;
    if (provider == null) {
      return const RuntimeSendResult(
        status: RuntimeSendStatus.unsupportedModel,
      );
    }
    if (!consentCurrent(transferOperation)) {
      return const RuntimeSendResult(status: RuntimeSendStatus.blockedConsent);
    }
    final policy = await start.read(privacyPolicy(identity));
    start.privacyPolicy = policy;
    policy.requireCurrent();
    if (await start.read(budgetBlocked())) {
      return const RuntimeSendResult(status: RuntimeSendStatus.blockedBudget);
    }
    final model = UnifiedModel(
      id: modelId,
      name: modelId,
      provider: provider,
      supportsTools: metadata['modelSupportsTools'] == true,
      supportsVision: metadata['modelSupportsVision'] == true,
      supportsZdr:
          (metadata['modelSupportsZdr'] ?? metadata['zdrEnabled']) == true,
    );
    final service = await start.read(models.serviceFor(model));
    if (service == null) {
      return const RuntimeSendResult(
        status: RuntimeSendStatus.serviceUnavailable,
      );
    }
    policy.requireRecipient(
      zeroRetentionQualified: isRuntimeRetentionQualified(model, service),
    );
    // A turn that failed continues in its own row: the answer lands where
    // the user tapped Retry. The row stays failed and untouched until the
    // continuation has actually started. An interrupted turn keeps its
    // notice and continues in a new row.
    final retried = await _failedRowOf(previous, conversationId);
    final Message assistant;
    if (retried != null) {
      assistant = retried;
    } else {
      final created = await messages.createMessage(
        conversationId: conversationId,
        content: '',
        role: MessageRole.assistant,
        status: MessageStatus.streaming,
        modelId: model.id,
      );
      if (created == null) {
        return const RuntimeSendResult(
          status: RuntimeSendStatus.persistenceFailed,
        );
      }
      await messages.updateRequestMetadata(
        created.id,
        jsonEncode({'agentRuntimeVersion': 2}),
      );
      assistant = created;
    }
    start.assistantId = assistant.id;
    late final RuntimePreparedTurn prepared;
    try {
      prepared = await bootstrap.prepare(
        zdrEnabled: policy.zdrEnabled,
        session: session,
        conversation: conversation,
        model: model,
        service: service,
        chatSettings: await start.read(
          chatSettings(conversation.agentSettings),
        ),
        settings: settings(),
        assistantMessageId: assistant.id,
        userText: '',
        resumedFromRunSyncId: previousSyncId,
        tokenFor: (run) {
          final token = start.bind(
            AgentRunCancellationToken(
              runId: run.id,
              syncId: run.syncId ?? run.id.toString(),
              initialMaxToolIterations: TurnPolicy.live.maxIterations,
              localDataIdentity: identity,
              admissionBarrier: barrier,
              transferOperation: transferOperation,
              acquireBackgroundLease: acquireBackgroundLease == null
                  ? null
                  : () => acquireBackgroundLease!(
                      run.syncId ?? run.id.toString(),
                      model.name,
                      conversationId,
                    ),
            ),
          );
          token.bindPrivacyPolicy(policy);
          return token;
        },
        requireCurrent: start.requireCurrent,
        cancelled: start.cancelled.future,
      );
      start.requireCurrent();
      await _registerPreparedOwner(start, prepared.scope);
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        agentOrchestratorFailureEvent(error),
        fields: {
          ...failureReasonFields(
            error,
            fallbackCode: AppErrorCode.agentOrchestratorFailed,
          ),
          'phase': LogValue.token('resume_bootstrap'),
        },
        error: error,
        stackTrace: stackTrace,
      );
      if (retried == null) {
        await _finishVisibleRow(
          assistant.id,
          status: MessageStatus.failed,
          phase: 'resume_bootstrap',
        );
      }
      return RuntimeSendResult(
        status: error is AiTransferAdmissionException
            ? RuntimeSendStatus.blockedConsent
            : RuntimeSendStatus.persistenceFailed,
        admissionFailure: error is AiTransferAdmissionException
            ? error.reason
            : null,
        assistantMessageId: assistant.id,
      );
    }
    start.requireCurrent();
    final run = prepared.scope.run;
    start.requireCurrent();
    await runs.updateRun(id: run.id, status: AgentRunStatus.running);
    Future<RuntimeSendResult> abandon(String reason) async {
      // A retried row goes back to exactly the failure it showed, so Retry
      // stays available; a new row fails like any unstarted turn.
      await _finishVisibleRow(
        assistant.id,
        text: retried?.content,
        status: MessageStatus.failed,
        phase: reason,
      );
      await runs.markRunTerminalIfActive(
        id: run.id,
        status: AgentRunStatus.failed,
        metadataPatch: {AgentRunLifecycle.statusReason: reason},
      );
      contexts.unbind(run.id);
      return RuntimeSendResult(
        status: RuntimeSendStatus.persistenceFailed,
        assistantMessageId: assistant.id,
      );
    }

    try {
      await start.read(prepared.scope.token.resumeBackgroundLease());
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        agentOrchestratorFailureEvent(error),
        fields: {
          ...failureReasonFields(
            error,
            fallbackCode: AppErrorCode.agentOrchestratorFailed,
          ),
          'phase': LogValue.token('resume_background_lease'),
        },
        error: error,
        stackTrace: stackTrace,
      );
      return abandon('background_lease');
    }
    if (retried != null && !await _reopenFailedRow(retried)) {
      AppLogger.instance.event(
        LogEvents.agentOrchestratorRunFailed,
        fields: {
          'phase': LogValue.token('resume_reopen_row'),
          'reason': LogValue.token('message_reopen_refused'),
          'errorCode': LogValue.errorCode(
            AppErrorCode.agentSessionPersistFailed,
          ),
        },
      );
      return abandon('persistence_failed');
    }
    // Costs already charged to the failed attempt stay on its row.
    final receipt = retried == null
        ? null
        : AgentMessageCostReceipt.fromMetadata(
            (await messages.getMessage(assistant.id))?.requestMetadata,
          );
    await messages.updateRequestMetadata(
      assistant.id,
      jsonEncode({
        'agentRuntimeVersion': 2,
        'agentRunSyncId': run.syncId,
        'modelKey': model.uniqueKey,
        AgentMessageCostReceipt.metadataKey: ?receipt?.toJson(),
      }),
    );
    await sessions.patchSession(
      session.id,
      const AgentSessionStatePatch(stateRemovals: {_resumableRunKey}),
    );
    start.requireCurrent();
    final steering = SteeringQueueImpl();
    final active = _ActiveRuntimeTurn(
      prepared.scope,
      steering,
      RuntimeTurnState(
        conversationId: conversationId,
        active: true,
        runId: prepared.scope.run.id,
        runSyncId: prepared.scope.run.syncId,
      ),
      completion: start.runCompletion,
      onFreeTierTurnSettled: _freeTierSettlement(service),
    );
    _active[conversationId] = active;
    _publish(active.state);
    start.handedOff = true;
    final started = await _startOwnedTurn(
      active,
      assistant.id,
      prepared.prompt,
      registered: start.registered,
      build: () async => TurnRequest(
        scope: prepared.scope,
        prompt: prepared.prompt,
        newInput: const [],
        policy: TurnPolicy.live,
        steering: steering,
        fallbackModel: await models.fallbackFor(model),
        cacheDirectives: prepared.cache,
      ),
    );
    if (!started) return abandon('startup_failed');
    return RuntimeSendResult(
      status: RuntimeSendStatus.started,
      assistantMessageId: assistant.id,
      runSyncId: prepared.scope.run.syncId,
    );
  }

  @override
  Future<void> reconcileAtStartup() async {
    await loadBundledSkills?.call();
    gateway.setParkedPauseResumer(resumeParked, privacyPolicy: privacyPolicy);
    await RuntimeStartupReconciler(
      runs: runs,
      sessions: sessions,
      gateway: gateway,
      messages: messages,
      interruptedNotice: () => localizations().agentRuntimeTurnInterrupted,
      interruptedStageNotice: (stage) {
        final strings = localizations();
        return '${strings.runtimeActivityInterruptedResumable}\n\n'
            '${strings.agentPostMortemInterrupted(turnStageLabel(stage, strings))}';
      },
      activeRunIds: {for (final active in _active.values) active.scope.run.id},
    ).reconcile();
    await learning?.resumePendingJobs();
  }

  /// Restores a saved permission turn; the stable facade owns graph retention.
  ///
  /// [onRegistered] runs once the turn is visible to [isTurnActive] and
  /// [stop], so a caller's start reservation can end there, not at turn end.
  Future<void> resumeParked(
    RuntimeV2ResumeTicket ticket, {
    void Function()? onRegistered,
  }) async {
    final conversationId = ticket.run.conversationId;
    final identity = ticket.token.localDataIdentity;
    if (conversationId == null || identity == null) {
      throw const LocalDataWorkAdmissionException();
    }
    Future<void>? completion;
    Future<void>? startupSettlement;
    final result = await _withStartup(conversationId, identity, (start) async {
      startupSettlement = start.runCompletion.future;
      start.bind(ticket.token);
      return _prepareParked(
        ticket,
        start,
        onRegistered: onRegistered,
        onOwned: (active) => completion = active.completion.future,
      );
    });
    if (result.status != RuntimeSendStatus.started) {
      await startupSettlement;
      return;
    }
    await completion;
  }

  Future<RuntimeSendResult> _prepareParked(
    RuntimeV2ResumeTicket ticket,
    _RuntimeStartReservation start, {
    void Function()? onRegistered,
    required void Function(_ActiveRuntimeTurn) onOwned,
  }) async {
    final metadata = runs.decodeMetadata(ticket.run.metadata);
    final uuid = ticket.continuation['sessionUuid'];
    final session = uuid is String
        ? await start.read(sessions.getSessionByUuid(uuid))
        : null;
    final prompt = session?.frozenPrompt;
    final assistantId = ticket.run.assistantMessageId;
    final conversationId = ticket.run.conversationId;
    if (session == null ||
        prompt == null ||
        assistantId == null ||
        conversationId == null ||
        session.activeTurnRunId != ticket.run.id ||
        ticket.continuation['promptFingerprint'] != prompt.fingerprint) {
      throw const FormatException('permission_payload_changed');
    }
    start.assistantId = assistantId;
    final skillSource = skills;
    final skillSnapshot = skillSource == null
        ? null
        : await start.read(
            skillSource.snapshotForScope(
              projectId: metadata['attachedProjectId'] as int?,
            ),
          );
    start.requireCurrent();
    final ledger = SkillReadLedger();
    final surface = bootstrap.registry.restore(prompt.surface);
    final scope = RuntimeTurnScope(
      run: ticket.run,
      analytics: TurnAnalytics.fromParked(metadata, ticket.continuation),
      trace: bootstrap.traceWriter.open(
        runId: ticket.run.syncId ?? ticket.run.id.toString(),
        sessionId: session.sessionUuid,
        conversationId: conversationId.toString(),
      ),
      skillRepository: skillSnapshot,
      session: session,
      kind: TurnKind.live,
      model: ticket.model,
      workspace: WorkspaceScopeBinding(
        conversationId: conversationId,
        projectId: metadata['attachedProjectId'] as int?,
      ),
      token: ticket.token,
      surface: surface,
      skillLedger: ledger,
      skillViews: SkillReadSession(ledger),
      memoryApplier: MemoryBatchApplier(),
      trustedUrlFetchHosts: const {},
      attended: true,
      skillActor: SkillActor.foregroundAgent,
      userRequestedSkillEdit: false,
      privateChat: metadata['privateChat'] == true,
      projectId: metadata['attachedProjectId'] as int?,
      settings: settings(),
    );
    contexts.bind(ticket.run.id, scope);
    final service = await start.read(models.serviceFor(ticket.model));
    final steering = SteeringQueueImpl();
    final active = _ActiveRuntimeTurn(
      scope,
      steering,
      RuntimeTurnState(
        conversationId: conversationId,
        active: true,
        runId: ticket.run.id,
        runSyncId: ticket.run.syncId,
      ),
      onFreeTierTurnSettled: _freeTierSettlement(service),
    );
    _active[conversationId] = active;
    _publish(active.state);
    onRegistered?.call();
    onOwned(active);
    start.handedOff = true;
    final started = await _startOwnedTurn(
      active,
      assistantId,
      prompt,
      build: () async {
        return TurnRequest(
          scope: scope,
          prompt: prompt,
          newInput: const [],
          policy: TurnPolicy.live,
          steering: steering,
          fallbackModel: await models.fallbackFor(ticket.model),
          cacheDirectives: bootstrap.promptAssembler.cacheDirectives(
            prompt: prompt,
            model: ticket.model,
            sessionUuid: session.sessionUuid,
            kind: TurnKind.live,
          ),
          resumeTicket: ticket,
        );
      },
    );
    return RuntimeSendResult(
      status: started
          ? RuntimeSendStatus.started
          : RuntimeSendStatus.persistenceFailed,
    );
  }
}
