// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/agent/data/providers/agent_run_state_provider.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/config/accent_presets.dart';
import 'package:unboundchat/features/agent/presentation/widgets/runtime_v2/runtime_budget_stop.dart';
import 'package:unboundchat/features/agent/presentation/widgets/runtime_v2/runtime_turn_phase.dart';

import '../../helpers/test_app.dart';
import '../../unit/features/agent/presentation/runtime_v2/runtime_session_fixtures.dart';

void main() {
  testWidgets(
    'saved-run footer sends a localized continuation after its answer',
    (tester) async {
      final sends = <(int, String)>[];
      final state = v2Timeline(
        AgentRunStatus.completed,
        reason: 'watchdogSettled',
      );
      await tester.pumpWidget(
        createTestApp(
          locale: const Locale('ru'),
          overrides: [
            agentRunTimelineProvider(
              'run-41',
            ).overrideWithValue(AsyncData(state)),
          ],
          child: Scaffold(
            body: RuntimeContinuationScope(
              send: (id, text) async {
                sends.add((id, text));
                return true;
              },
              child: const Column(
                children: [
                  Text('Сохранённый частичный ответ.'),
                  RuntimeBudgetStopFooter(runSyncId: 'run-41'),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.text('Продолжить'), findsOneWidget);
      expect(
        tester.getTopLeft(find.text('Продолжить')).dy,
        greaterThan(
          tester.getBottomLeft(find.text('Сохранённый частичный ответ.')).dy,
        ),
      );
      await tester.tap(find.text('Продолжить'));
      await tester.pumpAndSettle();
      expect(sends, [(7, 'Продолжить')]);
    },
  );

  for (final phase in RuntimeTurnPhase.values) {
    testWidgets('Continue is only offered for time stops: ${phase.name}', (
      tester,
    ) async {
      final sent = <(int, String)>[];
      final saved = Completer<bool>();
      final semantics = tester.ensureSemantics();
      await tester.pumpWidget(
        createTestApp(
          overrides: const [],
          child: Scaffold(
            body: RuntimeContinuationScope(
              send: (id, text) {
                sent.add((id, text));
                return saved.future;
              },
              child: RuntimeBudgetStop(
                status: RuntimeTurnStatus(phase),
                conversationId: 7,
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      final budget =
          phase == RuntimeTurnPhase.timeCapSummary ||
          phase == RuntimeTurnPhase.timeCapNoSummary;
      expect(find.text('Continue'), budget ? findsOneWidget : findsNothing);
      if (budget) {
        expect(
          find.text(
            phase == RuntimeTurnPhase.timeCapNoSummary
                ? 'The turn reached its time limit without an answer.'
                : 'Stopped at the work time limit — partial answer',
          ),
          findsOneWidget,
        );
        await tester.tap(find.text('Continue'));
        await tester.pump(const Duration(seconds: 9));
        expect(sent, [(7, 'Continue')]);
        expect(
          tester.widget<TextButton>(find.byType(TextButton)).onPressed,
          isNull,
        );
        saved.complete(true);
        await tester.pumpAndSettle();
        expect(find.text('Failed to send'), findsNothing);
      }
      semantics.dispose();
    });
  }

  for (final dark in [false, true]) {
    for (final width in [320.0, 960.0]) {
      testWidgets(
        'time stop is readable at large text: dark=$dark width=$width',
        (tester) async {
          tester.view.physicalSize = Size(width, 900);
          tester.view.devicePixelRatio = 1;
          addTearDown(tester.view.reset);
          await tester.pumpWidget(
            createTestApp(
              overrides: const [],
              theme: AppTheme.fromSeed(
                AccentPresets.all[dark ? 5 : 7].color,
                dark ? Brightness.dark : Brightness.light,
              ),
              child: Builder(
                builder: (context) => MediaQuery(
                  data: MediaQuery.of(context).copyWith(
                    textScaler: const TextScaler.linear(2),
                    disableAnimations: true,
                  ),
                  child: Scaffold(
                    body: RuntimeContinuationScope(
                      send: (_, _) async => true,
                      child: const RuntimeBudgetStop(
                        status: RuntimeTurnStatus(
                          RuntimeTurnPhase.timeCapSummary,
                        ),
                        conversationId: 7,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull);
          expect(
            tester.getSize(find.byType(TextButton)).height,
            greaterThanOrEqualTo(44),
          );
        },
      );
    }
  }
}
