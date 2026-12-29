// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/config/interaction_budgets.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/features/projects/data/repositories/project_repository.dart';
import 'package:unboundchat/features/projects/presentation/providers/project_providers.dart';
import 'package:unboundchat/features/projects/presentation/providers/runtime_project_providers.dart';
import 'package:unboundchat/features/projects/presentation/screens/runtime_project_instructions_screen.dart';
import 'package:unboundchat/features/projects/presentation/widgets/project_picker_sheet.dart';
import 'package:unboundchat/features/settings/presentation/widgets/dialog_primitives.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../helpers/reduced_motion_test_app.dart';
import '../../helpers/silent_error_log_capture.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';
import '../../helpers/test_provider_overrides.dart';

class _Repository extends Mock implements ProjectRepository {}

class _HeldInstructions extends ProjectInstructionsStore {
  _HeldInstructions() : super(() => throw UnimplementedError());

  final pending = Completer<ProjectInstructionsDocument>();
  final expectations = <int?>[];

  @override
  Future<ProjectInstructionsDocument> read(int projectId) async =>
      const ProjectInstructionsDocument(
        text: 'Original',
        revision: 1,
        fileUuid: 'file',
      );

  @override
  Future<ProjectInstructionsDocument> save(
    int projectId,
    String text, {
    int? expectedRevision,
    String? expectedFileUuid,
  }) {
    expectations.add(expectedRevision);
    if (expectations.length == 1) return pending.future;
    return Future.value(
      ProjectInstructionsDocument(
        text: text,
        revision: (expectedRevision ?? 0) + 1,
        fileUuid: expectedFileUuid,
      ),
    );
  }
}

void main() {
  setUp(initTestPreferences);

  for (final fail in [false, true]) {
    testWidgets(
      'timed-out save retains ownership until late ${fail ? 'failure' : 'success'}',
      (tester) async {
        final (:overrides, :db) = createTestOverrides();
        final logs = SilentErrorLogCapture()..install();
        addTearDown(logs.clear);
        final store = _HeldInstructions();
        await tester.pumpWidget(
          createReducedMotionTestApp(
            overrides: [
              ...overrides,
              projectInstructionsStoreProvider.overrideWithValue(store),
            ],
            child: Builder(
              builder: (context) => Scaffold(
                body: TextButton(
                  onPressed: () => Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) => const RuntimeProjectInstructionsScreen(
                        projectId: 1,
                        projectName: 'Project',
                      ),
                    ),
                  ),
                  child: const Text('open'),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('open'));
        await tester.pumpAndSettle();
        final field = find.byKey(RuntimeProjectInstructionsScreen.fieldKey);
        final save = find.byKey(RuntimeProjectInstructionsScreen.saveKey);
        final l10n = AppLocalizations.of(tester.element(field))!;
        await tester.enterText(field, 'Draft');
        await tester.pump();
        await tester.tap(save);
        await tester.pump(
          InteractionBudgets.storage + const Duration(seconds: 1),
        );
        await tester.pump();
        expect(tester.widget<TextField>(field).enabled, isFalse);
        expect(tester.widget<AppDialogButton>(save).onPressed, isNull);
        expect(
          find.text(l10n.runtimeProjectsInstructionsSaveFailed),
          findsNothing,
        );
        expect(
          logs.lines.join('\n'),
          contains('event=performance.bounded_operation.timed_out'),
        );
        await tester
            .state<NavigatorState>(find.byType(Navigator).first)
            .maybePop();
        await tester.pumpAndSettle();
        expect(find.text(l10n.runtimeProjectsDiscardTitle), findsNothing);
        expect(field, findsOneWidget);
        if (fail) {
          store.pending.completeError(StateError('private-canary'));
        } else {
          store.pending.complete(
            const ProjectInstructionsDocument(
              text: 'Draft',
              revision: 2,
              fileUuid: 'file',
            ),
          );
        }
        await tester.pumpAndSettle();
        expect(tester.widget<TextField>(field).enabled, isTrue);
        expect(tester.widget<TextField>(field).controller!.text, 'Draft');
        if (fail) {
          expect(
            find.text(l10n.runtimeProjectsInstructionsSaveFailed),
            findsOneWidget,
          );
          expect(
            logs.lines.join('\n'),
            allOf(
              contains('event=agent.runtime_project_instructions_save.failed'),
              contains('errorRuntimeType=StateError'),
              contains('errorCode=operation_invalid_state'),
            ),
          );
          expect(logs.lines.join('\n'), isNot(contains('private-canary')));
        } else {
          expect(
            find.text(l10n.runtimeProjectsInstructionsSaved),
            findsOneWidget,
          );
        }
        await tester.enterText(field, 'Next draft');
        await tester.pump();
        await tester.tap(save);
        await tester.pumpAndSettle();
        expect(store.expectations, [1, fail ? 1 : 2]);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
        await db.close();
      },
    );
  }

  testWidgets(
    'picker retains failed creation values and attaches only after retry',
    (tester) async {
      final (:overrides, :db) = createTestOverrides();
      final logs = SilentErrorLogCapture()..install();
      addTearDown(logs.clear);
      final repository = _Repository();
      final project = buildTestProject(id: 9, name: 'Draft project');
      var attempts = 0;
      final submissions = <(String, String?)>[];
      when(
        () => repository.createProject(
          name: any(named: 'name'),
          icon: any(named: 'icon'),
        ),
      ).thenAnswer((call) async {
        submissions.add((
          call.namedArguments[#name] as String,
          call.namedArguments[#icon] as String?,
        ));
        if (++attempts == 1) throw StateError('private-canary');
        return project;
      });
      final attached = <Project?>[];
      await tester.pumpWidget(
        createReducedMotionTestApp(
          overrides: [
            ...overrides,
            projectsProvider.overrideWith((_) => Stream.value([])),
            projectRepositoryProvider.overrideWithValue(repository),
          ],
          child: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () => ProjectPickerSheet.show(
                  context: context,
                  selectedProjectId: null,
                  onSelected: (project) async => attached.add(project),
                ),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      final l10n = AppLocalizations.of(
        tester.element(find.byType(ProjectPickerSheet)),
      )!;
      await tester.tap(find.text(l10n.createProject));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextFormField), 'Draft project');
      await tester.tap(
        find
            .descendant(
              of: find.byType(Wrap),
              matching: find.byType(GestureDetector),
            )
            .last,
      );
      await tester.tap(find.text(l10n.create));
      await tester.pumpAndSettle();
      expect(find.byType(TextFormField), findsOneWidget);
      expect(
        tester
            .widget<TextFormField>(find.byType(TextFormField))
            .controller!
            .text,
        'Draft project',
      );
      expect(find.text(l10n.runtimeProjectsActionFailed), findsOneWidget);
      expect(attached, isEmpty);
      expect(
        logs.lines.join('\n'),
        allOf(
          contains('event=agent.runtime_projects_action.failed'),
          contains('errorRuntimeType=StateError'),
          contains('errorCode=operation_invalid_state'),
        ),
      );
      expect(logs.lines.join('\n'), isNot(contains('private-canary')));
      await tester.tap(find.text(l10n.create));
      await tester.pumpAndSettle();
      expect(submissions.length, 2);
      expect(submissions[1], submissions[0]);
      expect(attached, [project]);
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      await tester.tap(find.text(l10n.createProject));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextFormField), 'Cancelled');
      await tester
          .state<NavigatorState>(find.byType(Navigator).first)
          .maybePop();
      await tester.pumpAndSettle();
      expect(find.byType(TextFormField), findsNothing);
      expect(attempts, 2);
      expect(attached, [project]);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
      await db.close();
    },
  );
}
