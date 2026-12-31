// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/services/agent/agent_orchestrator_service.dart';
import 'package:unboundchat/services/api/api_logging_interceptor.dart';
import 'package:unboundchat/services/api/openrouter_service.dart';
import 'package:unboundchat/services/api/streaming_chunk.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';

/// Serves `/generation` answers in order; the last one repeats.
final class _GenerationAdapter implements HttpClientAdapter {
  _GenerationAdapter(this.replies);

  final List<(int, Map<String, Object?>)> replies;
  int fetchCount = 0;
  bool stall = false;
  bool cancelled = false;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final index = fetchCount < replies.length ? fetchCount : replies.length - 1;
    fetchCount++;
    if (stall) {
      await cancelFuture;
      cancelled = true;
    }
    final (status, body) = replies[index];
    return ResponseBody.fromString(
      jsonEncode(body),
      status,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

class _MockOpenRouter extends Mock implements OpenRouterService {}

const _notIndexed = (
  404,
  <String, Object?>{
    'error': {'message': 'Generation not found', 'code': 404},
  },
);

/// The answer `/generation` gives once indexed but before the bill settles:
/// the generation exists, but its cost and token counts are still zero.
const _provisional = GenerationInfo(
  id: 'gen-1',
  totalCost: 0,
  model: 'anthropic/claude-opus-5.5',
  promptTokens: 0,
  completionTokens: 0,
);

const _streamed = TokenUsage(
  promptTokens: 45199,
  completionTokens: 312,
  totalTokens: 45511,
  cachedTokens: 44222,
  cost: 0.0521,
);

void main() {
  final eventId = RegExp(r'event=([a-z0-9_.]+)');
  late List<String> lines;

  setUp(() {
    lines = [];
    AppLogger.instance.installSessionSink(lines.add);
  });
  tearDown(AppLogger.instance.clearSessionSink);

  List<String> events() => lines
      .map((line) => eventId.firstMatch(line)?.group(1))
      .whereType<String>()
      .toList();

  AgentGenerationInfoPoller poller() =>
      AgentGenerationInfoPoller(delay: (_) async {});

  group('generation lookup over HTTP', () {
    Future<(OpenRouterService, _GenerationAdapter)> service(
      List<(int, Map<String, Object?>)> replies,
    ) async {
      final adapter = _GenerationAdapter(replies);
      final dio = Dio()..httpClientAdapter = adapter;
      addTearDown(() => dio.close(force: true));
      final service = OpenRouterService(apiKey: 'k', dio: dio);
      // Release builds attach this; tests attach it by hand.
      dio.interceptors.add(ApiLoggingInterceptor());
      return (service, adapter);
    }

    test('404 while indexing, then 200, records the lookup cost and logs '
        'no error per attempt', () async {
      final (openRouter, adapter) = await service([
        _notIndexed,
        _notIndexed,
        _notIndexed,
        (
          200,
          {
            'data': {
              'id': 'gen-1',
              'model': 'anthropic/claude-opus-5.5',
              'total_cost': 0.0534,
              'tokens_prompt': 45199,
              'tokens_completion': 312,
            },
          },
        ),
      ]);

      final info = await poller().poll(
        openRouter,
        'gen-1',
        modelId: 'anthropic/claude-opus-5.5',
      );

      expect(adapter.fetchCount, 4);
      expect(info?.totalCost, 0.0534);
      expect(info?.promptTokens, 45199);
      expect(
        events().where((id) => id.endsWith('.failed')),
        isEmpty,
        reason: 'a not-yet-indexed 404 is an expected answer, not an error',
      );
      expect(events(), isNot(contains(LogEvents.apiProviderDegraded.id)));
    });

    testWidgets('a stalled HTTP lookup times out and cancels the request', (
      tester,
    ) async {
      final adapter = _GenerationAdapter([_notIndexed])..stall = true;
      final dio = Dio()..httpClientAdapter = adapter;
      addTearDown(() => dio.close(force: true));
      final openRouter = OpenRouterService(apiKey: 'k', dio: dio);
      var timedOut = false;
      final result = expectLater(
        openRouter.getGenerationInfo('gen-1'),
        throwsA(isA<TimeoutException>()),
      ).then((_) => timedOut = true);
      await tester.pump();
      await tester.pump(const Duration(seconds: 4));
      expect(timedOut, true);
      expect(adapter.cancelled, true);
      await result;
    });

    test('a real lookup failure is still reported', () async {
      final (openRouter, _) = await service([
        (
          500,
          {
            'error': {'message': 'boom'},
          },
        ),
      ]);

      await expectLater(
        openRouter.getGenerationInfo('gen-1'),
        throwsA(isA<OpenRouterException>()),
      );
      expect(events(), contains(LogEvents.apiProviderFailed.id));
    });
  });

  group('agent generation cost poller', () {
    late _MockOpenRouter openRouter;
    setUp(() {
      openRouter = _MockOpenRouter();
      when(() => openRouter.isFreeTier).thenReturn(false);
    });

    test('free tier skips pending lookup and keeps streamed billing', () async {
      when(() => openRouter.isFreeTier).thenReturn(true);
      when(
        () => openRouter.getGenerationInfo(any()),
      ).thenAnswer((_) async => null);
      final waits = <Duration>[];
      final agent = AgentGenerationInfoPoller(
        delay: (delay) async => waits.add(delay),
      );
      expect(await agent.poll(openRouter, 'gen-1', modelIsFree: true), isNull);
      final bill = await agent.poll(
        openRouter,
        'gen-2',
        streamedUsage: _streamed,
      );
      expect(bill?.totalCost, _streamed.cost);
      expect(bill?.promptTokens, _streamed.promptTokens);
      expect(waits, isEmpty);
      verifyNever(() => openRouter.getGenerationInfo(any()));
      final outcomes = lines.where(
        (line) => line.contains(
          'event=${LogEvents.agentGenerationCostPollDegraded.id}',
        ),
      );
      expect(outcomes, hasLength(1));
      expect(outcomes.single, contains('phase=lookup_unavailable'));
      expect(outcomes.single, contains('reason=streamed_cost_missing'));
      expect(outcomes.single, contains('attempt=0'));
      expect(lines.join(), isNot(contains('lookup_exhausted')));
    });

    test('persistent 404 falls back to the streamed usage cost', () async {
      when(
        () => openRouter.getGenerationInfo('gen-1'),
      ).thenAnswer((_) async => null);

      final info = await poller().poll(
        openRouter,
        'gen-1',
        streamedUsage: _streamed,
        modelId: 'anthropic/claude-opus-5.5',
      );

      expect(info, isNotNull);
      expect(info!.hasSettledCost, isTrue);
      expect(info.totalCost, 0.0521);
      expect(info.model, 'anthropic/claude-opus-5.5');
      expect(info.promptTokens, 45199);
      expect(info.completionTokens, 312);
      verifyNever(() => openRouter.getGenerationInfo('gen-1'));
      // A usable streamed bill is a successful settlement.
      expect(
        events().where(
          (id) => id == LogEvents.agentGenerationCostPollDegraded.id,
        ),
        isEmpty,
      );
    });

    test(
      'a provisional zero never outranks a positive streamed cost',
      () async {
        when(
          () => openRouter.getGenerationInfo('gen-1'),
        ).thenAnswer((_) async => _provisional);

        final info = await poller().poll(
          openRouter,
          'gen-1',
          streamedUsage: _streamed,
          modelId: 'anthropic/claude-opus-5.5',
        );

        expect(info?.totalCost, 0.0521);
        expect(info?.promptTokens, 45199);
      },
    );

    test('a provisional zero followed by the bill settles the bill', () async {
      var calls = 0;
      when(() => openRouter.getGenerationInfo('gen-1')).thenAnswer(
        (_) async => calls++ < 2
            ? _provisional
            : const GenerationInfo(
                id: 'gen-1',
                totalCost: 0.0533,
                model: 'anthropic/claude-opus-5.5',
              ),
      );

      final info = await poller().poll(
        openRouter,
        'gen-1',
        streamedUsage: const TokenUsage(
          promptTokens: 45199,
          completionTokens: 312,
          totalTokens: 45511,
        ),
      );

      expect(info?.totalCost, 0.0533);
      // Counts the lookup left out come from the streamed usage.
      expect(info?.promptTokens, 45199);
      expect(info?.completionTokens, 312);
      verify(() => openRouter.getGenerationInfo('gen-1')).called(3);
    });

    test('the first settled zero settles as zero for a free model', () async {
      when(() => openRouter.getGenerationInfo('gen-free')).thenAnswer(
        (_) async => const GenerationInfo(
          id: 'gen-free',
          totalCost: 0,
          model: 'openai/gpt-oss:free',
        ),
      );

      final info = await poller().poll(
        openRouter,
        'gen-free',
        modelId: 'openai/gpt-oss:free',
        modelIsFree: true,
      );

      expect(info?.totalCost, 0);
      verify(() => openRouter.getGenerationInfo('gen-free')).called(1);
    });

    // A paid generation reports a provisional zero before its bill settles,
    // so without a streamed cost its zero is not evidence of a free call.
    test('a stable zero for a paid model stays unknown', () async {
      when(
        () => openRouter.getGenerationInfo('gen-1'),
      ).thenAnswer((_) async => _provisional);

      final info = await poller().poll(
        openRouter,
        'gen-1',
        modelId: 'anthropic/claude-opus-5.5',
      );

      expect(info, isNull);
      verify(
        () => openRouter.getGenerationInfo('gen-1'),
      ).called(AgentGenerationInfoPoller.retryDelays.length);
    });

    test('without a streamed cost a missing cost stays unknown', () async {
      when(
        () => openRouter.getGenerationInfo('gen-1'),
      ).thenAnswer((_) async => null);

      expect(await poller().poll(openRouter, 'gen-1'), isNull);
    });
  });
}
