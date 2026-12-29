// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:ui' show Tristate, CheckedState;
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/agent/data/providers/agent_run_state_provider.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/features/agent/presentation/widgets/run_timeline/agent_question_row.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';

void main() {
  setUp(() async => initTestPreferences());

  Future<(AgentRunRepository, AgentRun, _RecordingPermissions)> pumpBatch(
    WidgetTester tester,
    List<Map<String, Object?>> questions,
  ) async {
    final (:overrides, :db) = createTestOverrides();
    addTearDown(db.close);
    final repository = AgentRunRepository(db);
    var run = await repository.createRun(
      query: 'Agent request (10 bytes)',
      title: 'Trip',
      runType: 'agent_v2',
    );
    await repository.updateRun(id: run.id, status: AgentRunStatus.running);
    run = await repository.updateMetadata(
      id: run.id,
      update: (metadata) {
        metadata[agentPermissionsMetadataKey] = AgentPermissionState.empty
            .requestConfirmation(
              category: AgentPermissionCategory.workspaceMetadataList,
              capabilityName: 'agent_ask_user',
              requestedAt: DateTime.now().toUtc(),
              scope: 'q-batch',
            )
            .toJson();
        metadata['agentQuestion'] = {
          'question': questions.first['question'],
          'options': const <String>[],
          'questions': questions,
          'allow_free_text': true,
          'scope': 'q-batch',
          'requested_at': DateTime.now().toUtc().toIso8601String(),
        };
        return metadata;
      },
    );
    final permissions = _RecordingPermissions();
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          ...overrides,
          agentRunRepositoryProvider.overrideWithValue(repository),
          agentRunPermissionActionsProvider.overrideWithValue(permissions),
        ],
        child: Scaffold(
          body: SingleChildScrollView(child: AgentQuestionRow(run: run)),
        ),
      ),
    );
    await tester.pump();
    return (repository, run, permissions);
  }

  testWidgets(
    'clarify choices activate through semantics with selection state',
    (tester) async {
      final handle = tester.ensureSemantics();
      try {
        final (_, _, permissions) = await pumpBatch(tester, [
          {
            'question': 'Which?',
            'choices': ['First', 'Second'],
          },
          {
            'question': 'Which ones?',
            'choices': ['Multi'],
            'multi_select': true,
          },
        ]);
        for (final label in ['Second', 'Multi']) {
          final finder = find.bySemanticsLabel(label);
          final node = tester.getSemantics(finder);
          expect(
            node.getSemanticsData().hasAction(SemanticsAction.tap),
            isTrue,
          );
          node.owner!.performAction(node.id, SemanticsAction.tap);
          await tester.pump();
          final data = tester.getSemantics(finder).getSemanticsData();
          expect(
            label == 'Multi'
                ? data.flagsCollection.isChecked == CheckedState.isTrue
                : data.flagsCollection.isSelected == Tristate.isTrue,
            isTrue,
          );
        }
        permissions.hold = Completer<void>();
        await tester.tap(find.widgetWithText(FilledButton, 'Send answers'));
        await tester.pump();
        for (final label in ['Second', 'Multi']) {
          final data = tester
              .getSemantics(find.bySemanticsLabel(label))
              .getSemanticsData();
          expect(data.hasAction(SemanticsAction.tap), isFalse);
          expect(data.flagsCollection.isEnabled, Tristate.isFalse);
        }
        permissions.hold!.complete();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
      } finally {
        handle.dispose();
      }
    },
  );

  testWidgets('answers a multi-question clarify form in one go', (
    tester,
  ) async {
    final (repository, run, permissions) = await pumpBatch(tester, [
      {
        'id': 'dest',
        'question': 'Where to?',
        'choices': ['Lisbon', 'Porto'],
      },
      {
        'question': 'What do you like?',
        'choices': ['Food', 'Museums', 'Beaches'],
        'multi_select': true,
      },
      {'question': 'Anything else?'},
    ]);

    expect(find.text('Recommended'), findsNothing);
    expect(find.textContaining('Recommended'), findsOneWidget);
    expect(find.text('Choose all that apply'), findsOneWidget);
    final send = find.widgetWithText(FilledButton, 'Send answers');
    expect(tester.widget<FilledButton>(send).onPressed, isNull);

    await tester.tap(find.text('Porto'));
    await tester.tap(find.text('Food'));
    await tester.tap(find.text('Beaches'));
    await tester.enterText(find.byType(TextField).last, 'Quiet hotels');
    await tester.pump();
    await tester.tap(send);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    final metadata = repository.decodeMetadata(
      (await repository.getRun(run.id)).metadata,
    );
    final responses = (metadata['agentQuestion'] as Map)['responses'] as List;
    expect(responses, [
      {
        'id': 'dest',
        'question': 'Where to?',
        'choices_offered': ['Lisbon', 'Porto'],
        'user_response': 'Porto',
      },
      {
        'question': 'What do you like?',
        'choices_offered': ['Food', 'Museums', 'Beaches'],
        'user_response': ['Food', 'Beaches'],
      },
      {
        'question': 'Anything else?',
        'choices_offered': null,
        'user_response': 'Quiet hotels',
      },
    ]);
    expect(permissions.allowed, ['${run.id}:q-batch']);
  });

  testWidgets('"Other" replaces a single-select choice', (tester) async {
    final (repository, run, _) = await pumpBatch(tester, [
      {
        'question': 'Which day?',
        'choices': ['Monday', 'Friday'],
      },
    ]);
    await tester.tap(find.textContaining('Monday'));
    await tester.enterText(find.byType(TextField), 'Sunday');
    await tester.pump();
    await tester.tap(find.widgetWithText(FilledButton, 'Send message'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    final metadata = repository.decodeMetadata(
      (await repository.getRun(run.id)).metadata,
    );
    final responses = (metadata['agentQuestion'] as Map)['responses'] as List;
    expect((responses.single as Map)['user_response'], 'Sunday');
  });
}

class _RecordingPermissions implements AgentRunPermissionActions {
  @override
  Future<bool> resolveDelegatedRequest({
    required int runId,
    required int parentRunId,
    required AgentPermissionRequest request,
    required bool allow,
  }) async => false;

  final allowed = <String>[];
  Completer<void>? hold;

  @override
  Future<void> allowOnceForRun({
    required int runId,
    required AgentPermissionCategory category,
    String? scope,
  }) async {
    allowed.add('$runId:$scope');
    if (hold != null) await hold!.future;
  }

  @override
  Future<void> allowSshTargetForChat({
    required int runId,
    required int conversationId,
    required String scope,
  }) async {}

  @override
  Future<void> denyForRun({
    required int runId,
    required AgentPermissionCategory category,
    String? scope,
  }) async {}
}
