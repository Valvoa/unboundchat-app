// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:scrollable_positioned_list/scrollable_positioned_list.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/agent/data/providers/agent_run_state_provider.dart';
import 'package:unboundchat/features/agent/data/runtime/agent_runtime_api.dart';
import 'package:unboundchat/features/agent/presentation/widgets/agent_run_timeline.dart';
import 'package:unboundchat/features/chat/presentation/controllers/chat_scroll_controller.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_message_list.dart';
import 'package:unboundchat/features/chat/presentation/widgets/message_bubble.dart';
import 'package:unboundchat/features/chat/presentation/widgets/runtime_v2_awaiting_status.dart';
import 'package:unboundchat/features/chat/presentation/widgets/runtime_v2_streaming_answer.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';
import '../../helpers/test_provider_overrides.dart';
import '../../unit/features/agent/presentation/runtime_v2/runtime_session_fixtures.dart';
import '../agent/runtime_activity_test_support.dart';

final _l10n = AppLocalizationsEn();

/// The bottom line of the live v2 row, never the approval card's own badge.
Finder _bottomText(String text) => find.descendant(
  of: find.byType(RuntimeV2StreamingAnswer),
  matching: find.text(text),
);

final _awaiting = find.byKey(const ValueKey(runtimeAwaitingStatusKey));
final _card = find.byType(AgentPermissionRequestRow);
final _list = find.byType(ScrollablePositionedList);

void main() {
  late StreamController<AgentRunTimelineState> timeline;
  late AgentRunTimelineState current;

  setUp(() async {
    await initTestPreferences();
    timeline = StreamController<AgentRunTimelineState>.broadcast();
    current = v2Timeline(AgentRunStatus.running);
    PlatformUI.debugIsDesktopOverride = false;
  });

  tearDown(() async {
    PlatformUI.debugIsDesktopOverride = null;
    await timeline.close();
  });

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 12; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> emit(WidgetTester tester, AgentRunTimelineState state) async {
    current = state;
    timeline.add(state);
    await settle(tester);
  }

  Future<void> unmount(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  }

  List<Message> transcript({int earlier = 0}) => [
    for (var i = 0; i < earlier; i++)
      buildTestMessage(
        id: 100 + i,
        conversationId: 7,
        role: i.isEven ? MessageRole.user : MessageRole.assistant,
        content: List.filled(6, 'Earlier line $i.').join('\n\n'),
        createdAt: DateTime(2026, 10, 7, 9),
      ),
    buildTestMessage(
      id: 1,
      conversationId: 7,
      content: 'Read example.com for me',
      requestMetadata: '{"agentRuntimeVersion":2}',
      createdAt: DateTime(2026, 10, 7, 9),
    ),
    buildTestMessage(
      id: 2,
      conversationId: 7,
      role: MessageRole.assistant,
      status: MessageStatus.streaming,
      content: '',
      requestMetadata: '{"agentRuntimeVersion":2,"agentRunSyncId":"run-41"}',
      createdAt: DateTime(2026, 10, 7, 9),
    ),
  ];

  Future<ChatScrollController> pumpChat(
    WidgetTester tester, {
    Size size = const Size(420, 900),
    int earlier = 0,
    double composerHeight = 0,
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final scroll = ChatScrollController(
      scrollTargetMessageId: null,
      onScrolledToTarget: () {},
    );
    addTearDown(scroll.dispose);
    final (:overrides, :db) = createTestOverrides();
    addTearDown(db.close);
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          ...overrides,
          ...runtimeActivityOverrides(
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
              runSyncId: 'run-41',
            ),
          ),
          agentRunTimelineProvider.overrideWith((_, _) async* {
            yield current;
            yield* timeline.stream;
          }),
          messageAttachmentsProvider.overrideWith(
            (_, _) => Stream.value(const <Attachment>[]),
          ),
        ],
        child: Scaffold(
          body: ChatMessageList(
            messages: transcript(earlier: earlier),
            composerHeight: composerHeight,
            conversationId: 7,
            scroll: scroll,
            highlightQuery: null,
            searchNavigationTarget: null,
            onMessagesComputed: (_) {},
            onTapImage: (_) {},
            onRetryFailedAssistant: (_) {},
            onDeleteMessage: (_) async {},
            onRegenerateAssistant: (_) {},
            onEditUserMessage: (_) {},
            historyActionsEnabled: true,
            onRefineResearch: (_, _) {},
            onResumeAgentRun: (_, _) async {},
          ),
        ),
      ),
    );
    await settle(tester);
    return scroll;
  }

  /// Scrolls the reversed transcript all the way to its newest edge.
  Future<void> toLatest(WidgetTester tester) async {
    await tester.drag(_list, const Offset(0, -4000));
    await settle(tester);
  }

  for (final (kind, label) in [
    ('approval', _l10n.runtimeWaitApproval),
    ('question', _l10n.runtimeWaitQuestion),
    ('takeover', _l10n.runtimeWaitTakeover),
    ('confirmation', _l10n.runtimeWaitConfirmation),
  ]) {
    testWidgets('bottom indicator names persisted $kind wait', (tester) async {
      await pumpChat(tester);
      await emit(
        tester,
        v2Timeline(AgentRunStatus.running, extraMetadata: {'userWait': kind}),
      );
      expect(_bottomText(label), findsOneWidget);
      expect(_bottomText(_l10n.thinking), findsNothing);
      await unmount(tester);
    });
  }

  testWidgets('a run waiting for approval says so instead of Thinking, '
      'and goes back once answered', (tester) async {
    final semantics = tester.ensureSemantics();
    await pumpChat(tester);
    expect(_bottomText(_l10n.thinking), findsOneWidget);
    expect(_awaiting, findsNothing);

    await emit(
      tester,
      v2Timeline(AgentRunStatus.running, pendingPermission: true),
    );
    expect(_card, findsOneWidget);
    expect(_bottomText(_l10n.runtimeWaitApproval), findsOneWidget);
    expect(_bottomText(_l10n.thinking), findsNothing);
    // The card announces the wait. The shortcut stays a readable button.
    expect(
      tester.getSemantics(_awaiting),
      isSemantics(
        label: _l10n.runtimeWaitApproval,
        isButton: true,
        isLiveRegion: false,
        hasTapAction: true,
      ),
    );

    expect(
      tester
          .getSemantics(_card)
          .getSemanticsData()
          .flagsCollection
          .isLiveRegion,
      isTrue,
    );

    // Allow lands: the run works again.
    await emit(tester, v2Timeline(AgentRunStatus.running));
    expect(_card, findsNothing);
    expect(_awaiting, findsNothing);
    expect(_bottomText(_l10n.thinking), findsOneWidget);
    expect(tester.takeException(), isNull);
    semantics.dispose();
    await unmount(tester);
  });

  testWidgets('a question asks for direction, not confirmation', (
    tester,
  ) async {
    await pumpChat(tester);
    await emit(
      tester,
      v2Timeline(AgentRunStatus.running, pendingQuestion: true),
    );
    expect(_bottomText(_l10n.runtimeWaitQuestion), findsOneWidget);
    expect(_bottomText(_l10n.thinking), findsNothing);
    await unmount(tester);
  });

  testWidgets('a run without approvals (Auto mode) keeps the Thinking line', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    await pumpChat(tester);
    await emit(tester, v2Timeline(AgentRunStatus.running));
    expect(_bottomText(_l10n.thinking), findsOneWidget);
    expect(_awaiting, findsNothing);
    expect(find.byType(RuntimeAwaitingStatus), findsNothing);
    // As today: the line joins the row's node as a plain live region.
    final thinking = tester.getSemantics(_bottomText(_l10n.thinking));
    expect(thinking.label, startsWith(_l10n.thinking));
    expect(
      thinking,
      isSemantics(isLiveRegion: true, isButton: false, hasTapAction: false),
    );
    semantics.dispose();
    await unmount(tester);
  });

  for (final viaScreenReader in [false, true]) {
    testWidgets('tapping the waiting line brings the approval card into view'
        '${viaScreenReader ? ' (screen reader)' : ''}', (tester) async {
      final semantics = tester.ensureSemantics();
      await pumpChat(tester, size: const Size(420, 520));
      await emit(
        tester,
        v2Timeline(AgentRunStatus.running, pendingPermission: true),
      );
      // The reader went back to the newest edge: the line is in view, the
      // card's top is above the fold.
      await toLatest(tester);
      final viewport = tester.getRect(_list);
      expect(tester.getRect(_awaiting).top, greaterThan(viewport.top));
      expect(tester.getRect(_card).top, lessThan(viewport.top));

      if (viaScreenReader) {
        final node = tester.getSemantics(_awaiting);
        node.owner!.performAction(node.id, SemanticsAction.tap);
      } else {
        await tester.tap(_awaiting);
      }
      await settle(tester);

      // This surface cannot fit the card above its composer. The action
      // edge takes priority, and the top remains reachable by scrolling.
      expect(tester.getRect(_card).bottom, closeTo(viewport.bottom - 140, 1));
      expect(tester.takeException(), isNull);
      semantics.dispose();
      await unmount(tester);
    });
  }

  testWidgets('waiting tap keeps tall-card buttons above a floating composer', (
    tester,
  ) async {
    final scroll = await pumpChat(
      tester,
      size: const Size(360, 640),
      composerHeight: 240,
    );
    await emit(
      tester,
      v2Timeline(AgentRunStatus.running, pendingPermission: true),
    );
    await toLatest(tester);
    await tester.tap(_awaiting);
    await settle(tester);

    final viewport = tester.getRect(_list);
    final card = tester.getRect(_card);
    expect(card.height, greaterThan(200));
    expect(card.height, greaterThan(viewport.height - scroll.bottomInset));
    expect(
      card.bottom,
      lessThanOrEqualTo(viewport.bottom - scroll.bottomInset + 1),
      reason: 'approval buttons must clear the floating composer',
    );
    await unmount(tester);
  });

  testWidgets(
    'waiting tap shows the whole card when it fits above the composer',
    (tester) async {
      final scroll = await pumpChat(
        tester,
        size: const Size(360, 640),
        composerHeight: 180,
      );
      await emit(
        tester,
        v2Timeline(AgentRunStatus.running, pendingPermission: true),
      );
      await toLatest(tester);
      await tester.tap(_awaiting);
      await settle(tester);

      final viewport = tester.getRect(_list);
      final card = tester.getRect(_card);
      expect(card.height, greaterThan(200));
      expect(card.height, lessThan(viewport.height - scroll.bottomInset));
      expect(card.top, greaterThanOrEqualTo(viewport.top - 1));
      expect(
        card.bottom,
        lessThanOrEqualTo(viewport.bottom - scroll.bottomInset + 1),
        reason: 'approval buttons must clear the floating composer',
      );
      await unmount(tester);
    },
  );

  testWidgets('a new approval stays in view for a reader at the newest edge', (
    tester,
  ) async {
    await pumpChat(tester, earlier: 6);
    await toLatest(tester);
    await emit(
      tester,
      v2Timeline(AgentRunStatus.running, pendingPermission: true),
    );
    final viewport = tester.getRect(_list);
    final card = tester.getRect(_card);
    expect(card.top, greaterThanOrEqualTo(viewport.top));
    expect(card.bottom, lessThanOrEqualTo(viewport.bottom));
    await unmount(tester);
  });

  testWidgets('a new approval does not scroll a reader who scrolled away', (
    tester,
  ) async {
    await pumpChat(tester, earlier: 10);
    await toLatest(tester);
    // Reading older messages; the live row is still built below the fold,
    // so a reveal could reach the transcript.
    await tester.drag(_list, const Offset(0, 300));
    await settle(tester);
    final position = tester
        .state<ScrollableState>(
          find.descendant(of: _list, matching: find.byType(Scrollable)).first,
        )
        .position;
    final readingAt = position.pixels;
    expect(readingAt, greaterThan(ChatScrollController.followDistance));

    await emit(
      tester,
      v2Timeline(AgentRunStatus.running, pendingPermission: true),
    );

    expect(_card, findsOneWidget);
    expect(position.pixels, readingAt);
    await unmount(tester);
  });
}
