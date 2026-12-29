// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/api/gemini_service.dart';
import 'package:unboundchat/services/api/openai_service.dart';
import 'package:unboundchat/services/api/openrouter_service.dart';
import 'package:unboundchat/services/api/self_hosted_service.dart';
import 'package:unboundchat/services/api/streaming_chunk.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';

/// Records whether Dio propagated a request cancellation down to the
/// transport, which is the only signal that the upstream generation was
/// actually aborted rather than merely ignored.
///
/// [holdHeaders] keeps `fetch` suspended forever so the request sits in the
/// pre-header window, reproducing the `await _dio.post(...)` suspension an
/// `async*` generator cannot be interrupted at.
final class _CancelRecordingAdapter implements HttpClientAdapter {
  _CancelRecordingAdapter({this.holdHeaders = false});

  final bool holdHeaders;

  /// Number of requests whose transport-level cancel future fired.
  int cancelCount = 0;

  /// Number of times the transport was asked to dispatch the request. A
  /// cancelled request must never be resubmitted: that would be a second
  /// billable generation.
  int fetchCount = 0;

  final Completer<void> dispatched = Completer<void>();
  final StreamController<Uint8List> body = StreamController<Uint8List>();

  void emit(String sseLine) => body.add(Uint8List.fromList(sseLine.codeUnits));

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    fetchCount++;
    unawaited(
      cancelFuture?.whenComplete(() => cancelCount++) ?? Future.value(),
    );
    if (!dispatched.isCompleted) dispatched.complete();
    if (holdHeaders) {
      await Completer<void>().future;
    }
    return ResponseBody(
      body.stream,
      200,
      headers: {
        Headers.contentTypeHeader: ['text/event-stream'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

/// Result of consuming a provider stream that gets cancelled.
final class _StreamOutcome {
  _StreamOutcome(this.chunks, this.error, this.closedQuietly);

  final List<StreamingChunk> chunks;
  final Object? error;
  final bool closedQuietly;
}

Future<_StreamOutcome> _consumeUntilCancelled({
  required Stream<StreamingChunk> stream,
  required _CancelRecordingAdapter adapter,
  required CancelToken cancelToken,
  bool cancelAfterFirstChunk = false,
}) async {
  final chunks = <StreamingChunk>[];
  Object? error;
  var closedQuietly = false;
  final finished = Completer<void>();
  final firstChunk = Completer<void>();

  final subscription = stream.listen(
    (chunk) {
      chunks.add(chunk);
      if (!firstChunk.isCompleted) firstChunk.complete();
    },
    onError: (Object e) {
      error = e;
      if (!finished.isCompleted) finished.complete();
    },
    onDone: () {
      closedQuietly = error == null;
      if (!finished.isCompleted) finished.complete();
    },
  );
  addTearDown(subscription.cancel);

  await adapter.dispatched.future.timeout(const Duration(seconds: 5));
  if (cancelAfterFirstChunk) {
    await firstChunk.future.timeout(const Duration(seconds: 5));
  }
  cancelToken.cancel('user pressed stop');
  await finished.future.timeout(const Duration(seconds: 5));
  return _StreamOutcome(chunks, error, closedQuietly);
}

const _contentEvent =
    'data: {"id":"gen-1","choices":[{"delta":{"content":"hi"}}]}\n\n';
const _geminiContentEvent =
    'data: {"candidates":[{"content":{"parts":[{"text":"hi"}]}}]}\n\n';

void main() {
  group('OpenRouter streamMessage cancellation', () {
    test(
      'cancel before response headers aborts the upstream request',
      () async {
        final adapter = _CancelRecordingAdapter(holdHeaders: true);
        final dio = Dio()..httpClientAdapter = adapter;
        addTearDown(() => dio.close(force: true));
        final service = OpenRouterService(apiKey: 'k', dio: dio);
        final cancelToken = CancelToken();

        final outcome = await _consumeUntilCancelled(
          stream: service.streamMessage(
            modelId: 'openai/gpt-4o',
            messages: const [ChatMessage(role: 'user', content: 'hello')],
            cancelToken: cancelToken,
          ),
          adapter: adapter,
          cancelToken: cancelToken,
        );

        expect(adapter.cancelCount, 1);
        expect(
          adapter.fetchCount,
          1,
          reason: 'a cancelled request must not retry',
        );
        expect(outcome.error, isNull);
        expect(outcome.chunks, isEmpty);
        expect(outcome.closedQuietly, isTrue);
      },
    );

    test('cancel mid-stream aborts the upstream request', () async {
      final adapter = _CancelRecordingAdapter();
      final dio = Dio()..httpClientAdapter = adapter;
      addTearDown(() => dio.close(force: true));
      final service = OpenRouterService(apiKey: 'k', dio: dio);
      final cancelToken = CancelToken();

      final pending = _consumeUntilCancelled(
        stream: service.streamMessage(
          modelId: 'openai/gpt-4o',
          messages: const [ChatMessage(role: 'user', content: 'hello')],
          cancelToken: cancelToken,
        ),
        adapter: adapter,
        cancelToken: cancelToken,
        cancelAfterFirstChunk: true,
      );
      await adapter.dispatched.future;
      adapter.emit(_contentEvent);
      final outcome = await pending;

      expect(adapter.cancelCount, 1);
      expect(adapter.fetchCount, 1);
      expect(outcome.error, isNull);
      expect(outcome.closedQuietly, isTrue);
    });

    test(
      'a token cancelled before dispatch never reaches the transport',
      () async {
        final lines = <String>[];
        final logger = AppLogger.instance;
        logger.installSessionSink(lines.add);
        addTearDown(logger.clearSessionSink);

        final adapter = _CancelRecordingAdapter(holdHeaders: true);
        final dio = Dio()..httpClientAdapter = adapter;
        addTearDown(() => dio.close(force: true));
        final service = OpenRouterService(apiKey: 'k', dio: dio);
        // Stop landed between two tool-loop iterations: the session hands the
        // next request a token that is already cancelled.
        final cancelToken = CancelToken()..cancel('stopped between iterations');

        final chunks = <StreamingChunk>[];
        await service
            .streamMessage(
              modelId: 'openai/gpt-4o',
              messages: const [ChatMessage(role: 'user', content: 'hello')],
              cancelToken: cancelToken,
            )
            .forEach(chunks.add)
            .timeout(const Duration(seconds: 5));

        expect(adapter.fetchCount, 0, reason: 'Dio rejects it before dispatch');
        expect(chunks, isEmpty);
        expect(
          lines.where(
            (line) =>
                line.contains('event=${LogEvents.apiProviderFailed.id}') ||
                line.contains('event=${LogEvents.apiProviderDegraded.id}'),
          ),
          isEmpty,
        );
      },
    );

    test('cancel logs no provider failure event', () async {
      final lines = <String>[];
      final logger = AppLogger.instance;
      logger.installSessionSink(lines.add);
      addTearDown(logger.clearSessionSink);

      final adapter = _CancelRecordingAdapter(holdHeaders: true);
      final dio = Dio()..httpClientAdapter = adapter;
      addTearDown(() => dio.close(force: true));
      final service = OpenRouterService(apiKey: 'k', dio: dio);
      final cancelToken = CancelToken();

      await _consumeUntilCancelled(
        stream: service.streamMessage(
          modelId: 'openai/gpt-4o',
          messages: const [ChatMessage(role: 'user', content: 'hello')],
          cancelToken: cancelToken,
        ),
        adapter: adapter,
        cancelToken: cancelToken,
      );

      expect(
        lines.where(
          (line) => line.contains('event=${LogEvents.apiProviderFailed.id}'),
        ),
        isEmpty,
      );
      expect(
        lines.where(
          (line) => line.contains('event=${LogEvents.apiProviderDegraded.id}'),
        ),
        isEmpty,
        reason: 'a cancel must not schedule a retry',
      );
    });
  });

  group('OpenAI streamMessage cancellation', () {
    test(
      'cancel before response headers aborts the upstream request',
      () async {
        final adapter = _CancelRecordingAdapter(holdHeaders: true);
        final dio = Dio()..httpClientAdapter = adapter;
        addTearDown(() => dio.close(force: true));
        final service = OpenAIService(apiKey: 'k', dio: dio);
        final cancelToken = CancelToken();

        final outcome = await _consumeUntilCancelled(
          stream: service.streamMessage(
            modelId: 'gpt-4o',
            messages: const [OpenAIChatMessage(role: 'user', content: 'hello')],
            cancelToken: cancelToken,
          ),
          adapter: adapter,
          cancelToken: cancelToken,
        );

        expect(adapter.cancelCount, 1);
        expect(outcome.error, isNull);
        expect(outcome.chunks, isEmpty);
        expect(outcome.closedQuietly, isTrue);
      },
    );

    test('cancel mid-stream aborts the upstream request', () async {
      final adapter = _CancelRecordingAdapter();
      final dio = Dio()..httpClientAdapter = adapter;
      addTearDown(() => dio.close(force: true));
      final service = OpenAIService(apiKey: 'k', dio: dio);
      final cancelToken = CancelToken();

      final pending = _consumeUntilCancelled(
        stream: service.streamMessage(
          modelId: 'gpt-4o',
          messages: const [OpenAIChatMessage(role: 'user', content: 'hello')],
          cancelToken: cancelToken,
        ),
        adapter: adapter,
        cancelToken: cancelToken,
        cancelAfterFirstChunk: true,
      );
      await adapter.dispatched.future;
      adapter.emit(_contentEvent);
      final outcome = await pending;

      expect(adapter.cancelCount, 1);
      expect(outcome.error, isNull);
      expect(outcome.closedQuietly, isTrue);
    });
  });

  group('Gemini streamMessage cancellation', () {
    test(
      'cancel before response headers aborts the upstream request',
      () async {
        final adapter = _CancelRecordingAdapter(holdHeaders: true);
        final dio = Dio()..httpClientAdapter = adapter;
        addTearDown(() => dio.close(force: true));
        final service = GeminiService(apiKey: 'k', dio: dio);
        final cancelToken = CancelToken();

        final outcome = await _consumeUntilCancelled(
          stream: service.streamMessage(
            modelId: 'gemini-2.0-flash',
            messages: const [GeminiChatMessage(role: 'user', content: 'hello')],
            cancelToken: cancelToken,
          ),
          adapter: adapter,
          cancelToken: cancelToken,
        );

        expect(adapter.cancelCount, 1);
        expect(outcome.error, isNull);
        expect(outcome.chunks, isEmpty);
        expect(outcome.closedQuietly, isTrue);
      },
    );

    test('cancel mid-stream aborts the upstream request', () async {
      final adapter = _CancelRecordingAdapter();
      final dio = Dio()..httpClientAdapter = adapter;
      addTearDown(() => dio.close(force: true));
      final service = GeminiService(apiKey: 'k', dio: dio);
      final cancelToken = CancelToken();

      final pending = _consumeUntilCancelled(
        stream: service.streamMessage(
          modelId: 'gemini-2.0-flash',
          messages: const [GeminiChatMessage(role: 'user', content: 'hello')],
          cancelToken: cancelToken,
        ),
        adapter: adapter,
        cancelToken: cancelToken,
        cancelAfterFirstChunk: true,
      );
      await adapter.dispatched.future;
      adapter.emit(_geminiContentEvent);
      final outcome = await pending;

      expect(adapter.cancelCount, 1);
      expect(outcome.error, isNull);
      expect(outcome.closedQuietly, isTrue);
    });
  });

  group('Self-hosted streamMessage cancellation', () {
    test(
      'cancel before response headers aborts the upstream request',
      () async {
        final adapter = _CancelRecordingAdapter(holdHeaders: true);
        final dio = Dio()..httpClientAdapter = adapter;
        addTearDown(() => dio.close(force: true));
        final service = SelfHostedService(
          baseUrl: 'https://self.hosted.invalid/v1',
          dio: dio,
        );
        final cancelToken = CancelToken();

        final outcome = await _consumeUntilCancelled(
          stream: service.streamMessage(
            modelId: 'llama',
            messages: const [
              {'role': 'user', 'content': 'hello'},
            ],
            cancelToken: cancelToken,
          ),
          adapter: adapter,
          cancelToken: cancelToken,
        );

        expect(adapter.cancelCount, 1);
        expect(outcome.error, isNull);
        expect(outcome.chunks, isEmpty);
        expect(outcome.closedQuietly, isTrue);
      },
    );

    test('cancel mid-stream aborts the upstream request', () async {
      final adapter = _CancelRecordingAdapter();
      final dio = Dio()..httpClientAdapter = adapter;
      addTearDown(() => dio.close(force: true));
      final service = SelfHostedService(
        baseUrl: 'https://self.hosted.invalid/v1',
        dio: dio,
      );
      final cancelToken = CancelToken();

      final pending = _consumeUntilCancelled(
        stream: service.streamMessage(
          modelId: 'llama',
          messages: const [
            {'role': 'user', 'content': 'hello'},
          ],
          cancelToken: cancelToken,
        ),
        adapter: adapter,
        cancelToken: cancelToken,
        cancelAfterFirstChunk: true,
      );
      await adapter.dispatched.future;
      adapter.emit(_contentEvent);
      final outcome = await pending;

      expect(adapter.cancelCount, 1);
      expect(outcome.error, isNull);
      expect(outcome.closedQuietly, isTrue);
    });
  });
}
