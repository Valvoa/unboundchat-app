// SPDX-License-Identifier: MIT
import 'dart:convert';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';

import '../../core/local_data/local_data_identity.dart';

/// Device-native ownership evidence. Portable task rows never contain this
/// payload or the OS notification ID; taps resolve [taskUuid] in [owner].
final class TaskReminderBinding {
  const TaskReminderBinding({
    required this.owner,
    required this.taskUuid,
    required this.localId,
    required this.revision,
    required this.intentHash,
  });

  static String ownerFor(LocalDataIdentity identity) =>
      identity.namespace ?? 'guest';

  final String owner;
  final String taskUuid;
  final int localId;
  final int revision;
  final String intentHash;

  String get payload =>
      'taskV2:$owner:$taskUuid:$localId:$revision:$intentHash';

  static TaskReminderBinding? parse(String? payload) {
    if (payload == null || payload.length > 512) return null;
    final parts = payload.split(':');
    if (parts.length != 6 || parts.first != 'taskV2') return null;
    if (parts[1] != 'guest' && !RegExp(r'^[0-9a-f]{64}$').hasMatch(parts[1])) {
      return null;
    }
    if (!RegExp(
          r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$',
        ).hasMatch(parts[2]) ||
        !RegExp(r'^[1-9][0-9]{0,18}$').hasMatch(parts[3]) ||
        !RegExp(r'^[0-9]{1,19}$').hasMatch(parts[4]) ||
        !RegExp(r'^[0-9a-f]{64}$').hasMatch(parts[5])) {
      return null;
    }
    final id = int.tryParse(parts[3]);
    final revision = int.tryParse(parts[4]);
    if (id == null || revision == null || revision < 0) return null;
    return TaskReminderBinding(
      owner: parts[1],
      taskUuid: parts[2],
      localId: id,
      revision: revision,
      intentHash: parts[5],
    );
  }
}

/// Account-bound native route. Original copy lives only in secure storage.
/// V1 is read for upgrade compatibility; new native payloads contain IDs only.
final class ChatReminderBinding {
  const ChatReminderBinding({
    required this.owner,
    required this.conversationId,
    required this.title,
    required this.body,
    this.at,
    this.repeat = 'none',
    this.isTask = false,
    this.reminderId = 0,
  });
  final int reminderId;
  final bool isTask;
  final String owner;
  final int? conversationId;
  final String title;
  final String body;
  final String? at;
  final String repeat;
  String get payload =>
      'chatReminderV2:${jsonEncode([owner, conversationId, reminderId, isTask])}';

  /// Private receipt, never passed to the notifications plugin.
  String get privateReceipt =>
      'chatReminderV1:${jsonEncode([owner, conversationId, title, body, at, repeat, isTask])}';
  static ChatReminderBinding? parse(String? payload) {
    try {
      if (payload?.startsWith('chatReminderV2:') == true) {
        final raw = payload!.substring('chatReminderV2:'.length);
        // Reuse V1 validation for account and target fields.
        final values = jsonDecode(raw);
        if (values is! List ||
            values.length != 4 ||
            values[2] is! int ||
            (values[2] as int) < 0 ||
            values[3] is! bool) {
          return null;
        }
        final binding = parse(
          'chatReminderV1:${jsonEncode([values[0], values[1], '', '', null, 'none', values[3]])}',
        );
        if (binding == null) return null;
        return ChatReminderBinding(
          owner: binding.owner,
          conversationId: binding.conversationId,
          title: '',
          body: '',
          isTask: binding.isTask,
          reminderId: values[2] as int,
        );
      }
      const prefix = 'chatReminderV1:';
      if (payload == null || !payload.startsWith(prefix)) return null;
      final values = jsonDecode(payload.substring(prefix.length));
      if (values is! List ||
          values.length != 7 ||
          values[0] is! String ||
          (values[0] != 'guest' &&
              !RegExp(r'^[0-9a-f]{64}$').hasMatch(values[0] as String)) ||
          (values[1] != null &&
              (values[1] is! int || (values[1] as int) < 1)) ||
          values[2] is! String ||
          values[3] is! String ||
          (values[4] != null && values[4] is! String) ||
          values[6] is! bool ||
          !['none', 'daily', 'weekly'].contains(values[5])) {
        return null;
      }
      return ChatReminderBinding(
        owner: values[0] as String,
        conversationId: values[1] as int?,
        title: values[2] as String,
        body: values[3] as String,
        at: values[4] as String?,
        repeat: values[5] as String,
        isTask: values[6] as bool,
      );
    } on FormatException catch (_, stack) {
      AppLogger.instance.event(
        LogEvents.agentRunNotificationRouteFailed,
        error: const FormatException('invalid_reminder_receipt'),
        stackTrace: stack,
      );
      return null;
    }
  }

  static int? target(String? payload, String owner) {
    final binding = parse(payload);
    return binding?.owner == owner ? binding?.conversationId : null;
  }
}
