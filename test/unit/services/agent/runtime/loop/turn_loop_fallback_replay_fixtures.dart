// SPDX-License-Identifier: MIT
part of 'turn_loop_test.dart';

class _ReplayResolver extends _Resolver {
  _ReplayResolver(super.service);

  @override
  ModelCapabilityProfile profileFor(UnifiedModel model) =>
      ModelCapabilityProfile(
        supportsTools: model.supportsTools,
        supportsServerWebSearch: false,
        supportsVision: model.supportsVision,
        replayKind: model.provider == ApiProviderType.chatGpt
            ? ProviderReplayKind.codexEncryptedReasoning
            : ProviderReplayKind.openRouterReasoningDetails,
        contextLength: model.contextLength ?? 128000,
        maxOutputTokens: 512,
        cacheRoute: model.provider == ApiProviderType.chatGpt
            ? PromptCacheRoute.codexKey
            : PromptCacheRoute.implicitPrefix,
      );
}

void _registerActualFallbackReplayTests() {
  test(
    'sticky fallback replays its tool result under actual provider profile',
    () async {
      const replacement = UnifiedModel(
        id: 'test',
        name: 'Synthetic fallback',
        provider: ApiProviderType.chatGpt,
        supportsTools: true,
        contextLength: 16384,
      );
      final rig = _Rig(
        [
          for (var i = 0; i < 3; i++)
            OpenRouterException('busy', statusCode: 503),
          const StreamingChunk(
            finishReason: 'tool_calls',
            providerReplay: {'opaque': 'fallback-replay'},
            toolCalls: [
              {
                'id': 'fallback-call',
                'function': {
                  'name': 'read_file',
                  'arguments': '{"path":"/chat/a"}',
                },
              },
            ],
          ),
          const StreamingChunk(
            content: 'Synthetic answer',
            finishReason: 'stop',
          ),
        ],
        specs: const [readSpec],
        modelsBuilder: _ReplayResolver.new,
        contextBuilder: (store, models, gateway) => FacadeTurnLoopContext(
          store: store,
          files: _Files(),
          compressor: ContextCompressor(
            texts: const HermesPromptTextsAdapter(),
          ),
          models: models,
          gateway: gateway,
        ),
      );
      await rig.store.append(1, const [
        SessionMessageDraft(
          role: SessionRole.assistant,
          kind: SessionMessageKind.normal,
          content: [SessionTextPart('Earlier primary planning')],
          toolCalls: [
            SessionToolCall(
              id: 'primary-call',
              name: 'read_file',
              argumentsJson: '{}',
            ),
          ],
          providerReplay: {
            'provider': 'openRouter',
            'modelId': 'test',
            'opaque': 'primary-replay',
          },
        ),
        SessionMessageDraft(
          role: SessionRole.tool,
          kind: SessionMessageKind.normal,
          content: [SessionTextPart('Earlier result')],
          toolCallId: 'primary-call',
          toolName: 'read_file',
        ),
      ]);
      final handle = rig.start(fallback: replacement);
      final events = handle.events.toList();
      final outcome = await handle.outcome;
      await events;
      expect(outcome.reason, TurnStopReason.completed);
      expect(rig.service.calls, 5);
      final next = rig.service.seen.last;
      final replay = next.singleWhere((row) => row.providerReplay != null);
      expect(replay.providerReplay, {
        'opaque': 'fallback-replay',
        'provider': replacement.provider.name,
        'modelId': replacement.id,
      });
      expect(replay.toolCalls!.single['id'], 'fallback-call');
      expect(
        next.where((row) => row.toolCallId == 'fallback-call'),
        hasLength(1),
      );
      expect(rig.gateway.usageModels, [
        model.uniqueKey,
        model.uniqueKey,
        model.uniqueKey,
        replacement.uniqueKey,
        replacement.uniqueKey,
      ]);
      expect(rig.gateway.invocations, 1);
      expect(rig.service.cacheByCall.last.promptCacheKey, isNotNull);
      expect(rig.service.toolsByCall.last, hasLength(1));
    },
  );
}
