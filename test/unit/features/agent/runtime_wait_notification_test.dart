// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:drift/drift.dart' show Value;
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';
import 'package:unboundchat/l10n/app_localizations_ru.dart';
import 'package:unboundchat/services/agent/agent_run_notification_service.dart';
import 'package:unboundchat/services/app_lifecycle_service.dart';
import 'package:unboundchat/services/background/background_streaming_service.dart';

class _Lifecycle extends Mock implements AppLifecycleService {}

class _Foreground implements ForegroundStreamingTaskClient {
  bool running = false;
  String? text;
  @override
  Future<bool> get isRunning async => running;
  @override
  void setEngineTeardownHandler(Future<bool> Function() handler) {}
  @override
  Future<void> setEngineOwner(bool active) async {}
  @override
  Future<void> start({
    required String notificationTitle,
    required String notificationText,
    String? cancellationKey,
  }) async {
    running = true;
    text = notificationText;
  }

  @override
  Future<void> update({
    required String notificationTitle,
    required String notificationText,
    String? cancellationKey,
  }) async {
    text = notificationText;
  }

  @override
  Future<void> stop() async {
    running = false;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  for (final (kind, expected) in [
    ('approval', 'Waiting for you: approve access'),
    ('question', 'Waiting for you: answer the question'),
    ('takeover', 'Waiting for you: take over the browser'),
    ('confirmation', 'Waiting for you: confirm the action'),
  ]) {
    test('background alert and ongoing text name $kind', () async {
      final runs = StreamController<List<AgentRun>>(sync: true);
      final bodies = <String>[];
      final service = AgentRunNotificationService(
        runs: runs.stream,
        decodeMetadata: (value) =>
            value == null ? {} : jsonDecode(value) as Map<String, dynamic>,
        localizations: AppLocalizationsEn.new,
        notify: (_, body, _) async {
          bodies.add(body);
        },
        isForeground: () => false,
        isSupportedPlatform: () => true,
      );
      await service.initialize();
      runs.add([_run(null)]);
      await service.flushPendingNotifications();
      runs.add([_run(kind)]);
      await service.flushPendingNotifications();
      expect(bodies, [expected]);
      await service.dispose();
      await runs.close();

      final foreground = _Foreground();
      final background = BackgroundStreamingService(
        lifecycle: _Lifecycle(),
        foregroundTaskClient: foreground,
        isAndroid: true,
        localizations: AppLocalizationsEn.new,
      );
      final lease = await background.acquireStreamingLease(
        key: 'test',
        conversationId: 7,
      );
      await background.updateAgentRunWaits({7: kind});
      expect(foreground.text, expected);
      expect(foreground.running, isTrue);
      final other = await background.acquireStreamingLease(
        key: 'other',
        conversationId: 8,
        notificationText: 'Other task is working',
      );
      expect(foreground.text, 'Other task is working');
      await other.release();
      expect(foreground.text, expected);
      await background.updateAgentRunWaits({});
      expect(foreground.text, isNot(expected));
      await lease.release();
      await background.dispose();
    });
  }

  test('failed watchdog stop does not claim a saved summary', () async {
    final runs = StreamController<List<AgentRun>>(sync: true);
    final bodies = <String>[];
    final service = AgentRunNotificationService(
      runs: runs.stream,
      decodeMetadata: (value) =>
          value == null ? {} : jsonDecode(value) as Map<String, dynamic>,
      localizations: AppLocalizationsEn.new,
      notify: (_, body, _) async => bodies.add(body),
      isForeground: () => false,
      isSupportedPlatform: () => true,
    );
    await service.initialize();
    runs.add([_run(null)]);
    await service.flushPendingNotifications();
    runs.add([
      _run(null).copyWith(
        status: AgentRunStatus.failed,
        metadata: const Value(
          '{"agentRuntimeVersion":2,"statusReason":"watchdogSettled",'
          '"v2ToolCallCount":1}',
        ),
      ),
    ]);
    await service.flushPendingNotifications();
    expect(bodies, [AppLocalizationsEn().agentRuntimeTimeCapNoSummary]);
    await service.dispose();
    await runs.close();
  });

  test('wait text follows the effective app language', () async {
    final foreground = _Foreground();
    final background = BackgroundStreamingService(
      lifecycle: _Lifecycle(),
      foregroundTaskClient: foreground,
      isAndroid: true,
      localizations: AppLocalizationsRu.new,
    );
    final lease = await background.acquireStreamingLease(
      key: 'test',
      conversationId: 7,
    );
    await background.updateAgentRunWaits({7: 'question'});
    expect(foreground.text, 'Ждёт вас: ответьте на вопрос');
    await lease.release();
    await background.dispose();
  });
}

AgentRun _run(String? wait) => AgentRun(
  id: 41,
  syncId: 'run-41',
  conversationId: 7,
  title: 'Task',
  query: '',
  runType: 'agent_v2',
  status: AgentRunStatus.running,
  metadata: jsonEncode({'agentRuntimeVersion': 2, 'userWait': wait}),
  createdAt: DateTime.utc(2026),
  updatedAt: DateTime.utc(2026),
  localRevision: 0,
  pendingSync: false,
  isDeleted: false,
);
