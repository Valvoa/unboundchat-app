// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:ui';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/data/runtime/agent_runtime_api.dart';
import 'package:unboundchat/features/agent/domain/runtime/turn_event.dart';
import 'package:unboundchat/features/chat/data/repositories/conversation_repository_impl.dart';
import 'package:unboundchat/features/chat/data/repositories/message_repository_impl.dart';
import 'package:unboundchat/services/agent/runtime/session/drift_session_store.dart';

import '../../../../../helpers/test_database.dart';
import 'runtime_facade_harness.dart';
import '../research/budget_clock.dart';

class _HangingRuns extends AgentRunRepository {
  _HangingRuns(super.db, this.afterTerminal);
  final bool afterTerminal;
  final entered = Completer<void>();
  final release = Completer<void>();
  var calls = 0;
  @override
  Future<bool> markRunTerminalIfActive({
    required int id,
    required AgentRunStatus status,
    String? progressLabel,
    String? resultMarkdown,
    String? errorMessage,
    Map<String, dynamic>? metadataPatch,
    bool clearProgressLabel = true,
  }) async {
    final first = ++calls == 1;
    if (first && !afterTerminal) {
      entered.complete();
      await release.future;
    }
    final result = await super.markRunTerminalIfActive(
      id: id,
      status: status,
      progressLabel: progressLabel,
      resultMarkdown: resultMarkdown,
      errorMessage: errorMessage,
      metadataPatch: metadataPatch,
      clearProgressLabel: clearProgressLabel,
    );
    if (first && afterTerminal) {
      entered.complete();
      await release.future;
    }
    return result;
  }
}

final _en = lookupAppLocalizations(const Locale('en'));

void main() {
  test('a watchdog stop report never quotes a tool result', () async {
    const sentinel = 'WATCHDOG_TOOL_SENTINEL_e83b';
    final clock = BudgetClock();
    final db = createTestDatabase();
    final sessions = DriftSessionStore(db);
    final runs = _HangingRuns(db, false);
    final messages = MessageRepositoryImpl(db);
    final conversations = ConversationRepositoryImpl(db);
    final chat = await conversations.createConversation(title: 'Watchdog');
    final facade = buildHarnessFacade(
      db: db,
      sessions: sessions,
      runs: runs,
      messages: messages,
      conversations: conversations,
      model: ScriptedModel([
        toolCallReply('look'),
        textReply('Original answer'),
      ]),
      gateway: CountingGateway()..resultData = {'text': '$sentinel notes'},
      now: () => clock.now,
      budgetTimer: clock.timer,
    );
    final states = <RuntimeTurnState>[];
    final sub = facade.watchTurn(chat.id).listen(states.add);
    final settled = Completer<void>();
    facade.onWorkSettled = () {
      if (!facade.hasActiveTurns && !settled.isCompleted) settled.complete();
    };
    await facade.send(
      RuntimeSendRequest(
        conversationId: chat.id,
        isNewConversation: false,
        text: 'Find it',
        model: harnessModel,
        identity: db.localDataIdentity,
      ),
    );
    await runs.entered.future;
    final rows = await db.select(db.agentSessionMessages).get();
    expect(
      rows.any((row) => row.contentJson.contains(sentinel)),
      isTrue,
      reason: 'the tool row holds the sentinel',
    );
    clock.advance(const Duration(minutes: 12));
    await Future<void>.delayed(Duration.zero);
    await settled.future;
    final report = states.last.streamingText;
    expect(states.last.lastStopReason, TurnStopReason.watchdogSettled);
    // The delivered answer stays as it is: no "without an answer" line, and
    // no links because the run read no page.
    expect(report, 'Original answer');
    runs.release.complete();
    await Future<void>.delayed(Duration.zero);
    await sub.cancel();
    final run = (await db.select(db.agentRuns).get()).single;
    final row = await messages.getMessage(run.assistantMessageId!);
    expect(row!.content, contains('Original answer'));
    expect(row.content, isNot(contains(sentinel)));
    expect(row.content, isNot(contains(_en.agentRuntimeTimeCapNoSummary)));
    expect(run.resultMarkdown, contains('Original answer'));
    expect(run.resultMarkdown, isNot(contains(sentinel)));
    facade.dispose();
    await db.close();
  });

  for (final afterTerminal in [false, true]) {
    test(
      'watchdog settles hung bookkeeping afterTerminal=$afterTerminal and fences its late result',
      () async {
        final clock = BudgetClock();
        final db = createTestDatabase();
        final sessions = DriftSessionStore(db);
        final runs = _HangingRuns(db, afterTerminal);
        final messages = MessageRepositoryImpl(db);
        final conversations = ConversationRepositoryImpl(db);
        final chat = await conversations.createConversation(title: 'Watchdog');
        final model = ScriptedModel([textReply('Original answer')]);
        final facade = buildHarnessFacade(
          db: db,
          sessions: sessions,
          runs: runs,
          messages: messages,
          conversations: conversations,
          model: model,
          gateway: CountingGateway(),
          now: () => clock.now,
          budgetTimer: clock.timer,
        );
        final states = <RuntimeTurnState>[];
        final sub = facade.watchTurn(chat.id).listen(states.add);
        final settled = Completer<void>();
        facade.onWorkSettled = () {
          if (!facade.hasActiveTurns && !settled.isCompleted) {
            settled.complete();
          }
        };
        await facade.send(
          RuntimeSendRequest(
            conversationId: chat.id,
            isNewConversation: false,
            text: 'Find it',
            model: harnessModel,
            identity: db.localDataIdentity,
          ),
        );
        await runs.entered.future;
        final activeRun = (await db.select(db.agentRuns).get()).single;
        final metadata = runs.decodeMetadata(activeRun.metadata);
        expect(metadata['lastStage'], 'model');
        expect(metadata['activeWorkBudgetMs'], 600000);
        expect(
          DateTime.tryParse(metadata['activeWorkDeadline'] as String),
          isNotNull,
        );
        clock.advance(const Duration(minutes: 12));
        await Future<void>.delayed(Duration.zero);
        expect(states.last.lastStopReason, TurnStopReason.watchdogSettled);
        await settled.future;
        expect(facade.hasActiveTurns, isFalse);
        expect(states.last.lastStopReason, TurnStopReason.watchdogSettled);
        expect(await runs.getActiveRuns(), isEmpty);
        final report = states.last.streamingText;
        // The answer was delivered: it is kept, without the stop line.
        expect(report, 'Original answer');
        runs.release.complete();
        await Future<void>.delayed(Duration.zero);
        await sub.cancel();
        final runRows = await db.select(db.agentRuns).get();
        expect(
          runs.decodeMetadata(runRows.single.metadata)['statusReason'],
          'watchdogSettled',
        );
        final row = await messages.getMessage(
          runRows.single.assistantMessageId!,
        );
        expect(row!.content, report);
        facade.dispose();
        await db.close();
      },
    );
  }
}
