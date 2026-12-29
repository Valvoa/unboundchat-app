// SPDX-License-Identifier: MIT
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'dart:async' show TimeoutException, unawaited;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/app.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/features/chat/presentation/hermes_send.dart';
import 'package:unboundchat/features/e2e/data/e2e_gateway_providers.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/navigation/app_router.dart';
import 'package:unboundchat/features/e2e/data/e2e_runtime_provider.dart';
import 'package:unboundchat/features/hermes/hermes_messenger_provider.dart';
import 'package:unboundchat/features/hermes/hermes_send_provider.dart';
import '../../unit/features/e2e/runtime_readiness_fixture.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_runtime.dart';
import 'package:unboundchat/services/hermes/hermes_relay_providers.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/security/app_lock_service.dart';

import '../../helpers/test_provider_overrides.dart';
import '../../unit/services/hermes/hermes_e2e_runtime_test.dart' as fixtures;

void main() {
  testWidgets('app root sends pending E2E text without opening a chat', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({'onboarding_completed': true});
    final f = (await tester.runAsync(fixtures.pendingAppStartupFixture))!;
    final setup = createTestOverrides();
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final router = GoRouter(
      routes: [
        GoRoute(
          path: '/',
          builder: (_, _) => const SizedBox(key: Key('sidebar')),
        ),
        GoRoute(path: '/settings', builder: (_, _) => const SizedBox()),
      ],
    );
    var locked = false;
    var resolved = true;
    final container = ProviderContainer(
      overrides: [
        for (final override in setup.overrides)
          if (override.origin != databaseProvider) override,
        databaseProvider.overrideWithValue(f.db),
        appRouterProvider.overrideWithValue(router),
        hermesRelaySessionProvider.overrideWith((_) async => null),
        hermesE2eRepositoryProvider.overrideWithValue(f.runtime.repository),
        e2ePushRegistrationProvider.overrideWithValue(null),
        hermesAndroidFcmBridgeProvider.overrideWithValue(null),
        hermesE2eMailboxConnectorProvider.overrideWithValue(
          ({
            required url,
            required binding,
            required endpoint,
            required sign,
            required epoch,
            required routing,
            pairId,
            now,
          }) async => f.mailbox,
        ),
        isAppLockResolvedProvider.overrideWith((_) => resolved),
        isAppLockedProvider.overrideWith((_) => locked),
      ],
    );
    HermesE2eRuntime? runtime;
    try {
      container
          .read(localDataPartitionAccessProvider.notifier)
          .setAccess(LocalDataPartitionAccess.switching);
      await tester.pumpWidget(
        UncontrolledProviderScope(container: container, child: const ChatApp()),
      );
      await tester.pump();
      expect(container.exists(hermesE2eRuntimeProvider), isFalse);
      resolved = false;
      container.invalidate(isAppLockResolvedProvider);
      container
          .read(localDataPartitionAccessProvider.notifier)
          .setAccess(LocalDataPartitionAccess.ready);
      await tester.pump();
      expect(container.exists(hermesE2eRuntimeProvider), isFalse);
      locked = true;
      container.invalidate(isAppLockedProvider);
      resolved = true;
      container.invalidate(isAppLockResolvedProvider);
      await tester.pump();
      expect(container.exists(hermesE2eRuntimeProvider), isFalse);
      locked = false;
      container.invalidate(isAppLockedProvider);
      for (var i = 0; i < 150; i++) {
        await tester.pump(const Duration(milliseconds: 10));
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        if (container.exists(hermesE2eRuntimeProvider) &&
            container.read(hermesE2eRuntimeProvider).hasValue) {
          break;
        }
      }
      expect(container.exists(hermesE2eRuntimeProvider), isTrue);
      runtime = container.read(hermesE2eRuntimeProvider).requireValue;
      final items = await tester.runAsync(
        () => f.db.select(f.db.hermesOutboxItems).get(),
      );
      expect(items, isEmpty);
      expect(find.byKey(const Key('sidebar')), findsOneWidget);
      expect(logs.join(), contains('event=api.hermes_startup.started'));
      expect(logs.join(), contains('event=api.hermes_startup.ok'));
      expect(logs.join(), contains('outboxSettlement=settled_active'));
      expect(logs.join(), isNot(contains('private-startup-canary')));
      router.go('/settings');
      await tester.pump();
      expect(
        container.read(hermesE2eRuntimeProvider).requireValue,
        same(runtime),
      );
      expect(
        logs.where((line) => line.contains('event=api.hermes_startup.started')),
        hasLength(1),
      );
      expect(tester.takeException(), isNull);
    } finally {
      await tester.pumpWidget(const SizedBox());
      container.dispose();
      // Disposal starts reader cancellation in fake time. Keep pumping it while
      // real async completions arrive; runAsync alone cannot drain that queue.
      final closing = runtime?.close();
      var closed = closing == null;
      unawaited(closing?.then((_) => closed = true));
      for (var i = 0; i < 100 && !closed; i++) {
        await tester.runAsync(() => Future<void>.delayed(Duration.zero));
        await tester.pump();
      }
      expect(closed, isTrue, reason: 'runtime cleanup must finish');
      await closing;
      await tester.runAsync(() async {
        await f.runtime.repository.settleIconAssignments();
        await f.db.close();
        await setup.db.close();
      });
      router.dispose();
    }
  });
  testWidgets(
    'Guest sign-in route failure recovers paired and new chat sends without restart',
    (tester) async {
      await tester.runAsync(() async {
        SharedPreferences.setMockInitialValues({});
        final f = await RuntimeReadinessFixture.create();
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        try {
          await f.signInWithFailedStartup();
          expect(logs.join(), contains('event=api.hermes_startup.failed'));
          await f.recoverRoute();
          final repository = f.runtime!.repository;
          final paired = (await repository.findLatestE2eConversationId(
            'gw-vector',
          ))!;
          Future<void> send(int id, String text) async {
            final owner = await prepareHermesSend(
              f.container,
              id,
              callerIsCurrent: () => true,
              recordRecent: false,
            );
            await owner.queue(
              () => repository.queueText(conversationId: id, text: text),
            );
            await f.runtime!.tick();
            expect(await f.db.select(f.db.hermesOutboxItems).get(), isEmpty);
          }

          await send(paired, 'paired chat');
          final draft = await repository.createConversationDraft('gw-vector');
          await send(draft.value!.localConversationId, 'new chat first');
          await send(draft.value!.localConversationId, 'new chat second');
          expect(
            await f.container.read(hermesE2eRuntimeProvider.future),
            same(f.runtime),
          );
          expect(f.connections, 1);
          expect(logs.join(), contains('event=api.hermes_startup.ok'));
        } finally {
          AppLogger.instance.clearSessionSink();
          await f.close();
        }
      });
    },
  );
  testWidgets(
    'send admission logs original runtime cause and preserves its typed code',
    (tester) async {
      late BuildContext context;
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (value) {
              context = value;
              return const SizedBox();
            },
          ),
        ),
      );
      await tester.pump();
      await tester.runAsync(() async {
        SharedPreferences.setMockInitialValues({});
        final f = await RuntimeReadinessFixture.create();
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        try {
          await f.signInWithFailedStartup();
          await f.recoverRoute();
          final conversation = (await f.runtime!.repository
              .findLatestE2eConversationId('gw-vector'))!;
          f.routeReadFails = true;
          f.container.invalidate(hermesE2eGatewaysProvider);
          await expectLater(
            f.container.read(hermesE2eRuntimeProvider.future),
            throwsA(isA<HermesRuntimeNotReadyException>()),
          );
          await expectLater(
            admitHermesSend(
              context,
              f.container,
              conversation,
              callerIsCurrent: () => true,
              showFailureFeedback: false,
              throwOnFailure: true,
            ),
            throwsA(isA<HermesRuntimeNotReadyException>()),
          );
          final line = logs.lastWhere(
            (line) => line.contains('event=chat.hermes_send.blocked'),
          );
          expect(line, contains('stage=runtime_not_ready'));
          expect(line, contains('errorRuntimeType=StateError'));
          expect(line, contains('errorCode=hermes_runtime_not_ready'));
          expect(line, isNot(contains('private-route-read')));
          expect(line, isNot(contains('unknown_chat')));
        } finally {
          AppLogger.instance.clearSessionSink();
          await f.close();
        }
      });
      await tester.pumpWidget(const SizedBox());
    },
  );
  test('first readiness access during switching recovers on ready', () async {
    SharedPreferences.setMockInitialValues({});
    final f = await RuntimeReadinessFixture.create();
    addTearDown(f.close);
    f.container
        .read(localDataPartitionAccessProvider.notifier)
        .setAccess(LocalDataPartitionAccess.switching);
    await expectLater(
      f.container.read(hermesE2eRuntimeProvider.future),
      throwsA(isA<HermesRuntimeNotReadyException>()),
    );
    f.container
        .read(localDataPartitionAccessProvider.notifier)
        .setAccess(LocalDataPartitionAccess.ready);
    f.runtime = await f.container.read(hermesE2eRuntimeProvider.future);
    expect(f.connections, 0);
    expect(f.container.read(hermesE2eRuntimeOwnerProvider), same(f.runtime));
  });
  for (final timedOut in [false, true]) {
    test('startup logs ${timedOut ? 'timeout' : 'failure'} without escaping '
        'to the app', () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final error = timedOut
          ? TimeoutException('private-startup-error-canary')
          : const FormatException('private-startup-error-canary');
      final container = ProviderContainer(
        retry: (_, _) => null,
        overrides: [
          isAppLockResolvedProvider.overrideWithValue(true),
          isAppLockedProvider.overrideWithValue(false),
          hermesE2eRuntimeProvider.overrideWith((_) async => throw error),
        ],
      );
      addTearDown(container.dispose);
      container.listen(hermesE2eStartupProvider, (_, _) {});
      await expectLater(
        container.read(hermesE2eRuntimeProvider.future),
        throwsA(same(error)),
      );
      await Future<void>.delayed(Duration.zero);
      expect(
        logs.join(),
        contains(
          'event=api.hermes_startup.'
          '${timedOut ? 'timed_out' : 'failed'}',
        ),
      );
      expect(logs.join(), contains('errorRuntimeType='));
      expect(logs.join(), contains('errorCode=async_read_failed'));
      expect(logs.join(), contains('elapsedMs='));
      expect(logs.join(), isNot(contains('private-startup-error-canary')));
    });
  }
  test('startup readiness wrapper preserves timeout outcome', () async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final error = HermesRuntimeNotReadyException(
      TimeoutException('private-wrapped-timeout-canary'),
    );
    final container = ProviderContainer(
      retry: (_, _) => null,
      overrides: [
        isAppLockResolvedProvider.overrideWithValue(true),
        isAppLockedProvider.overrideWithValue(false),
        hermesE2eRuntimeProvider.overrideWith((_) async => throw error),
      ],
    );
    addTearDown(container.dispose);
    container.listen(hermesE2eStartupProvider, (_, _) {});
    await expectLater(
      container.read(hermesE2eRuntimeProvider.future),
      throwsA(same(error)),
    );
    await Future<void>.delayed(Duration.zero);
    expect(logs.join(), contains('event=api.hermes_startup.timed_out'));
    expect(logs.join(), contains('errorCode=hermes_runtime_not_ready'));
    expect(logs.join(), contains('errorRuntimeType=TimeoutException'));
    expect(logs.join(), isNot(contains('private-wrapped-timeout-canary')));
  });
}
