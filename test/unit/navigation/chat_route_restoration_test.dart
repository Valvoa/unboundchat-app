// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/config/interaction_budgets.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/core/navigation/chat_route_restoration.dart';
import 'package:unboundchat/core/navigation/notification_chat_target.dart';
import 'package:unboundchat/core/navigation/app_routes.dart';
import 'package:unboundchat/core/navigation/chat_route_record.dart';
import 'package:unboundchat/services/analytics/process_exit_reasons.dart';
import 'package:unboundchat/features/chat/domain/repositories/conversation_repository.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/settings/data/providers/password_recovery_provider.dart';
import 'package:unboundchat/services/security/app_lock_service.dart';
import 'package:unboundchat/shared/widgets/lock_overlay.dart';
import 'package:unboundchat/home_shell_gate.dart';
import 'package:unboundchat/core/navigation/notification_route_admission.dart';
import 'package:unboundchat/features/chat/domain/repositories/message_repository.dart';
import 'package:unboundchat/services/background/background_streaming_service.dart';

import '../services/analytics/low_memory_exit_fixture.dart';

class _Repository extends Mock implements ConversationRepository {}

class _Partition extends LocalDataPartitionController {
  @override
  LocalDataPartitionState build() =>
      LocalDataPartitionState.ready(ref.watch(localDataIdentityProvider));
}

class _Lock extends AppLockService {
  _Lock(this.locked);
  final bool locked;

  @override
  AppLockState build() => AppLockState(
    settings: const AppLockSettings(mode: AppLockMode.pin),
    isResolved: true,
    isLocked: locked,
  );

  void unlockForTest() => state = state.copyWith(isLocked: false);
  void lockForTest() => state = state.copyWith(isLocked: true);
}

class _Exits implements ProcessExitReasonSource {
  String reason = 'low_memory';
  String importance = 'cached';
  int status = 9;
  bool supported = true;
  Completer<List<ProcessExitRecord>?>? pending;

  @override
  Future<List<ProcessExitRecord>?> recentSince(int? sinceMs) async =>
      pending != null
      ? await pending!.future
      : supported
      ? [
          ProcessExitRecord(
            reason: reason,
            importance: importance,
            status: status,
            timestampMs: DateTime.now().millisecondsSinceEpoch,
            pssKb: 0,
          ),
        ]
      : null;
}

class _Session {
  _Session({
    bool locked = false,
    bool recovering = false,
    String? userId,
    String initial = '/',
    ProcessExitReasonSource? exits,
    bool noSource = false,
  }) {
    when(() => repository.getConversation(42)).thenAnswer((_) async => chat);
    container = ProviderContainer(
      overrides: [
        notificationChatTargetProvider.overrideWithValue(
          (target) async => target,
        ),
        chatRouteExitReasonSourceProvider.overrideWithValue(
          noSource
              ? null
              : (exits ?? const MethodChannelProcessExitReasonSource()),
        ),
        conversationRepositoryProvider.overrideWithValue(repository),
        localDataPartitionControllerProvider.overrideWith(_Partition.new),
        appLockServiceProvider.overrideWith(() => _Lock(locked)),
        passwordRecoveryVisibleProvider.overrideWithValue(recovering),
      ],
    );
    if (userId != null) {
      container
          .read(localDataIdentityProvider.notifier)
          .setForTesting(LocalDataIdentity.authenticated(userId));
    }
    router = GoRouter(
      initialLocation: initial,
      observers: [
        ChatRouteNavigationObserver(
          container.read(backgroundChatStoreProvider),
        ),
      ],
      routes: [
        ShellRoute(
          observers: [
            ChatRouteNavigationObserver(
              container.read(backgroundChatStoreProvider),
            ),
          ],
          builder: (_, state, child) =>
              ChatRouteRestoration(location: state.uri, child: child),
          routes: [
            GoRoute(path: '/', builder: (_, _) => const Text('Home')),
            GoRoute(
              path: '/settings',
              builder: (_, _) => const Text('Settings'),
            ),
            GoRoute(
              path: '/chat/:cid',
              builder: (_, state) =>
                  Text('Chat ${state.pathParameters['cid']}'),
            ),
          ],
        ),
      ],
    );
  }

  final repository = _Repository();
  late final ProviderContainer container;
  late final GoRouter router;
  Conversation? chat = Conversation(
    id: 42,
    title: 'Saved chat',
    createdAt: DateTime.utc(2026),
    updatedAt: DateTime.utc(2026),
    isBookmarked: false,
    isAgentic: false,
    kind: ConversationKind.local,
    localRevision: 0,
    pendingSync: false,
    isDeleted: false,
  );

  Widget get app => UncontrolledProviderScope(
    container: container,
    child: MaterialApp.router(
      routerConfig: router,
      builder: (_, child) => Consumer(
        builder: (_, ref, _) => LockOverlay(
          locked: ref.watch(isAppLockedProvider),
          lock: (_) =>
              const ColoredBox(color: Colors.white, child: Text('Lock')),
          child: child!,
        ),
      ),
    ),
  );

  Future<void> close(WidgetTester tester) async {
    // A dead process has no resume callback. Force a frame so the hidden
    // test tree really unmounts before the next simulated process resumes.
    tester.binding.scheduleForcedFrame();
    await tester.pumpWidget(const SizedBox.shrink());
    expect(find.byType(ChatRouteRestoration), findsNothing);
    router.dispose();
    container.dispose();
  }
}

void main() {
  int? mainExitReason;
  setUp(() {
    mainExitReason = null;
    BackgroundStreamingService.clearPendingNotificationTap();
    PlatformUI.debugIsDesktopOverride = false;
    SharedPreferences.setMockInitialValues({});
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel(MethodChannelProcessExitReasonSource.channelName),
          (call) async {
            expect(call.method, 'recentExitReasons');
            return lowMemoryExitReply(mainReason: mainExitReason);
          },
        );
  });
  tearDown(() {
    PlatformUI.debugIsDesktopOverride = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel(MethodChannelProcessExitReasonSource.channelName),
          null,
        );
  });

  Future<void> saveChat(
    WidgetTester tester, {
    String? userId,
    bool backToHome = false,
    String location = '/chat/42',
    bool push = false,
  }) async {
    final session = _Session(userId: userId);
    await tester.pumpWidget(session.app);
    await tester.pumpAndSettle();
    if (push) {
      unawaited(
        tester.element(find.text('Home')).pushRoute<void>(const ChatRoute(42)),
      );
    } else {
      session.router.go(location);
    }
    await tester.pumpAndSettle();
    expect(find.text('Chat 42'), findsOneWidget);
    if (push) {
      expect(session.router.routeInformationProvider.value.uri.path, '/');
      expect(session.router.state.uri.path, '/chat/42');
    }
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    await tester.pumpAndSettle();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pumpAndSettle();
    if (backToHome) {
      session.router.go('/');
      await tester.pumpAndSettle();
    }
    await session.close(tester);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
  }

  testWidgets('background system kill reopens chat without OS saved state', (
    tester,
  ) async {
    await saveChat(tester, location: '/chat/42?message=7');
    final session = _Session();
    await tester.pumpWidget(session.app);
    await tester.pumpAndSettle();
    expect(find.text('Chat 42'), findsOneWidget);
    expect(
      session.router.routeInformationProvider.value.uri.toString(),
      '/chat/42',
    );
    await session.close(tester);
  });

  testWidgets('cold notification wins before a saved conversation is shown', (
    tester,
  ) async {
    await saveChat(tester);
    BackgroundStreamingService.handleNotificationPayload('chat:99:7');
    final session = _Session();
    final routes = <String>[];
    session.router.routerDelegate.addListener(() {
      final uri = session.router.state.uri;
      if (uri.path.startsWith('/chat/')) routes.add(uri.toString());
    });
    await tester.pumpWidget(session.app);
    await tester.pumpAndSettle();
    expect(routes, isEmpty, reason: 'the saved chat must not beat the tap');
    final admission = session.container.read(
      notificationRouteAdmissionProvider,
    );
    BackgroundStreamingService.clearPendingNotificationTap();
    await admission.run(
      () => openNotificationChat(
        tester.element(find.text('Home')),
        const SearchNavigationTarget(conversationId: 99, messageId: 7),
      ),
    );
    await tester.pumpAndSettle();
    expect(routes, ['/chat/99?message=7']);
    await session.close(tester);
  });

  for (final tapped in [false, true]) {
    testWidgets('startup inspection precedes restoration, tapped=$tapped', (
      tester,
    ) async {
      await saveChat(tester);
      final session = _Session();
      final admission = session.container.read(
        notificationRouteAdmissionProvider,
      );
      admission.beginStartup();
      final routes = <String>[];
      session.router.routerDelegate.addListener(() {
        if (session.router.state.uri.path.startsWith('/chat/')) {
          routes.add(session.router.state.uri.toString());
        }
      });
      await tester.pumpWidget(session.app);
      await tester.pumpAndSettle();
      expect(routes, isEmpty);
      if (tapped) {
        await admission.run(
          () => openNotificationChat(
            tester.element(find.text('Home')),
            const SearchNavigationTarget(conversationId: 99, messageId: 7),
          ),
        );
      }
      admission.completeStartup();
      await tester.pumpAndSettle();
      expect(routes, [tapped ? '/chat/99?message=7' : '/chat/42']);
      await session.close(tester);
    });
  }

  testWidgets('pushed chat survives a background low-memory kill', (
    tester,
  ) async {
    await saveChat(tester, push: true);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getStringList(BackgroundChatStore.preferenceKey)?.first, '42');
    final session = _Session(
      exits: const MethodChannelProcessExitReasonSource(),
    );
    await tester.pumpWidget(session.app);
    await tester.pumpAndSettle();
    expect(find.text('Chat 42'), findsOneWidget);
    await session.close(tester);
  });

  for (final softDelete in [false, true]) {
    testWidgets('deleted chat falls home, softDelete=$softDelete', (
      tester,
    ) async {
      await saveChat(tester);
      final session = _Session();
      session.chat = softDelete
          ? session.chat!.copyWith(isDeleted: true)
          : null;
      await tester.pumpWidget(session.app);
      await tester.pumpAndSettle();
      expect(find.text('Home'), findsOneWidget);
      expect(find.text('Chat 42'), findsNothing);
      await session.close(tester);
    });
  }

  testWidgets('lock comes first, then the saved chat after unlock', (
    tester,
  ) async {
    await saveChat(tester, push: true);
    final session = _Session(locked: true);
    await tester.pumpWidget(session.app);
    await tester.pumpAndSettle();
    expect(find.text('Lock'), findsOneWidget);
    expect(session.router.routeInformationProvider.value.uri.path, '/');
    verifyNever(() => session.repository.getConversation(42));
    (session.container.read(appLockServiceProvider.notifier) as _Lock)
        .unlockForTest();
    await tester.pumpAndSettle();
    expect(find.text('Lock'), findsNothing);
    expect(find.text('Chat 42'), findsOneWidget);
    await session.close(tester);
  });

  testWidgets('launcher cold start without a background record stays Home', (
    tester,
  ) async {
    final session = _Session();
    await tester.pumpWidget(session.app);
    await tester.pumpAndSettle();
    expect(find.text('Home'), findsOneWidget);
    await session.close(tester);
  });

  testWidgets('backing out clears the saved chat', (tester) async {
    await saveChat(tester, backToHome: true);
    final session = _Session();
    await tester.pumpWidget(session.app);
    await tester.pumpAndSettle();
    expect(find.text('Home'), findsOneWidget);
    await session.close(tester);
  });

  for (final userId in ['account-a', 'account-b', null]) {
    testWidgets('saved chat stays with its partition, next=$userId', (
      tester,
    ) async {
      await saveChat(tester, userId: 'account-a');
      final session = _Session(userId: userId);
      await tester.pumpWidget(session.app);
      await tester.pumpAndSettle();
      expect(
        find.text(userId == 'account-a' ? 'Chat 42' : 'Home'),
        findsOneWidget,
      );
      if (userId != 'account-a') {
        verifyNever(() => session.repository.getConversation(42));
      }
      await session.close(tester);
    });
  }

  testWidgets('a launch deep link wins over saved state', (tester) async {
    await saveChat(tester, push: true);
    final session = _Session(initial: '/chat/99');
    await tester.pumpWidget(session.app);
    await tester.pumpAndSettle();
    expect(find.text('Chat 99'), findsOneWidget);
    await session.close(tester);
  });

  testWidgets('password recovery at Home wins over saved state', (
    tester,
  ) async {
    await saveChat(tester);
    final session = _Session(recovering: true);
    await tester.pumpWidget(session.app);
    await tester.pumpAndSettle();
    expect(find.text('Home'), findsOneWidget);
    verifyNever(() => session.repository.getConversation(42));
    await session.close(tester);
  });

  testWidgets('a notification while locked wins over saved state', (
    tester,
  ) async {
    await saveChat(tester, push: true);
    final session = _Session(locked: true);
    await tester.pumpWidget(session.app);
    await tester.pumpAndSettle();
    session.router.go('/chat/99');
    await tester.pumpAndSettle();
    (session.container.read(appLockServiceProvider.notifier) as _Lock)
        .unlockForTest();
    await tester.pumpAndSettle();
    expect(find.text('Chat 99'), findsOneWidget);
    await session.close(tester);
  });

  testWidgets('new navigation wins while the chat read is pending', (
    tester,
  ) async {
    await saveChat(tester);
    final session = _Session();
    final read = Completer<Conversation?>();
    when(
      () => session.repository.getConversation(42),
    ).thenAnswer((_) => read.future);
    await tester.pumpWidget(session.app);
    await tester.pumpAndSettle();
    session.router.go('/chat/99');
    read.complete(session.chat);
    await tester.pumpAndSettle();
    expect(find.text('Chat 99'), findsOneWidget);
    await session.close(tester);
  });

  testWidgets('partition change cancels a pending restore read', (
    tester,
  ) async {
    await saveChat(tester);
    final session = _Session();
    final read = Completer<Conversation?>();
    when(
      () => session.repository.getConversation(42),
    ).thenAnswer((_) => read.future);
    await tester.pumpWidget(session.app);
    await tester.pumpAndSettle();
    session.container
        .read(localDataIdentityProvider.notifier)
        .setForTesting(LocalDataIdentity.authenticated('other-account'));
    read.complete(session.chat);
    await tester.pumpAndSettle();
    expect(find.text('Home'), findsOneWidget);
    await session.close(tester);
  });

  testWidgets('a read error safely leaves Home', (tester) async {
    await saveChat(tester);
    final session = _Session();
    when(
      () => session.repository.getConversation(42),
    ).thenThrow(StateError('test read failure'));
    await tester.pumpWidget(session.app);
    await tester.pumpAndSettle();
    expect(find.text('Home'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await session.close(tester);
  });

  testWidgets('an unknown slow read leaves Home after the storage budget', (
    tester,
  ) async {
    await saveChat(tester);
    final session = _Session();
    final read = Completer<Conversation?>();
    when(
      () => session.repository.getConversation(42),
    ).thenAnswer((_) => read.future);
    await tester.pumpWidget(session.app);
    await tester.pumpAndSettle();
    await tester.pump(InteractionBudgets.storage);
    await tester.pumpAndSettle();
    expect(find.text('Home'), findsOneWidget);
    read.complete(session.chat);
    await tester.pumpAndSettle();
    expect(find.text('Home'), findsOneWidget);
    await session.close(tester);
  });

  testWidgets('a lock during the row read waits for a fresh unlock', (
    tester,
  ) async {
    await saveChat(tester);
    final session = _Session();
    final read = Completer<Conversation?>();
    when(
      () => session.repository.getConversation(42),
    ).thenAnswer((_) => read.future);
    await tester.pumpWidget(session.app);
    await tester.pumpAndSettle();
    final lock =
        session.container.read(appLockServiceProvider.notifier) as _Lock;
    lock.lockForTest();
    read.complete(session.chat);
    await tester.pumpAndSettle();
    expect(find.text('Lock'), findsOneWidget);
    expect(session.router.routeInformationProvider.value.uri.path, '/');
    lock.unlockForTest();
    await tester.pumpAndSettle();
    expect(find.text('Chat 42'), findsOneWidget);
    await session.close(tester);
  });
  for (final entry in const {
    'swipe away or force stop': 10,
    'user stopped': 11,
    'crash': 4,
    'native crash': 5,
    'ANR': 6,
    'permission change': 8,
    'package updated': 16,
  }.entries) {
    testWidgets(
      '${entry.key} cold launch stays Home with real numeric history',
      (tester) async {
        await saveChat(tester, push: true);
        mainExitReason = entry.value;
        final session = _Session();
        await tester.pumpWidget(session.app);
        await tester.pumpAndSettle();
        expect(find.text('Home'), findsOneWidget);
        await session.close(tester);
      },
    );
  }

  testWidgets('stale record stays Home', (tester) async {
    await saveChat(tester);
    final prefs = await SharedPreferences.getInstance();
    final record = prefs.getStringList(BackgroundChatStore.preferenceKey)!;
    record[2] = (DateTime.now().subtract(
      const Duration(hours: 13),
    )).millisecondsSinceEpoch.toString();
    await prefs.setStringList(BackgroundChatStore.preferenceKey, record);
    final session = _Session();
    await tester.pumpWidget(session.app);
    await tester.pumpAndSettle();
    expect(find.text('Home'), findsOneWidget);
    await session.close(tester);
  });

  for (final noSource in [false, true]) {
    testWidgets('missing exit reasons stay Home: noSource=$noSource', (
      tester,
    ) async {
      await saveChat(tester);
      final session = _Session(
        noSource: noSource,
        exits: _Exits()..supported = false,
      );
      await tester.pumpWidget(session.app);
      await tester.pumpAndSettle();
      expect(find.text('Home'), findsOneWidget);
      await session.close(tester);
    });
  }

  testWidgets('snapshot contains only chat, full namespace and time', (
    tester,
  ) async {
    await saveChat(
      tester,
      userId: 'account-a',
      location: '/chat/42?search=private',
    );
    final prefs = await SharedPreferences.getInstance();
    final fields = prefs.getStringList(BackgroundChatStore.preferenceKey)!;
    expect(fields, hasLength(3));
    expect(fields[0], '42');
    expect(fields[1], LocalDataIdentity.authenticated('account-a').namespace);
    expect(int.tryParse(fields[2]), isNotNull);
  });

  testWidgets('leaving for Settings clears the record', (tester) async {
    final session = _Session(initial: '/chat/42');
    await tester.pumpWidget(session.app);
    await tester.pumpAndSettle();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pumpAndSettle();
    session.router.go('/settings');
    await tester.pumpAndSettle();
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getStringList(BackgroundChatStore.preferenceKey), isNull);
    await session.close(tester);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
  });

  testWidgets('imperative screen above chat prevents a snapshot', (
    tester,
  ) async {
    final session = _Session(initial: '/chat/42');
    await tester.pumpWidget(session.app);
    await tester.pumpAndSettle();
    final context = tester.element(find.text('Chat 42'));
    unawaited(
      Navigator.of(context).push(
        MaterialPageRoute<void>(builder: (_) => const Text('Other screen')),
      ),
    );
    await tester.pumpAndSettle();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pumpAndSettle();
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getStringList(BackgroundChatStore.preferenceKey), isNull);
    await session.close(tester);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
  });

  testWidgets('pushed Settings blocks a snapshot; popping reveals the chat', (
    tester,
  ) async {
    final session = _Session();
    await tester.pumpWidget(session.app);
    await tester.pumpAndSettle();
    unawaited(session.router.push<void>('/chat/42'));
    await tester.pumpAndSettle();
    unawaited(session.router.push<void>('/settings'));
    await tester.pumpAndSettle();
    expect(session.router.routeInformationProvider.value.uri.path, '/');
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    await tester.pumpAndSettle();
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getStringList(BackgroundChatStore.preferenceKey), isNull);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    session.router.pop();
    await tester.pumpAndSettle();
    expect(find.text('Chat 42'), findsOneWidget);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    await tester.pumpAndSettle();
    expect(prefs.getStringList(BackgroundChatStore.preferenceKey)?.first, '42');
    await session.close(tester);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
  });

  testWidgets('sign out clears the background record', (tester) async {
    final session = _Session(userId: 'account-a', initial: '/chat/42');
    await tester.pumpWidget(session.app);
    await tester.pumpAndSettle();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    await tester.pumpAndSettle();
    session.container
        .read(localDataIdentityProvider.notifier)
        .setForTesting(const LocalDataIdentity.guest());
    await tester.pumpAndSettle();
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getStringList(BackgroundChatStore.preferenceKey), isNull);
    await session.close(tester);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
  });

  testWidgets('cold-start resume while exit read is pending still restores', (
    tester,
  ) async {
    await saveChat(tester);
    final pending = Completer<List<ProcessExitRecord>?>();
    final session = _Session(exits: _Exits()..pending = pending);
    await tester.pumpWidget(session.app);
    await tester.pumpAndSettle();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    pending.complete([
      ProcessExitRecord(
        reason: 'low_memory',
        importance: 'cached',
        status: 0,
        timestampMs: DateTime.now().millisecondsSinceEpoch,
        pssKb: 0,
      ),
    ]);
    await tester.pumpAndSettle();
    expect(find.text('Chat 42'), findsOneWidget);
    await session.close(tester);
  });
}
