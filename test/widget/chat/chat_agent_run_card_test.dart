// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart' show AsyncError;
import 'dart:async';
import 'dart:convert';

import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/agent/presentation/widgets/workspace_run_revisions.dart';
import 'package:unboundchat/features/agent/data/providers/agent_run_workspace_revisions_provider.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/scenario_keys.dart';
import 'package:unboundchat/features/agent/data/providers/agent_artifacts_provider.dart';
import 'package:unboundchat/features/agent/data/providers/agent_run_history_provider.dart';
import 'package:unboundchat/features/agent/data/providers/agent_run_state_provider.dart';
import 'package:unboundchat/features/agent/data/providers/agent_child_permission_provider.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_workspace_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_browser_recovery.dart';
import 'package:unboundchat/features/agent/domain/agent_connector_auth_recovery.dart';
import 'package:unboundchat/features/agent/domain/agent_external_action_draft.dart';
import 'package:unboundchat/features/agent/domain/agent_live_trace.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/features/agent/domain/agent_run_usage.dart';
import 'package:unboundchat/features/agent/presentation/widgets/agent_run_timeline.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_agent_run_card.dart';
import 'package:unboundchat/features/connectors/presentation/google_connector_settings_controller.dart';
import 'package:unboundchat/features/chat/presentation/widgets/message_bubble.dart';
import 'package:unboundchat/features/projects/data/repositories/project_repository.dart'
    show AgentRunProjectFileRevision;
import 'package:unboundchat/services/agent/agent_orchestrator_models.dart';
import 'package:unboundchat/services/agent/agent_run_lifecycle.dart';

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
  late List<String> errorLogs;
  setUp(() {
    errorLogs = [];
    AppLogger.instance.installSessionSink(errorLogs.add);
  });
  tearDown(AppLogger.instance.clearSessionSink);

  testWidgets('run card read failure writes a safe event', (tester) async {
    await initTestPreferences();
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          agentRunTimelineProvider('run-1').overrideWithValue(
            AsyncError(StateError('private run timeline'), StackTrace.current),
          ),
        ],
        child: const Scaffold(body: ChatAgentRunCard(runSyncId: 'run-1')),
      ),
    );
    await tester.pumpAndSettle();
    expect(
      errorLogs,
      contains(
        allOf(
          contains('event=agent.run_timeline_load.failed'),
          contains('errorType=StateError'),
          contains('errorCode=async_read_failed'),
        ),
      ),
    );
    expect(errorLogs.join(), isNot(contains('private run timeline')));
  });
  for (final count in [0, 1, 2]) {
    testWidgets('workspace revision button has correct count $count', (
      tester,
    ) async {
      await initTestPreferences();
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            agentRunWorkspaceRevisionsProvider.overrideWith(
              (_, _) => Stream.value(
                AgentRunWorkspaceRevisionPage(
                  items: const [],
                  total: count,
                  identity: const LocalDataIdentity.guest(),
                  generation: 0,
                ),
              ),
            ),
          ],
          child: const Scaffold(
            body: WorkspaceRunRevisionsButton(runId: 1, runSyncId: 'run-1'),
          ),
        ),
      );
      await tester.pumpAndSettle();
      if (count == 0) {
        expect(find.byType(OutlinedButton), findsNothing);
        expect(find.textContaining('workspace revision'), findsNothing);
      } else {
        expect(
          find.text(
            count == 1 ? '1 workspace revision' : '2 workspace revisions',
          ),
          findsOneWidget,
        );
      }
    });
  }

  group('ChatAgentRunCard', () {
    setUp(() async {
      await initTestPreferences();
    });

    for (final control in ['steer', 'stop', 'open', 'collapse']) {
      testWidgets('legacy run $control activates through a semantic tap', (
        tester,
      ) async {
        final semantics = tester.ensureSemantics();
        try {
          final actions = _FakeLifecycleActions();
          await tester.pumpWidget(
            createTestApp(
              overrides: [
                ..._overridesFor(
                  _timelineState(AgentRunFeatureStatus.running),
                  actions: actions,
                ),
                // Opening the retained detail host is the action under test;
                // its independent data load has no saved detail in this fixture.
                agentRunDetailProvider.overrideWith(
                  (_, _) => Stream.value(null),
                ),
              ],
              child: const Scaffold(body: ChatAgentRunCard(runSyncId: 'run-1')),
            ),
          );
          await tester.pump();
          final key = switch (control) {
            'steer' => ScenarioKeys.agentRunSteerButton,
            'stop' => ScenarioKeys.chatAgentRunCancelButton,
            'open' => ScenarioKeys.chatAgentRunOpenButton,
            _ => ScenarioKeys.chatAgentRunCollapseButton,
          };
          final node = tester.getSemantics(find.byKey(ValueKey(key)));
          expect(
            node.getSemanticsData().hasAction(SemanticsAction.tap),
            isTrue,
          );
          node.owner!.performAction(node.id, SemanticsAction.tap);
          await tester.pump(const Duration(milliseconds: 350));
          switch (control) {
            case 'steer':
              expect(
                find.byKey(const ValueKey(ScenarioKeys.agentRunSteerSheet)),
                findsOneWidget,
              );
            case 'stop':
              expect(
                find.byKey(
                  const ValueKey(ScenarioKeys.agentRunStopConfirmDialog),
                ),
                findsOneWidget,
              );
              expect(actions.cancelledRunSyncId, isNull);
            case 'open':
              expect(
                find.byKey(const ValueKey(ScenarioKeys.agentRunDetailSheet)),
                findsOneWidget,
              );
            case 'collapse':
              expect(
                find.byKey(
                  const ValueKey(ScenarioKeys.chatAgentRunExpandButton),
                ),
                findsOneWidget,
              );
              expect(
                find.byKey(const ValueKey(ScenarioKeys.agentRunTimelineRoot)),
                findsNothing,
              );
          }
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
        } finally {
          semantics.dispose();
        }
      });
    }

    testWidgets('active run exposes steer and stop; steer submits guidance', (
      tester,
    ) async {
      final semantics = tester.ensureSemantics();
      final actions = _FakeLifecycleActions();
      await tester.pumpWidget(
        createTestApp(
          overrides: _overridesFor(
            _timelineState(AgentRunFeatureStatus.running),
            actions: actions,
          ),
          child: const Scaffold(body: ChatAgentRunCard(runSyncId: 'run-1')),
        ),
      );
      await tester.pump();

      expect(
        find.byKey(const ValueKey(ScenarioKeys.chatAgentRunCard)),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey(ScenarioKeys.agentRunTimelineRoot)),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey(ScenarioKeys.chatAgentRunCancelButton)),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey(ScenarioKeys.agentRunSteerButton)),
        findsOneWidget,
      );
      expect(
        tester
            .getSemantics(
              find.byKey(const ValueKey(ScenarioKeys.chatAgentRunCancelButton)),
            )
            .label,
        contains('Cancel agent run'),
      );

      await tester.tap(
        find.byKey(const ValueKey(ScenarioKeys.agentRunSteerButton)),
      );
      await tester.pump(const Duration(milliseconds: 350));

      expect(find.text('What should change?'), findsOneWidget);
      expect(
        find.byKey(const ValueKey(ScenarioKeys.agentRunSteerSheet)),
        findsOneWidget,
      );
      await tester.enterText(
        find.byType(TextField),
        'Use fewer sources and continue.',
      );
      await tester.tap(
        find.byKey(const ValueKey(ScenarioKeys.agentRunSteerSendButton)),
      );
      await tester.pump(const Duration(milliseconds: 350));

      expect(actions.feedbackRunSyncId, 'run-1');
      expect(actions.feedback, 'Use fewer sources and continue.');
      expect(actions.cancelledRunSyncId, isNull);
      semantics.dispose();
    });

    testWidgets('stop asks for confirmation before cancelling', (tester) async {
      final actions = _FakeLifecycleActions();
      await tester.pumpWidget(
        createTestApp(
          overrides: _overridesFor(
            _timelineState(AgentRunFeatureStatus.running),
            actions: actions,
          ),
          child: const Scaffold(body: ChatAgentRunCard(runSyncId: 'run-1')),
        ),
      );
      await tester.pump();

      await tester.tap(
        find.byKey(const ValueKey(ScenarioKeys.chatAgentRunCancelButton)),
      );
      await tester.pump(const Duration(milliseconds: 350));

      expect(
        find.byKey(const ValueKey(ScenarioKeys.agentRunStopConfirmDialog)),
        findsOneWidget,
      );
      expect(actions.cancelledRunSyncId, isNull);

      await tester.tap(find.widgetWithText(FilledButton, 'End run'));
      await tester.pump(const Duration(milliseconds: 350));
      expect(actions.cancelledRunSyncId, 'run-1');
    });

    testWidgets('waiting run invites guidance and opens steer sheet', (
      tester,
    ) async {
      final actions = _FakeLifecycleActions();
      await tester.pumpWidget(
        createTestApp(
          overrides: _overridesFor(
            _timelineState(AgentRunFeatureStatus.waitingForFeedback),
            actions: actions,
          ),
          child: const Scaffold(body: ChatAgentRunCard(runSyncId: 'run-1')),
        ),
      );
      await tester.pump();

      // The waiting statement renders on the chip, the status chip, and the
      // embedded timeline's progress line.
      expect(find.text('Waiting for your direction'), findsWidgets);
      await tester.tap(find.text('Waiting for your direction').first);
      await tester.pump(const Duration(milliseconds: 350));
      expect(
        find.byKey(const ValueKey(ScenarioKeys.agentRunSteerSheet)),
        findsOneWidget,
      );
      await tester.tap(
        find.byKey(const ValueKey(ScenarioKeys.agentRunSteerResumeButton)),
      );
      await tester.pump(const Duration(milliseconds: 350));
      expect(actions.feedback, '');
    });

    testWidgets('near-cap run can extend by ten steps', (tester) async {
      final actions = _FakeLifecycleActions();
      await tester.pumpWidget(
        createTestApp(
          overrides: _overridesFor(
            _timelineState(
              AgentRunFeatureStatus.running,
              metadata: jsonEncode({
                'toolIterationsUsed': 18,
                'maxToolIterations': 20,
              }),
            ),
            actions: actions,
          ),
          child: const MediaQuery(
            data: MediaQueryData(disableAnimations: true),
            // Match the transcript's scrolling constraints: accessible action
            // targets can make the expanded card taller than the viewport.
            child: Scaffold(
              body: SingleChildScrollView(
                child: ChatAgentRunCard(runSyncId: 'run-1'),
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      await tester.tap(
        find.byKey(const ValueKey(ScenarioKeys.agentRunExtendButton)),
      );
      await tester.pump();
      expect(actions.extendedRunSyncId, 'run-1');
      expect(find.text('Added 10 steps to the run.'), findsOneWidget);
    });

    testWidgets('iteration-limit recap can continue as a new run', (
      tester,
    ) async {
      final actions = _FakeLifecycleActions();
      await tester.pumpWidget(
        createTestApp(
          overrides: _overridesFor(
            _timelineState(
              AgentRunFeatureStatus.completed,
              metadata: jsonEncode({
                'toolIterationLimitReached': true,
                'toolIterationsUsed': 20,
                'maxToolIterations': 20,
              }),
            ),
            actions: actions,
          ),
          child: const MediaQuery(
            data: MediaQueryData(disableAnimations: true),
            child: Scaffold(body: ChatAgentRunCard(runSyncId: 'run-1')),
          ),
        ),
      );
      await tester.pump();

      expect(find.text('Continue (+more steps)'), findsOneWidget);
      await tester.tap(
        find.byKey(
          const ValueKey('agentRunPostMortemActionPrefix.continueMoreSteps'),
        ),
      );
      await tester.pump();
      expect(actions.continued, isTrue);
      expect(find.text('Retry run started'), findsOneWidget);
    });

    testWidgets('active run shows simple live activity statements', (
      tester,
    ) async {
      final now = DateTime(2026, 6, 8, 12);
      await tester.pumpWidget(
        createTestApp(
          overrides: _overridesFor(
            _timelineState(AgentRunFeatureStatus.running),
            liveTrace: AgentRunLiveTraceSnapshot(
              runSyncId: 'run-1',
              updatedAt: now,
              entries: [
                AgentRunLiveTraceEntry(
                  id: 'tool-1',
                  action: AgentOrchestratorProgress.searchingWeb,
                  capability: 'agent_web_search',
                  status: AgentLiveTraceStatus.running,
                  startedAt: now,
                  parameters: const {
                    'query': 'best local notes apps',
                    'limit': 5,
                  },
                ),
              ],
            ),
          ),
          child: const Scaffold(body: ChatAgentRunCard(runSyncId: 'run-1')),
        ),
      );
      await tester.pump();
      await tester.pump();

      expect(find.text('Searching for: best local notes apps'), findsWidgets);
      expect(find.text('Live tool details'), findsNothing);
      expect(find.textContaining('query:'), findsNothing);
      expect(find.textContaining('limit:'), findsNothing);
    });

    testWidgets('permission wait exposes inline allow and deny actions', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(412, 892);
      tester.view.devicePixelRatio = 1;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });
      final permissionActions = _FakePermissionActions();
      await tester.pumpWidget(
        createTestApp(
          overrides: _overridesFor(
            _timelineState(
              AgentRunFeatureStatus.waitingForPermission,
              permissionState: AgentPermissionState(
                pendingRequests: [
                  AgentPermissionRequest(
                    category: AgentPermissionCategory.urlFetch,
                    capabilityName: 'agent_fetch_url',
                    requestedAt: DateTime(2026, 6, 8, 12),
                    scope: 'docs.example',
                  ),
                ],
              ),
            ),
            permissionActions: permissionActions,
          ),
          child: const Scaffold(
            body: SingleChildScrollView(
              child: ChatAgentRunCard(runSyncId: 'run-1'),
            ),
          ),
        ),
      );
      await tester.pump();

      final allowKey = ValueKey(
        '${ScenarioKeys.agentPermissionAllowButtonPrefix}.'
        '${AgentPermissionCategory.urlFetch.jsonName}',
      );
      final denyKey = ValueKey(
        '${ScenarioKeys.agentPermissionDenyButtonPrefix}.'
        '${AgentPermissionCategory.urlFetch.jsonName}',
      );
      expect(find.byKey(allowKey), findsOneWidget);
      expect(find.byKey(denyKey), findsOneWidget);
      expect(
        tester.getSize(find.byKey(allowKey)).height,
        greaterThanOrEqualTo(44),
      );
      expect(
        tester.getSize(find.byKey(denyKey)).height,
        greaterThanOrEqualTo(44),
      );
      expect(
        tester.getTopLeft(find.byKey(denyKey)).dy,
        greaterThan(tester.getBottomLeft(find.byKey(allowKey)).dy),
      );
      final permissionRow = find.byType(AgentPermissionRequestRow);
      expect(
        find.descendant(of: permissionRow, matching: find.byType(FilledButton)),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: permissionRow,
          matching: find.byType(OutlinedButton),
        ),
        findsOneWidget,
      );
      final filled = tester.widget<FilledButton>(
        find.descendant(of: permissionRow, matching: find.byType(FilledButton)),
      );
      final outlined = tester.widget<OutlinedButton>(
        find.descendant(
          of: permissionRow,
          matching: find.byType(OutlinedButton),
        ),
      );
      final filledShape = filled.style!.shape!.resolve(<WidgetState>{});
      final outlinedShape =
          outlined.style?.shape?.resolve(<WidgetState>{}) ??
          Theme.of(
            tester.element(permissionRow),
          ).outlinedButtonTheme.style!.shape!.resolve(<WidgetState>{});
      expect(filledShape, outlinedShape);
      expect(
        filledShape,
        RoundedRectangleBorder(borderRadius: PlatformUI.buttonBorderRadius),
      );
      expect(
        find.text(
          'Allow the agent to fetch readable text from web pages for this run.',
        ),
        findsOneWidget,
      );
      expect(find.text('docs.example'), findsOneWidget);

      // Start the reveal ticker, then finish it before bringing the header
      // back into view. Scrolling temporarily ignores physical pointer input.
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.ensureVisible(
        find.byKey(const ValueKey(ScenarioKeys.chatAgentRunCollapseButton)),
      );
      await tester.pump();
      await tester.tap(
        find.byKey(const ValueKey(ScenarioKeys.chatAgentRunCollapseButton)),
      );
      await tester.pump();
      expect(
        find.byKey(const ValueKey(ScenarioKeys.agentRunTimelineRoot)),
        findsNothing,
      );
      expect(find.byKey(allowKey), findsOneWidget);
      expect(find.byKey(denyKey), findsOneWidget);

      await tester.tap(find.byKey(allowKey));
      await tester.pump();
      expect(find.byKey(denyKey), findsNothing);
      expect(find.text('Permission granted'), findsOneWidget);

      expect(
        permissionActions.allowed,
        contains('1:${AgentPermissionCategory.urlFetch.jsonName}:docs.example'),
      );
      expect(permissionActions.denied, isEmpty);
    });

    testWidgets(
      'permission wait keeps static status and wrapping actions at 2x text',
      (tester) async {
        tester.view.physicalSize = const Size(412, 892);
        tester.view.devicePixelRatio = 1;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });
        await tester.pumpWidget(
          createTestApp(
            overrides: _overridesFor(
              _timelineState(
                AgentRunFeatureStatus.waitingForPermission,
                steps: [
                  _step(
                    id: 1,
                    title: 'Inspect public sources',
                    capability: 'agent_web_search',
                  ),
                ],
                permissionState: AgentPermissionState(
                  pendingRequests: [
                    AgentPermissionRequest(
                      category: AgentPermissionCategory.urlFetch,
                      capabilityName: 'agent_fetch_url',
                      requestedAt: DateTime(2026, 6, 8, 12),
                      scope: 'very-long-first-contact-host.example',
                    ),
                  ],
                ),
              ),
            ),
            child: const MediaQuery(
              data: MediaQueryData(
                size: Size(412, 892),
                textScaler: TextScaler.linear(2),
                disableAnimations: true,
                accessibleNavigation: true,
              ),
              child: Scaffold(
                body: SingleChildScrollView(
                  child: ChatAgentRunCard(runSyncId: 'run-1'),
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        final allowKey = ValueKey(
          '${ScenarioKeys.agentPermissionAllowButtonPrefix}.'
          '${AgentPermissionCategory.urlFetch.jsonName}',
        );
        final denyKey = ValueKey(
          '${ScenarioKeys.agentPermissionDenyButtonPrefix}.'
          '${AgentPermissionCategory.urlFetch.jsonName}',
        );
        expect(find.text('Waiting for your confirmation'), findsWidgets);
        expect(
          find.text('very-long-first-contact-host.example'),
          findsOneWidget,
        );
        // A run waiting on the user is not progressing: no step-count bar
        // that reads as nearly done, and a static "Needs you" status instead.
        expect(
          find.byWidgetPredicate(
            (widget) =>
                widget is Semantics && widget.properties.value == '100%',
          ),
          findsNothing,
        );
        expect(
          find.byKey(const ValueKey('agent-run-needs-you-chip')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('agent-workbench-attention')),
          findsOneWidget,
        );
        expect(
          tester.getSize(find.byKey(allowKey)).height,
          greaterThanOrEqualTo(44),
        );
        expect(
          tester.getSize(find.byKey(denyKey)).height,
          greaterThanOrEqualTo(44),
        );
        expect(
          tester.getTopLeft(find.byKey(denyKey)).dy,
          greaterThan(tester.getBottomLeft(find.byKey(allowKey)).dy),
        );
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'external action wait exposes inline confirm and reject actions',
      (tester) async {
        final externalActions = _FakeExternalActionActions();
        final now = DateTime(2026, 6, 8, 12);
        final draft = AgentExternalActionDraft.create(
          id: 'draft_1',
          confirmationToken: 'token_1',
          provider: 'browser',
          actionType: AgentExternalActionType.browserSubmit,
          targetSummary: 'Reviewed checkout form',
          riskLevel: AgentExternalActionRiskLevel.critical,
          sanitizedPayloadSummary: 'Submit reviewed form fields',
          createdAt: now,
          expiresAt: now.add(const Duration(minutes: 5)),
        );

        await tester.pumpWidget(
          createTestApp(
            overrides: _overridesFor(
              _timelineState(
                AgentRunFeatureStatus.confirmationNeeded,
                visibleExternalActionDrafts: [draft],
                pendingExternalActionDrafts: [draft],
              ),
              externalActionActions: externalActions,
            ),
            child: const Scaffold(
              body: SingleChildScrollView(
                child: ChatAgentRunCard(runSyncId: 'run-1'),
              ),
            ),
          ),
        );
        await tester.pump();

        final confirmKey = ValueKey(
          '${ScenarioKeys.agentExternalActionConfirmButtonPrefix}.${draft.id}',
        );
        final rejectKey = ValueKey(
          '${ScenarioKeys.agentExternalActionRejectButtonPrefix}.${draft.id}',
        );
        expect(
          find.text('Waiting for external action confirmation'),
          findsWidgets,
        );
        expect(find.text('Action: Submit browser form'), findsOneWidget);
        expect(find.text('Target: Reviewed checkout form'), findsOneWidget);
        expect(find.byKey(confirmKey), findsOneWidget);
        expect(find.byKey(rejectKey), findsOneWidget);

        await tester.ensureVisible(find.byKey(confirmKey));
        await tester.tap(find.byKey(confirmKey));
        await tester.pump();
        await tester.ensureVisible(find.byKey(rejectKey));
        await tester.tap(find.byKey(rejectKey));
        await tester.pump();

        expect(externalActions.confirmed, ['1:draft_1:token_1']);
        expect(externalActions.rejected, ['1:draft_1']);
      },
    );

    testWidgets('browser form fill confirmation uses external action card', (
      tester,
    ) async {
      final externalActions = _FakeExternalActionActions();
      final now = DateTime(2026, 7, 1, 12);
      final draft = AgentExternalActionDraft.create(
        id: 'fill_draft_1',
        confirmationToken: 'token_1',
        provider: 'browser',
        actionType: AgentExternalActionType.browserFormFill,
        targetSummary: 'Browser form on example.com',
        riskLevel: AgentExternalActionRiskLevel.medium,
        sanitizedPayloadSummary:
            'Apply 1 browser form field value; sensitive fields 1; does not submit the form.',
        createdAt: now,
        expiresAt: now.add(const Duration(minutes: 10)),
      );

      await tester.pumpWidget(
        createTestApp(
          overrides: _overridesFor(
            _timelineState(
              AgentRunFeatureStatus.confirmationNeeded,
              visibleExternalActionDrafts: [draft],
              pendingExternalActionDrafts: [draft],
            ),
            externalActionActions: externalActions,
          ),
          child: const Scaffold(
            body: SingleChildScrollView(
              child: ChatAgentRunCard(runSyncId: 'run-1'),
            ),
          ),
        ),
      );
      await tester.pump();

      final confirmKey = ValueKey(
        '${ScenarioKeys.agentExternalActionConfirmButtonPrefix}.${draft.id}',
      );
      expect(find.text('Action: Interact with browser pages'), findsOneWidget);
      expect(find.text('Target: Browser form on example.com'), findsOneWidget);
      expect(find.byKey(confirmKey), findsOneWidget);

      await tester.ensureVisible(find.byKey(confirmKey));
      await tester.tap(find.byKey(confirmKey));
      await tester.pump();

      expect(externalActions.confirmed, ['1:fill_draft_1:token_1']);
    });

    testWidgets('browser recovery renders inline and resumes through feedback', (
      tester,
    ) async {
      final actions = _FakeLifecycleActions();
      await tester.pumpWidget(
        createTestApp(
          overrides: _overridesFor(
            _timelineState(
              AgentRunFeatureStatus.browserRecoveryNeeded,
              browserRecovery: _browserRecovery(
                reason: AgentBrowserBlockedReason.captchaRequired,
                action: AgentBrowserRecoveryAction.openBrowser,
              ),
            ),
            actions: actions,
          ),
          child: const Scaffold(
            body: SingleChildScrollView(
              child: ChatAgentRunCard(runSyncId: 'run-1'),
            ),
          ),
        ),
      );
      await tester.pump();

      expect(find.text('Browser needs your help'), findsWidgets);
      expect(find.text('Complete the check'), findsOneWidget);
      expect(find.text('Host: example.com'), findsOneWidget);
      expect(find.textContaining('token=secret'), findsNothing);

      final recoveryButton = find.byKey(
        const ValueKey(
          '${ScenarioKeys.agentBrowserRecoveryCompleteButtonPrefix}.chat-recovery',
        ),
      );
      await tester.ensureVisible(recoveryButton);
      await tester.tap(recoveryButton);
      await tester.pump();

      expect(actions.feedbackRunSyncId, 'run-1');
      expect(actions.feedback, contains('CAPTCHA'));
    });

    testWidgets('connector auth recovery renders inline with connect CTA', (
      tester,
    ) async {
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            ..._overridesFor(
              _timelineState(
                AgentRunFeatureStatus.completed,
                resultMarkdown: 'Done without Calendar.',
                connectorAuthRecovery: AgentConnectorAuthRecovery(
                  reason: AgentConnectorAuthBlockedReason.notConnected,
                  family: AgentConnectorFamily.calendar,
                  scopeClass: AgentConnectorScopeClass.read,
                  createdAt: DateTime.utc(2026, 7, 3, 9),
                ),
              ),
            ),
            googleConnectorSettingsSnapshotProvider.overrideWith(
              (_) => Stream.value(GoogleConnectorSettingsSnapshot.empty),
            ),
          ],
          child: const Scaffold(body: ChatAgentRunCard(runSyncId: 'run-1')),
        ),
      );
      await tester.pump();

      expect(find.text('Google access needed'), findsOneWidget);
      expect(
        find.textContaining('No Google Calendar account is connected'),
        findsOneWidget,
      );
      expect(
        find.byKey(
          const ValueKey(
            '${ScenarioKeys.agentConnectorAuthRecoveryConnectButtonPrefix}'
            '.calendar',
          ),
        ),
        findsOneWidget,
      );
    });

    testWidgets(
      'completed run with stale active metadata hides cancel and permission actions',
      (tester) async {
        final stalePermission = AgentPermissionState(
          pendingRequests: [
            AgentPermissionRequest(
              category: AgentPermissionCategory.urlFetch,
              capabilityName: 'agent_fetch_url',
              requestedAt: DateTime(2026, 6, 8, 12),
            ),
          ],
        );
        final metadata = <String, dynamic>{
          AgentRunLifecycle.statusReason: AgentRunLifecycle.cancelling,
          agentPermissionsMetadataKey: stalePermission.toJson(),
        };
        final run = _runFor(
          AgentRunFeatureStatus.completed,
          progressLabel: AgentOrchestratorProgress.waitingForPermission,
        );
        final state = AgentRunTimelineState.fromRun(
          syncId: 'run-1',
          run: run,
          steps: const [],
          permissionState: AgentPermissionState.fromRunMetadata(metadata),
          metadata: metadata,
        );

        await tester.pumpWidget(
          createTestApp(
            overrides: _overridesFor(state),
            child: const Scaffold(body: ChatAgentRunCard(runSyncId: 'run-1')),
          ),
        );
        await tester.pump();

        final allowKey = ValueKey(
          '${ScenarioKeys.agentPermissionAllowButtonPrefix}.'
          '${AgentPermissionCategory.urlFetch.jsonName}',
        );
        final denyKey = ValueKey(
          '${ScenarioKeys.agentPermissionDenyButtonPrefix}.'
          '${AgentPermissionCategory.urlFetch.jsonName}',
        );
        expect(
          find.byKey(const ValueKey(ScenarioKeys.chatAgentRunCancelButton)),
          findsNothing,
        );
        expect(find.byKey(allowKey), findsNothing);
        expect(find.byKey(denyKey), findsNothing);
        expect(find.text('Worked for 1s'), findsOneWidget);
      },
    );

    testWidgets('completed run keeps result outside collapsed activity row', (
      tester,
    ) async {
      var resumed = false;
      await tester.pumpWidget(
        createTestApp(
          overrides: _overridesFor(
            _timelineState(
              AgentRunFeatureStatus.completed,
              resultMarkdown: 'Visible final result',
            ),
          ),
          child: Scaffold(
            body: ChatAgentRunCard(
              runSyncId: 'run-1',
              onResume: (_, _) async => resumed = true,
            ),
          ),
        ),
      );
      await tester.pump();

      expect(
        find.byKey(const ValueKey(ScenarioKeys.chatAgentRunOpenButton)),
        findsOneWidget,
      );
      // Completed runs expose no inline lifecycle actions anymore.
      expect(
        find.byKey(const ValueKey(ScenarioKeys.agentRunRetryButton)),
        findsNothing,
      );
      expect(find.text('Worked for 1s'), findsOneWidget);
      expect(find.text('Show activity'), findsNothing);
      expect(find.text('Visible final result'), findsNothing);
      expect(resumed, isFalse);
    });

    testWidgets(
      'message bubble renders terminal agent result as assistant text',
      (tester) async {
        await tester.pumpWidget(
          createTestApp(
            overrides: _overridesFor(
              _timelineState(
                AgentRunFeatureStatus.completed,
                resultMarkdown: 'Visible final result',
                steps: [
                  _step(
                    id: 1,
                    title: 'Search web',
                    capability: 'agent_web_search',
                  ),
                ],
              ),
            ),
            child: Scaffold(
              body: MessageBubble(
                message: _messageForAgentRun(
                  content: '',
                  requestMetadata: '{"agentRunSyncId":"run-1"}',
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        expect(
          find.byKey(const ValueKey(ScenarioKeys.chatAgentRunCard)),
          findsOneWidget,
        );
        expect(find.text('Visible final result'), findsOneWidget);
        expect(
          find.byKey(const ValueKey(ScenarioKeys.agentRunStatsFooter)),
          findsNothing,
        );
      },
    );

    testWidgets(
      'deep-research recipe renders research timeline and final result',
      (tester) async {
        await tester.pumpWidget(
          createTestApp(
            overrides: _overridesFor(
              _timelineState(
                AgentRunFeatureStatus.completed,
                resultMarkdown: 'Recipe research result',
                steps: [
                  _step(
                    id: 1,
                    title: 'Gather sources',
                    capability: 'agent_web_research_sources',
                  ),
                ],
              ),
            ),
            child: Scaffold(
              body: MessageBubble(
                message: _messageForAgentRun(
                  content: '',
                  requestMetadata:
                      '{"agentRunSyncId":"run-1",'
                      '"recipeBuiltInKey":"deep_research"}',
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        expect(find.text('Research'), findsOneWidget);
        expect(find.text('Recipe research result'), findsOneWidget);
        expect(
          find.byKey(const ValueKey(ScenarioKeys.chatAgentRunCard)),
          findsNothing,
        );

        // Drain the embedded timeline's looping animation timers before
        // teardown (mirrors the scenario harness's drainAnimations).
        for (var i = 0; i < 10; i++) {
          await tester.pump(const Duration(seconds: 1));
        }
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 1));
      },
    );

    testWidgets('live research run suppresses the empty-answer placeholder', (
      tester,
    ) async {
      await tester.pumpWidget(
        createTestApp(
          overrides: _overridesFor(
            _timelineState(
              AgentRunFeatureStatus.running,
              steps: [
                _step(
                  id: 1,
                  title: 'Gather sources',
                  capability: 'agent_web_research_sources',
                ),
              ],
            ),
          ),
          child: Scaffold(
            body: MessageBubble(
              message: _messageForAgentRun(
                content: '',
                requestMetadata:
                    '{"agentRunSyncId":"run-1",'
                    '"recipeBuiltInKey":"deep_research"}',
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      // The run is still working: no "(No response)" placeholder — the
      // research section communicates progress instead.
      expect(find.text('(No response)'), findsNothing);
      expect(find.text('Research'), findsOneWidget);

      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(seconds: 1));
      }
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 1));
    });

    testWidgets('terminal run with no content keeps the empty placeholder', (
      tester,
    ) async {
      await tester.pumpWidget(
        createTestApp(
          overrides: _overridesFor(
            _timelineState(AgentRunFeatureStatus.failed),
          ),
          child: Scaffold(
            body: MessageBubble(
              message: _messageForAgentRun(
                content: '',
                requestMetadata:
                    '{"agentRunSyncId":"run-1",'
                    '"recipeBuiltInKey":"deep_research"}',
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      expect(find.text('(No response)'), findsOneWidget);

      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(seconds: 1));
      }
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 1));
    });

    testWidgets(
      'message bubble grows live answer then swaps to persisted result',
      (tester) async {
        final timeline = StreamController<AgentRunTimelineState>();
        final liveTrace = StreamController<AgentRunLiveTraceSnapshot>();
        addTearDown(timeline.close);
        addTearDown(liveTrace.close);
        timeline.add(_timelineState(AgentRunFeatureStatus.running));

        await tester.pumpWidget(
          createTestApp(
            overrides: _overridesFor(
              _timelineState(AgentRunFeatureStatus.running),
              timelineStream: timeline.stream,
              liveTraceStream: liveTrace.stream,
            ),
            child: Scaffold(
              body: SingleChildScrollView(
                child: MessageBubble(
                  message: _messageForAgentRun(
                    content: '',
                    requestMetadata: '{"agentRunSyncId":"run-1"}',
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        liveTrace.add(
          AgentRunLiveTraceSnapshot(
            runSyncId: 'run-1',
            entries: const [],
            modelDeltas: const [
              AgentModelStreamDelta(
                kind: AgentModelStreamDeltaKind.modelReasoning,
                turnIndex: 0,
                textDelta: 'Checking facts.',
              ),
              AgentModelStreamDelta(
                kind: AgentModelStreamDeltaKind.finalAnswerDelta,
                turnIndex: 0,
                textDelta: 'Growing ',
              ),
            ],
            updatedAt: DateTime(2026, 7, 10, 12),
          ),
        );
        await tester.pump();

        expect(
          find.byKey(const ValueKey(ScenarioKeys.agentThinkingStrip)),
          findsOneWidget,
        );
        expect(find.text('Growing '), findsOneWidget);

        liveTrace.add(
          AgentRunLiveTraceSnapshot(
            runSyncId: 'run-1',
            entries: const [],
            modelDeltas: const [
              AgentModelStreamDelta(
                kind: AgentModelStreamDeltaKind.modelReasoning,
                turnIndex: 0,
                textDelta: 'Checking facts.',
              ),
              AgentModelStreamDelta(
                kind: AgentModelStreamDeltaKind.finalAnswerDelta,
                turnIndex: 0,
                textDelta: 'Growing ',
              ),
              AgentModelStreamDelta(
                kind: AgentModelStreamDeltaKind.finalAnswerDelta,
                turnIndex: 0,
                textDelta: 'answer.',
              ),
            ],
            updatedAt: DateTime(2026, 7, 10, 12),
          ),
        );
        await tester.pump();
        await tester.pump();

        expect(find.text('Growing answer.'), findsOneWidget);

        timeline.add(
          _timelineState(
            AgentRunFeatureStatus.completed,
            resultMarkdown: 'Authoritative final answer.',
          ),
        );
        await tester.pump();
        await tester.pump();

        expect(
          find.byKey(const ValueKey(ScenarioKeys.agentStreamingAnswer)),
          findsNothing,
        );
        expect(find.text('Authoritative final answer.'), findsOneWidget);
        expect(find.text('Growing answer.'), findsNothing);
      },
    );

    testWidgets('failed run exposes reopen and retry actions', (tester) async {
      await tester.pumpWidget(
        createTestApp(
          overrides: _overridesFor(
            _timelineState(
              AgentRunFeatureStatus.failed,
              errorMessage: 'Agent failed: safe_error',
            ),
          ),
          child: Scaffold(
            body: ChatAgentRunCard(
              runSyncId: 'run-1',
              onResume: (_, _) async {},
            ),
          ),
        ),
      );
      await tester.pump();

      expect(
        find.byKey(const ValueKey(ScenarioKeys.chatAgentRunOpenButton)),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('agentRunPostMortemActionPrefix.retry')),
        findsOneWidget,
      );
    });

    testWidgets('cancelled run retry keeps input alive while dialog closes', (
      tester,
    ) async {
      await tester.pumpWidget(
        createTestApp(
          overrides: _overridesFor(
            _timelineState(AgentRunFeatureStatus.cancelled),
          ),
          child: Scaffold(
            body: ChatAgentRunCard(
              runSyncId: 'run-1',
              onResume: (_, _) async {},
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.tap(
        find.byKey(const ValueKey(ScenarioKeys.agentRunRetryButton)),
      );
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), 'Retry this task');
      await tester.tap(find.text('Cancel').last);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(tester.takeException(), isNull);
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
    });

    testWidgets('retry submits with the phone keyboard open at 200% text', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(320, 640);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetViewInsets);
      tester.platformDispatcher.textScaleFactorTestValue = 2;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      String? submitted;
      await tester.pumpWidget(
        createTestApp(
          overrides: _overridesFor(
            _timelineState(AgentRunFeatureStatus.cancelled),
          ),
          child: Scaffold(
            body: SingleChildScrollView(
              child: ChatAgentRunCard(
                runSyncId: 'run-1',
                onResume: (_, task) async => submitted = task,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final retry = find.byKey(
        const ValueKey(ScenarioKeys.agentRunRetryButton),
      );
      await tester.ensureVisible(retry);
      await tester.tap(retry);
      await tester.pumpAndSettle();
      tester.view.viewInsets = const FakeViewPadding(bottom: 300);
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), '  Retry with keyboard  ');
      await tester.ensureVisible(find.text('Retry').last);
      await tester.tap(find.text('Retry').last);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(submitted, 'Retry with keyboard');
    });

    testWidgets('terminal run keeps activity details collapsed', (
      tester,
    ) async {
      await tester.pumpWidget(
        createTestApp(
          overrides: _overridesFor(
            _timelineState(
              AgentRunFeatureStatus.completed,
              steps: [
                _step(
                  id: 1,
                  title: AgentOrchestratorProgress.writingArtifact,
                  capability: 'agent_workspace_create_note',
                ),
              ],
            ),
            files: [
              AgentWorkspaceFile(
                id: 8,
                runId: 1,
                filePath: r'C:\Users\example\Documents\artifact.md',
                fileName: 'artifact.md',
                kind: AgentWorkspaceFileKind.artifact,
                fileSize: 512,
                mimeType: 'text/markdown',
                extractedText: '# Artifact',
                createdAt: DateTime(2026, 6, 8),
                updatedAt: DateTime(2026, 6, 8),
                localRevision: 0,
                pendingSync: false,
                isDeleted: false,
              ),
            ],
          ),
          child: const Scaffold(body: ChatAgentRunCard(runSyncId: 'run-1')),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Worked for 1s · 1 step'), findsOneWidget);
      expect(find.text('Writing artifact'), findsNothing);
      expect(
        find.byKey(const ValueKey(ScenarioKeys.agentRunArtifactsButton)),
        findsNothing,
      );
      expect(find.textContaining(r'C:\Users'), findsNothing);

      await tester.tap(
        find.byKey(const ValueKey(ScenarioKeys.chatAgentRunExpandButton)),
      );
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey(ScenarioKeys.agentRunTimelineRoot)),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey(ScenarioKeys.agentRunArtifactsButton)),
        findsOneWidget,
      );
    });

    testWidgets('live chip shows plan progress', (tester) async {
      final metadata = jsonEncode({
        'agentPlan': {
          'goal': 'Finish the task',
          'steps': [
            {
              'title': 'Inspect',
              'successCriteria': 'Understood',
              'status': 'done',
            },
            {
              'title': 'Implement',
              'successCriteria': 'Works',
              'status': 'pending',
            },
          ],
        },
      });
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            ..._overridesFor(
              _timelineState(AgentRunFeatureStatus.running, metadata: metadata),
            ),
            agentRunPresentationNowProvider.overrideWithValue(
              DateTime(2026, 6, 8, 0, 4),
            ),
          ],
          child: const Scaffold(body: ChatAgentRunCard(runSyncId: 'run-1')),
        ),
      );
      await tester.pump();

      expect(
        find.byKey(const ValueKey(ScenarioKeys.chatAgentRunChip)),
        findsOneWidget,
      );
      expect(find.text('1/2'), findsOneWidget);
      expect(find.textContaining('4m'), findsOneWidget);
      expect(
        find.byKey(const ValueKey(ScenarioKeys.chatAgentRunOpenButton)),
        findsOneWidget,
      );
    });

    testWidgets('terminal row hides usage and cost chips', (tester) async {
      await tester.pumpWidget(
        createTestApp(
          overrides: _overridesFor(
            _timelineState(
              AgentRunFeatureStatus.completed,
              usage: const AgentRunUsage(
                promptTokens: 100,
                completionTokens: 25,
                generationCount: 1,
                cost: 0.004,
              ),
            ),
          ),
          child: const Scaffold(body: ChatAgentRunCard(runSyncId: 'run-1')),
        ),
      );
      await tester.pump();

      expect(find.text('Worked for 1s'), findsOneWidget);
      expect(find.text('125'), findsNothing);
      expect(find.text(r'$0.004000'), findsNothing);
      expect(find.text('Unavailable'), findsNothing);
      expect(find.text(r'$0.000000'), findsNothing);
    });
  });
}

List<Override> _overridesFor(
  AgentRunTimelineState state, {
  _FakeLifecycleActions? actions,
  _FakePermissionActions? permissionActions,
  _FakeExternalActionActions? externalActionActions,
  List<AgentWorkspaceFile> files = const [],
  List<AgentRunSource> sources = const [],
  AgentRunLiveTraceSnapshot? liveTrace,
  Stream<AgentRunTimelineState>? timelineStream,
  Stream<AgentRunLiveTraceSnapshot>? liveTraceStream,
}) {
  return [
    _emptyWorkspaceRevisions,
    // These run snapshots have no delegated SQLite children. Actual child
    // projection and action coverage lives in runtime_child_permission_test.
    agentChildPermissionProvider.overrideWith((_, _) => Stream.value(const [])),
    agentRunBySyncIdProvider.overrideWith((_, _) => Stream.value(state.run)),
    agentRunTimelineProvider.overrideWith(
      (_, _) => timelineStream ?? Stream.value(state),
    ),
    agentRunSourcesProvider.overrideWith((_, _) => Stream.value(sources)),
    agentRunWorkspaceFilesProvider.overrideWith((_, _) => Stream.value(files)),
    agentRunProjectFileRevisionsProvider.overrideWith(
      (_, _) => Stream.value(const <AgentRunProjectFileRevision>[]),
    ),
    agentRunLiveTraceProvider.overrideWith((_, syncId) {
      return liveTraceStream ??
          Stream.value(liveTrace ?? AgentRunLiveTraceSnapshot.empty(syncId));
    }),
    messageAttachmentsProvider.overrideWith((_, _) {
      return Stream.value(const <Attachment>[]);
    }),
    agentArtifactEntriesProvider.overrideWith((_, _) {
      return Stream.value(
        files
            .where((file) => file.kind == AgentWorkspaceFileKind.artifact)
            .map(
              (file) => AgentArtifactEntry.fromFile(
                file,
                extractionStatus: file.extractedText == null
                    ? AgentWorkspaceExtractionStatus.unsupported
                    : AgentWorkspaceExtractionStatus.extracted,
                metadata: const {},
              ),
            )
            .toList(growable: false),
      );
    }),
    agentRunLifecycleActionsProvider.overrideWithValue(
      actions ?? _FakeLifecycleActions(),
    ),
    agentRunPermissionActionsProvider.overrideWithValue(
      permissionActions ?? _FakePermissionActions(),
    ),
    agentRunExternalActionActionsProvider.overrideWithValue(
      externalActionActions ?? _FakeExternalActionActions(),
    ),
  ];
}

AgentRunTimelineState _timelineState(
  AgentRunFeatureStatus status, {
  List<AgentRunStep> steps = const [],
  String? resultMarkdown,
  String? errorMessage,
  AgentRunUsage usage = const AgentRunUsage(),
  AgentPermissionState permissionState = AgentPermissionState.empty,
  List<AgentExternalActionDraft> visibleExternalActionDrafts = const [],
  List<AgentExternalActionDraft> pendingExternalActionDrafts = const [],
  AgentBrowserRecovery? browserRecovery,
  AgentConnectorAuthRecovery? connectorAuthRecovery,
  String? metadata,
}) {
  return AgentRunTimelineState(
    syncId: 'run-1',
    status: status,
    run: _runFor(
      status,
      resultMarkdown: resultMarkdown,
      errorMessage: errorMessage,
      metadata: metadata,
    ),
    steps: steps,
    usage: usage,
    permissionState: permissionState,
    visibleExternalActionDrafts: visibleExternalActionDrafts,
    pendingExternalActionDrafts: pendingExternalActionDrafts,
    browserRecovery: browserRecovery,
    connectorAuthRecovery: connectorAuthRecovery,
  );
}

AgentRun _runFor(
  AgentRunFeatureStatus status, {
  String? resultMarkdown,
  String? errorMessage,
  String? progressLabel,
  String? metadata,
}) {
  final now = DateTime(2026, 6, 8);
  return AgentRun(
    id: 1,
    title: 'Agent run',
    query: 'Agent request (12 bytes)',
    runType: 'agent_orchestrator',
    status: switch (status) {
      AgentRunFeatureStatus.queued => AgentRunStatus.queued,
      AgentRunFeatureStatus.running ||
      AgentRunFeatureStatus.retrying ||
      AgentRunFeatureStatus.cancelling ||
      AgentRunFeatureStatus.waitingForPermission ||
      AgentRunFeatureStatus.waitingForFeedback ||
      AgentRunFeatureStatus.browserRecoveryNeeded ||
      AgentRunFeatureStatus.confirmationNeeded => AgentRunStatus.running,
      AgentRunFeatureStatus.completed => AgentRunStatus.completed,
      AgentRunFeatureStatus.failed ||
      AgentRunFeatureStatus.interruptedRecoverable => AgentRunStatus.failed,
      AgentRunFeatureStatus.cancelled => AgentRunStatus.cancelled,
      AgentRunFeatureStatus.missing => AgentRunStatus.failed,
    },
    resultMarkdown: resultMarkdown,
    errorMessage: errorMessage,
    metadata: metadata,
    progressLabel: progressLabel,
    createdAt: now,
    updatedAt: now,
    completedAt:
        status == AgentRunFeatureStatus.running ||
            status == AgentRunFeatureStatus.browserRecoveryNeeded
        ? null
        : now,
    syncId: 'run-1',
    localRevision: 0,
    pendingSync: false,
    isDeleted: false,
  );
}

AgentBrowserRecovery _browserRecovery({
  required AgentBrowserBlockedReason reason,
  required AgentBrowserRecoveryAction action,
}) {
  return AgentBrowserRecovery.pending(
    id: 'chat-recovery',
    reason: reason,
    action: action,
    sessionId: 'browser-session-1',
    host: 'example.com',
    path: '/account',
    createdAt: DateTime.utc(2026, 7, 1, 10),
  );
}

AgentRunStep _step({
  required int id,
  required String title,
  required String capability,
}) {
  final now = DateTime(2026, 6, 8, 12);
  return AgentRunStep(
    id: id,
    runId: 1,
    stepIndex: id,
    title: title,
    capability: capability,
    status: AgentRunStepStatus.completed,
    outputJson: '{"permissionDecision":"notRequired","resultKeys":["ok"]}',
    startedAt: now,
    completedAt: now.add(const Duration(seconds: 1)),
    createdAt: now,
    updatedAt: now,
  );
}

Message _messageForAgentRun({
  required String content,
  required String requestMetadata,
}) {
  final now = DateTime(2026, 6, 8, 12);
  return Message(
    id: 99,
    conversationId: 1,
    content: content,
    role: MessageRole.assistant,
    status: MessageStatus.sent,
    createdAt: now,
    webSearchUsed: false,
    requestMetadata: requestMetadata,
    syncId: 'message-99',
    localRevision: 0,
    pendingSync: false,
    isDeleted: false,
  );
}

class _FakeLifecycleActions implements AgentRunLifecycleActions {
  String? cancelledRunSyncId;
  String? feedbackRunSyncId;
  String? feedback;
  String? extendedRunSyncId;
  bool continued = false;

  @override
  Future<void> cancelRun(String runSyncId) async {
    cancelledRunSyncId = runSyncId;
  }

  @override
  Future<bool> requestFeedbackPause(String runSyncId) async {
    feedbackRunSyncId = runSyncId;
    return true;
  }

  @override
  Future<bool> submitFeedback(String runSyncId, String feedback) async {
    feedbackRunSyncId = runSyncId;
    this.feedback = feedback;
    return true;
  }

  @override
  Future<AgentFeedbackSubmission> submitFeedbackResult(
    String runSyncId,
    String feedback,
  ) async => await submitFeedback(runSyncId, feedback)
      ? AgentFeedbackSubmission.accepted
      : AgentFeedbackSubmission.notWaiting;

  @override
  Future<bool> extendRunIterations(String runSyncId, {int extra = 10}) async {
    extendedRunSyncId = runSyncId;
    return true;
  }

  @override
  Future<AgentRunContinuationResult> continueAsNewRun({
    required AgentRun parentRun,
    required String userQuery,
    AgentOrchestratorContinuationKind continuationKind =
        AgentOrchestratorContinuationKind.continueRun,
  }) async {
    continued = true;
    return const AgentRunContinuationResult.started();
  }
}

class _FakePermissionActions implements AgentRunPermissionActions {
  @override
  Future<bool> resolveDelegatedRequest({
    required int runId,
    required int parentRunId,
    required AgentPermissionRequest request,
    required bool allow,
  }) async => false;

  final allowed = <String>[];
  final denied = <String>[];

  @override
  Future<void> allowSshTargetForChat({
    required int runId,
    required int conversationId,
    required String scope,
  }) async {}

  @override
  Future<void> allowOnceForRun({
    required int runId,
    required AgentPermissionCategory category,
    String? scope,
  }) async {
    allowed.add('$runId:${category.jsonName}${scope == null ? '' : ':$scope'}');
  }

  @override
  Future<void> denyForRun({
    required int runId,
    required AgentPermissionCategory category,
    String? scope,
  }) async {
    denied.add('$runId:${category.jsonName}${scope == null ? '' : ':$scope'}');
  }
}

class _FakeExternalActionActions implements AgentRunExternalActionActions {
  final confirmed = <String>[];
  final rejected = <String>[];

  @override
  Future<void> confirmDraft({
    required int runId,
    required AgentExternalActionDraft draft,
  }) async {
    confirmed.add('$runId:${draft.id}:${draft.confirmationToken}');
  }

  @override
  Future<void> rejectDraft({
    required int runId,
    required String draftId,
  }) async {
    rejected.add('$runId:$draftId');
  }
}
