// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/services/agent/agent_run_notification_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'a failed processing item does not poison later notifications',
    () async {
      final runs = StreamController<List<AgentRun>>(sync: true);
      final payloads = <String>[];
      var failNextDecode = true;
      final service = AgentRunNotificationService(
        runs: runs.stream,
        decodeMetadata: (_) {
          if (failNextDecode) {
            failNextDecode = false;
            throw StateError('injected decode failure');
          }
          return const <String, dynamic>{};
        },
        notify: (_, _, payload) async => payloads.add(payload),
        isForeground: () => false,
        isSupportedPlatform: () => true,
      );
      await service.initialize();

      runs.add([_run(AgentRunStatus.running)]);
      await service.flushPendingNotifications();

      runs.add([_run(AgentRunStatus.running)]);
      await service.flushPendingNotifications();
      runs.add([_run(AgentRunStatus.completed)]);
      await service.flushPendingNotifications();

      expect(payloads, ['agentRun:sync-1']);

      await service.dispose();
      await runs.close();
    },
  );
}

AgentRun _run(AgentRunStatus status) {
  final now = DateTime.utc(2026, 1, 1);
  return AgentRun(
    id: 1,
    title: 'Run 1',
    query: 'Sanitized request',
    runType: 'research',
    status: status,
    createdAt: now,
    updatedAt: now,
    syncId: 'sync-1',
    localRevision: 0,
    pendingSync: false,
    isDeleted: false,
  );
}
