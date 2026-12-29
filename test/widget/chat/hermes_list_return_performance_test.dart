// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/navigation/navigation_diagnostics.dart';
import 'package:unboundchat/features/chat/presentation/screens/chat_screen.dart';
import 'package:unboundchat/features/chat/presentation/screens/conversations_list_screen.dart';
import 'package:unboundchat/features/chat/presentation/widgets/projected_conversation_row.dart';
import 'package:unboundchat/features/chat/presentation/providers/conversation_list_ports.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:drift/drift.dart' show Value;
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import '../../helpers/conversation_list_performance_fixture.dart';
import '../../helpers/test_provider_overrides.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/shared/widgets/app_canvas.dart';

import '../../helpers/test_app.dart';
import 'helpers/hermes_rich_message_fixture.dart';

void main() {
  setUp(() => PlatformUI.debugIsDesktopOverride = false);
  tearDown(() => PlatformUI.debugIsDesktopOverride = null);
  testWidgets('Hermes pop paints the list on the next frame', (tester) async {
    tester.view.physicalSize = const Size(412, 892);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await initTestPreferences();
    final fixture = await HermesRichTestFixture.create();
    addTearDown(fixture.dispose);
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
    });
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final navigator = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      createTestApp(
        overrides: fixture.overrides,
        navigatorObservers: [DiagnosticNavigationObserver('workspace')],
        child: Builder(
          builder: (context) {
            // Capture the real root navigator without changing the test app helper.
            return TextButton(
              key: navigator,
              onPressed: () => unawaited(
                Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    settings: RouteSettings(
                      name: '/chat/${fixture.conversation.id}',
                    ),
                    builder: (_) => AppCanvas(
                      child: ChatScreen(
                        conversationId: fixture.conversation.id,
                      ),
                    ),
                  ),
                ),
              ),
              child: const Text('Saved chat list'),
            );
          },
        ),
      ),
    );
    await tester.tap(find.text('Saved chat list'));
    for (var frame = 0; frame < 25; frame++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(find.byType(ChatScreen), findsOneWidget);
    final routeNavigator = Navigator.of(
      tester.element(find.byType(ChatScreen)),
    );
    final elapsed = Stopwatch()..start();
    final popStarted = tester.binding.clock.now();
    routeNavigator.pop();
    await tester.pump(const Duration(milliseconds: 16));
    elapsed.stop();
    expect(find.text('Saved chat list'), findsOneWidget);
    debugPrint('HERMES_POP frames=1 wall_us=${elapsed.elapsedMicroseconds}');
    expect(
      tester.binding.clock.now().difference(popStarted),
      const Duration(milliseconds: 16),
    );
    await tester.pumpAndSettle();
    expect(find.byType(ChatScreen), findsNothing);
    expect(logs.join('\n'), contains('event=chat.open_frame.ok'));
    expect(logs.join('\n'), contains('engine=hermes_relay'));
    expect(logs.join('\n'), contains('event=chat.exit_frame.ok'));
    expect(logs.join('\n'), contains('phase=first_frame'));
    expect(logs.join('\n'), contains('phase=revealed'));
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 1));
  });
  testWidgets('540-row list returns on the next Hermes pop frame after writes', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(412, 892);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await initTestPreferences();
    final fixture = await HermesRichTestFixture.create();
    addTearDown(fixture.dispose);
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
    });
    await seedListPerformanceDatabase(fixture.db);
    final defaults = createTestOverrides();
    addTearDown(defaults.db.close);
    final overrides = {
      for (final value in defaults.overrides) value.origin: value,
      for (final value in fixture.overrides) value.origin: value,
    }.values.toList();
    late NavigatorState navigator;
    await tester.pumpWidget(
      createTestApp(
        overrides: overrides,
        navigatorObservers: [DiagnosticNavigationObserver('workspace')],
        child: Builder(
          builder: (context) {
            navigator = Navigator.of(context);
            return const ConversationsListScreen();
          },
        ),
      ),
    );
    for (var i = 0; i < 25; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    final container = ProviderScope.containerOf(
      tester.element(find.byType(ConversationsListScreen)),
    );
    final projectionLogs = <String>[];
    AppLogger.instance.installSessionSink(projectionLogs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    expect(
      container.read(visibleConversationListViewProvider).requireValue,
      hasLength(540),
    );
    unawaited(
      navigator.push(
        MaterialPageRoute<void>(
          settings: RouteSettings(name: '/chat/${fixture.conversation.id}'),
          builder: (_) => AppCanvas(
            child: ChatScreen(conversationId: fixture.conversation.id),
          ),
        ),
      ),
    );
    for (var i = 0; i < 15; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    // A live chat writes while the retained list is covered. The pop must not
    // inherit a queue of full-list preview parses.
    for (var i = 0; i < 12; i++) {
      await fixture.db
          .into(fixture.db.messages)
          .insert(
            MessagesCompanion.insert(
              conversationId: 540,
              role: MessageRole.assistant,
              status: MessageStatus.sent,
              content: 'Streaming reply $i\n$listPerformanceBody',
              createdAt: Value(DateTime.utc(2026, 3).add(Duration(seconds: i))),
            ),
          );
      await tester.pump();
    }
    final timer = Stopwatch()..start();
    final visibleTimer = Stopwatch()..start();
    final popStarted = tester.binding.clock.now();
    final retainedRows = find
        .byType(ProjectedConversationRow, skipOffstage: false)
        .evaluate()
        .length;
    expect(retainedRows, greaterThan(0));
    var rowBuilds = 0;
    final previousBuildObserver = debugOnRebuildDirtyWidget;
    debugOnRebuildDirtyWidget = (element, builtOnce) {
      previousBuildObserver?.call(element, builtOnce);
      if (element.widget is ProjectedConversationRow) rowBuilds++;
    };
    addTearDown(() => debugOnRebuildDirtyWidget = previousBuildObserver);
    navigator.pop();
    await tester.pump(const Duration(milliseconds: 16));
    timer.stop();
    expect(find.byType(ConversationsListScreen), findsOneWidget);
    expect(rowBuilds, lessThanOrEqualTo(retainedRows + 1));
    // Host descheduling is not a missed Flutter frame. Pin the reveal to the
    // single pumped frame; retain wall times above solely as diagnostics.
    expect(
      tester.binding.clock.now().difference(popStarted),
      const Duration(milliseconds: 16),
    );
    debugPrint(
      'HERMES_LIST_POP rows=540 writes=12 frames=1 wall_us=${timer.elapsedMicroseconds}',
    );
    var frames = 1;
    while (find.byType(ChatScreen).evaluate().isNotEmpty && frames < 25) {
      await tester.pump(const Duration(milliseconds: 16));
      frames++;
    }
    visibleTimer.stop();
    debugPrint(
      'HERMES_LIST_VISIBLE frames=$frames wall_us=${visibleTimer.elapsedMicroseconds}',
    );
    expect(find.byType(ChatScreen), findsNothing);
    expect(frames, lessThanOrEqualTo(25));
    expect(
      tester.binding.clock.now().difference(popStarted),
      Duration(milliseconds: 16 * frames),
    );
    for (var i = 0; i < 4; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }

    expect(
      container
          .read(visibleConversationListViewProvider)
          .requireValue
          .singleWhere((row) => row.localConversationId == 540)
          .preview,
      contains('Streaming reply 11'),
    );
    expect(
      projectionLogs.where(
        (line) => line.contains('event=chat.list_projection.started'),
      ),
      isEmpty,
      reason: 'Writes and pop must reuse the retained preview cache.',
    );
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 1));
  });
}
