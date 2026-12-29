// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/data/runtime/agent_runtime_api.dart';
import 'package:unboundchat/features/agent/domain/runtime/turn_event.dart';
import 'package:unboundchat/features/agent/presentation/widgets/runtime_v2/runtime_turn_phase.dart';
import 'package:unboundchat/features/agent/presentation/widgets/runtime_v2/runtime_activity_labels.dart';
import 'package:unboundchat/features/chat/data/repositories/conversation_repository_impl.dart';
import 'package:unboundchat/features/chat/data/repositories/message_repository_impl.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';
import 'package:unboundchat/services/agent/runtime/session/drift_session_store.dart';
import 'package:unboundchat/services/api/openrouter/openrouter_client.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../../../../helpers/test_database.dart';
import 'runtime_facade_harness.dart';

void main() {
  for (final scenario in [
    'invalid',
    'context',
    'attachment',
    'not_in_catalog',
    'upstream_not_found',
    'provider_not_found',
  ]) {
    final unavailable = const {
      'not_in_catalog',
      'upstream_not_found',
      'provider_not_found',
    }.contains(scenario);
    final oversized = scenario == 'context';
    final attachment = scenario == 'attachment';
    test(
      'free-tier refusal survives into the visible row and saved run: scenario=$scenario',
      () async {
        final db = createTestDatabase();
        addTearDown(db.close);
        final messages = MessageRepositoryImpl(db);
        final conversations = ConversationRepositoryImpl(db);
        final model = ScriptedModel([
          () => Stream.error(
            OpenRouterException(
              'Invalid chat messages',
              code: scenario == 'provider_not_found'
                  ? ApiErrorCode.modelNotFound
                  : attachment
                  ? 'free_tier_attachment_limit'
                  : oversized
                  ? ApiErrorCode.contextLength
                  : ApiErrorCode.freeTierBadRequest,
              reasonDetail: unavailable ? scenario : null,
              rejectionReason: unavailable
                  ? 'model_unavailable'
                  : attachment
                  ? 'attachment_total_size'
                  : oversized
                  ? 'input_limit'
                  : 'messages_invalid',
              statusCode: scenario == 'provider_not_found'
                  ? 404
                  : unavailable
                  ? 403
                  : 400,
            ),
          ),
        ]);
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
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
        final chat = await conversations.createConversation(title: 'Free chat');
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
        final row = await messages.getMessage(sent.assistantMessageId!);
        expect(row!.status, MessageStatus.failed);
        // Nothing is condensed on the free tier, so the row says what to do.
        expect(
          row.content,
          unavailable
              ? 'This model is no longer available. Choose another model.'
              : attachment
              ? AppLocalizationsEn().chatContextTooLarge
              : oversized
              ? AppLocalizationsEn().runtimeActivityFailedContextFreeTier
              : AppLocalizationsEn().freeTierUnavailableError,
        );
        final run = (await db.select(db.agentRuns).get()).single;
        final metadata = jsonDecode(run.metadata!) as Map;
        expect(
          metadata['statusReason'],
          unavailable
              ? 'modelUnavailable'
              : oversized
              ? 'freeTierContextOverflow'
              : attachment
              ? 'modelFailed'
              : 'freeTierRejected',
        );
        expect(
          runtimeFailureReasonFor(metadata['statusReason'] as String),
          unavailable
              ? RuntimeFailureReason.modelUnavailable
              : attachment
              ? RuntimeFailureReason.model
              : oversized
              ? RuntimeFailureReason.freeTierContext
              : RuntimeFailureReason.freeTierRejected,
        );
        if (unavailable) {
          expect(
            runtimeFailureExplanation(
              AppLocalizationsEn(),
              runtimeFailureReasonFor(metadata['statusReason'] as String),
            ),
            'This model is no longer available. Choose another model.',
          );
        }
        if (oversized) {
          expect(
            runtimeFailureExplanation(
              AppLocalizationsEn(),
              runtimeFailureReasonFor(metadata['statusReason'] as String),
            ),
            AppLocalizationsEn().runtimeActivityFailedContextFreeTier,
          );
          expect(
            logs,
            contains(
              allOf(
                contains('event=agent.context_compaction.degraded'),
                contains('phase=forced_skipped'),
                contains('reason=free_tier'),
              ),
            ),
          );
        }
        expect(model.seen, hasLength(1));
        expect(
          logs.join('\n'),
          contains(
            unavailable
                ? 'errorCode=provider_model_not_found'
                : attachment
                ? 'errorCode=provider_free_tier_attachment_limit'
                : oversized
                ? 'errorCode=provider_context_length_exceeded'
                : 'errorCode=provider_free_tier_bad_request',
          ),
        );
      },
    );
  }

  for (final freeTier in [true, false]) {
    test(
      'a refused credential says whose it was in the row and saved run: freeTier=$freeTier',
      () async {
        final db = createTestDatabase();
        addTearDown(db.close);
        final messages = MessageRepositoryImpl(db);
        final conversations = ConversationRepositoryImpl(db);
        final model = ScriptedModel([
          () => Stream.error(
            OpenRouterException(
              'Invalid API key',
              code: ApiErrorCode.authError,
              statusCode: 401,
              isFreeTierAuthFailure: freeTier,
            ),
          ),
        ]);
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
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
        final chat = await conversations.createConversation(title: 'Key chat');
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
        final l10n = AppLocalizationsEn();
        // The free guest has no key of their own to check.
        final expected = freeTier
            ? l10n.freeTierAppVerificationError
            : l10n.apiKeyRejected;
        final row = await messages.getMessage(sent.assistantMessageId!);
        expect(row!.status, MessageStatus.failed);
        expect(row.content, expected);
        final run = (await db.select(db.agentRuns).get()).single;
        final reason =
            (jsonDecode(run.metadata!) as Map)['statusReason'] as String;
        expect(
          reason,
          freeTier ? 'freeTierAppVerificationFailed' : 'apiKeyRejected',
        );
        // The saved label reads the same as the row.
        expect(
          runtimeFailureExplanation(l10n, runtimeFailureReasonFor(reason)),
          expected,
        );
        expect(
          runtimeFailureReasonFor(reason) == RuntimeFailureReason.auth,
          !freeTier,
        );
        expect(model.seen, hasLength(1));
        expect(
          logs.join('\n'),
          contains('errorCode=provider_authentication_failed'),
        );
      },
    );
  }

  for (final freeTier in [true, false]) {
    test(
      'a failed turn-state cleanup write after a refused credential shows the storage failure: freeTier=$freeTier',
      () async {
        final db = createTestDatabase();
        addTearDown(db.close);
        final messages = MessageRepositoryImpl(db);
        final conversations = ConversationRepositoryImpl(db);
        final model = ScriptedModel([
          () async* {
            // The turn's closing session write fails after the refusal.
            await db.customStatement('''
              CREATE TRIGGER fail_turn_cleanup
              BEFORE UPDATE OF active_turn_run_id ON agent_sessions
              WHEN NEW.active_turn_run_id IS NULL
              BEGIN SELECT RAISE(ABORT, 'synthetic cleanup fault'); END
            ''');
            throw OpenRouterException(
              'Invalid API key',
              code: ApiErrorCode.authError,
              statusCode: 401,
              isFreeTierAuthFailure: freeTier,
            );
          },
        ]);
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
        final chat = await conversations.createConversation(title: 'Key chat');
        final sent = await facade.send(
          RuntimeSendRequest(
            conversationId: chat.id,
            isNewConversation: true,
            text: 'Hello',
            model: harnessModel,
            identity: db.localDataIdentity,
          ),
        );
        final end = await facade
            .watchTurn(chat.id)
            .firstWhere(
              (state) => !state.active && state.lastStopReason != null,
            );
        expect(end.lastStopReason, TurnStopReason.persistenceFailed);
        // Free or paid, the person sees the same storage failure.
        final l10n = AppLocalizationsEn();
        final row = await messages.getMessage(sent.assistantMessageId!);
        expect(row!.status, MessageStatus.failed);
        expect(row.content, l10n.agentRuntimeTurnFailed);
        final run = (await db.select(db.agentRuns).get()).single;
        final reason =
            (jsonDecode(run.metadata!) as Map)['statusReason'] as String;
        expect(reason, 'persistenceFailed');
        expect(runtimeFailureReasonFor(reason), RuntimeFailureReason.storage);
        expect(model.seen, hasLength(1));
      },
    );
  }

  test('a paid context overflow keeps the condensing explanation', () async {
    final db = createTestDatabase();
    addTearDown(db.close);
    final messages = MessageRepositoryImpl(db);
    final conversations = ConversationRepositoryImpl(db);
    final facade = buildHarnessFacade(
      db: db,
      sessions: DriftSessionStore(db),
      runs: AgentRunRepository(db),
      messages: messages,
      conversations: conversations,
      model: ScriptedModel([
        () => Stream.error(
          OpenRouterException(
            'Context too long',
            code: ApiErrorCode.contextLength,
            statusCode: 400,
          ),
        ),
      ]),
      gateway: CountingGateway(),
    );
    addTearDown(facade.dispose);
    final chat = await conversations.createConversation(title: 'Paid chat');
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
        .firstWhere((state) => !state.active && state.lastStopReason != null);
    final row = await messages.getMessage(sent.assistantMessageId!);
    expect(row!.content, AppLocalizationsEn().agentRuntimeTurnFailed);
    final run = (await db.select(db.agentRuns).get()).single;
    final reason = (jsonDecode(run.metadata!) as Map)['statusReason'] as String;
    expect(reason, 'contextOverflow');
    expect(
      runtimeFailureExplanation(
        AppLocalizationsEn(),
        runtimeFailureReasonFor(reason),
      ),
      AppLocalizationsEn().runtimeActivityFailedContext,
    );
  });
}
