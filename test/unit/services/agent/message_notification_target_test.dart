// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/domain/repositories/message_repository.dart';
import 'package:unboundchat/services/agent/agent_run_notification_service.dart';
import 'package:unboundchat/services/app_lifecycle_service.dart';
import 'package:unboundchat/services/background/background_streaming_service.dart';
import 'package:unboundchat/services/notifications/notification_content_settings.dart';

class _Lifecycle extends Mock implements AppLifecycleService {}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('message taps accept only positive IDs and keep old chat taps', () {
    final target = BackgroundStreamingService.messageTargetFromPayload(
      'chat:42:7',
    )!;
    expect(
      (target.conversationId, target.messageId, target.query),
      (42, 7, ''),
    );
    expect(
      BackgroundStreamingService.messageTargetFromPayload('chat:42')?.messageId,
      isNull,
    );
    for (final payload in [
      null,
      '',
      'chat:0:7',
      'chat:42:0',
      'chat:42:-1',
      'chat:42:7:8',
      'chat:42:secret',
      'chat:999999999999999999999:7',
    ]) {
      expect(
        BackgroundStreamingService.messageTargetFromPayload(payload),
        isNull,
      );
    }
  });

  test(
    'cold tap is replayed once after the notification service starts',
    () async {
      BackgroundStreamingService.handleNotificationPayload('chat:42:7');
      final targets = <SearchNavigationTarget>[];
      final service = AgentRunNotificationService(
        runs: const Stream.empty(),
        decodeMetadata: (_) => {},
        notify: (_, _, _) async {},
        isSupportedPlatform: () => true,
      );
      final subscription = service.tappedMessageTargets.listen(targets.add);
      await service.initialize();
      await Future<void>.delayed(Duration.zero);
      BackgroundStreamingService.replayPendingNotificationTap();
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

  test(
    'ordinary reply notification carries its saved assistant message',
    () async {
      final lifecycle = _Lifecycle();
      when(() => lifecycle.isInBackground).thenReturn(true);
      final payloads = <String?>[];
      final service = BackgroundStreamingService(
        lifecycle: lifecycle,
        isAndroid: false,
        notificationInitializer: () async {},
        contentVisibility: () => NotificationContentVisibility.anonymous,
        notificationSink: (_, _, _, payload, _) async => payloads.add(payload),
      );
      await service.initialize();
      final lease = await service.acquireStreamingLease(
        key: 'chat:42',
        conversationId: 42,
      );
      await lease.release(showCompletionNotification: true, messageId: 7);
      expect(payloads, ['chat:42:7']);
    },
  );

  for (final missing in [false, true]) {
    test(
      'legacy cron tap resolves message ownership, missing=$missing',
      () async {
        final taps = StreamController<String?>();
        final targets = <SearchNavigationTarget>[];
        final service = AgentRunNotificationService(
          runs: const Stream.empty(),
          decodeMetadata: (_) => {},
          notify: (_, _, _) async {},
          isSupportedPlatform: () => true,
          notificationTapPayloads: taps.stream,
          resolveMessageTarget: (id) async {
            expect(id, 7);
            return missing
                ? null
                : const SearchNavigationTarget(
                    conversationId: 42,
                    messageId: 7,
                  );
          },
        );
        final subscription = service.tappedMessageTargets.listen(targets.add);
        await service.initialize();
        taps.add('agentCron:job-uuid:7');
        await Future<void>.delayed(Duration.zero);
        await service.flushPendingNotifications();
        await Future<void>.delayed(Duration.zero);
        expect(targets, hasLength(missing ? 0 : 1));
        if (!missing) {
          expect(
            (targets.single.conversationId, targets.single.messageId),
            (42, 7),
          );
        }
        await subscription.cancel();
        await service.dispose();
        await taps.close();
      },
    );
  }

  test('agent finish notification carries the saved answer ID', () async {
    final runs = StreamController<List<AgentRun>>(sync: true);
    final payloads = <String>[];
    final service = AgentRunNotificationService(
      runs: runs.stream,
      decodeMetadata: (_) => {},
      notify: (_, _, payload) async => payloads.add(payload),
      isForeground: () => false,
      isSupportedPlatform: () => true,
    );
    AgentRun run(AgentRunStatus status) => AgentRun(
      id: 1,
      title: 'Run',
      query: 'Synthetic request',
      runType: 'research',
      status: status,
      conversationId: 42,
      assistantMessageId: 7,
      syncId: 'run-1',
      createdAt: DateTime(2026),
      updatedAt: DateTime(2026),
      localRevision: 0,
      pendingSync: false,
      isDeleted: false,
    );
    await service.initialize();
    runs.add([run(AgentRunStatus.running)]);
    await service.flushPendingNotifications();
    runs.add([run(AgentRunStatus.completed)]);
    await service.flushPendingNotifications();
    expect(payloads, ['chat:42:7']);
    await service.dispose();
    await runs.close();
  });
}
