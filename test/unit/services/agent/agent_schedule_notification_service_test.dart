// SPDX-License-Identifier: MIT
import 'package:flutter/foundation.dart' show TargetPlatform;
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:timezone/timezone.dart' as tz;
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_schedule_repository.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/features/agent/data/providers/agent_runtime_provider.dart';
import 'package:unboundchat/services/agent/agent_schedule_notification_service.dart';
import 'package:unboundchat/services/agent/runtime/schedule/schedule_provider.dart';

import '../../../helpers/test_database.dart';

class _AndroidNotifications extends Mock
    implements AndroidFlutterLocalNotificationsPlugin {
  bool exact = false;
  @override
  Future<bool?> canScheduleExactNotifications() async => exact;
}

class _Notifications extends Mock implements FlutterLocalNotificationsPlugin {
  final android = _AndroidNotifications();
  @override
  T? resolvePlatformSpecificImplementation<
    T extends FlutterLocalNotificationsPlatform
  >() => android is T ? android as T : null;

  final pending = <PendingNotificationRequest>[];
  final canceled = <int>[];
  final shown = <int>[];
  final shownTitles = <String?>[];
  final shownBodies = <String?>[];
  int pendingQueries = 0;
  bool failPendingOnce = false;
  AndroidScheduleMode? mode;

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
    mode = androidScheduleMode;
    pending.add(PendingNotificationRequest(id, title, body, payload));
  }

  @override
  Future<List<PendingNotificationRequest>> pendingNotificationRequests() async {
    pendingQueries++;
    if (failPendingOnce) {
      failPendingOnce = false;
      throw StateError('plugin unavailable');
    }
    return pending;
  }

  @override
  Future<void> cancel({required int id, String? tag}) async {
    canceled.add(id);
    pending.removeWhere((request) => request.id == id);
  }

  @override
  Future<void> show({
    required int id,
    String? title,
    String? body,
    NotificationDetails? notificationDetails,
    String? payload,
  }) async {
    shown.add(id);
    shownTitles.add(title);
    shownBodies.add(body);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  for (final exact in [false, true]) {
    test('schedules and cancels its own range, exact access=$exact', () async {
      SharedPreferences.setMockInitialValues({});
      final repository = AgentScheduleRepository(
        preferences: await SharedPreferences.getInstance(),
        identity: const LocalDataIdentity.guest(),
      );
      final created = await repository.create(
        conversationId: 4,
        conversationSyncId: null,
        title: 'Brief',
        prompt: 'Summarize today',
        rule: const AgentScheduleRule.daily(time: '07:30'),
        timezone: 'Europe/Zagreb',
        now: DateTime.utc(2026, 9, 26),
      );
      final fake = _Notifications()..android.exact = exact;
      var anonymous = false;
      fake.pending.add(
        const PendingNotificationRequest(123, 'Other', '', null),
      );
      final service = AgentScheduleNotificationService(
        notifications: fake,
        platform: TargetPlatform.android,
        channelName: () => 'Scheduled tasks',
        channelDescription: () => 'Task reminders',
        titleFor: (_) => 'Scheduled task ready',
        bodyFor: (item) => 'Tap to run ${item.title}',
        blockedTitle: () => 'Needs your input',
        genericTitle: () => 'New activity',
        genericBody: () => 'Open UnboundChat to see it.',
        contentIsAnonymous: () => anonymous,
      );
      await service.sync([created], now: DateTime.utc(2026, 9, 26));
      expect(
        fake.mode,
        exact
            ? AndroidScheduleMode.exactAllowWhileIdle
            : AndroidScheduleMode.inexactAllowWhileIdle,
      );
      expect(fake.pending.length, 2);
      expect(fake.pending.last.payload, 'agentSchedule:${created.id}');
      anonymous = true;
      await service.sync([created], now: DateTime.utc(2026, 9, 26));
      expect(fake.pending.last.title, 'New activity');
      expect(fake.pending.last.body, 'Open UnboundChat to see it.');
      final scheduledId = fake.pending.last.id;
      fake.pending.removeLast(); // The OS has delivered it already.
      final blocked = await repository.recordRun(
        created.id,
        outcome: 'blocked:budget',
        now: DateTime.utc(2026, 9, 27),
      );
      await service.notifyBlocked(blocked);
      expect(fake.shownTitles.single, 'New activity');
      expect(fake.shownBodies.single, 'Open UnboundChat to see it.');
      fake.canceled.clear();
      await service.sync([blocked], now: DateTime.utc(2026, 9, 28));
      expect(fake.canceled, contains(scheduledId));
      expect(fake.canceled, isNot(contains(fake.shown.single)));
      anonymous = false;
      await service.sync(
        [blocked],
        now: DateTime.utc(2026, 9, 28),
        refreshAttention: true,
      );
      expect(fake.shownTitles.last, 'Needs your input');
      expect(fake.shownBodies.last, 'Brief');
      await service.sync([], now: DateTime.utc(2026, 9, 26));
      expect(fake.pending.single.id, 123);
      expect(fake.canceled, contains(fake.shown.last));
    });
  }

  test('cutover cancels only legacy alerts once', () async {
    final db = createTestDatabase();
    addTearDown(db.close);
    final fake = _Notifications();
    fake.pending.addAll(const [
      PendingNotificationRequest(0x60000001, 'Old', '', 'agentSchedule:old'),
      PendingNotificationRequest(
        0x70000001,
        'Old blocked',
        '',
        'agentSchedule:old',
      ),
      PendingNotificationRequest(0x50000001, 'Cron', '', 'agentCron:new:1'),
      PendingNotificationRequest(123, 'Other', '', null),
    ]);
    final cleanup = LegacyAgentScheduleNotificationCleanup(
      db,
      notifications: fake,
      platform: TargetPlatform.android,
    );
    expect(await cleanup.run(), 2);
    expect(fake.canceled, [0x60000001, 0x70000001]);
    expect(fake.pending.map((item) => item.id), [0x50000001, 123]);
    fake.canceled.clear();
    expect(await cleanup.run(), 0);
    expect(fake.canceled, isEmpty);
    expect(fake.pendingQueries, 1);
  });

  test(
    'plugin failure leaves migration provider usable and retries next run',
    () async {
      SharedPreferences.setMockInitialValues({});
      final db = createTestDatabase();
      addTearDown(db.close);
      final legacy = AgentScheduleRepository(
        preferences: await SharedPreferences.getInstance(),
        identity: const LocalDataIdentity.guest(),
      );
      final fake = _Notifications()..failPendingOnce = true;
      fake.pending.add(
        const PendingNotificationRequest(
          0x60000001,
          'Old',
          '',
          'agentSchedule:old',
        ),
      );
      final cleanup = LegacyAgentScheduleNotificationCleanup(
        db,
        notifications: fake,
        platform: TargetPlatform.android,
      );
      final container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWith((_) => db),
          runtimeV2DataMigrationProvider.overrideWith((_) async {}),
          agentScheduleRepositoryProvider.overrideWith((_) async => legacy),
          legacyScheduleNotificationCleanupProvider.overrideWith(
            (_) => cleanup,
          ),
        ],
      );
      addTearDown(container.dispose);
      await container.read(runtimeScheduleMigrationProvider.future);
      expect(
        (await db.select(db.appDataMigrations).get()).any(
          (row) =>
              row.migrationKey == LegacyAgentScheduleNotificationCleanup.key,
        ),
        isFalse,
      );
      expect(fake.pendingQueries, 1);
      await container.refresh(runtimeScheduleMigrationProvider.future);
      expect(fake.pendingQueries, 2);
      expect(fake.canceled, [0x60000001]);
      expect(
        (await db.select(db.appDataMigrations).get())
            .singleWhere(
              (row) =>
                  row.migrationKey ==
                  LegacyAgentScheduleNotificationCleanup.key,
            )
            .status,
        'completed',
      );
    },
  );
}
