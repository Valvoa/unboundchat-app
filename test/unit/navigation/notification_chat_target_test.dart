// SPDX-License-Identifier: MIT
import 'dart:async';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/config/interaction_budgets.dart';
import 'package:unboundchat/core/navigation/chat_notification_navigation.dart';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/core/navigation/notification_chat_target.dart';
import 'package:unboundchat/core/navigation/notification_route_admission.dart';
import 'package:unboundchat/features/chat/domain/repositories/conversation_repository.dart';
import 'package:unboundchat/features/chat/domain/repositories/message_repository.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../helpers/test_data_builders.dart';

class _Conversations extends Mock implements ConversationRepository {}

class _Messages extends Mock implements MessageRepository {}

class _Partition extends LocalDataPartitionController {
  @override
  LocalDataPartitionState build() =>
      LocalDataPartitionState.ready(ref.watch(localDataIdentityProvider));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _Conversations conversations;
  late _Messages messages;
  late ProviderContainer container;
  late List<String> logs;
  setUp(() {
    conversations = _Conversations();
    messages = _Messages();
    logs = [];
    AppLogger.instance.installSessionSink(logs.add);
    container = ProviderContainer(
      overrides: [
        conversationRepositoryProvider.overrideWithValue(conversations),
        messageRepositoryProvider.overrideWithValue(messages),
        localDataPartitionControllerProvider.overrideWith(_Partition.new),
      ],
    );
    when(() => conversations.getConversation(42)).thenAnswer(
      (_) async =>
          buildTestConversation(id: 42, title: 'private-content-canary'),
    );
    when(
      () => messages.getMessage(7),
    ).thenAnswer((_) async => buildTestMessage(id: 7, conversationId: 42));
    when(
      () => messages.getMessagesPaginated(42, limit: 1),
    ).thenAnswer((_) async => [buildTestMessage(id: 99, conversationId: 42)]);
  });
  tearDown(() {
    container.dispose();
    AppLogger.instance.clearSessionSink();
  });

  for (final cold in [false, true]) {
    for (final outcome in [
      'arrives',
      'never',
      'error',
      'partition_never',
      'partition_error',
      'invalidated_never',
      'invalidated_error',
      'newer_error',
      'partition',
      'newer',
      'newer_never',
    ]) {
      testWidgets('empty agent notification message $outcome cold=$cold', (
        tester,
      ) async {
        when(() => conversations.getConversation(42)).thenAnswer(
          (_) async => buildTestConversation(
            id: 42,
          ).copyWith(kind: ConversationKind.hermesRelay),
        );
        when(
          () => messages.getMessagesPaginated(42, limit: 1),
        ).thenAnswer((_) async => []);
        final stream = StreamController<List<Message>>.broadcast();
        when(() => messages.watchMessages(42)).thenAnswer((_) => stream.stream);
        late BuildContext context;
        final router = GoRouter(
          initialLocation: cold ? '/' : '/previous',
          routes: [
            ShellRoute(
              builder: (c, _, child) {
                context = c;
                return child;
              },
              routes: [
                GoRoute(path: '/', builder: (_, _) => const Text('Home')),
                GoRoute(
                  path: '/previous',
                  builder: (_, _) => const Text('Previous'),
                ),
                GoRoute(
                  path: '/chat/:id',
                  builder: (_, state) => Text(
                    'Target ${(state.extra as SearchNavigationTarget).messageId}',
                  ),
                ),
              ],
            ),
          ],
        );
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp.router(routerConfig: router),
          ),
        );
        await tester.pumpAndSettle();
        final admission = container.read(notificationRouteAdmissionProvider);
        var current = true;
        final work = admission.run(
          () => openNotificationChat(
            context,
            const SearchNavigationTarget(conversationId: 42),
            isCurrent: () => current,
          ),
        );
        var barrierResolved = false;
        var committedBeforeBarrier = false;
        final barrier = admission.settled.then((_) {
          barrierResolved = true;
          committedBeforeBarrier = logs.any(
            (line) => line.contains('decision=route_committed'),
          );
        });
        await tester.pump();
        expect(find.text(cold ? 'Home' : 'Previous'), findsOneWidget);
        await tester.pump(
          InteractionBudgets.storage + const Duration(seconds: 1),
        );
        expect(find.text(cold ? 'Home' : 'Previous'), findsOneWidget);
        expect(stream.hasListener, isTrue);
        if (outcome.startsWith('newer')) {
          final release = container
              .read(notificationRouteAdmissionProvider)
              .accept();
          final newer = openNotificationChat(
            context,
            const SearchNavigationTarget(conversationId: 42, messageId: 7),
          );
          await tester.pump();
          await newer;
          release();
        }
        if (outcome.startsWith('partition')) {
          container
              .read(localDataIdentityProvider.notifier)
              .setForTesting(LocalDataIdentity.authenticated('other'));
        }
        if (outcome.startsWith('invalidated')) current = false;
        expect(barrierResolved, isFalse);
        if (outcome.endsWith('error')) {
          stream.addError(
            const FormatException('private-stream-content-canary'),
          );
        } else if (!outcome.endsWith('never')) {
          stream.add([buildTestMessage(id: 99, conversationId: 42)]);
        }
        await tester.pump();
        for (
          var second = 0;
          second < InteractionBudgets.network.inSeconds;
          second++
        ) {
          await tester.pump(const Duration(seconds: 1));
        }
        await work;
        await tester.pumpAndSettle();
        await barrier;
        if (outcome == 'arrives') {
          expect(find.text('Target 99'), findsOneWidget);
        } else if (outcome == 'never' || outcome == 'error') {
          expect(find.text('Home'), findsOneWidget);
          expect(logs.join(), contains('ui.notification_open.degraded'));
          final degraded = logs.singleWhere(
            (line) =>
                line.contains('ui.notification_open.degraded') &&
                line.contains(
                  outcome == 'error'
                      ? 'reason=agent_message_stream_error'
                      : 'reason=agent_message_wait_expired',
                ),
          );
          expect(degraded, contains('conversationId=42'));
          expect(degraded, contains('errorCode=target_unavailable'));
          if (outcome == 'error') {
            expect(degraded, contains('errorRuntimeType=FormatException'));
          }
          expect(logs.join(), isNot(contains('private-stream-content-canary')));
          expect(committedBeforeBarrier, isTrue);
          expect(admission.pending, isFalse);
          expect(logs.join(), contains('conversationId=42'));
          expect(logs.join(), contains('errorCode=target_unavailable'));
        } else if (outcome.startsWith('newer')) {
          expect(find.text('Target 7'), findsOneWidget);
        } else {
          expect(find.text(cold ? 'Home' : 'Previous'), findsOneWidget);
          expect(logs.join(), isNot(contains('decision=route_committed')));
        }
        await tester.pumpWidget(const SizedBox.shrink());
        await stream.close();
        router.dispose();
      });
    }
  }

  testWidgets('admission Home commits and settles its pending destination', (
    tester,
  ) async {
    final admission = container.read(notificationRouteAdmissionProvider);
    final allowCommit = Completer<bool>();
    final router = GoRouter(
      initialLocation: '/previous',
      routes: [
        GoRoute(
          path: '/',
          redirect: (_, _) async {
            await allowCommit.future;
            return null;
          },
          builder: (_, _) => const Text('Home'),
        ),
        GoRoute(path: '/previous', builder: (_, _) => const Text('Previous')),
      ],
    );
    addTearDown(router.dispose);
    await tester.pumpWidget(MaterialApp.router(routerConfig: router));
    await tester.pumpAndSettle();
    admission.go(router, '/');
    expect(admission.pending, isTrue);
    var settled = false;
    final waiter = admission.settled.then((_) => settled = true);
    await tester.pump();
    expect(settled, isFalse);
    allowCommit.complete(true);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(admission.pending, isFalse);
    await waiter;
    expect(settled, isTrue);
    expect(find.text('Home'), findsOneWidget);
    final commit = logs.singleWhere(
      (line) => line.contains('decision=route_committed'),
    );
    expect(commit, contains('ui.notification_open.ok'));
    expect(commit, isNot(contains('conversationId=')));
  });

  test('non-agent with no local message retains untargeted chat', () async {
    when(
      () => messages.getMessagesPaginated(42, limit: 1),
    ).thenAnswer((_) async => []);
    final target = await container.read(notificationChatTargetProvider)(
      const SearchNavigationTarget(conversationId: 42),
    );
    expect(target?.conversationId, 42);
    expect(target?.messageId, isNull);
    verifyNever(() => messages.watchMessages(42));
  });
  test('agent with a local message opens immediately', () async {
    when(() => conversations.getConversation(42)).thenAnswer(
      (_) async => buildTestConversation(
        id: 42,
      ).copyWith(kind: ConversationKind.hermesRelay),
    );
    final target = await container.read(notificationChatTargetProvider)(
      const SearchNavigationTarget(conversationId: 42, messageId: 7),
    );
    expect(target?.messageId, 7);
    verifyNever(() => messages.watchMessages(42));
  });
  test('exact saved message wins over later replies', () async {
    final target = await container.read(notificationChatTargetProvider)(
      const SearchNavigationTarget(conversationId: 42, messageId: 7),
    );
    expect(target?.messageId, 7);
    verifyNever(() => messages.getMessagesPaginated(42, limit: 1));
  });
  for (final missing in ['old_payload', 'deleted_message', 'wrong_chat']) {
    test('$missing uses newest message and logs the decision', () async {
      if (missing != 'old_payload') {
        when(() => messages.getMessage(7)).thenAnswer(
          (_) async => missing == 'deleted_message'
              ? null
              : buildTestMessage(id: 7, conversationId: 8),
        );
      }
      final target = await container.read(notificationChatTargetProvider)(
        SearchNavigationTarget(
          conversationId: 42,
          messageId: missing == 'old_payload' ? null : 7,
        ),
      );
      expect((target?.conversationId, target?.messageId), (42, 99));
      expect(logs.join(), contains('reason=latest_message_fallback'));
      expect(logs.join(), contains('errorCode=target_unavailable'));
    });
  }
  for (final soft in [false, true]) {
    test('deleted conversation is not opened, soft=$soft', () async {
      when(() => conversations.getConversation(42)).thenAnswer(
        (_) async => soft
            ? buildTestConversation(id: 42).copyWith(isDeleted: true)
            : null,
      );
      final target = await container.read(notificationChatTargetProvider)(
        const SearchNavigationTarget(conversationId: 42, messageId: 7),
      );
      expect(target, isNull);
      expect(logs.join(), contains('reason=conversation_deleted'));
      expect(logs.join(), contains('errorCode=target_unavailable'));
      verifyNever(() => messages.getMessage(7));
    });
  }
  test('partition change fences a late target and logs the fallback', () async {
    final read = Completer<Conversation?>();
    when(
      () => conversations.getConversation(42),
    ).thenAnswer((_) => read.future);
    final pending = container.read(notificationChatTargetProvider)(
      const SearchNavigationTarget(conversationId: 42, messageId: 7),
    );
    container
        .read(localDataIdentityProvider.notifier)
        .setForTesting(LocalDataIdentity.authenticated('other-account'));
    read.complete(buildTestConversation(id: 42));
    expect(await pending, isNull);
    expect(logs.join(), contains('reason=partition_changed'));
    verifyNever(() => messages.getMessage(7));
  });
  test(
    'lookup error releases admission and exports only a stable code',
    () async {
      final admission = container.read(notificationRouteAdmissionProvider);
      await admission.run(() async {
        throw StateError('private-content-canary');
      });
      expect(admission.pending, isFalse);
      expect(logs.join(), contains('ui.notification_open.degraded'));
      expect(logs.join(), contains('errorCode=target_unavailable'));
      expect(logs.join(), isNot(contains('private-content-canary')));
    },
  );
  test('a timeout is unknown and releases the route hold', () async {
    final admission = container.read(notificationRouteAdmissionProvider);
    await admission.run(() async {
      throw TimeoutException('private-content-canary');
    });
    expect(admission.pending, isFalse);
    expect(logs.join(), contains('performance.bounded_operation.timed_out'));
    expect(logs.join(), isNot(contains('private-content-canary')));
  });
  test(
    'retirement joins a desktop waiter without reviving its route',
    () async {
      final admission = NotificationRouteAdmission();
      final release = admission.accept();
      final settled = admission.settled;
      admission.dispose();
      await settled;
      release();
    },
  );
  testWidgets('a redirect releases the hold and logs its actual outcome', (
    tester,
  ) async {
    final admission = container.read(notificationRouteAdmissionProvider);
    final router = GoRouter(
      routes: [
        GoRoute(path: '/', builder: (_, _) => const SizedBox.shrink()),
        GoRoute(path: '/chat/42', redirect: (_, _) => '/fallback'),
        GoRoute(path: '/fallback', builder: (_, _) => const Text('Fallback')),
      ],
    );
    await tester.pumpWidget(MaterialApp.router(routerConfig: router));
    await tester.pumpAndSettle();
    await admission.run(() async {
      admission.go(router, '/chat/42');
    });
    await tester.pumpAndSettle();
    expect(admission.pending, isFalse);
    expect(find.text('Fallback'), findsOneWidget);
    expect(logs.join(), contains('reason=route_redirected'));
    expect(logs.join(), isNot(contains('decision=route_committed')));
    router.dispose();
  });

  testWidgets('desktop agent tap restores only after its route commits', (
    tester,
  ) async {
    final admission = container.read(notificationRouteAdmissionProvider);
    final router = GoRouter(
      routes: [
        GoRoute(path: '/', builder: (_, _) => const SizedBox.shrink()),
        GoRoute(path: '/chat/42', builder: (_, _) => const Text('Target')),
      ],
    );
    addTearDown(router.dispose);
    await tester.pumpWidget(MaterialApp.router(routerConfig: router));
    await tester.pumpAndSettle();
    final lookup = Completer<void>();
    final restored = <String>[];
    final work = admission.runAndRestore(() async {
      await lookup.future;
      admission.go(router, '/chat/42');
    }, () async => restored.add(router.state.uri.toString()));
    await tester.pump();
    expect(restored, isEmpty);
    lookup.complete();
    await tester.pumpAndSettle();
    await work;
    expect(restored, ['/chat/42']);
    expect(admission.pending, isFalse);
  });
}
