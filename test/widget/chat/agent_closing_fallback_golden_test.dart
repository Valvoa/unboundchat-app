// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/agent/data/providers/agent_run_state_provider.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/features/agent/domain/memory_store/memory_store.dart';
import 'package:unboundchat/features/agent/domain/runtime/runtime_settings.dart';
import 'package:unboundchat/features/agent/domain/runtime/session_message.dart';
import 'package:unboundchat/features/agent/domain/runtime/turn_event.dart';
import 'package:unboundchat/features/agent/domain/skills/skill_batch_planner.dart';
import 'package:unboundchat/features/agent/domain/skills/skill_read_models.dart';
import 'package:unboundchat/features/agent/presentation/widgets/runtime_v2/runtime_budget_stop.dart';
import 'package:unboundchat/features/agent/presentation/widgets/runtime_v2/runtime_turn_phase.dart';
import 'package:unboundchat/features/chat/presentation/widgets/message_bubble.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/agent/agent_run_lifecycle.dart';
import 'package:unboundchat/services/agent/runtime/contracts/session_store.dart';
import 'package:unboundchat/services/agent/runtime/contracts/tool_surface.dart';
import 'package:unboundchat/services/agent/runtime/contracts/turn_types.dart';
import 'package:unboundchat/services/agent/runtime/facade/agent_runtime_facade_impl.dart';
import 'package:unboundchat/services/agent/runtime/research/research_completion.dart';
import 'package:unboundchat/services/agent/runtime/research/turn_stop_report.dart';
import 'package:unboundchat/services/agent/runtime/research/turn_work_budget.dart';
import 'package:unboundchat/shared/widgets/app_canvas.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';
import '../../helpers/test_provider_overrides.dart';

/// Representative pages: long paths wrap, one host repeats.
const _pages = [
  'https://www.example.com/news/2026/11/airport-schedule',
  'https://docs.example.org/guides/travel/connections-and-transfers-between-terminals-and-long-path-segments',
  'https://example.net/a',
  'https://blog.example.com/posts/winter-timetable-changes',
  'https://example.org/research/reports/2026/q4/regional-flight-capacity-summary-final-version',
  'https://maps.example.com/routes/zagreb-split',
  'https://example.com/faq',
  'https://forum.example.net/threads/early-morning-connections',
  'https://example.org/data/tables/delays',
  'https://travel.example.com/articles/baggage-rules',
  'https://example.net/press/release-1142',
  'https://www.example.org/about/contact',
];

/// Scraped text: link lists, counters, button labels.
String _scraped(int i) =>
    'Follow · IP Report · Open in app\n[IMAGE] Schedule $i\n'
    'Departures 06:10 07:45 09:30 · 1.2k views · Share · Reply\n'
    'Weitere Verbindungen und Hinweise zum Gepäck.';

RuntimeTurnScope _scope() {
  final now = DateTime.utc(2026, 11, 19);
  final ledger = SkillReadLedger();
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
      id: 'google/gemini-4-hydrogen',
      name: 'Gemini',
      provider: ApiProviderType.openRouter,
      supportsTools: true,
    ),
    workspace: const WorkspaceScopeBinding(conversationId: 1),
    token: AgentRunCancellationToken(runId: 7, syncId: 'golden'),
    surface: ToolSurface(
      tools: const [],
      serverTools: const [],
      aliases: const {},
    ),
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

String _extract(List<String> urls) => jsonEncode({
  'results': [
    for (final (i, url) in urls.indexed)
      {
        'url': url,
        'final_url': url,
        'status': 'ok',
        'title': '',
        'content': _scraped(i),
      },
  ],
});

SessionMessage _row(int seq, String tool, String text) => SessionMessage(
  id: seq,
  sessionId: 1,
  seq: seq,
  role: SessionRole.tool,
  kind: SessionMessageKind.normal,
  content: [SessionTextPart(text)],
  toolCallId: 'call-$seq',
  toolName: tool,
  turnRunId: 7,
  active: true,
  createdAt: DateTime.utc(2026, 11, 19),
);

/// The model-free answer of a run that read [pages], from the real code; with
/// [delivered], the watchdog's text after that answer.
String _stopReport(
  AppLocalizations l10n,
  List<String> pages, {
  String? delivered,
}) {
  final budget = TurnWorkBudget.begin(_scope(), TurnPolicy.live);
  try {
    final at = DateTime.utc(2026, 11, 19);
    for (final (i, tool) in ['skill_view', 'web_extract'].indexed) {
      budget
        ..observe(
          ToolCallStarted(runId: 7, at: at, toolCallId: '$i', toolName: tool),
        )
        ..observe(
          ToolCallFinished(
            runId: 7,
            at: at,
            toolCallId: '$i',
            toolName: tool,
            outcome: SessionToolOutcome.ok,
          ),
        );
    }
    budget.captureHistory([
      _row(
        1,
        'skill_view',
        '---\nname: travel-research\ndescription: Find connections\n'
            'tags: [travel]\n---\nRead the official timetable first.',
      ),
      for (var i = 0; i < pages.length; i += 3)
        _row(i + 2, 'web_extract', _extract(pages.skip(i).take(3).toList())),
    ]);
    return delivered == null
        ? turnStopReport(budget, l10n)
        : watchdogStopText(delivered, budget, l10n);
  } finally {
    budget.end(TurnStopReason.budgetExhausted);
  }
}

String _researchFallback(AppLocalizations l10n) {
  final research = ResearchCompletion(const ResearchLimits());
  research.observeTool(
    'web_extract',
    ToolExecutionOutcome(
      content: _extract(_pages.take(4).toList()),
      outcome: SessionToolOutcome.ok,
      effect: SessionEffect.none,
    ),
  );
  research.observeTool(
    'web_extract',
    const ToolExecutionOutcome(
      content: '{"results":[],"error":"HTTP 403"}',
      outcome: SessionToolOutcome.error,
      effect: SessionEffect.none,
    ),
  );
  return research.fallback(l10n);
}

/// The footer status of the run the facade stores after a canned closing at
/// the work time limit, read the way the chat reads a saved run.
RuntimeTurnStatus _cannedClosingStatus() {
  final terminal = runtimeTurnTerminal(
    const TurnOutcome(
      reason: TurnStopReason.budgetExhausted,
      iterationsUsed: 9,
      toolCallCount: 3,
      reviewMemory: false,
      reviewSkills: false,
      closing: TurnClosing.canned,
    ),
  );
  final now = DateTime.utc(2026, 11, 19);
  final metadata = <String, dynamic>{
    'agentRuntimeVersion': 2,
    'statusReason': terminal.statusReason,
  };
  return RuntimeTurnStatus.fromTimeline(
    AgentRunTimelineState.fromRun(
      syncId: 'golden',
      run: AgentRun(
        id: 7,
        title: '',
        query: '',
        runType: 'agent_v2',
        status: terminal.status,
        metadata: jsonEncode(metadata),
        createdAt: now,
        updatedAt: now,
        syncId: 'golden',
        localRevision: 0,
        pendingSync: false,
        isDeleted: false,
      ),
      steps: const [],
      permissionState: AgentPermissionState.empty,
      metadata: metadata,
      now: now,
    ),
  );
}

typedef _Case = (String name, String Function(AppLocalizations l10n) text);

final _cases = <(_Case, List<Locale>)>[
  (
    ('canned_no_links', (l10n) => _stopReport(l10n, const [])),
    const [Locale('en'), Locale('ru')],
  ),
  (
    ('canned_12_links', (l10n) => _stopReport(l10n, _pages)),
    const [Locale('en'), Locale('ru')],
  ),
  // The canned row with the footer its stored run draws under it. The footer
  // repeats the row's first line until the wording follow-up removes it.
  (
    ('canned_footer', (l10n) => _stopReport(l10n, _pages.take(3).toList())),
    const [Locale('en'), Locale('ru')],
  ),
  (('research_fallback', _researchFallback), const [Locale('en')]),
  (
    (
      'watchdog',
      (l10n) => _stopReport(
        l10n,
        _pages.take(3).toList(),
        delivered:
            'Here is what I found so far: the 06:10 flight connects in Split.',
      ),
    ),
    const [Locale('en')],
  ),
];

void main() {
  setUpAll(loadDesignGoldenFonts);

  for (final ((name, text), locales) in _cases) {
    for (final locale in locales) {
      for (final brightness in Brightness.values) {
        for (final formFactor in DesignGoldenFormFactor.values) {
          for (final textScale in [1.0, 2.0]) {
            // Large text is checked in light mode on both form factors.
            if (textScale > 1 && brightness == Brightness.dark) continue;
            final scale = textScale > 1 ? '_large_text' : '';
            testWidgets('$name ${locale.languageCode} ${brightness.name} '
                '${formFactor.name}$scale closing fallback row', (
              tester,
            ) async {
              prepareDesignGoldenViewport(tester, formFactor);
              tester.view.physicalSize =
                  Size(formFactor.logicalSize.width, 6000) * 2;
              await initTestPreferences();
              final (:overrides, :db) = createTestOverrides();
              addTearDown(db.close);
              final l10n = lookupAppLocalizations(locale);
              await pumpDesignGolden(
                tester,
                brightness: brightness,
                formFactor: formFactor,
                locale: locale,
                textScale: textScale,
                overrides: [
                  ...overrides,
                  ...streamOverrides(settled: true),
                  messageAttachmentsProvider(
                    904,
                  ).overrideWithValue(const AsyncData(<Attachment>[])),
                ],
                home: AppCanvas(
                  child: Scaffold(
                    body: SingleChildScrollView(
                      child: RepaintBoundary(
                        key: const ValueKey('closing-row'),
                        child: Builder(
                          builder: (context) => ColoredBox(
                            color: Theme.of(context).colorScheme.surface,
                            child: Padding(
                              padding: const EdgeInsets.all(16),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  MessageBubble(
                                    message: buildTestMessage(
                                      id: 904,
                                      role: MessageRole.assistant,
                                      modelId: 'google/gemini-4-hydrogen',
                                      content: text(l10n),
                                    ),
                                  ),
                                  if (name == 'canned_footer')
                                    RuntimeContinuationScope(
                                      send: (_, _) async => true,
                                      child: RuntimeBudgetStop(
                                        status: _cannedClosingStatus(),
                                        conversationId: 1,
                                      ),
                                    ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              );
              await expectLater(
                find.byKey(const ValueKey('closing-row')),
                matchesGoldenFile(
                  'goldens/agent_closing_fallback_${name}_'
                  '${locale.languageCode}_${brightness.name}_'
                  '${formFactor.name}$scale.png',
                ),
              );
            });
          }
        }
      }
    }
  }
}
