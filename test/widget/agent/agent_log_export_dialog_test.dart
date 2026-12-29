// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:archive/archive.dart';
import 'package:drift/drift.dart' show Value;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/app_icons.dart';
import 'package:unboundchat/core/config/accent_presets.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/features/workspace/domain/workspace_file_store.dart';
import 'package:unboundchat/features/agent/presentation/widgets/agent_log_export_dialog.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_app_bar.dart';
import 'package:unboundchat/services/export/agent_log_export.dart';
import 'package:unboundchat/services/export/agent_log_export_providers.dart';

import '../../helpers/test_app.dart';
import '../../helpers/service_failure_logs.dart';
import '../../helpers/test_provider_overrides.dart';
import '../../helpers/test_data_builders.dart';

void main() {
  setUp(initTestPreferences);

  for (final phase in ['prepare', 'publish']) {
    for (final lateFailure in [false, true]) {
      testWidgets(
        'pending export $phase expires without overlap lateFailure=$lateFailure',
        (tester) async {
          final logs = captureServiceFailureLogs();
          final pending = Completer<Uint8List>();
          final publication = Completer<void>();
          var preparations = 0;
          var publications = 0;
          await tester.pumpWidget(
            createTestApp(
              overrides: [
                agentLogExportActionsProvider.overrideWithValue((
                  prepare:
                      ({int? conversationId, int? runId, required bool full}) {
                        preparations++;
                        return phase == 'prepare' && preparations == 1
                            ? pending.future
                            : Future.value(Uint8List(20));
                      },
                  publish: (bytes, subject) {
                    publications++;
                    return publication.future;
                  },
                )),
              ],
              child: Builder(
                builder: (context) => Scaffold(
                  body: TextButton(
                    onPressed: () =>
                        showAgentLogExportDialog(context, conversationId: 7),
                    child: const Text('open'),
                  ),
                ),
              ),
            ),
          );
          await tester.tap(find.text('open'));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 300));
          if (phase == 'publish') {
            await tester.tap(find.text('Export'));
            await tester.pump();
          }
          TextButton cancel() => tester.widget<TextButton>(
            find.widgetWithText(TextButton, 'Cancel'),
          );
          expect(cancel().onPressed, isNull);
          await tester.pump(const Duration(minutes: 2, seconds: 1));
          await tester.pump();
          expect(cancel().onPressed, isNotNull);
          expect(
            tester.widget<FilledButton>(find.byType(FilledButton)).onPressed,
            isNull,
          );
          expect(
            find.text('Could not export the agent log. Try again.'),
            findsNothing,
          );
          expect(
            logs,
            contains(
              allOf(
                contains('event=agent.log_export.timed_out'),
                contains('phase=$phase'),
                contains('errorCode=timeout'),
                contains('errorRuntimeType='),
              ),
            ),
          );
          await tester.tap(find.text('Cancel'));
          await tester.pump(const Duration(milliseconds: 300));
          await tester.pump();
          await tester.tap(find.text('open'));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 300));
          expect(preparations, 1);
          expect(publications, phase == 'publish' ? 1 : 0);
          expect(cancel().onPressed, isNotNull);
          if (phase == 'prepare') {
            if (lateFailure) {
              pending.completeError(StateError('private-failure-content'));
            } else {
              pending.complete(Uint8List(20));
            }
          } else {
            if (lateFailure) {
              publication.completeError(StateError('private-failure-content'));
            } else {
              publication.complete();
            }
          }
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 300));
          expect(find.byType(AgentLogExportDialog), findsOneWidget);
          expect(preparations, 2);
          expect(publications, phase == 'publish' ? 1 : 0);
          expect(logs.join(), isNot(contains('private-failure-content')));
          if (lateFailure) {
            expect(
              logs,
              contains(
                allOf(
                  contains('event=agent.log_export.failed'),
                  contains('phase=$phase'),
                  contains('errorRuntimeType='),
                ),
              ),
            );
          }
          await tester.tap(find.text('Cancel'));
          await tester.pumpAndSettle();
        },
      );
    }
  }

  testWidgets('switch starts off, size updates, and export publishes a ZIP', (
    tester,
  ) async {
    final modes = <bool>[];
    Uint8List? published;
    int? selectedRun;
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          agentLogExportActionsProvider.overrideWithValue((
            prepare:
                ({int? conversationId, int? runId, required bool full}) async {
                  modes.add(full);
                  selectedRun = runId;
                  return buildAgentLogZip({
                    'chatId': 'chat',
                    'runs': [],
                    'includeFullContent': full,
                  });
                },
            publish: (bytes, subject) async => published = bytes,
          )),
        ],
        child: const Scaffold(body: AgentLogExportDialog(runId: 7)),
      ),
    );
    await tester.pumpAndSettle();
    expect(
      tester.widget<SwitchListTile>(find.byType(SwitchListTile)).value,
      isFalse,
    );
    expect(find.textContaining('Estimated size:'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pumpAndSettle();
    expect(modes, [false, true]);
    await tester.tap(find.byType(SwitchListTile));
    await tester.pumpAndSettle();
    expect(modes, [false, true, false]);
    expect(selectedRun, 7);
    await tester.tap(find.text('Export'));
    await tester.pumpAndSettle();
    expect(
      ZipDecoder().decodeBytes(published!).files.map((f) => f.name),
      contains('report.md'),
    );
  });

  testWidgets('busy state prevents duplicate export; errors stay visible', (
    tester,
  ) async {
    final prepare = Completer<Uint8List>();
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          agentLogExportActionsProvider.overrideWithValue((
            prepare: ({int? conversationId, int? runId, required bool full}) =>
                prepare.future,
            publish: (bytes, subject) async =>
                throw StateError('private error'),
          )),
        ],
        child: const Scaffold(body: AgentLogExportDialog(conversationId: 7)),
      ),
    );
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
    expect(
      tester.widget<FilledButton>(find.byType(FilledButton)).onPressed,
      isNull,
    );
    prepare.complete(Uint8List.fromList([1, 2]));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Export'));
    await tester.pumpAndSettle();
    expect(
      find.text('Could not export the agent log. Try again.'),
      findsOneWidget,
    );
    expect(find.textContaining('private error'), findsNothing);
  });

  testWidgets('full export and Retry log the safe cause without content', (
    tester,
  ) async {
    final logs = <String>[];
    final previousPrint = debugPrint;
    debugPrint = (String? message, {int? wrapWidth}) {
      if (message != null) logs.add(message);
    };
    addTearDown(() => debugPrint = previousPrint);
    try {
      final modes = <bool>[];
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            agentLogExportActionsProvider.overrideWithValue((
              prepare:
                  ({
                    int? conversationId,
                    int? runId,
                    required bool full,
                  }) async {
                    modes.add(full);
                    if (full) {
                      throw const WorkspaceException(
                        AppErrorCode.workspacePathInvalid,
                      );
                    }
                    return Uint8List(20);
                  },
              publish: (bytes, subject) async {},
            )),
          ],
          child: const Scaffold(body: AgentLogExportDialog(conversationId: 7)),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byType(SwitchListTile));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Retry'));
      await tester.pumpAndSettle();
      expect(modes, [false, true, true]);
      final failures = logs.where(
        (line) => line.contains('event=agent.log_export.failed'),
      );
      expect(failures, hasLength(2));
      for (final line in failures) {
        expect(line, contains('phase=prepare'));
        expect(line, contains('fullContent=true'));
        expect(line, contains('errorCode=workspace_path_invalid'));
        expect(line, contains('errorRuntimeType=ApplicationError'));
      }
      expect(logs.join(), isNot(contains('/chat/')));
      expect(
        logs.where((line) => line.contains('event=agent.log_export.ok')),
        hasLength(1),
      );
    } finally {
      debugPrint = previousPrint;
    }
  });

  for (final (phase, timeout) in [
    ('prepare', true),
    ('publish', false),
    ('publish', true),
  ]) {
    testWidgets('export $phase timeout=$timeout logs a private-safe outcome', (
      tester,
    ) async {
      final logs = <String>[];
      final previousPrint = debugPrint;
      debugPrint = (String? message, {int? wrapWidth}) {
        if (message != null) logs.add(message);
      };
      final error = timeout
          ? TimeoutException('private export canary')
          : StateError('private export canary');
      try {
        await tester.pumpWidget(
          createTestApp(
            overrides: [
              agentLogExportActionsProvider.overrideWithValue((
                prepare:
                    ({
                      int? conversationId,
                      int? runId,
                      required bool full,
                    }) async {
                      if (phase == 'prepare') throw error;
                      return Uint8List(20);
                    },
                publish: (bytes, subject) async => throw error,
              )),
            ],
            child: const Scaffold(
              body: AgentLogExportDialog(conversationId: 7),
            ),
          ),
        );
        await tester.pumpAndSettle();
        if (phase == 'publish') {
          await tester.tap(find.text('Export'));
          await tester.pumpAndSettle();
        }
        final outcome = timeout ? 'timed_out' : 'failed';
        final failures = logs.where(
          (line) => line.contains('event=agent.log_export.$outcome'),
        );
        expect(failures, hasLength(1));
        expect(failures.single, contains('phase=$phase'));
        expect(
          failures.single,
          contains('errorCode=${timeout ? 'timeout' : 'unknown_storage'}'),
        );
        expect(failures.single, contains('errorRuntimeType='));
        expect(logs.join(), isNot(contains('private export canary')));
      } finally {
        debugPrint = previousPrint;
      }
    });
  }

  for (final wide in [false, true]) {
    for (final dark in [false, true]) {
      testWidgets('dialog fits large text, wide=$wide, dark=$dark', (
        tester,
      ) async {
        tester.view.physicalSize = wide
            ? const Size(900, 700)
            : const Size(360, 740);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        await tester.pumpWidget(
          createTestApp(
            theme: AppTheme.fromSeed(
              AccentPresets.all[dark ? 5 : 7].color,
              dark ? Brightness.dark : Brightness.light,
            ),
            overrides: [
              agentLogExportActionsProvider.overrideWithValue((
                prepare:
                    ({
                      int? conversationId,
                      int? runId,
                      required bool full,
                    }) async => Uint8List(200),
                publish: (bytes, subject) async {},
              )),
            ],
            child: Builder(
              builder: (context) => MediaQuery(
                data: MediaQuery.of(context).copyWith(
                  textScaler: const TextScaler.linear(2),
                  disableAnimations: true,
                ),
                child: const Scaffold(
                  body: AgentLogExportDialog(conversationId: 7),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.text('Include full content'), findsOneWidget);
      });
    }
  }

  for (final runKind in ['none', 'direct', 'scheduled']) {
    final hasRun = runKind != 'none';
    testWidgets('chat menu export visibility follows saved runs: $runKind', (
      tester,
    ) async {
      int? exportedChat;
      Uint8List? published;
      final setup = createTestOverrides();
      addTearDown(setup.db.close);
      final chat = await insertTestConversation(setup.db);
      if (hasRun) {
        final runId = await setup.db
            .into(setup.db.agentRuns)
            .insert(
              AgentRunsCompanion.insert(
                title: 'Test run',
                query: 'Test request',
                status: AgentRunStatus.completed,
                conversationId: Value(runKind == 'direct' ? chat.id : null),
                syncId: const Value('run-test'),
              ),
            );
        if (runKind == 'scheduled') {
          final job = await setup.db
              .into(setup.db.agentScheduleJobs)
              .insert(
                AgentScheduleJobsCompanion.insert(
                  jobUuid: '00000000-0000-4000-8000-000000000003',
                  prompt: 'Task',
                  scheduleExpr: '1h',
                  scheduleKind: 'interval',
                  timeZone: 'UTC',
                  conversationId: Value(chat.id),
                ),
              );
          await setup.db
              .into(setup.db.agentScheduleOccurrences)
              .insert(
                AgentScheduleOccurrencesCompanion.insert(
                  jobId: job,
                  dueAt: DateTime.utc(2026, 10, 18),
                  status: 'completed',
                  runId: Value(runId),
                ),
              );
        }
      }
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            ...setup.overrides,
            ...streamOverrides(),
            agentLogExportActionsProvider.overrideWithValue((
              prepare:
                  ({
                    int? conversationId,
                    int? runId,
                    required bool full,
                  }) async {
                    exportedChat = conversationId;
                    return buildAgentLogZip({
                      'runs': [],
                      'chatId': '$conversationId',
                    });
                  },
              publish: (bytes, subject) async => published = bytes,
            )),
          ],
          child: Scaffold(
            body: ChatAppBar(onSearchPressed: () {}, conversationId: chat.id),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byIcon(AppIcons.moreVert));
      await tester.pumpAndSettle();
      expect(
        find.text('Export agent log'),
        hasRun ? findsOneWidget : findsNothing,
      );
      expect(tester.takeException(), isNull);
      if (hasRun) {
        await tester.tap(find.text('Export agent log'));
        await tester.pumpAndSettle();
        expect(exportedChat, chat.id);
        await tester.tap(find.text('Export'));
        await tester.pumpAndSettle();
        expect(ZipDecoder().decodeBytes(published!).files.length, 3);
      }
      await tester.tapAt(const Offset(2, 500));
      await tester.pumpAndSettle();
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    });
  }
}
