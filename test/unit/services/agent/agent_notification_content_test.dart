// SPDX-License-Identifier: MIT
import 'dart:async';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/services/agent/agent_run_notification_service.dart';
import 'package:unboundchat/services/notifications/notification_content_settings.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('agent notices hide titles and chat taps reject garbage', () async {
    final runs = StreamController<List<AgentRun>>(sync: true);
    final taps = StreamController<String?>(sync: true);
    final notices = <String>[];
    final opened = <int>[];
    final service = AgentRunNotificationService(
      runs: runs.stream,
      decodeMetadata: (_) => {},
      notify: (title, body, payload) async => notices.add('$title|$body'),
      notificationTapPayloads: taps.stream,
      isForeground: () => false,
      isSupportedPlatform: () => true,
      contentVisibility: () => NotificationContentVisibility.anonymous,
    );
    final sub = service.tappedConversationIds.listen(opened.add);
    await service.initialize();
    for (final status in [AgentRunStatus.running, AgentRunStatus.completed]) {
      final now = DateTime.utc(2026);
      runs.add([
        AgentRun(
          id: 1,
          title: 'Private run',
          query: 'Private query',
          runType: 'research',
          status: status,
          createdAt: now,
          updatedAt: now,
          syncId: 'one',
          localRevision: 0,
          pendingSync: false,
          isDeleted: false,
        ),
      ]);
      await service.flushPendingNotifications();
    }
    expect(notices, ['New activity|Open UnboundChat to see it.']);
    for (final payload in [
      'chat:42',
      'chat:-1',
      'chat:0',
      'chat:1x',
      'chat:',
      'chat: 2',
      'garbage',
      null,
    ]) {
      taps.add(payload);
    }
    await Future<void>.delayed(Duration.zero);
    expect(opened, [42]);
    await sub.cancel();
    await service.dispose();
    await runs.close();
    await taps.close();
  });
}
