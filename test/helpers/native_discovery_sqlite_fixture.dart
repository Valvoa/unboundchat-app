// SPDX-License-Identifier: MIT
part of '../unit/services/agent/runtime/loop/native_discovery_sqlite_test.dart';

Map<String, Object?> _approvalBatchReply(
  int call, {
  required WorkspacePath source,
  required WorkspacePath deniedTarget,
}) => {
  'content': '',
  'complete': false,
  'tool_calls': [
    {
      'id': 'batch-$call',
      'name': 'tool_call',
      'arguments_json': jsonEncode({
        'calls': [
          if (call == 1)
            {
              'name': 'read_file',
              'arguments': {'path': source.display},
            },
          {
            'name': 'write_file',
            'arguments': {
              'path': call == 1 ? deniedTarget.display : '/chat/new.txt',
              'content': 'Controlled write',
            },
          },
        ],
      }),
    },
  ],
  'usage': {'input_tokens': 1, 'output_tokens': 1, 'cached_input_tokens': 0},
};

class _UnusedGateway extends Fake implements RuntimeCapabilityGateway {
  @override
  Future<void> recordSearchSourceUrls(
    RuntimeTurnScope turn,
    Iterable<String> urls,
  ) async {}

  @override
  AgentCapabilityDefinition? definition(String kernelName) => null;
  int calls = 0;
  final ids = <String>[];
  @override
  AgentPermissionDecision preview(
    RuntimeTurnScope turn,
    String name,
    Map<String, Object?> args,
  ) => AgentPermissionDecision.allow;
  @override
  Future<KernelInvocationResult> invoke(KernelInvocationRequest request) async {
    calls++;
    ids.add(request.toolCallId);
    return KernelInvocationResult(
      kernelName: request.kernelName,
      result: AgentCapabilityResult.ok({'written': true}),
      purity: AgentCapabilityPurity.sideEffecting,
      dispatched: true,
    );
  }
}

class _UnusedRegistry extends Fake implements ToolRegistry {}

class _UnusedService extends Fake implements AgentModelService {}

class _ObservedRegistry extends Fake implements ToolRegistry {
  final family = FileToolFamily();
  final errors = <Object>[];
  @override
  ToolAdapter? adapter(String id) {
    final actual = family.adapters[id];
    return actual == null ? null : _ObservedAdapter(actual, errors);
  }
}

class _ObservedAdapter implements ToolAdapter {
  _ObservedAdapter(this.actual, this.errors);
  final ToolAdapter actual;
  final List<Object> errors;
  @override
  String get adapterId => actual.adapterId;
  @override
  List<PlannedKernelInvocation>? preview(ToolInvocationContext ctx) =>
      actual.preview(ctx);
  @override
  Future<ToolExecutionOutcome> completeAfterRestart(
    ToolInvocationContext ctx, {
    required int pausedInvocationIndex,
    required KernelInvocationResult pausedResult,
    required List<Map<String, Object?>> earlierInvocationResults,
  }) => actual.completeAfterRestart(
    ctx,
    pausedInvocationIndex: pausedInvocationIndex,
    pausedResult: pausedResult,
    earlierInvocationResults: earlierInvocationResults,
  );
  @override
  Future<ToolExecutionOutcome> execute(ToolInvocationContext ctx) async {
    final out = await actual.execute(ctx);
    final stage = out.stageResultPersistence;
    return ToolExecutionOutcome(
      content: out.content,
      images: out.images,
      outcome: out.outcome,
      effect: out.effect,
      display: out.display,
      admissionFailure: out.admissionFailure,
      onResultConsumed: out.onResultConsumed,
      onResultPersisted: out.onResultPersisted,
      stageResultPersistence: stage == null
          ? null
          : (content, prior) async {
              try {
                return await stage(content, prior);
              } catch (error) {
                errors.add(error);
                rethrow;
              }
            },
    );
  }
}

class _Store extends DriftSessionStore {
  _Store(super.db);
  bool failOutcome = false;
  bool failPublic = false;
  @override
  Future<List<SessionMessage>> append(
    int id,
    List<SessionMessageDraft> drafts, {
    AgentSessionStatePatch Function(List<SessionMessage>)? statePatch,
  }) {
    if (failPublic && drafts.any((d) => d.role == SessionRole.tool)) {
      throw StateError('controlled public result persistence failure');
    }
    if (failOutcome &&
        drafts.any(
          (d) =>
              d.role == SessionRole.notice &&
              d.display.extra.containsKey('nativeDiscoveryEntryIndex'),
        )) {
      throw StateError('controlled outcome persistence failure');
    }
    return super.append(id, drafts, statePatch: statePatch);
  }
}

class _DeniedDiscoveryRpcSandbox implements AgentCodeRpcSandbox {
  final replies = <Map<String, Object?>>[];
  @override
  Future<CodeRunResult> run(CodeRunRequest request) =>
      throw UnimplementedError();
  @override
  Future<CodeRunResult> runWithRpc(
    CodeRunRequest request,
    CodeRpcHandler handler, {
    required bool Function() clockPaused,
  }) async {
    for (final name in ['tool_call', 'tool_search', 'tool_describe']) {
      replies.add(
        await handler(
          name,
          name == 'tool_call'
              ? {
                  'calls': [
                    {
                      'name': 'write_file',
                      'arguments': {'path': '/chat/wrong-door'},
                    },
                  ],
                }
              : {},
        ),
      );
    }
    return const CodeRunResult(
      ok: true,
      result: null,
      console: [],
      outputFiles: [],
      elapsedMs: 0,
      timedOut: false,
      stdout: 'Controlled RPC refusals observed.',
    );
  }
}

class _DeferredRegistry implements ToolRegistry {
  _DeferredRegistry(this.actual);
  final ToolRegistry actual;
  @override
  ToolAdapter? adapter(String id) => actual.adapter(id);
  @override
  ToolSurface restore(
    FrozenToolSurfaceManifest manifest, {
    Set<String>? dispatchWhitelist,
  }) => actual.restore(manifest, dispatchWhitelist: dispatchWhitelist);
  @override
  Future<ToolSurface> build(ToolSurfaceRequest r) => actual.build(
    ToolSurfaceRequest(
      kind: r.kind,
      conversationId: r.conversationId,
      projectId: r.projectId,
      model: r.model,
      modelProfile: r.modelProfile,
      privateChat: r.privateChat,
      memoryEnabled: r.memoryEnabled,
      userProfileEnabled: r.userProfileEnabled,
      grantedSshTargets: r.grantedSshTargets,
      activeSshTargetId: r.activeSshTargetId,
      mcpServers: r.mcpServers,
      connectorAccountsLinked: r.connectorAccountsLinked,
      linkedConnectorServices: r.linkedConnectorServices,
      platform: r.platform,
      parentManifest: r.parentManifest,
      dispatchWhitelist: r.dispatchWhitelist,
      advertisementPolicy: ToolAdvertisementPolicy.deferredNativeV1,
    ),
  );
}

AgentRuntimeFacadeImpl _deferredFacade(ResearchEvaluationHarness h) {
  final f = h.facade;
  final b = f.bootstrap;
  return AgentRuntimeFacadeImpl(
    browserCleanup: f.browserCleanup,
    sessions: f.sessions,
    runs: f.runs,
    messages: f.messages,
    conversations: f.conversations,
    attachments: f.attachments,
    files: f.files,
    loop: f.loop,
    gateway: f.gateway,
    contexts: f.contexts,
    models: f.models,
    barrier: f.barrier,
    settings: f.settings,
    chatSettings: f.chatSettings,
    consentCurrent: f.consentCurrent,
    budgetBlocked: f.budgetBlocked,
    privacyPolicy: f.privacyPolicy,
    localizations: f.localizations,
    bootstrap: TurnBootstrap(
      sessions: b.sessions,
      runs: b.runs,
      registry: _DeferredRegistry(b.registry),
      models: b.models,
      files: b.files,
      memory: b.memory,
      contexts: b.contexts,
      promptInputs: b.promptInputs,
      promptAssembler: b.promptAssembler,
      skills: b.skills,
      grantedSshTargets: b.grantedSshTargets,
      mcpServers: b.mcpServers,
      linkedConnectorServices: b.linkedConnectorServices,
    ),
  );
}

Future<void> _retireFacade(AgentRuntimeFacadeImpl facade) async {
  facade.dispose();
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (facade.hasActiveTurns) {
    if (DateTime.now().isAfter(deadline)) {
      throw StateError('deferred_facade_owner_not_retired');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

class _LocalDocumentation extends PublicUrlFetchTransport {
  int requests = 0;
  @override
  Future<PublicUrlFetchResponse> get(
    Uri uri, {
    Future<void>? cancellationSignal,
  }) async {
    requests++;
    return PublicUrlFetchResponse(
      uri: uri,
      statusCode: 200,
      headerReader: (name) =>
          name == HttpHeaders.contentTypeHeader ? 'text/html' : null,
      body: Stream.value(
        utf8.encode(
          '<html><body><main>Controlled documentation delivered after the second actual permission grant.</main></body></html>',
        ),
      ),
      close: () {},
    );
  }
}

class _SavedBatchModel extends EvaluationModelService {
  _SavedBatchModel({required super.reasoner, required super.runId});
  @override
  AiTransferClientAdmission? get consentAdmission => null;
}

Future<AgentPauseRecord> _actualPause(
  ResearchEvaluationHarness h,
  int chat, {
  String? otherDigest,
}) async {
  // Observe both the session's active run and the saved pause. Drift emits the
  // current snapshot on subscription, so saving before listening is safe too.
  final rows = await h.db
      .customSelect(
        'SELECT p.run_id FROM agent_permission_pauses p '
        'JOIN agent_sessions s ON s.active_turn_run_id = p.run_id '
        "WHERE s.kind = 'chat' AND s.conversation_id = ? "
        'AND p.payload_digest != ?',
        variables: [
          Variable.withInt(chat),
          Variable.withString(otherDigest ?? ''),
        ],
        readsFrom: {h.db.agentPermissionPauses, h.db.agentSessions},
      )
      .watch()
      .firstWhere((rows) => rows.isNotEmpty);
  final pause = await h.runs.pauses.get(rows.single.read<int>('run_id'));
  expect(pause, isNotNull);
  expect(pause!.payloadDigest, isNot(otherDigest));
  return pause;
}

// A frozen event clock still lets close's microtasks settle. Timer callbacks
// never run, so this catches a drain that would hang in fake-async tests.
class _FrozenTimer implements Timer {
  bool _active = true;
  @override
  void cancel() => _active = false;
  @override
  bool get isActive => _active;
  @override
  int get tick => 0;
}
