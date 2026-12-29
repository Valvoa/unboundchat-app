// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/features/chat/domain/repositories/message_repository.dart';
import 'package:unboundchat/services/agent/agent_run_notification_service.dart';
import 'package:unboundchat/services/agent/runtime/schedule/schedule_notifier.dart';

class _Job extends Mock implements AgentScheduleJob {}

class _Occurrence extends Mock implements AgentScheduleOccurrence {}

class _Notifications extends Fake implements FlutterLocalNotificationsPlugin {
  DidReceiveNotificationResponseCallback? tap;
  String? payload;
  @override
  Future<bool?> initialize({
    required InitializationSettings settings,
    DidReceiveNotificationResponseCallback? onDidReceiveNotificationResponse,
    DidReceiveBackgroundNotificationResponseCallback?
    onDidReceiveBackgroundNotificationResponse,
  }) async {
    tap = onDidReceiveNotificationResponse;
    return true;
  }

  @override
  Future<void> show({
    required int id,
    String? title,
    String? body,
    NotificationDetails? notificationDetails,
    String? payload,
  }) async {
    this.payload = payload;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'scheduled delivery saves a shared message tap and installs its callback',
    () async {
      final plugin = _Notifications();
      final targets = <SearchNavigationTarget>[];
      final service = AgentRunNotificationService(
        runs: const Stream.empty(),
        decodeMetadata: (_) => {},
        notify: (_, _, _) async {},
        isSupportedPlatform: () => true,
      );
      final subscription = service.tappedMessageTargets.listen(targets.add);
      await service.initialize();
      final job = _Job();
      final occurrence = _Occurrence();
      when(() => job.conversationId).thenReturn(42);
      when(() => occurrence.id).thenReturn(1);
      final notifier = LocalScheduleDeliveryNotifier(
        title: () => 'New activity',
        body: (_) => 'Open the chat',
        notifications: plugin,
      );
      await notifier.notify(job: job, occurrence: occurrence, messageId: 7);
      expect(plugin.payload, 'chat:42:7');
      expect(plugin.tap, isNotNull);
      plugin.tap!(
        NotificationResponse(
          notificationResponseType:
              NotificationResponseType.selectedNotification,
          payload: plugin.payload,
        ),
      );
      await Future<void>.delayed(Duration.zero);
      expect(targets, hasLength(1));
      expect(
        (targets.single.conversationId, targets.single.messageId),
        (42, 7),
      );
      await subscription.cancel();
      await service.dispose();
    },
  );
}
