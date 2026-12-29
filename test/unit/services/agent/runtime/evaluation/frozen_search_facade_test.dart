// SPDX-License-Identifier: MIT
// Frozen provider inputs + controlled next-model choices, not live search quality.
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/data/runtime/agent_runtime_api.dart';
import 'package:unboundchat/features/agent/domain/agent_chat_settings.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/features/agent/domain/runtime/session_message.dart';
import 'package:unboundchat/features/agent/domain/runtime/turn_event.dart';
import 'package:unboundchat/services/agent/runtime/web/native_web_search.dart';

import '../../../../../helpers/research_evaluation/evaluation_task.dart';
import '../../../../../helpers/research_evaluation/research_evaluation_harness.dart';

Map<String, Object?> searchReply({String backend = 'duckduckgo_lite'}) => {
  'content': '',
  'complete': false,
  'tool_calls': [
    {
      'name': 'web_search',
      'arguments_json': jsonEncode({
        'query': 'synthetic paper',
        'backend': backend,
        'limit': 3,
      }),
    },
  ],
};
const done = {'content': 'Measured', 'complete': true, 'tool_calls': []};
final defaultUrl = NativeWebSearch.requestUri(
  'synthetic paper',
  'duckduckgo_lite',
).toString();
final fallbackUrl = NativeWebSearch.requestUri(
  'synthetic paper',
  'bing_rss',
).toString();

Future<int> start(ResearchEvaluationHarness h) async {
  final chat = await h.createChat();
  await h.facade.send(
    RuntimeSendRequest(
      conversationId: chat,
      isNewConversation: false,
      text: 'Search the supplied synthetic endpoints: $defaultUrl $fallbackUrl',
      model: evaluationModel,
      identity: h.db.localDataIdentity,
    ),
  );
  return chat;
}

Future<RuntimeTurnState> finish(ResearchEvaluationHarness h, int chat) => h
    .facade
    .watchTurn(chat)
    .firstWhere((s) => !s.active && s.lastStopReason != null)
    .timeout(const Duration(seconds: 8));
Future<void> until(Future<bool> Function() ready) async {
  final timer = Stopwatch()..start();
  while (!await ready()) {
    if (timer.elapsed > const Duration(seconds: 5)) {
      fail('search_fixture_deadline');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

void main() {
  test(
    'real facade admits explicit DuckDuckGo then Bing after challenge',
    () async {
      final source = FrozenSourceTransport([
        {'url': defaultUrl, 'body': '<form id="challenge-form">Blocked</form>'},
        {
          'url': fallbackUrl,
          'headers': {'content-type': 'application/rss+xml'},
          'body':
              '<rss><channel><item><title>Synthetic primary paper</title><link>https://example.org/paper</link><description>Measured public metadata</description></item></channel></rss>',
        },
      ], []);
      var call = 0;
      final h = await ResearchEvaluationHarness.create(
        runId: 'frozen-search-fallback',
        webSearch: NativeWebSearch(transport: source),
        reasoner: (_) async => switch (++call) {
          1 => searchReply(),
          2 => searchReply(backend: 'bing_rss'),
          _ => done,
        },
      );
      addTearDown(h.close);
      final chat = await start(h);
      expect((await finish(h, chat)).lastStopReason, TurnStopReason.completed);
      expect(source.receipts.map((r) => r['source_index']), [0, 1]);
      final session = (await h.sessions.getChatSession(chat))!;
      final results = (await h.sessions.activeMessages(
        session.id,
      )).where((r) => r.role == SessionRole.tool).toList();
      expect(results, hasLength(2));
      expect(results.first.display.outcome, SessionToolOutcome.error);
      expect(results.last.display.outcome, SessionToolOutcome.ok);
      expect(results.last.text, contains('https://example.org/paper'));
      final manifest = await h.inventoryForChat(chat);
      expect(
        (manifest['actual_frozen_tools'] as List).any(
          (t) =>
              t['name'] == 'web_search' &&
              t['harness_wiring'] == 'actual_executor',
        ),
        isTrue,
      );
    },
  );
  test('real persisted approval blocks sockets until one-shot resume', () async {
    final source = FrozenSourceTransport([
      {
        'url': defaultUrl,
        'body':
            '<html><a class="result-link" href="https://example.org/paper">Paper</a></html>',
      },
    ], []);
    var call = 0;
    final h = await ResearchEvaluationHarness.create(
      runId: 'frozen-search-permission',
      webSearch: NativeWebSearch(transport: source),
      chatSettings: AgentChatSettings(autonomy: AgentAutonomyMode.askEveryTime),
      reasoner: (_) async => ++call == 1 ? searchReply() : done,
    );
    addTearDown(h.close);
    final chat = await start(h);
    late int runId;
    await until(() async {
      final session = await h.sessions.getChatSession(chat);
      final id = session?.activeTurnRunId;
      if (id == null || await h.runs.pauses.get(id) == null) return false;
      runId = id;
      return true;
    });
    expect(source.receipts, isEmpty);
    final pause = (await h.runs.pauses.get(runId))!;
    expect(pause.runId, runId);
    expect(pause.permissionCategory, 'web_search');
    final update = await h.permissions.allowOnceForRun(
      runId: runId,
      category: AgentPermissionCategory.webSearch,
      scope: pause.permissionScope,
    );
    expect(update.applied, isTrue);
    expect((await finish(h, chat)).lastStopReason, TurnStopReason.completed);
    expect(source.receipts, hasLength(1));
  });
  test(
    'Stop cancels actual held search fetch and forbids fallback delivery',
    () async {
      final source = FrozenSourceTransport(
        [
          {'url': defaultUrl, 'body': '<html>held</html>'},
        ],
        [
          {
            'boundary': 'source',
            'source_index': 0,
            'attempt': 1,
            'kind': 'hold',
          },
        ],
      );
      final h = await ResearchEvaluationHarness.create(
        runId: 'frozen-search-stop',
        webSearch: NativeWebSearch(transport: source),
        reasoner: (_) async => searchReply(),
      );
      addTearDown(h.close);
      final chat = await start(h);
      await until(() async => source.receipts.isNotEmpty);
      // Idle, unobserved facade snapshots are deliberately retired. Observe
      // cancellation before Stop completes rather than requesting old events.
      final stopped = finish(h, chat);
      await h.facade.stop(chat).timeout(const Duration(seconds: 5));
      expect((await stopped).lastStopReason, TurnStopReason.cancelled);
      expect(source.receipts, hasLength(1));
      expect(h.model.requests, hasLength(1));
    },
  );
}
