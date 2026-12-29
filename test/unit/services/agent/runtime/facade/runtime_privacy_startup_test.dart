// SPDX-License-Identifier: MIT
import 'dart:async';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/data/runtime/agent_runtime_api.dart';
import 'package:unboundchat/features/chat/data/repositories/conversation_repository_impl.dart';
import 'package:unboundchat/features/chat/data/repositories/message_repository_impl.dart';
import 'package:unboundchat/services/agent/runtime/session/drift_session_store.dart';
import 'package:unboundchat/services/privacy/ai_transfer_client_admission.dart';
import '../../../../../helpers/test_database.dart';
import '../../../../../helpers/runtime_privacy_fixture.dart';
import 'runtime_facade_harness.dart';

void main() {
  for (final dispose in [false, true]) {
    for (final dispatched in [false, true]) {
      test(
        'terminal turn title ${dispatched ? 'joins dispatched effect' : 'cancels held preparation'} on ${dispose ? 'disposal' : 'Stop'}',
        () async {
          final db = createTestDatabase();
          addTearDown(db.close);
          final barrier = LocalDataWorkAdmissionBarrier(db.localDataIdentity);
          final policy = RuntimePrivacyFixture(
            db.localDataIdentity,
            barrier: barrier,
          );
          final conversations = ConversationRepositoryImpl(db);
          final conversation = await conversations.createConversation(
            title: 'Synthetic title',
          );
          final entered = Completer<void>();
          final late = Completer<void>();
          final titleDone = Completer<void>();
          var delegateCalls = 0;
          final model = ScriptedModel([textReply('Synthetic answer')]);
          final facade = buildHarnessFacade(
            db: db,
            sessions: DriftSessionStore(db),
            runs: AgentRunRepository(db),
            messages: MessageRepositoryImpl(db),
            conversations: conversations,
            model: model,
            gateway: CountingGateway(),
            barrier: barrier,
            privacyPolicy: policy.read,
            onOwnedTitle: (_, _, _, _, _, captured, current, signal) async {
              expect(captured.isCurrent, isTrue);
              expect(current(), isTrue);
              if (dispatched) delegateCalls++;
              entered.complete();
              try {
                if (dispatched) {
                  await late
                      .future; // An already-dispatched effect must be joined.
                } else {
                  await Future.any<void>([late.future, signal]);
                  if (current()) delegateCalls++;
                }
              } finally {
                titleDone.complete();
              }
            },
          );
          addTearDown(facade.dispose);
          await facade.send(
            RuntimeSendRequest(
              conversationId: conversation.id,
              isNewConversation: true,
              text: 'Synthetic input',
              model: harnessModel,
              identity: db.localDataIdentity,
            ),
          );
          await entered.future.timeout(const Duration(seconds: 2));
          await facade
              .watchTurn(conversation.id)
              .firstWhere((state) => !state.active)
              .timeout(const Duration(seconds: 2));
          expect(facade.isTurnActive(conversation.id), isFalse);
          expect(facade.hasActiveTurns, isTrue);
          Future<void>? stopped;
          if (dispose) {
            facade.dispose();
          } else {
            stopped = facade.stop(conversation.id);
          }
          var drained = false;
          final draining = barrier.closeAndWait().then((_) => drained = true);
          await Future<void>.delayed(Duration.zero);
          if (dispatched) {
            expect(titleDone.isCompleted, isFalse);
            expect(drained, isFalse);
            expect(facade.hasActiveTurns, isTrue);
            late.complete();
          } else {
            await titleDone.future.timeout(const Duration(seconds: 2));
            expect(delegateCalls, 0);
            late.completeError(StateError('Synthetic late title lookup'));
          }
          await stopped;
          await draining.timeout(const Duration(seconds: 2));
          expect(delegateCalls, dispatched ? 1 : 0);
          expect(facade.hasActiveTurns, isFalse);
        },
      );
    }
  }
  for (final partitionClose in [false, true]) {
    test(
      'held real policy read settles ${partitionClose ? 'partition closure' : 'Stop'} before late failure',
      () async {
        final db = createTestDatabase();
        addTearDown(db.close);
        final barrier = LocalDataWorkAdmissionBarrier(db.localDataIdentity);
        final gate = Completer<SharedPreferences>();
        final entered = Completer<void>();
        final fixture = RuntimePrivacyFixture(
          db.localDataIdentity,
          barrier: barrier,
          preferences: gate.future,
        );
        final conversations = ConversationRepositoryImpl(db);
        final conversation = await conversations.createConversation(
          title: 'Synthetic policy startup',
        );
        final model = ScriptedModel([textReply('must not dispatch')]);
        final facade = buildHarnessFacade(
          db: db,
          sessions: DriftSessionStore(db),
          runs: AgentRunRepository(db),
          messages: MessageRepositoryImpl(db),
          conversations: conversations,
          model: model,
          gateway: CountingGateway(),
          barrier: barrier,
          privacyPolicy: (identity) {
            entered.complete();
            return fixture.read(identity);
          },
        );
        addTearDown(facade.dispose);
        final sending = facade.send(
          RuntimeSendRequest(
            conversationId: conversation.id,
            isNewConversation: false,
            text: 'Synthetic input',
            model: harnessModel,
            identity: db.localDataIdentity,
          ),
        );
        await entered.future.timeout(const Duration(seconds: 2));
        if (partitionClose) {
          await barrier.closeAndWait().timeout(const Duration(seconds: 2));
        } else {
          await facade
              .stop(conversation.id)
              .timeout(const Duration(seconds: 2));
        }
        await sending.timeout(const Duration(seconds: 2));
        expect(model.seen, isEmpty);
        expect(await db.select(db.agentRuns).get(), isEmpty);
        expect(facade.hasActiveTurns, isFalse);
        gate.completeError(StateError('Synthetic late preferences failure'));
        await Future<void>.delayed(Duration.zero);
        expect(model.seen, isEmpty);
      },
    );
  }
  test(
    'saved true unsupported actual recipient refuses before content rows',
    () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final db = createTestDatabase();
      addTearDown(db.close);
      final fixture = RuntimePrivacyFixture(
        db.localDataIdentity,
        enabled: true,
      );
      final conversations = ConversationRepositoryImpl(db);
      final conversation = await conversations.createConversation(
        title: 'Synthetic recipient',
      );
      final model = ScriptedModel([textReply('must not dispatch')]);
      final facade = buildHarnessFacade(
        db: db,
        sessions: DriftSessionStore(db),
        runs: AgentRunRepository(db),
        messages: MessageRepositoryImpl(db),
        conversations: conversations,
        model: model,
        gateway: CountingGateway(),
        privacyPolicy: fixture.read,
      );
      addTearDown(facade.dispose);
      final result = await facade.send(
        RuntimeSendRequest(
          conversationId: conversation.id,
          isNewConversation: false,
          text: 'Synthetic input',
          model: harnessModel,
          identity: db.localDataIdentity,
        ),
      );
      expect(result.status, RuntimeSendStatus.blockedConsent);
      expect(logs.join(), contains('event=agent.orchestrator_run.blocked'));
      expect(logs.join(), contains('reason=retention_unavailable'));
      expect(
        logs.join(),
        contains('errorCode=ai_transfer_retention_unavailable'),
      );
      expect(
        logs.join(),
        isNot(contains('event=agent.orchestrator_run.failed')),
      );
      expect(
        result.admissionFailure,
        AiTransferAdmissionFailure.retentionUnavailable,
      );
      expect(model.seen, isEmpty);
      expect(await db.select(db.agentRuns).get(), isEmpty);
      expect(await db.select(db.messages).get(), isEmpty);
    },
  );
}
