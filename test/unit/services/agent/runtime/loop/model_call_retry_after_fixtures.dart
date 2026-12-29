// SPDX-License-Identifier: MIT
part of 'model_call_owner_backoff_test.dart';

OpenRouterException _rateLimited({Duration? retryAfter}) => OpenRouterException(
  'Rate limit exceeded',
  code: ApiErrorCode.rateLimit,
  statusCode: 429,
  retryAfter: retryAfter,
);

OpenAIException _openAiRateLimited({
  Duration? retryAfter,
  String? providerCode,
}) => OpenAIException(
  'Rate limit exceeded',
  code: 'rate_limit',
  statusCode: 429,
  providerCode: providerCode,
  retryAfter: retryAfter,
);

_RetryAfterService _refusesOnceThenAnswers(Object Function() refusal) =>
    _RetryAfterService(
      reply: (n, _) async* {
        if (n == 1) throw refusal();
        yield const StreamingChunk(content: 'answer', finishReason: 'stop');
      },
    );

List<String> _captureLogs() {
  final logs = <String>[];
  AppLogger.instance.installSessionSink(logs.add);
  addTearDown(AppLogger.instance.clearSessionSink);
  return logs;
}

Matcher _transportFailure(String errorCode) => isA<ModelCallFailure>()
    .having((e) => e.kind, 'kind', ModelCallFailureKind.transport)
    .having((e) => e.errorCode, 'errorCode', errorCode);

void serverRetryAfterTests() {
  test('an OpenRouter 429 waits at least the Retry-After it names', () async {
    final waits = <Duration>[];
    final service = _refusesOnceThenAnswers(
      () => _rateLimited(retryAfter: const Duration(seconds: 5)),
    );
    final result = await _call(service, delay: (d) async => waits.add(d));
    expect(result.text, 'answer');
    expect(service.calls, 2);
    expect(waits, hasLength(1));
    expect(waits.single, greaterThanOrEqualTo(const Duration(seconds: 5)));
  });

  test('a Retry-After shorter than the backoff keeps the backoff', () async {
    final waits = <Duration>[];
    final service = _refusesOnceThenAnswers(
      () => _rateLimited(retryAfter: const Duration(seconds: 1)),
    );
    await _call(service, delay: (d) async => waits.add(d));
    expect(waits.single.inMilliseconds, inInclusiveRange(2000, 3000));
  });

  test('an unreadable Retry-After date retries on the backoff', () async {
    final waits = <Duration>[];
    final service = _refusesOnceThenAnswers(() {
      final options = RequestOptions(path: '/synthetic');
      return DioException.badResponse(
        statusCode: 429,
        requestOptions: options,
        response: Response<Object?>(
          requestOptions: options,
          statusCode: 429,
          headers: Headers.fromMap({
            'retry-after': ['Someday, 99 Nov 1994'],
          }),
        ),
      );
    });
    final result = await _call(service, delay: (d) async => waits.add(d));
    expect(result.text, 'answer');
    expect(waits.single.inMilliseconds, inInclusiveRange(2000, 3000));
  });

  test('exhausted 429 retries keep the rate-limit code and log it', () async {
    final logs = _captureLogs();
    final service = _RetryAfterService(
      reply: (_, _) => Stream.error(_rateLimited()),
    );
    await expectLater(
      _call(service),
      throwsA(_transportFailure(AppErrorCode.providerRateLimited)),
    );
    expect(service.calls, 3);
    expect(
      logs,
      contains(
        allOf(
          contains('event=agent.orchestrator_run.degraded'),
          contains('phase=model_retries_exhausted'),
          contains('errorCode=provider_rate_limited'),
        ),
      ),
    );
  });

  for (final (code, errorCode) in [
    (
      ApiErrorCode.freeTierClientLimit,
      AppErrorCode.providerFreeTierClientLimit,
    ),
    (
      ApiErrorCode.freeTierNamingLimit,
      AppErrorCode.providerFreeTierNamingLimit,
    ),
  ]) {
    test('a free-tier $code quota is tried once, not retried', () async {
      final logs = _captureLogs();
      final waits = <Duration>[];
      final service = _RetryAfterService(
        reply: (_, _) => Stream.error(
          OpenRouterException(
            'Free tier temporarily unavailable for this client',
            code: code,
            statusCode: 429,
          ),
        ),
      );
      await expectLater(
        _call(service, delay: (d) async => waits.add(d)),
        throwsA(
          isA<ModelCallFailure>()
              .having((e) => e.kind, 'kind', ModelCallFailureKind.unavailable)
              .having((e) => e.errorCode, 'errorCode', errorCode),
        ),
      );
      expect(service.calls, 1);
      expect(waits, isEmpty);
      expect(logs, isNot(contains(contains('phase=model_retries_exhausted'))));
    });
  }

  test('an OpenAI 429 waits the Retry-After it names', () async {
    final waits = <Duration>[];
    final service = _refusesOnceThenAnswers(
      () => _openAiRateLimited(retryAfter: const Duration(seconds: 5)),
    );
    final result = await _call(service, delay: (d) async => waits.add(d));
    expect(result.text, 'answer');
    expect(service.calls, 2);
    expect(waits, [const Duration(seconds: 5)]);
  });

  test('an OpenAI Retry-After past the bound waits 60 s', () async {
    final waits = <Duration>[];
    final service = _refusesOnceThenAnswers(
      () => _openAiRateLimited(retryAfter: const Duration(minutes: 10)),
    );
    await _call(service, delay: (d) async => waits.add(d));
    expect(waits, [const Duration(seconds: 60)]);
  });

  test('an OpenAI 429 without Retry-After keeps the backoff', () async {
    final waits = <Duration>[];
    final service = _refusesOnceThenAnswers(_openAiRateLimited);
    await _call(service, delay: (d) async => waits.add(d));
    expect(waits.single.inMilliseconds, inInclusiveRange(2000, 3000));
  });

  test('a persistent OpenAI 429 stops at the attempt limit', () async {
    final waits = <Duration>[];
    final service = _RetryAfterService(
      reply: (_, _) => Stream.error(
        _openAiRateLimited(retryAfter: const Duration(seconds: 5)),
      ),
    );
    await expectLater(
      _call(service, delay: (d) async => waits.add(d)),
      throwsA(_transportFailure(AppErrorCode.providerRateLimited)),
    );
    expect(service.calls, 3);
    expect(waits, everyElement(const Duration(seconds: 5)));
  });

  test('an OpenAI used-up quota is tried once, not retried', () async {
    final waits = <Duration>[];
    final service = _RetryAfterService(
      reply: (_, _) => Stream.error(
        _openAiRateLimited(
          retryAfter: const Duration(seconds: 5),
          providerCode: 'insufficient_quota',
        ),
      ),
    );
    await expectLater(
      _call(service, delay: (d) async => waits.add(d)),
      throwsA(
        isA<ModelCallFailure>().having(
          (e) => e.kind,
          'kind',
          ModelCallFailureKind.unavailable,
        ),
      ),
    );
    expect(service.calls, 1);
    expect(waits, isEmpty);
  });

  test('exhausted network retries keep the network code', () async {
    final service = _RetryAfterService(
      reply: (_, _) => Stream.error(
        OpenRouterException('Network error', code: ApiErrorCode.networkError),
      ),
    );
    await expectLater(
      _call(service),
      throwsA(_transportFailure(AppErrorCode.providerNetworkError)),
    );
  });

  test(
    'a Retry-After past the turn budget stops instead of sleeping',
    () async {
      final logs = _captureLogs();
      final scope = _scope(trace: _Trace());
      final clock = DateTime.utc(2026, 11, 14);
      final budget = TurnWorkBudget.begin(
        scope,
        const TurnPolicy(
          maxIterations: 1,
          activeWorkBudget: Duration(seconds: 4),
        ),
        now: () => clock,
        // The frozen clock keeps four seconds left; no budget timer may fire.
        timer: (_, _) => Timer(const Duration(days: 1), () {}),
      );
      addTearDown(() => budget.end(TurnStopReason.modelFailed));
      final waits = <Duration>[];
      final service = _RetryAfterService(
        reply: (_, _) =>
            Stream.error(_rateLimited(retryAfter: const Duration(seconds: 5))),
      );
      final runner = ModelCallRunner(
        models: _Resolver(service),
        gateway: _Gateway(),
        delay: (d) async => waits.add(d),
      );
      await expectLater(
        runner.run(
          scope: scope,
          model: scope.model,
          emit: (_) {},
          prepare: (_) async => const PreparedModelRequest(
            messages: [ChatMessage(role: 'user', content: 'hello')],
            tools: [],
            serverTools: [],
            cache: PromptCacheDirectives.none,
            sentThroughSeq: null,
          ),
        ),
        throwsA(_transportFailure(AppErrorCode.providerRateLimited)),
      );
      expect(service.calls, 1);
      expect(waits, isEmpty);
      expect(
        logs,
        contains(
          allOf(
            contains('phase=model_retries_exhausted'),
            contains('reason=retry_after_outlasts_turn'),
            contains('errorCode=provider_rate_limited'),
          ),
        ),
      );
    },
  );
}
