// SPDX-License-Identifier: MIT
import 'dart:isolate';
import 'dart:ui';

import 'package:flutter_local_notifications/flutter_local_notifications.dart';

import '../../core/async/bounded.dart';
import '../../core/config/interaction_budgets.dart';
import '../agent/agent_run_notification_ids.dart';
import '../logging/log_events.dart';
import 'agent_permission_notification.dart';

const _portName = 'unboundchat.agent_permission_notification.v1';

/// Keeps background actions on the process-owned engine. A headless callback
/// must never build a second provider container or open another database.
final class AgentNotificationActionBridge {
  AgentNotificationActionBridge(this._answer);

  final Future<void> Function(String actionId, int? notificationId) _answer;
  ReceivePort? _port;

  void start() {
    if (_port != null) return;
    final port = ReceivePort();
    // The current graph owns delivery. A retired engine can leave its name
    // behind; its later dispose must not remove this replacement's port.
    IsolateNameServer.removePortNameMapping(_portName);
    if (!IsolateNameServer.registerPortWithName(port.sendPort, _portName)) {
      port.close();
      throw StateError('Agent notification action owner already registered');
    }
    _port = port;
    port.listen((message) {
      if (message is! List ||
          message.length != 3 ||
          message[0] is! String ||
          (message[1] != null && message[1] is! int) ||
          message[2] is! SendPort) {
        return;
      }
      final reply = message[2] as SendPort;
      runDetachedAction(
        event: LogEvents.agentRunNotificationFailed,
        action: () async {
          try {
            await _answer(message[0] as String, message[1] as int?);
          } finally {
            reply.send(true);
          }
        },
      );
    });
  }

  void dispose() {
    final port = _port;
    if (port == null) return;
    if (IsolateNameServer.lookupPortByName(_portName) == port.sendPort) {
      IsolateNameServer.removePortNameMapping(_portName);
    }
    port.close();
    _port = null;
  }
}

/// False means there is no live engine; a timed-out handoff stays unknown.
Future<bool?> forwardAgentNotificationAction(
  NotificationResponse response,
) async {
  final action = AgentPermissionNotificationBinding.parse(response.actionId);
  if (action == null ||
      response.id !=
          agentRunAttentionNotificationId(action.binding.runSyncId)) {
    return false;
  }
  final owner = IsolateNameServer.lookupPortByName(_portName);
  if (owner == null) return false;
  final reply = ReceivePort();
  try {
    owner.send([response.actionId, response.id, reply.sendPort]);
    return await boundedOr<bool?>(
      reply.first.then((value) => value == true),
      fallback: null,
      within: InteractionBudgets.provider,
      onFailure: LogEvents.agentRunNotificationCleanupDegraded,
    );
  } finally {
    reply.close();
  }
}

/// Registered with flutter_local_notifications, including in release builds.
@pragma('vm:entry-point')
void agentNotificationActionBackground(NotificationResponse response) async {
  final action = AgentPermissionNotificationBinding.parse(response.actionId);
  if (action == null ||
      response.id !=
          agentRunAttentionNotificationId(action.binding.runSyncId)) {
    return;
  }
  final delivered = await forwardAgentNotificationAction(response);
  if (delivered == false) {
    // A dead process has no live permission wait. Never replay a grant later.
    await boundedOr<void>(
      FlutterLocalNotificationsPlugin().cancel(
        id: agentRunAttentionNotificationId(action.binding.runSyncId),
      ),
      fallback: null,
      within: InteractionBudgets.storage,
      onFailure: LogEvents.agentRunNotificationCleanupDegraded,
    );
  }
}
