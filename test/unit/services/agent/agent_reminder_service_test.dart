// SPDX-License-Identifier: MIT
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'dart:async';
import 'package:unboundchat/services/agent/agent_run_notification_service.dart';
import 'package:unboundchat/services/background/background_streaming_service.dart';
import 'package:unboundchat/services/notifications/notification_content_settings.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/services.dart';
import 'package:mocktail/mocktail.dart';
import 'package:timezone/timezone.dart' as tz;
import 'package:unboundchat/services/agent/agent_reminder_service.dart';
import 'package:unboundchat/services/agent/task_reminder_binding.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

class _UnreadableReceipts extends Mock implements FlutterSecureStorage {
  _UnreadableReceipts({this.missing = false});
  final bool missing;
  @override
  Future<String?> read({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    if (missing) return null;
    throw StateError('private_receipt_unavailable');
  }
}

class _FakeNotifications extends Mock
    implements FlutterLocalNotificationsPlugin {
  NotificationAppLaunchDetails? launch;
  @override
  Future<NotificationAppLaunchDetails?>
  getNotificationAppLaunchDetails() async => launch;

  AndroidFlutterLocalNotificationsPlugin? android;

  @override
  T? resolvePlatformSpecificImplementation<
    T extends FlutterLocalNotificationsPlatform
  >() => android is T ? android as T : null;

  final requests = <PendingNotificationRequest>[];
  tz.TZDateTime? scheduledDate;
  AndroidScheduleMode? scheduleMode;
  DateTimeComponents? repeat;
  bool failSchedule = false;
  bool failCancel = false;

  @override
  Future<bool?> initialize({
    required InitializationSettings settings,
    DidReceiveNotificationResponseCallback? onDidReceiveNotificationResponse,
    DidReceiveBackgroundNotificationResponseCallback?
    onDidReceiveBackgroundNotificationResponse,
  }) async => true;

  @override
  Future<void> zonedSchedule({
    required int id,
    required tz.TZDateTime scheduledDate,
    required NotificationDetails notificationDetails,
    required AndroidScheduleMode androidScheduleMode,
    String? title,
    String? body,
    String? payload,
    DateTimeComponents? matchDateTimeComponents,
  }) async {
    if (failSchedule) throw StateError('native_schedule_failed');
    this.scheduledDate = scheduledDate;
    scheduleMode = androidScheduleMode;
    repeat = matchDateTimeComponents;
    requests.removeWhere((request) => request.id == id);
    requests.add(PendingNotificationRequest(id, title, body, payload));
  }

  @override
  Future<void> show({
    required int id,
    String? title,
    String? body,
    NotificationDetails? notificationDetails,
    String? payload,
  }) async {
    requests.add(PendingNotificationRequest(id, title, body, payload));
  }

  @override
  Future<List<PendingNotificationRequest>>
  pendingNotificationRequests() async => requests;

  @override
  Future<void> cancel({required int id, String? tag}) async {
    if (failCancel) throw StateError('native_cancel_failed');
    requests.removeWhere((request) => request.id == id);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));
  const binding = TaskReminderBinding(
    owner: 'guest',
    taskUuid: 'c79f031b-fdcb-4b4a-97de-323ba113babc',
    localId: 7,
    revision: 2,
    intentHash:
        'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
  );

  test(
    'unowned legacy chat:1 reminders require trusted cleanup authority',
    () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final native = _FakeNotifications();
      const id = AgentReminderService.firstId + 1;
      native.requests.add(
        const PendingNotificationRequest(id, 'Old', 'Copy', 'chat:1'),
      );
      final reminders = AgentReminderService(
        channelName: () => 'Reminder',
        channelDescription: () => 'Fixture',
        notifications: native,
        platform: TargetPlatform.iOS,
      );
      var owner = 'guest';
      final opened = <int>[];
      final routing = AgentRunNotificationService(
        runs: const Stream.empty(),
        decodeMetadata: (_) => {},
        notify: (_, _, _) async {},
        reminderOwner: () => owner,
        notificationTapPayloads:
            BackgroundStreamingService.notificationTapPayloads,
        isSupportedPlatform: () => true,
      );
      final subscription = routing.tappedConversationIds.listen(opened.add);
      addTearDown(() async {
        await subscription.cancel();
        await routing.dispose();
      });
      await routing.initialize();
      BackgroundStreamingService.handleNotificationPayload(
        'chat:1',
        notificationId: id,
      );
      await Future<void>.delayed(Duration.zero);
      // A native reminder row ID has no account ownership evidence, including
      // in Guest. Ordinary inventory and cancellation cannot claim it either.
      expect(opened, isEmpty);
      owner = 'b' * 64;
      BackgroundStreamingService.handleNotificationPayload(
        'chat:1',
        notificationId: id,
      );
      await Future<void>.delayed(Duration.zero);
      expect(opened, isEmpty);
      expect(
        logs.where((line) => line.contains('reason=legacy_tap_unowned')),
        hasLength(2),
      );
      expect(await reminders.list(), isEmpty);
      expect((await reminders.listUnrestricted()).single.id, id);
      await reminders.reconcileVisibility();
      expect(native.requests.single.payload, 'chat:1');
      await expectLater(
        reminders.cancel(id),
        throwsA(
          isA<AgentReminderException>().having(
            (error) => error.code,
            'code',
            'invalid_reminder_id',
          ),
        ),
      );
      expect(native.requests.single.id, id);
      expect(
        logs.where(
          (line) => line.contains('event=agent.reminder_ownership.blocked'),
        ),
        hasLength(3),
      );
      await reminders.cancelUnrestricted(id);
      expect(native.requests, isEmpty);
    },
  );

  test(
    'unowned legacy chat:1 cold launch is blocked for every owner',
    () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      for (final owner in ['guest', 'b' * 64]) {
        final native = _FakeNotifications();
        native.launch = const NotificationAppLaunchDetails(
          true,
          notificationResponse: NotificationResponse(
            notificationResponseType:
                NotificationResponseType.selectedNotification,
            id: AgentReminderService.firstId + 1,
            payload: 'chat:1',
          ),
        );
        final opened = <int>[];
        final routing = AgentRunNotificationService(
          runs: const Stream.empty(),
          decodeMetadata: (_) => {},
          notifications: native,
          reminderOwner: () => owner,
          isSupportedPlatform: () => true,
        );
        final subscription = routing.tappedConversationIds.listen(opened.add);
        addTearDown(() async {
          await subscription.cancel();
          await routing.dispose();
        });
        await routing.initializeTapRouting();
        await Future<void>.delayed(Duration.zero);
        expect(opened, isEmpty);
      }
      expect(
        logs.where((line) => line.contains('reason=legacy_tap_unowned')),
        hasLength(2),
      );
    },
  );

  test(
    'native payload is identifiers only; private receipt survives service restart',
    () async {
      final native = _FakeNotifications();
      var visibility = NotificationContentVisibility.anonymous;
      AgentReminderService service() => AgentReminderService(
        channelName: () => 'Reminder',
        channelDescription: () => 'Fixture',
        notifications: native,
        platform: TargetPlatform.iOS,
        clock: () => DateTime.utc(2026, 9, 27),
        notificationPermissionStatus: () async => true,
        contentVisibility: () async => visibility,
        genericCopy: () => (title: 'Generic', body: 'Open app'),
      );
      final result = await service().schedule(
        title: 'Private title sentinel',
        body: 'Private body sentinel',
        at: '2026-10-01T09:00:00Z',
        repeat: 'weekly',
        conversationId: 1,
      );
      expect(
        native.requests.single.payload,
        'chatReminderV2:["guest",1,${result.id},false]',
      );
      expect(native.requests.single.payload, isNot(contains('sentinel')));
      expect(native.requests.single.title, 'Generic');
      visibility = NotificationContentVisibility.showContent;
      await service().reconcileVisibility();
      expect(native.requests.single.title, 'Private title sentinel');
      expect(native.requests.single.body, 'Private body sentinel');
      visibility = NotificationContentVisibility.anonymous;
      await service().reconcileVisibility();
      expect(native.requests.single.title, 'Generic');
      expect(native.requests.single.payload, isNot(contains('sentinel')));
      await service().cancel(result.id);
      expect(await const FlutterSecureStorage().readAll(), isEmpty);
    },
  );

  test(
    'private receipt read failure is logged and retry preserves native intent',
    () async {
      final native = _FakeNotifications();
      var visibility = NotificationContentVisibility.showContent;
      AgentReminderService service({FlutterSecureStorage? storage}) =>
          AgentReminderService(
            channelName: () => 'Reminder',
            channelDescription: () => 'Fixture',
            notifications: native,
            platform: TargetPlatform.iOS,
            clock: () => DateTime.utc(2026, 9, 27),
            notificationPermissionStatus: () async => true,
            contentVisibility: () async => visibility,
            genericCopy: () => (title: 'Generic', body: 'Open app'),
            receiptStorage: storage ?? const FlutterSecureStorage(),
          );
      await service().schedule(
        title: 'Private title sentinel',
        body: 'Private body sentinel',
        at: '2026-10-01T09:00:00Z',
        repeat: 'weekly',
        conversationId: 1,
      );
      final before = native.requests.single;
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      visibility = NotificationContentVisibility.anonymous;
      for (final missing in [false, true]) {
        await expectLater(
          service(
            storage: _UnreadableReceipts(missing: missing),
          ).reconcileVisibility(),
          throwsStateError,
        );
      }
      expect(native.requests.single.payload, before.payload);
      expect(
        logs.any((line) => line.contains('agent.reminder_privacy.failed')),
        isTrue,
      );
      expect(logs.join(), isNot(contains('sentinel')));
      await service().reconcileVisibility();
      expect(native.requests.single.id, before.id);
      expect(native.requests.single.title, 'Generic');
    },
  );

  test(
    'privacy refresh covers inactive-owner chat and task schedules',
    () async {
      final native = _FakeNotifications();
      var account = 'guest';
      var visibility = NotificationContentVisibility.showContent;
      AgentReminderService service() => AgentReminderService(
        owner: () => account,
        channelName: () => 'Reminder',
        channelDescription: () => 'Fixture',
        notifications: native,
        platform: TargetPlatform.iOS,
        clock: () => DateTime.utc(2026, 9, 27),
        notificationPermissionStatus: () async => true,
        contentVisibility: () async => visibility,
        genericCopy: () => (title: 'Generic', body: 'Open app'),
      );
      await service().schedule(
        title: 'Private chat',
        body: 'Chat notes',
        at: '2026-10-01T09:00:00Z',
        repeat: 'weekly',
        conversationId: 42,
      );
      await service().scheduleTask(
        binding: binding,
        title: 'Private task',
        body: 'Task notes',
        at: '2026-10-01T09:00:00Z',
        requireCurrent: () {},
      );
      final payloads = native.requests.map((r) => r.payload).toList();
      account = 'b' * 64;
      expect(await service().list(), isEmpty);
      visibility = NotificationContentVisibility.anonymous;
      await service().reconcileVisibility();
      expect(native.requests.map((r) => r.title), ['Generic', 'Generic']);
      expect(native.requests.map((r) => r.payload), payloads);
      expect(await service().list(), isEmpty);
      visibility = NotificationContentVisibility.showContent;
      await service().reconcileVisibility();
      expect(native.requests.map((r) => r.title), [
        'Private chat',
        'Private task',
      ]);
      expect(native.requests.map((r) => r.body), ['Chat notes', 'Task notes']);
      expect(native.requests.map((r) => r.payload), payloads);
    },
  );

  for (final payload in [
    'chat:1',
    'chatReminderV2:invalid',
    'chatReminderV1:["guest",1,"Private","Notes",null,"none",false]',
    binding.payload,
  ]) {
    test(
      'privacy cancels legacy inventory without recoverable timing: $payload',
      () async {
        final native = _FakeNotifications();
        const id = AgentReminderService.firstId + 5;
        native.requests.add(
          PendingNotificationRequest(id, 'Private', 'Notes', payload),
        );
        native.requests.add(
          const PendingNotificationRequest(5, 'Other', 'Other', null),
        );
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final service = AgentReminderService(
          owner: () => 'b' * 64,
          channelName: () => 'Reminder',
          channelDescription: () => 'Fixture',
          notifications: native,
          platform: TargetPlatform.iOS,
          contentVisibility: () async =>
              NotificationContentVisibility.anonymous,
          genericCopy: () => (title: 'Generic', body: 'Open app'),
        );
        await service.reconcileVisibility();
        expect(native.requests.map((r) => r.id), [5]);
        expect(logs.join(), contains('reason=legacy_schedule_unavailable'));
        expect(logs.join(), isNot(contains('Private')));
      },
    );
  }

  test('privacy refresh removes overdue native one-shot details', () async {
    final native = _FakeNotifications();
    const legacy = ChatReminderBinding(
      owner: 'guest',
      conversationId: 42,
      title: 'Private',
      body: 'Notes',
      at: '2026-09-01T09:00:00Z',
    );
    native.requests.add(
      PendingNotificationRequest(
        AgentReminderService.firstId + 9,
        'Private',
        'Notes',
        legacy.privateReceipt,
      ),
    );
    final service = AgentReminderService(
      channelName: () => 'Reminder',
      channelDescription: () => 'Fixture',
      notifications: native,
      platform: TargetPlatform.iOS,
      clock: () => DateTime.utc(2026, 9, 27),
      contentVisibility: () async => NotificationContentVisibility.anonymous,
      genericCopy: () => (title: 'Generic', body: 'Open app'),
    );
    await service.reconcileVisibility();
    expect(native.requests, isEmpty);
  });

  test('legacy cleanup failure logs retryable privacy debt', () async {
    final native = _FakeNotifications()..failCancel = true;
    native.requests.add(
      const PendingNotificationRequest(
        AgentReminderService.firstId + 5,
        'Private',
        'Notes',
        'chat:1',
      ),
    );
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final service = AgentReminderService(
      channelName: () => 'Reminder',
      channelDescription: () => 'Fixture',
      notifications: native,
      platform: TargetPlatform.iOS,
      contentVisibility: () async => NotificationContentVisibility.anonymous,
      genericCopy: () => (title: 'Generic', body: 'Open app'),
    );
    await expectLater(service.reconcileVisibility(), throwsStateError);
    expect(native.requests, hasLength(1));
    expect(logs.join(), contains('agent.reminder_privacy.failed'));
    expect(logs.join(), isNot(contains('Private')));
    native.failCancel = false;
    await service.reconcileVisibility();
    expect(native.requests, isEmpty);
  });

  test(
    'inactive-owner V1 schedule migrates without transferring ownership',
    () async {
      final native = _FakeNotifications();
      final account = 'a' * 64;
      const id = AgentReminderService.firstId + 9;
      final legacy = ChatReminderBinding(
        owner: account,
        conversationId: 42,
        title: 'Private',
        body: 'Notes',
        at: '2026-10-01T09:00:00[Europe/Zagreb]',
        repeat: 'weekly',
      );
      native.requests.add(
        PendingNotificationRequest(
          id,
          'Private',
          'Notes',
          legacy.privateReceipt,
        ),
      );
      var visibility = NotificationContentVisibility.anonymous;
      final service = AgentReminderService(
        channelName: () => 'Reminder',
        channelDescription: () => 'Fixture',
        notifications: native,
        platform: TargetPlatform.iOS,
        clock: () => DateTime.utc(2026, 9, 27),
        contentVisibility: () async => visibility,
        genericCopy: () => (title: 'Generic', body: 'Open app'),
      );
      await service.reconcileVisibility();
      expect(native.requests.single.title, 'Generic');
      expect(
        ChatReminderBinding.parse(native.requests.single.payload)!.owner,
        account,
      );
      expect(native.requests.single.payload, isNot(contains('Private')));
      expect(native.scheduledDate!.location.name, 'Europe/Zagreb');
      expect(native.repeat, DateTimeComponents.dayOfWeekAndTime);
      expect(await service.list(), isEmpty);
      visibility = NotificationContentVisibility.showContent;
      await service.reconcileVisibility();
      expect(native.requests.single.title, 'Private');
    },
  );

  test('V1 reconciliation removes private text from native payload', () async {
    final native = _FakeNotifications();
    const id = AgentReminderService.firstId + 2;
    native.requests.add(
      const PendingNotificationRequest(
        id,
        'Secret',
        'Notes',
        'chatReminderV1:["guest",1,"Secret","Notes","2026-10-01T09:00:00Z","weekly",false]',
      ),
    );
    final service = AgentReminderService(
      channelName: () => 'Reminder',
      channelDescription: () => 'Fixture',
      notifications: native,
      platform: TargetPlatform.iOS,
      clock: () => DateTime.utc(2026, 9, 27),
      contentVisibility: () async => NotificationContentVisibility.anonymous,
      genericCopy: () => (title: 'Generic', body: 'Open app'),
    );
    expect((await service.list()).single.id, id);
    expect(
      ChatReminderBinding.target(native.requests.single.payload, 'guest'),
      1,
    );
    await service.reconcileVisibility();
    expect(native.requests.single.title, 'Generic');
    expect(
      native.requests.single.payload,
      'chatReminderV2:["guest",1,$id,false]',
    );
    await service.cancel(id);
    expect(native.requests, isEmpty);
  });

  test('account A reminder is not listed, cancelled or routed for B', () async {
    final native = _FakeNotifications();
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    var owner = 'a' * 64;
    final service = AgentReminderService(
      channelName: () => 'Reminder',
      channelDescription: () => 'Fixture',
      owner: () => owner,
      notifications: native,
      platform: TargetPlatform.iOS,
      clock: () => DateTime.utc(2026, 9, 27),
      notificationPermissionStatus: () async => true,
    );
    final result = await service.schedule(
      title: 'A secret',
      body: 'A notes',
      at: '2026-10-01T09:00:00Z',
      repeat: 'none',
      conversationId: 42,
    );
    final payload = native.requests.single.payload;
    expect(ChatReminderBinding.target(payload, owner), 42);
    native.requests.add(
      PendingNotificationRequest(result.id + 1, 'Legacy', 'Secret', 'chat:42'),
    );
    owner = 'b' * 64;
    expect(await service.list(), isEmpty);
    await expectLater(
      service.cancel(result.id),
      throwsA(isA<AgentReminderException>()),
    );
    await expectLater(
      service.cancel(result.id + 1),
      throwsA(isA<AgentReminderException>()),
    );
    expect(ChatReminderBinding.target(payload, owner), isNull);
    expect(
      logs.any((line) => line.contains('agent.reminder_ownership.blocked')),
      isTrue,
    );
    expect(native.requests, hasLength(2));
    expect(await service.listUnrestricted(), hasLength(2));
  });

  test(
    'account switch during permission inspection retires chat creation',
    () async {
      final native = _FakeNotifications();
      var owner = 'a' * 64;
      final permission = Completer<bool?>();
      final inspecting = Completer<void>();
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final service = AgentReminderService(
        channelName: () => 'Reminder',
        channelDescription: () => 'Fixture',
        owner: () => owner,
        notifications: native,
        platform: TargetPlatform.iOS,
        clock: () => DateTime.utc(2026, 9, 27),
        notificationPermissionStatus: () {
          inspecting.complete();
          return permission.future;
        },
      );
      final scheduling = service.schedule(
        title: 'Secret',
        body: 'Notes',
        at: '2026-10-01T09:00:00Z',
        repeat: 'none',
        conversationId: 42,
      );
      final refusal = expectLater(
        scheduling,
        throwsA(isA<AgentReminderException>()),
      );
      await inspecting.future;
      owner = 'b' * 64;
      permission.complete(true);
      await refusal;
      expect(native.requests, isEmpty);
      expect(
        logs.any((line) => line.contains('agent.reminder_ownership.blocked')),
        isTrue,
      );
    },
  );

  test(
    'hidden reminder copy and privacy reconciliation retain schedule and owner',
    () async {
      final native = _FakeNotifications();
      var visibility = NotificationContentVisibility.anonymous;
      final service = AgentReminderService(
        channelName: () => 'Reminder',
        channelDescription: () => 'Fixture',
        notifications: native,
        platform: TargetPlatform.iOS,
        clock: () => DateTime.utc(2026, 9, 27),
        notificationPermissionStatus: () async => true,
        contentVisibility: () async => visibility,
        genericCopy: () => (title: 'Generic title', body: 'Generic body'),
      );
      await service.schedule(
        title: 'Secret',
        body: 'Notes',
        at: '2026-10-01T09:00:00[Europe/Zagreb]',
        repeat: 'weekly',
        conversationId: 42,
      );
      final request = native.requests.single;
      final time = native.scheduledDate;
      expect(request.title, 'Generic title');
      expect(request.body, 'Generic body');
      visibility = NotificationContentVisibility.showContent;
      await service.reconcileVisibility();
      expect(native.requests.single.title, 'Secret');
      expect(native.requests.single.body, 'Notes');
      expect(native.requests.single.id, request.id);
      expect(native.requests.single.payload, request.payload);
      expect(native.scheduledDate, time);
      expect(native.repeat, DateTimeComponents.dayOfWeekAndTime);
      visibility = NotificationContentVisibility.anonymous;
      await service.reconcileVisibility();
      expect(native.requests.single.title, 'Generic title');
      await service.scheduleTask(
        binding: binding,
        title: 'Secret task',
        body: 'Task notes',
        at: '2026-10-01T09:00:00Z',
        requireCurrent: () {},
      );
      expect(native.requests.last.title, 'Generic title');
      expect(native.requests.last.body, 'Generic body');
      expect(
        TaskReminderBinding.parse(native.requests.last.payload)!.owner,
        binding.owner,
      );
    },
  );

  test('immediate anonymous notification uses generic copy', () async {
    final native = _FakeNotifications();
    final service = AgentReminderService(
      channelName: () => 'Reminder',
      channelDescription: () => 'Fixture',
      notifications: native,
      platform: TargetPlatform.iOS,
      contentVisibility: () async => NotificationContentVisibility.anonymous,
      genericCopy: () => (title: 'Generic', body: 'Open app'),
    );
    await service.notify(title: 'Secret', body: 'Notes', conversationId: 42);
    expect(native.requests.single.title, 'Generic');
    expect(native.requests.single.body, 'Open app');
    expect(native.requests.single.payload, isNot(contains('Secret')));
    expect(native.requests.single.payload, isNot(contains('Notes')));
  });

  test(
    'privacy refresh failure reports retryable native debt without content',
    () async {
      final native = _FakeNotifications();
      var visibility = NotificationContentVisibility.showContent;
      final service = AgentReminderService(
        channelName: () => 'Reminder',
        channelDescription: () => 'Fixture',
        notifications: native,
        platform: TargetPlatform.iOS,
        clock: () => DateTime.utc(2026, 9, 27),
        notificationPermissionStatus: () async => true,
        contentVisibility: () async => visibility,
        genericCopy: () => (title: 'Generic', body: 'Open app'),
      );
      await service.schedule(
        title: 'Secret sentinel',
        body: 'Notes sentinel',
        at: '2026-10-01T09:00:00Z',
        repeat: 'none',
        conversationId: 42,
      );
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      visibility = NotificationContentVisibility.anonymous;
      native.failSchedule = true;
      await expectLater(service.reconcileVisibility(), throwsStateError);
      expect(
        logs.any((line) => line.contains('agent.reminder_privacy.failed')),
        isTrue,
      );
      expect(logs.join(), isNot(contains('sentinel')));
      native.failSchedule = false;
      await service.reconcileVisibility();
      expect(native.requests.single.title, 'Generic');
    },
  );

  for (final disabled in [true, false]) {
    test(
      'public reminder admission rejects ${disabled ? 'disabled' : 'denied'} alerts',
      () async {
        final native = _FakeNotifications();
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        var prompts = 0;
        final service = AgentReminderService(
          channelName: () => 'Reminders',
          channelDescription: () => 'Fixture',
          notifications: native,
          platform: TargetPlatform.android,
          clock: () => DateTime.utc(2026, 9, 27),
          enabled: () => !disabled,
          notificationPermissionStatus: () async => false,
          requestNotificationPermission: () async {
            prompts++;
            return true;
          },
        );
        await expectLater(
          service.schedule(
            title: 'Private',
            body: 'Private',
            at: '2026-10-01T09:00:00Z',
            repeat: 'none',
            conversationId: 7,
          ),
          throwsA(
            isA<AgentReminderException>().having(
              (error) => error.code,
              'code',
              'notification_permission_denied',
            ),
          ),
        );
        expect(native.requests, isEmpty);
        expect(prompts, 0);
        expect(
          logs.any(
            (line) => line.contains('ui.notification_delivery.degraded'),
          ),
          isTrue,
        );
      },
    );
  }

  test('uses exact alarms when Android grants access', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    const channel = MethodChannel('dexterous.com/flutter/local_notifications');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          channel,
          (call) async =>
              call.method == 'canScheduleExactNotifications' ? true : null,
        );
    addTearDown(
      () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null),
    );
    final native = _FakeNotifications()
      ..android = AndroidFlutterLocalNotificationsPlugin();
    var visibility = NotificationContentVisibility.showContent;
    final service = AgentReminderService(
      contentVisibility: () async => visibility,
      genericCopy: () => (title: 'Generic', body: 'Open app'),
      channelName: () => 'Reminders',
      channelDescription: () => 'Fixture',
      notifications: native,
      platform: TargetPlatform.android,
      clock: () => DateTime.utc(2026, 9, 27),
      notificationPermissionStatus: () async => true,
    );
    await service.schedule(
      title: 'Clap',
      body: '',
      at: '2026-10-01T21:12:00Z',
      repeat: 'none',
      conversationId: 1,
    );
    expect(native.scheduleMode, AndroidScheduleMode.exactAllowWhileIdle);
    final time = native.scheduledDate;
    final payload = native.requests.single.payload;
    visibility = NotificationContentVisibility.anonymous;
    await service.reconcileVisibility();
    expect(native.scheduleMode, AndroidScheduleMode.exactAllowWhileIdle);
    expect(native.scheduledDate, time);
    expect(native.requests.single.payload, payload);
    expect(native.requests.single.title, 'Generic');
  });

  for (final allowPrompt in [false, true]) {
    test(
      'task exact access may prompt only for an explicit user action: $allowPrompt',
      () async {
        TestWidgetsFlutterBinding.ensureInitialized();
        const channel = MethodChannel(
          'dexterous.com/flutter/local_notifications',
        );
        var prompts = 0;
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, (call) async {
              if (call.method == 'requestExactAlarmsPermission') {
                prompts++;
                return true;
              }
              return call.method == 'canScheduleExactNotifications'
                  ? false
                  : null;
            });
        addTearDown(
          () => TestDefaultBinaryMessengerBinding
              .instance
              .defaultBinaryMessenger
              .setMockMethodCallHandler(channel, null),
        );
        final native = _FakeNotifications()
          ..android = AndroidFlutterLocalNotificationsPlugin();
        final service = AgentReminderService(
          channelName: () => 'Tasks',
          channelDescription: () => 'Fixture',
          notifications: native,
          platform: TargetPlatform.android,
          clock: () => DateTime.utc(2026, 9, 27),
          notificationPermissionStatus: () async => true,
          requestNotificationPermission: () async => true,
        );
        await service.scheduleTask(
          binding: binding,
          title: 'Clap',
          body: '',
          at: '2026-10-01T21:12:00Z',
          requireCurrent: () {},
          allowPermissionPrompt: allowPrompt,
        );
        expect(prompts, allowPrompt ? 1 : 0);
        expect(
          native.scheduleMode,
          allowPrompt
              ? AndroidScheduleMode.exactAllowWhileIdle
              : AndroidScheduleMode.inexactAllowWhileIdle,
        );
      },
    );
  }

  test(
    'silent task scheduling qualifies denied permission without prompting',
    () async {
      final native = _FakeNotifications();
      var prompts = 0;
      var permissionReads = 0;
      final service = AgentReminderService(
        channelName: () => 'Tasks',
        channelDescription: () => 'Fixture',
        notifications: native,
        platform: TargetPlatform.android,
        clock: () => DateTime.utc(2026, 9, 27),
        requestNotificationPermission: () async {
          prompts++;
          return true;
        },
        notificationPermissionStatus: () async {
          permissionReads++;
          return false;
        },
      );
      await expectLater(
        service.scheduleTask(
          binding: binding,
          title: 'Task',
          body: '',
          at: '2026-10-01T09:00:00Z',
          requireCurrent: () {},
        ),
        throwsA(
          isA<AgentReminderException>().having(
            (error) => error.code,
            'code',
            'notification_permission_denied',
          ),
        ),
      );
      expect(permissionReads, 1);
      expect(prompts, 0);
      expect(native.requests, isEmpty);
    },
  );

  test(
    'native task inventory retains exact content-free UUID ownership',
    () async {
      final native = _FakeNotifications();
      var prompts = 0;
      final service = AgentReminderService(
        channelName: () => 'Tasks',
        channelDescription: () => 'Fixture',
        notifications: native,
        platform: TargetPlatform.iOS,
        clock: () => DateTime.utc(2026, 9, 27),
        notificationPermissionStatus: () async => true,
        requestNotificationPermission: () async {
          prompts++;
          return false;
        },
      );
      final scheduled = await service.scheduleTask(
        binding: binding,
        title: 'Private task title',
        body: 'Private task notes',
        at: '2026-10-01T09:00:00Z',
        requireCurrent: () {},
      );
      final request = (await service.list()).single;
      expect(request.id, scheduled.id);
      final parsed = TaskReminderBinding.parse(request.payload)!;
      expect(parsed.owner, 'guest');
      expect(parsed.taskUuid, binding.taskUuid);
      expect(parsed.localId, 7);
      expect(request.payload, isNot(contains('Private')));
      expect(prompts, 0);
    },
  );
  test(
    'schedules named-zone time, lists, and cancels with a chat-route payload',
    () async {
      final fake = _FakeNotifications();
      final service = AgentReminderService(
        channelName: () => 'Reminders',
        channelDescription: () => 'Test reminders',
        notifications: fake,
        platform: TargetPlatform.android,
        clock: () => DateTime.utc(2026, 9, 27),
        notificationPermissionStatus: () async => true,
      );
      final result = await service.schedule(
        title: 'Stand up',
        body: 'Stretch',
        at: '2026-10-01T09:00:00[Europe/Zagreb]',
        repeat: 'weekly',
        conversationId: 42,
      );
      expect(
        result.id,
        inInclusiveRange(
          AgentReminderService.firstId,
          AgentReminderService.lastId,
        ),
      );
      expect(fake.scheduleMode, AndroidScheduleMode.inexactAllowWhileIdle);
      expect(fake.repeat, DateTimeComponents.dayOfWeekAndTime);
      expect(fake.scheduledDate!.location.name, 'Europe/Zagreb');
      expect(
        ChatReminderBinding.parse(
          (await service.list()).single.payload,
        )!.conversationId,
        42,
      );
      await service.cancel(result.id);
      expect(await service.list(), isEmpty);
    },
  );

  test('a task without a chat carries a Tasks route payload', () async {
    final fake = _FakeNotifications();
    final service = AgentReminderService(
      channelName: () => 'Reminders',
      channelDescription: () => 'Task reminders',
      notifications: fake,
      platform: TargetPlatform.iOS,
      clock: () => DateTime.utc(2026, 9, 27),
      notificationPermissionStatus: () async => true,
    );
    await service.schedule(
      title: 'Task',
      body: '',
      at: '2026-10-01T09:00:00Z',
      repeat: 'none',
      taskId: 7,
    );
    expect(
      ChatReminderBinding.parse(fake.requests.single.payload)!.isTask,
      isTrue,
    );
  });

  test(
    'legacy task scheduling silently checks notification permission',
    () async {
      final fake = _FakeNotifications();
      var requests = 0;
      final service = AgentReminderService(
        channelName: () => 'Reminders',
        channelDescription: () => 'Task reminders',
        notifications: fake,
        platform: TargetPlatform.android,
        clock: () => DateTime.utc(2026, 9, 27),
        notificationPermissionStatus: () async => false,
        requestNotificationPermission: () async {
          requests++;
          return false;
        },
      );
      await expectLater(
        service.schedule(
          title: 'Task',
          body: '',
          at: '2026-10-01T09:00:00Z',
          repeat: 'none',
          taskId: 7,
        ),
        throwsA(
          isA<AgentReminderException>().having(
            (error) => error.code,
            'code',
            'notification_permission_denied',
          ),
        ),
      );
      expect(requests, 0);
      expect(fake.requests, isEmpty);
    },
  );

  test('legacy chat reminders keep their existing permission flow', () async {
    var requests = 0;
    final service = AgentReminderService(
      channelName: () => 'Reminders',
      channelDescription: () => 'Chat reminders',
      notifications: _FakeNotifications(),
      platform: TargetPlatform.android,
      clock: () => DateTime.utc(2026, 9, 27),
      notificationPermissionStatus: () async => true,
      requestNotificationPermission: () async {
        requests++;
        return false;
      },
    );
    await service.schedule(
      title: 'Chat',
      body: '',
      at: '2026-10-01T09:00:00Z',
      repeat: 'none',
      conversationId: 7,
    );
    expect(requests, 0);
  });

  test('rejects past and far-future times and unsupported schedules', () async {
    final service = AgentReminderService(
      channelName: () => 'Reminders',
      channelDescription: () => 'Test reminders',
      notifications: _FakeNotifications(),
      platform: TargetPlatform.iOS,
      clock: () => DateTime.utc(2026, 9, 27),
      notificationPermissionStatus: () async => true,
    );
    Future<String> code(String at) async {
      try {
        await service.schedule(
          title: 'Test',
          body: '',
          at: at,
          repeat: 'none',
          conversationId: 7,
        );
        return 'none';
      } on AgentReminderException catch (error) {
        return error.code;
      }
    }

    expect(await code('2026-09-26T09:00:00+02:00'), 'past_time');
    expect(await code('2028-09-27T09:00:00+02:00'), 'time_too_far');
    final linux = AgentReminderService(
      channelName: () => 'Reminders',
      channelDescription: () => 'Test reminders',
      notifications: _FakeNotifications(),
      platform: TargetPlatform.linux,
    );
    expect(
      () => linux.list(),
      throwsA(
        isA<AgentReminderException>().having(
          (error) => error.code,
          'code',
          'unsupported_on_platform',
        ),
      ),
    );
  });

  test(
    'immediate notification respects the agent notification switch',
    () async {
      final fake = _FakeNotifications();
      final service = AgentReminderService(
        channelName: () => 'Reminders',
        channelDescription: () => 'Test reminders',
        notifications: fake,
        platform: TargetPlatform.android,
        enabled: () => false,
      );
      final shown = await service.notify(
        title: 'Done',
        body: 'Ready',
        conversationId: 42,
      );
      expect(shown, isFalse);
      expect(fake.requests, isEmpty);
    },
  );
}
