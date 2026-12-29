// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/widgets.dart' show AppLifecycleState;
import 'package:flutter/services.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/services/app_lifecycle_service.dart';
import 'package:unboundchat/services/background/background_streaming_service.dart';
import 'package:unboundchat/services/background/streaming_notification_task_handler.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/local_data/startup_wait_controller.dart';

class _MockAppLifecycleService extends Mock implements AppLifecycleService {}

class _FakeForegroundTaskClient implements ForegroundStreamingTaskClient {
  Future<bool> Function()? teardown;
  @override
  void setEngineTeardownHandler(Future<bool> Function() handler) {
    teardown = handler;
  }

  bool running = false;
  @override
  Future<bool> get isRunning => Future.value(running);
  bool engineOwned = false;
  Object? releaseOwnerError;
  @override
  Future<void> setEngineOwner(bool active) async {
    if (!active && releaseOwnerError != null) throw releaseOwnerError!;
    engineOwned = active;
  }

  Object? startError;
  Object? updateError;
  Object? stopError;
  int startCalls = 0;
  int updateCalls = 0;
  int stopCalls = 0;
  String? lastText;
  String? lastCancellationKey;

  @override
  Future<void> start({
    required String notificationTitle,
    required String notificationText,
    String? cancellationKey,
  }) async {
    startCalls++;
    lastText = notificationText;
    lastCancellationKey = cancellationKey;
    if (running) throw ServiceAlreadyStartedException();
    final error = startError;
    if (error != null) throw error;
    running = true;
  }

  @override
  Future<void> update({
    required String notificationTitle,
    required String notificationText,
    String? cancellationKey,
  }) async {
    updateCalls++;
    lastText = notificationText;
    lastCancellationKey = cancellationKey;
    final error = updateError;
    if (error != null) throw error;
  }

  @override
  Future<void> stop() async {
    stopCalls++;
    final error = stopError;
    if (error != null) throw error;
    running = false;
  }
}

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  setUp(
    () => binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed),
  );

  test(
    'headless independent services finish before an Activity returns',
    () async {
      binding.handleAppLifecycleStateChanged(AppLifecycleState.detached);
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      var permissionCalls = 0;
      final service = BackgroundStreamingService(
        lifecycle: _MockAppLifecycleService(),
        foregroundTaskClient: _FakeForegroundTaskClient(),
        isAndroid: true,
        notificationInitializer: () async {},
        notificationPermissionResolver: () async {
          permissionCalls++;
          if (binding.lifecycleState != AppLifecycleState.resumed) {
            throw PlatformException(code: 'no_activity');
          }
          return true;
        },
      );
      final startup = StartupWaitController();
      var ready = false;
      final boot = startup
          .wait('independent_services', service.initialize)
          .then((_) => ready = true);
      addTearDown(() async {
        binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        startup.retry();
        await boot;
        startup.dispose();
        await service.dispose();
      });
      await pumpEventQueue();
      expect(
        ready,
        isTrue,
        reason: 'the worker must install its drain handler',
      );
      expect(startup.state, StartupWaitState.waiting);
      expect(permissionCalls, 0);
      expect(logs.join(), contains('state=deferred_until_resumed'));
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await pumpEventQueue();
      expect(permissionCalls, 1);
      expect(
        logs.join(),
        contains('ui.notification_permission.observed state=granted'),
      );
      expect(logs.join(), isNot(contains('performance.startup_step.failed')));
    },
  );

  test(
    'permission detach race logs and retries once on the next resume',
    () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final reply = Completer<bool?>();
      var permissionCalls = 0;
      final service = BackgroundStreamingService(
        lifecycle: _MockAppLifecycleService(),
        foregroundTaskClient: _FakeForegroundTaskClient(),
        isAndroid: true,
        notificationInitializer: () async {},
        notificationPermissionResolver: () {
          permissionCalls++;
          return permissionCalls == 1 ? reply.future : Future.value(true);
        },
      );
      addTearDown(service.dispose);
      final boot = service.initialize();
      await pumpEventQueue();
      binding.handleAppLifecycleStateChanged(AppLifecycleState.detached);
      reply.completeError(PlatformException(code: 'PRIVATE_NATIVE_MESSAGE'));
      await boot;
      expect(logs.join(), contains('ui.notification_permission.degraded'));
      expect(
        logs.join(),
        contains('errorCode=notification_permission_unavailable'),
      );
      expect(logs.join(), contains('errorRuntimeType=ApplicationError'));
      expect(logs.join(), isNot(contains('PRIVATE_NATIVE_MESSAGE')));
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await pumpEventQueue();
      expect(permissionCalls, 2);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await pumpEventQueue();
      expect(permissionCalls, 2);
    },
  );

  test('permission timeout stays unknown and does not fail startup', () async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final service = BackgroundStreamingService(
      lifecycle: _MockAppLifecycleService(),
      foregroundTaskClient: _FakeForegroundTaskClient(),
      isAndroid: true,
      notificationInitializer: () async {},
      notificationPermissionResolver: () async =>
          throw TimeoutException('private'),
    );
    addTearDown(service.dispose);
    await service.initialize();
    expect(logs.join(), contains('ui.notification_permission.timed_out'));
    expect(
      logs.join(),
      contains('errorCode=notification_permission_unavailable'),
    );
    expect(logs.join(), contains('errorRuntimeType=TimeoutException'));
    expect(logs.join(), isNot(contains('ui.notification_permission.degraded')));
    expect(logs.join(), isNot(contains('private')));
  });

  test(
    'resumes join a pending permission request and disposal removes its observer',
    () async {
      final reply = Completer<bool?>();
      var calls = 0;
      final service = BackgroundStreamingService(
        lifecycle: _MockAppLifecycleService(),
        foregroundTaskClient: _FakeForegroundTaskClient(),
        isAndroid: true,
        notificationInitializer: () async {},
        notificationPermissionResolver: () {
          calls++;
          return reply.future;
        },
      );
      final boot = service.initialize();
      await pumpEventQueue();
      binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await pumpEventQueue();
      expect(calls, 1);
      await service.dispose();
      reply.complete(true);
      await boot;
      binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await pumpEventQueue();
      expect(calls, 1);
    },
  );

  for (final granted in [true, false]) {
    test('iOS permission requires Send and resolves once ($granted)', () async {
      var requests = 0;
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final service = BackgroundStreamingService(
        lifecycle: _MockAppLifecycleService(),
        isAndroid: false,
        isIOS: true,
        notificationInitializer: () async {},
        notificationPermissionResolver: () async {
          requests++;
          return granted;
        },
      );
      addTearDown(service.dispose);
      await service.initialize();
      expect(requests, 0);
      final automatic = await service.acquireStreamingLease(key: 'agent:1');
      expect(requests, 0);
      await automatic.release();
      for (var i = 0; i < 2; i++) {
        final lease = await service.acquireStreamingLease(
          key: 'chat:$i',
          userInitiated: true,
        );
        await lease.release();
      }
      expect(requests, 1);
      expect(logs.join(), contains('state=${granted ? 'granted' : 'denied'}'));
      if (!granted) {
        expect(logs.join(), contains('ui.notification_permission.blocked'));
      }
    });
  }

  test('iOS permission failure logs and retries on the next Send', () async {
    var requests = 0;
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final service = BackgroundStreamingService(
      lifecycle: _MockAppLifecycleService(),
      isAndroid: false,
      isIOS: true,
      notificationInitializer: () async {},
      notificationPermissionResolver: () async {
        if (++requests == 1) throw PlatformException(code: 'unavailable');
        return true;
      },
    );
    addTearDown(service.dispose);
    for (var i = 0; i < 2; i++) {
      final lease = await service.acquireStreamingLease(
        key: 'chat:$i',
        userInitiated: true,
      );
      await lease.release();
    }
    expect(requests, 2);
    expect(logs.join(), contains('ui.notification_permission.degraded'));
    expect(
      logs.join(),
      contains('errorCode=notification_permission_unavailable'),
    );
  });

  test('Cancel targets its lease and ignores released actions', () async {
    final foreground = _FakeForegroundTaskClient();
    final service = BackgroundStreamingService(
      lifecycle: _MockAppLifecycleService(),
      foregroundTaskClient: foreground,
      isAndroid: true,
    );
    addTearDown(service.dispose);
    var firstCancelled = 0;
    var secondCancelled = 0;
    final first = await service.acquireStreamingLease(
      key: 'chat:1:10',
      onCancel: () async {
        firstCancelled++;
      },
    );
    final firstAction = service.notificationCancellationAction!;
    final second = await service.acquireStreamingLease(
      key: 'chat:2:20',
      onCancel: () async {
        secondCancelled++;
      },
    );
    final secondAction = service.notificationCancellationAction!;
    expect('cancel:${foreground.lastCancellationKey}', secondAction);
    StreamingNotificationTaskHandler().onNotificationButtonPressed(firstAction);
    await pumpEventQueue();
    expect(firstCancelled, 1);
    expect(secondCancelled, 0);
    await first.release();
    await service.handleNotificationAction(firstAction);
    await service.handleNotificationAction('unknown');
    expect(firstCancelled, 1);
    final replacement = await service.acquireStreamingLease(
      key: 'chat:1:10',
      onCancel: () async {
        firstCancelled++;
      },
    );
    await service.handleNotificationAction(firstAction);
    expect(firstCancelled, 1);
    await replacement.release();
    await service.handleNotificationAction(secondAction);
    expect(secondCancelled, 1);
    await second.release();
  });

  test('Cancel failure has a diagnostic owner', () async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final service = BackgroundStreamingService(
      lifecycle: _MockAppLifecycleService(),
      isAndroid: false,
    );
    final lease = await service.acquireStreamingLease(
      key: 'chat:1:10',
      onCancel: () async => throw StateError('private'),
    );
    await service.handleNotificationAction(
      service.notificationCancellationAction!,
    );
    expect(logs.join(), contains('ui.foreground_streaming_service.failed'));
    expect(logs.join(), contains('action=notification_cancel'));
    expect(logs.join(), contains('errorCode=operation_invalid_state'));
    await lease.release();
    await service.dispose();
  });

  test('previous engine service is reconciled before two sends', () async {
    final foreground = _FakeForegroundTaskClient()..running = true;
    final service = BackgroundStreamingService(
      lifecycle: _MockAppLifecycleService(),
      foregroundTaskClient: foreground,
      isAndroid: true,
    );
    for (var send = 0; send < 2; send++) {
      final lease = await service.acquireStreamingLease(key: 'agent:$send');
      expect(service.isStreaming, isTrue);
      expect(foreground.running, isTrue);
      await lease.release();
      expect(service.isStreaming, isFalse);
      expect(foreground.running, isFalse);
    }
    expect(foreground.startCalls, 2);
    expect(foreground.stopCalls, 3);
  });

  test('approval wait uses translated text and keeps its lease', () async {
    final foreground = _FakeForegroundTaskClient();
    final service = BackgroundStreamingService(
      lifecycle: _MockAppLifecycleService(),
      foregroundTaskClient: foreground,
      isAndroid: true,
      waitingForApproval: () => 'Ждем вашего подтверждения',
    );
    final lease = await service.acquireStreamingLease(
      key: 'agent:1',
      modelName: 'Test model',
    );
    await lease.setWaitingForApproval(true);
    expect(foreground.lastText, 'Ждем вашего подтверждения');
    expect(foreground.running, isTrue);
    expect(foreground.engineOwned, isTrue);
    await lease.setWaitingForApproval(false);
    expect(foreground.lastText, contains('Test model'));
    await lease.release();
    expect(foreground.engineOwned, isFalse);
  });

  test('running peer wins over waiting notification', () async {
    final foreground = _FakeForegroundTaskClient();
    final service = BackgroundStreamingService(
      lifecycle: _MockAppLifecycleService(),
      foregroundTaskClient: foreground,
      isAndroid: true,
      waitingForApproval: () => 'Waiting',
    );
    final first = await service.acquireStreamingLease(key: 'agent:1');
    final peer = await service.acquireStreamingLease(
      key: 'agent:2',
      modelName: 'Working model',
    );
    await first.setWaitingForApproval(true);
    expect(foreground.lastText, contains('Working model'));
    await peer.release();
    expect(foreground.lastText, 'Waiting');
    await first.release();
  });

  test('dispose stops native work and rejects new leases', () async {
    final foreground = _FakeForegroundTaskClient();
    final service = BackgroundStreamingService(
      lifecycle: _MockAppLifecycleService(),
      foregroundTaskClient: foreground,
      isAndroid: true,
    );
    final first = await service.acquireStreamingLease(key: 'agent:1');
    await service.acquireStreamingLease(key: 'agent:2');
    await service.dispose();
    expect(service.isStreaming, isFalse);
    expect(foreground.running, isFalse);
    expect(foreground.engineOwned, isFalse);
    expect(foreground.stopCalls, 1);
    await first.release();
    expect(foreground.stopCalls, 1);
    await expectLater(
      service.acquireStreamingLease(key: 'agent:3'),
      throwsStateError,
    );
  });

  test('duplicate native start records a stable failure reason', () async {
    final foreground = _FakeForegroundTaskClient()
      ..startError = ServiceAlreadyStartedException();
    final lines = <String>[];
    AppLogger.instance.installSessionSink(lines.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final service = BackgroundStreamingService(
      lifecycle: _MockAppLifecycleService(),
      foregroundTaskClient: foreground,
      isAndroid: true,
    );
    await expectLater(
      service.acquireStreamingLease(key: 'agent:1'),
      throwsA(isA<ServiceAlreadyStartedException>()),
    );
    expect(service.isStreaming, isFalse);
    expect(foreground.engineOwned, isFalse);
    expect(
      lines,
      contains(
        allOf(
          contains('event=ui.foreground_streaming_service.failed'),
          contains('reason=already_started'),
          contains('errorCode=operation_invalid_state'),
        ),
      ),
    );
  });

  test('Android background start refusal records a platform failure', () async {
    final error = PlatformException(
      code: 'ForegroundServiceStartNotAllowedException',
    );
    final foreground = _FakeForegroundTaskClient()..startError = error;
    final lines = <String>[];
    AppLogger.instance.installSessionSink(lines.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final service = BackgroundStreamingService(
      lifecycle: _MockAppLifecycleService(),
      foregroundTaskClient: foreground,
      isAndroid: true,
    );
    addTearDown(service.dispose);

    await expectLater(
      service.acquireStreamingLease(key: 'agent:1'),
      throwsA(same(error)),
    );

    expect(
      lines,
      contains(
        allOf(
          contains('event=ui.foreground_streaming_service.failed'),
          contains('action=start'),
          contains('reason=platform_rejected'),
          contains('errorCode=platform_call_failed'),
          isNot(contains('errorCode=unknown_ui')),
        ),
      ),
    );
  });

  test('missing native channel on start records a plugin failure', () async {
    final error = MissingPluginException();
    final foreground = _FakeForegroundTaskClient()..startError = error;
    final lines = <String>[];
    AppLogger.instance.installSessionSink(lines.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final service = BackgroundStreamingService(
      lifecycle: _MockAppLifecycleService(),
      foregroundTaskClient: foreground,
      isAndroid: true,
    );
    addTearDown(service.dispose);

    await expectLater(
      service.acquireStreamingLease(key: 'agent:1'),
      throwsA(same(error)),
    );

    expect(
      lines,
      contains(
        allOf(
          contains('event=ui.foreground_streaming_service.failed'),
          contains('action=start'),
          contains('reason=engine_channel_unavailable'),
          contains('errorCode=platform_plugin_missing'),
        ),
      ),
    );
  });

  test('teardown waits for a detached host and no lease', () async {
    final lifecycle = _MockAppLifecycleService();
    when(() => lifecycle.isInForeground).thenReturn(false);
    final foreground = _FakeForegroundTaskClient();
    final service = BackgroundStreamingService(
      lifecycle: lifecycle,
      foregroundTaskClient: foreground,
      isAndroid: true,
    );
    final lease = await service.acquireStreamingLease(key: 'agent:1');
    expect(await foreground.teardown!(), isFalse);
    await lease.release();
    when(() => lifecycle.isInForeground).thenReturn(true);
    expect(await foreground.teardown!(), isFalse);
    verifyNever(() => lifecycle.prepareEngineDestroy());
    when(() => lifecycle.isInForeground).thenReturn(false);
    // The first ask only fences; the holder asks again after its interval.
    when(() => lifecycle.prepareEngineDestroy()).thenReturn(false);
    expect(await foreground.teardown!(), isFalse);
    when(() => lifecycle.prepareEngineDestroy()).thenReturn(true);
    expect(await foreground.teardown!(), isTrue);
    verify(() => lifecycle.prepareEngineDestroy()).called(2);
    verifyNever(
      () => lifecycle.didChangeAppLifecycleState(AppLifecycleState.detached),
    );
  });

  test('a lease admitted after a retirement fence keeps the engine', () async {
    final lifecycle = _MockAppLifecycleService();
    when(() => lifecycle.isInForeground).thenReturn(false);
    when(() => lifecycle.prepareEngineDestroy()).thenReturn(false);
    final foreground = _FakeForegroundTaskClient();
    final service = BackgroundStreamingService(
      lifecycle: lifecycle,
      foregroundTaskClient: foreground,
      isAndroid: true,
    );
    expect(await foreground.teardown!(), isFalse);
    verifyNever(() => lifecycle.cancelEngineRetirement());
    final lease = await service.acquireStreamingLease(key: 'agent:1');
    // File owners must admit work again before the run touches any file.
    verify(() => lifecycle.cancelEngineRetirement()).called(1);
    expect(foreground.engineOwned, isTrue);
    expect(await foreground.teardown!(), isFalse);
    verify(() => lifecycle.prepareEngineDestroy()).called(1);
    await lease.release();
  });

  test('startup stops an orphan before any lease is requested', () async {
    final foreground = _FakeForegroundTaskClient()
      ..running = true
      ..engineOwned = true;
    final service = BackgroundStreamingService(
      lifecycle: _MockAppLifecycleService(),
      foregroundTaskClient: foreground,
      isAndroid: true,
      notificationInitializer: () async {},
      notificationPermissionResolver: () async => true,
    );
    await service.initialize();
    expect(foreground.running, isFalse);
    expect(foreground.engineOwned, isFalse);
    expect(foreground.startCalls, 0);
    final lease = await service.acquireStreamingLease(key: 'agent:1');
    await lease.release();
    expect(foreground.stopCalls, 2);
  });

  test(
    'unowned legacy reminder taps never enter chat or task routing',
    () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      BackgroundStreamingService.clearPendingNotificationTap();
      final payloads = <String?>[];
      final subscription = BackgroundStreamingService.notificationTapPayloads
          .listen(payloads.add);
      addTearDown(subscription.cancel);
      for (final payload in ['chat:42', 'task:7']) {
        BackgroundStreamingService.handleNotificationPayload(
          payload,
          notificationId: 0x50000001,
        );
      }
      BackgroundStreamingService.replayPendingNotificationTap();
      expect(payloads, isEmpty);
      expect(
        logs.any((line) => line.contains('agent.reminder_ownership.blocked')),
        isTrue,
      );
      BackgroundStreamingService.handleNotificationPayload(
        'chat:42',
        notificationId: 42,
      );
      expect(payloads, ['chat:42']);
    },
  );

  test('identity change drops a pending cold tap before replay', () {
    final container = ProviderContainer(
      overrides: [
        appLifecycleServiceProvider.overrideWithValue(
          _MockAppLifecycleService(),
        ),
      ],
    );
    addTearDown(container.dispose);
    container.read(backgroundStreamingServiceProvider);
    BackgroundStreamingService.handleNotificationPayload('chat:42:7');
    container
        .read(localDataIdentityProvider.notifier)
        .setForTesting(LocalDataIdentity.authenticated('other-account'));
    final payloads = <String?>[];
    final subscription = BackgroundStreamingService.notificationTapPayloads
        .listen(payloads.add);
    addTearDown(subscription.cancel);
    BackgroundStreamingService.replayPendingNotificationTap();
    expect(payloads, isEmpty);
  });

  test(
    'denied notification permission is blocked once at resolution',
    () async {
      final logLines = <String>[];
      AppLogger.instance.installSessionSink(logLines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final service = BackgroundStreamingService(
        lifecycle: _MockAppLifecycleService(),
        isAndroid: true,
        notificationInitializer: () async {},
        notificationPermissionResolver: () async => false,
        foregroundTaskClient: _FakeForegroundTaskClient(),
      );

      await service.initialize();
      await service.initialize();

      expect(
        logLines.where(
          (line) => line.contains('event=ui.notification_permission.observed'),
        ),
        hasLength(1),
      );
      expect(
        logLines.where(
          (line) => line.contains('event=ui.notification_permission.blocked'),
        ),
        hasLength(1),
      );
      expect(
        logLines,
        contains(
          allOf(
            contains('event=ui.notification_permission.blocked'),
            contains('state=denied'),
          ),
        ),
      );
    },
  );

  test('failed foreground start does not hand out a streaming lease', () async {
    final foreground = _FakeForegroundTaskClient()
      ..startError = StateError('start denied');
    final service = BackgroundStreamingService(
      lifecycle: _MockAppLifecycleService(),
      foregroundTaskClient: foreground,
      isAndroid: true,
    );

    await expectLater(
      service.acquireStreamingLease(key: 'chat:1'),
      throwsA(isA<StateError>()),
    );

    expect(foreground.startCalls, 1);
    expect(service.isStreaming, isFalse);
  });

  test('failed foreground stop retains a retryable lease', () async {
    final foreground = _FakeForegroundTaskClient();
    final service = BackgroundStreamingService(
      lifecycle: _MockAppLifecycleService(),
      foregroundTaskClient: foreground,
      isAndroid: true,
    );
    final lease = await service.acquireStreamingLease(key: 'chat:1');
    foreground.stopError = StateError('stop denied');

    await expectLater(lease.release(), throwsA(isA<StateError>()));
    expect(service.isStreaming, isTrue);

    foreground.stopError = null;
    await lease.release();
    expect(service.isStreaming, isFalse);
    expect(foreground.stopCalls, 2);
  });

  test('failed engine release retains retryable ownership', () async {
    final foreground = _FakeForegroundTaskClient();
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final service = BackgroundStreamingService(
      lifecycle: _MockAppLifecycleService(),
      foregroundTaskClient: foreground,
      isAndroid: true,
    );
    final lease = await service.acquireStreamingLease(key: 'chat:1');
    foreground.releaseOwnerError = PlatformException(code: 'release_denied');
    await expectLater(lease.release(), throwsA(isA<PlatformException>()));
    expect(service.ownsEngine, isTrue);
    foreground.releaseOwnerError = null;
    await lease.release();
    expect(foreground.engineOwned, isFalse);
    expect(service.ownsEngine, isFalse);
    expect(foreground.stopCalls, 1);
    expect(logs.join(), contains('action=release_owner'));
    // A native refusal under the guarded action's generic fallback keeps a
    // stable platform class instead of the unclassified bounded code.
    expect(logs.join(), contains('errorCode=platform_call_failed'));
  });

  test('failed foreground update does not register another lease', () async {
    final foreground = _FakeForegroundTaskClient();
    final service = BackgroundStreamingService(
      lifecycle: _MockAppLifecycleService(),
      foregroundTaskClient: foreground,
      isAndroid: true,
    );
    final first = await service.acquireStreamingLease(key: 'chat:1');
    foreground.updateError = StateError('update denied');

    await expectLater(
      service.acquireStreamingLease(key: 'agent:1'),
      throwsA(isA<StateError>()),
    );
    expect(service.isStreaming, isTrue);
    expect(foreground.updateCalls, 1);

    foreground.updateError = null;
    await first.release();
    expect(service.isStreaming, isFalse);
  });

  test('failed progress update is propagated to the caller', () async {
    final foreground = _FakeForegroundTaskClient();
    final lines = <String>[];
    AppLogger.instance.installSessionSink(lines.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final service = BackgroundStreamingService(
      lifecycle: _MockAppLifecycleService(),
      foregroundTaskClient: foreground,
      isAndroid: true,
    );
    addTearDown(service.dispose);
    final lease = await service.acquireStreamingLease(key: 'chat:1');
    final error = ServiceNotStartedException();
    foreground.updateError = error;

    await expectLater(
      service.updateStreamingProgress(text: 'progress'),
      throwsA(same(error)),
    );
    expect(
      lines,
      contains(
        allOf(
          contains('event=ui.foreground_streaming_service.failed'),
          contains('action=update'),
          contains('reason=not_started'),
          contains('errorCode=operation_invalid_state'),
        ),
      ),
    );

    foreground.updateError = null;
    await lease.release();
  });
}
