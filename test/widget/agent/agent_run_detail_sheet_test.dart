// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart' show AsyncError;
import 'dart:async';

import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/agent/data/providers/agent_memory_provider.dart';
import 'package:unboundchat/features/agent/data/providers/agent_run_history_provider.dart';
import 'package:unboundchat/features/agent/data/providers/agent_run_state_provider.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/presentation/widgets/agent_run_detail_sheet.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';

import 'runtime_activity_test_support.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';
import '../../helpers/test_database.dart';
import '../../unit/features/agent/presentation/runtime_v2/runtime_session_fixtures.dart';

class _HeldRevisionRead extends QueryInterceptor {
  final entered = Completer<void>();
  final release = Completer<void>();
  final returned = Completer<void>();

  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    final rows = await executor.runSelect(statement, args);
    if (statement.contains('revision_total')) {
      if (!entered.isCompleted) entered.complete();
      await release.future;
      if (!returned.isCompleted) returned.complete();
    }
    return rows;
  }
}

void main() {
  late List<String> errorLogs;
  setUp(() {
    errorLogs = [];
    AppLogger.instance.installSessionSink(errorLogs.add);
  });
  tearDown(AppLogger.instance.clearSessionSink);

  testWidgets('run detail read failure writes a safe event', (tester) async {
    await initTestPreferences();
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          agentRunDetailProvider(7).overrideWithValue(
            AsyncError(StateError('private run details'), StackTrace.current),
          ),
        ],
        child: const Scaffold(body: AgentRunDetailSheet(runId: 7)),
      ),
    );
    await tester.pumpAndSettle();
    expect(
      errorLogs,
      contains(
        allOf(
          contains('event=agent.run_detail_load.failed'),
          contains('errorType=StateError'),
          contains('errorCode=async_read_failed'),
        ),
      ),
    );
    expect(errorLogs.join(), isNot(contains('private run details')));
  });
  testWidgets(
    'closing the run sheet during a revision read has no zone error',
    (tester) async {
      await initTestPreferences();
      final held = _HeldRevisionRead();
      final db = AppDatabase.forTesting(
        NativeDatabase.memory().interceptWith(held),
      );
      addTearDown(db.close);
      addTearDown(() {
        if (!held.release.isCompleted) held.release.complete();
      });
      final timeline = v2Timeline(AgentRunStatus.completed);
      final run = timeline.run!;
      final state = AgentRunDetailState.fromRun(AgentRunRepository(db), run);
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            databaseProvider.overrideWithValue(db),
            ...runtimeActivityOverrides(rows: []),
            agentRunDetailProvider(
              run.id,
            ).overrideWith((_) => Stream.value(state)),
            liveConversationProvider(
              7,
            ).overrideWith((_) => Stream.value(buildTestConversation(id: 7))),
            agentRunTimelineProvider(
              run.syncId!,
            ).overrideWith((_) => Stream.value(timeline)),
            agentMemoriesProvider.overrideWith((_, _) => Stream.value([])),
          ],
          child: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () =>
                    AgentRunDetailSheet.show(context: context, runId: run.id),
                child: const Text('Open'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Open'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      for (var i = 0; i < 100 && !held.entered.isCompleted; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 10));
      }
      expect(held.entered.isCompleted, isTrue);
      await tester.tap(find.byTooltip('Close'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump();
      await tester.runAsync(() async {
        held.release.complete();
        await held.returned.future;
        for (var i = 0; i < 5; i++) {
          await Future<void>.delayed(Duration.zero);
        }
      });
      await tester.pumpAndSettle();
      expect(find.byType(AgentRunDetailSheet), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  for (final (status, reason, label) in [
    (AgentRunStatus.failed, 'timeCapNoSummary', 'Stopped'),
    (AgentRunStatus.failed, 'watchdogSettled', 'Stopped'),
    (AgentRunStatus.completed, 'timeCapSummary', 'Completed'),
    (AgentRunStatus.completed, 'budgetExhausted', 'Completed'),
    (AgentRunStatus.failed, 'modelFailed', 'Failed'),
  ]) {
    testWidgets('the header of a ${status.name}/$reason run reads $label', (
      tester,
    ) async {
      await initTestPreferences();
      final db = createTestDatabase();
      addTearDown(db.close);
      final run = v2Timeline(status, reason: reason).run!;
      final state = AgentRunDetailState.fromRun(AgentRunRepository(db), run);
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            agentRunDetailProvider(
              run.id,
            ).overrideWith((_) => Stream.value(state)),
            liveConversationProvider(
              7,
            ).overrideWith((_) => Stream.value(buildTestConversation(id: 7))),
            agentRunTimelineProvider(
              run.syncId!,
            ).overrideWith((_) => const Stream.empty()),
            agentMemoriesProvider.overrideWith((_, _) => Stream.value([])),
          ],
          child: Scaffold(body: AgentRunDetailSheet(runId: run.id)),
        ),
      );
      await tester.pumpAndSettle();
      final header = find.ancestor(
        of: find.text('Run detail'),
        matching: find.byType(Row),
      );
      expect(
        find.descendant(of: header.first, matching: find.text(label)),
        findsOneWidget,
      );
      final dot = tester.widget<Container>(
        find
            .descendant(of: header.first, matching: find.byType(Container))
            .first,
      );
      final chroma = tester.element(find.text(label)).chroma;
      expect(
        (dot.decoration! as BoxDecoration).color,
        label == 'Stopped'
            ? chroma.warning
            : label == 'Completed'
            ? chroma.success
            : chroma.danger,
      );
    });
  }

  for (final dark in [false, true]) {
    for (final checkTitle in [false, true]) {
      testWidgets(
        'sheet follows renamed chat and labels start time (dark=$dark, title=$checkTitle)',
        (tester) async {
          await initTestPreferences();
          tester.view.physicalSize = checkTitle
              ? const Size(412, 915)
              : const Size(1280, 800);
          tester.platformDispatcher.textScaleFactorTestValue = checkTitle
              ? 2
              : 1;
          tester.platformDispatcher.accessibilityFeaturesTestValue =
              const FakeAccessibilityFeatures(disableAnimations: true);
          addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
          addTearDown(
            tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
          );
          tester.view.devicePixelRatio = 1;
          addTearDown(tester.view.reset);
          final db = createTestDatabase();
          addTearDown(db.close);
          final conversation = StreamController<Conversation>.broadcast();
          addTearDown(conversation.close);
          final run = v2Timeline(
            AgentRunStatus.completed,
            elapsed: const Duration(minutes: 9, seconds: 37),
          ).run!.copyWith(title: 'New Chat');
          final state = AgentRunDetailState.fromRun(
            AgentRunRepository(db),
            run,
          );
          await tester.pumpWidget(
            createTestApp(
              theme: AppTheme.fromSeed(
                dark ? Colors.yellow : Colors.deepPurple,
                dark ? Brightness.dark : Brightness.light,
              ),
              overrides: [
                agentRunDetailProvider(
                  run.id,
                ).overrideWith((_) => Stream.value(state)),
                liveConversationProvider(
                  7,
                ).overrideWith((_) => conversation.stream),
                agentRunTimelineProvider(
                  run.syncId!,
                ).overrideWith((_) => const Stream.empty()),
                agentMemoriesProvider.overrideWith((_, _) => Stream.value([])),
              ],
              child: Scaffold(
                body: Builder(
                  builder: (context) => TextButton(
                    onPressed: () => AgentRunDetailSheet.show(
                      context: context,
                      runId: run.id,
                    ),
                    child: const Text('Open'),
                  ),
                ),
              ),
            ),
          );
          await tester.tap(find.text('Open'));
          await tester.pumpAndSettle();
          expect(find.text('New Chat'), findsOneWidget);
          conversation.add(
            buildTestConversation(id: 7, title: 'New Browser Testing'),
          );
          await tester.pumpAndSettle();
          if (checkTitle) {
            expect(find.text('New Browser Testing'), findsOneWidget);
            expect(find.text('New Chat'), findsNothing);
          }
          final context = tester.element(find.byType(AgentRunDetailSheet));
          final material = MaterialLocalizations.of(context);
          final date = material.formatShortDate(run.createdAt.toLocal());
          final time = material.formatTimeOfDay(
            TimeOfDay.fromDateTime(run.createdAt.toLocal()),
          );
          if (!checkTitle) {
            expect(find.text('9m 37s · Started: $date $time'), findsOneWidget);
          }
          await tester.tap(find.byTooltip('Close'));
          conversation.add(buildTestConversation(id: 7, title: 'After close'));
          await tester.pumpAndSettle();
          expect(find.byType(AgentRunDetailSheet), findsNothing);
          expect(tester.takeException(), isNull);
        },
      );
    }
  }
}
