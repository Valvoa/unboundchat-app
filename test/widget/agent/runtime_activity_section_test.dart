// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:unboundchat/core/config/app_icons.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/scenario_keys.dart';
import 'package:unboundchat/features/agent/data/providers/agent_artifacts_provider.dart';
import 'package:unboundchat/features/agent/data/providers/agent_run_state_provider.dart';
import 'package:unboundchat/features/agent/domain/agent_external_action_draft.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/features/agent/data/runtime/agent_runtime_api.dart';
import 'package:unboundchat/features/agent/domain/runtime/learning_receipt.dart';
import 'package:unboundchat/features/agent/domain/runtime/session_message.dart';
import 'package:unboundchat/features/agent/presentation/widgets/agent_run_timeline.dart';
import 'package:unboundchat/features/agent/presentation/widgets/agent_timeline_node.dart';
import 'package:unboundchat/features/agent/presentation/widgets/runtime_v2/runtime_activity_keys.dart';
import 'package:unboundchat/features/agent/presentation/widgets/runtime_v2/runtime_activity_section.dart';
import 'package:unboundchat/features/agent/presentation/widgets/runtime_v2/runtime_budget_stop.dart';
import 'package:unboundchat/features/agent/presentation/widgets/runtime_v2/runtime_learning_receipts.dart';
import 'package:unboundchat/services/agent/agent_run_lifecycle.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/privacy/ai_transfer_consent_provider.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/state_card.dart';
import 'package:unboundchat/shared/widgets/open_rail/open_corner.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';
import 'runtime_activity_test_support.dart';
import '../../unit/features/agent/presentation/runtime_v2/runtime_session_fixtures.dart';

void main() {
  setUp(() async => initTestPreferences());

  testWidgets('budget stop offers Continue even without tool rows', (
    tester,
  ) async {
    await _pump(
      tester,
      v2Timeline(AgentRunStatus.completed, reason: 'budgetExhausted'),
      rows: const [],
    );
    expect(find.text('Continue'), findsOneWidget);
  });

  for (final (kind, text) in [
    ('approval', 'Waiting for you: approve access'),
    ('question', 'Waiting for you: answer the question'),
    ('takeover', 'Waiting for you: take over the browser'),
    ('confirmation', 'Waiting for you: confirm the action'),
  ]) {
    testWidgets('working indicator names the $kind user wait', (tester) async {
      await _pump(
        tester,
        v2Timeline(AgentRunStatus.running, extraMetadata: {'userWait': kind}),
        rows: const [],
      );
      expect(find.text(text), findsOneWidget);
      expect(find.byType(CircularProgressIndicator), findsNothing);
    });
  }

  for (final brightness in Brightness.values) {
    testWidgets(
      'timeout step stays clear on a completed turn (${brightness.name})',
      (tester) async {
        tester.view.physicalSize = const Size(320, 900);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        await _pump(
          tester,
          v2Timeline(AgentRunStatus.completed, reason: 'completed'),
          rows: [
            assistantRow(
              1,
              '',
              calls: [
                call('cell', 'execute_code', {'code': 'while(true){}'}),
              ],
            ),
            SessionMessage(
              id: 2,
              sessionId: 3,
              seq: 2,
              role: SessionRole.tool,
              kind: SessionMessageKind.normal,
              content: const [
                SessionTextPart('The cell exceeded its time limit.'),
              ],
              toolCallId: 'cell',
              toolName: 'execute_code',
              active: true,
              turnRunId: 41,
              effect: SessionEffect.none,
              display: const SessionDisplayMetadata(
                outcome: SessionToolOutcome.unknown,
                extra: {'codeTimedOut': true},
              ),
              createdAt: fixtureStart.add(const Duration(seconds: 2)),
            ),
            assistantRow(3, 'The code ran too long. I can continue.'),
          ],
          textScale: 2,
          theme: brightness == Brightness.dark ? AppTheme.dark : AppTheme.light,
        );
        await tester.tap(
          find.byKey(const ValueKey(RuntimeActivityKeys.header)),
        );
        await _settle(tester);
        expect(find.text('Code stopped — ran too long'), findsOneWidget);
        expect(find.text('Outcome unknown'), findsNothing);
        expect(find.text('Stopped'), findsNothing);
        expect(find.text('Generation stopped'), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets('a finished plain answer shows no activity chrome', (
    tester,
  ) async {
    await _pump(
      tester,
      v2Timeline(AgentRunStatus.completed, reason: 'completed'),
      rows: [userRow(1, 'Hi'), assistantRow(2, 'Hello!')],
    );
    expect(
      find.byKey(const ValueKey(RuntimeActivityKeys.section)),
      findsNothing,
    );
  });

  testWidgets('removed diff lines use danger tint and a strike', (
    tester,
  ) async {
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: const Scaffold(
          body: RuntimeDiffView(
            change: RuntimeLearningChange(before: 'old', after: 'new'),
          ),
        ),
      ),
    );
    final removed = tester.widget<Text>(find.text('− old'));
    expect(removed.style?.decoration, TextDecoration.lineThrough);
    final added = tester.widget<Text>(find.text('+ new'));
    expect(added.style?.decoration, isNot(TextDecoration.lineThrough));
    final removedColor = tester
        .widget<Container>(
          find
              .ancestor(
                of: find.text('− old'),
                matching: find.byType(Container),
              )
              .first,
        )
        .color;
    expect(
      removedColor,
      tester.element(find.text('− old')).chroma.dangerContainer,
    );
  });

  testWidgets('a live turn shows the running tool, rows and details', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    await _pump(
      tester,
      v2Timeline(AgentRunStatus.running),
      rows: _researchRows(finished: false),
      turn: const RuntimeTurnState(conversationId: 7, active: true, runId: 41),
    );

    expect(
      find.byKey(const ValueKey(RuntimeActivityKeys.section)),
      findsOneWidget,
    );
    // Header names what is running right now.
    expect(find.text('Reading report.md'), findsWidgets);
    expect(find.text('I will check the sources first.'), findsOneWidget);
    expect(find.text('Searched: “four day week outcomes”'), findsOneWidget);
    expect(find.text('Read 2 pages'), findsOneWidget);
    expect(
      tester
          .widgetList<AgentTimelineNode>(find.byType(AgentTimelineNode))
          .any((node) => node.running),
      isTrue,
    );

    final row = find.byKey(ValueKey(RuntimeActivityKeys.row('tool-c1')));
    expect(tester.getSize(row).height, greaterThanOrEqualTo(44));
    await tester.tap(find.text('Read 2 pages'));
    await _settle(tester);
    expect(find.text('Read example.com'), findsOneWidget);
    expect(find.text('Read news.test'), findsOneWidget);
    await tester.tap(find.text('Read example.com'));
    await _settle(tester);
    expect(find.text('INPUT'), findsOneWidget);
    expect(find.text('RESULT'), findsOneWidget);
    expect(
      tester.getSemantics(find.text('Read 2 pages')).flagsCollection.isExpanded,
      isNotNull,
    );
    semantics.dispose();
  });

  testWidgets('search rows list the queries and cited sources', (tester) async {
    await _pump(
      tester,
      v2Timeline(AgentRunStatus.running),
      rows: _researchRows(finished: false),
      turn: const RuntimeTurnState(conversationId: 7, active: true, runId: 41),
    );
    await tester.tap(find.text('Searched: “four day week outcomes”'));
    await _settle(tester);
    expect(find.text('SOURCES'), findsOneWidget);
    expect(find.textContaining('Iceland trial results'), findsOneWidget);
  });

  testWidgets('a turn waiting for approval keeps the permission row', (
    tester,
  ) async {
    await _pump(
      tester,
      v2Timeline(AgentRunStatus.running, pendingPermission: true),
      rows: [
        assistantRow(
          1,
          '',
          calls: [
            call('c1', 'web_extract', {'urls': 'https://example.com/a'}),
          ],
        ),
      ],
      turn: const RuntimeTurnState(conversationId: 7, active: true, runId: 41),
    );
    expect(find.text('Waiting for you: approve access'), findsOneWidget);
    expect(find.byType(AgentPermissionRequestRow), findsOneWidget);
    expect(
      tester.widget<OpenCornerBox>(find.byType(OpenCornerBox).first).hot,
      isTrue,
    );
  });

  for (final allow in [true, false]) {
    testWidgets(
      'runtime approval ${allow ? 'allow' : 'deny'} closes the corner',
      (tester) async {
        final actions = _RecordingPermissionActions();
        await _pump(
          tester,
          v2Timeline(AgentRunStatus.running, pendingPermission: true),
          rows: [
            assistantRow(
              1,
              '',
              calls: [
                call('c1', 'web_extract', {'urls': 'https://example.com/a'}),
              ],
            ),
          ],
          turn: const RuntimeTurnState(
            conversationId: 7,
            active: true,
            runId: 41,
          ),
          permissionActions: actions,
        );
        expect(
          tester.widget<OpenCornerBox>(find.byType(OpenCornerBox).first).hot,
          isTrue,
        );
        await tester.tap(
          find.text(allow ? 'Allow this request for this task' : 'Deny'),
        );
        await tester.pump();
        expect(actions.allowed, allow ? 1 : 0);
        expect(actions.denied, allow ? 0 : 1);
        expect(
          tester.widget<OpenCornerBox>(find.byType(OpenCornerBox).first).hot,
          isFalse,
        );
      },
    );
  }

  testWidgets('offline failure keeps its network reason', (tester) async {
    await _pump(
      tester,
      v2Timeline(
        AgentRunStatus.failed,
        reason: 'modelFailed',
        extraMetadata: {'failureCategory': 'network'},
      ),
      rows: [userRow(1, 'Question')],
    );
    expect(find.text('Network or provider problem'), findsOneWidget);
    expect(find.textContaining("The model didn't respond"), findsNothing);
  });

  testWidgets('stopped activity leaves the stop marker to the answer', (
    tester,
  ) async {
    await _pump(
      tester,
      v2Timeline(AgentRunStatus.cancelled, reason: 'cancelled'),
      rows: _researchRows(finished: true),
    );
    expect(find.textContaining('Worked for 42s'), findsOneWidget);
    expect(find.textContaining('Stopped'), findsNothing);
    expect(find.byIcon(AppIcons.stopCircleOutlined), findsNothing);
    expect(find.byIcon(AppIcons.schedule), findsOneWidget);
    expect(find.byType(StateCard), findsNothing);
  });

  testWidgets('a failed turn says why', (tester) async {
    await _pump(
      tester,
      v2Timeline(AgentRunStatus.failed, reason: 'modelFailed'),
      rows: _researchRows(finished: true),
    );
    expect(
      find.byKey(const ValueKey(RuntimeActivityKeys.banner)),
      findsOneWidget,
    );
    expect(
      tester.widget<StateCard>(find.byType(StateCard)).tone,
      StateCardTone.danger,
    );
    expect(
      find.textContaining("The model didn't respond, even after retrying."),
      findsOneWidget,
    );
    // Terminal turns collapse to their summary line.
    expect(find.textContaining('Worked for 42s'), findsOneWidget);
    expect(find.text('Read 2 pages'), findsNothing);
  });

  testWidgets('a refused request does not claim the model was retried', (
    tester,
  ) async {
    await _pump(
      tester,
      v2Timeline(AgentRunStatus.failed, reason: 'invalidRequest'),
      rows: _researchRows(finished: true),
    );
    expect(
      tester.widget<StateCard>(find.byType(StateCard)).tone,
      StateCardTone.danger,
    );
    expect(
      find.textContaining(
        'This is not supported here. Try a different format or approach.',
      ),
      findsOneWidget,
    );
    expect(find.textContaining('even after retrying'), findsNothing);
  });

  testWidgets('a finished turn expands from its summary line', (tester) async {
    await _pump(
      tester,
      v2Timeline(AgentRunStatus.completed, reason: 'completed'),
      rows: _researchRows(finished: true),
    );
    expect(find.text('Read 2 pages'), findsNothing);
    await tester.tap(find.byKey(const ValueKey(RuntimeActivityKeys.header)));
    await _settle(tester);
    expect(find.text('Read 2 pages'), findsOneWidget);
  });

  testWidgets('a failure with no tool work still explains itself', (
    tester,
  ) async {
    await _pump(
      tester,
      v2Timeline(AgentRunStatus.failed, reason: 'budgetBlocked'),
      rows: [userRow(1, 'Hi')],
    );
    expect(
      find.textContaining('Your spending limit was reached.'),
      findsOneWidget,
    );
  });

  for (final summary in [true, false]) {
    for (final brightness in Brightness.values) {
      testWidgets('time cap ${summary ? 'summary' : 'no summary'} '
          '${brightness.name} has time text', (tester) async {
        tester.view.physicalSize = const Size(320, 900);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        await _pump(
          tester,
          v2Timeline(
            summary ? AgentRunStatus.completed : AgentRunStatus.failed,
            reason: summary ? 'timeCapSummary' : 'timeCapNoSummary',
          ),
          rows: _researchRows(finished: true),
          textScale: 2,
          theme: brightness == Brightness.dark ? AppTheme.dark : AppTheme.light,
        );
        expect(
          find.text(
            summary
                ? 'Stopped at the work time limit — partial answer'
                : 'The turn reached its time limit without an answer.',
          ),
          findsOneWidget,
        );
        expect(find.textContaining('step limit'), findsNothing);
        if (!summary) {
          expect(find.text('Continue'), findsOneWidget);
          expect(find.text('Failed'), findsNothing);
        }
        expect(find.text('Continue'), findsOneWidget);
        expect(tester.takeException(), isNull);
      });
    }
  }

  testWidgets('the iteration cap summary is labelled honestly', (tester) async {
    await _pump(
      tester,
      v2Timeline(AgentRunStatus.completed, reason: 'iterationCapSummary'),
      rows: _researchRows(finished: true),
    );
    expect(
      find.textContaining('Reached the step limit. The answer sums up'),
      findsOneWidget,
    );
    expect(
      tester.widget<StateCard>(find.byType(StateCard)).tone,
      StateCardTone.warn,
    );
  });

  testWidgets('iteration cap without an answer stays a warning', (
    tester,
  ) async {
    await _pump(
      tester,
      v2Timeline(AgentRunStatus.failed, reason: 'iterationCapNoSummary'),
      rows: _researchRows(finished: true),
    );
    expect(
      tester.widget<StateCard>(find.byType(StateCard)).tone,
      StateCardTone.warn,
    );
  });

  testWidgets('an interrupted turn offers Resume only when resumable', (
    tester,
  ) async {
    final facade = FakeRuntimeFacade();
    await _pump(
      tester,
      v2Timeline(AgentRunStatus.failed, reason: 'interrupted'),
      rows: _researchRows(finished: false),
      resumable: 'run-41',
      facade: facade,
    );
    expect(
      find.textContaining('Nothing runs again unless you resume.'),
      findsOneWidget,
    );
    await tester.tap(find.byKey(const ValueKey(RuntimeActivityKeys.resume)));
    await tester.pump();
    await tester.pump();
    expect(facade.resumed, [7]);
  });

  testWidgets('an interrupted turn that cannot resume says so', (tester) async {
    await _pump(
      tester,
      v2Timeline(AgentRunStatus.failed, reason: 'interrupted'),
      rows: _researchRows(finished: false),
      resumable: 'another-run',
    );
    expect(
      find.byKey(const ValueKey(RuntimeActivityKeys.resume)),
      findsNothing,
    );
    expect(
      find.textContaining('The turn was interrupted. Try again.'),
      findsOneWidget,
    );
  });

  testWidgets('a refused resume tells the user instead of doing nothing', (
    tester,
  ) async {
    final facade = FakeRuntimeFacade(status: RuntimeSendStatus.blockedConsent);
    await _pump(
      tester,
      v2Timeline(AgentRunStatus.failed, reason: 'interrupted'),
      rows: _researchRows(finished: false),
      resumable: 'run-41',
      facade: facade,
    );
    await tester.tap(find.byKey(const ValueKey(RuntimeActivityKeys.resume)));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(
      find.text("Couldn't resume. Send a new message to continue."),
      findsOneWidget,
    );
  });

  testWidgets('Apple resume stops before dispatch without a reviewable model', (
    tester,
  ) async {
    final facade = FakeRuntimeFacade();
    await _pump(
      tester,
      v2Timeline(AgentRunStatus.failed, reason: 'interrupted'),
      rows: _researchRows(finished: false),
      resumable: 'run-41',
      facade: facade,
      appleConsent: true,
    );
    await tester.tap(find.byKey(const ValueKey(RuntimeActivityKeys.resume)));
    await tester.pump();
    expect(facade.resumed, isEmpty);
    expect(
      find.text("Couldn't resume. Send a new message to continue."),
      findsOneWidget,
    );
  });

  testWidgets('long turns show the latest rows and reveal earlier ones', (
    tester,
  ) async {
    await _pump(
      tester,
      v2Timeline(AgentRunStatus.running),
      rows: [
        for (var i = 0; i < 9; i++) ...[
          assistantRow(
            100 + i * 2,
            'Step $i',
            calls: [
              call('k$i', 'read_file', {'path': '/chat/f$i.txt'}),
            ],
          ),
          toolRow(101 + i * 2, 'k$i', 'read_file', 'ok'),
        ],
      ],
      turn: const RuntimeTurnState(conversationId: 7, active: true, runId: 41),
    );
    expect(find.text('Step 0'), findsNothing);
    await tester.tap(find.byKey(const ValueKey(RuntimeActivityKeys.showAll)));
    await _settle(tester);
    expect(find.text('Step 0'), findsOneWidget);
  });

  group('learning receipts', () {
    testWidgets('a receipt opens the diff and Undo reverts it', (tester) async {
      final source = FakeReceiptSource(
        receipts: [_receipt(LearningActionKind.skillPatched)],
        change: const RuntimeLearningChange(
          title: 'SKILL.md',
          before: 'Use three sources.',
          after: 'Use five sources.',
        ),
      );
      await _pump(
        tester,
        v2Timeline(AgentRunStatus.completed, reason: 'completed'),
        rows: [userRow(1, 'Hi'), assistantRow(2, 'Hello')],
        receiptSource: source,
      );
      expect(find.text('Updated skill: web-research'), findsOneWidget);
      await tester.tap(find.text('Updated skill: web-research'));
      await _settle(tester);
      expect(
        find.byKey(const ValueKey(RuntimeActivityKeys.receiptSheet)),
        findsOneWidget,
      );
      expect(find.text('− Use three sources.'), findsOneWidget);
      expect(find.text('+ Use five sources.'), findsOneWidget);
      await tester.tap(
        find.byKey(const ValueKey(RuntimeActivityKeys.receiptUndo)),
      );
      await _settle(tester);
      expect(source.undone, ['job-1#0']);
      expect(find.text('Change undone'), findsWidgets);
    });

    testWidgets('a staged memory proposal offers Approve and Discard', (
      tester,
    ) async {
      final source = FakeReceiptSource(
        receipts: [_receipt(LearningActionKind.memoryProposalStaged)],
      );
      await _pump(
        tester,
        v2Timeline(AgentRunStatus.completed, reason: 'completed'),
        rows: [userRow(1, 'Hi'), assistantRow(2, 'Hello')],
        receiptSource: source,
      );
      await tester.tap(find.text('Suggested a memory change'));
      await _settle(tester);
      // Derived from the proposal itself when the coordinator has no diff.
      expect(find.text('− Prefers tea'), findsOneWidget);
      expect(find.text('+ Prefers green tea'), findsOneWidget);
      expect(
        find.byKey(const ValueKey(RuntimeActivityKeys.receiptDiscard)),
        findsOneWidget,
      );
      await tester.tap(
        find.byKey(const ValueKey(RuntimeActivityKeys.receiptApprove)),
      );
      await _settle(tester);
      expect(source.approved, ['job-1#0']);
    });

    testWidgets('undo without a coordinator fails loudly', (tester) async {
      await _pump(
        tester,
        v2Timeline(AgentRunStatus.completed, reason: 'completed'),
        rows: [userRow(1, 'Hi'), assistantRow(2, 'Hello')],
        receiptSource: UnwiredReceiptSource([
          _receipt(LearningActionKind.memoryAdded),
        ]),
      );
      await tester.tap(find.text('Saved to memory'));
      await _settle(tester);
      await tester.tap(
        find.byKey(const ValueKey(RuntimeActivityKeys.receiptUndo)),
      );
      await _settle(tester);
      expect(find.text("Couldn't apply that. Try again."), findsOneWidget);
      expect(find.text('Change undone'), findsNothing);
    });

    testWidgets('a running review shows one quiet line', (tester) async {
      await _pump(
        tester,
        v2Timeline(AgentRunStatus.completed, reason: 'completed'),
        rows: [userRow(1, 'Hi'), assistantRow(2, 'Hello')],
        receiptSource: FakeReceiptSource(
          receipts: [
            _receipt(LearningActionKind.memoryAdded, status: 'running'),
          ],
        ),
      );
      expect(find.text('Learning from this chat…'), findsOneWidget);
    });
  });

  for (final brightness in Brightness.values) {
    testWidgets('renders at 2x text on a narrow phone (${brightness.name})', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(320, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await _pump(
        tester,
        v2Timeline(AgentRunStatus.running, pendingPermission: true),
        rows: _researchRows(finished: false),
        turn: const RuntimeTurnState(
          conversationId: 7,
          active: true,
          runId: 41,
        ),
        textScale: 2,
        theme: brightness == Brightness.dark ? AppTheme.dark : AppTheme.light,
      );
      expect(tester.takeException(), isNull);
      expect(
        find.byKey(const ValueKey(RuntimeActivityKeys.section)),
        findsOneWidget,
      );
    });
  }

  group('a repeated email nobody confirmed', () {
    const notSent =
        'This email was not sent: nobody confirmed it in time. The agent '
        'asked first, because this email or an earlier version of it may '
        'already have been sent. Check “Sent” in Gmail. If you still need to '
        'send it, tell the agent.';
    final card = find.byKey(
      const ValueKey('${ScenarioKeys.agentExternalActionRowPrefix}.repeat-1'),
    );
    const ready = AgentEmailProviderDraftPreview.ready(
      senderAccount: 'sender@example.test',
      recipients: 'To: ann@example.test',
      subject: 'Synthetic subject',
      bodyPreview: 'Synthetic body',
      attachments: 'No attachments',
    );

    Future<void> pumpRun(
      WidgetTester tester,
      AgentRunStatus status,
      AgentExternalActionDraft draft, {
      String? reason,
      Stream<AgentEmailProviderDraftPreview> Function()? preview,
    }) => _pump(
      tester,
      v2Timeline(
        status,
        reason: reason,
        extraMetadata: {
          if (reason == AgentRunLifecycle.interrupted)
            AgentRunLifecycle.recoverable: true,
          agentExternalActionDraftsMetadataKey: AgentExternalActionDraftState(
            drafts: [draft],
          ).toJson(),
        },
      ),
      rows: const [],
      emailPreview: preview ?? () => Stream.value(ready),
    );

    for (final (name, status, reason, draft) in [
      (
        'a completed run',
        AgentRunStatus.completed,
        'completed',
        _repeatDraft(status: AgentExternalActionDraftStatus.expired),
      ),
      (
        'an interrupted run before the time ends',
        AgentRunStatus.failed,
        AgentRunLifecycle.interrupted,
        _repeatDraft(age: const Duration(minutes: 5)),
      ),
      (
        'an interrupted run after the time ended',
        AgentRunStatus.failed,
        AgentRunLifecycle.interrupted,
        _repeatDraft(),
      ),
      (
        'a run ended by an expired permission wait',
        AgentRunStatus.cancelled,
        AgentRunLifecycle.permissionWaitExpired,
        _repeatDraft(),
      ),
    ]) {
      testWidgets('stays visible after $name', (tester) async {
        final semantics = tester.ensureSemantics();
        await pumpRun(tester, status, draft, reason: reason);

        expect(card, findsOneWidget);
        for (final text in [
          'Send email',
          'Expired',
          notSent,
          'Sender: sender@example.test',
          'Recipients: To: ann@example.test',
          'Subject: Synthetic subject',
          'Attachments: No attachments',
          'Synthetic body',
        ]) {
          expect(
            find.descendant(of: card, matching: find.text(text)),
            findsOneWidget,
          );
        }
        final spoken = tester.getSemantics(card);
        for (final text in ['Send email', 'Expired', notSent]) {
          expect(text.allMatches(spoken.label), hasLength(1));
        }
        expect(spoken.flagsCollection.isLiveRegion, isFalse);
        expect(
          find.descendant(
            of: card,
            matching: find.bySubtype<ButtonStyleButton>(),
          ),
          findsNothing,
        );
        expect(
          find.textContaining(RegExp('confirm', caseSensitive: false)),
          findsOneWidget,
          reason: 'only the sentence that says it was not',
        );
        expect(find.textContaining('Expires'), findsNothing);
        semantics.dispose();
      });
    }

    for (final (name, status, reason, draft) in [
      (
        'an email being sent',
        AgentRunStatus.completed,
        'completed',
        _repeatDraft(
          status: AgentExternalActionDraftStatus.executing,
          decidedAfter: const Duration(minutes: 1),
          started: true,
        ),
      ),
      for (final decided in [
        AgentExternalActionDraftStatus.outcomeUnknown,
        AgentExternalActionDraftStatus.executed,
        AgentExternalActionDraftStatus.rejected,
      ])
        (
          'an email with status ${decided.name}',
          AgentRunStatus.completed,
          'completed',
          _repeatDraft(
            status: decided,
            decidedAfter: const Duration(minutes: 1),
            started: decided != AgentExternalActionDraftStatus.rejected,
          ),
        ),
      for (final minutes in [5, 11])
        (
          'an email confirmed in time, $minutes minutes later',
          AgentRunStatus.failed,
          AgentRunLifecycle.interrupted,
          _repeatDraft(
            age: Duration(minutes: minutes),
            status: AgentExternalActionDraftStatus.confirmed,
            decidedAfter: const Duration(minutes: 1),
          ),
        ),
      (
        'a confirmed email that expired in storage',
        AgentRunStatus.completed,
        'completed',
        _repeatDraft(
          status: AgentExternalActionDraftStatus.expired,
          decidedAfter: const Duration(minutes: 1),
        ),
      ),
      (
        'an ordinary email',
        AgentRunStatus.completed,
        'completed',
        _repeatDraft(repeats: false),
      ),
      (
        'another action',
        AgentRunStatus.completed,
        'completed',
        _repeatDraft(actionType: AgentExternalActionType.calendarCreate),
      ),
      (
        'a run the person cancelled',
        AgentRunStatus.cancelled,
        AgentRunLifecycle.cancelled,
        _repeatDraft(),
      ),
      (
        'a failed run the person cancelled',
        AgentRunStatus.failed,
        AgentRunLifecycle.cancelled,
        _repeatDraft(),
      ),
    ]) {
      testWidgets('is not claimed for $name', (tester) async {
        await pumpRun(tester, status, draft, reason: reason);
        expect(card, findsNothing);
        expect(find.text(notSent), findsNothing);
      });
    }

    for (final (name, preview) in [
      (
        'unavailable',
        () => Stream.value(const AgentEmailProviderDraftPreview.unavailable()),
      ),
      (
        'stale',
        () => Stream.value(
          const AgentEmailProviderDraftPreview.stale(
            senderAccount: 'sender@example.test',
            recipients: 'To: ann@example.test',
            subject: 'Synthetic subject',
            bodyPreview: 'Synthetic body',
          ),
        ),
      ),
      (
        'failed',
        () => Stream<AgentEmailProviderDraftPreview>.error(
          StateError('synthetic preview failure'),
        ),
      ),
    ]) {
      testWidgets('shows no email facts when they are $name', (tester) async {
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        await pumpRun(
          tester,
          AgentRunStatus.completed,
          _repeatDraft(),
          reason: 'completed',
          preview: preview,
        );

        expect(find.text(notSent), findsOneWidget);
        expect(find.text('Preview unavailable'), findsOneWidget);
        for (final fact in ['Sender', 'Recipients', 'Subject', 'Synthetic']) {
          expect(find.textContaining(fact), findsNothing);
        }
        expect(
          logs.any((line) => line.contains('ui.render_section.degraded')),
          name == 'failed',
        );
      });
    }
  });
}

/// An email question with ten minutes to answer, asked [age] ago.
AgentExternalActionDraft _repeatDraft({
  Duration age = const Duration(minutes: 11),
  AgentExternalActionType actionType = AgentExternalActionType.emailSend,
  AgentExternalActionDraftStatus status =
      AgentExternalActionDraftStatus.pending,
  Duration? decidedAfter,
  bool started = false,
  bool repeats = true,
}) {
  final createdAt = DateTime.now().toUtc().subtract(age);
  final decidedAt = decidedAfter == null ? null : createdAt.add(decidedAfter);
  return AgentExternalActionDraft.create(
    id: 'repeat-1',
    confirmationToken: 'repeat-token-1',
    provider: 'gmail',
    actionType: actionType,
    targetSummary: 'Gmail account 1, local email draft',
    riskLevel: AgentExternalActionRiskLevel.critical,
    sanitizedPayloadSummary: 'Send reviewed local email draft.',
    createdAt: createdAt,
    expiresAt: createdAt.add(const Duration(minutes: 10)),
    operationBindingHash: 'c' * 64,
    context: {if (repeats) agentRepeatsUnknownEmailSendKey: true},
  ).copyWith(
    status: status,
    decidedAt: decidedAt,
    executionStartedAt: started ? decidedAt : null,
  );
}

List<SessionMessage> _researchRows({required bool finished}) => [
  userRow(1, 'Is the four-day week worth it?'),
  assistantRow(
    2,
    'I will check the sources first.',
    queries: const ['four day week outcomes'],
    citations: const [
      SessionCitation(
        url: 'https://www.example.com/iceland',
        title: 'Iceland trial results',
      ),
    ],
    calls: [
      call('c1', 'web_extract', {'urls': 'https://www.example.com/iceland'}),
      call('c2', 'web_extract', {'urls': 'https://news.test/uk-pilot'}),
    ],
  ),
  toolRow(3, 'c1', 'web_extract', '{"title":"Iceland"}', secondsAfter: 3),
  toolRow(4, 'c2', 'web_extract', '{"title":"UK pilot"}', secondsAfter: 5),
  assistantRow(
    5,
    '',
    calls: [
      call('c3', 'read_file', {'path': '/chat/report.md'}),
    ],
  ),
  if (finished) toolRow(6, 'c3', 'read_file', '# Report', secondsAfter: 6),
];

LearningReceipt _receipt(
  LearningActionKind kind, {
  String status = 'completed',
}) => LearningReceipt(
  jobUuid: 'job-1',
  conversationId: 7,
  turnRunId: 41,
  status: status,
  createdAt: fixtureStart,
  actions: [
    LearningAction(
      kind: kind,
      skillName: 'web-research',
      label: 'Updated skill: web-research',
      proposalJson: kind == LearningActionKind.memoryProposalStaged
          ? const {
              'target': 'user',
              'operations': [
                {
                  'action': 'replace',
                  'old_text': 'Prefers tea',
                  'content': 'Prefers green tea',
                },
              ],
              'summary': 'Tea preference',
            }
          : null,
    ),
  ],
);

/// Live rows breathe (bounded ambient motion), so tests advance a fixed
/// time instead of waiting for every animation to stop.
Future<void> _settle(WidgetTester tester) async {
  await tester.pump(const Duration(milliseconds: 300));
  await tester.pump(const Duration(milliseconds: 300));
}

Future<void> _pump(
  WidgetTester tester,
  AgentRunTimelineState state, {
  required List<SessionMessage> rows,
  RuntimeTurnState? turn,
  RuntimeLearningReceiptSource? receiptSource,
  String? resumable,
  FakeRuntimeFacade? facade,
  double textScale = 1,
  ThemeData? theme,
  bool appleConsent = false,
  AgentRunPermissionActions? permissionActions,
  Stream<AgentEmailProviderDraftPreview> Function()? emailPreview,
}) async {
  final (:overrides, :db) = createTestOverrides();
  addTearDown(db.close);
  await tester.pumpWidget(
    createTestApp(
      theme: theme,
      overrides: [
        ...overrides,
        aiTransferConsentApplePlatformProvider.overrideWithValue(appleConsent),
        ...runtimeActivityOverrides(
          rows: rows,
          turn: turn,
          receiptSource: receiptSource,
          resumable: resumable,
          facade: facade ?? FakeRuntimeFacade(),
          permissionActions: permissionActions,
        ),
        if (emailPreview != null)
          agentEmailProviderDraftPreviewProvider.overrideWith(
            (_, _) => emailPreview(),
          ),
      ],
      child: Builder(
        builder: (context) => MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(textScaler: TextScaler.linear(textScale)),
          child: Scaffold(
            body: SingleChildScrollView(
              padding: const EdgeInsets.all(12),
              child: RuntimeContinuationScope(
                send: (_, _) async => true,
                child: RuntimeActivitySection(
                  state: state,
                  onOpenDetails: () {},
                ),
              ),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.pump();
  await tester.pump();
}

class _RecordingPermissionActions extends NoopPermissionActions {
  int allowed = 0;
  int denied = 0;

  @override
  Future<void> allowOnceForRun({
    required int runId,
    required AgentPermissionCategory category,
    String? scope,
  }) async {
    allowed++;
  }

  @override
  Future<void> denyForRun({
    required int runId,
    required AgentPermissionCategory category,
    String? scope,
  }) async {
    denied++;
  }
}
