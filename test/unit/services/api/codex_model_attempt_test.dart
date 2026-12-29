// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/agent/runtime/provider/model_attempt_stream.dart';
import 'package:unboundchat/services/agent/runtime/provider/model_attempt_trace.dart';
import 'package:unboundchat/services/agent/runtime/loop/model_call_runner.dart';
import 'package:unboundchat/services/agent/trace/agent_trace.dart';
import 'package:unboundchat/services/agent/trace/agent_tool_fault.dart';
import 'package:unboundchat/services/api/api_logging_interceptor.dart';
import 'package:unboundchat/services/api/codex_auth_service.dart';
import 'package:unboundchat/services/api/codex_service.dart';
import 'package:unboundchat/services/api/openrouter_service.dart';
import 'package:unboundchat/services/api/streaming_chunk.dart';
import 'package:unboundchat/services/logging/log_events.dart';

import '../../../helpers/service_failure_logs.dart';
import '../agent/runtime/provider/provider_attempt_fixtures.dart';

class _Auth extends Fake implements CodexAuthService {
  @override
  Future<CodexCredentials> validCredentials() async =>
      CodexCredentials(accessToken: 'synthetic', refreshToken: 'synthetic');
}

class _Replies implements HttpClientAdapter {
  _Replies(this.reply);
  final ResponseBody Function(int) reply;
  int calls = 0;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async => reply(++calls);

  @override
  void close({bool force = false}) {}
}

void _emit(StreamController<Uint8List> source, Map<String, Object?> event) {
  source.add(Uint8List.fromList(utf8.encode('data: ${jsonEncode(event)}\n\n')));
}

void main() {
  ResponseBody completed({int? reasoningTokens}) => ResponseBody.fromString(
    'data: ${jsonEncode({'type': 'response.output_text.delta', 'delta': 'done'})}\n\n'
    'data: ${jsonEncode({
      'type': 'response.completed',
      'response': {
        'usage': {
          'input_tokens': 20,
          'output_tokens': 9,
          'output_tokens_details': {'reasoning_tokens': reasoningTokens},
        },
      },
    })}\n\n',
    200,
  );

  test('Codex completed response closes the attempt', () async {
    final dio = Dio()..httpClientAdapter = _Replies((_) => completed());
    addTearDown(() => dio.close(force: true));
    final cancel = Completer<void>();
    addTearDown(() {
      if (!cancel.isCompleted) cancel.complete();
    });
    final chunks = await modelAttemptStream(
      () => CodexService(
        auth: _Auth(),
        dio: dio,
      ).streamMessage(modelId: 'gpt-test', messages: const []),
      cancelToken: CancelToken(),
      cancelled: cancel.future,
    ).toList().timeout(const Duration(seconds: 2));
    expect(chunks.last.finishReason, 'stop');
  });

  for (final status in [401, 403, 429, 500]) {
    test('Codex HTTP $status reaches retry owner and trace', () async {
      final adapter = _Replies(
        (n) => n == 1
            ? ResponseBody.fromString(
                '{"error":{"message":"synthetic"}}',
                status,
                headers: {
                  'retry-after': ['7'],
                },
              )
            : completed(),
      );
      final dio = Dio()..httpClientAdapter = adapter;
      addTearDown(() => dio.close(force: true));
      final service = CodexService(auth: _Auth(), dio: dio);
      final trace = ProviderAttemptTrace();
      final waits = <Duration>[];
      final pending = callProvider(
        service,
        trace: trace,
        delay: (wait) async => waits.add(wait),
      );
      if (status == 401 || status == 403) {
        await expectLater(
          pending,
          throwsA(
            isA<ModelCallFailure>().having(
              (e) => e.kind,
              'kind',
              ModelCallFailureKind.auth,
            ),
          ),
        );
        expect(adapter.calls, 1);
        expect(waits, isEmpty);
      } else {
        expect((await pending).text, 'done');
        expect(adapter.calls, 2);
        expect(waits, [const Duration(seconds: 7)]);
      }
      final result = trace.records.firstWhere(
        (r) => r.kind == AgentTraceKind.modelResult,
      );
      expect(result.faultCode, status >= 500 ? 'http_5xx' : 'http_$status');
    });
  }

  for (final keyRefused in [false, true]) {
    final refusal = keyRefused ? 'key-refusal' : 'bare';
    test('Codex streamed $refusal 403 logs one classified HTTP row', () async {
      final lines = captureServiceFailureLogs();
      // An injected client carries the production Codex origin itself.
      final dio =
          Dio(BaseOptions(baseUrl: 'https://chatgpt.com/backend-api/codex'))
            ..httpClientAdapter = _Replies(
              (_) => ResponseBody.fromString(
                keyRefused
                    ? '{"error":{"code":"invalid_api_key",'
                          '"message":"PRIVATE_BODY"}}'
                    : '<html>PRIVATE_BODY</html>',
                403,
              ),
            );
      addTearDown(() => dio.close(force: true));
      ApiLoggingInterceptor.debugForceAttach = true;
      addTearDown(() => ApiLoggingInterceptor.debugForceAttach = false);
      final service = CodexService(auth: _Auth(), dio: dio);
      ApiLoggingInterceptor.debugForceAttach = false;
      await expectLater(
        service
            .streamMessage(modelId: 'gpt-test', messages: const [])
            .drain<void>(),
        throwsA(isA<DioException>()),
      );
      final failed = lines.where(
        (line) => line.contains('event=${LogEvents.apiProviderFailed.id} '),
      );
      expect(failed, hasLength(1), reason: lines.join('\n'));
      expect(
        failed.single,
        contains(
          'operation=http_request method=post host=chatgpt '
          'path=codex_responses statusCode=403 ',
        ),
      );
      expect(
        failed.single,
        contains(
          keyRefused
              ? 'reason=provider_key_rejected'
              : 'reason=http_access_denied',
        ),
      );
      expect(
        failed.single,
        contains(
          keyRefused
              ? 'errorCode=provider_authentication_failed'
              : 'errorCode=provider_api_error',
        ),
      );
      expect(lines.join('\n'), isNot(contains('PRIVATE_BODY')));
    });
  }

  test(
    'Codex repeated 429s stay within four attempts and three minutes',
    () async {
      final adapter = _Replies(
        (_) => ResponseBody.fromString(
          '{}',
          429,
          headers: {
            'retry-after': ['60'],
          },
        ),
      );
      final dio = Dio()..httpClientAdapter = adapter;
      addTearDown(() => dio.close(force: true));
      final waits = <Duration>[];
      await expectLater(
        callProvider(
          CodexService(auth: _Auth(), dio: dio),
          maxAttempts: 10,
          delay: (wait) async => waits.add(wait),
        ),
        throwsA(isA<ModelCallFailure>()),
      );
      expect(adapter.calls, 4);
      expect(waits, List.filled(3, const Duration(seconds: 60)));
    },
  );

  test('Codex reasoning token usage reaches the attempt trace', () async {
    final dio = Dio()
      ..httpClientAdapter = _Replies((_) => completed(reasoningTokens: 6));
    addTearDown(() => dio.close(force: true));
    final trace = ProviderAttemptTrace();
    final result = await callProvider(
      CodexService(auth: _Auth(), dio: dio),
      trace: trace,
    );
    expect(result.usage!.completionTokens, 9);
    expect(trace.records.last.data['reasoningTokens'], 6);
  });

  for (final (code, status, fault) in [
    ('insufficient_quota', 429, 'quota_exhausted'),
    ('context_length_exceeded', 400, 'model_context_overflow'),
  ]) {
    test('Codex decodes streamed HTTP error code $code', () async {
      final dio = Dio()
        ..httpClientAdapter = _Replies(
          (_) => ResponseBody.fromString(
            jsonEncode({
              'error': {'code': code},
            }),
            status,
          ),
        );
      addTearDown(() => dio.close(force: true));
      await expectLater(
        CodexService(
          auth: _Auth(),
          dio: dio,
        ).streamMessage(modelId: 'gpt-test', messages: const []).drain<void>(),
        throwsA(
          isA<DioException>()
              .having((e) => e.response?.statusCode, 'status', status)
              .having(modelFaultCode, 'fault', fault),
        ),
      );
    });
  }

  for (final type in [
    DioExceptionType.connectionError,
    DioExceptionType.cancel,
    DioExceptionType.receiveTimeout,
    DioExceptionType.sendTimeout,
    DioExceptionType.badCertificate,
  ]) {
    test('Codex keeps transport type $type', () async {
      final dio = Dio()
        ..interceptors.add(
          InterceptorsWrapper(
            onRequest: (options, handler) {
              handler.reject(
                DioException(
                  requestOptions: options,
                  type: type,
                  error: type == DioExceptionType.cancel
                      ? const SocketException('synthetic cancellation reason')
                      : null,
                ),
              );
            },
          ),
        );
      addTearDown(() => dio.close(force: true));
      await expectLater(
        CodexService(
          auth: _Auth(),
          dio: dio,
        ).streamMessage(modelId: 'gpt-test', messages: const []).drain<void>(),
        throwsA(
          isA<DioException>().having((e) => e.type, 'type', type).having(
            modelFaultCode,
            'fault',
            switch (type) {
              DioExceptionType.cancel => AgentFaultCode.cancelled,
              DioExceptionType.receiveTimeout ||
              DioExceptionType.sendTimeout => AgentFaultCode.timeout,
              DioExceptionType.badCertificate => AgentFaultCode.tlsFailed,
              _ => AgentFaultCode.networkUnreachable,
            },
          ),
        ),
      );
    });
  }

  for (final itemsOnly in [false, true]) {
    testWidgets(
      'Codex ${itemsOnly ? 'new function items' : 'argument deltas'} keep a 120s tool stream alive',
      (tester) async {
        final source = StreamController<Uint8List>(sync: true);
        final dio = Dio()
          ..httpClientAdapter = _Replies(
            (_) => ResponseBody(source.stream, 200),
          );
        final service = CodexService(auth: _Auth(), dio: dio);
        final token = CancelToken();
        final cancelled = Completer<void>();
        final errors = <Object>[];
        final chunks = <StreamingChunk>[];
        var progress = 0;
        var done = false;
        modelAttemptStream(
          () => service.streamMessage(
            modelId: 'gpt-test',
            messages: const [ChatMessage(role: 'user', content: 'test')],
            cancelToken: token,
          ),
          cancelToken: token,
          cancelled: cancelled.future,
          onProgress: () => progress++,
        ).listen(chunks.add, onError: errors.add, onDone: () => done = true);
        await tester.pump();
        for (var n = 0; n < 12; n++) {
          await tester.pump(const Duration(seconds: 10));
          _emit(
            source,
            itemsOnly
                ? {
                    'type': 'response.output_item.added',
                    'item': {
                      'id': 'fc_$n',
                      'type': 'function_call',
                      if (n.isEven) 'name': 'lookup',
                    },
                  }
                : {
                    'type': 'response.function_call_arguments.delta',
                    'item_id': 'fc_1',
                    'output_index': 0,
                    'delta': ' ',
                  },
          );
          await tester.pump();
        }
        expect(errors, isEmpty);
        expect(token.isCancelled, isFalse);
        expect(progress, 12);
        expect(chunks, isEmpty, reason: 'Progress must not change chat output');
        cancelled.complete();
        await tester.pump();
        unawaited(source.close());
        await tester.pump(const Duration(seconds: 5));
        expect(errors.single, isA<ModelAttemptCancelled>());
        expect(token.isCancelled, isTrue);
        expect(done, isTrue);
        dio.close(force: true);
      },
    );
  }

  testWidgets('Codex truly silent 91s stream stalls', (tester) async {
    final source = StreamController<Uint8List>(sync: true);
    final dio = Dio()
      ..httpClientAdapter = _Replies((_) => ResponseBody(source.stream, 200));
    final service = CodexService(auth: _Auth(), dio: dio);
    final token = CancelToken();
    final errors = <Object>[];
    modelAttemptStream(
      () => service.streamMessage(
        modelId: 'gpt-test',
        messages: const [],
        cancelToken: token,
      ),
      cancelToken: token,
      cancelled: Completer<void>().future,
    ).listen((_) {}, onError: errors.add);
    await tester.pump();
    await tester.pump(const Duration(seconds: 91));
    expect(errors.single, isA<ModelStalledException>());
    expect(token.isCancelled, isTrue);
    unawaited(source.close());
    await tester.pump(const Duration(seconds: 5));
    dio.close(force: true);
  });
}
