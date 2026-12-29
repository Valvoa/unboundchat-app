// SPDX-License-Identifier: MIT
import 'package:unboundchat/features/chat/presentation/widgets/jump_to_latest_button.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_delivery_status.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/config/spacing.dart';
import 'package:unboundchat/features/hermes/hermes_messenger.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:scrollable_positioned_list/scrollable_positioned_list.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/domain/repositories/message_repository.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_message_history.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_unread_divider.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';

final _start = DateTime(2026, 9, 20);
final _messages = List.generate(
  240,
  (i) => buildTestMessage(
    id: i + 1,
    role: MessageRole.assistant,
    createdAt: _start.add(Duration(minutes: i)),
    content:
        'Reply $i. ${List.filled(i % 4 + 1, 'A varied-height reply.').join(' ')}',
  ),
);

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 15; i++) {
    await tester.pump(const Duration(milliseconds: 20));
  }
}

void _expectTop(WidgetTester tester, int id) {
  final message = find.byKey(ValueKey('hermes-message-$id'));
  expect(message, findsOneWidget);
  expect(
    tester.getTopLeft(message).dy,
    closeTo(
      tester.getTopLeft(find.byType(ScrollablePositionedList)).dy +
          AppSpacing.m,
      2,
    ),
  );
}

Widget _history({
  required HermesMessageHistoryController controller,
  List<Message>? messages,
  DateTime? unreadSince,
  SearchNavigationTarget? target,
  bool hasMoreOlder = false,
  VoidCallback? onLoadOlder,
}) => createTestApp(
  overrides: const [],
  child: Builder(
    builder: (context) => MediaQuery(
      data: MediaQuery.of(context).copyWith(disableAnimations: true),
      child: Scaffold(
        body: HermesMessageHistory(
          messages: messages ?? _messages,
          controller: controller,
          unreadSince: unreadSince,
          searchNavigationTarget: target,
          hasMoreOlder: hasMoreOlder,
          onLoadOlder: onLoadOlder,
        ),
      ),
    ),
  ),
);

void main() {
  setUp(initTestPreferences);

  testWidgets('Hermes opens first unread in a 240-message transcript', (
    tester,
  ) async {
    await tester.pumpWidget(
      _history(
        controller: HermesMessageHistoryController(),
        unreadSince: _start.add(const Duration(minutes: 3)),
      ),
    );
    await _settle(tester);
    expect(
      tester.getTopLeft(find.byType(HermesUnreadDivider)).dy,
      closeTo(AppSpacing.m, 2),
    );
    expect(
      tester.getRect(find.byType(HermesUnreadDivider)).bottom,
      lessThanOrEqualTo(
        tester.getRect(find.byKey(const ValueKey('hermes-message-5'))).top,
      ),
    );
  });

  testWidgets(
    'Hermes waits for older unread history before choosing the first',
    (tester) async {
      final controller = HermesMessageHistoryController();
      var loads = 0;
      await tester.pumpWidget(
        _history(
          controller: controller,
          messages: _messages.sublist(190),
          unreadSince: _start.add(const Duration(minutes: 3)),
          hasMoreOlder: true,
          onLoadOlder: () => loads++,
        ),
      );
      await _settle(tester);
      expect(loads, greaterThan(0));
      await tester.pumpWidget(
        _history(
          controller: controller,
          unreadSince: _start.add(const Duration(minutes: 3)),
        ),
      );
      await _settle(tester);
      expect(
        tester.getTopLeft(find.byType(HermesUnreadDivider)).dy,
        closeTo(AppSpacing.m, 2),
      );
      expect(
        tester.getRect(find.byType(HermesUnreadDivider)).bottom,
        lessThanOrEqualTo(
          tester.getRect(find.byKey(const ValueKey('hermes-message-5'))).top,
        ),
      );
    },
  );

  testWidgets('touch during Hermes pagination keeps the chosen position', (
    tester,
  ) async {
    final controller = HermesMessageHistoryController();
    await tester.pumpWidget(
      _history(
        controller: controller,
        messages: _messages.sublist(190),
        unreadSince: _start.add(const Duration(minutes: 3)),
        hasMoreOlder: true,
        onLoadOlder: () {},
      ),
    );
    await _settle(tester);
    await tester.tap(find.byType(HermesMessageHistory));
    await tester.pumpWidget(
      _history(
        controller: controller,
        unreadSince: _start.add(const Duration(minutes: 3)),
      ),
    );
    await _settle(tester);
    expect(find.byKey(const ValueKey('hermes-message-5')), findsNothing);
    expect(find.byKey(const ValueKey('hermes-message-240')), findsOneWidget);
  });

  for (final id in [5]) {
    testWidgets('Hermes message target $id starts at the top', (tester) async {
      await tester.pumpWidget(
        _history(
          controller: HermesMessageHistoryController(),
          target: SearchNavigationTarget(conversationId: 1, messageId: id),
        ),
      );
      await _settle(tester);
      _expectTop(tester, id);
    });
  }

  testWidgets(
    'one short unread Hermes reply stays at newest with its divider visible',
    (tester) async {
      await tester.pumpWidget(
        _history(
          controller: HermesMessageHistoryController(),
          messages: [_messages.first],
          unreadSince: _start.subtract(const Duration(seconds: 1)),
        ),
      );
      await _settle(tester);
      expect(
        tester.getRect(find.byType(HermesUnreadDivider)).top,
        greaterThanOrEqualTo(0),
      );
      expect(
        tester.getRect(find.byKey(const ValueKey('hermes-message-1'))).bottom,
        closeTo(
          tester.getRect(find.byType(ScrollablePositionedList)).bottom - 8,
          2,
        ),
      );
    },
  );
  for (final desktop in [false, true]) {
    for (final unread in [false, true]) {
      testWidgets(
        'Hermes newest edge stays filled desktop=$desktop unread=$unread',
        (tester) async {
          PlatformUI.debugIsDesktopOverride = desktop;
          addTearDown(() => PlatformUI.debugIsDesktopOverride = null);
          tester.view.devicePixelRatio = 1;
          tester.view.physicalSize = desktop
              ? const Size(1280, 800)
              : const Size(412, 892);
          addTearDown(tester.view.reset);
          final controller = HermesMessageHistoryController();
          await tester.pumpWidget(
            _history(
              controller: controller,
              unreadSince: unread
                  ? _start.add(const Duration(minutes: 237))
                  : null,
              target: unread
                  ? null
                  : const SearchNavigationTarget(
                      conversationId: 1,
                      messageId: 240,
                    ),
            ),
          );
          await _settle(tester);
          final list = tester.getRect(find.byType(ScrollablePositionedList));
          expect(
            tester
                .getRect(find.byKey(const ValueKey('hermes-message-240')))
                .bottom,
            closeTo(list.bottom - AppSpacing.s, 2),
          );
          expect(controller.isAtBottom, isTrue);
          if (unread) {
            expect(
              tester.getRect(find.byType(HermesUnreadDivider)).top,
              greaterThanOrEqualTo(list.top),
            );
          }
          await tester.drag(
            find.byType(ScrollablePositionedList),
            const Offset(0, -3000),
          );
          await _settle(tester);
          expect(
            tester
                .getRect(find.byKey(const ValueKey('hermes-message-240')))
                .overlaps(list),
            isTrue,
          );
        },
      );
    }
  }

  testWidgets('Hermes keeps bubble state while a nearby target changes', (
    tester,
  ) async {
    final controller = HermesMessageHistoryController();
    await tester.pumpWidget(
      _history(
        controller: controller,
        target: const SearchNavigationTarget(conversationId: 1, messageId: 200),
      ),
    );
    await _settle(tester);
    final before = tester.state(
      find.byKey(const ValueKey('hermes-message-201')),
    );
    await tester.pumpWidget(
      _history(
        controller: controller,
        target: const SearchNavigationTarget(conversationId: 1, messageId: 201),
      ),
    );
    await _settle(tester);
    expect(
      tester.state(find.byKey(const ValueKey('hermes-message-201'))),
      same(before),
    );
  });

  testWidgets('Review exposes both delivery actions below a tall 2x bubble', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(412, 420);
    addTearDown(tester.view.reset);
    final controller = HermesMessageHistoryController();
    addTearDown(controller.dispose);
    final messages = List.generate(
      30,
      (i) => buildTestMessage(
        id: i + 1,
        role: MessageRole.user,
        content: i == 19
            ? List.filled(20, 'Tall review content.').join(' ')
            : 'Reply $i',
      ),
    );
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: Builder(
          builder: (context) => MediaQuery(
            data: MediaQuery.of(
              context,
            ).copyWith(textScaler: const TextScaler.linear(2)),
            child: Scaffold(
              body: HermesMessageHistory(
                messages: messages,
                controller: controller,
                deliveryByMessageId: const {
                  20: HermesMessageDelivery(
                    localMessageId: 20,
                    status: HermesMessageDeliveryStatus.needsReview,
                    canRetry: false,
                    canCancel: true,
                  ),
                },
                onCancel: (_) {},
                onSendAgain: (_) {},
              ),
            ),
          ),
        ),
      ),
    );
    await _settle(tester);
    controller.scrollToMessage(
      messageIndex: 19,
      messageCount: messages.length,
      duration: Duration.zero,
      revealDelivery: true,
    );
    await _settle(tester);
    expect(
      find.byKey(const ValueKey('hermes-cancel-20')).hitTestable(),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('hermes-send-again-20')).hitTestable(),
      findsOneWidget,
    );
    expect(
      tester
          .widget<IgnorePointer>(
            find.descendant(
              of: find.byType(JumpToLatestButton),
              matching: find.byType(IgnorePointer),
            ),
          )
          .ignoring,
      isFalse,
    );
    final control = tester.getRect(find.byType(JumpToLatestButton));
    final delivery = tester.getRect(find.byType(HermesDeliveryStatus));
    expect(delivery.bottom, lessThanOrEqualTo(control.top - 8));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Hermes caps unread opening at ten window grows', (tester) async {
    final messages = List.generate(
      750,
      (i) => buildTestMessage(
        id: i + 1,
        role: MessageRole.assistant,
        createdAt: _start.add(Duration(minutes: i)),
        content: 'Reply $i',
      ),
    );
    var count = 50;
    var grows = 0;
    final controller = HermesMessageHistoryController();
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: StatefulBuilder(
          builder: (context, setState) => Scaffold(
            body: HermesMessageHistory(
              controller: controller,
              messages: messages.sublist(messages.length - count),
              unreadSince: _start.subtract(const Duration(seconds: 1)),
              hasMoreOlder: true,
              onLoadOlder: () => setState(() {
                grows++;
                count += 50;
              }),
            ),
          ),
        ),
      ),
    );
    await _settle(tester);
    expect(grows, 10);
    final divider = tester.getRect(find.byType(HermesUnreadDivider));
    expect(divider.top, closeTo(AppSpacing.m, 2));
  });
}
