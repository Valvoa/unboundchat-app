// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/agent/domain/memory_store/memory_store.dart';
import 'package:unboundchat/features/agent/domain/runtime/runtime_settings.dart';
import 'package:unboundchat/features/agent/domain/runtime/session_message.dart';
import 'package:unboundchat/features/agent/domain/runtime/turn_event.dart';
import 'package:unboundchat/features/agent/domain/skills/skill_batch_planner.dart';
import 'package:unboundchat/features/agent/domain/skills/skill_read_models.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/services/agent/agent_run_lifecycle.dart';
import 'package:unboundchat/services/agent/runtime/contracts/session_store.dart';
import 'package:unboundchat/services/agent/runtime/contracts/tool_surface.dart';
import 'package:unboundchat/services/agent/runtime/contracts/turn_types.dart';
import 'package:unboundchat/services/agent/runtime/research/research_completion.dart';
import 'package:unboundchat/services/agent/runtime/research/turn_stop_report.dart';
import 'package:unboundchat/services/agent/runtime/research/turn_work_budget.dart';

const _sentinel = 'STOP_REPORT_SENTINEL_9d41';

RuntimeTurnScope _scope() {
  final now = DateTime.utc(2026, 11, 19);
  final ledger = SkillReadLedger();
  final surface = ToolSurface(
    tools: const [],
    serverTools: const [],
    aliases: const {},
  );
  return RuntimeTurnScope(
    run: AgentRun(
      id: 7,
      title: '',
      query: '',
      runType: 'agent_v2',
      status: AgentRunStatus.running,
      createdAt: now,
      updatedAt: now,
      localRevision: 0,
      pendingSync: false,
      isDeleted: false,
    ),
    session: AgentSessionRecord(
      id: 1,
      sessionUuid: 'session-1',
      kind: AgentSessionKind.chat,
      conversationId: 1,
      compressionCount: 0,
      counters: const SessionNudgeCounters(),
      todos: const [],
      state: const {},
      createdAt: now,
      updatedAt: now,
    ),
    kind: TurnKind.live,
    model: const UnifiedModel(
      id: 'test',
      name: 'Test',
      provider: ApiProviderType.openRouter,
      supportsTools: true,
    ),
    workspace: const WorkspaceScopeBinding(conversationId: 1),
    token: AgentRunCancellationToken(runId: 7, syncId: 'stop-report'),
    surface: surface,
    skillLedger: ledger,
    skillViews: SkillReadSession(ledger),
    memoryApplier: MemoryBatchApplier(),
    trustedUrlFetchHosts: const {},
    attended: true,
    skillActor: SkillActor.foregroundAgent,
    userRequestedSkillEdit: false,
    privateChat: false,
    projectId: null,
    settings: const AgentRuntimeSettings(),
  );
}

SessionMessage _toolRow(int seq, String toolName, String text) =>
    SessionMessage(
      id: seq,
      sessionId: 1,
      seq: seq,
      role: SessionRole.tool,
      kind: SessionMessageKind.normal,
      content: [SessionTextPart(text)],
      toolCallId: 'call-$seq',
      toolName: toolName,
      turnRunId: 7,
      active: true,
      createdAt: DateTime.utc(2026, 11, 19),
    );

void main() {
  test('the stop report is one line and links, never tool text', () {
    final scope = _scope();
    final budget = TurnWorkBudget.begin(scope, TurnPolicy.live);
    addTearDown(() => budget.end(TurnStopReason.budgetExhausted));
    budget.captureHistory([
      _toolRow(
        1,
        'skill_view',
        '---\nname: deep-research\ndescription: steps\ntags: [a]\n---\n'
            '$_sentinel skill body',
      ),
      _toolRow(
        2,
        'web_extract',
        jsonEncode({
          'results': [
            {
              'url': 'https://example.com/a?token=SECRET#frag',
              'final_url': 'https://example.com/a?token=SECRET#frag',
              'status': 'ok',
              'title': '',
              'content': '$_sentinel scraped page with [IMAGE] markers',
            },
          ],
        }),
      ),
      _toolRow(
        3,
        'web_search',
        jsonEncode({
          'results': [
            {'title': 'Hit', 'url': 'https://example.com/hit', 'snippet': 'x'},
          ],
        }),
      ),
    ]);
    final l10n = researchLocalizations();
    final report = turnStopReport(budget, l10n);
    expect(
      report,
      '${l10n.agentRuntimeTimeCapNoSummary}\n\n'
      '## ${l10n.sources}\n\n'
      '- [example.com/a](https://example.com/a)',
    );
    for (final leak in [
      _sentinel,
      '---',
      'name:',
      'example.com/hit',
      'SECRET',
      '# ${l10n.report}',
      l10n.status,
    ]) {
      expect(report, isNot(contains(leak)));
    }
    expect(report.length, lessThan(3000));
  });

  test('a run with no page read gets only the honest line', () {
    final budget = TurnWorkBudget.begin(_scope(), TurnPolicy.live);
    addTearDown(() => budget.end(TurnStopReason.budgetExhausted));
    budget.captureHistory([_toolRow(1, 'read_file', '$_sentinel notes')]);
    final l10n = researchLocalizations();
    expect(turnStopReport(budget, l10n), l10n.agentRuntimeTimeCapNoSummary);
  });

  test('the stop report lists at most 12 links, one per page', () {
    final budget = TurnWorkBudget.begin(_scope(), TurnPolicy.live);
    addTearDown(() => budget.end(TurnStopReason.budgetExhausted));
    budget.captureHistory([
      for (var i = 0; i < 20; i++)
        _toolRow(
          i + 1,
          'web_extract',
          jsonEncode({
            'results': [
              for (final url in [
                'https://example.com/page-$i',
                'https://example.com/page-$i#again',
              ])
                {
                  'url': url,
                  'final_url': url,
                  'status': 'ok',
                  'title': '',
                  'content': 'Read.',
                },
            ],
          }),
        ),
    ]);
    final report = turnStopReport(budget, researchLocalizations());
    expect('- ['.allMatches(report), hasLength(12));
    expect(report, contains('(https://example.com/page-0)'));
    expect(report, isNot(contains('page-12')));
  });

  group('watchdog text', () {
    TurnWorkBudget readOnePage() {
      final budget = TurnWorkBudget.begin(_scope(), TurnPolicy.live);
      addTearDown(() => budget.end(TurnStopReason.watchdogSettled));
      budget.captureHistory([
        _toolRow(
          1,
          'web_extract',
          jsonEncode({
            'results': [
              {
                'url': 'https://example.com/a',
                'final_url': 'https://example.com/a',
                'status': 'ok',
                'title': '',
                'content': '$_sentinel page text',
              },
            ],
          }),
        ),
      ]);
      return budget;
    }

    test('a delivered answer gets only the sources, not the stop line', () {
      final l10n = researchLocalizations();
      expect(
        watchdogStopText('The answer.', readOnePage(), l10n),
        'The answer.\n\n'
        '## ${l10n.sources}\n\n'
        '- [example.com/a](https://example.com/a)',
      );
    });

    test('a delivered answer with no page read stays as it is', () {
      final budget = TurnWorkBudget.begin(_scope(), TurnPolicy.live);
      addTearDown(() => budget.end(TurnStopReason.watchdogSettled));
      expect(
        watchdogStopText('The answer.', budget, researchLocalizations()),
        'The answer.',
      );
    });

    test('with no delivered answer it is the stop report', () {
      final l10n = researchLocalizations();
      final budget = readOnePage();
      expect(
        watchdogStopText(null, budget, l10n),
        turnStopReport(budget, l10n),
      );
      expect(
        watchdogStopText(null, budget, l10n),
        startsWith(l10n.agentRuntimeTimeCapNoSummary),
      );
    });
  });
}
