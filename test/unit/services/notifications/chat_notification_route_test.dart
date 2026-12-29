// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/core/navigation/notification_chat_target.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/home_shell_gate.dart';
import 'package:unboundchat/services/agent/agent_run_notification_service.dart';
import 'package:unboundchat/services/background/background_streaming_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late StreamController<List<AgentRun>> runs;
  late AgentRunNotificationService notifications;
  setUp(() async {
    runs = StreamController<List<AgentRun>>();
    notifications = AgentRunNotificationService(
      runs: runs.stream,
      decodeMetadata: (_) => {},
      notify: (_, _, _) async {},
      isSupportedPlatform: () => true,
    );
    await notifications.initialize();
  });
  tearDown(() async {
    await notifications.dispose();
    await runs.close();
  });
  testWidgets(
    'a shared native chat tap opens its conversation; garbage stays put',
    (tester) async {
      late BuildContext shellContext;
      final router = GoRouter(
        routes: [
          GoRoute(
            path: '/',
            builder: (context, state) {
              shellContext = context;
              return const Text('Home');
            },
          ),
          GoRoute(
            path: '/chat/:id',
            builder: (context, state) =>
                Text('Chat ${state.pathParameters['id']}'),
          ),
        ],
      );
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            notificationChatTargetProvider.overrideWithValue(
              (target) async => target,
            ),
          ],
          child: MaterialApp.router(routerConfig: router),
        ),
      );
      await tester.pumpAndSettle();
      final subscription = listenForChatNotificationTaps(
        shellContext,
        notifications,
      );
      BackgroundStreamingService.handleNotificationPayload('chat:bad');
      await tester.pumpAndSettle();
      expect(find.text('Home'), findsOneWidget);
      await tester.runAsync(() async {
        BackgroundStreamingService.handleNotificationPayload('chat:42');
        await Future<void>.delayed(Duration.zero);
      });
      await tester.pumpAndSettle();
      expect(find.text('Chat 42'), findsOneWidget);
      addTearDown(subscription.cancel);
      addTearDown(router.dispose);
    },
  );

  Future<(GoRouter, BuildContext)> pumpShell(WidgetTester tester) async {
    late BuildContext shellContext;
    final router = GoRouter(
      routes: [
        GoRoute(
          path: '/',
          builder: (context, state) {
            shellContext = context;
            return const Text('Home');
          },
        ),
        GoRoute(
          path: '/chat/:id',
          builder: (context, state) =>
              Text('Chat ${state.pathParameters['id']}'),
        ),
      ],
    );
    addTearDown(router.dispose);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          notificationChatTargetProvider.overrideWithValue(
            (target) async => target,
          ),
        ],
        child: MaterialApp.router(routerConfig: router),
      ),
    );
    await tester.pumpAndSettle();
    return (router, shellContext);
  }

  Future<void> tapChat(WidgetTester tester, String payload) async {
    await tester.runAsync(() async {
      BackgroundStreamingService.handleNotificationPayload(payload);
      await Future<void>.delayed(Duration.zero);
    });
    await tester.pumpAndSettle();
  }

  testWidgets(
    'a desktop chat tap restores the window once, after its route commits',
    (tester) async {
      final (router, shellContext) = await pumpShell(tester);
      final restoredAt = <String>[];
      final subscription = listenForChatNotificationTaps(
        shellContext,
        notifications,
        restoreWindow: () async => restoredAt.add(router.state.uri.toString()),
      );
      addTearDown(subscription.cancel);
      await tapChat(tester, 'chat:42');
      expect(find.text('Chat 42'), findsOneWidget);
      expect(restoredAt, ['/chat/42']);
    },
  );

  testWidgets('a failed window restore keeps the route and is reported', (
    tester,
  ) async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final (_, shellContext) = await pumpShell(tester);
    final subscription = listenForChatNotificationTaps(
      shellContext,
      notifications,
      restoreWindow: () async => throw StateError('window-canary'),
    );
    addTearDown(subscription.cancel);
    await tapChat(tester, 'chat:42');
    expect(find.text('Chat 42'), findsOneWidget);
    expect(tester.takeException(), isNull);
    final degraded = logs.where((line) => line.contains('window_restore'));
    expect(degraded, hasLength(1));
    expect(degraded.single, contains('notification_open'));
    expect(degraded.single, contains('degraded'));
  });
}
