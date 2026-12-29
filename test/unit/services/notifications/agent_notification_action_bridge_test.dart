// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/services/agent/agent_run_notification_ids.dart';
import 'package:unboundchat/services/notifications/agent_notification_action_bridge.dart';
import 'package:unboundchat/services/notifications/agent_permission_notification.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'headless action reaches live engine without an activity or new container',
    () async {
      final now = DateTime.now();
      final metadata = {
        agentPermissionsMetadataKey: AgentPermissionState(
          askFirst: AgentPermissionCategory.values.toSet(),
          pendingRequests: [
            AgentPermissionRequest(
              category: AgentPermissionCategory.urlFetch,
              capabilityName: 'agent_fetch_url',
              requestedAt: now,
            ),
          ],
        ).toJson(),
      };
      final run = AgentRun(
        id: 1,
        syncId: 'run',
        title: '',
        query: '',
        runType: 'agent_v2',
        status: AgentRunStatus.running,
        progressLabel: 'waiting_for_permission',
        metadata: jsonEncode(metadata),
        createdAt: now,
        updatedAt: now,
        localRevision: 0,
        pendingSync: false,
        isDeleted: false,
      );
      final action = AgentPermissionNotificationBinding.fromRun(
        run,
        metadata,
      )!.actionId(allow: true);
      final received = <String>[];
      final bridge = AgentNotificationActionBridge((id, notificationId) async {
        expect(notificationId, agentRunAttentionNotificationId('run'));
        received.add(id);
      });
      addTearDown(bridge.dispose);
      bridge.start();
      final response = NotificationResponse(
        id: agentRunAttentionNotificationId('run'),
        actionId: action,
        notificationResponseType:
            NotificationResponseType.selectedNotificationAction,
      );
      expect(await forwardAgentNotificationAction(response), isTrue);
      expect(received, [action]);
      bridge.dispose();
      expect(
        await forwardAgentNotificationAction(response),
        isFalse,
        reason: 'no engine means no replayed grant',
      );
    },
  );

  test(
    'a replacement owns taps even after the retired service disposes',
    () async {
      final owners = <String>[];
      final retired = AgentNotificationActionBridge(
        (_, _) async => owners.add('retired'),
      );
      final replacement = AgentNotificationActionBridge(
        (_, _) async => owners.add('current'),
      );
      addTearDown(retired.dispose);
      addTearDown(replacement.dispose);
      retired.start();
      replacement.start();
      retired.dispose();
      final encoded = base64Url.encode(
        utf8.encode(
          jsonEncode(['run', 'a' * 64, DateTime.now().microsecondsSinceEpoch]),
        ),
      );
      final response = NotificationResponse(
        id: agentRunAttentionNotificationId('run'),
        actionId: '${AgentPermissionNotificationBinding.prefix}allow:$encoded',
        notificationResponseType:
            NotificationResponseType.selectedNotificationAction,
      );
      expect(await forwardAgentNotificationAction(response), isTrue);
      expect(owners, ['current']);
    },
  );

  test('bad or ordinary actions are not forwarded', () async {
    expect(
      await forwardAgentNotificationAction(
        const NotificationResponse(
          actionId: 'unknown',
          notificationResponseType:
              NotificationResponseType.selectedNotificationAction,
        ),
      ),
      isFalse,
    );
  });
}
