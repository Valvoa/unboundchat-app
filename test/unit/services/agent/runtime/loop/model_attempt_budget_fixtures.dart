// SPDX-License-Identifier: MIT
part of 'model_call_owner_backoff_test.dart';

class _Trace extends NoopAgentRunTrace {
  final records = <AgentTraceRecord>[];
  @override
  bool get enabled => true;
  @override
  void record(
    AgentTraceKind kind, {
    AgentTraceStatus? status,
    String? name,
    String? callId,
    String? parentCallId,
    int? attempt,
    int? durationMs,
    String? faultCode,
    String? errorMessage,
    String? errorOrigin,
    Map<String, Object?> data = const {},
  }) {
    records.add(
      AgentTraceRecord(
        runId: 'run-1',
        seq: records.length + 1,
        at: DateTime.utc(2026),
        elapsedMs: 0,
        kind: kind,
        status: status,
        name: name,
        attempt: attempt,
        durationMs: durationMs,
        faultCode: faultCode,
        errorMessage: errorMessage,
        errorOrigin: errorOrigin,
        data: data,
      ),
    );
  }
}

Future<ModelCallResult> _call(
  AgentModelService service, {
  _Trace? trace,
  UnifiedModel? fallback,
  int maxAttempts = 3,
  DateTime Function()? now,
  Future<void> Function(Duration)? delay,
  _Gateway? gateway,
  List<ChatMessage> messages = const [
    ChatMessage(role: 'user', content: 'hello'),
  ],
}) {
  final scope = _scope(trace: trace ?? _Trace());
  return ModelCallRunner(
    models: _Resolver(service),
    gateway: gateway ?? _Gateway(),
    delay: delay ?? (_) async {},
    now: now,
  ).run(
    scope: scope,
    model: scope.model,
    fallback: fallback,
    emit: (_) {},
    maxAttempts: maxAttempts,
    prepare: (_) async => PreparedModelRequest(
      messages: messages,
      tools: [],
      serverTools: [],
      cache: PromptCacheDirectives.none,
      sentThroughSeq: null,
    ),
  );
}

void modelAttemptBudgetTests() {
  test(
    'four total dispatches include resends and fallback in trace order',
    () async {
      final trace = _Trace();
      final service = _RetryAfterService(
        reply: (n, _) async* {
          if (n < 4) {
            yield const StreamingChunk(generationId: 'accepted');
            throw const SocketException('synthetic');
          }
          ModelRetryScope.captureReasoningTokens(7);
          yield const StreamingChunk(
            content: 'answer',
            finishReason: 'stop',
            generationId: 'gen-4',
            usage: TokenUsage(
              promptTokens: 10,
              completionTokens: 2,
              totalTokens: 12,
              cachedTokens: 3,
              cost: 0.01,
            ),
          );
        },
      );
      final result = await _call(
        service,
        trace: trace,
        fallback: const UnifiedModel(
          id: 'backup',
          name: 'Backup',
          provider: ApiProviderType.openRouter,
        ),
      );
      expect(result.text, 'answer');
      expect(service.calls, 4);
      expect(trace.records.map((r) => r.kind), [
        AgentTraceKind.modelRequest,
        AgentTraceKind.modelResult,
        AgentTraceKind.modelRetry,
        AgentTraceKind.modelRequest,
        AgentTraceKind.modelResult,
        AgentTraceKind.modelRetry,
        AgentTraceKind.modelRequest,
        AgentTraceKind.modelResult,
        AgentTraceKind.modelFallback,
        AgentTraceKind.modelRequest,
        AgentTraceKind.modelResult,
      ]);
      final requests = trace.records.where(
        (r) => r.kind == AgentTraceKind.modelRequest,
      );
      expect(requests.map((r) => r.attempt), [1, 2, 3, 4]);
      expect(requests.first.data, {
        'provider': 'openRouter',
        'model': 'openai/gpt-4o',
        'purpose': 'agent',
        'messageCount': 1,
        'approxInputChars': 5,
        'imageCount': 0,
        'toolCount': 0,
        'attempt': 1,
      });
      final last = trace.records.last;
      expect(last.status, AgentTraceStatus.ok);
      expect(last.data['inputTokens'], 10);
      expect(last.data['reasoningTokens'], 7);
      expect(last.data['cachedTokens'], 3);
      expect(last.data['cost'], 0.01);
      expect(last.data['generationId'], 'gen-4');
      expect(last.data['finishReason'], 'stop');
      expect(trace.records[1].faultCode, AgentFaultCode.networkUnreachable);
      expect(trace.records[1].errorMessage!.length, lessThan(256));
      expect(trace.records[1].errorOrigin, 'model_call_runner.stream');
    },
  );

  test(
    'real provider dispatches stay within the same four-attempt budget',
    () async {
      final adapter = _Replies(alwaysReject: true);
      final dio = Dio()..httpClientAdapter = adapter;
      addTearDown(() => dio.close(force: true));
      var innerWaits = 0;
      final service = OpenRouterService(
        apiKey: 'synthetic',
        dio: dio,
        retryDelay: (_) async => innerWaits++,
      );
      final gateway = _Gateway();
      final trace = _Trace();
      await expectLater(
        _call(service, gateway: gateway, trace: trace, maxAttempts: 100),
        throwsA(isA<ModelCallFailure>()),
      );
      expect(adapter.calls, 4);
      expect(innerWaits, 0);
      expect(gateway.admissions, 4);
      expect(gateway.settlements, 4);
      expect(
        trace.records.where((r) => r.kind == AgentTraceKind.modelRequest),
        hasLength(4),
      );
    },
  );

  test('a busy free-tier route uses the shared retry owner', () async {
    final service = _RetryAfterService(
      reply: (n, _) async* {
        if (n == 1) {
          throw OpenRouterException(
            'Synthetic busy route',
            code: ApiErrorCode.freeTierBusy,
          );
        }
        yield const StreamingChunk(content: 'answer', finishReason: 'stop');
      },
    );
    expect((await _call(service)).text, 'answer');
    expect(service.calls, 2);
  });

  test(
    'Retry-After waits total at most three minutes across fallback',
    () async {
      final waits = <Duration>[];
      final service = _RetryAfterService(
        reply: (_, _) async* {
          final options = RequestOptions(path: '/synthetic');
          throw DioException.badResponse(
            statusCode: 429,
            requestOptions: options,
            response: Response<Object?>(
              requestOptions: options,
              statusCode: 429,
              headers: Headers.fromMap({
                'retry-after': ['9999'],
              }),
            ),
          );
        },
      );
      await expectLater(
        _call(
          service,
          maxAttempts: 100,
          delay: (d) async => waits.add(d),
          fallback: const UnifiedModel(
            id: 'backup',
            name: 'Backup',
            provider: ApiProviderType.openRouter,
          ),
        ),
        throwsA(isA<ModelCallFailure>()),
      );
      expect(service.calls, 4);
      expect(
        waits.fold<int>(0, (sum, d) => sum + d.inSeconds),
        lessThanOrEqualTo(180),
      );
    },
  );

  testWidgets('silence and heartbeats abort at 90 seconds with timeout trace', (
    tester,
  ) async {
    final trace = _Trace();
    final tokens = <CancelToken>[];
    final sources = <StreamController<StreamingChunk>>[];
    final service = _RetryAfterService(
      reply: (_, token) {
        tokens.add(token as CancelToken);
        final source = StreamController<StreamingChunk>();
        sources.add(source);
        return source.stream;
      },
    );
    Object? failure;
    unawaited(
      _call(
        service,
        trace: trace,
        maxAttempts: 1,
        now: tester.binding.clock.now,
      ).then<void>((_) {}, onError: (Object error) => failure = error),
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 89));
    sources.single.add(const StreamingChunk(generationId: 'heartbeat'));
    await tester.pump();
    expect(failure, isNull);
    await tester.pump(const Duration(seconds: 1));
    await tester.pump();
    // A stream resend uses the same budget; all of them must time out too.
    for (var n = 0; n < 3 && failure == null; n++) {
      await tester.pump(const Duration(seconds: 90));
      await tester.pump();
    }
    expect(failure, isA<ModelCallFailure>());
    expect(tokens.every((t) => t.isCancelled), isTrue);
    final results = trace.records.where(
      (r) => r.kind == AgentTraceKind.modelResult,
    );
    expect(results, isNotEmpty);
    expect(results.first.faultCode, AgentFaultCode.modelStalled);
    expect(results.first.status, AgentTraceStatus.timeout);
    expect(results.first.data['latencyMs'], 90000);
    for (final source in sources) {
      unawaited(source.close());
    }
    await tester.pump(const Duration(seconds: 5));
  });

  testWidgets(
    'reasoning and tool deltas keep progress alive, total cap stays five minutes',
    (tester) async {
      final trace = _Trace();
      late StreamController<StreamingChunk> source;
      late CancelToken token;
      final service = _RetryAfterService(
        reply: (_, value) {
          token = value as CancelToken;
          source = StreamController<StreamingChunk>();
          return source.stream;
        },
      );
      ModelCallResult? result;
      unawaited(
        _call(
          service,
          trace: trace,
          maxAttempts: 1,
          now: tester.binding.clock.now,
        ).then((r) => result = r),
      );
      await tester.pump();
      for (var n = 0; n < 4; n++) {
        await tester.pump(const Duration(seconds: 70));
        source.add(const StreamingChunk(reasoning: 'thinking'));
        await tester.pump();
        expect(result, isNull);
        expect(token.isCancelled, isFalse);
      }
      await tester.pump(const Duration(seconds: 20));
      await tester.pump();
      expect(token.isCancelled, isTrue);
      expect(result!.reasoning, 'thinkingthinkingthinkingthinking');
      expect(result!.timedOut, isTrue);
      expect(service.calls, 1, reason: 'Accepted reasoning is never replayed');
      final record = trace.records.last;
      expect(record.faultCode, AgentFaultCode.modelStalled);
      expect(record.data['latencyMs'], 300000);
      expect(record.data['firstTokenMs'], 70000);
      unawaited(source.close());
      await tester.pump(const Duration(seconds: 5));
    },
  );

  testWidgets(
    'compaction dispatch is traced and bounded without inner retries',
    (tester) async {
      final trace = _Trace();
      final source = StreamController<StreamingChunk>();
      Object? failure;
      var ownsRetries = false;
      unawaited(
        tracedModelAttemptStream(
          source: () {
            ownsRetries = ModelRetryScope.callerOwnsRetries;
            return source.stream;
          },
          trace: trace,
          model: 'summary',
          provider: 'openRouter',
          messages: const [ChatMessage(role: 'user', content: 'bounded input')],
          cancelToken: CancelToken(),
          cancelled: Completer<void>().future,
          purpose: 'compaction',
        ).drain<void>().then<void>(
          (_) {},
          onError: (Object error) => failure = error,
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(seconds: 90));
      await tester.pump();
      expect(failure, isA<ModelStalledException>());
      expect(ownsRetries, isTrue);
      expect(trace.records.map((r) => r.kind), [
        AgentTraceKind.modelRequest,
        AgentTraceKind.modelResult,
      ]);
      expect(trace.records.first.data['purpose'], 'compaction');
      expect(trace.records.last.status, AgentTraceStatus.timeout);
      expect(trace.records.last.faultCode, AgentFaultCode.modelStalled);
      unawaited(source.close());
      await tester.pump();
    },
  );

  test('direct provider timeouts keep timeout status', () {
    expect(
      ModelCallRunner.isTimeout(OpenAIException('private', code: 'timeout')),
      isTrue,
    );
    expect(
      ModelCallRunner.isTimeout(GeminiException('private', code: 'timeout')),
      isTrue,
    );
    expect(
      ModelCallRunner.isTimeout(
        SelfHostedException('private', code: 'timeout'),
      ),
      isTrue,
    );
  });

  test(
    'accepted answer plus a broken tool stream is preserved, never replayed',
    () async {
      final service = _RetryAfterService(
        reply: (_, _) async* {
          yield const StreamingChunk(
            content: 'answer',
            toolCallStarted: 'read_file',
          );
          throw const SocketException('synthetic');
        },
      );
      final result = await _call(service);
      expect(result.text, 'answer');
      expect(result.streamEndedCleanly, isFalse);
      expect(result.toolCalls, isEmpty);
      expect(result.droppedToolNames, ['read_file']);
      expect(service.calls, 1);
    },
  );

  test(
    'oversized wire input is sent to compaction before provider admission',
    () async {
      final service = _RetryAfterService();
      final gateway = _Gateway();
      await expectLater(
        _call(
          service,
          gateway: gateway,
          messages: [ChatMessage(role: 'user', content: 'x' * 800004)],
        ),
        throwsA(
          isA<ModelCallFailure>().having(
            (e) => e.kind,
            'kind',
            ModelCallFailureKind.contextOverflow,
          ),
        ),
      );
      expect(service.calls, 0);
      expect(gateway.admissions, 0);
    },
  );

  test(
    'fault codes distinguish HTTP, quota, overflow and provider failures',
    () {
      for (final (error, code) in <(Object, String)>[
        (
          OpenRouterException('private', statusCode: 429),
          AgentFaultCode.http429,
        ),
        (
          OpenRouterException(
            'private',
            statusCode: 429,
            code: ApiErrorCode.freeTierExhausted,
          ),
          AgentFaultCode.quotaExhausted,
        ),
        (
          OpenRouterException(
            'private',
            statusCode: 400,
            code: ApiErrorCode.contextLength,
          ),
          AgentFaultCode.modelContextOverflow,
        ),
        (
          OpenRouterException('private', statusCode: 500),
          AgentFaultCode.http5xx,
        ),
        (StateError('private'), AgentFaultCode.modelProviderError),
      ]) {
        expect(modelFaultCode(error), code);
      }
    },
  );
}
