// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'package:unboundchat/l10n/app_localizations_en.dart';
import 'package:unboundchat/features/agent/presentation/widgets/runtime_v2/runtime_activity_labels.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/data/runtime/agent_runtime_api.dart';
import 'package:unboundchat/features/agent/domain/runtime/session_message.dart';
import 'package:unboundchat/features/agent/domain/runtime/todo_item.dart';
import 'package:unboundchat/features/agent/presentation/widgets/runtime_v2/runtime_activity_feed.dart';
import 'package:unboundchat/features/agent/presentation/widgets/runtime_v2/runtime_activity_section.dart';

import 'runtime_session_fixtures.dart';

void main() {
  test('timed-out code has a clear step label and is not user Stop', () {
    final feed = RuntimeActivityFeed.build([
      assistantRow(
        1,
        '',
        calls: [
          call('code', 'execute_code', {'code': 'while(true){}'}),
        ],
      ),
      _timedOutRow('code'),
    ], runActive: false);
    final item = feed.items.single as RuntimeToolActivityItem;
    expect(item.status, RuntimeActivityStatus.unknown);
    expect(
      runtimeToolActivityTitle(AppLocalizationsEn(), item),
      'Code stopped — ran too long',
    );
  });
  test('fresh running cell keeps its live title after a timed-out cell', () {
    final feed = RuntimeActivityFeed.build([
      assistantRow(
        1,
        '',
        calls: [
          call('first', 'execute_code', {'code': 'while(true){}'}),
        ],
      ),
      _timedOutRow('first'),
      assistantRow(
        3,
        '',
        calls: [
          call('next', 'execute_code', {'code': 'console.log(2+2)'}),
        ],
      ),
    ], runActive: true);
    final item = feed.items.single as RuntimeToolActivityItem;
    expect(item.status, RuntimeActivityStatus.running);
    expect(
      runtimeToolActivityTitle(AppLocalizationsEn(), item),
      'Running code',
    );
    expect(
      runtimeToolCallTitle(AppLocalizationsEn(), item.calls.first),
      'Code stopped — ran too long',
    );
  });
  group('RuntimeActivityFeed.build', () {
    test('a plain answer has no activity', () {
      final feed = RuntimeActivityFeed.build([
        userRow(1, 'Hi'),
        assistantRow(2, 'Hello!'),
      ], runActive: false);
      expect(feed.isEmpty, isTrue);
      expect(feed.stepCount, 0);
    });

    test('joins calls with results and groups consecutive families', () {
      final feed = RuntimeActivityFeed.build([
        userRow(1, 'Research this'),
        assistantRow(
          2,
          'Let me read the sources.',
          calls: [
            call('c1', 'web_extract', {
              'urls': ['https://www.example.com/a', 'https://news.test/b'],
            }),
            call('c2', 'web_extract', {'urls': 'https://third.test/c'}),
          ],
        ),
        toolRow(3, 'c1', 'web_extract', '{"results":[]}', secondsAfter: 4),
        toolRow(4, 'c2', 'web_extract', '{"results":[]}', secondsAfter: 6),
      ], runActive: false);

      expect(feed.items, hasLength(2));
      final narration = feed.items.first as RuntimeNarrationItem;
      expect(narration.text, 'Let me read the sources.');
      final tools = feed.items.last as RuntimeToolActivityItem;
      expect(tools.family, RuntimeToolFamily.webRead);
      expect(tools.calls, hasLength(2));
      expect(tools.itemCount, 3);
      expect(tools.status, RuntimeActivityStatus.done);
      expect(tools.duration, const Duration(seconds: 6));
      expect(feed.toolCallCount, 2);
    });

    test('an unfinished call runs while the turn is live', () {
      final rows = [
        assistantRow(
          1,
          '',
          calls: [
            call('c1', 'read_file', {'path': '/chat/a.md'}),
          ],
        ),
      ];
      final live = RuntimeActivityFeed.build(rows, runActive: true);
      final item = live.items.single as RuntimeToolActivityItem;
      expect(item.status, RuntimeActivityStatus.running);
      expect(item.calls.single.target, 'a.md');
      expect(live.currentTool, same(item));
    });

    test('the only unfinished call waits while the run needs the user', () {
      final feed = RuntimeActivityFeed.build(
        [
          assistantRow(
            1,
            '',
            calls: [
              call('c1', 'write_file', {'path': '/home/SOUL.md'}),
            ],
          ),
        ],
        runActive: true,
        waitingForUser: true,
      );
      final item = feed.items.single as RuntimeToolActivityItem;
      expect(item.status, RuntimeActivityStatus.waiting);
    });

    test('several unfinished calls stay running while waiting', () {
      final feed = RuntimeActivityFeed.build(
        [
          assistantRow(
            1,
            '',
            calls: [
              call('c1', 'read_file', {'path': '/chat/a'}),
              call('c2', 'terminal', {'command': 'ls'}),
            ],
          ),
        ],
        runActive: true,
        waitingForUser: true,
      );
      for (final item in feed.items.cast<RuntimeToolActivityItem>()) {
        expect(item.status, RuntimeActivityStatus.running);
      }
    });

    test('a call without a result after the turn ended is unknown', () {
      final feed = RuntimeActivityFeed.build([
        assistantRow(
          1,
          '',
          calls: [
            call('c1', 'terminal', {'command': 'rm x'}),
          ],
        ),
      ], runActive: false);
      final item = feed.items.single as RuntimeToolActivityItem;
      expect(item.status, RuntimeActivityStatus.unknown);
    });

    test('outcomes map to honest statuses', () {
      final feed = RuntimeActivityFeed.build([
        assistantRow(
          1,
          '',
          calls: [
            call('c1', 'read_file', {'path': 'a'}),
            call('c2', 'browser_click', {'ref': 'e1'}),
            call('c3', 'terminal', {'command': 'x'}),
            call('c4', 'memory', {'action': 'add', 'content': 'x'}),
          ],
        ),
        toolRow(
          2,
          'c1',
          'read_file',
          'boom',
          outcome: SessionToolOutcome.error,
        ),
        toolRow(
          3,
          'c2',
          'browser_click',
          'no',
          outcome: SessionToolOutcome.denied,
        ),
        toolRow(
          4,
          'c3',
          'terminal',
          '{"interrupted":true}',
          outcome: null,
          kind: SessionMessageKind.syntheticToolResult,
          effect: SessionEffect.unknown,
        ),
        toolRow(5, 'c4', 'memory', 'x', outcome: SessionToolOutcome.cancelled),
      ], runActive: false);
      final statuses = [
        for (final item in feed.items.cast<RuntimeToolActivityItem>())
          item.status,
      ];
      expect(statuses, [
        RuntimeActivityStatus.failed,
        RuntimeActivityStatus.denied,
        RuntimeActivityStatus.unknown,
        RuntimeActivityStatus.stopped,
      ]);
    });

    test('server web searches and citations become one search row', () {
      final feed = RuntimeActivityFeed.build([
        assistantRow(
          1,
          'Answer',
          queries: const ['four day week', 'four day week'],
          citations: const [
            SessionCitation(url: 'https://a.test/x', title: 'A'),
            SessionCitation(url: 'https://a.test/x', title: 'A again'),
            SessionCitation(url: 'https://b.test/y'),
          ],
        ),
      ], runActive: false);
      final search = feed.items.single as RuntimeSearchActivityItem;
      expect(search.queries, ['four day week']);
      expect(search.sources.map((s) => s.url), [
        'https://a.test/x',
        'https://b.test/y',
      ]);
      expect(feed.sources, hasLength(2));
      expect(feed.stepCount, 1);
    });

    test('live provider queries show while the model call streams', () {
      final feed = RuntimeActivityFeed.build(
        const [],
        runActive: true,
        liveServerQueries: const [' latest news ', ''],
      );
      final search = feed.items.single as RuntimeSearchActivityItem;
      expect(search.live, isTrue);
      expect(search.queries, ['latest news']);
      expect(
        RuntimeActivityFeed.build(
          const [],
          runActive: false,
          liveServerQueries: const ['latest news'],
        ).items,
        isEmpty,
      );
    });

    test('steers show the user text without the out-of-band marker', () {
      final feed = RuntimeActivityFeed.build([
        steerRow(
          1,
          '[OUT-OF-BAND USER MESSAGE — a direct message from the user]\n'
          'Use metric units\n[/OUT-OF-BAND USER MESSAGE]',
        ),
      ], runActive: true);
      expect((feed.items.single as RuntimeSteerItem).text, 'Use metric units');
    });

    test('runtime nudges and hidden notices are not activity', () {
      final feed = RuntimeActivityFeed.build([
        nudgeRow(1, 'Continue'),
        noticeRow(2, 'turn_cancelled'),
      ], runActive: false);
      expect(feed.isEmpty, isTrue);
    });

    test('the plan comes from the latest todo_list result, not rows', () {
      final feed = RuntimeActivityFeed.build([
        assistantRow(
          1,
          '',
          calls: [
            call('t1', 'todo_list', {'todos': []}),
          ],
        ),
        toolRow(
          2,
          't1',
          'todo_list',
          jsonEncode({
            'todos': [
              {'id': '1', 'content': 'Search', 'status': 'completed'},
              {'id': '2', 'content': 'Write', 'status': 'in_progress'},
              {'id': '3', 'content': 'Check', 'status': 'pending'},
            ],
          }),
        ),
      ], runActive: true);
      expect(feed.items, isEmpty);
      expect(feed.plan.map((todo) => todo.status), [
        TodoStatus.completed,
        TodoStatus.inProgress,
        TodoStatus.pending,
      ]);
      expect(feed.isEmpty, isFalse);
    });

    for (final outcome in [
      SessionToolOutcome.error,
      SessionToolOutcome.cancelled,
      SessionToolOutcome.denied,
      SessionToolOutcome.unknown,
    ]) {
      test(
        'unsuccessful plan $outcome preserves checklist and exposes update',
        () {
          final feed = RuntimeActivityFeed.build([
            assistantRow(
              1,
              '',
              calls: [
                call('saved', 'todo_list', {'todos': []}),
              ],
            ),
            toolRow(
              2,
              'saved',
              'todo_list',
              jsonEncode({
                'todos': [
                  {'id': '1', 'content': 'Saved', 'status': 'pending'},
                ],
              }),
            ),
            assistantRow(
              3,
              '',
              calls: [
                call('rejected', 'todo_list', {
                  'todos': [
                    {'id': '1', 'content': 'Saved', 'status': 'completed'},
                  ],
                }),
              ],
            ),
            toolRow(4, 'rejected', 'todo_list', '{}', outcome: outcome),
          ], runActive: false);
          expect(feed.plan.single.status, TodoStatus.pending);
          final update = feed.items.single as RuntimeToolActivityItem;
          expect(update.calls.single.toolCallId, 'rejected');
          expect(update.status, isNot(RuntimeActivityStatus.done));
        },
      );
    }

    test(
      'pending and successful result without todos cannot accept requested plan',
      () {
        for (final hasResult in [false, true]) {
          final feed = RuntimeActivityFeed.build([
            assistantRow(
              1,
              '',
              calls: [
                call('pending', 'todo_list', {
                  'todos': [
                    {'id': '1', 'content': 'Requested', 'status': 'completed'},
                  ],
                }),
              ],
            ),
            if (hasResult) toolRow(2, 'pending', 'todo_list', '{}'),
          ], runActive: true);
          expect(feed.plan, isEmpty);
          expect(
            (feed.items.single as RuntimeToolActivityItem)
                .calls
                .single
                .toolCallId,
            'pending',
          );
        }
      },
    );

    test(
      'successful merge uses complete result and successful clear empties plan',
      () {
        final rows = [
          assistantRow(
            1,
            '',
            calls: [
              call('merge', 'todo_list', {
                'todos': [
                  {'id': 'new', 'content': 'New'},
                ],
              }),
            ],
          ),
          toolRow(
            2,
            'merge',
            'todo_list',
            jsonEncode({
              'todos': [
                {'id': 'old', 'content': 'Saved', 'status': 'completed'},
                {'id': 'new', 'content': 'New', 'status': 'pending'},
              ],
            }),
          ),
        ];
        expect(
          RuntimeActivityFeed.build(
            rows,
            runActive: false,
          ).plan.map((t) => t.id),
          ['old', 'new'],
        );
        rows.addAll([
          assistantRow(3, '', calls: [call('clear', 'todo_list', {})]),
          toolRow(4, 'clear', 'todo_list', '{"todos":[]}'),
        ]);
        final cleared = RuntimeActivityFeed.build(rows, runActive: false);
        expect(cleared.plan, isEmpty);
        expect(cleared.items, isEmpty);
      },
    );

    test('clarify calls never group', () {
      final feed = RuntimeActivityFeed.build([
        assistantRow(
          1,
          '',
          calls: [
            call('q1', 'clarify', {'question': 'A?'}),
            call('q2', 'clarify', {'question': 'B?'}),
          ],
        ),
      ], runActive: true);
      expect(feed.items, hasLength(2));
    });

    test('different MCP tools stay separate, the same one groups', () {
      final feed = RuntimeActivityFeed.build([
        assistantRow(
          1,
          '',
          calls: [
            call('m1', 'linear_search', {}),
            call('m2', 'linear_search', {}),
            call('m3', 'github_issue', {}),
          ],
        ),
      ], runActive: true);
      expect(feed.items, hasLength(2));
      expect((feed.items.first as RuntimeToolActivityItem).calls, hasLength(2));
    });

    test('patch targets come from the V4A header', () {
      final feed = RuntimeActivityFeed.build([
        assistantRow(
          1,
          '',
          calls: [
            call('p1', 'patch', {
              'mode': 'patch',
              'patch':
                  '*** Begin Patch\n*** Update File: /project/lib/main.dart\n'
                  '@@\n-a\n+b\n*** End Patch',
            }),
          ],
        ),
      ], runActive: true);
      final item = feed.items.single as RuntimeToolActivityItem;
      expect(item.calls.single.target, 'main.dart');
    });

    test('malformed arguments are kept verbatim', () {
      final feed = RuntimeActivityFeed.build([
        assistantRow(
          1,
          '',
          calls: const [
            SessionToolCall(id: 'x', name: 'read_file', argumentsJson: '{"pa'),
          ],
        ),
      ], runActive: true);
      final view = (feed.items.single as RuntimeToolActivityItem).calls.single;
      expect(view.arguments, isEmpty);
      expect(view.argumentsJson, '{"pa');
    });
  });

  group('runtimeStreamingAnswer', () {
    RuntimeTurnState turn(String text, {bool active = true}) =>
        RuntimeTurnState(
          conversationId: 7,
          active: active,
          runId: 41,
          streamingText: text,
        );

    test('hides interim text while its tool calls are active', () {
      final rows = [
        assistantRow(1, 'Let me check.', calls: [call('c1', 'read_file', {})]),
        toolRow(2, 'c1', 'read_file', 'x'),
      ];
      expect(
        runtimeStreamingAnswer(
          const RuntimeTurnState(
            conversationId: 7,
            active: true,
            runId: 41,
            streamingText: 'Let me check.',
            activeToolNames: ['read_file'],
          ),
          rows,
          runId: 41,
        ),
        isNull,
      );
    });

    for (final previousRun in [40, 41]) {
      test('preserves answer prefix repeated from run $previousRun', () {
        final row = assistantRow(
          1,
          'Let me check.',
          calls: [call('c1', 'read_file', {})],
        );
        final previous = SessionMessage.fromJson({
          ...row.toJson(),
          'turnRunId': previousRun,
        });
        for (final answer in [
          'Let me check.',
          'Let me check.The answer is 4.',
        ]) {
          expect(
            runtimeStreamingAnswer(turn(answer), [previous], runId: 41),
            answer,
          );
        }
      });
    }

    test('is null for another run or an idle turn', () {
      expect(runtimeStreamingAnswer(turn('Hi'), const [], runId: 5), isNull);
      expect(
        runtimeStreamingAnswer(turn('Hi', active: false), const [], runId: 41),
        isNull,
      );
      expect(runtimeStreamingAnswer(turn('  '), const [], runId: 41), isNull);
    });
  });
}

SessionMessage _timedOutRow(String callId) => SessionMessage(
  id: 2,
  sessionId: 3,
  seq: 2,
  role: SessionRole.tool,
  kind: SessionMessageKind.normal,
  content: const [SessionTextPart('Code exceeded its time limit.')],
  toolCallId: callId,
  toolName: 'execute_code',
  active: true,
  turnRunId: 41,
  effect: SessionEffect.none,
  display: const SessionDisplayMetadata(
    outcome: SessionToolOutcome.unknown,
    extra: {'codeTimedOut': true},
  ),
  createdAt: fixtureStart.add(const Duration(seconds: 2)),
);
