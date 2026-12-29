// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';
import 'dart:ui' show IsolateNameServer;

import 'package:flutter/services.dart';

import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/home_shell_notification_initialization.dart';
import 'package:unboundchat/services/agent/agent_run_notification_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

class _Notifications extends Mock implements FlutterLocalNotificationsPlugin {
  final ready = Completer<bool?>();
  int launchReads = 0;
  int initializations = 0;
  int shows = 0;
  Object? launchError;

  /// Errors returned by the next initializations, before [ready] is used.
  final failures = <Object>[];
  NotificationAppLaunchDetails launch = const NotificationAppLaunchDetails(
    false,
  );

  @override
  Future<bool?> initialize({
    required InitializationSettings settings,
    DidReceiveNotificationResponseCallback? onDidReceiveNotificationResponse,
    DidReceiveBackgroundNotificationResponseCallback?
    onDidReceiveBackgroundNotificationResponse,
  }) {
    initializations++;
    if (failures.isNotEmpty) return Future.error(failures.removeAt(0));
    return ready.future;
  }

  @override
  Future<void> show({
    required int id,
    String? title,
    String? body,
    NotificationDetails? notificationDetails,
    String? payload,
  }) async {
    shows++;
  }

  @override
  Future<NotificationAppLaunchDetails?>
  getNotificationAppLaunchDetails() async {
    launchReads++;
    if (launchError case final error?) throw error;
    return launch;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  for (final scenario in <({Object error, String code})>[
    (
      error: const FormatException('PRIVATE_CACHE_SENTINEL'),
      code: 'agent_notification_linux_cache_invalid',
    ),
    (error: TypeError(), code: 'agent_notification_linux_cache_invalid'),
    (
      error: const FileSystemException('PRIVATE_PATH_SENTINEL'),
      code: 'agent_notification_linux_cache_unreadable',
    ),
    (
      error: MissingPluginException('PRIVATE_PLUGIN_SENTINEL'),
      code: 'agent_notification_plugin_missing',
    ),
    (
      error: StateError('PRIVATE_STATE_SENTINEL'),
      code: 'agent_notification_initialization_failed',
    ),
    (
      error: TimeoutException('PRIVATE_TIMEOUT_SENTINEL'),
      code: 'agent_notification_init_timed_out',
    ),
    (
      error: const SocketException('PRIVATE_SOCKET_SENTINEL'),
      code: 'agent_notification_linux_bus_connection_failed',
    ),
  ]) {
    test('native failure degrades once: ${scenario.code}', () async {
      final retried = Platform.isLinux && scenario.error is! TimeoutException;
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final runs = StreamController<List<AgentRun>>.broadcast(sync: true);
      final native = _Notifications();
      final service = AgentRunNotificationService(
        runs: runs.stream,
        notifications: native,
        decodeMetadata: (_) => {},
        isForeground: () => false,
        isSupportedPlatform: () => true,
      );
      addTearDown(runs.close);
      addTearDown(service.dispose);
      final starting = service.initialize();
      native.ready.completeError(scenario.error);
      final failure = throwsA(isA<LoggableError>());
      await expectLater(starting, failure);
      await expectLater(service.initialize(), failure);
      await expectLater(service.initializeTapRouting(), failure);
      expect(native.initializations, retried ? 2 : 1);
      expect(runs.hasListener, isFalse);
      expect(native.shows, 0);
      final coded = logs.where((line) => line.contains(scenario.code));
      expect(coded, hasLength(retried ? 2 : 1));
      expect(
        coded.where((line) => line.contains('initialization.degraded')),
        hasLength(retried ? 1 : 0),
      );
      expect(logs.join(), isNot(contains('PRIVATE_')));
      expect(logs.join(), isNot(contains('ui.notification_delivery.ok')));
    });
  }

  test(
    'one failed Linux initialization is retried and recovers',
    () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final runs = StreamController<List<AgentRun>>.broadcast(sync: true);
      final native = _Notifications()
        ..failures.add(const FileSystemException('PRIVATE_PATH_SENTINEL'));
      final service = AgentRunNotificationService(
        runs: runs.stream,
        notifications: native,
        decodeMetadata: (_) => {},
        isForeground: () => false,
        isSupportedPlatform: () => true,
      );
      addTearDown(runs.close);
      addTearDown(service.dispose);
      final starting = service.initialize();
      native.ready.complete(true);
      await expectLater(starting, completes);
      expect(native.initializations, 2);
      expect(native.launchReads, 1);
      expect(runs.hasListener, isTrue);
      final retry = logs.where(
        (line) => line.contains('initialization.degraded'),
      );
      expect(retry, hasLength(1));
      expect(
        retry.single,
        contains('agent_notification_linux_cache_unreadable'),
      );
      expect(retry.single, contains('attempt=1'));
      expect(logs.join(), contains('initialization.ok'));
      expect(logs.join(), isNot(contains('initialization.failed')));
      expect(logs.join(), isNot(contains('PRIVATE_')));
    },
    skip: !Platform.isLinux,
  );

  test('launch detail failure has a separate content-free code', () async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final native = _Notifications()
      ..launchError = StateError('PRIVATE_LAUNCH_SENTINEL');
    final service = AgentRunNotificationService(
      runs: const Stream<List<AgentRun>>.empty(),
      notifications: native,
      decodeMetadata: (_) => {},
      isSupportedPlatform: () => true,
    );
    addTearDown(service.dispose);
    final starting = service.initialize();
    native.ready.complete(true);
    await expectLater(starting, throwsStateError);
    expect(native.launchReads, Platform.isLinux ? 2 : 1);
    expect(
      logs.where(
        (line) =>
            line.contains('initialization.failed') &&
            line.contains('agent_notification_launch_details_failed'),
      ),
      hasLength(1),
    );
    expect(logs.join(), isNot(contains('PRIVATE_')));
  });

  test('an unsupported launch detail read is not a failure', () async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final runs = StreamController<List<AgentRun>>.broadcast(sync: true);
    final native = _Notifications()
      ..launchError = UnimplementedError('PRIVATE_UNSUPPORTED_SENTINEL');
    final service = AgentRunNotificationService(
      runs: runs.stream,
      notifications: native,
      decodeMetadata: (_) => {},
      isSupportedPlatform: () => true,
    );
    addTearDown(runs.close);
    addTearDown(service.dispose);
    final starting = service.initialize();
    native.ready.complete(true);
    await expectLater(starting, completes);
    expect(native.launchReads, 1);
    expect(native.initializations, 1);
    expect(runs.hasListener, isTrue);
    expect(logs.join(), contains('initialization.ok'));
    expect(logs.join(), isNot(contains('launch_details_failed')));
    expect(logs.join(), isNot(contains('initialization.degraded')));
    expect(logs.join(), isNot(contains('initialization.failed')));
    expect(logs.join(), isNot(contains('PRIVATE_')));
  });

  test('real startup boundary continues after native failure', () async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final native = _Notifications();
    final service = AgentRunNotificationService(
      runs: const Stream<List<AgentRun>>.empty(),
      notifications: native,
      decodeMetadata: (_) => {},
      isSupportedPlatform: () => true,
    );
    addTearDown(service.dispose);
    final starting = initializeHomeShellAgentNotifications(
      service.initialize,
      isCurrent: () => true,
    );
    native.ready.completeError(const FormatException('PRIVATE_CACHE_SENTINEL'));
    await expectLater(starting, completes);
    expect(native.initializations, Platform.isLinux ? 2 : 1);
    expect(logs.join(), contains('agent_notification_linux_cache_invalid'));
    expect(logs.join(), isNot(contains('PRIVATE_')));
  });

  for (final fail in [false, true]) {
    test('partial initialization cleans listeners: failure=$fail', () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final taps = StreamController<String?>.broadcast(sync: true);
      final runs = StreamController<List<AgentRun>>.broadcast(sync: true);
      final native = _Notifications();
      final service = AgentRunNotificationService(
        runs: runs.stream,
        notifications: native,
        notificationTapPayloads: taps.stream,
        decodeMetadata: (_) => {},
        answerPermission: (_, _) async => true,
        isSupportedPlatform: () => true,
      );
      addTearDown(service.dispose);
      addTearDown(taps.close);
      addTearDown(runs.close);
      final starting = service.initialize();
      expect(taps.hasListener, isTrue);
      expect(runs.hasListener, isFalse);
      if (fail) {
        final failure = expectLater(starting, throwsStateError);
        native.ready.completeError(StateError('native init failure'));
        await failure;
      } else {
        await service.dispose();
        native.ready.complete(true);
        await starting;
        expect(native.launchReads, 0);
      }
      expect(taps.hasListener, isFalse);
      expect(runs.hasListener, isFalse);
      if (fail) {
        expect(
          logs.any(
            (line) => line.contains('run_notification_initialization.failed'),
          ),
          isTrue,
        );
      }
      expect(
        IsolateNameServer.lookupPortByName(
          'unboundchat.agent_permission_notification.v1',
        ),
        isNull,
      );
    });
  }

  test('native initialization refusal cleans partial listeners', () async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final taps = StreamController<String?>.broadcast(sync: true);
    final runs = StreamController<List<AgentRun>>.broadcast(sync: true);
    final native = _Notifications();
    final service = AgentRunNotificationService(
      runs: runs.stream,
      notifications: native,
      notificationTapPayloads: taps.stream,
      decodeMetadata: (_) => {},
      answerPermission: (_, _) async => true,
      isSupportedPlatform: () => true,
    );
    addTearDown(service.dispose);
    addTearDown(taps.close);
    addTearDown(runs.close);
    final starting = service.initialize();
    final failure = expectLater(starting, throwsStateError);
    native.ready.complete(false);
    await failure;
    expect(native.initializations, 1);
    expect(taps.hasListener, isFalse);
    expect(runs.hasListener, isFalse);
    expect(native.launchReads, 0);
    expect(
      logs.any(
        (line) => line.contains('run_notification_initialization.failed'),
      ),
      isTrue,
    );
    expect(logs.join(), contains('agent_notification_init_refused'));
    expect(
      IsolateNameServer.lookupPortByName(
        'unboundchat.agent_permission_notification.v1',
      ),
      isNull,
    );
  });

  test(
    'normal startup preserves launch tap replay and shared tap setup',
    () async {
      final native = _Notifications()
        ..launch = const NotificationAppLaunchDetails(
          true,
          notificationResponse: NotificationResponse(
            notificationResponseType:
                NotificationResponseType.selectedNotification,
            payload: 'agentRun:sync-launch',
          ),
        );
      final taps = StreamController<String?>.broadcast(sync: true);
      final runs = StreamController<List<AgentRun>>.broadcast(sync: true);
      final service = AgentRunNotificationService(
        runs: runs.stream,
        notifications: native,
        notificationTapPayloads: taps.stream,
        decodeMetadata: (_) => {},
        isSupportedPlatform: () => true,
      );
      final opened = <String>[];
      final subscription = service.tappedRunSyncIds.listen(opened.add);
      final routing = service.initializeTapRouting();
      final starting = service.initialize();
      native.ready.complete(true);
      await Future.wait([routing, starting]);
      expect(opened, ['sync-launch']);
      expect(native.initializations, 1);
      expect(runs.hasListener, isTrue);
      await subscription.cancel();
      await service.dispose();
      await taps.close();
      await runs.close();
    },
  );

  test(
    'concurrent startup shares settlement and installs one run listener',
    () async {
      final taps = StreamController<String?>.broadcast(sync: true);
      var listeners = 0;
      var cancellations = 0;
      final runs = Stream<List<AgentRun>>.multi((controller) {
        listeners++;
        controller.onCancel = () => cancellations++;
      }, isBroadcast: true);
      final native = _Notifications();
      final service = AgentRunNotificationService(
        runs: runs,
        notifications: native,
        notificationTapPayloads: taps.stream,
        decodeMetadata: (_) => {},
        isSupportedPlatform: () => true,
      );
      addTearDown(taps.close);
      addTearDown(service.dispose);
      final first = service.initialize();
      final second = service.initialize();
      native.ready.complete(true);
      await Future.wait([first, second]);
      expect(native.initializations, 1);
      await service.dispose();
      expect(listeners, 1);
      expect(cancellations, 1);
      expect(taps.hasListener, isFalse);
    },
  );
}
