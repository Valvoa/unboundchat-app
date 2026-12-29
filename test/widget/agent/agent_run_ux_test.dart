// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/agent/data/providers/agent_run_workspace_revisions_provider.dart';
import 'package:unboundchat/features/agent/presentation/widgets/agent_timeline_node.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/scenario_keys.dart';
import 'package:unboundchat/features/agent/data/providers/agent_run_history_provider.dart';
import 'package:unboundchat/features/agent/data/providers/agent_run_state_provider.dart';
import 'package:unboundchat/features/agent/domain/agent_failure_taxonomy.dart';
import 'package:unboundchat/features/agent/domain/agent_live_trace.dart';
import 'package:unboundchat/features/agent/domain/agent_run_post_mortem.dart';
import 'package:unboundchat/features/agent/presentation/widgets/agent_run_post_mortem_card.dart';
import 'package:unboundchat/features/agent/presentation/widgets/agent_run_timeline.dart';
import 'package:unboundchat/features/agent/presentation/widgets/agent_workbench_surface.dart';
import 'package:unboundchat/features/chat/presentation/widgets/bubbles/text_bubble.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_agent_run_card.dart';
import 'package:unboundchat/features/projects/data/repositories/project_repository.dart';
import 'package:unboundchat/features/settings/presentation/providers/api_key_provider.dart';
import 'package:unboundchat/features/settings/presentation/widgets/settings_scaffold.dart';

import '../../helpers/test_app.dart';

// This fixture has no native workspace revision rows; keep its provider
// explicit so rendering cannot open a production database or remain loading.
final _emptyWorkspaceRevisions = agentRunWorkspaceRevisionsProvider
    .overrideWith(
      (_, _) => Stream.value(
        const AgentRunWorkspaceRevisionPage(
          items: [],
          total: 0,
          identity: LocalDataIdentity.guest(),
          generation: 0,
        ),
      ),
    );

void main() {
  setUp(() async {
    await initTestPreferences();
  });

  group('step titles', () {
    testWidgets('completed capability steps name the activity, not the '
        'permission outcome', (tester) async {
      await _pumpTimeline(
        tester,
        _state(
          AgentRunFeatureStatus.completed,
          steps: [
            _auditStep(
              id: 1,
              capability: 'agent_web_search',
              category: 'webSearch',
              result: {'source_count': 5},
              arguments: ['max_results', 'query'],
            ),
            _auditStep(
              id: 2,
              capability: 'agent_fetch_url',
              category: 'urlFetch',
              result: {'host': 'example.com', 'path': '/pricing?x=1'},
            ),
            _auditStep(
              id: 3,
              capability: 'agent_workspace_read_file',
              category: 'workspaceContentRead',
              status: AgentRunStepStatus.running,
            ),
            _auditStep(
              id: 4,
              capability: 'agent_fetch_url',
              category: 'urlFetch',
              decision: 'needsConfirmation',
              status: AgentRunStepStatus.running,
            ),
          ],
        ),
        // The running node loops; reduced motion lets pumpAndSettle finish.
        reducedMotion: true,
      );

      expect(find.text('Permission granted'), findsNothing);
      expect(find.text('Searched the web'), findsOneWidget);
      expect(find.text('5 sources'), findsOneWidget);
      expect(find.text('Opened example.com'), findsOneWidget);
      expect(find.text('example.com/pricing'), findsOneWidget);
      expect(find.text('Reading file'), findsOneWidget);
      expect(
        tester
            .widgetList<AgentTimelineNode>(find.byType(AgentTimelineNode))
            .any((node) => node.running),
        isTrue,
      );
      // Permission wording stays on the actual permission step.
      expect(find.text('Waiting for your confirmation'), findsOneWidget);
    });

    testWidgets('expanding a row reveals only audited metadata', (
      tester,
    ) async {
      await _pumpTimeline(
        tester,
        _state(
          AgentRunFeatureStatus.completed,
          steps: [
            _auditStep(
              id: 7,
              capability: 'agent_web_search',
              category: 'webSearch',
              result: {'source_count': 3},
              arguments: ['max_results', 'query'],
              inputExtra: {'query': 'private search words'},
            ),
          ],
        ),
      );

      expect(find.text('Inputs: max_results, query'), findsNothing);
      final toggle = find.byKey(const ValueKey('step-row-toggle-7'));
      expect(tester.getSize(toggle).height, greaterThanOrEqualTo(44));
      await tester.tap(toggle);
      await tester.pump();

      expect(find.text('Tool: Web search'), findsOneWidget);
      expect(find.text('Access: Search the web'), findsOneWidget);
      expect(find.text('Inputs: max_results, query'), findsOneWidget);
      expect(find.textContaining('private search words'), findsNothing);

      await tester.tap(toggle);
      await tester.pump();
      expect(find.text('Tool: Web search'), findsNothing);
    });
  });

  group('grouping', () {
    testWidgets('consecutive steps of one activity collapse into a counted '
        'row that expands to the individual steps', (tester) async {
      await _pumpTimeline(
        tester,
        _state(
          AgentRunFeatureStatus.completed,
          steps: [
            for (var i = 1; i <= 4; i++)
              _auditStep(
                id: i,
                capability: 'agent_web_search',
                category: 'webSearch',
                result: {'source_count': i},
              ),
            _auditStep(
              id: 5,
              capability: 'agent_fetch_url',
              category: 'urlFetch',
              result: {'host': 'example.org'},
            ),
          ],
        ),
      );

      final group = find.byKey(
        const ValueKey('${ScenarioKeys.agentRunStepRowPrefix}.group.1'),
      );
      expect(group, findsOneWidget);
      expect(find.text('Searched the web'), findsOneWidget);
      expect(find.text('4'), findsOneWidget);
      expect(find.text('Opened example.org'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('${ScenarioKeys.agentRunStepRowPrefix}.2')),
        findsNothing,
      );
      expect(tester.getSize(group).height, greaterThanOrEqualTo(44));

      await tester.tap(group);
      await tester.pump();
      for (var i = 1; i <= 4; i++) {
        expect(
          find.byKey(ValueKey('${ScenarioKeys.agentRunStepRowPrefix}.$i')),
          findsOneWidget,
        );
      }
      expect(find.text('Searched the web'), findsNWidgets(5));
      expect(find.text('4 sources'), findsOneWidget);
    });

    testWidgets('permission steps never hide inside a group', (tester) async {
      await _pumpTimeline(
        tester,
        _state(
          AgentRunFeatureStatus.completed,
          steps: [
            _auditStep(
              id: 1,
              capability: 'agent_fetch_url',
              category: 'urlFetch',
            ),
            _auditStep(
              id: 2,
              capability: 'agent_fetch_url',
              category: 'urlFetch',
              decision: 'deny',
              status: AgentRunStepStatus.skipped,
            ),
            _auditStep(
              id: 3,
              capability: 'agent_fetch_url',
              category: 'urlFetch',
            ),
          ],
        ),
      );

      expect(find.text('Permission denied'), findsOneWidget);
      expect(
        find.byKey(
          const ValueKey('${ScenarioKeys.agentRunStepRowPrefix}.group.1'),
        ),
        findsNothing,
      );
    });

    testWidgets('stress: 36 steps with long labels stay bounded on a phone', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(360, 780);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      tester.platformDispatcher.textScaleFactorTestValue = 1.3;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      const capabilities = [
        ('agent_web_search', 'webSearch'),
        ('agent_web_search', 'webSearch'),
        ('agent_fetch_url', 'urlFetch'),
        ('agent_workspace_read_file', 'workspaceContentRead'),
        ('agent_workspace_parse_csv', 'workspaceContentRead'),
        ('agent_workspace_parse_csv', 'workspaceContentRead'),
      ];
      final steps = [
        for (var i = 0; i < 36; i++)
          _auditStep(
            id: i + 1,
            capability: capabilities[i % capabilities.length].$1,
            category: capabilities[i % capabilities.length].$2,
            status: i == 35
                ? AgentRunStepStatus.failed
                : AgentRunStepStatus.completed,
            result: {
              'host':
                  'a-very-long-subdomain-name-for-stress.example-research-institute.org',
              'path':
                  '/reports/2026/annual/four-day-workweek-measured-outcomes-appendix',
              'source_count': i,
            },
          ),
      ];
      await _pumpTimeline(
        tester,
        _state(
          AgentRunFeatureStatus.failed,
          steps: steps,
          title:
              'A deliberately long agent run title that keeps going to check '
              'wrapping of the header against the chips and actions row',
        ),
        scroll: true,
      );

      expect(tester.takeException(), isNull);
      // 36 steps in runs of 2/1/1/2 activity kinds render as 24 rows.
      expect(
        find.byWidgetPredicate(
          (widget) =>
              widget.key is ValueKey<String> &&
              (widget.key! as ValueKey<String>).value.startsWith(
                '${ScenarioKeys.agentRunStepRowPrefix}.group.',
              ),
        ),
        findsNWidgets(12),
      );
    });
  });

  group('progress', () {
    testWidgets('plan progress drives the bar when a plan exists', (
      tester,
    ) async {
      await _pumpTimeline(
        tester,
        _state(
          AgentRunFeatureStatus.running,
          metadata: _planMetadata(done: 1, total: 4),
          steps: [
            for (var i = 1; i <= 9; i++)
              _auditStep(
                id: i,
                capability: 'agent_web_search',
                category: 'webSearch',
              ),
          ],
        ),
        settle: false,
      );

      final plan = find.byKey(const ValueKey('agent-run-progress-plan'));
      expect(plan, findsOneWidget);
      expect(
        tester.widget<FractionallySizedBox>(plan).widthFactor,
        closeTo(0.25, 0.001),
      );
      expect(
        find.byWidgetPredicate(
          (widget) => widget is Semantics && widget.properties.value == '25%',
        ),
        findsOneWidget,
      );
    });

    testWidgets('live run without a plan is indeterminate', (tester) async {
      await _pumpTimeline(
        tester,
        _state(AgentRunFeatureStatus.running),
        settle: false,
      );
      await tester.pump(const Duration(milliseconds: 400));

      expect(
        find.byKey(const ValueKey('agent-run-progress-indeterminate')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('agent-run-progress-plan')),
        findsNothing,
      );
    });

    testWidgets('reduced motion keeps a static stripe while live', (
      tester,
    ) async {
      await _pumpTimeline(
        tester,
        _state(AgentRunFeatureStatus.running),
        reducedMotion: true,
      );

      expect(
        find.byKey(const ValueKey('agent-run-progress-static')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('agent-run-progress-indeterminate')),
        findsNothing,
      );
    });

    testWidgets('terminal run without a plan shows no bar', (tester) async {
      await _pumpTimeline(tester, _state(AgentRunFeatureStatus.completed));

      expect(find.byKey(const ValueKey('agent-run-progress')), findsNothing);
    });
  });

  group('final result', () {
    testWidgets('renders markdown with the chat renderer on a neutral '
        'surface', (tester) async {
      await _pumpTimeline(
        tester,
        _state(
          AgentRunFeatureStatus.completed,
          resultMarkdown:
              '# Findings\n\nThe **four-day week** held output steady.\n\n'
              '- Fewer sick days\n- Better retention',
        ),
      );

      final surface = find.byKey(const ValueKey('agent-run-final-result'));
      expect(surface, findsOneWidget);
      expect(
        tester.widget<AgentWorkbenchSurface>(surface).tone,
        AgentWorkbenchTone.neutral,
      );
      expect(
        find.descendant(of: surface, matching: find.byType(TextBubble)),
        findsOneWidget,
      );
      expect(find.text('Final result'), findsOneWidget);
      // Raw markdown syntax is not shown as text.
      expect(
        find.textContaining('# Findings', findRichText: true),
        findsNothing,
      );
      expect(
        find.textContaining('**four-day', findRichText: true),
        findsNothing,
      );
      expect(find.textContaining('Findings', findRichText: true), findsWidgets);
    });
  });

  group('chat card', () {
    testWidgets('a run waiting on the user gets the attention outline and a '
        'Needs you chip', (tester) async {
      await _pumpCard(tester, _state(AgentRunFeatureStatus.waitingForFeedback));

      final surface = find.byKey(const ValueKey('agent-workbench-attention'));
      expect(surface, findsOneWidget);
      final widget = tester.widget<AgentWorkbenchSurface>(surface);
      expect(widget.tone, AgentWorkbenchTone.neutral);
      expect(widget.outlineTone, AgentWorkbenchTone.attention);
      expect(
        find.byKey(const ValueKey('agent-run-needs-you-chip')),
        findsOneWidget,
      );
      expect(find.text('Needs you'), findsOneWidget);
    });

    testWidgets('a working run keeps the live treatment', (tester) async {
      await _pumpCard(
        tester,
        _state(AgentRunFeatureStatus.running),
        reducedMotion: true,
      );

      final surface = find.byKey(const ValueKey('agent-workbench-live'));
      expect(surface, findsOneWidget);
      expect(tester.widget<AgentWorkbenchSurface>(surface).outlineTone, isNull);
      expect(find.text('Needs you'), findsNothing);
    });

    testWidgets('finished card summarises work instead of thinking time', (
      tester,
    ) async {
      await _pumpCard(
        tester,
        _state(
          AgentRunFeatureStatus.completed,
          steps: [
            _auditStep(
              id: 1,
              capability: 'agent_web_search',
              category: 'webSearch',
            ),
            _auditStep(
              id: 2,
              capability: 'agent_fetch_url',
              category: 'urlFetch',
            ),
            _auditStep(
              id: 3,
              capability: 'agent_fetch_url',
              category: 'urlFetch',
            ),
          ],
        ),
      );

      expect(find.text('Worked for 9s · 3 steps'), findsOneWidget);
      expect(find.textContaining('Thought for'), findsNothing);
      // Recap lines use finished phrasing too.
      expect(find.text('Searched the web'), findsOneWidget);
      expect(find.text('Browsed the web'), findsOneWidget);
    });
  });

  group('post-mortem actions', () {
    testWidgets('no decorative pills: unwireable actions are omitted', (
      tester,
    ) async {
      var retried = 0;
      await tester.pumpWidget(
        createTestApp(
          overrides: const [],
          child: Scaffold(
            body: AgentRunPostMortemCard(
              postMortem: _postMortem(const [
                AgentPostMortemAction.checkConnection,
                AgentPostMortemAction.steerNextTime,
                AgentPostMortemAction.retry,
              ]),
              onRetryRequested: () => retried++,
            ),
          ),
        ),
      );

      expect(find.text('Test connection'), findsNothing);
      expect(
        find.byKey(
          const ValueKey('agentRunPostMortemActionPrefix.checkConnection'),
        ),
        findsNothing,
      );
      // Retry already carries guidance, so Steer is not duplicated.
      expect(
        find.byKey(
          const ValueKey('agentRunPostMortemActionPrefix.steerNextTime'),
        ),
        findsNothing,
      );
      await tester.tap(
        find.byKey(const ValueKey('agentRunPostMortemActionPrefix.retry')),
      );
      expect(retried, 1);
    });

    testWidgets('steer alone opens retry-with-guidance', (tester) async {
      var retried = 0;
      await tester.pumpWidget(
        createTestApp(
          overrides: const [],
          child: Scaffold(
            body: AgentRunPostMortemCard(
              postMortem: _postMortem(const [
                AgentPostMortemAction.steerNextTime,
              ]),
              onRetryRequested: () => retried++,
            ),
          ),
        ),
      );

      final steer = find.byKey(
        const ValueKey('agentRunPostMortemActionPrefix.steerNextTime'),
      );
      expect(tester.getSize(steer).height, greaterThanOrEqualTo(44));
      await tester.tap(steer);
      expect(retried, 1);
    });

    testWidgets('actions without a handler are not rendered', (tester) async {
      await tester.pumpWidget(
        createTestApp(
          overrides: const [],
          child: Scaffold(
            body: AgentRunPostMortemCard(
              postMortem: _postMortem(const [AgentPostMortemAction.retry]),
            ),
          ),
        ),
      );

      expect(
        find.byKey(const ValueKey('agentRunPostMortemActionPrefix.retry')),
        findsNothing,
      );
    });

    testWidgets('model settings opens the AI settings destination', (
      tester,
    ) async {
      PlatformUI.debugIsDesktopOverride = false;
      addTearDown(() => PlatformUI.debugIsDesktopOverride = null);
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            hasApiKeyProvider.overrideWith((ref, provider) async => false),
          ],
          child: Scaffold(
            body: AgentRunPostMortemCard(
              postMortem: _postMortem(const [
                AgentPostMortemAction.openModelSettings,
              ]),
            ),
          ),
        ),
      );

      await tester.tap(
        find.byKey(
          const ValueKey('agentRunPostMortemActionPrefix.openModelSettings'),
        ),
      );
      await tester.pumpAndSettle();

      final scaffold = find.byType(SettingsScaffold);
      expect(scaffold, findsOneWidget);
      expect(tester.widget<SettingsScaffold>(scaffold).title, 'AI · API keys');
      expect(find.text('OpenRouter'), findsOneWidget);
    });
  });
}

Future<void> _pumpTimeline(
  WidgetTester tester,
  AgentRunTimelineState state, {
  bool settle = true,
  bool reducedMotion = false,
  bool scroll = false,
}) async {
  const timeline = AgentRunTimeline(runSyncId: 'run-1');
  Widget body = scroll
      ? const SingleChildScrollView(child: timeline)
      : timeline;
  if (reducedMotion) body = _reduced(body);
  await tester.pumpWidget(
    createTestApp(
      overrides: _overridesFor(state),
      child: Scaffold(body: body),
    ),
  );
  if (settle) {
    await tester.pumpAndSettle();
  } else {
    await tester.pump();
    await tester.pump();
  }
}

Future<void> _pumpCard(
  WidgetTester tester,
  AgentRunTimelineState state, {
  bool reducedMotion = false,
}) async {
  Widget body = const SingleChildScrollView(
    child: ChatAgentRunCard(runSyncId: 'run-1'),
  );
  if (reducedMotion) body = _reduced(body);
  await tester.pumpWidget(
    createTestApp(
      overrides: [
        ..._overridesFor(state),
        agentRunPresentationNowProvider.overrideWithValue(
          DateTime(2026, 6, 8, 12, 0, 9),
        ),
      ],
      child: Scaffold(body: body),
    ),
  );
  await tester.pump();
  await tester.pump();
}

Widget _reduced(Widget child) {
  return Builder(
    builder: (context) => MediaQuery(
      data: MediaQuery.of(context).copyWith(disableAnimations: true),
      child: child,
    ),
  );
}

List<Override> _overridesFor(AgentRunTimelineState state) {
  return [
    _emptyWorkspaceRevisions,
    agentRunTimelineProvider.overrideWith((_, _) => Stream.value(state)),
    agentRunBySyncIdProvider.overrideWith((_, _) => Stream.value(state.run)),
    agentRunSourcesProvider.overrideWith(
      (_, _) => Stream.value(const <AgentRunSource>[]),
    ),
    agentRunWorkspaceFilesProvider.overrideWith(
      (_, _) => Stream.value(const <AgentWorkspaceFile>[]),
    ),
    agentRunProjectFileRevisionsProvider.overrideWith(
      (_, _) => Stream.value(const <AgentRunProjectFileRevision>[]),
    ),
    agentRunLiveTraceProvider.overrideWith(
      (_, syncId) => Stream.value(AgentRunLiveTraceSnapshot.empty(syncId)),
    ),
  ];
}

AgentRunTimelineState _state(
  AgentRunFeatureStatus status, {
  List<AgentRunStep> steps = const [],
  String? resultMarkdown,
  String? metadata,
  String? title,
}) {
  final now = DateTime(2026, 6, 8, 12);
  final live =
      status == AgentRunFeatureStatus.running ||
      status == AgentRunFeatureStatus.waitingForFeedback;
  return AgentRunTimelineState(
    syncId: 'run-1',
    status: status,
    steps: steps,
    run: AgentRun(
      id: 1,
      title: title ?? 'Four-day workweek evidence brief',
      query: 'Agent request',
      runType: 'agent_orchestrator',
      status: switch (status) {
        AgentRunFeatureStatus.completed => AgentRunStatus.completed,
        AgentRunFeatureStatus.failed => AgentRunStatus.failed,
        _ => AgentRunStatus.running,
      },
      resultMarkdown: resultMarkdown,
      metadata: metadata,
      createdAt: now,
      updatedAt: now,
      completedAt: live ? null : now.add(const Duration(seconds: 9)),
      syncId: 'run-1',
      localRevision: 0,
      pendingSync: false,
      isDeleted: false,
    ),
  );
}

String _planMetadata({required int done, required int total}) {
  return jsonEncode({
    'agentPlan': {
      'goal': 'Produce a cited brief',
      'steps': [
        for (var i = 0; i < total; i++)
          {
            'title': 'Plan step ${i + 1}',
            'successCriteria': 'Done well',
            'status': i < done ? 'done' : 'pending',
          },
      ],
    },
  });
}

AgentRunStep _auditStep({
  required int id,
  required String capability,
  required String category,
  String decision = 'allow',
  AgentRunStepStatus status = AgentRunStepStatus.completed,
  Map<String, Object?> result = const {},
  List<String> arguments = const [],
  Map<String, Object?> inputExtra = const {},
}) {
  final started = DateTime(2026, 6, 8, 12, 0, id);
  final finished =
      status == AgentRunStepStatus.completed ||
      status == AgentRunStepStatus.failed ||
      status == AgentRunStepStatus.skipped;
  return AgentRunStep(
    id: id,
    runId: 1,
    stepIndex: id,
    title: 'Agent capability',
    capability: capability,
    status: status,
    inputJson: jsonEncode({
      'version': 1,
      'capability': capability,
      'category': category,
      'permissionDecision': decision,
      'argumentKeys': arguments,
      'argumentCount': arguments.length,
      // Raw values never reach the audit; this proves the UI would not show
      // them even if a malformed row carried one.
      ...inputExtra,
    }),
    outputJson: finished
        ? jsonEncode({
            'version': 1,
            'capability': capability,
            'category': category,
            'permissionDecision': decision,
            'status': status.name,
            'safeResultFields': result,
          })
        : null,
    errorMessage: status == AgentRunStepStatus.failed
        ? 'Capability returned an error.'
        : null,
    startedAt: started,
    completedAt: finished ? started.add(const Duration(seconds: 2)) : null,
    createdAt: started,
    updatedAt: started,
  );
}

AgentRunPostMortem _postMortem(List<AgentPostMortemAction> actions) {
  return AgentRunPostMortem(
    category: AgentFailureCategory.network,
    statusReason: null,
    failingCapability: 'agent_fetch_url',
    failingHost: 'example.com',
    modelUsed: 'main',
    stepsCompleted: 3,
    elapsed: const Duration(seconds: 12),
    artifactsWritten: 0,
    recommendedActions: actions,
    connectorRecoveryHandled: false,
    toolIterationLimit: null,
  );
}
