// SPDX-License-Identifier: MIT
part of 'turn_loop_request_cancellation_test.dart';

class _RetryAfterService extends Fake implements AgentModelService {
  int calls = 0;

  @override
  Stream<StreamingChunk> streamMessage({
    required String modelId,
    required List<ChatMessage> messages,
    dynamic transferPurpose,
    dynamic transferOperation,
    bool Function()? requestIsCurrent,
    String? freeTierPurpose,
    double? temperature,
    int? maxTokens,
    String? reasoningEffort,
    double? topP,
    int? topK,
    double? minP,
    double? topA,
    double? frequencyPenalty,
    double? presencePenalty,
    double? repetitionPenalty,
    int? seed,
    List<String>? stopSequences,
    bool supportsImageGeneration = false,
    bool zdrEnabled = false,
    bool webSearchEnabled = false,
    dynamic webSearchSettings,
    List<Map<String, dynamic>>? tools,
    dynamic serverTools,
    dynamic onServerToolActivity,
    dynamic promptCache,
    bool captureProviderReplay = false,
    dynamic cancelToken,
  }) async* {
    calls++;
    final options = RequestOptions(path: '/synthetic-generation');
    throw DioException.badResponse(
      statusCode: 429,
      requestOptions: options,
      response: Response<Object?>(
        requestOptions: options,
        statusCode: 429,
        headers: Headers.fromMap({
          'retry-after': ['60'],
        }),
      ),
    );
  }
}

void _registerRetryCancellationTests() {
  test('Stop cancels the owned native Retry-After timer', () async {
    final service = _RetryAfterService();
    final scope = _scope();
    addTearDown(scope.token.dispose);
    final entered = Completer<void>();
    final timers = <Timer>[];
    final runner = ModelCallRunner(
      models: _Resolver(service),
      gateway: _Gateway(),
    );
    final pending = runZoned(
      () => runner.run(
        scope: scope,
        prepare: (_) async => const PreparedModelRequest(
          messages: [ChatMessage(role: 'user', content: 'Synthetic request')],
          tools: [],
          serverTools: [],
          cache: PromptCacheDirectives.none,
          sentThroughSeq: null,
        ),
        model: scope.model,
        emit: (_) {},
      ),
      zoneSpecification: ZoneSpecification(
        createTimer: (self, parent, zone, duration, callback) {
          final timer = parent.createTimer(zone, duration, callback);
          if (duration == const Duration(seconds: 60)) {
            timers.add(timer);
            entered.complete();
          }
          return timer;
        },
      ),
    );
    await entered.future.timeout(const Duration(seconds: 2));
    expect(timers.single.isActive, isTrue);
    scope.token.cancel();
    await expectLater(
      pending.timeout(const Duration(milliseconds: 300)),
      throwsA(
        isA<ModelCallFailure>().having(
          (error) => error.kind,
          'kind',
          ModelCallFailureKind.cancelled,
        ),
      ),
    );
    expect(timers.single.isActive, isFalse);
    expect(service.calls, 1);
  });
  for (final lateFailure in [false, true]) {
    test(
      'Stop settles Retry-After60 before injected backoff returns ${lateFailure ? 'late failure' : 'late success'}',
      () async {
        final service = _RetryAfterService();
        final scope = _scope();
        addTearDown(scope.token.dispose);
        final entered = Completer<void>();
        final release = Completer<void>();
        final runner = ModelCallRunner(
          models: _Resolver(service),
          gateway: _Gateway(),
          delay: (duration) {
            expect(duration, const Duration(seconds: 60));
            entered.complete();
            return release.future;
          },
        );
        final pending = runner.run(
          scope: scope,
          prepare: (_) async => const PreparedModelRequest(
            messages: [ChatMessage(role: 'user', content: 'Synthetic request')],
            tools: [],
            serverTools: [],
            cache: PromptCacheDirectives.none,
            sentThroughSeq: null,
          ),
          model: scope.model,
          emit: (_) {},
        );
        await entered.future.timeout(const Duration(seconds: 2));
        scope.token.cancel();
        try {
          await expectLater(
            pending.timeout(const Duration(milliseconds: 300)),
            throwsA(
              isA<ModelCallFailure>().having(
                (error) => error.kind,
                'kind',
                ModelCallFailureKind.cancelled,
              ),
            ),
          );
          expect(service.calls, 1);
        } finally {
          if (lateFailure) {
            release.completeError(StateError('Synthetic late delay failure'));
          } else {
            release.complete();
          }
          // The assertion above is the red/green proof; this observes the original
          // future after releasing the synthetic wait so failed RED cleanup settles.
          await pending.then<void>(
            (_) {},
            onError: (Object error, StackTrace stack) {},
          );
        }
      },
    );
  }
}
