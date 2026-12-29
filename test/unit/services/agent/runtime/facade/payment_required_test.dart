// SPDX-License-Identifier: MIT
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/data/runtime/agent_runtime_api.dart';
import 'package:unboundchat/features/chat/data/repositories/conversation_repository_impl.dart';
import 'package:unboundchat/features/chat/data/repositories/message_repository_impl.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';
import 'package:unboundchat/services/agent/runtime/session/drift_session_store.dart';
import 'package:unboundchat/services/api/openrouter/openrouter_client.dart';
import 'package:unboundchat/services/api/openai_service.dart';
import 'package:unboundchat/services/api/gemini_service.dart';
import 'package:unboundchat/services/api/self_hosted_service.dart';

import '../../../../../helpers/test_database.dart';
import 'runtime_facade_harness.dart';

void main() {
  final request = RequestOptions(path: '/synthetic');
  final errors = <String, Object>{
    'OpenRouter': OpenRouterException(
      'synthetic',
      code: ApiErrorCode.paymentRequired,
      statusCode: 402,
    ),
    'OpenAI': OpenAIException('synthetic', code: 'api_error', statusCode: 402),
    'Gemini': GeminiException('synthetic', code: 'api_error', statusCode: 402),
    'self-hosted': SelfHostedException(
      'synthetic',
      code: 'api_error',
      statusCode: 402,
    ),
    'HTTP': DioException(
      requestOptions: request,
      response: Response(requestOptions: request, statusCode: 402),
      type: DioExceptionType.badResponse,
    ),
    'wrapped': DioException(
      requestOptions: request,
      error: OpenAIException('synthetic', statusCode: 402),
    ),
    'free-tier': OpenRouterException(
      'synthetic',
      code: ApiErrorCode.freeTierExhausted,
      statusCode: 402,
    ),
  };
  for (final entry in errors.entries) {
    test(
      '${entry.key} 402 gives an actionable chat notice and diagnostic code',
      () async {
        final db = createTestDatabase();
        addTearDown(db.close);
        final messages = MessageRepositoryImpl(db);
        final conversations = ConversationRepositoryImpl(db);
        final model = ScriptedModel([() => Stream.error(entry.value)]);
        final logs = <String>[];
        final previousPrint = debugPrint;
        debugPrint = (message, {wrapWidth}) {
          if (message != null) logs.add(message);
        };
        addTearDown(() => debugPrint = previousPrint);
        final facade = buildHarnessFacade(
          db: db,
          sessions: DriftSessionStore(db),
          runs: AgentRunRepository(db),
          messages: messages,
          conversations: conversations,
          model: model,
          gateway: CountingGateway(),
        );
        addTearDown(facade.dispose);
        final chat = await conversations.createConversation(
          title: 'Credit test',
        );
        final sent = await facade.send(
          RuntimeSendRequest(
            conversationId: chat.id,
            isNewConversation: true,
            text: 'Hello',
            model: harnessModel,
            identity: db.localDataIdentity,
          ),
        );
        await facade
            .watchTurn(chat.id)
            .firstWhere(
              (state) => !state.active && state.lastStopReason != null,
            );
        final row = (await messages.getMessage(sent.assistantMessageId!))!;
        final free = entry.key == 'free-tier';
        final expected = free
            ? AppLocalizationsEn().freeTierExhaustedError
            : AppLocalizationsEn().modelVerifyNoCredit;
        expect(row.status, MessageStatus.failed);
        expect(row.content, expected);
        final run = (await db.select(db.agentRuns).get()).single;
        expect(run.resultMarkdown, expected);
        expect(model.seen, hasLength(1));
        final degraded = logs.where(
          (line) =>
              line.contains('agent.runtime_observation.degraded') &&
              line.contains('origin=turn_work_budget'),
        );
        expect(degraded, isNotEmpty);
        for (final line in degraded) {
          expect(
            line,
            contains(
              'errorCode=provider_${free ? 'free_tier_exhausted' : 'payment_required'}',
            ),
          );
          expect(line, isNot(contains('unknown_agent')));
        }
      },
    );
  }
}
