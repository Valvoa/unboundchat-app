// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/domain/runtime/session_message.dart';
import 'package:unboundchat/features/agent/domain/runtime/turn_event.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/services/agent/runtime/compression/context_compressor.dart';
import 'package:unboundchat/services/agent/runtime/contracts/model_call.dart';
import 'package:unboundchat/services/agent/runtime/contracts/turn_types.dart';
import 'package:unboundchat/services/agent/runtime/facade/turn_loop_context.dart';
import 'package:unboundchat/services/agent/runtime/loop/steering_queue.dart';
import 'package:unboundchat/services/agent/runtime/loop/tool_dispatcher.dart';
import 'package:unboundchat/services/agent/runtime/loop/tool_round_executor.dart';
import 'package:unboundchat/services/agent/runtime/loop/turn_loop.dart';
import 'package:unboundchat/services/agent/runtime/provider/plain_model_services.dart';
import 'package:unboundchat/services/api/openai_service.dart';
import 'package:unboundchat/services/api/openrouter/openrouter_client.dart'
    show AgentModelService;

import '../learning/learning_rig.dart';

class _Resolver extends Fake implements AgentModelResolver {
  _Resolver(this.service);
  final AgentModelService service;
  @override
  Future<AgentModelService?> serviceFor(UnifiedModel model) async => service;
  @override
  Future<UnifiedModel?> fallbackFor(UnifiedModel model) async => null;
  @override
  ModelCapabilityProfile profileFor(UnifiedModel model) =>
      const ModelCapabilityProfile(
        supportsTools: false,
        supportsServerWebSearch: false,
        supportsVision: false,
        replayKind: ProviderReplayKind.none,
        contextLength: 24000,
        maxOutputTokens: 2000,
        cacheRoute: PromptCacheRoute.none,
      );
}

class _CompressionAdapter implements HttpClientAdapter {
  _CompressionAdapter({required this.refuseSummary});
  final bool refuseSummary;
  final summaryEntered = Completer<void>();
  final releaseSummary = Completer<void>();
  final bodies = <Map<String, dynamic>>[];
  bool summaryPhase = true;
  int summaryRequests = 0;
  int mainRequests = 0;
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final body = Map<String, dynamic>.from(options.data as Map);
    bodies.add(body);
    if (summaryPhase) {
      summaryRequests++;
      if (!summaryEntered.isCompleted) {
        summaryEntered.complete();
      }
      await releaseSummary.future;
      if (refuseSummary) {
        return ResponseBody.fromString(
          '{"error":{"message":"Synthetic summary refusal"}}',
          503,
        );
      }
    }
    if (!summaryPhase) {
      mainRequests++;
    }
    final content = summaryPhase
        ? 'Synthetic compacted history'
        : 'Synthetic main answer after compression';
    final delta = jsonEncode({
      'choices': [
        {
          'delta': {'content': content},
        },
      ],
    });
    return ResponseBody.fromString(
      'data: $delta\n\ndata: [DONE]\n\n',
      200,
      headers: {
        Headers.contentTypeHeader: ['text/event-stream'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  for (final modelId in const ['o1', 'o3', 'o4-mini', 'gpt-4o']) {
    for (final refused in const [false, true]) {
      test(
        'actual $modelId compression ${refused ? 'late refusal keeps main turn eligible' : 'uses modern output budget'}',
        () async {
          final rig = await LearningRig.create();
          rig.model.live.add((_) => text('Synthetic seed answer'));
          final parent = await rig.liveTurn('Synthetic seed input');
          await rig.sessions.append(parent.scope.session.id, [
            for (var i = 0; i < 20; i++) ...[
              SessionMessageDraft(
                role: SessionRole.user,
                kind: SessionMessageKind.normal,
                content: [
                  SessionTextPart(
                    'Synthetic historical question $i ${'x' * 4000}',
                  ),
                ],
              ),
              SessionMessageDraft(
                role: SessionRole.assistant,
                kind: SessionMessageKind.normal,
                content: [
                  SessionTextPart(
                    'Synthetic historical answer $i ${'y' * 4000}',
                  ),
                ],
              ),
            ],
          ]);
          final original = await rig.sessions.activeMessages(
            parent.scope.session.id,
          );
          final model = UnifiedModel(
            id: modelId,
            name: modelId,
            provider: ApiProviderType.openAi,
          );
          final adapter = _CompressionAdapter(refuseSummary: refused);
          final resolver = _Resolver(
            OpenAiPlainModelService(
              OpenAIService(
                apiKey: 'synthetic',
                dio: Dio()..httpClientAdapter = adapter,
              ),
            ),
          );
          final old = parent.scope;
          final scope = RuntimeTurnScope(
            run: old.run,
            session: old.session,
            kind: old.kind,
            model: model,
            workspace: old.workspace,
            token: old.token,
            surface: old.surface,
            skillLedger: old.skillLedger,
            skillViews: old.skillViews,
            memoryApplier: old.memoryApplier,
            trustedUrlFetchHosts: old.trustedUrlFetchHosts,
            attended: old.attended,
            skillActor: old.skillActor,
            userRequestedSkillEdit: old.userRequestedSkillEdit,
            privateChat: old.privateChat,
            projectId: old.projectId,
            settings: old.settings,
          );
          final context = FacadeTurnLoopContext(
            store: rig.sessions,
            files: rig.files,
            compressor: ContextCompressor(texts: rig.texts),
            models: resolver,
            gateway: rig.gateway,
          );
          final request = TurnRequest(
            scope: scope,
            prompt: parent.prompt,
            newInput: const [],
            policy: TurnPolicy.live,
            steering: SteeringQueueImpl(),
          );
          final compression = context.maybeCompress(
            request,
            forced: true,
            model: model,
          );
          try {
            await adapter.summaryEntered.future;
            final summary = adapter.bodies.first;
            expect(summary['model'], modelId);
            expect(summary['max_completion_tokens'], 2000);
            expect(summary, isNot(contains('max_tokens')));
            expect(
              (await rig.sessions.activeMessages(
                old.session.id,
              )).map((row) => row.id),
              original.map((row) => row.id),
            );
            adapter.releaseSummary.complete();
            expect(await compression, isTrue);
            adapter.summaryPhase = false;
            final loop = TurnLoopImpl(
              store: rig.sessions,
              models: resolver,
              gateway: rig.gateway,
              rounds: ToolRoundExecutor(
                store: rig.sessions,
                dispatcher: RuntimeToolDispatcherImpl(
                  registry: rig.registry,
                  gateway: rig.gateway,
                  store: rig.sessions,
                  files: rig.files,
                ),
              ),
              context: context,
              texts: rig.texts,
              retryDelay: (_) async {},
            );
            final outcome = await loop
                .start(
                  TurnRequest(
                    scope: scope,
                    prompt: parent.prompt,
                    newInput: const [
                      SessionMessageDraft(
                        role: SessionRole.user,
                        kind: SessionMessageKind.normal,
                        content: [
                          SessionTextPart('Synthetic current question'),
                        ],
                      ),
                    ],
                    policy: TurnPolicy.live,
                    steering: SteeringQueueImpl(),
                  ),
                )
                .outcome;
            expect(outcome.reason, TurnStopReason.completed);
            expect(
              outcome.finalText,
              'Synthetic main answer after compression',
            );
            expect(
              adapter.bodies.every((body) => !body.containsKey('max_tokens')),
              isTrue,
            );
            expect(adapter.summaryRequests, greaterThanOrEqualTo(1));
            expect(adapter.mainRequests, 1);
            expect(adapter.bodies.last['max_completion_tokens'], 2000);
            expect(
              (await rig.sessions.getSession(old.session.id))!.compressionCount,
              greaterThanOrEqualTo(1),
            );
          } finally {
            if (!adapter.releaseSummary.isCompleted) {
              adapter.releaseSummary.complete();
            }
            await compression;
          }
        },
      );
    }
  }
}
