// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/agent/data/runtime/agent_runtime_api.dart';
import 'package:unboundchat/features/agent/domain/runtime/learning_receipt.dart';
import 'package:unboundchat/features/agent/domain/runtime/session_message.dart';
import 'package:unboundchat/features/agent/presentation/widgets/runtime_v2/runtime_activity_keys.dart';
import 'package:unboundchat/features/agent/presentation/widgets/runtime_v2/runtime_activity_section.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';
import '../../unit/features/agent/presentation/runtime_v2/runtime_session_fixtures.dart';
import 'runtime_activity_test_support.dart';

enum _GoldenState { live, done, failed }

void main() {
  setUpAll(loadDesignGoldenFonts);

  for (final brightness in Brightness.values) {
    for (final formFactor in DesignGoldenFormFactor.values) {
      for (final golden in _GoldenState.values) {
        final suffix = '${golden.name}_${brightness.name}_${formFactor.name}';
        testWidgets('runtime activity $suffix golden', (tester) async {
          prepareDesignGoldenViewport(tester, formFactor);
          await initTestPreferences();
          final (:overrides, :db) = createTestOverrides();
          addTearDown(db.close);
          final state = switch (golden) {
            _GoldenState.live => v2Timeline(
              AgentRunStatus.running,
              pendingPermission: true,
            ),
            _GoldenState.done => v2Timeline(
              AgentRunStatus.completed,
              reason: 'completed',
              elapsed: const Duration(minutes: 1, seconds: 12),
            ),
            _GoldenState.failed => v2Timeline(
              AgentRunStatus.failed,
              reason: 'modelFailed',
            ),
          };
          await pumpDesignGolden(
            tester,
            brightness: brightness,
            formFactor: formFactor,
            // Riverpod pauses widget listeners under a disabled TickerMode;
            // the finished states are expanded by a tap, so they need it on.
            // Reduced motion (set by the harness) still keeps every frame
            // static.
            tickerModeEnabled: golden != _GoldenState.live,
            overrides: [
              ...overrides,
              ...runtimeActivityOverrides(
                rows: _rows(finished: golden != _GoldenState.live),
                turn: golden == _GoldenState.live
                    ? const RuntimeTurnState(
                        conversationId: 7,
                        active: true,
                        runId: 41,
                      )
                    : null,
                receiptSource: golden == _GoldenState.done
                    ? FakeReceiptSource(receipts: [_receipt()])
                    : null,
              ),
            ],
            home: Scaffold(
              body: Align(
                alignment: Alignment.topCenter,
                child: SingleChildScrollView(
                  padding: EdgeInsets.symmetric(
                    horizontal: formFactor.isDesktop ? 32 : 12,
                    vertical: 24,
                  ),
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 760),
                    child: Builder(
                      builder: (context) => ColoredBox(
                        key: const ValueKey('runtime-activity-golden'),
                        color: context.chroma.canvas,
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
          if (golden != _GoldenState.live) {
            // Finished turns start collapsed; open them to show the rows.
            await tester.tap(
              find.byKey(const ValueKey(RuntimeActivityKeys.header)),
            );
            await tester.pump(const Duration(milliseconds: 20));
            expect(find.text('Read 2 pages'), findsOneWidget);
          }
          await expectLater(
            find.byKey(const ValueKey('runtime-activity-golden')),
            matchesGoldenFile('goldens/runtime_activity_$suffix.png'),
          );
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump(Duration.zero);
        });
      }
    }
  }
}

List<SessionMessage> _rows({required bool finished}) => [
  userRow(1, 'Is a four-day workweek worth it for a 40-person agency?'),
  assistantRow(2, '', calls: [call('t1', 'todo_list', {})]),
  toolRow(
    3,
    't1',
    'todo_list',
    jsonEncode({
      'todos': [
        {
          'id': '1',
          'content': 'Find measured trial outcomes',
          'status': 'completed',
        },
        {
          'id': '2',
          'content': 'Read the strongest sources in full',
          'status': finished ? 'completed' : 'in_progress',
        },
        {
          'id': '3',
          'content': 'Write a short evidence brief with citations',
          'status': finished ? 'completed' : 'pending',
        },
      ],
    }),
  ),
  assistantRow(
    4,
    'I will start with the large national pilots, then read the two strongest reports.',
    queries: const [
      'four day week trial productivity results',
      'UK four day week pilot 2023 outcomes',
    ],
    citations: const [
      SessionCitation(
        url: 'https://autonomy.work/portfolio/uk4dwpilotresults',
        title: 'The results are in: the UK’s four-day week pilot',
      ),
      SessionCitation(
        url: 'https://www.bbc.com/news/business-64570235',
        title:
            'Four-day week: “major breakthrough” as most UK firms in trial extend it',
      ),
    ],
    calls: [
      call('c1', 'web_extract', {
        'urls': [
          'https://autonomy.work/portfolio/uk4dwpilotresults',
          'https://www.bbc.com/news/business-64570235',
        ],
      }),
    ],
  ),
  toolRow(5, 'c1', 'web_extract', '{"results":[]}', secondsAfter: 7),
  assistantRow(
    6,
    '',
    calls: [
      call('c2', 'write_file', {'path': '/chat/four-day-week-brief.md'}),
    ],
  ),
  if (finished) toolRow(7, 'c2', 'write_file', '{"ok":true}', secondsAfter: 9),
];

LearningReceipt _receipt() => LearningReceipt(
  jobUuid: 'job-golden',
  conversationId: 7,
  turnRunId: 41,
  status: 'completed',
  createdAt: fixtureStart,
  actions: const [
    LearningAction(
      kind: LearningActionKind.skillPatched,
      skillName: 'web-research',
      versionNumber: 3,
      label: 'Updated skill: web-research',
    ),
    LearningAction(
      kind: LearningActionKind.memoryAdded,
      label: 'Saved to memory',
    ),
  ],
);
