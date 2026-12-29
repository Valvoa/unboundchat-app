// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/services/agent/agent_orchestrator_models.dart';
import 'package:unboundchat/services/agent/agent_run_notification_service.dart';
import 'package:unboundchat/services/agent/task_reminder_binding.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'account-bound reminder taps cannot open another account chat',
    () async {
      final taps = StreamController<String?>(sync: true);
      var owner = 'a' * 64;
      final opened = <int>[];
      final service = AgentRunNotificationService(
        runs: const Stream<List<AgentRun>>.empty(),
        decodeMetadata: (_) => {},
        notify: (_, _, _) async {},
        notificationTapPayloads: taps.stream,
        reminderOwner: () => owner,
        isSupportedPlatform: () => true,
      );
      final subscription = service.tappedConversationIds.listen(opened.add);
      await service.initialize();
      final receipt = ChatReminderBinding(
        owner: owner,
        conversationId: 42,
        title: 'Secret',
        body: 'Notes',
      ).payload;
      taps.add(receipt);
      await Future<void>.delayed(Duration.zero);
      expect(opened, [42]);
      owner = 'b' * 64;
      taps.add(receipt);
      await Future<void>.delayed(Duration.zero);
      expect(opened, [42]);
      await subscription.cancel();
      await service.dispose();
      await taps.close();
    },
  );

  test(
    'attention notification reads renamed conversation at delivery time',
    () async {
      final runs = StreamController<List<AgentRun>>(sync: true);
      final titles = <String>[];
      var title = 'New Chat';
      final service = AgentRunNotificationService(
        runs: runs.stream,
        decodeMetadata: (_) => {},
        resolveConversationTitle: (id) async {
          expect(id, 7);
          return title;
        },
        notify: (title, body, payload) async {
          titles.add(title);
        },
        isForeground: () => false,
        isSupportedPlatform: () => true,
      );
      await service.initialize();
      runs.add([
        _run(
          id: 1,
          status: AgentRunStatus.running,
          title: 'New Chat',
          conversationId: 7,
        ),
      ]);
      await service.flushPendingNotifications();
      title = 'New Browser Testing';
      runs.add([
        _run(
          id: 1,
          status: AgentRunStatus.running,
          title: 'New Chat',
          conversationId: 7,
          progressLabel: AgentOrchestratorProgress.waitingForFeedback,
        ),
      ]);
      await service.flushPendingNotifications();
      expect(titles, ['New Browser Testing']);
      await service.dispose();
      await runs.close();
    },
  );

  for (final stored in ['Saved run', '']) {
    test('missing conversation title falls back safely ($stored)', () async {
      final runs = StreamController<List<AgentRun>>(sync: true);
      final titles = <String>[];
      final service = AgentRunNotificationService(
        runs: runs.stream,
        decodeMetadata: (_) => {},
        resolveConversationTitle: (_) async => '  ',
        untitledTitle: () => 'Agent run',
        notify: (title, body, payload) async {
          titles.add(title);
        },
        isForeground: () => false,
        isSupportedPlatform: () => true,
      );
      await service.initialize();
      runs.add([
        _run(
          id: 1,
          status: AgentRunStatus.running,
          title: stored,
          conversationId: 7,
        ),
      ]);
      await service.flushPendingNotifications();
      runs.add([
        _run(
          id: 1,
          status: AgentRunStatus.completed,
          title: stored,
          conversationId: 7,
        ),
      ]);
      await service.flushPendingNotifications();
      expect(titles, [stored.isEmpty ? 'Agent run' : stored]);
      await service.dispose();
      await runs.close();
    });
  }

  test('uses the stable UnboundChat Windows toast identity', () {
    expect(agentRunWindowsInitializationSettings.appName, 'UnboundChat');
    expect(
      agentRunWindowsInitializationSettings.appUserModelId,
      'unboundchat.UnboundChat',
    );
    expect(
      agentRunWindowsInitializationSettings.guid,
      '551D1A59-7CF7-4189-8106-BA0AC59AFBAB',
    );
  });

  test(
    'notifies once for background run transitions that need attention',
    () async {
      final runs = StreamController<List<AgentRun>>(sync: true);
      final notifications = <({String title, String body, String payload})>[];
      var isForeground = false;
      final service = AgentRunNotificationService(
        runs: runs.stream,
        decodeMetadata: (raw) => raw == null
            ? <String, dynamic>{}
            : Map<String, dynamic>.from(jsonDecode(raw) as Map),
        notify: (title, body, payload) async {
          notifications.add((title: title, body: body, payload: payload));
        },
        isForeground: () => isForeground,
        isSupportedPlatform: () => true,
      );
      await service.initialize();

      runs.add([
        _run(id: 1, status: AgentRunStatus.running),
        _run(id: 2, status: AgentRunStatus.running),
        _run(id: 3, status: AgentRunStatus.running),
        _run(id: 4, status: AgentRunStatus.running),
      ]);
      await service.flushPendingNotifications();
      expect(notifications, isEmpty, reason: 'the first emission only primes');

      runs.add([
        _run(id: 1, status: AgentRunStatus.completed),
        _run(id: 2, status: AgentRunStatus.running),
        _run(id: 3, status: AgentRunStatus.running),
        _run(id: 4, status: AgentRunStatus.running),
      ]);
      await service.flushPendingNotifications();
      expect(notifications, [
        (title: 'Run 1', body: 'Finished', payload: 'agentRun:sync-1'),
      ]);

      runs.add([
        _run(id: 1, status: AgentRunStatus.completed),
        _run(id: 2, status: AgentRunStatus.cancelled),
        _run(
          id: 3,
          status: AgentRunStatus.running,
          progressLabel: AgentOrchestratorProgress.waitingForPermission,
        ),
        _run(id: 4, status: AgentRunStatus.running),
      ]);
      await service.flushPendingNotifications();
      expect(notifications, hasLength(2));
      expect(notifications.last, (
        title: 'Run 3',
        body: 'Needs your input',
        payload: 'agentRun:sync-3',
      ));

      isForeground = true;
      runs.add([
        _run(id: 1, status: AgentRunStatus.completed),
        _run(id: 2, status: AgentRunStatus.cancelled),
        _run(
          id: 3,
          status: AgentRunStatus.running,
          progressLabel: AgentOrchestratorProgress.waitingForPermission,
        ),
        _run(id: 4, status: AgentRunStatus.failed),
      ]);
      await service.flushPendingNotifications();
      expect(
        notifications,
        hasLength(2),
        reason: 'foreground suppresses alerts',
      );

      isForeground = false;
      runs.add([
        _run(id: 1, status: AgentRunStatus.completed),
        _run(id: 2, status: AgentRunStatus.cancelled),
        _run(
          id: 3,
          status: AgentRunStatus.running,
          progressLabel: AgentOrchestratorProgress.waitingForPermission,
        ),
        _run(id: 4, status: AgentRunStatus.failed),
      ]);
      await service.flushPendingNotifications();
      expect(
        notifications,
        hasLength(2),
        reason: 'identical states do not notify again',
      );

      await service.dispose();
      await runs.close();
    },
  );

  test('emits only valid agent-run notification tap payloads', () async {
    final tapPayloads = StreamController<String?>(sync: true);
    final tappedSyncIds = <String>[];
    final service = AgentRunNotificationService(
      runs: const Stream<List<AgentRun>>.empty(),
      decodeMetadata: (_) => const <String, dynamic>{},
      notify: (_, _, _) async {},
      notificationTapPayloads: tapPayloads.stream,
      isSupportedPlatform: () => true,
    );
    final subscription = service.tappedRunSyncIds.listen(tappedSyncIds.add);
    await service.initialize();

    tapPayloads
      ..add('agentRun:sync-42')
      ..add(null)
      ..add('')
      ..add('chat:sync-42')
      ..add('agentRun:')
      ..add('agentRun:unsafe value')
      ..add('agentRun:sync:extra');
    await Future<void>.delayed(Duration.zero);

    expect(tappedSyncIds, ['sync-42']);

    await subscription.cancel();
    await service.dispose();
    await tapPayloads.close();
  });

  test('routes only valid scheduled task tap IDs', () async {
    final tapPayloads = StreamController<String?>(sync: true);
    final tappedScheduleIds = <String>[];
    final service = AgentRunNotificationService(
      runs: const Stream<List<AgentRun>>.empty(),
      decodeMetadata: (_) => const <String, dynamic>{},
      notify: (_, _, _) async {},
      notificationTapPayloads: tapPayloads.stream,
      isSupportedPlatform: () => true,
    );
    final subscription = service.tappedScheduleIds.listen(
      tappedScheduleIds.add,
    );
    await service.initialize();
    tapPayloads
      ..add('agentSchedule:123e4567-e89b-42d3-a456-426614174000')
      ..add('agentSchedule:bad-id')
      ..add('agentSchedule:123e4567-e89b-42d3-a456-426614174000 extra');
    await Future<void>.delayed(Duration.zero);
    expect(tappedScheduleIds, ['123e4567-e89b-42d3-a456-426614174000']);
    await subscription.cancel();
    await service.dispose();
    await tapPayloads.close();
  });

  test('routes only valid saved-task reminder taps', () async {
    final taps = StreamController<String?>(sync: true);
    final service = AgentRunNotificationService(
      runs: const Stream<List<AgentRun>>.empty(),
      decodeMetadata: (_) => const <String, dynamic>{},
      notify: (_, _, _) async {},
      notificationTapPayloads: taps.stream,
      isSupportedPlatform: () => true,
    );
    final ids = <int>[];
    final subscription = service.tappedTaskIds.listen(ids.add);
    await service.initialize();
    taps
      ..add('task:7')
      ..add('task:0')
      ..add('task:bad');
    await Future<void>.delayed(Duration.zero);
    expect(ids, [7]);
    await subscription.cancel();
    await service.dispose();
    await taps.close();
  });

  test(
    'bound task taps resolve UUID to current local ID and reject refused graph',
    () async {
      final taps = StreamController<String?>(sync: true);
      const binding = TaskReminderBinding(
        owner: 'guest',
        taskUuid: '123e4567-e89b-42d3-a456-426614174000',
        localId: 7,
        revision: 2,
        intentHash:
            'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
      );
      var current = true;
      final seen = <TaskReminderBinding>[];
      final service = AgentRunNotificationService(
        runs: const Stream<List<AgentRun>>.empty(),
        decodeMetadata: (_) => {},
        notify: (_, _, _) async {},
        notificationTapPayloads: taps.stream,
        isSupportedPlatform: () => true,
        resolveTaskTarget: (captured) async {
          seen.add(captured);
          return current ? 42 : null;
        },
      );
      final ids = <int>[];
      final subscription = service.tappedTaskIds.listen(ids.add);
      try {
        await service.initialize();
        taps.add(binding.payload);
        await service.flushPendingNotifications();
        await Future<void>.delayed(Duration.zero);
        expect(ids, [42]);
        expect(seen.single.taskUuid, binding.taskUuid);
        current = false;
        taps.add(binding.payload);
        taps.add('taskV2:malformed');
        await service.flushPendingNotifications();
        await Future<void>.delayed(Duration.zero);
        expect(ids, [42]);
        expect(seen, hasLength(2));
      } finally {
        await subscription.cancel();
        await service.dispose();
        await taps.close();
      }
    },
  );

  test('does not post run notifications when disabled', () async {
    final runs = StreamController<List<AgentRun>>(sync: true);
    final notifications = <({String title, String body, String payload})>[];
    final service = AgentRunNotificationService(
      runs: runs.stream,
      decodeMetadata: (_) => const <String, dynamic>{},
      notify: (title, body, payload) async {
        notifications.add((title: title, body: body, payload: payload));
      },
      isForeground: () => false,
      isSupportedPlatform: () => true,
      notificationsEnabled: () => false,
    );
    await service.initialize();

    runs.add([_run(id: 1, status: AgentRunStatus.running)]);
    await service.flushPendingNotifications();
    runs.add([_run(id: 1, status: AgentRunStatus.completed)]);
    await service.flushPendingNotifications();

    expect(notifications, isEmpty);

    await service.dispose();
    await runs.close();
  });

  test('delivery logs only its surface for success and failure', () async {
    const secretTitle = 'PRIVATE_NOTIFICATION_TITLE_7f3a';
    final runs = StreamController<List<AgentRun>>(sync: true);
    final logLines = <String>[];
    AppLogger.instance.installSessionSink(logLines.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    var shouldFail = false;
    final service = AgentRunNotificationService(
      runs: runs.stream,
      decodeMetadata: (_) => const <String, dynamic>{},
      notify: (_, _, _) async {
        if (shouldFail) throw StateError('OS handoff failed');
      },
      isForeground: () => false,
      isSupportedPlatform: () => true,
    );
    await service.initialize();

    runs.add([
      _run(id: 10, status: AgentRunStatus.running, title: secretTitle),
    ]);
    await service.flushPendingNotifications();
    runs.add([
      _run(id: 10, status: AgentRunStatus.completed, title: secretTitle),
    ]);
    await service.flushPendingNotifications();

    shouldFail = true;
    runs.add([
      _run(id: 11, status: AgentRunStatus.running, title: secretTitle),
    ]);
    await service.flushPendingNotifications();
    runs.add([
      _run(id: 11, status: AgentRunStatus.completed, title: secretTitle),
    ]);
    await service.flushPendingNotifications();

    final deliveryLines = logLines
        .where((line) => line.contains('event=ui.notification_delivery.'))
        .toList();
    expect(deliveryLines, hasLength(2));
    expect(deliveryLines[0], contains('notification_delivery.ok'));
    expect(deliveryLines[1], contains('notification_delivery.degraded'));
    for (final line in deliveryLines) {
      expect(line, contains('surface=agent_run'));
      expect(line, isNot(contains(secretTitle)));
      expect(line, isNot(contains('Finished')));
      expect(line, isNot(contains('title=')));
      expect(line, isNot(contains('body=')));
    }

    await service.dispose();
    await runs.close();
  });
}

AgentRun _run({
  required int id,
  required AgentRunStatus status,
  String? progressLabel,
  String? title,
  int? conversationId,
}) {
  final now = DateTime.utc(2026, 1, 1);
  return AgentRun(
    id: id,
    title: title ?? 'Run $id',
    conversationId: conversationId,
    query: 'Sanitized request',
    runType: 'research',
    status: status,
    progressLabel: progressLabel,
    createdAt: now,
    updatedAt: now,
    syncId: 'sync-$id',
    localRevision: 0,
    pendingSync: false,
    isDeleted: false,
  );
}
