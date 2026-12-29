// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/database/tables.dart' as tables;
import 'package:unboundchat/features/chat/domain/repositories/message_repository.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/models/domain/model_settings.dart';
import 'package:unboundchat/services/api/gemini_service.dart';
import 'package:unboundchat/services/api/openai_service.dart';
import 'package:unboundchat/services/api/openrouter_service.dart';
import 'package:unboundchat/services/api/self_hosted_service.dart';
import 'package:unboundchat/services/api/streaming_chunk.dart';
import 'package:unboundchat/services/chat/chat_streaming_service.dart';
import 'package:unboundchat/services/chat/streaming/streaming_orchestrator.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

const _privateProse = 'my diagnosis is a private medical condition';
const _providerMessage = 'Invalid prompt: $_privateProse';

class _MessageRepository extends Mock implements MessageRepository {}

class _ErrorAdapter implements HttpClientAdapter {
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async => ResponseBody.fromString(
    jsonEncode({
      'error': {'message': _providerMessage},
    }),
    400,
    headers: {
      Headers.contentTypeHeader: ['application/json'],
    },
  );

  @override
  void close({bool force = false}) {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  for (final provider in ['self_hosted', 'openrouter', 'gemini', 'openai']) {
    test(
      '$provider keeps UI handling and excludes prose from logs and full export',
      () async {
        final lines = <String>[];
        AppLogger.instance.installSessionSink(lines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final cleanedUp = Completer<void>();
        final factory = Provider<StreamingOrchestrator>(
          (ref) => StreamingOrchestrator(
            ref: ref,
            cleanupSession: (_) => cleanedUp.complete(),
            fetchAndStoreCost:
                ({
                  required generationId,
                  required messageId,
                  required conversationId,
                  required apiKeyHash,
                  required originIdentity,
                  required persistMessageCost,
                  knownGenerationInfo,
                  modelId,
                  streamedUsage,
                }) async => null,
          ),
        );
        final container = ProviderContainer();
        addTearDown(container.dispose);
        // The listener is independent of dispatch. Self-hosted settlement has
        // no billing I/O; every exception branch uses the real listener.
        const model = UnifiedModel(
          id: 'endpoint/model',
          name: 'Local model',
          provider: ApiProviderType.selfHosted,
        );
        final session = StreamingSession(
          conversationId: 1,
          assistantMessageId: 2,
          model: model,
        );
        addTearDown(session.dispose);
        final repo = _MessageRepository();
        when(
          () => repo.updateStatus(2, tables.MessageStatus.failed),
        ).thenAnswer((_) async => true);
        final dio = Dio()..httpClientAdapter = _ErrorAdapter();
        addTearDown(dio.close);
        final hosted = SelfHostedService(
          baseUrl: 'https://llm.invalid/v1',
          dio: dio,
        );
        final stream = switch (provider) {
          'self_hosted' => hosted.streamMessage(
            modelId: 'model',
            messages: const [
              {'role': 'user', 'content': _privateProse},
            ],
          ),
          'openrouter' => Stream<StreamingChunk>.error(
            OpenRouterException(
              _providerMessage,
              code: ApiErrorCode.invalidRequest,
              statusCode: 400,
            ),
          ),
          'gemini' => Stream<StreamingChunk>.error(
            GeminiException(
              _providerMessage,
              code: 'invalid_request',
              statusCode: 400,
            ),
          ),
          _ => Stream<StreamingChunk>.error(
            OpenAIException(
              _providerMessage,
              code: 'api_error',
              statusCode: 400,
            ),
          ),
        };
        container
            .read(factory)
            .attachChunkListener(
              stream: stream,
              session: session,
              messageRepo: repo,
              model: model,
              modelSettings: ModelSettings.defaults(),
              tools: null,
              webSearchEnabled: false,
              conversationId: 1,
            );
        await cleanedUp.future;
        expect(session.error, switch (provider) {
          'openrouter' =>
            'Invalid request. Please try again with different settings.',
          'openai' => 'Streaming failed',
          _ => _providerMessage,
        });
        verify(
          () => repo.updateStatus(2, tables.MessageStatus.failed),
        ).called(1);
        final failure = lines.singleWhere(
          (line) => line.contains('event=chat.api_request.failed'),
        );
        expect(lines.join('\n'), isNot(contains(_privateProse)));
        expect(
          failure,
          contains(
            provider == 'openai'
                ? 'errorCode=provider_api_error'
                : 'errorCode=provider_invalid_request',
          ),
        );
        if (provider != 'openai') expect(failure, contains('statusCode=400'));
        expect(failure, contains('errorType='));

        // Replay the exact formatted durable entries through the full exporter.
        final directory = await Directory(
          'build',
        ).createTemp('provider-privacy-');
        addTearDown(() => directory.delete(recursive: true));
        final file = File('${directory.path}/app_logs.txt');
        await file.writeAsString(lines.join('\n'));
        final exported = await AppLogger.forTesting(
          logFile: file,
        ).getLogContent();
        expect(exported, contains('event=chat.api_request.failed'));
        if (provider != 'openai') expect(exported, contains('statusCode=400'));
        expect(exported, isNot(contains(_privateProse)));
      },
    );
  }
}
