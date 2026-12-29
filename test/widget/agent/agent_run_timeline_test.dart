// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:googleapis/calendar/v3.dart' show CalendarApi;
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/config/app_icons.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/config/accent_presets.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/scenario_keys.dart';
import 'package:unboundchat/core/utils/log_ref.dart';
import 'package:unboundchat/features/agent/data/providers/agent_artifacts_provider.dart';
import 'package:unboundchat/features/agent/data/providers/agent_run_history_provider.dart';
import 'package:unboundchat/features/agent/data/providers/agent_run_workspace_revisions_provider.dart';
import 'package:unboundchat/features/agent/data/providers/agent_workspace_files_provider.dart';
import 'package:unboundchat/features/agent/data/providers/agent_run_state_provider.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_workspace_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_failure_taxonomy.dart';
import 'package:unboundchat/features/agent/domain/agent_live_trace.dart';
import 'package:unboundchat/features/agent/domain/agent_browser_recovery.dart';
import 'package:unboundchat/features/agent/domain/agent_connector_auth_recovery.dart';
import 'package:unboundchat/features/connectors/domain/google_connector_scope_registry.dart';
import 'package:unboundchat/features/connectors/domain/models/connector_models.dart';
import 'package:unboundchat/features/connectors/presentation/google_connector_settings_controller.dart';
import 'package:unboundchat/features/settings/presentation/screens/google_connector_settings_screen.dart';
import 'package:unboundchat/features/agent/domain/agent_external_action_draft.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/features/agent/presentation/widgets/agent_run_timeline.dart';
import 'package:unboundchat/features/agent/presentation/widgets/run_timeline/agent_question_row.dart';
import 'package:unboundchat/features/agent/presentation/widgets/agent_run_status_visuals.dart';
import 'package:unboundchat/features/projects/data/repositories/project_repository.dart';
import 'package:unboundchat/services/agent/agent_orchestrator_models.dart';
import 'package:unboundchat/services/agent/agent_permission_service.dart';
import 'package:unboundchat/services/agent/browser/browser_upload_transport.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_database.dart';
import '../../helpers/test_provider_overrides.dart';
import '../../helpers/open_rail_golden_harness.dart';

void main() {
  group('AgentRunTimeline', () {
    setUp(() async {
      await initTestPreferences();
    });

    for (final overview in [false, true]) {
      for (final kind in ['sources', 'files', 'revisions']) {
        testWidgets(
          'regression resource $kind failure and isolated retry overview=$overview',
          (tester) async {
            final lines = <String>[];
            AppLogger.instance.installSessionSink(lines.add);
            addTearDown(AppLogger.instance.clearSessionSink);
            final loads = <String, int>{};
            final state = _timelineState(AgentRunFeatureStatus.completed);
            await tester.pumpWidget(
              createTestApp(
                overrides: _overridesFor(
                  state,
                  failedResource: kind,
                  resourceLoads: loads,
                ),
                child: Scaffold(
                  body: overview
                      ? AgentRunOverview(state: state)
                      : const AgentRunTimeline(runSyncId: 'run-1'),
                ),
              ),
            );
            await tester.pumpAndSettle();
            expect(find.text("Couldn't load this section"), findsOneWidget);
            expect(find.text('Retry'), findsOneWidget);
            expect(
              lines.any(
                (line) => line.contains(LogEvents.uiSectionUnavailable.id),
              ),
              isTrue,
            );
            expect(lines.join(), isNot(contains('private-resource-content')));
            expect(lines.join(), contains('async_read_failed'));
            await tester.tap(find.text('Retry'));
            await tester.pumpAndSettle();
            expect(loads[kind], 2);
            for (final other in [
              'sources',
              'files',
              'revisions',
            ].where((other) => other != kind)) {
              expect(loads[other], 1);
            }
            expect(find.text("Couldn't load this section"), findsNothing);
            expect(find.text('Retry'), findsNothing);
            expect(
              find.byKey(const ValueKey(ScenarioKeys.agentRunSourcesButton)),
              findsNothing,
            );
            expect(
              find.byKey(const ValueKey(ScenarioKeys.agentRunFilesButton)),
              findsNothing,
            );
            expect(
              find.byKey(const ValueKey(ScenarioKeys.agentRunArtifactsButton)),
              findsNothing,
            );
          },
        );
      }
      testWidgets(
        'regression resource loading remains visible overview=$overview',
        (tester) async {
          final state = _timelineState(AgentRunFeatureStatus.completed);
          await tester.pumpWidget(
            createTestApp(
              overrides: _overridesFor(state, resourceLoading: true),
              child: Scaffold(
                body: overview
                    ? AgentRunOverview(state: state)
                    : const AgentRunTimeline(runSyncId: 'run-1'),
              ),
            ),
          );
          await tester.pump();
          for (final kind in [
            'agent_run_sources',
            'agent_run_workspace_files',
            'agent_run_project_revisions',
          ]) {
            expect(
              find.descendant(
                of: find.byKey(ValueKey('agent-run-resource-state.$kind')),
                matching: find.byType(CircularProgressIndicator),
              ),
              findsOneWidget,
            );
          }
          await tester.pumpWidget(const SizedBox.shrink());
        },
      );
    }

    testWidgets('renders loading and missing states', (tester) async {
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            agentRunTimelineProvider.overrideWith(
              (_, _) => const Stream<AgentRunTimelineState>.empty(),
            ),
          ],
          child: const Scaffold(body: AgentRunTimeline(runSyncId: 'run-1')),
        ),
      );
      expect(find.text('Loading run...'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();

      await tester.pumpWidget(
        createTestApp(
          overrides: _overridesFor(AgentRunTimelineState.missing('run-1')),
          child: const Scaffold(body: AgentRunTimeline(runSyncId: 'run-1')),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Agent run not found'), findsOneWidget);
    });

    testWidgets('shows a saved question with accessible choices', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final db = createTestDatabase();
      addTearDown(db.close);
      final repository = AgentRunRepository(db);
      final requestedAt = DateTime.now().toUtc();
      final permissionState = AgentPermissionState(
        pendingRequests: [
          AgentPermissionRequest(
            category: AgentPermissionCategory.workspaceMetadataList,
            capabilityName: 'agent_ask_user',
            requestedAt: requestedAt,
            scope: 'q-test',
          ),
        ],
      );
      final metadata = jsonEncode({
        agentPermissionsMetadataKey: permissionState.toJson(),
        'agentQuestion': {
          'question': 'Which format should I use?',
          'options': ['PDF', 'Text'],
          'allow_free_text': true,
          'scope': 'q-test',
          // A crash between saving the answer and granting the pause leaves
          // this answer pending; the card must still let the user retry.
          'answer': 'PDF',
        },
      });
      final saved = await repository.createRun(
        query: 'Choose a format',
        title: 'Question run',
        metadata: jsonDecode(metadata) as Map<String, dynamic>,
      );
      await repository.updateRun(id: saved.id, status: AgentRunStatus.running);
      final overrides = [
        ..._overridesFor(
          _timelineState(
            AgentRunFeatureStatus.waitingForPermission,
            permissionState: permissionState,
            metadata: metadata,
          ),
        ),
        agentRunRepositoryProvider.overrideWithValue(repository),
        agentRunPermissionActionsProvider.overrideWithValue(
          AgentRunPermissionActions(AgentPermissionService(repository)),
        ),
      ];
      await tester.pumpWidget(
        createTestApp(
          overrides: overrides,
          child: const Scaffold(body: AgentRunTimeline(runSyncId: 'run-1')),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byType(AgentQuestionRow), findsOneWidget);
      expect(find.text('Which format should I use?'), findsOneWidget);
      expect(find.text('PDF'), findsOneWidget);
      expect(find.text('Text'), findsOneWidget);
      expect(find.byType(TextField), findsOneWidget);
      final choice = tester.widget<OutlinedButton>(
        find.widgetWithText(OutlinedButton, 'PDF'),
      );
      expect(choice.style?.minimumSize?.resolve({}), const Size(44, 44));
      await tester.pumpWidget(const SizedBox.shrink());
      tester.view.physicalSize = const Size(1024, 768);
      await tester.pumpWidget(
        createTestApp(
          overrides: overrides,
          theme: AppTheme.dark,
          child: const MediaQuery(
            data: MediaQueryData(textScaler: TextScaler.linear(2)),
            child: Scaffold(body: AgentRunTimeline(runSyncId: 'run-1')),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Which format should I use?'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.tap(find.byType(TextField));
      expect(tester.binding.focusManager.primaryFocus?.hasFocus, isTrue);
      await tester.tap(find.widgetWithText(OutlinedButton, 'PDF'));
      await tester.pumpAndSettle();
      final updated = await repository.getRun(saved.id);
      final answer = repository.decodeMetadata(
        updated.metadata,
      )['agentQuestion'];
      expect((answer as Map)['answer'], 'PDF');
      expect(answer['chosen_option'], 'PDF');
    });

    testWidgets(
      'renders plan goal and checked state only when metadata exists',
      (tester) async {
        final metadata = jsonEncode({
          'agentPlan': {
            'goal': 'Ship the explicit planner',
            'steps': [
              {
                'title': 'Implement planner',
                'successCriteria': 'Plan persists',
                'status': 'done',
              },
              {
                'title': 'Verify timeline',
                'successCriteria': 'Checklist renders',
                'status': 'pending',
              },
            ],
            'createdAtTurn': 0,
          },
        });
        await tester.pumpWidget(
          createTestApp(
            overrides: _overridesFor(
              _timelineState(AgentRunFeatureStatus.running, metadata: metadata),
            ),
            child: const Scaffold(body: AgentRunTimeline(runSyncId: 'run-1')),
          ),
        );
        await tester.pumpAndSettle();

        final card = find.byKey(const ValueKey('agent-plan-card'));
        expect(card, findsOneWidget);
        expect(find.text('Plan'), findsOneWidget);
        expect(find.text('Ship the explicit planner'), findsOneWidget);
        expect(find.textContaining('Implement planner'), findsOneWidget);
        expect(find.textContaining('Verify timeline'), findsOneWidget);
        expect(
          find.descendant(
            of: card,
            matching: find.byIcon(AppIcons.checkCircle),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: card,
            matching: find.byIcon(AppIcons.radioButtonUnchecked),
          ),
          findsOneWidget,
        );

        // Tear the first app down fully before pumping the plan-less state;
        // replacing the root in place can leave the previous provider state
        // rendered at assertion time.
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        await tester.pumpWidget(
          createTestApp(
            overrides: _overridesFor(
              _timelineState(AgentRunFeatureStatus.running),
            ),
            child: _staticMotion(
              const Scaffold(body: AgentRunTimeline(runSyncId: 'run-1')),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('agent-plan-card')), findsNothing);
      },
    );

    testWidgets('can suppress a duplicate overview without hiding activity', (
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
                  title: 'Inspect retained hierarchy',
                  status: AgentRunStepStatus.running,
                ),
              ],
            ),
          ),
          child: _staticMotion(
            const Scaffold(
              body: AgentRunTimeline(runSyncId: 'run-1', showOverview: false),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey(ScenarioKeys.agentRunStatusRow)),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey(ScenarioKeys.agentRunVitalsRow)),
        findsNothing,
      );
      expect(find.text('Inspect retained hierarchy'), findsOneWidget);
    });

    testWidgets('renders run statuses and lifecycle callbacks', (tester) async {
      final cases = <AgentRunFeatureStatus, String>{
        AgentRunFeatureStatus.queued: 'Queued',
        AgentRunFeatureStatus.running: 'Running',
        AgentRunFeatureStatus.retrying: 'Retrying',
        AgentRunFeatureStatus.waitingForPermission:
            'Waiting for your confirmation',
        AgentRunFeatureStatus.browserRecoveryNeeded: 'Browser needs your help',
        AgentRunFeatureStatus.waitingForFeedback: 'Waiting for your direction',
        AgentRunFeatureStatus.completed: 'Completed',
        AgentRunFeatureStatus.failed: 'Failed',
        AgentRunFeatureStatus.cancelled: 'Cancelled',
      };

      for (final entry in cases.entries) {
        await tester.pumpWidget(
          createTestApp(
            overrides: _overridesFor(_timelineState(entry.key)),
            child: _staticMotion(
              const Scaffold(body: AgentRunTimeline(runSyncId: 'run-1')),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text(entry.value), findsAtLeastNWidgets(1));
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
      }

      String? cancelled;
      var retried = false;
      await tester.pumpWidget(
        createTestApp(
          overrides: _overridesFor(
            _timelineState(AgentRunFeatureStatus.running),
          ),
          child: _staticMotion(
            Scaffold(
              body: AgentRunTimeline(
                runSyncId: 'run-1',
                onCancelRequested: (syncId) async => cancelled = syncId,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const ValueKey(ScenarioKeys.agentRunCancelButton)),
      );
      await tester.pumpAndSettle();
      // Stop is confirmation-gated since P107.
      expect(
        find.byKey(const ValueKey(ScenarioKeys.agentRunStopConfirmDialog)),
        findsOneWidget,
      );
      await tester.tap(find.byType(FilledButton).last);
      await tester.pumpAndSettle();
      expect(cancelled, 'run-1');
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();

      await tester.pumpWidget(
        createTestApp(
          overrides: _overridesFor(
            _timelineState(AgentRunFeatureStatus.completed),
          ),
          child: const Scaffold(body: AgentRunTimeline(runSyncId: 'run-1')),
        ),
      );
      await tester.pumpAndSettle();
      // Continue-in-new-run was removed: completed runs expose no lifecycle
      // action buttons anymore.
      expect(
        find.byKey(const ValueKey(ScenarioKeys.agentRunRetryButton)),
        findsNothing,
      );
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();

      await tester.pumpWidget(
        createTestApp(
          overrides: _overridesFor(
            _timelineState(AgentRunFeatureStatus.failed),
          ),
          child: Scaffold(
            body: AgentRunTimeline(
              runSyncId: 'run-1',
              onRetryRequested: (_) async => retried = true,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const ValueKey('agentRunPostMortemActionPrefix.retry')),
      );
      await tester.pumpAndSettle();
      expect(retried, isTrue);
    });

    testWidgets('retry input survives the dialog closing animation', (
      tester,
    ) async {
      final actions = _FakeLifecycleActions();
      await tester.pumpWidget(
        createTestApp(
          overrides: _overridesFor(
            _timelineState(AgentRunFeatureStatus.cancelled),
            lifecycleActions: actions,
          ),
          child: const Scaffold(body: AgentRunTimeline(runSyncId: 'run-1')),
        ),
      );
      await tester.pumpAndSettle();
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
      final actions = _FakeLifecycleActions();
      await tester.pumpWidget(
        createTestApp(
          overrides: _overridesFor(
            _timelineState(AgentRunFeatureStatus.cancelled),
            lifecycleActions: actions,
          ),
          child: const Scaffold(
            body: SingleChildScrollView(
              child: AgentRunTimeline(runSyncId: 'run-1'),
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
      await tester.ensureVisible(find.text('Continue'));
      await tester.tap(find.text('Continue'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(actions.continuedQuery, 'Retry with keyboard');
    });

    testWidgets('renders actionable post-mortem with category and details', (
      tester,
    ) async {
      await tester.pumpWidget(
        createTestApp(
          overrides: _overridesFor(
            _timelineState(
              AgentRunFeatureStatus.failed,
              errorMessage: 'Agent failed: SocketException',
              failureCategory: AgentFailureCategory.network,
              metadata: jsonEncode({'failureCategory': 'network'}),
            ),
          ),
          child: const Scaffold(body: AgentRunTimeline(runSyncId: 'run-1')),
        ),
      );
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey(ScenarioKeys.agentRunPostMortemCard)),
        findsOneWidget,
      );
      expect(find.textContaining('Unknown host'), findsOneWidget);
      expect(
        find.textContaining('Wait a moment and try again.'),
        findsOneWidget,
      );
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();

      // Without a category the card still gives a safe generic narrative.
      await tester.pumpWidget(
        createTestApp(
          overrides: _overridesFor(
            _timelineState(
              AgentRunFeatureStatus.failed,
              errorMessage: 'Agent failed: StateError',
            ),
          ),
          child: const Scaffold(body: AgentRunTimeline(runSyncId: 'run-1')),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey(ScenarioKeys.agentRunPostMortemCard)),
        findsOneWidget,
      );
      expect(find.textContaining('Agent failed: StateError'), findsNothing);
      await tester.tap(
        find.byKey(const ValueKey(ScenarioKeys.agentRunPostMortemDetails)),
      );
      await tester.pump();
      expect(find.textContaining('Agent failed: StateError'), findsOneWidget);
    });

    testWidgets('renders connector auth recovery card that opens the '
        'connector settings screen', (tester) async {
      final (overrides: dbOverrides, db: _) = createTestOverrides();
      final recovery = AgentConnectorAuthRecovery(
        reason: AgentConnectorAuthBlockedReason.notConnected,
        family: AgentConnectorFamily.gmail,
        scopeClass: AgentConnectorScopeClass.read,
        capabilityName: 'agent_connector_search_gmail',
        createdAt: DateTime.utc(2026, 7, 3, 9),
      );
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            ...dbOverrides,
            ...streamOverrides(),
            ..._overridesFor(
              _timelineState(
                AgentRunFeatureStatus.completed,
                resultMarkdown: 'Done without Gmail.',
                connectorAuthRecovery: recovery,
              ),
            ),
            googleConnectorSettingsSnapshotProvider.overrideWith(
              (_) => Stream.value(GoogleConnectorSettingsSnapshot.empty),
            ),
          ],
          child: const Scaffold(body: AgentRunTimeline(runSyncId: 'run-1')),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Google access needed'), findsOneWidget);
      expect(
        find.textContaining('No Gmail account is connected'),
        findsOneWidget,
      );
      final connectButton = find.byKey(
        const ValueKey(
          '${ScenarioKeys.agentConnectorAuthRecoveryConnectButtonPrefix}'
          '.gmail',
        ),
      );
      expect(connectButton, findsOneWidget);

      await tester.ensureVisible(connectButton);
      await tester.tap(connectButton);
      await tester.pumpAndSettle();

      expect(find.byType(GoogleConnectorSettingsScreen), findsOneWidget);
    });

    testWidgets('not-connected recovery asks to reconnect only when the '
        'failing account still has a row', (tester) async {
      final snapshots = StreamController<GoogleConnectorSettingsSnapshot>();
      addTearDown(snapshots.close);
      Future<void> showAccounts(List<ConnectorAccountSummary> accounts) async {
        snapshots.add(
          GoogleConnectorSettingsSnapshot.fromAccounts(
            accounts: accounts,
            cursors: const [],
          ),
        );
        await tester.pumpAndSettle();
      }

      await tester.pumpWidget(
        createTestApp(
          overrides: [
            ..._overridesFor(
              _timelineState(
                AgentRunFeatureStatus.completed,
                resultMarkdown: 'Done without Gmail.',
                connectorAuthRecovery: AgentConnectorAuthRecovery(
                  reason: AgentConnectorAuthBlockedReason.notConnected,
                  family: AgentConnectorFamily.gmail,
                  scopeClass: AgentConnectorScopeClass.read,
                  accountRef: _connectorAccountA,
                  createdAt: DateTime.utc(2026, 7, 3, 9),
                ),
              ),
            ),
            googleConnectorSettingsSnapshotProvider.overrideWith(
              (_) => snapshots.stream,
            ),
          ],
          child: const Scaffold(body: AgentRunTimeline(runSyncId: 'run-1')),
        ),
      );
      final connectBody = find.text(
        'No Gmail account is connected. Connect Google in Settings, then ask '
        'the agent to try again.',
      );
      final reconnectBody = find.text(
        'Access to Gmail has stopped working. Reconnect Google in Settings, '
        'then ask the agent to try again.',
      );
      final connectButton = find.widgetWithText(FilledButton, 'Connect Google');
      final reconnectButton = find.widgetWithText(
        FilledButton,
        'Reconnect Google',
      );

      // No snapshot yet: the card keeps the Connect wording while loading.
      await tester.pumpAndSettle();
      expect(connectBody, findsOneWidget);
      expect(connectButton, findsOneWidget);

      await showAccounts(const []);
      expect(connectBody, findsOneWidget);
      expect(connectButton, findsOneWidget);
      expect(reconnectBody, findsNothing);
      expect(reconnectButton, findsNothing);

      // The reference matches no row: another account does not count.
      await showAccounts([
        _googleAccount(id: 2, accountUuid: _connectorAccountB),
      ]);
      expect(connectBody, findsOneWidget);
      expect(connectButton, findsOneWidget);
      expect(reconnectBody, findsNothing);
      expect(reconnectButton, findsNothing);

      await showAccounts([
        _googleAccount(
          id: 1,
          accountUuid: _connectorAccountA,
          status: ConnectorAccountStatus.authExpired,
        ),
      ]);
      expect(reconnectBody, findsOneWidget);
      expect(reconnectButton, findsOneWidget);
      expect(connectBody, findsNothing);
      expect(connectButton, findsNothing);
    });

    testWidgets('legacy connector recovery follows the primary account grant', (
      tester,
    ) async {
      final recovery = AgentConnectorAuthRecovery(
        reason: AgentConnectorAuthBlockedReason.notConnected,
        family: AgentConnectorFamily.gmail,
        scopeClass: AgentConnectorScopeClass.read,
        createdAt: DateTime.utc(2026, 7, 3, 9),
      );
      final primary = _googleAccount(id: 1, accountUuid: _connectorAccountA);
      final secondary = _googleAccount(
        id: 2,
        accountUuid: _connectorAccountB,
        grantedScopes: [
          ...GoogleConnectorOperation.gmailMetadataList.requiredScopes,
          ...GoogleConnectorOperation.gmailContentRead.requiredScopes,
        ],
      );
      final snapshots = StreamController<GoogleConnectorSettingsSnapshot>();
      addTearDown(snapshots.close);
      void updatePrimary(ConnectorAccountSummary account) {
        snapshots.add(
          GoogleConnectorSettingsSnapshot(
            accounts: [primary, secondary],
            primaryAccount: account,
            status: GoogleConnectorSettingsStatus.connected,
            grantedProducts: const {GoogleConnectorProduct.gmail},
            productAccess: const {
              GoogleConnectorProduct.gmail: GoogleConnectorProductAccess(
                readGranted: true,
                writeGranted: false,
                writeSupported: true,
              ),
            },
          ),
        );
      }

      await tester.pumpWidget(
        createTestApp(
          overrides: [
            ..._overridesFor(
              _timelineState(
                AgentRunFeatureStatus.completed,
                resultMarkdown: 'Done.',
                connectorAuthRecovery: AgentConnectorAuthRecovery.tryFromJson(
                  recovery.toJson(),
                ),
              ),
            ),
            googleConnectorSettingsSnapshotProvider.overrideWith(
              (_) => snapshots.stream,
            ),
          ],
          child: const Scaffold(body: AgentRunTimeline(runSyncId: 'run-1')),
        ),
      );
      updatePrimary(primary);
      await tester.pumpAndSettle();
      expect(find.text('Google access needed'), findsOneWidget);
      // No recorded account: an existing primary row gets the Reconnect wording.
      expect(
        find.textContaining('Access to Gmail has stopped working'),
        findsOneWidget,
      );
      expect(
        find.widgetWithText(FilledButton, 'Reconnect Google'),
        findsOneWidget,
      );

      updatePrimary(secondary);
      await tester.pumpAndSettle();
      expect(find.text('Google access needed'), findsNothing);
    });

    testWidgets('recorded Calendar recovery follows the failing account UUID', (
      tester,
    ) async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final repository = AgentRunRepository(db);
      final run = await repository.createRun(
        query: 'Find my events',
        title: 'Calendar run',
        executionSyncId: 'run-1',
      );
      final recovery = AgentConnectorAuthRecovery.fromCapabilityResult(
        capabilityName: 'agent_connector_list_calendar_events',
        data: connectorAuthFailureResultFields(
          reason: AgentConnectorAuthBlockedReason.scopeMissing,
          family: AgentConnectorFamily.calendar,
          scopeClass: AgentConnectorScopeClass.read,
          accountRef: _connectorAccountA,
        ),
      )!;
      await repository.updateActiveRunMetadata(
        id: run.id,
        update: (metadata) => {
          ...metadata,
          agentConnectorAuthRecoveryMetadataKey: recovery.toJson(),
        },
      );
      await repository.updateRun(
        id: run.id,
        status: AgentRunStatus.completed,
        resultMarkdown: 'Done.',
      );

      final snapshots = StreamController<GoogleConnectorSettingsSnapshot>();
      addTearDown(snapshots.close);
      const eventRead = CalendarApi.calendarEventsReadonlyScope;
      const listRead = CalendarApi.calendarCalendarlistReadonlyScope;
      const fullAccess = [eventRead, listRead, CalendarApi.calendarEventsScope];
      ConnectorAccountSummary calendarA(
        List<String> scopes, {
        ConnectorAccountStatus status = ConnectorAccountStatus.connected,
      }) => _googleAccount(
        id: 1,
        accountUuid: _connectorAccountA,
        provider: ConnectorProviderType.googleCalendar,
        grantedScopes: scopes,
        status: status,
      );
      ConnectorAccountSummary calendarB(List<String> scopes, {int id = 2}) =>
          _googleAccount(
            id: id,
            accountUuid: _connectorAccountB,
            provider: ConnectorProviderType.googleCalendar,
            grantedScopes: scopes,
          );
      Future<void> showAccounts(List<ConnectorAccountSummary> accounts) async {
        snapshots.add(
          GoogleConnectorSettingsSnapshot.fromAccounts(
            accounts: accounts,
            cursors: const [],
          ),
        );
        await tester.pumpAndSettle();
      }

      await tester.pumpWidget(
        createTestApp(
          overrides: [
            ..._overridesFor(
              AgentRunTimelineState.missing('run-1'),
              usePersistedTimeline: true,
            ),
            agentRunRepositoryProvider.overrideWithValue(repository),
            googleConnectorSettingsSnapshotProvider.overrideWith(
              (_) => snapshots.stream,
            ),
          ],
          child: const Scaffold(body: AgentRunTimeline(runSyncId: 'run-1')),
        ),
      );
      final card = find.text('Google access needed');
      final aMissingList = calendarA([
        eventRead,
        CalendarApi.calendarEventsScope,
      ]);
      await showAccounts([
        aMissingList,
        calendarB([listRead]),
      ]);
      expect(card, findsOneWidget);
      expect(
        find.textContaining('Reconnect Google in Settings'),
        findsOneWidget,
      );

      await showAccounts([aMissingList, calendarB(fullAccess)]);
      expect(card, findsOneWidget);

      await showAccounts([calendarA(fullAccess), calendarB(fullAccess)]);
      expect(card, findsNothing);

      await showAccounts([
        calendarA(fullAccess, status: ConnectorAccountStatus.authExpired),
        calendarB(fullAccess),
      ]);
      expect(card, findsOneWidget);

      // Another device can assign the missing account's integer ID to B.
      await showAccounts([calendarB(fullAccess, id: 1)]);
      expect(card, findsOneWidget);

      await repository.updateRun(
        id: run.id,
        metadata: {
          agentConnectorAuthRecoveryMetadataKey: {
            ...recovery.toJson(),
            'account_ref': 1,
          },
        },
      );
      await tester.pumpAndSettle();
      expect(card, findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(Duration.zero);
    });

    testWidgets('renders step statuses and safe details', (tester) async {
      final state = _timelineState(
        AgentRunFeatureStatus.running,
        steps: [
          _step(id: 1, title: 'Queued step', status: AgentRunStepStatus.queued),
          _step(
            id: 2,
            title: 'Running step',
            status: AgentRunStepStatus.running,
            startedAt: DateTime(2026, 6, 8, 12),
          ),
          _step(
            id: 3,
            title: 'Completed step',
            status: AgentRunStepStatus.completed,
            startedAt: DateTime(2026, 6, 8, 12),
            completedAt: DateTime(2026, 6, 8, 12, 0, 3),
          ),
          _step(
            id: 4,
            title: 'Failed step',
            status: AgentRunStepStatus.failed,
            errorMessage:
                'Capability failed safely\n#0 C:\\Users\\example\\secret.dart',
          ),
          _step(
            id: 5,
            title: 'Skipped step',
            status: AgentRunStepStatus.skipped,
          ),
          _step(
            id: 6,
            title: AgentOrchestratorProgress.retrying,
            status: AgentRunStepStatus.completed,
            inputJson: jsonEncode({
              'version': 1,
              'source': 'agent_orchestrator',
              'action': AgentOrchestratorProgress.retrying,
              'safeFields': {'target': 'model', 'attempt': 1, 'nextAttempt': 2},
            }),
          ),
          _step(
            id: 7,
            title: r'C:\Users\example\private-progress.txt',
            detail: 'Raw private progress detail',
            status: AgentRunStepStatus.completed,
            outputJson: jsonEncode({
              'source': 'deep_research',
              'kind': 'source_gathering',
              'topicCount': 2,
            }),
          ),
        ],
      );

      await tester.pumpWidget(
        createTestApp(
          overrides: _overridesFor(state),
          child: _staticMotion(
            const Scaffold(body: AgentRunTimeline(runSyncId: 'run-1')),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Queued'), findsAtLeastNWidgets(1));
      expect(find.text('Running'), findsAtLeastNWidgets(1));
      expect(find.text('Completed'), findsAtLeastNWidgets(1));
      expect(find.text('Failed'), findsAtLeastNWidgets(1));
      expect(find.text('Skipped'), findsOneWidget);
      expect(find.text('Took 3s'), findsOneWidget);
      expect(find.text('Retrying model, attempt 2'), findsOneWidget);
      expect(find.text('Capability failed safely'), findsOneWidget);
      expect(find.text('Gathering sources'), findsOneWidget);
      expect(find.text('Processing 2 topics'), findsOneWidget);
      expect(find.textContaining('secret.dart'), findsNothing);
      expect(find.textContaining('private-progress.txt'), findsNothing);
      expect(find.textContaining('Raw private progress'), findsNothing);
    });

    testWidgets('renders file operation timeline rows with recovery hints', (
      tester,
    ) async {
      final state = _timelineState(
        AgentRunFeatureStatus.failed,
        steps: [
          _step(
            id: 8,
            title: 'Agent capability',
            capability: 'agent_workspace_copy_file',
            status: AgentRunStepStatus.completed,
            inputJson: jsonEncode({
              'version': 1,
              'capability': 'agent_workspace_copy_file',
              'category': 'workspaceArtifactWrite',
              'permissionDecision': 'allow',
              'fileOperation': {
                'operation_kind': 'copy',
                'scope': 'workspace',
                'phase': 'start',
                'source_file_name': 'report.md',
                'target_file_name': 'report-copy.md',
              },
            }),
            outputJson: jsonEncode({
              'version': 1,
              'capability': 'agent_workspace_copy_file',
              'category': 'workspaceArtifactWrite',
              'permissionDecision': 'allow',
              'status': 'completed',
              'fileOperation': {
                'operation_kind': 'copy',
                'scope': 'workspace',
                'phase': 'finish',
                'source_file_name': 'report.md',
                'file_name': 'report-copy.md',
                'target_file_name': 'report-copy.md',
                'current_revision': 1,
                'copied': true,
              },
            }),
          ),
          _step(
            id: 9,
            title: 'Agent capability',
            capability: 'agent_project_write_text_file',
            status: AgentRunStepStatus.failed,
            inputJson: jsonEncode({
              'version': 1,
              'capability': 'agent_project_write_text_file',
              'category': 'projectVaultWrite',
              'permissionDecision': 'allow',
              'fileOperation': {
                'operation_kind': 'write',
                'scope': 'project',
                'phase': 'start',
                'file_name': 'plan.md',
                'mode': 'overwrite',
                'expected_revision': 2,
              },
            }),
            outputJson: jsonEncode({
              'version': 1,
              'capability': 'agent_project_write_text_file',
              'category': 'projectVaultWrite',
              'permissionDecision': 'allow',
              'status': 'failed',
              'fileOperation': {
                'operation_kind': 'write',
                'scope': 'project',
                'phase': 'finish',
                'error_type': 'revision_conflict',
                'recovery_hint_key': 'revision_conflict',
              },
            }),
            errorMessage: 'Capability returned an error.',
          ),
        ],
      );

      await tester.pumpWidget(
        createTestApp(
          overrides: _overridesFor(state),
          child: const Scaffold(body: AgentRunTimeline(runSyncId: 'run-1')),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Copy workspace file'), findsOneWidget);
      expect(
        find.text('report.md to report-copy.md, Revision 1'),
        findsOneWidget,
      );
      expect(find.text('Write project text file'), findsOneWidget);
      expect(find.text('plan.md, Mode Overwrite, Revision 2'), findsOneWidget);
      expect(
        find.text(
          'The file changed since this action was prepared. Reopen it and retry with the latest revision.',
        ),
        findsOneWidget,
      );
      expect(find.textContaining(r'C:\Users'), findsNothing);
    });

    testWidgets('links project file revisions from run resources', (
      tester,
    ) async {
      final now = DateTime(2026, 6, 8, 12);
      final change = AgentRunProjectFileRevision(
        file: ProjectFile(
          id: 7,
          projectId: 3,
          filePath: r'C:\Users\example\Documents\Projects\private\changed.md',
          fileName: 'changed.md',
          kind: ProjectFileKind.artifact,
          mimeType: 'text/markdown',
          fileSize: 4096,
          currentRevision: 3,
          createdAt: now,
          updatedAt: now,
          localRevision: 0,
          pendingSync: false,
          isDeleted: false,
        ),
        revision: ProjectFileRevision(
          id: 11,
          projectFileId: 7,
          revisionNumber: 3,
          filePath:
              r'C:\Users\example\Documents\Projects\private\changed.r3.md',
          fileSize: 4096,
          mimeType: 'text/markdown',
          createdAt: now,
          createdBy: 'agent',
          agentRunId: 1,
        ),
      );

      await tester.pumpWidget(
        createTestApp(
          overrides: _overridesFor(
            _timelineState(AgentRunFeatureStatus.completed),
            projectFileRevisions: [change],
          ),
          child: const Scaffold(body: AgentRunTimeline(runSyncId: 'run-1')),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('1 project files'), findsOneWidget);
      await tester.tap(find.text('1 project files'));
      await tester.pumpAndSettle();

      expect(find.text('Project changes'), findsOneWidget);
      expect(find.text('changed.md'), findsOneWidget);
      expect(find.textContaining('Revision 3'), findsOneWidget);
      expect(find.textContaining(r'C:\Users'), findsNothing);
    });

    testWidgets(
      'request approval wording stays readable at small and large sizes',
      (tester) async {
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        tester.view.devicePixelRatio = 1;
        final semantics = tester.ensureSemantics();
        try {
          for (final width in [390.0, 1024.0]) {
            for (final dark in [false, true]) {
              tester.view.physicalSize = Size(width, 844);
              await tester.pumpWidget(
                createTestApp(
                  overrides: _overridesFor(
                    _timelineState(
                      AgentRunFeatureStatus.waitingForPermission,
                      permissionState: AgentPermissionState(
                        pendingRequests: [
                          AgentPermissionRequest(
                            category: AgentPermissionCategory.webSearch,
                            capabilityName: 'v2_web_search',
                            requestedAt: DateTime.now(),
                          ),
                        ],
                      ),
                    ),
                  ),
                  theme: dark ? AppTheme.dark : AppTheme.light,
                  child: const MediaQuery(
                    data: MediaQueryData(
                      textScaler: TextScaler.linear(2),
                      disableAnimations: true,
                    ),
                    child: Scaffold(
                      body: SingleChildScrollView(
                        child: AgentRunTimeline(runSyncId: 'run-1'),
                      ),
                    ),
                  ),
                ),
              );
              await tester.pumpAndSettle();
              expect(
                find.text('Allow this request for this task'),
                findsOneWidget,
              );
              expect(
                find.byWidgetPredicate(
                  (widget) =>
                      widget is Semantics &&
                      widget.properties.button == true &&
                      widget.properties.label ==
                          'Allow this request for this task',
                ),
                findsOneWidget,
              );
              expect(tester.takeException(), isNull);
              await tester.pumpWidget(const SizedBox.shrink());
            }
          }
        } finally {
          semantics.dispose();
        }
      },
    );

    testWidgets('renders permission wait and resource sheets safely', (
      tester,
    ) async {
      const longUrl =
          'https://example.com/a/very/long/path?token=secret-token&query=value';
      final state = _timelineState(
        AgentRunFeatureStatus.waitingForPermission,
        permissionState: AgentPermissionState(
          pendingRequests: [
            AgentPermissionRequest(
              category: AgentPermissionCategory.webSearch,
              capabilityName: 'agent_web_search',
              requestedAt: DateTime(2026, 6, 8, 12),
            ),
          ],
        ),
      );

      await tester.pumpWidget(
        createTestApp(
          overrides: _overridesFor(
            state,
            sources: [
              AgentRunSource(
                id: 1,
                runId: 1,
                url: longUrl,
                title:
                    'A very long source title that should wrap cleanly without exposing the full URL',
                snippet: 'A bounded source excerpt that should be visible.',
                sourceKind: AgentRunSourceKind.web,
                createdAt: DateTime(2026, 6, 8),
              ),
              AgentRunSource(
                id: 2,
                runId: 1,
                url: 'http://127.0.0.1/admin?token=secret-token',
                title: 'Local source',
                sourceKind: AgentRunSourceKind.web,
                createdAt: DateTime(2026, 6, 8),
              ),
            ],
            files: [
              AgentWorkspaceFile(
                id: 1,
                runId: 1,
                filePath: r'C:\Users\example\Documents\secret-report.md',
                fileName: r'C:\Users\example\Documents\secret-report.md',
                kind: AgentWorkspaceFileKind.document,
                fileSize: 2048,
                createdAt: DateTime(2026, 6, 8),
                updatedAt: DateTime(2026, 6, 8),
                localRevision: 0,
                pendingSync: false,
                isDeleted: false,
              ),
              AgentWorkspaceFile(
                id: 2,
                runId: 1,
                filePath: r'C:\Users\example\Documents\artifact.md',
                fileName: 'artifact.md',
                kind: AgentWorkspaceFileKind.artifact,
                fileSize: 512,
                createdAt: DateTime(2026, 6, 8),
                updatedAt: DateTime(2026, 6, 8),
                localRevision: 0,
                pendingSync: false,
                isDeleted: false,
              ),
            ],
          ),
          child: const Scaffold(body: AgentRunTimeline(runSyncId: 'run-1')),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Allow this request for this task'), findsOneWidget);

      expect(
        find.text('Waiting for your confirmation'),
        findsAtLeastNWidgets(1),
      );
      expect(
        find.text('Allow the agent to search the web for this run.'),
        findsOneWidget,
      );
      expect(find.text('2 sources'), findsOneWidget);
      expect(find.text('1 file'), findsOneWidget);
      expect(find.text('1 artifact'), findsOneWidget);

      await tester.tap(
        find.byKey(const ValueKey(ScenarioKeys.agentRunSourcesButton)),
      );
      await tester.pumpAndSettle();
      expect(find.text('Sources'), findsOneWidget);
      expect(find.textContaining('example.com'), findsOneWidget);
      expect(
        find.text('A bounded source excerpt that should be visible.'),
        findsOneWidget,
      );
      expect(find.textContaining('secret-token'), findsNothing);
      expect(find.text('Local source'), findsOneWidget);
      expect(find.textContaining('127.0.0.1'), findsNothing);
      expect(
        find.byKey(
          const ValueKey(
            '${ScenarioKeys.agentRunResourceActionPrefix}.source.2',
          ),
        ),
        findsNothing,
      );
      await tester.tap(find.byTooltip('Close'));
      await tester.pumpAndSettle();

      await tester.tap(
        find.byKey(const ValueKey(ScenarioKeys.agentRunFilesButton)),
      );
      await tester.pumpAndSettle();
      expect(find.text('Workspace files'), findsOneWidget);
      expect(find.text('secret-report.md'), findsOneWidget);
      expect(find.textContaining(r'C:\Users'), findsNothing);
      await tester.tap(find.byTooltip('Close'));
      await tester.pumpAndSettle();

      await tester.tap(
        find.byKey(const ValueKey(ScenarioKeys.agentRunArtifactsButton)),
      );
      await tester.pumpAndSettle();
      expect(find.text('Artifacts'), findsOneWidget);
      expect(
        find.byKey(const ValueKey(ScenarioKeys.agentArtifactBrowserSheet)),
        findsOneWidget,
      );
      // The inline preview card behind the sheet also shows the file name —
      // assert the sheet itself lists the artifact.
      expect(
        find.descendant(
          of: find.byKey(
            const ValueKey(ScenarioKeys.agentArtifactBrowserSheet),
          ),
          matching: find.text('artifact.md'),
        ),
        findsOneWidget,
      );
      expect(find.textContaining(r'C:\Users'), findsNothing);
    });

    testWidgets('artifact writing step opens artifact browser', (tester) async {
      final artifact = AgentWorkspaceFile(
        id: 4,
        runId: 1,
        filePath: r'C:\Users\example\Documents\artifact.md',
        fileName: 'artifact.md',
        kind: AgentWorkspaceFileKind.artifact,
        fileSize: 512,
        mimeType: 'text/markdown',
        extractedText: '# Artifact preview',
        metadata: jsonEncode({'generated': true}),
        createdAt: DateTime(2026, 6, 8),
        updatedAt: DateTime(2026, 6, 8),
        localRevision: 0,
        pendingSync: false,
        isDeleted: false,
      );
      await tester.pumpWidget(
        createTestApp(
          overrides: _overridesFor(
            _timelineState(
              AgentRunFeatureStatus.completed,
              steps: [
                _step(
                  id: 9,
                  title: AgentOrchestratorProgress.writingArtifact,
                  status: AgentRunStepStatus.completed,
                  inputJson: jsonEncode({
                    'version': 1,
                    'source': 'agent_orchestrator',
                    'action': AgentOrchestratorProgress.writingArtifact,
                    'safeFields': {'resultCharCount': 120},
                  }),
                ),
              ],
            ),
            files: [artifact],
            artifactActions: _FakeArtifactActions(
              preview: AgentArtifactPreview(
                entry: AgentArtifactEntry.fromFile(
                  artifact,
                  extractionStatus: AgentWorkspaceExtractionStatus.extracted,
                  metadata: const {'generated': true},
                ),
                previewKind: AgentArtifactPreviewKind.markdown,
                text: '# Artifact preview',
                isTruncated: false,
              ),
            ),
          ),
          child: const Scaffold(body: AgentRunTimeline(runSyncId: 'run-1')),
        ),
      );
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey(ScenarioKeys.agentRunArtifactPreviewCard)),
        findsOneWidget,
      );
      expect(find.text('# Artifact preview'), findsOneWidget);

      await tester.tap(
        find.byKey(
          const ValueKey('${ScenarioKeys.agentRunArtifactStepOpenPrefix}.9'),
        ),
      );
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey(ScenarioKeys.agentArtifactBrowserSheet)),
        findsOneWidget,
      );
      // The inline preview card behind the sheet also shows the file name —
      // assert the sheet itself lists the artifact.
      expect(
        find.descendant(
          of: find.byKey(
            const ValueKey(ScenarioKeys.agentArtifactBrowserSheet),
          ),
          matching: find.text('artifact.md'),
        ),
        findsOneWidget,
      );
      expect(find.textContaining(r'C:\Users'), findsNothing);
    });

    testWidgets('hides zero-count resources on a finished run', (tester) async {
      await tester.pumpWidget(
        createTestApp(
          overrides: _overridesFor(
            _timelineState(AgentRunFeatureStatus.completed),
          ),
          child: const Scaffold(body: AgentRunTimeline(runSyncId: 'run-1')),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('0 files'), findsNothing);
      expect(
        find.byKey(const ValueKey(ScenarioKeys.agentRunFilesButton)),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey(ScenarioKeys.agentRunSourcesButton)),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey(ScenarioKeys.agentRunArtifactsButton)),
        findsNothing,
      );
    });

    testWidgets('live run with no files offers Add files instead of zero', (
      tester,
    ) async {
      await tester.pumpWidget(
        createTestApp(
          overrides: _overridesFor(
            _timelineState(AgentRunFeatureStatus.waitingForFeedback),
          ),
          child: const Scaffold(body: AgentRunTimeline(runSyncId: 'run-1')),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('0 files'), findsNothing);
      expect(
        find.descendant(
          of: find.byKey(const ValueKey(ScenarioKeys.agentRunFilesButton)),
          matching: find.text('Add files'),
        ),
        findsOneWidget,
      );
      await tester.tap(
        find.byKey(const ValueKey(ScenarioKeys.agentRunFilesButton)),
      );
      await tester.pumpAndSettle();

      expect(find.text('Workspace files'), findsOneWidget);
      expect(find.text('No workspace files'), findsOneWidget);
    });

    testWidgets('renders external action summary and confirmation buttons', (
      tester,
    ) async {
      final semantics = tester.ensureSemantics();
      final actions = _FakeExternalActionActions();
      final now = DateTime(2026, 6, 8, 12);
      final draft = AgentExternalActionDraft.create(
        id: 'draft_1',
        confirmationToken: 'token_1',
        provider: 'google-drive',
        actionType: AgentExternalActionType.driveShare,
        targetSummary: 'Drive file Quarterly plan',
        riskLevel: AgentExternalActionRiskLevel.high,
        sanitizedPayloadSummary: 'Share Drive item with example.com',
        createdAt: now,
        expiresAt: now.add(const Duration(minutes: 5)),
      );
      final state = _timelineState(
        AgentRunFeatureStatus.confirmationNeeded,
        visibleExternalActionDrafts: [draft],
        pendingExternalActionDrafts: [draft],
      );

      await tester.pumpWidget(
        createTestApp(
          overrides: _overridesFor(state, externalActionActions: actions),
          child: const Scaffold(body: AgentRunTimeline(runSyncId: 'run-1')),
        ),
      );
      await tester.pumpAndSettle();

      final confirmKey = ValueKey(
        '${ScenarioKeys.agentExternalActionConfirmButtonPrefix}.${draft.id}',
      );
      final rejectKey = ValueKey(
        '${ScenarioKeys.agentExternalActionRejectButtonPrefix}.${draft.id}',
      );

      expect(find.text('Review external action'), findsOneWidget);
      expect(find.text('Action: Share Drive item'), findsOneWidget);
      expect(find.text('Provider: google-drive'), findsOneWidget);
      expect(find.text('Target: Drive file Quarterly plan'), findsOneWidget);
      expect(
        find.text('Summary: Share Drive item with example.com'),
        findsOneWidget,
      );
      expect(
        find.text(
          'Drive changes are limited to app-created or explicitly granted files.',
        ),
        findsOneWidget,
      );
      expect(find.text('High risk'), findsOneWidget);
      expect(find.byKey(confirmKey), findsOneWidget);
      expect(find.byKey(rejectKey), findsOneWidget);
      expect(
        tester.getSemantics(find.byKey(confirmKey)).label,
        contains('Confirm action'),
      );
      expect(
        tester.getSemantics(find.byKey(rejectKey)).label,
        contains('Reject'),
      );

      await tester.tap(find.byKey(confirmKey));
      await tester.pump();
      await tester.ensureVisible(find.byKey(rejectKey));
      await tester.tap(find.byKey(rejectKey));
      await tester.pump();

      expect(actions.confirmed, ['1:draft_1:token_1']);
      expect(actions.rejected, ['1:draft_1']);
      semantics.dispose();
    });

    testWidgets('unknown external action outcome replaces Running without '
        'buttons', (tester) async {
      final now = DateTime(2026, 6, 8, 12);
      AgentExternalActionDraft draftWith(
        String id,
        AgentExternalActionDraftStatus status,
      ) {
        return AgentExternalActionDraft.create(
          id: id,
          confirmationToken: 'token_$id',
          provider: 'gmail',
          actionType: AgentExternalActionType.emailSend,
          targetSummary: 'Gmail account 1',
          riskLevel: AgentExternalActionRiskLevel.critical,
          sanitizedPayloadSummary: 'Send reviewed email',
          createdAt: now,
          expiresAt: now.add(const Duration(minutes: 5)),
        ).copyWith(status: status, executionStartedAt: now);
      }

      final unknown = draftWith(
        'draft_unknown',
        AgentExternalActionDraftStatus.outcomeUnknown,
      );
      final executing = draftWith(
        'draft_executing',
        AgentExternalActionDraftStatus.executing,
      );

      await tester.pumpWidget(
        createTestApp(
          overrides: _overridesFor(
            _timelineState(
              AgentRunFeatureStatus.confirmationNeeded,
              visibleExternalActionDrafts: [unknown, executing],
            ),
          ),
          child: const Scaffold(body: AgentRunTimeline(runSyncId: 'run-1')),
        ),
      );
      await tester.pumpAndSettle();

      Finder inRow(AgentExternalActionDraft draft, String text) {
        return find.descendant(
          of: find.byKey(
            ValueKey(
              '${ScenarioKeys.agentExternalActionRowPrefix}.${draft.id}',
            ),
          ),
          matching: find.text(text),
        );
      }

      expect(inRow(unknown, 'Outcome unknown'), findsOneWidget);
      expect(inRow(unknown, 'Running'), findsNothing);
      expect(inRow(executing, 'Running'), findsOneWidget);
      for (final prefix in [
        ScenarioKeys.agentExternalActionConfirmButtonPrefix,
        ScenarioKeys.agentExternalActionRejectButtonPrefix,
      ]) {
        expect(find.byKey(ValueKey('$prefix.${unknown.id}')), findsNothing);
      }
    });

    testWidgets(
      'upload approval shows the file and destination before confirmation',
      (tester) async {
        final now = DateTime(2026, 10, 9, 12);
        final draft = AgentExternalActionDraft.create(
          id: 'upload_1',
          confirmationToken: 'token_1',
          provider: 'browser',
          actionType: AgentExternalActionType.browserSubmit,
          targetSummary: 'proof.txt → https://example.org',
          riskLevel: AgentExternalActionRiskLevel.high,
          sanitizedPayloadSummary: '3 bytes; text/plain',
          createdAt: now,
          expiresAt: now.add(const Duration(minutes: 5)),
          context: browserUploadPreviewContext(
            BrowserUploadFile(
              id: 'review',
              name: 'proof.txt',
              mime: 'text/plain',
              bytes: Uint8List(3),
            ),
            'https://example.org',
          ),
        );
        final state = _timelineState(
          AgentRunFeatureStatus.confirmationNeeded,
          visibleExternalActionDrafts: [draft],
          pendingExternalActionDrafts: [draft],
        );
        await tester.pumpWidget(
          createTestApp(
            overrides: _overridesFor(state),
            child: const Scaffold(body: AgentRunTimeline(runSyncId: 'run-1')),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('Target: https://example.org'), findsOneWidget);
        expect(find.text('File name: proof.txt'), findsOneWidget);
        expect(find.text('Action: Upload'), findsOneWidget);
        expect(find.text('Summary: 3 bytes; text/plain'), findsOneWidget);
        expect(
          find.byKey(
            ValueKey(
              '${ScenarioKeys.agentExternalActionConfirmButtonPrefix}.${draft.id}',
            ),
          ),
          findsOneWidget,
        );
        expect(find.textContaining('Visible form:'), findsNothing);
      },
    );

    for (final language in ['fr', 'ja']) {
      testWidgets('upload approval uses locale punctuation $language', (
        tester,
      ) async {
        final draft = AgentExternalActionDraft.create(
          id: 'upload_locale',
          confirmationToken: 'token',
          provider: 'browser',
          actionType: AgentExternalActionType.browserSubmit,
          targetSummary: 'proof.txt → https://example.org',
          riskLevel: AgentExternalActionRiskLevel.high,
          sanitizedPayloadSummary: '3 bytes',
          createdAt: DateTime(2026, 10, 9),
          expiresAt: DateTime(2030),
          context: browserUploadPreviewContext(
            BrowserUploadFile(
              id: 'f1',
              name: 'proof.txt',
              mime: 'text/plain',
              bytes: Uint8List(3),
            ),
            'https://example.org',
          ),
        );
        final state = _timelineState(
          AgentRunFeatureStatus.confirmationNeeded,
          visibleExternalActionDrafts: [draft],
          pendingExternalActionDrafts: [draft],
        );
        await tester.pumpWidget(
          createTestApp(
            locale: Locale(language),
            overrides: _overridesFor(state),
            child: const Scaffold(body: AgentRunTimeline(runSyncId: 'run-1')),
          ),
        );
        await tester.pumpAndSettle();
        expect(
          find.text(
            language == 'fr' ? 'Nom du fichier : proof.txt' : 'ファイル名：proof.txt',
          ),
          findsOneWidget,
        );
      });
    }

    for (final form in [
      OpenRailFormFactor.phoneCompact,
      OpenRailFormFactor.tablet,
      OpenRailFormFactor.desktop,
    ]) {
      for (final brightness in Brightness.values) {
        testWidgets(
          'upload review keeps long file and site readable $form $brightness',
          (tester) async {
            final actions = _FakeExternalActionActions();
            final filename = 'réport 📄 ${'long-report-' * 14}.txt';
            final origin = 'https://${'s' * 60}.${'f' * 40}.example.org';
            final now = DateTime(2026, 10, 9, 12);
            final draft = AgentExternalActionDraft.create(
              id: 'upload_long',
              confirmationToken: 'token_1',
              provider: 'browser',
              actionType: AgentExternalActionType.browserSubmit,
              targetSummary: '$filename → $origin',
              riskLevel: AgentExternalActionRiskLevel.high,
              sanitizedPayloadSummary: '3 bytes; text/plain',
              createdAt: now,
              expiresAt: now.add(const Duration(minutes: 5)),
              context: browserUploadPreviewContext(
                BrowserUploadFile(
                  id: 'review',
                  name: filename,
                  mime: 'text/plain',
                  bytes: Uint8List(3),
                ),
                origin,
              ),
            );
            final state = _timelineState(
              AgentRunFeatureStatus.confirmationNeeded,
              visibleExternalActionDrafts: [draft],
              pendingExternalActionDrafts: [draft],
            );
            const captureKey = ValueKey('upload-review-capture');
            await pumpOpenRailGolden(
              tester,
              formFactor: form,
              brightness: brightness,
              accent: AccentPresets
                  .all[brightness == Brightness.dark ? 5 : 6]
                  .color,
              textScale: form == OpenRailFormFactor.phoneCompact ? 2 : 1.4,
              textDirection: brightness == Brightness.dark
                  ? TextDirection.rtl
                  : TextDirection.ltr,
              overrides: _overridesFor(state, externalActionActions: actions),
              home: const RepaintBoundary(
                key: captureKey,
                child: Scaffold(
                  body: SingleChildScrollView(
                    child: AgentRunTimeline(runSyncId: 'run-1'),
                  ),
                ),
              ),
            );
            await tester.pumpAndSettle();
            final l10n = AppLocalizations.of(
              tester.element(find.byKey(captureKey)),
            )!;
            final nameLabel = l10n.agentBrowserUploadFileNameLabel(filename);
            final siteLabel = l10n.agentExternalActionTargetLabel(origin);
            for (final label in [nameLabel, siteLabel]) {
              final finder = find.text(label);
              expect(finder, findsOneWidget);
              final paragraph = tester.renderObject<RenderParagraph>(finder);
              expect(paragraph.didExceedMaxLines, false);
            }
            expect(actions.confirmed, isEmpty);
            if (Platform.environment['UNBOUND_CAPTURE_UPLOAD_CARD'] == '1') {
              final boundary = tester.renderObject<RenderRepaintBoundary>(
                find.byKey(captureKey),
              );
              await tester.runAsync(() async {
                final image = await boundary.toImage();
                final png = await image.toByteData(
                  format: ui.ImageByteFormat.png,
                );
                final directory = await Directory(
                  'build/uploads-ui',
                ).create(recursive: true);
                await File(
                  '${directory.path}/${form.name}-${brightness.name}.png',
                ).writeAsBytes(png!.buffer.asUint8List());
                image.dispose();
              });
            }
            final confirm = find.byKey(
              ValueKey(
                '${ScenarioKeys.agentExternalActionConfirmButtonPrefix}.${draft.id}',
              ),
            );
            await tester.ensureVisible(confirm);
            var focused = false;
            for (var index = 0; index < 12 && !focused; index++) {
              await tester.sendKeyEvent(LogicalKeyboardKey.tab);
              await tester.pump();
              FocusManager.instance.primaryFocus?.context
                  ?.visitAncestorElements((element) {
                    if (element.widget.key == tester.widget(confirm).key) {
                      focused = true;
                    }
                    return !focused;
                  });
            }
            expect(focused, true);
            await tester.sendKeyEvent(LogicalKeyboardKey.enter);
            await tester.pump();
            expect(actions.confirmed, ['1:upload_long:token_1']);
            expect(tester.takeException(), isNull);
          },
        );
      }
    }

    for (final missing in [
      'upload_name_0',
      'upload_origin_0',
      'invalid_utf8',
    ]) {
      testWidgets('upload with missing $missing cannot be confirmed', (
        tester,
      ) async {
        final now = DateTime(2026, 10, 9, 12);
        final context = browserUploadPreviewContext(
          BrowserUploadFile(
            id: 'review',
            name: 'proof.txt',
            mime: 'text/plain',
            bytes: Uint8List(3),
          ),
          'https://example.org',
        );
        if (missing == 'invalid_utf8') {
          context['upload_name_0'] = '_w';
        } else {
          context.remove(missing);
        }
        final draft = AgentExternalActionDraft.create(
          id: 'upload_incomplete',
          confirmationToken: 'token_1',
          provider: 'browser',
          actionType: AgentExternalActionType.browserSubmit,
          targetSummary: 'proof.txt → https://example.org',
          riskLevel: AgentExternalActionRiskLevel.high,
          sanitizedPayloadSummary: '3 bytes; text/plain',
          createdAt: now,
          expiresAt: now.add(const Duration(minutes: 5)),
          context: context,
        );
        final state = _timelineState(
          AgentRunFeatureStatus.confirmationNeeded,
          visibleExternalActionDrafts: [draft],
          pendingExternalActionDrafts: [draft],
        );
        await tester.pumpWidget(
          createTestApp(
            overrides: _overridesFor(state),
            child: const Scaffold(body: AgentRunTimeline(runSyncId: 'run-1')),
          ),
        );
        await tester.pumpAndSettle();
        final button = tester.widget<FilledButton>(
          find.byKey(
            ValueKey(
              '${ScenarioKeys.agentExternalActionConfirmButtonPrefix}.${draft.id}',
            ),
          ),
        );
        expect(button.onPressed, isNull);
        expect(find.text('Preview unavailable'), findsOneWidget);
      });
    }

    testWidgets('renders browser submit final confirmation details', (
      tester,
    ) async {
      final actions = _FakeExternalActionActions();
      final now = DateTime(2026, 7, 1, 12);
      final draft = AgentExternalActionDraft.create(
        id: 'browser_submit_1',
        confirmationToken: 'token_1',
        provider: 'browser',
        actionType: AgentExternalActionType.paymentSubmit,
        targetSummary: 'Pay now',
        riskLevel: AgentExternalActionRiskLevel.critical,
        sanitizedPayloadSummary:
            'Submit browser control; visible form fields 4; sensitive fields 2; filled fields 3; consequence payment.',
        createdAt: now,
        expiresAt: now.add(const Duration(minutes: 5)),
        context: const {
          'host': 'example.com',
          'form_field_count': 4,
          'sensitive_field_count': 2,
          'current_value_count': 3,
          'consequence': 'payment',
        },
      );
      final state = _timelineState(
        AgentRunFeatureStatus.confirmationNeeded,
        visibleExternalActionDrafts: [draft],
        pendingExternalActionDrafts: [draft],
      );

      await tester.pumpWidget(
        createTestApp(
          overrides: _overridesFor(state, externalActionActions: actions),
          child: const Scaffold(body: AgentRunTimeline(runSyncId: 'run-1')),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Action: Submit payment'), findsOneWidget);
      expect(find.text('Page host: example.com'), findsOneWidget);
      expect(find.text('Action label: Pay now'), findsOneWidget);
      expect(
        find.text('Visible form: 4 fields, 2 sensitive, 3 filled.'),
        findsOneWidget,
      );
      expect(
        find.text(
          'Consequence: Submits a payment or purchase after confirmation.',
        ),
        findsOneWidget,
      );
      expect(
        find.text(
          'Payment credentials must be typed manually in the browser; the agent cannot fill or handle card data.',
        ),
        findsOneWidget,
      );
      expect(find.textContaining('Summary:'), findsNothing);
    });

    testWidgets('renders browser recovery cards and submits resume actions', (
      tester,
    ) async {
      final cases = [
        (
          recovery: _browserRecovery(
            id: 'login',
            reason: AgentBrowserBlockedReason.loginRequired,
            action: AgentBrowserRecoveryAction.openBrowser,
          ),
          buttonKey: const ValueKey(
            '${ScenarioKeys.agentBrowserRecoveryCompleteButtonPrefix}.login',
          ),
          input: null,
          feedback: 'required browser login manually',
        ),
        (
          recovery: _browserRecovery(
            id: 'target',
            reason: AgentBrowserBlockedReason.ambiguousTarget,
            action: AgentBrowserRecoveryAction.chooseTarget,
            targetCount: 3,
          ),
          buttonKey: const ValueKey(
            '${ScenarioKeys.agentBrowserRecoveryInputButtonPrefix}.target',
          ),
          input: 'target-2',
          feedback: 'Browser target direction: target-2',
        ),
        (
          recovery: _browserRecovery(
            id: 'missing',
            reason: AgentBrowserBlockedReason.missingUserInput,
            action: AgentBrowserRecoveryAction.attachMissingInfo,
          ),
          buttonKey: const ValueKey(
            '${ScenarioKeys.agentBrowserRecoveryInputButtonPrefix}.missing',
          ),
          input: 'use public date range',
          feedback:
              'Additional non-secret browser task information: use public date range',
        ),
        (
          recovery: _browserRecovery(
            id: 'fallback',
            reason: AgentBrowserBlockedReason.navigationTimeout,
            action: AgentBrowserRecoveryAction.tryHttpFetchFallback,
          ),
          buttonKey: const ValueKey(
            '${ScenarioKeys.agentBrowserRecoveryFallbackButtonPrefix}.fallback',
          ),
          input: null,
          feedback: 'HTTP fetch fallback',
        ),
      ];

      for (final entry in cases) {
        final actions = _FakeLifecycleActions();
        final state = _timelineState(
          AgentRunFeatureStatus.browserRecoveryNeeded,
          browserRecovery: entry.recovery,
        );

        await tester.pumpWidget(
          createTestApp(
            overrides: _overridesFor(state, lifecycleActions: actions),
            child: const Scaffold(body: AgentRunTimeline(runSyncId: 'run-1')),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('Browser needs your help'), findsAtLeastNWidgets(1));
        expect(find.text('Host: example.com'), findsOneWidget);
        expect(find.text('Path: /account'), findsOneWidget);
        expect(find.textContaining('token=secret'), findsNothing);
        expect(find.byKey(entry.buttonKey), findsOneWidget);

        await tester.tap(find.byKey(entry.buttonKey));
        await tester.pumpAndSettle();
        final input = entry.input;
        if (input != null) {
          expect(
            find.descendant(
              of: find.byType(AlertDialog),
              matching: find.textContaining('Host: example.com'),
            ),
            findsOneWidget,
          );
          expect(
            find.descendant(
              of: find.byType(AlertDialog),
              matching: find.textContaining('Path: /account'),
            ),
            findsOneWidget,
          );
          await tester.enterText(find.byType(TextField), input);
          await tester.tap(find.text('Send info').last);
          await tester.pumpAndSettle();
        }

        expect(actions.feedbackRunSyncId, 'run-1');
        expect(actions.feedback, contains(entry.feedback));
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
      }
    });

    testWidgets(
      'browser input explains the request at mobile and desktop scales',
      (tester) async {
        addTearDown(() => tester.binding.setSurfaceSize(null));
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
        for (final variant in [
          (
            width: 360.0,
            brightness: Brightness.light,
            scale: 2.0,
            seed: Colors.black,
          ),
          (
            width: 412.0,
            brightness: Brightness.dark,
            scale: 1.0,
            seed: Colors.yellow,
          ),
          (
            width: 1200.0,
            brightness: Brightness.light,
            scale: 1.0,
            seed: Colors.yellow,
          ),
          (
            width: 1200.0,
            brightness: Brightness.dark,
            scale: 2.0,
            seed: Colors.black,
          ),
        ]) {
          await tester.binding.setSurfaceSize(Size(variant.width, 1000));
          tester.platformDispatcher.textScaleFactorTestValue = variant.scale;
          final actions = _FakeLifecycleActions();
          final recovery = _browserRecovery(
            id: 'missing',
            reason: AgentBrowserBlockedReason.missingUserInput,
            action: AgentBrowserRecoveryAction.attachMissingInfo,
          );
          await tester.pumpWidget(
            createTestApp(
              theme: AppTheme.fromSeed(variant.seed, variant.brightness),
              overrides: _overridesFor(
                _timelineState(
                  AgentRunFeatureStatus.browserRecoveryNeeded,
                  browserRecovery: recovery,
                ),
                lifecycleActions: actions,
              ),
              child: const Scaffold(body: AgentRunTimeline(runSyncId: 'run-1')),
            ),
          );
          await tester.pumpAndSettle();
          final button = find.byKey(
            const ValueKey(
              '${ScenarioKeys.agentBrowserRecoveryInputButtonPrefix}.missing',
            ),
          );
          await tester.ensureVisible(button);
          await tester.tap(button);
          await tester.pumpAndSettle();
          final description = find.descendant(
            of: find.byType(AlertDialog),
            matching: find.textContaining('Host: example.com'),
          );
          expect(description, findsOneWidget);
          expect(
            tester.widget<Text>(description).data,
            contains('Path: /account'),
          );
          expect(find.byType(TextField), findsOneWidget);
          expect(
            tester
                .widget<EditableText>(find.byType(EditableText))
                .focusNode
                .hasFocus,
            isTrue,
          );
          await tester.enterText(
            find.byType(TextField),
            'Use the public catalogue',
          );
          await tester.ensureVisible(find.text('Send info').last);
          await tester.tap(find.text('Send info').last);
          await tester.pumpAndSettle();
          expect(actions.feedback, contains('Use the public catalogue'));
          expect(tester.takeException(), isNull);
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pumpAndSettle();
        }
      },
    );

    testWidgets('browser recovery logs legacy row and UUID run references', (
      tester,
    ) async {
      const uuid = '123e4567-e89b-12d3-a456-426614174000';
      final cases = [
        (runSyncId: '47', expected: LogRef.rowId(47).token),
        (runSyncId: uuid, expected: LogRef.uuid(uuid).token),
      ];
      final logLines = <String>[];
      final previousDebugPrint = debugPrint;
      debugPrint = (message, {wrapWidth}) {
        if (message != null) logLines.add(message);
      };
      try {
        for (final entry in cases) {
          logLines.clear();
          final actions = _FakeLifecycleActions(
            feedbackError: StateError('safe feedback failure'),
          );
          final state = _timelineState(
            AgentRunFeatureStatus.browserRecoveryNeeded,
            syncId: entry.runSyncId,
            browserRecovery: _browserRecovery(
              id: 'run-ref',
              reason: AgentBrowserBlockedReason.loginRequired,
              action: AgentBrowserRecoveryAction.openBrowser,
            ),
          );
          await tester.pumpWidget(
            createTestApp(
              overrides: _overridesFor(state, lifecycleActions: actions),
              child: Scaffold(
                body: AgentRunTimeline(runSyncId: entry.runSyncId),
              ),
            ),
          );
          await tester.pumpAndSettle();

          await tester.tap(
            find.byKey(
              const ValueKey(
                '${ScenarioKeys.agentBrowserRecoveryCompleteButtonPrefix}.'
                'run-ref',
              ),
            ),
          );
          await tester.pumpAndSettle();

          final line = logLines.singleWhere(
            (line) =>
                line.contains(LogEvents.agentRunFeedbackSubmissionDegraded.id),
          );
          expect(line, contains('run=${entry.expected}'));
          expect(line, isNot(contains('run=malformed')));
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pumpAndSettle();
        }
      } finally {
        debugPrint = previousDebugPrint;
      }
    });

    testWidgets('renders Gmail draft confirmation preview', (tester) async {
      final actions = _FakeExternalActionActions();
      final now = DateTime(2026, 6, 8, 12);
      final draft = AgentExternalActionDraft.create(
        id: 'gmail_draft_1',
        confirmationToken: 'gmail_token_1',
        provider: 'gmail',
        actionType: AgentExternalActionType.emailProviderDraftCreate,
        targetSummary: 'Gmail account 1, local email draft',
        riskLevel: AgentExternalActionRiskLevel.medium,
        sanitizedPayloadSummary:
            'Create Gmail draft from reviewed local email draft; recipients 1.',
        createdAt: now,
        expiresAt: now.add(const Duration(minutes: 5)),
        operationBindingHash: 'a' * 64,
      );

      await tester.pumpWidget(
        createTestApp(
          overrides: _overridesFor(
            _timelineState(
              AgentRunFeatureStatus.confirmationNeeded,
              visibleExternalActionDrafts: [draft],
              pendingExternalActionDrafts: [draft],
            ),
            externalActionActions: actions,
            gmailDraftPreview: const AgentEmailProviderDraftPreview.ready(
              senderAccount: 'Sender <sender@example.com>',
              recipients: 'To: recipient@example.com',
              subject: 'Private Subject',
              bodyPreview: 'Private body',
            ),
          ),
          child: const Scaffold(body: AgentRunTimeline(runSyncId: 'run-1')),
        ),
      );
      await tester.pumpAndSettle();

      final confirmKey = ValueKey(
        '${ScenarioKeys.agentExternalActionConfirmButtonPrefix}.${draft.id}',
      );
      expect(
        find.text('Creates a Gmail draft only; it will not send the email.'),
        findsOneWidget,
      );
      expect(find.text('Sender: Sender <sender@example.com>'), findsOneWidget);
      expect(
        find.text('Recipients: To: recipient@example.com'),
        findsOneWidget,
      );
      expect(find.text('Subject: Private Subject'), findsOneWidget);
      expect(find.text('Body preview:'), findsOneWidget);
      expect(find.text('Private body'), findsOneWidget);
      expect(
        tester.widget<FilledButton>(find.byKey(confirmKey)).onPressed,
        isNotNull,
      );

      await tester.tap(find.byKey(confirmKey));
      await tester.pump();

      expect(actions.confirmed, ['1:gmail_draft_1:gmail_token_1']);
    });

    testWidgets('disables Gmail draft confirmation when preview is stale', (
      tester,
    ) async {
      final actions = _FakeExternalActionActions();
      final now = DateTime(2026, 6, 8, 12);
      final draft = AgentExternalActionDraft.create(
        id: 'gmail_draft_2',
        confirmationToken: 'gmail_token_2',
        provider: 'gmail',
        actionType: AgentExternalActionType.emailProviderDraftCreate,
        targetSummary: 'Gmail account 1, local email draft',
        riskLevel: AgentExternalActionRiskLevel.medium,
        sanitizedPayloadSummary:
            'Create Gmail draft from reviewed local email draft; recipients 1.',
        createdAt: now,
        expiresAt: now.add(const Duration(minutes: 5)),
        operationBindingHash: 'b' * 64,
      );

      await tester.pumpWidget(
        createTestApp(
          overrides: _overridesFor(
            _timelineState(
              AgentRunFeatureStatus.confirmationNeeded,
              visibleExternalActionDrafts: [draft],
              pendingExternalActionDrafts: [draft],
            ),
            externalActionActions: actions,
            gmailDraftPreview: const AgentEmailProviderDraftPreview.stale(
              senderAccount: 'Sender <sender@example.com>',
              recipients: 'To: recipient@example.com',
              subject: 'Private Subject',
              bodyPreview: 'Private body',
            ),
          ),
          child: const Scaffold(body: AgentRunTimeline(runSyncId: 'run-1')),
        ),
      );
      await tester.pumpAndSettle();

      final confirmKey = ValueKey(
        '${ScenarioKeys.agentExternalActionConfirmButtonPrefix}.${draft.id}',
      );
      final rejectKey = ValueKey(
        '${ScenarioKeys.agentExternalActionRejectButtonPrefix}.${draft.id}',
      );
      expect(
        find.text(
          'Email draft changed after this confirmation was prepared. Confirm is disabled.',
        ),
        findsOneWidget,
      );
      expect(
        tester.widget<FilledButton>(find.byKey(confirmKey)).onPressed,
        isNull,
      );

      await tester.ensureVisible(find.byKey(rejectKey));
      await tester.tap(find.byKey(rejectKey));
      await tester.pump();

      expect(actions.confirmed, isEmpty);
      expect(actions.rejected, ['1:gmail_draft_2']);
    });

    testWidgets('renders Calendar action confirmation preview', (tester) async {
      final actions = _FakeExternalActionActions();
      final now = DateTime(2026, 6, 8, 12);
      final draft = AgentExternalActionDraft.create(
        id: 'calendar_create_1',
        confirmationToken: 'calendar_token_1',
        provider: 'calendar',
        actionType: AgentExternalActionType.calendarCreate,
        targetSummary: 'Calendar account 1, local event draft',
        riskLevel: AgentExternalActionRiskLevel.high,
        sanitizedPayloadSummary:
            'Create Calendar event from reviewed local draft; attendees 2.',
        createdAt: now,
        expiresAt: now.add(const Duration(minutes: 5)),
        operationBindingHash: 'c' * 64,
        context: const {'account_id': 1, 'artifact_id': 'artifact_1'},
      );

      await tester.pumpWidget(
        createTestApp(
          overrides: _overridesFor(
            _timelineState(
              AgentRunFeatureStatus.confirmationNeeded,
              visibleExternalActionDrafts: [draft],
              pendingExternalActionDrafts: [draft],
            ),
            externalActionActions: actions,
            calendarPreview: const AgentCalendarProviderActionPreview.ready(
              account: 'Calendar Account',
              calendar: 'Work calendar',
              title: 'Private planning review',
              time: '2026-06-25T09:00:00+02:00 - 2026-06-25T09:30:00+02:00',
              attendees: '2 attendees',
              location: 'Room 42',
              consequence: 'Creates this Calendar event after confirmation.',
            ),
          ),
          child: const Scaffold(body: AgentRunTimeline(runSyncId: 'run-1')),
        ),
      );
      await tester.pumpAndSettle();

      final confirmKey = ValueKey(
        '${ScenarioKeys.agentExternalActionConfirmButtonPrefix}.${draft.id}',
      );
      expect(
        find.text(
          'Calendar invite, update, and cancellation emails are not sent by the app.',
        ),
        findsOneWidget,
      );
      expect(
        find.text(
          'Consequence: Creates this Calendar event after confirmation.',
        ),
        findsOneWidget,
      );
      expect(find.text('Account: Calendar Account'), findsOneWidget);
      expect(find.text('Calendar: Work calendar'), findsOneWidget);
      expect(find.text('Title: Private planning review'), findsOneWidget);
      expect(
        find.text(
          'Time: 2026-06-25T09:00:00+02:00 - 2026-06-25T09:30:00+02:00',
        ),
        findsOneWidget,
      );
      expect(find.text('Attendees: 2 attendees'), findsOneWidget);
      expect(find.text('Location: Room 42'), findsOneWidget);
      expect(find.textContaining('Target:'), findsNothing);
      expect(find.textContaining('Summary:'), findsNothing);
      expect(
        tester.widget<FilledButton>(find.byKey(confirmKey)).onPressed,
        isNotNull,
      );

      await tester.tap(find.byKey(confirmKey));
      await tester.pump();

      expect(actions.confirmed, ['1:calendar_create_1:calendar_token_1']);
    });

    testWidgets('disables Calendar confirmation when preview is stale', (
      tester,
    ) async {
      final actions = _FakeExternalActionActions();
      final now = DateTime(2026, 6, 8, 12);
      final draft = AgentExternalActionDraft.create(
        id: 'calendar_delete_1',
        confirmationToken: 'calendar_delete_token_1',
        provider: 'calendar',
        actionType: AgentExternalActionType.calendarDelete,
        targetSummary: 'Calendar account 1, event calendar-event-1',
        riskLevel: AgentExternalActionRiskLevel.critical,
        sanitizedPayloadSummary:
            'Delete the selected Calendar event; notifications disabled.',
        createdAt: now,
        expiresAt: now.add(const Duration(minutes: 5)),
        operationBindingHash: 'd' * 64,
        context: const {'account_id': 1, 'event_item_uuid': 'calendar-event-1'},
      );

      await tester.pumpWidget(
        createTestApp(
          overrides: _overridesFor(
            _timelineState(
              AgentRunFeatureStatus.confirmationNeeded,
              visibleExternalActionDrafts: [draft],
              pendingExternalActionDrafts: [draft],
            ),
            externalActionActions: actions,
            calendarPreview: const AgentCalendarProviderActionPreview.stale(
              account: 'Calendar Account',
              calendar: 'Work calendar',
              title: 'Private planning review',
              time: '2026-06-25T09:00:00+02:00',
              attendees: '2 attendees',
              location: 'Room 42',
              consequence: 'Deletes this Calendar event after confirmation.',
            ),
          ),
          child: const Scaffold(body: AgentRunTimeline(runSyncId: 'run-1')),
        ),
      );
      await tester.pumpAndSettle();

      final confirmKey = ValueKey(
        '${ScenarioKeys.agentExternalActionConfirmButtonPrefix}.${draft.id}',
      );
      final rejectKey = ValueKey(
        '${ScenarioKeys.agentExternalActionRejectButtonPrefix}.${draft.id}',
      );
      expect(
        find.text(
          'Calendar event details changed after this confirmation was prepared. Confirm is disabled.',
        ),
        findsOneWidget,
      );
      expect(
        find.text(
          'Consequence: Deletes this Calendar event after confirmation.',
        ),
        findsOneWidget,
      );
      expect(
        tester.widget<FilledButton>(find.byKey(confirmKey)).onPressed,
        isNull,
      );

      await tester.ensureVisible(find.byKey(rejectKey));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(rejectKey));
      await tester.pump();

      expect(actions.confirmed, isEmpty);
      expect(actions.rejected, ['1:calendar_delete_1']);
    });

    testWidgets('renders Gmail send confirmation with irreversible warning', (
      tester,
    ) async {
      final actions = _FakeExternalActionActions();
      final now = DateTime(2026, 6, 8, 12);
      final draft = AgentExternalActionDraft.create(
        id: 'gmail_send_1',
        confirmationToken: 'gmail_send_token_1',
        provider: 'gmail',
        actionType: AgentExternalActionType.emailSend,
        targetSummary: 'Gmail account 1, local email draft',
        riskLevel: AgentExternalActionRiskLevel.high,
        sanitizedPayloadSummary:
            'Send reviewed local email draft; recipients 1.',
        createdAt: now,
        expiresAt: now.add(const Duration(minutes: 5)),
        operationBindingHash: 'c' * 64,
      );

      await tester.pumpWidget(
        createTestApp(
          overrides: _overridesFor(
            _timelineState(
              AgentRunFeatureStatus.confirmationNeeded,
              visibleExternalActionDrafts: [draft],
              pendingExternalActionDrafts: [draft],
            ),
            externalActionActions: actions,
            gmailDraftPreview: const AgentEmailProviderDraftPreview.ready(
              senderAccount: 'Sender <sender@example.com>',
              recipients: 'To: recipient@example.com',
              subject: 'Private Subject',
              bodyPreview: 'Private body',
              attachments: 'No attachments',
            ),
          ),
          child: const Scaffold(body: AgentRunTimeline(runSyncId: 'run-1')),
        ),
      );
      await tester.pumpAndSettle();

      final confirmKey = ValueKey(
        '${ScenarioKeys.agentExternalActionConfirmButtonPrefix}.${draft.id}',
      );
      expect(
        find.text('Sends this Gmail message after confirmation.'),
        findsOneWidget,
      );
      expect(
        find.text(
          'Sending is irreversible. Confirm only after reviewing every field.',
        ),
        findsOneWidget,
      );
      expect(find.text('Sender: Sender <sender@example.com>'), findsOneWidget);
      expect(
        find.text('Recipients: To: recipient@example.com'),
        findsOneWidget,
      );
      expect(find.text('Subject: Private Subject'), findsOneWidget);
      expect(find.text('Attachments: No attachments'), findsOneWidget);
      expect(find.text('Body preview:'), findsOneWidget);
      expect(find.text('Private body'), findsOneWidget);
      expect(
        tester.widget<FilledButton>(find.byKey(confirmKey)).onPressed,
        isNotNull,
      );

      await tester.tap(find.byKey(confirmKey));
      await tester.pump();

      expect(actions.confirmed, ['1:gmail_send_1:gmail_send_token_1']);
    });

    group('repeated email question', () {
      const question =
          'This email, or an earlier version of it, may already have been '
          'sent. Check “Sent” in Gmail first. Send anyway?';

      AgentExternalActionDraft emailDraft({
        AgentExternalActionType actionType = AgentExternalActionType.emailSend,
        AgentExternalActionDraftStatus status =
            AgentExternalActionDraftStatus.pending,
        bool repeats = true,
      }) {
        final now = DateTime(2026, 6, 8, 12);
        return AgentExternalActionDraft.create(
          id: 'gmail_repeat_1',
          confirmationToken: 'gmail_repeat_token_1',
          provider: 'gmail',
          actionType: actionType,
          targetSummary: 'Gmail account 1, local email draft',
          riskLevel: AgentExternalActionRiskLevel.critical,
          sanitizedPayloadSummary: 'Send reviewed local email draft.',
          createdAt: now,
          expiresAt: now.add(const Duration(minutes: 5)),
          operationBindingHash: 'c' * 64,
          context: {if (repeats) agentRepeatsUnknownEmailSendKey: true},
        ).copyWith(status: status);
      }

      Future<void> pumpCard(
        WidgetTester tester,
        AgentExternalActionDraft draft, {
        _FakeExternalActionActions? actions,
        bool previewLoading = false,
        Locale locale = const Locale('en'),
        ThemeData? theme,
        double textScale = 1,
      }) async {
        await tester.pumpWidget(
          createTestApp(
            locale: locale,
            theme: theme,
            overrides: _overridesFor(
              _timelineState(
                AgentRunFeatureStatus.confirmationNeeded,
                visibleExternalActionDrafts: [draft],
                pendingExternalActionDrafts: [if (draft.isPending) draft],
              ),
              externalActionActions: actions,
              gmailDraftPreviewLoading: previewLoading,
              gmailDraftPreview: const AgentEmailProviderDraftPreview.ready(
                senderAccount: 'Sender <sender@example.com>',
                recipients: 'To: recipient@example.com',
                subject: 'Private Subject',
                bodyPreview: 'Private body',
                attachments: 'No attachments',
              ),
            ),
            child: Builder(
              builder: (context) => MediaQuery(
                data: MediaQuery.of(context).copyWith(
                  disableAnimations: true,
                  textScaler: TextScaler.linear(textScale),
                ),
                child: const Scaffold(
                  body: SingleChildScrollView(
                    child: AgentRunTimeline(runSyncId: 'run-1'),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));
      }

      for (final previewLoading in [false, true]) {
        testWidgets(
          'is asked above the email, preview loading: $previewLoading',
          (tester) async {
            final semantics = tester.ensureSemantics();
            await pumpCard(
              tester,
              emailDraft(),
              previewLoading: previewLoading,
            );

            expect(
              find.bySemanticsLabel(RegExp(RegExp.escape(question))),
              findsOneWidget,
            );
            expect(
              find.text('Subject: Private Subject'),
              previewLoading ? findsNothing : findsOneWidget,
            );
            if (!previewLoading) {
              expect(
                tester.getBottomLeft(find.text(question)).dy,
                lessThan(
                  tester
                      .getTopLeft(
                        find.text(
                          'Sends this Gmail message after confirmation.',
                        ),
                      )
                      .dy,
                ),
              );
            }
            semantics.dispose();
          },
        );
      }

      for (final (reason, draft) in [
        ('a first send', emailDraft(repeats: false)),
        (
          'an answered card',
          emailDraft(status: AgentExternalActionDraftStatus.outcomeUnknown),
        ),
        (
          'a Gmail draft',
          emailDraft(
            actionType: AgentExternalActionType.emailProviderDraftCreate,
          ),
        ),
      ]) {
        testWidgets('is absent for $reason', (tester) async {
          await pumpCard(tester, draft);
          expect(
            find.byKey(
              ValueKey(
                '${ScenarioKeys.agentExternalActionRowPrefix}.${draft.id}',
              ),
            ),
            findsOneWidget,
          );
          expect(find.text(question), findsNothing);
        });
      }

      testWidgets('can be answered with both buttons', (tester) async {
        final actions = _FakeExternalActionActions();
        final draft = emailDraft();
        for (final prefix in [
          ScenarioKeys.agentExternalActionConfirmButtonPrefix,
          ScenarioKeys.agentExternalActionRejectButtonPrefix,
        ]) {
          await pumpCard(tester, draft, actions: actions);
          final button = find.byKey(ValueKey('$prefix.${draft.id}'));
          await tester.ensureVisible(button);
          await tester.tap(button);
          await tester.pump();
          await tester.pumpWidget(const SizedBox.shrink());
        }
        expect(actions.confirmed, ['1:gmail_repeat_1:gmail_repeat_token_1']);
        expect(actions.rejected, ['1:gmail_repeat_1']);
      });

      for (final dark in [false, true]) {
        testWidgets('fits large German text on a small phone, dark: $dark', (
          tester,
        ) async {
          tester.view.physicalSize = const Size(360, 800);
          tester.view.devicePixelRatio = 1;
          addTearDown(tester.view.reset);
          await pumpCard(
            tester,
            emailDraft(),
            locale: const Locale('de'),
            theme: dark ? AppTheme.dark : AppTheme.light,
            textScale: 2,
          );
          final german = lookupAppLocalizations(
            const Locale('de'),
          ).agentEmailSendRepeatQuestion;
          expect(find.text(german), findsOneWidget);
          expect(tester.takeException(), isNull);
        });
      }

      for (final (locale, dark) in [
        (const Locale('de'), false),
        (const Locale('de'), true),
        (const Locale('ar'), false),
      ]) {
        testWidgets(
          'unanswered card shows every recipient in large text on a small '
          'phone, $locale, dark: $dark',
          (tester) async {
            tester.view.physicalSize = const Size(360, 800);
            tester.view.devicePixelRatio = 1;
            addTearDown(tester.view.reset);
            final recipients = [
              for (var i = 1; i <= 12; i++) 'recipient.number$i@example.com',
            ].join(', ');
            final subject = 'Quarterly report ' * 12;
            final body = [for (var i = 1; i <= 8; i++) 'Line $i'].join('\n');
            final draft = emailDraft(
              status: AgentExternalActionDraftStatus.expired,
            );
            await tester.pumpWidget(
              createTestApp(
                locale: locale,
                theme: dark ? AppTheme.dark : AppTheme.light,
                overrides: _overridesFor(
                  _timelineState(AgentRunFeatureStatus.completed),
                  gmailDraftPreview: AgentEmailProviderDraftPreview.ready(
                    senderAccount: 'Sender <sender@example.com>',
                    recipients: recipients,
                    subject: subject,
                    bodyPreview: body,
                    attachments: 'No attachments',
                  ),
                ),
                child: Builder(
                  builder: (context) => MediaQuery(
                    data: MediaQuery.of(
                      context,
                    ).copyWith(textScaler: const TextScaler.linear(2)),
                    child: Scaffold(
                      body: SingleChildScrollView(
                        child: AgentUnansweredEmailSendCard(
                          runId: 1,
                          draft: draft,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            );
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 500));

            final l10n = lookupAppLocalizations(locale);
            for (final text in [
              l10n.agentExternalActionTypeEmailSend,
              l10n.agentExternalActionExpiredStatus,
              l10n.agentEmailSendNotAnswered,
              l10n.agentEmailProviderDraftRecipientsLabel(recipients),
              l10n.agentEmailProviderDraftSubjectLabel(subject),
              body,
            ]) {
              final shown = find.text(text);
              expect(shown, findsOneWidget);
              expect(
                tester
                    .renderObject<RenderParagraph>(
                      find.descendant(
                        of: shown,
                        matching: find.byType(RichText),
                      ),
                    )
                    .didExceedMaxLines,
                isFalse,
              );
            }
            expect(tester.takeException(), isNull);
          },
        );
      }
    });

    testWidgets('hides raw json and path-like step details', (tester) async {
      await tester.pumpWidget(
        createTestApp(
          overrides: _overridesFor(
            _timelineState(
              AgentRunFeatureStatus.completed,
              resultMarkdown: 'Visible final result',
              steps: [
                _step(
                  id: 1,
                  title: '{"prompt":"hidden"}',
                  detail: r'C:\Users\example\prompt.txt',
                  status: AgentRunStepStatus.completed,
                ),
              ],
            ),
          ),
          child: const Scaffold(body: AgentRunTimeline(runSyncId: 'run-1')),
        ),
      );
      await tester.pump();

      expect(find.text('Visible final result'), findsOneWidget);
      expect(find.textContaining('hidden'), findsNothing);
      expect(find.textContaining('prompt.txt'), findsNothing);
    });

    testWidgets('renders safe browser host path and action', (tester) async {
      final step = _step(
        id: 96,
        title: 'Agent capability',
        capability: 'agent_browser_click',
        status: AgentRunStepStatus.completed,
        outputJson: jsonEncode({
          'capability': 'agent_browser_click',
          'category': 'browser_inspect',
          'permissionDecision': 'allow',
          'status': 'completed',
          'safeResultFields': {
            'host': 'example.com',
            'path': '/pricing',
            'action_type': 'click',
          },
        }),
      );

      await tester.pumpWidget(
        createTestApp(
          overrides: _overridesFor(
            _timelineState(AgentRunFeatureStatus.completed, steps: [step]),
          ),
          child: const Scaffold(body: AgentRunTimeline(runSyncId: 'run-1')),
        ),
      );
      await tester.pump();

      expect(find.text('example.com/pricing · click'), findsOneWidget);
      expect(find.text('Inspect browser pages'), findsNothing);
    });

    testWidgets('titles browser step by activity when audit has no host', (
      tester,
    ) async {
      final step = _step(
        id: 96,
        title: 'Agent capability',
        capability: 'agent_browser_inspect_page',
        status: AgentRunStepStatus.completed,
        outputJson: jsonEncode({
          'capability': 'agent_browser_inspect_page',
          'category': 'browser_inspect',
          'permissionDecision': 'allow',
          'status': 'completed',
          'safeResultFields': {'link_count': 12},
        }),
      );

      await tester.pumpWidget(
        createTestApp(
          overrides: _overridesFor(
            _timelineState(AgentRunFeatureStatus.completed, steps: [step]),
          ),
          child: const Scaffold(body: AgentRunTimeline(runSyncId: 'run-1')),
        ),
      );
      await tester.pump();

      // The row names what happened; the permission category moves into the
      // expanded details instead of repeating as the one-line detail.
      expect(find.text('Browsed the web'), findsOneWidget);
      expect(find.text('12 links'), findsOneWidget);
      expect(find.text('Access: Inspect browser pages'), findsNothing);
      await tester.tap(find.byKey(const ValueKey('step-row-toggle-96')));
      await tester.pump();
      expect(find.text('Access: Inspect browser pages'), findsOneWidget);
    });

    testWidgets('renders navigable delegated child lane', (tester) async {
      final child = _runFor(
        AgentRunFeatureStatus.completed,
        id: 2,
        parentRunId: 1,
        title: 'Subagent task',
        syncId: 'child-run-1',
      );
      final step = _step(
        id: 97,
        title: 'Agent capability',
        capability: 'delegate_task',
        status: AgentRunStepStatus.completed,
        outputJson: jsonEncode({
          'capability': 'delegate_task',
          'category': 'workspace_metadata_list',
          'permissionDecision': 'allow',
          'status': 'completed',
          'safeResultFields': {
            'status': 'completed',
            'childRunSyncId': 'child-run-1',
          },
        }),
      );

      String? openedChild;
      await tester.pumpWidget(
        createTestApp(
          overrides: _overridesFor(
            _timelineState(AgentRunFeatureStatus.running, steps: [step]),
            childRun: child,
          ),
          child: _staticMotion(
            Scaffold(
              body: AgentRunTimeline(
                runSyncId: 'run-1',
                onOpenChildRun: (syncId) => openedChild = syncId,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Subagent task'), findsOneWidget);
      final lane = find.byKey(
        ValueKey(ScenarioKeys.agentRunSubagentLane('child-run-1')),
      );
      expect(lane, findsOneWidget);
      // The step chip, lane chip, and lane activity line may all read
      // "Completed" — assert the lane carries at least one.
      expect(
        find.descendant(of: lane, matching: find.text('Completed')),
        findsAtLeastNWidgets(1),
      );
      expect(find.text('Subtask'), findsOneWidget);
      expect(find.text('0 steps'), findsAtLeastNWidgets(1));
      await tester.tap(lane);
      expect(openedChild, 'child-run-1');
    });

    testWidgets('renders vitals and accepts follow-tail mode', (tester) async {
      final metadata = jsonEncode({
        'agentUsage': {'promptTokens': 80, 'completionTokens': 20},
        'agentSelfCheck': {'verdict': 'pass', 'unmetCount': 0},
      });
      await tester.pumpWidget(
        createTestApp(
          overrides: _overridesFor(
            _timelineState(
              AgentRunFeatureStatus.running,
              metadata: metadata,
              steps: [
                _step(
                  id: 4,
                  title: 'Inspecting',
                  status: AgentRunStepStatus.running,
                ),
              ],
            ),
          ),
          child: const Scaffold(
            body: SizedBox(
              height: 240,
              child: AgentRunTimeline(runSyncId: 'run-1', followTail: true),
            ),
          ),
        ),
      );
      await tester.pump();

      expect(
        find.byKey(const ValueKey(ScenarioKeys.agentRunVitalsRow)),
        findsOneWidget,
      );
      expect(find.text('1 STEP'), findsOneWidget);
      expect(find.text('100 TOKENS'), findsOneWidget);
      expect(find.text('✓ SELF-CHECKED'), findsOneWidget);
    });
  });
}

List<Override> _overridesFor(
  AgentRunTimelineState state, {
  List<AgentRunSource> sources = const [],
  List<AgentWorkspaceFile> files = const [],
  List<AgentRunProjectFileRevision> projectFileRevisions = const [],
  _FakeLifecycleActions? lifecycleActions,
  _FakeExternalActionActions? externalActionActions,
  AgentEmailProviderDraftPreview? gmailDraftPreview,
  bool gmailDraftPreviewLoading = false,
  AgentCalendarProviderActionPreview? calendarPreview,
  AgentRunLiveTraceSnapshot? liveTrace,
  AgentRun? childRun,
  AgentArtifactActions? artifactActions,
  String? failedResource,
  Map<String, int>? resourceLoads,
  bool resourceLoading = false,
  bool usePersistedTimeline = false,
}) {
  Stream<List<T>> resource<T>(String kind, List<T> data) {
    final count = (resourceLoads?[kind] ?? 0) + 1;
    resourceLoads?[kind] = count;
    if (resourceLoading) return const Stream.empty();
    if (failedResource == kind && count == 1) {
      return Stream.error(StateError('private-resource-content'));
    }
    return Stream.value(data);
  }

  return [
    if (!usePersistedTimeline)
      agentRunTimelineProvider.overrideWith((_, syncId) {
        if (childRun?.syncId == syncId) {
          return Stream.value(
            AgentRunTimelineState(
              syncId: syncId,
              run: childRun,
              status: agentRunFeatureStatusFromRaw(childRun!.status),
            ),
          );
        }
        return Stream.value(state);
      }),
    agentRunBySyncIdProvider.overrideWith((_, syncId) {
      return Stream.value(childRun?.syncId == syncId ? childRun : null);
    }),
    agentRunSourcesProvider.overrideWith(
      (_, _) => resource('sources', sources),
    ),
    agentRunWorkspaceFilesProvider.overrideWith(
      (_, _) => resource('files', files),
    ),
    agentRunProjectFileRevisionsProvider.overrideWith(
      (_, _) => resource('revisions', projectFileRevisions),
    ),
    // These timeline fixtures model legacy resources. Native v2 projections and
    // actual Compare taps are exercised by workspace_revision_integration_test.
    agentRunWorkspaceRevisionsProvider.overrideWith(
      (_, _) => Stream.value(
        const AgentRunWorkspaceRevisionPage(
          items: [],
          total: 0,
          identity: LocalDataIdentity.guest(),
          generation: 0,
        ),
      ),
    ),
    agentRunLiveTraceProvider.overrideWith(
      (_, syncId) =>
          Stream.value(liveTrace ?? AgentRunLiveTraceSnapshot.empty(syncId)),
    ),
    if (artifactActions != null)
      agentArtifactsControllerProvider.overrideWithValue(artifactActions),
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
    agentWorkspaceFileEntriesProvider.overrideWith((_, _) {
      return Stream.value(
        files
            .where((file) => file.kind != AgentWorkspaceFileKind.artifact)
            .map(
              (file) => AgentWorkspaceFileEntry.fromFile(
                file,
                extractionStatus: file.extractedText == null
                    ? AgentWorkspaceExtractionStatus.unsupported
                    : AgentWorkspaceExtractionStatus.extracted,
              ),
            )
            .toList(growable: false),
      );
    }),
    agentRunExternalActionActionsProvider.overrideWithValue(
      externalActionActions ?? _FakeExternalActionActions(),
    ),
    agentRunLifecycleActionsProvider.overrideWithValue(
      lifecycleActions ?? _FakeLifecycleActions(),
    ),
    agentEmailProviderDraftPreviewProvider.overrideWith((_, _) {
      if (gmailDraftPreviewLoading) return const Stream.empty();
      return Stream.value(
        gmailDraftPreview ?? const AgentEmailProviderDraftPreview.unavailable(),
      );
    }),
    agentCalendarProviderActionPreviewProvider.overrideWith((_, _) {
      return Stream.value(
        calendarPreview ??
            const AgentCalendarProviderActionPreview.unavailable(),
      );
    }),
  ];
}

const _connectorAccountA = 'c0a80120-4b6a-4f81-ae34-8ed823cf5cc3';
const _connectorAccountB = 'c0a80120-4b6a-4f81-ae34-8ed823cf5cc4';

ConnectorAccountSummary _googleAccount({
  required int id,
  required String accountUuid,
  ConnectorProviderType provider = ConnectorProviderType.gmail,
  ConnectorAccountStatus status = ConnectorAccountStatus.connected,
  List<String> grantedScopes = const [],
}) {
  final timestamp = DateTime.utc(2026, 7, 3);
  return ConnectorAccountSummary(
    id: id,
    accountUuid: accountUuid,
    provider: provider,
    status: status,
    grantedScopes: grantedScopes,
    createdAt: timestamp,
    updatedAt: timestamp,
  );
}

AgentRunTimelineState _timelineState(
  AgentRunFeatureStatus status, {
  String syncId = 'run-1',
  List<AgentRunStep> steps = const [],
  AgentPermissionState permissionState = AgentPermissionState.empty,
  String? resultMarkdown,
  String? errorMessage,
  List<AgentExternalActionDraft> visibleExternalActionDrafts = const [],
  List<AgentExternalActionDraft> pendingExternalActionDrafts = const [],
  AgentBrowserRecovery? browserRecovery,
  AgentConnectorAuthRecovery? connectorAuthRecovery,
  AgentFailureCategory? failureCategory,
  String? metadata,
}) {
  return AgentRunTimelineState(
    syncId: syncId,
    status: status,
    run: _runFor(
      status,
      resultMarkdown: resultMarkdown,
      errorMessage: errorMessage,
      metadata: metadata,
      syncId: syncId,
    ),
    steps: steps,
    permissionState: permissionState,
    visibleExternalActionDrafts: visibleExternalActionDrafts,
    pendingExternalActionDrafts: pendingExternalActionDrafts,
    browserRecovery: browserRecovery,
    connectorAuthRecovery: connectorAuthRecovery,
    failureCategory: failureCategory,
  );
}

AgentRun _runFor(
  AgentRunFeatureStatus status, {
  int id = 1,
  int? parentRunId,
  String? title,
  String syncId = 'run-1',
  String? resultMarkdown,
  String? errorMessage,
  String? metadata,
}) {
  final now = DateTime(2026, 6, 8, 12);
  return AgentRun(
    id: id,
    parentRunId: parentRunId,
    title:
        title ??
        'Agent run with a long but safe title that should fit inside the mobile summary without overflowing',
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
    progressLabel: status == AgentRunFeatureStatus.retrying
        ? AgentOrchestratorProgress.retrying
        : null,
    resultMarkdown: resultMarkdown,
    errorMessage: errorMessage,
    metadata: metadata,
    createdAt: now,
    updatedAt: now,
    completedAt:
        status == AgentRunFeatureStatus.running ||
            status == AgentRunFeatureStatus.retrying ||
            status == AgentRunFeatureStatus.waitingForPermission ||
            status == AgentRunFeatureStatus.browserRecoveryNeeded ||
            status == AgentRunFeatureStatus.waitingForFeedback
        ? null
        : now.add(const Duration(seconds: 9)),
    syncId: syncId,
    localRevision: 0,
    pendingSync: false,
    isDeleted: false,
  );
}

AgentBrowserRecovery _browserRecovery({
  required String id,
  required AgentBrowserBlockedReason reason,
  required AgentBrowserRecoveryAction action,
  int? targetCount,
}) {
  return AgentBrowserRecovery.pending(
    id: id,
    reason: reason,
    action: action,
    sessionId: 'browser-session-1',
    host: 'example.com',
    path: '/account',
    targetCount: targetCount,
    createdAt: DateTime.utc(2026, 7, 1, 10),
  );
}

class _FakeLifecycleActions implements AgentRunLifecycleActions {
  _FakeLifecycleActions({this.feedbackError});

  final Object? feedbackError;
  String? cancelledRunSyncId;
  String? feedbackRunSyncId;
  String? feedback;
  String? extendedRunSyncId;
  String? continuedQuery;

  @override
  Future<void> cancelRun(String runSyncId) async {
    cancelledRunSyncId = runSyncId;
  }

  @override
  Future<bool> requestFeedbackPause(String runSyncId) async => true;

  @override
  Future<bool> submitFeedback(String runSyncId, String feedback) async {
    final error = feedbackError;
    if (error != null) throw error;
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
    continuedQuery = userQuery;
    return const AgentRunContinuationResult.started();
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

class _FakeArtifactActions implements AgentArtifactActions {
  _FakeArtifactActions({required AgentArtifactPreview preview})
    : _preview = preview;

  final AgentArtifactPreview _preview;

  @override
  Future<AgentArtifactPreview?> preview({
    required int runId,
    required int fileId,
    int maxChars = AgentArtifactsController.previewMaxChars,
  }) async => _preview;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

AgentRunStep _step({
  required int id,
  required String title,
  required AgentRunStepStatus status,
  String? detail,
  String? capability,
  String? inputJson,
  String? outputJson,
  String? errorMessage,
  DateTime? startedAt,
  DateTime? completedAt,
}) {
  final now = DateTime(2026, 6, 8, 12);
  return AgentRunStep(
    id: id,
    runId: 1,
    stepIndex: id,
    title: title,
    detail: detail,
    capability: capability,
    status: status,
    inputJson: inputJson,
    outputJson: outputJson,
    errorMessage: errorMessage,
    startedAt: startedAt,
    completedAt: completedAt,
    createdAt: now,
    updatedAt: now,
  );
}

/// Pins reduced motion so live runs (indeterminate progress) can settle.
Widget _staticMotion(Widget child) {
  return Builder(
    builder: (context) => MediaQuery(
      data: MediaQuery.of(context).copyWith(disableAnimations: true),
      child: child,
    ),
  );
}
