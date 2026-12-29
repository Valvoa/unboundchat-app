// SPDX-License-Identifier: MIT
import 'package:unboundchat/features/agent/domain/agent_chat_settings.dart';
// Pins the OpenRouter wire payload of a multi-round runtime v2 tool turn.
//
// Regression for a long tool turn: skill_view answered every blank or SKILL.md
// file_path with an error, so the model looped on it, and a later request was
// refused with HTTP 400 invalid_request. The same refusal happens when a
// history replays encrypted reasoning made by two upstreams, which OpenRouter
// mixes when it moves a turn between them. The turn runs through the real loop,
// tool round executor, dispatcher, skill tool, Drift session store, wire
// serializer, OpenRouterService request builder, SSE parser and response
// decoder; only the HTTP socket is scripted.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart' show TargetPlatform;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_skill_store_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/features/agent/domain/memory_store/memory_store.dart';
import 'package:unboundchat/features/agent/domain/runtime/runtime_settings.dart';
import 'package:unboundchat/features/agent/domain/runtime/session_message.dart';
import 'package:unboundchat/features/agent/domain/runtime/turn_event.dart';
import 'package:unboundchat/features/agent/domain/skills/skill_batch_planner.dart';
import 'package:unboundchat/features/agent/domain/skills/skill_model.dart';
import 'package:unboundchat/features/agent/domain/skills/skill_read_models.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/workspace/domain/workspace_file_store.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';
import 'package:unboundchat/services/agent/agent_run_lifecycle.dart';
import 'package:unboundchat/services/agent/runtime/contracts/capability_gateway.dart';
import 'package:unboundchat/services/agent/runtime/contracts/model_call.dart';
import 'package:unboundchat/services/agent/runtime/contracts/prompt_types.dart';
import 'package:unboundchat/services/agent/runtime/contracts/run_context_registry.dart';
import 'package:unboundchat/services/agent/runtime/contracts/tool_surface.dart';
import 'package:unboundchat/services/agent/runtime/contracts/turn_types.dart';
import 'package:unboundchat/services/agent/runtime/loop/loop_nudges.dart';
import 'package:unboundchat/services/agent/runtime/loop/model_call_runner.dart';
import 'package:unboundchat/services/agent/runtime/loop/steering_queue.dart';
import 'package:unboundchat/services/agent/runtime/loop/tool_dispatcher.dart';
import 'package:unboundchat/services/agent/runtime/loop/tool_round_executor.dart';
import 'package:unboundchat/services/agent/runtime/loop/turn_loop.dart';
import 'package:unboundchat/services/agent/runtime/session/drift_session_store.dart';
import 'package:unboundchat/services/agent/runtime/session/session_wire_serializer.dart';
import 'package:unboundchat/services/agent/runtime/skills/skill_tools.dart';
import 'package:unboundchat/services/agent/runtime/tools/tool_registry_impl.dart';
import 'package:unboundchat/services/agent/runtime/tools/tool_schema_catalog_adapter.dart';
import 'package:unboundchat/services/api/openrouter/openrouter_client.dart';
import 'package:unboundchat/services/api/streaming_chunk.dart';
import 'package:unboundchat/services/cost/cost_reservation_ledger.dart';

import '../../../../../helpers/test_database.dart';

const _model = UnifiedModel(
  id: 'openai/example-model',
  name: 'GPT',
  provider: ApiProviderType.openRouter,
  supportsTools: true,
);
const _format = 'openai-responses-v1';

/// One streamed model reply, shaped like OpenRouter's SSE for an OpenAI
/// reasoning model: the reasoning summary arrives as several fragments that
/// share `index` 0, the encrypted item arrives whole at `index` 1, and the
/// tool-call arguments arrive in pieces. Every chunk names the [upstream]
/// provider OpenRouter routed the call to, when given.
String _toolRound(int round, String arguments, {String? upstream = 'OpenAI'}) {
  final id = 'rs_$round';
  Map<String, Object?> reasoning(Map<String, Object?> detail) => {
    'id': 'gen-$round',
    'provider': ?upstream,
    'choices': [
      {
        'delta': {
          'role': 'assistant',
          'content': '',
          'reasoning_details': [detail],
        },
        'finish_reason': null,
      },
    ],
  };
  Map<String, Object?> summary(String text) => reasoning({
    'type': 'reasoning.summary',
    'summary': text,
    'id': id,
    'format': _format,
    'index': 0,
  });
  Map<String, Object?> call(Map<String, Object?> fragment) => {
    'id': 'gen-$round',
    'provider': ?upstream,
    'choices': [
      {
        'delta': {
          'tool_calls': [
            {'index': 0, ...fragment},
          ],
        },
        'finish_reason': null,
      },
    ],
  };
  final half = arguments.length ~/ 2;
  return _sse([
    summary('**Loading'),
    summary(' the weather skill** (round $round)'),
    summary('\n\nThe skill index lists weather.'),
    reasoning({
      'type': 'reasoning.encrypted',
      'data': 'gAAAAB-encrypted-$round',
      'id': id,
      'format': _format,
      'index': 1,
    }),
    call({
      'id': 'call_$round',
      'type': 'function',
      'function': {'name': 'skill_view', 'arguments': ''},
    }),
    call({
      'function': {'arguments': arguments.substring(0, half)},
    }),
    call({
      'function': {'arguments': arguments.substring(half)},
    }),
    {
      'id': 'gen-$round',
      'choices': [
        {'delta': <String, Object?>{}, 'finish_reason': 'tool_calls'},
      ],
    },
    {
      'id': 'gen-$round',
      'choices': <Object?>[],
      'usage': {'prompt_tokens': 12000, 'completion_tokens': 40},
    },
  ]);
}

String _answer(String text) => _sse([
  {
    'id': 'gen-final',
    'choices': [
      {
        'delta': {'role': 'assistant', 'content': text},
        'finish_reason': 'stop',
      },
    ],
  },
]);

/// OpenRouter's in-stream upstream rate limit: HTTP 200, then one frame with
/// empty `choices` and an `error`.
/// [textBefore] streams answer text ahead of it.
String _rateLimitedStream({String? textBefore}) => _sse([
  if (textBefore != null)
    {
      'id': 'gen-limited',
      'provider': 'Azure',
      'choices': [
        {
          'delta': {'role': 'assistant', 'content': textBefore},
          'finish_reason': null,
        },
      ],
    },
  {
    'id': 'gen-limited',
    'object': 'chat.completion.chunk',
    'model': 'openai/example-model',
    'provider': 'Azure',
    'choices': <Object?>[],
    'error': {
      'code': 429,
      'message':
          'openai/example-model is temporarily rate-limited upstream. Please '
          'retry shortly, or add your own key to accumulate your rate '
          'limits: https://openrouter.ai/settings/integrations',
      'metadata': {'error_type': 'rate_limit_exceeded'},
    },
  },
]);

String _sse(List<Map<String, Object?>> events) =>
    '${events.map((event) => 'data: ${jsonEncode(event)}\n\n').join()}'
    'data: [DONE]\n\n';

/// The item list a non-streaming response returns for [round].
List<Map<String, Object?>> _wholeReasoning(int round) => [
  {
    'type': 'reasoning.summary',
    'summary':
        '**Loading the weather skill** (round $round)\n\n'
        'The skill index lists weather.',
    'id': 'rs_$round',
    'format': _format,
    'index': 0,
  },
  {
    'type': 'reasoning.encrypted',
    'data': 'gAAAAB-encrypted-$round',
    'id': 'rs_$round',
    'format': _format,
    'index': 1,
  },
];

/// OpenRouter's verbatim refusal of a history mixing encrypted reasoning
/// from two upstreams.
const _mixedUpstreamRefusal =
    '{"error":{"message":"Your request contains encrypted reasoning or '
    'compaction content from multiple providers. No single provider can '
    'decrypt the mixed history. Start a new conversation without the '
    'encrypted items.","code":400,"metadata":{"distinct_provider_slugs":'
    '"openai,azure","routing_funnel":[{"step":"Initial Endpoints",'
    '"endpoint_count":6}],"failed_routing_step":"Filter by Encrypted '
    'Payload Endpoint"}}}';

/// No network: the connection cannot be opened.
class _Offline {
  const _Offline();
}

/// A 200 stream that delivers [before] and then fails with [error].
class _DroppedStream {
  const _DroppedStream(this.before, this.error);
  final String before;
  final Object error;
}

/// Plays [replies] in order: a String is a 200 SSE body, a record an HTTP
/// error with its JSON body.
class _ScriptedOpenRouter implements HttpClientAdapter {
  _ScriptedOpenRouter(this.replies);
  final List<Object> replies;
  final bodies = <Map<String, dynamic>>[];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final bytes = <int>[];
    await for (final chunk in requestStream!) {
      bytes.addAll(chunk);
    }
    bodies.add(jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>);
    final reply = replies[bodies.length - 1];
    if (reply is _Offline) {
      throw DioException(
        requestOptions: options,
        type: DioExceptionType.connectionError,
        error: const SocketException('Failed host lookup: openrouter.ai'),
      );
    }
    if (reply case _DroppedStream(:final before, :final error)) {
      Stream<Uint8List> cut() async* {
        yield Uint8List.fromList(utf8.encode(before));
        throw error;
      }

      return ResponseBody(
        cut(),
        200,
        headers: {
          Headers.contentTypeHeader: ['text/event-stream'],
        },
      );
    }
    if (reply case (final int status, final String body)) {
      return ResponseBody.fromString(
        body,
        status,
        headers: {
          Headers.contentTypeHeader: ['application/json'],
        },
      );
    }
    return ResponseBody.fromString(
      reply as String,
      200,
      headers: {
        Headers.contentTypeHeader: ['text/event-stream'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

class _Resolver extends Fake implements AgentModelResolver {
  @override
  ModelCapabilityProfile profileFor(UnifiedModel model) =>
      ModelCapabilityProfile(
        supportsTools: model.supportsTools,
        supportsServerWebSearch: false,
        supportsVision: model.supportsVision,
        replayKind: ProviderReplayKind.openRouterReasoningDetails,
        contextLength: 400000,
        cacheRoute: PromptCacheRoute.implicitPrefix,
      );
  _Resolver(this.service);
  final AgentModelService service;
  @override
  Future<AgentModelService?> serviceFor(UnifiedModel model) async => service;
}

/// One cost settlement the runner handed to the gateway.
typedef _Settlement = ({String? generationId, String? hold, bool failed});

class _SkillGateway extends Fake implements RuntimeCapabilityGateway {
  @override
  Future<void> recordSearchSourceUrls(
    RuntimeTurnScope turn,
    Iterable<String> urls,
  ) async {}

  _SkillGateway(this.skills, this.contexts, this.identity, this.settlements);
  final SkillRepository skills;
  final RuntimeRunContextRegistry contexts;
  final LocalDataIdentity identity;
  final List<_Settlement> settlements;
  final toolRuns = <String>[];
  var _holds = 0;

  @override
  Future<KernelInvocationResult> invoke(KernelInvocationRequest request) async {
    toolRuns.add(request.kernelName);
    final result =
        await RuntimeSkillCapability(
          request.kernelName,
          skills,
          contexts,
        ).execute(
          AgentCapabilityCall(
            run: request.turn.run,
            name: request.kernelName,
            arguments: request.arguments,
            executionScope: null,
          ),
        );
    return KernelInvocationResult(
      kernelName: request.kernelName,
      result: result,
      purity: AgentCapabilityPurity.pureRead,
      dispatched: true,
    );
  }

  @override
  AgentPermissionDecision preview(
    RuntimeTurnScope turn,
    String name,
    Map<String, Object?> args,
  ) => AgentPermissionDecision.allow;

  @override
  AgentCapabilityDefinition? definition(String name) =>
      AgentCapabilityDefinition(
        name: name,
        description: '',
        parameters: const {},
        requiredPermissionCategory: AgentPermissionCategory.memoryRead,
        purity: AgentCapabilityPurity.pureRead,
        costClass: AgentCapabilityCostClass.cheap,
      );

  @override
  Future<GenerationAdmissionReservation?> admitPaidModelCall(
    RuntimeTurnScope turn,
    UnifiedModel model,
  ) async => GenerationAdmissionReservation(
    identity: identity,
    reservationId: 'hold-${++_holds}',
    release: () {},
  );

  @override
  Future<void> recordModelCallUsage(
    RuntimeTurnScope turn, {
    required UnifiedModel model,
    String? generationId,
    TokenUsage? usage,
    GenerationAdmissionReservation? admission,
    Object? failure,
  }) async => settlements.add((
    generationId: generationId,
    hold: admission?.reservationId,
    failed: failure != null,
  ));
}

class _NoMedia implements SessionMediaResolver {
  @override
  Future<ImageAttachment?> image(SessionImagePart part) async => null;
}

/// Serializes exactly as the facade context does; compression is scripted.
class _WireContext implements TurnLoopContext {
  _WireContext({this.compressAt});
  final int? compressAt;
  var compressCalls = 0;

  @override
  Future<List<ChatMessage>> serialize(
    TurnRequest request,
    List<SessionMessage> active,
    UnifiedModel model,
  ) => SessionWireSerializer(media: _NoMedia()).toChatMessages(
    systemPrompt: request.prompt.systemPrompt,
    active: active,
    ephemeralPrefix: request.ephemeralPrefix,
    model: model,
    attachmentsAsText: false,
    supportsTools: model.supportsTools,
  );

  @override
  Future<bool> maybeCompress(
    TurnRequest request, {
    required bool forced,
    required UnifiedModel model,
  }) async => ++compressCalls == compressAt;
}

class _Files extends Fake implements WorkspaceFileStore {}

class _Texts extends Fake implements HermesPromptTexts {
  @override
  String visualAnswersGuidance(VisualsLevel level) => '';
}

class _Turn {
  _Turn(
    this.db,
    this.replies, {
    int? compressAt,
    this.fallback,
    this.stalledNotice = stalledToolCallNoticeEnglish,
  }) : adapter = _ScriptedOpenRouter(replies),
       context = _WireContext(compressAt: compressAt);
  final AppDatabase db;
  final String Function(String tools) stalledNotice;
  final List<Object> replies;
  final UnifiedModel? fallback;
  final _ScriptedOpenRouter adapter;
  final _WireContext context;
  final retryDelays = <Duration>[];
  final events = <TurnEvent>[];
  final settlements = <_Settlement>[];
  late _SkillGateway gateway;
  late DriftSessionStore sessions;

  List<ModelCallStarted> get modelCalls =>
      events.whereType<ModelCallStarted>().toList();

  Future<TurnOutcome> run() async {
    final conversationId = await db
        .into(db.conversations)
        .insert(ConversationsCompanion.insert(title: 'Weather'));
    sessions = DriftSessionStore(db);
    final session = await sessions.openChatSession(conversationId);
    final run = await AgentRunRepository(db).createRun(
      query: 'weather',
      title: 'Weather',
      conversationId: conversationId,
      runType: 'agent_v2',
    );
    final skills = DriftSkillRepository(db);
    await skills.syncBundled({
      'weather': SkillPackage.fromSkillMd(
        File(
          'assets/agent_skills/research/weather/SKILL.md',
        ).readAsStringSync(),
        category: 'research',
        provenance: SkillProvenance.bundled,
      ),
    });
    final registry = RuntimeToolRegistry(
      schemas: const HermesToolSchemaCatalog(),
      families: const [RuntimeSkillToolFamily()],
    );
    final surface = await registry.build(
      ToolSurfaceRequest(
        kind: TurnKind.live,
        conversationId: conversationId,
        projectId: null,
        model: _model,
        modelProfile: const ModelCapabilityProfile(
          supportsTools: true,
          supportsServerWebSearch: false,
          supportsVision: false,
          replayKind: ProviderReplayKind.none,
          contextLength: 400000,
          cacheRoute: PromptCacheRoute.implicitPrefix,
        ),
        privateChat: false,
        memoryEnabled: false,
        userProfileEnabled: false,
        grantedSshTargets: const [],
        mcpServers: const [],
        connectorAccountsLinked: false,
        platform: TargetPlatform.android,
      ),
    );
    final contexts = InMemoryRuntimeRunContextRegistry();
    final ledger = SkillReadLedger();
    final scope = RuntimeTurnScope(
      run: run,
      session: (await sessions.getSession(session.id))!,
      kind: TurnKind.live,
      model: _model,
      workspace: WorkspaceScopeBinding(conversationId: conversationId),
      token: AgentRunCancellationToken(runId: run.id, syncId: run.syncId!),
      surface: surface,
      skillLedger: ledger,
      skillViews: SkillReadSession(ledger),
      memoryApplier: MemoryBatchApplier(),
      trustedUrlFetchHosts: const {},
      attended: true,
      skillActor: SkillActor.foregroundAgent,
      userRequestedSkillEdit: false,
      privateChat: false,
      projectId: null,
      settings: const AgentRuntimeSettings(),
    );
    contexts.bind(run.id, scope);
    final gateway = _SkillGateway(
      skills,
      contexts,
      db.localDataIdentity,
      settlements,
    );
    this.gateway = gateway;
    final dio = Dio()..httpClientAdapter = adapter;
    final loop = TurnLoopImpl(
      store: sessions,
      models: _Resolver(
        OpenRouterService(
          apiKey: 'synthetic',
          dio: dio,
          retryDelay: (_) async {},
        ),
      ),
      gateway: gateway,
      rounds: ToolRoundExecutor(
        store: sessions,
        dispatcher: RuntimeToolDispatcherImpl(
          registry: registry,
          gateway: gateway,
          store: sessions,
          files: _Files(),
        ),
      ),
      context: context,
      texts: _Texts(),
      retryDelay: (delay) async => retryDelays.add(delay),
      stalledToolCallNotice: stalledNotice,
    );
    final handle = loop.start(
      TurnRequest(
        scope: scope,
        prompt: FrozenPrompt(
          systemPrompt: 'system',
          stableChars: 6,
          toolSchemas: surface.functionSchemas,
          surface: surface.toManifest(),
          inputsFingerprint: 'weather',
          modelKey: _model.uniqueKey,
          frozenAt: DateTime.utc(2026),
        ),
        newInput: const [
          SessionMessageDraft(
            role: SessionRole.user,
            kind: SessionMessageKind.normal,
            content: [
              SessionTextPart('Покажи прогноз погоды в Осло на неделю'),
            ],
          ),
        ],
        policy: TurnPolicy.live,
        fallbackModel: fallback,
        steering: SteeringQueueImpl(),
        cacheDirectives: const PromptCacheDirectives(
          ttl: PromptCacheTtl.oneHour,
        ),
      ),
    );
    handle.events.listen(events.add);
    return handle.outcome;
  }
}

List<Map<String, dynamic>> _messages(Map<String, dynamic> body) =>
    (body['messages'] as List).cast<Map<String, dynamic>>();

// Guardrail notices follow the JSON result on later lines.
Map<String, dynamic> _toolResult(Map<String, dynamic> message) =>
    jsonDecode((message['content'] as String).split('\n').first)
        as Map<String, dynamic>;

// SSE text for events that stream but never finish (the connection drops).
String _open(List<Map<String, Object?>> events) =>
    events.map((event) => 'data: ${jsonEncode(event)}\n\n').join();

Map<String, Object?> _text(String id, String text) => {
  'id': id,
  'choices': [
    {
      'delta': {'role': 'assistant', 'content': text},
      'finish_reason': null,
    },
  ],
};

Map<String, Object?> _toolStart(String id, String name) => {
  'id': id,
  'choices': [
    {
      'delta': {
        'tool_calls': [
          {
            'index': 0,
            'id': 'call_$id',
            'type': 'function',
            'function': {'name': name, 'arguments': '{"name":"wea'},
          },
        ],
      },
      'finish_reason': null,
    },
  ],
};

List<Map<String, dynamic>> _toolRows(Map<String, dynamic> body) => [
  for (final message in _messages(body))
    if (message['role'] == 'tool') message,
];

void main() {
  late AppDatabase db;
  setUp(() => db = createTestDatabase());
  tearDown(() => db.close());

  test(
    'three skill_view rounds replay whole reasoning items and paired '
    'calls, and each file_path shape a model may send gets an answer',
    () async {
      final turn = _Turn(db, [
        _toolRound(1, '{"name":"weather","file_path":""}'),
        _toolRound(2, '{"name":"weather","file_path":"SKILL.md"}'),
        _toolRound(3, '{"name":"weather","file_path":"references/harbor.md"}'),
        _answer('Прогноз для Осло на неделю: ...'),
      ]);
      final outcome = await turn.run();
      expect(outcome.reason, TurnStopReason.completed);
      expect(outcome.finalText, 'Прогноз для Осло на неделю: ...');
      expect(turn.adapter.bodies, hasLength(4));

      final last = turn.adapter.bodies.last;
      expect(last['model'], '${_model.id}:exacto');
      expect(last['stream'], isTrue);
      // OpenAI routes cache implicitly; explicit markers are Anthropic/Gemini.
      expect(jsonEncode(last), isNot(contains('cache_control')));
      final messages = _messages(last);
      final conversation = messages
          .where((message) => message['role'] != 'system')
          .toList();
      expect(conversation.map((message) => message['role']), [
        'user',
        'assistant',
        'tool',
        'assistant',
        'tool',
        'assistant',
        'tool',
      ]);
      final assistants = conversation
          .where((message) => message['role'] == 'assistant')
          .toList();
      for (var round = 1; round <= 3; round++) {
        final assistant = assistants[round - 1];
        // Content is omitted, not empty, beside tool_calls.
        expect(assistant.containsKey('content'), isFalse);
        expect(
          assistant['reasoning_details'],
          _wholeReasoning(round),
          reason:
              'round $round must replay the items the model produced, one per '
              'index, not one per streamed fragment',
        );
        expect(assistant['tool_calls'], [
          {
            'id': 'call_$round',
            'type': 'function',
            'function': {
              'name': 'skill_view',
              'arguments': jsonEncode(
                jsonDecode(
                  [
                    '{"file_path":"","name":"weather"}',
                    '{"file_path":"SKILL.md","name":"weather"}',
                    '{"file_path":"references/harbor.md","name":"weather"}',
                  ][round - 1],
                ),
              ),
            },
          },
        ]);
        final result = conversation[conversation.indexOf(assistant) + 1];
        expect(result['tool_call_id'], 'call_$round');
      }
      // Every earlier request is a strict prefix of the next one.
      for (var i = 1; i < turn.adapter.bodies.length; i++) {
        final before = _messages(turn.adapter.bodies[i - 1]);
        expect(_messages(turn.adapter.bodies[i]).take(before.length), before);
      }

      final results = conversation
          .where((message) => message['role'] == 'tool')
          .map(_toolResult)
          .toList();
      // file_path "" is "no file" (Hermes `if file_path:`): SKILL.md itself.
      expect(results[0]['success'], isTrue);
      expect(results[0]['name'], 'weather');
      expect(results[0]['content'], contains('## Procedure'));
      expect(results[0]['content'], contains('web_extract'));
      // An explicit SKILL.md path reads the main file too.
      expect(results[1]['success'], isTrue);
      expect(results[1]['file'], 'SKILL.md');
      expect(results[1]['content'], contains('## Procedure'));
      // A file the skill does not have says there are none to look for.
      expect(results[2]['success'], isFalse);
      expect(results[2]['available_files'], isEmpty);
      expect(results[2]['hint'], contains('has no linked files'));
    },
  );

  test('reasoning from an earlier upstream is left out, never mixed', () async {
    final turn = _Turn(db, [
      _toolRound(1, '{"name":"weather"}'),
      _toolRound(2, '{"name":"weather","file_path":"references/a.md"}'),
      // OpenRouter moved the turn from OpenAI to Azure.
      _toolRound(
        3,
        '{"name":"weather","file_path":"references/b.md"}',
        upstream: 'Azure',
      ),
      _answer('done'),
    ]);
    expect((await turn.run()).reason, TurnStopReason.completed);
    List<Object?> replayed(Map<String, dynamic> body) => [
      for (final message in _messages(body))
        if (message['role'] == 'assistant') message['reasoning_details'],
    ];
    expect(replayed(turn.adapter.bodies[2]), [
      _wholeReasoning(1),
      _wholeReasoning(2),
    ]);
    expect(replayed(turn.adapter.bodies[3]), [null, null, _wholeReasoning(3)]);
  });

  test('a refused replay is stripped once and the call retried', () async {
    // Untagged rows (saved before the upstream tag existed) cannot be
    // filtered ahead of time; the provider's refusal is the signal.
    final turn = _Turn(db, [
      _toolRound(1, '{"name":"weather"}', upstream: null),
      (400, _mixedUpstreamRefusal),
      _toolRound(
        2,
        '{"name":"weather","file_path":"references/a.md"}',
        upstream: null,
      ),
      _answer('done'),
    ]);
    final outcome = await turn.run();
    expect(outcome.reason, TurnStopReason.completed);
    expect(outcome.finalText, 'done');
    final bodies = turn.adapter.bodies;
    expect(bodies, hasLength(4));
    List<Object?> replayed(Map<String, dynamic> body) => [
      for (final message in _messages(body))
        if (message['role'] == 'assistant') message['reasoning_details'],
    ];
    expect(replayed(bodies[1]), [_wholeReasoning(1)]);
    // The retry is the refused request minus its reasoning, nothing else.
    expect(replayed(bodies[2]), [null]);
    expect(
      _messages(bodies[2]),
      _messages(
        bodies[1],
      ).map((message) => {...message}..remove('reasoning_details')).toList(),
    );
    // Later calls keep the refused rows stripped but replay new reasoning.
    expect(replayed(bodies[3]), [null, _wholeReasoning(2)]);
  });

  test('an in-stream rate limit before any output is retried', () async {
    final turn = _Turn(db, [_rateLimitedStream(), _answer('done')]);
    final outcome = await turn.run();
    expect(outcome.reason, TurnStopReason.completed);
    expect(outcome.finalText, 'done');
    expect(turn.modelCalls.map((call) => (call.modelId, call.attempt)), [
      (_model.id, 1),
      (_model.id, 2),
    ]);
    expect(turn.retryDelays, hasLength(1));
    expect(turn.retryDelays.single, greaterThan(Duration.zero));
    expect(turn.adapter.bodies, hasLength(2));
    expect(turn.adapter.bodies[1], turn.adapter.bodies[0]);
  });

  test('in-stream rate limits on every attempt fall back to the fallback '
      'model', () async {
    const fallback = UnifiedModel(
      id: 'openai/gpt-6-luna',
      name: 'Luna',
      provider: ApiProviderType.openRouter,
      supportsTools: true,
    );
    final turn = _Turn(db, [
      _rateLimitedStream(),
      _rateLimitedStream(),
      _rateLimitedStream(),
      _answer('from the fallback'),
    ], fallback: fallback);
    final outcome = await turn.run();
    expect(outcome.reason, TurnStopReason.completed);
    expect(outcome.finalText, 'from the fallback');
    expect(turn.modelCalls.map((call) => (call.modelId, call.attempt)), [
      (_model.id, 1),
      (_model.id, 2),
      (_model.id, 3),
      (fallback.id, 1),
    ]);
    expect(turn.modelCalls.last.isFallback, isTrue);
    expect(turn.retryDelays, hasLength(2));
    expect(turn.adapter.bodies.map((body) => body['model']), [
      '${_model.id}:exacto',
      '${_model.id}:exacto',
      '${_model.id}:exacto',
      '${fallback.id}:exacto',
    ]);
  });

  // Hermes: any error after delivered text returns the partial stub, and the
  // loop continues it (never a silent re-send of the same request).
  test('a provider error after answer text keeps the text and continues '
      'it', () async {
    final turn = _Turn(db, [
      _rateLimitedStream(textBefore: 'Прогноз: '),
      _answer('солнечно.'),
    ]);
    final outcome = await turn.run();
    expect(outcome.reason, TurnStopReason.completed);
    expect(outcome.finalText, 'Прогноз: солнечно.');
    expect(turn.retryDelays, isEmpty);
    final second = _messages(turn.adapter.bodies[1]);
    expect(second[second.length - 2], {
      'role': 'assistant',
      'content': 'Прогноз: ',
    });
    expect(second.last, {
      'role': 'user',
      'content': lengthContinuationNetworkStub,
    });
    expect(turn.settlements.map((s) => s.failed), [true, false]);
  });

  // Hermes connection-loss parity (agent/chat_completion_helpers.py stream
  // worker, agent/conversation_loop.py retry and truncation paths).
  group('connection lost mid-run', () {
    const lost = <(String, Object)>[
      ('network_error', HttpException('Connection closed')),
      ('stream_error', FormatException('broken frame')),
    ];
    final timeout = DioException(
      requestOptions: RequestOptions(path: '/chat/completions'),
      type: DioExceptionType.receiveTimeout,
    );

    for (final (name, error) in [...lost, ('timeout', timeout as Object)]) {
      test(
        'a $name before any text is re-sent at once and the turn completes',
        () async {
          final turn = _Turn(db, [
            _DroppedStream(_open([_text('gen-a', '')]), error),
            _answer('Прогноз готов.'),
          ]);
          final outcome = await turn.run();
          expect(outcome.reason, TurnStopReason.completed);
          expect(outcome.finalText, 'Прогноз готов.');
          // Hermes re-sends a lost stream at once on a fresh connection.
          expect(turn.modelCalls.map((call) => call.attempt), [1, 1]);
          expect(turn.retryDelays, isEmpty);
          expect(turn.adapter.bodies[1], turn.adapter.bodies[0]);
          // Each attempt settles its own hold; the dropped one stays a
          // failed, identified generation for later lookup, never zeroed.
          expect(turn.settlements, [
            (generationId: 'gen-a', hold: 'hold-1', failed: true),
            (generationId: 'gen-final', hold: 'hold-2', failed: false),
          ]);
        },
      );

      test('a $name after text keeps the text and continues it', () async {
        final turn = _Turn(db, [
          _DroppedStream(_open([_text('gen-a', 'Прогноз для Осло:')]), error),
          _answer(' всю неделю солнечно.'),
        ]);
        final outcome = await turn.run();
        expect(outcome.reason, TurnStopReason.completed);
        // Hermes `_join_truncated_parts(truncated_response_parts + [final])`.
        expect(outcome.finalText, 'Прогноз для Осло: всю неделю солнечно.');
        expect(turn.retryDelays, isEmpty);
        final second = _messages(turn.adapter.bodies[1]);
        expect(second[second.length - 2], {
          'role': 'assistant',
          'content': 'Прогноз для Осло:',
        });
        expect(second.last, {
          'role': 'user',
          'content': lengthContinuationNetworkStub,
        });
        expect(turn.settlements.map((s) => (s.generationId, s.failed)), [
          ('gen-a', true),
          ('gen-final', false),
        ]);
      });
    }

    test('the stalled tool-call warning is Hermes\' text in English', () {
      expect(
        AppLocalizationsEn().agentRuntimeStreamStalledToolCall('skill_view'),
        stalledToolCallNoticeEnglish('skill_view'),
      );
      expect(formatDroppedToolNames(['a', 'b', 'c', 'd', 'e']), 'a, b, c, +2');
    });

    test('glued fragments are joined with a newline, as Hermes does', () async {
      final turn = _Turn(db, [
        _DroppedStream(
          _open([_text('gen-a', 'Средняя температура')]),
          const HttpException('Connection reset by peer'),
        ),
        _answer('+25 °C.'),
      ]);
      expect((await turn.run()).finalText, 'Средняя температура\n+25 °C.');
    });

    test('a drop mid tool-call after text preserves output and explicitly '
        'continues before running the completed call', () async {
      final turn = _Turn(db, [
        _DroppedStream(
          _open([
            _text('gen-a', 'Загружаю навык.'),
            _toolStart('gen-a', 'skill_view'),
          ]),
          const HttpException('Connection closed'),
        ),
        _toolRound(1, '{"name":"weather"}'),
        _answer('done'),
      ]);
      final outcome = await turn.run();
      expect(outcome.reason, TurnStopReason.completed);
      expect(turn.retryDelays, isEmpty);
      expect(turn.adapter.bodies[1], isNot(turn.adapter.bodies[0]));
      expect(
        _messages(turn.adapter.bodies[1]).last['content'],
        lengthContinuationDroppedTools(['skill_view']),
      );
      expect(turn.gateway.toolRuns, ['v2_skill_view']);
      expect(_toolRows(turn.adapter.bodies.last), hasLength(1));
      expect(turn.settlements.take(2).map((s) => s.failed), [true, false]);
    });

    test(
      'a drop mid tool-call never runs the call and asks for smaller calls',
      () async {
        final dropped = _DroppedStream(
          _open([
            _text('gen-a', 'Загружаю навык.'),
            _toolStart('gen-a', 'skill_view'),
          ]),
          const HttpException('Connection closed'),
        );
        final turn = _Turn(db, [
          dropped,
          _answer(' Готово.'),
        ], stalledNotice: (tools) => '⚠ STALLED[$tools]');
        final outcome = await turn.run();
        expect(outcome.reason, TurnStopReason.completed);
        // Hermes: the warning joins the partial text, then the continuation.
        expect(
          outcome.finalText,
          'Загружаю навык.\n\n⚠ STALLED[skill_view] Готово.',
        );
        expect(
          turn.events.whereType<AssistantTextDelta>().map((e) => e.delta),
          contains('\n\n⚠ STALLED[skill_view]'),
        );
        expect(turn.gateway.toolRuns, isEmpty);
        // The partial generation is retained; only its explicit continuation runs.
        expect(turn.retryDelays, isEmpty);
        final last = _messages(turn.adapter.bodies.last);
        expect(last.where((message) => message['tool_calls'] != null), isEmpty);
        expect(
          last.last['content'],
          lengthContinuationDroppedTools(['skill_view']),
        );
        expect(turn.settlements.map((s) => s.failed), [true, false]);
        expect(turn.settlements.map((s) => s.hold).toSet(), hasLength(2));
      },
    );

    test('a drop mid tool-call before any text is re-sent at once', () async {
      final turn = _Turn(db, [
        _DroppedStream(
          _open([_toolStart('gen-a', 'skill_view')]),
          const HttpException('Connection closed'),
        ),
        _answer('done'),
      ]);
      final outcome = await turn.run();
      expect(outcome.reason, TurnStopReason.completed);
      expect(turn.retryDelays, isEmpty);
      expect(turn.gateway.toolRuns, isEmpty);
    });

    test(
      'two immediate resends share the budget with the backoff attempt',
      () async {
        final drop = _DroppedStream(
          _open([_text('gen-a', '')]),
          const HttpException('Connection closed'),
        );
        final turn = _Turn(db, [drop, drop, drop, _answer('done')]);
        final outcome = await turn.run();
        expect(outcome.reason, TurnStopReason.completed);
        expect(turn.modelCalls.map((call) => call.attempt), [1, 1, 1, 2]);
        expect(turn.retryDelays, hasLength(1));
        expect(
          turn.retryDelays.single.inMilliseconds,
          inInclusiveRange(8000, 12000),
        );
        expect(turn.settlements.map((s) => s.hold).toSet(), hasLength(4));
        expect(turn.settlements.map((s) => s.failed), [
          true,
          true,
          true,
          false,
        ]);
      },
    );

    test('a long outage retries three times with Hermes backoff, then fails '
        'the turn as modelFailed', () async {
      // Provider retries are disabled when the runner owns admission.
      final turn = _Turn(db, [for (var i = 0; i < 12; i++) const _Offline()]);
      final outcome = await turn.run();
      expect(outcome.reason, TurnStopReason.modelFailed);
      expect(outcome.errorCode, AppErrorCode.providerNetworkError);
      expect(turn.modelCalls.map((call) => call.attempt), [1, 2, 3]);
      expect(turn.adapter.bodies, hasLength(3));
      // jittered_backoff(n, base_delay=2, max_delay=60): 2–3 s, then 4–6 s.
      expect(turn.retryDelays, hasLength(2));
      expect(turn.retryDelays[0].inMilliseconds, inInclusiveRange(2000, 3000));
      expect(turn.retryDelays[1].inMilliseconds, inInclusiveRange(4000, 6000));
      expect(turn.settlements.map((s) => s.failed), [true, true, true]);
      expect(turn.settlements.map((s) => s.hold).toSet(), hasLength(3));
    });

    test('a long outage falls back to the fallback model first', () async {
      const fallback = UnifiedModel(
        id: 'openai/gpt-6-luna',
        name: 'Luna',
        provider: ApiProviderType.openRouter,
        supportsTools: true,
      );
      final turn = _Turn(db, [
        for (var i = 0; i < 3; i++) const _Offline(),
        _answer('from the fallback'),
      ], fallback: fallback);
      final outcome = await turn.run();
      expect(outcome.reason, TurnStopReason.completed);
      expect(turn.modelCalls.last.modelId, fallback.id);
      expect(turn.modelCalls.last.isFallback, isTrue);
    });
  });

  test('only a 400 about replayed reasoning counts as a replay refusal', () {
    OpenRouterException error(String message, {int status = 400}) =>
        OpenRouterException(message, rawMessage: message, statusCode: status);
    for (final refusal in [
      'Your request contains encrypted reasoning or compaction content from '
          'multiple providers.',
      'Your request contains encrypted reasoning or compaction content that '
          'can only be processed by the provider that created it (openai)',
      'messages.1.content.0: Invalid `signature` in `thinking` block',
      '`thinking` or `redacted_thinking` blocks in the latest assistant '
          'message cannot be modified.',
    ]) {
      expect(ModelCallRunner.isReplayRejection(error(refusal)), isTrue);
    }
    expect(
      ModelCallRunner.isReplayRejection(
        error('encrypted reasoning', status: 500),
      ),
      isFalse,
    );
    expect(
      ModelCallRunner.isReplayRejection(error('Invalid tool schema')),
      isFalse,
    );
  });

  test(
    'context compression makes skill_view serve full content again',
    () async {
      const view = '{"name":"weather"}';
      // A different call in between keeps the identical-call stub out of it.
      const other = '{"name":"weather","file_path":"references/none.md"}';
      Future<List<Map<String, dynamic>>> results({int? compressAt}) async {
        final turn = _Turn(db, [
          _toolRound(1, view),
          _toolRound(2, other),
          _toolRound(3, view),
          _answer('done'),
        ], compressAt: compressAt);
        expect((await turn.run()).reason, TurnStopReason.completed);
        return _messages(turn.adapter.bodies.last)
            .where((message) => message['role'] == 'tool')
            .map(_toolResult)
            .toList();
      }

      final plain = await results();
      expect(plain[0]['content'], contains('## Procedure'));
      expect(plain[2]['status'], 'unchanged');
      expect(plain[2]['content_returned'], isFalse);

      // maybeCompress call 2 is the check right after the first tool round.
      final compressed = await results(compressAt: 2);
      expect(compressed[0]['content'], contains('## Procedure'));
      expect(compressed[2]['status'], isNull);
      expect(compressed[2]['content'], contains('## Procedure'));
    },
  );
}
