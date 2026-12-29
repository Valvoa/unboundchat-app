// SPDX-License-Identifier: MIT
import 'package:flutter/services.dart';

import '../../core/async/bounded.dart';
import '../../core/config/interaction_budgets.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';

/// The plugin reuses PendingIntents by notification ID and action index,
/// overwriting their extras. Cancel old tokens before replacing the buttons,
/// or a tap on the old notification could answer the next request instead.
Future<bool> prepareAgentPermissionNotificationActions(int id) async {
  const channel = MethodChannel('com.marko.unboundchat/streaming_engine');
  return boundedOr<bool>(
    channel
        .invokeMethod<bool>('invalidateNotificationActions', {'id': id})
        .then((prepared) {
          if (prepared != true) {
            AppLogger.instance.event(
              LogEvents.agentRunNotificationCleanupDegraded,
              fields: {'phase': LogValue.token('permission_action_tokens')},
            );
          }
          return prepared == true;
        }),
    fallback: false,
    within: InteractionBudgets.storage,
    onFailure: LogEvents.agentRunNotificationCleanupDegraded,
  );
}
