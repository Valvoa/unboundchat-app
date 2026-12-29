// SPDX-License-Identifier: MIT
part of '../agent_capability_kernel.dart';

AgentCapabilityResult _reminderFailure(AgentReminderException error) =>
    AgentCapabilityResult(
      data: {'error': error.code, 'hint': error.hint},
      error: error.hint,
    );

String _localIsoWithOffset(DateTime value) {
  final local = value.toLocal();
  final offset = local.timeZoneOffset;
  final sign = offset.isNegative ? '-' : '+';
  final absolute = offset.abs();
  final hours = absolute.inHours.toString().padLeft(2, '0');
  final minutes = (absolute.inMinutes % 60).toString().padLeft(2, '0');
  return '${local.toIso8601String()}$sign$hours:$minutes';
}

/// Reports the device's local time, timezone and weekday.
class AgentCurrentTimeCapability implements AgentCapabilityExecutor {
  @override
  AgentCapabilityDefinition get definition => const AgentCapabilityDefinition(
    name: 'agent_current_time',
    description:
        'Get the device local date, time, weekday, timezone offset, and locale before scheduling a reminder. No arguments.',
    requiredPermissionCategory: AgentPermissionCategory.workspaceMetadataList,
    requiredPermissionCategories: [],
    purity: AgentCapabilityPurity.pureRead,
    costClass: AgentCapabilityCostClass.cheap,
    parameters: {'type': 'object', 'properties': {}},
  );

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    final now = DateTime.now().toLocal();
    return AgentCapabilityResult.ok({
      'local_iso': _localIsoWithOffset(now),
      'timezone_name': now.timeZoneName,
      'offset_minutes': now.timeZoneOffset.inMinutes,
      'weekday': now.weekday,
      'locale': Platform.localeName,
    });
  }
}

/// Schedules a one-off or repeating local reminder for this chat.
class AgentScheduleReminderCapability implements AgentCapabilityExecutor {
  const AgentScheduleReminderCapability(this._service);
  final AgentReminderService _service;

  @override
  AgentCapabilityDefinition get definition => const AgentCapabilityDefinition(
    name: 'agent_schedule_reminder',
    description:
        'Schedule a local reminder in this conversation. First call agent_current_time. Use at="2026-10-01T09:00:00+02:00" or at="2026-10-01T09:00:00[Europe/Zagreb]". Repeat is none, daily, or weekly.',
    requiredPermissionCategory: AgentPermissionCategory.deviceNotification,
    purity: AgentCapabilityPurity.sideEffecting,
    costClass: AgentCapabilityCostClass.cheap,
    parameters: {
      'type': 'object',
      'required': ['title', 'body', 'at'],
      'properties': {
        'title': {
          'type': 'string',
          'minLength': 1,
          'maxLength': 120,
          'description': 'Short reminder title.',
        },
        'body': {
          'type': 'string',
          'maxLength': 500,
          'description': 'Reminder text.',
        },
        'at': {
          'type': 'string',
          'description':
              'Future ISO-8601 time with offset, or wall time with [IANA timezone].',
        },
        'repeat': {
          'type': 'string',
          'enum': ['none', 'daily', 'weekly'],
          'description': 'Repeat rule; default none.',
        },
      },
    },
  );

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    call.throwIfCancelled();
    final title = call.arguments['title']?.toString().trim() ?? '';
    final body = call.arguments['body']?.toString().trim() ?? '';
    final at = call.arguments['at']?.toString().trim() ?? '';
    if (title.isEmpty ||
        title.length > 120 ||
        body.length > 500 ||
        at.isEmpty) {
      return AgentCapabilityResult.failure(
        'Use a title up to 120 characters, body up to 500, and a time.',
      );
    }
    final conversationId = call.run.conversationId;
    if (conversationId == null) {
      return AgentCapabilityResult.failure('This run has no conversation.');
    }
    try {
      final result = await _service.schedule(
        title: title,
        body: body,
        at: at,
        repeat: call.arguments['repeat']?.toString() ?? 'none',
        conversationId: conversationId,
      );
      return AgentCapabilityResult.ok({
        'reminder_id': result.id,
        'local_time': _localIsoWithOffset(result.local),
      });
      // log-hygiene: ignore scheduling error is returned in the tool result.
    } on AgentReminderException catch (error) {
      return _reminderFailure(error);
    }
  }
}

/// Lists the agent reminders still pending on this device.
class AgentListRemindersCapability implements AgentCapabilityExecutor {
  const AgentListRemindersCapability(this._service);
  final AgentReminderService _service;

  @override
  AgentCapabilityDefinition get definition => const AgentCapabilityDefinition(
    name: 'agent_list_reminders',
    description:
        'List pending local agent reminders and their IDs. No arguments.',
    requiredPermissionCategory: AgentPermissionCategory.deviceNotification,
    purity: AgentCapabilityPurity.pureRead,
    costClass: AgentCapabilityCostClass.cheap,
    parameters: {'type': 'object', 'properties': {}},
  );

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    try {
      final requests = await _service.list();
      return AgentCapabilityResult.ok({
        'reminders': requests
            .map(
              (item) => {
                'reminder_id': item.id,
                'title': item.title,
                'body': item.body,
              },
            )
            .toList(growable: false),
      });
      // log-hygiene: ignore listing error is returned in the tool result.
    } on AgentReminderException catch (error) {
      return _reminderFailure(error);
    }
  }
}

/// Cancels one pending agent reminder.
class AgentCancelReminderCapability implements AgentCapabilityExecutor {
  const AgentCancelReminderCapability(this._service);
  final AgentReminderService _service;

  @override
  AgentCapabilityDefinition get definition => const AgentCapabilityDefinition(
    name: 'agent_cancel_reminder',
    description:
        'Cancel a pending local agent reminder by reminder_id from agent_list_reminders.',
    requiredPermissionCategory: AgentPermissionCategory.deviceNotification,
    purity: AgentCapabilityPurity.sideEffecting,
    costClass: AgentCapabilityCostClass.cheap,
    parameters: {
      'type': 'object',
      'required': ['reminder_id'],
      'properties': {
        'reminder_id': {
          'type': 'integer',
          'description':
              'ID returned by agent_schedule_reminder or agent_list_reminders.',
        },
      },
    },
  );

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    final id = call.arguments['reminder_id'];
    if (id is! int) {
      return AgentCapabilityResult.failure('Provide a reminder_id.');
    }
    try {
      await _service.cancel(id);
      return AgentCapabilityResult.ok({'reminder_id': id, 'cancelled': true});
      // log-hygiene: ignore cancellation error is returned in the tool result.
    } on AgentReminderException catch (error) {
      return _reminderFailure(error);
    }
  }
}

/// Shows an immediate local notification that opens this chat.
class AgentNotifyCapability implements AgentCapabilityExecutor {
  const AgentNotifyCapability(this._service);
  final AgentReminderService _service;

  @override
  AgentCapabilityDefinition get definition => const AgentCapabilityDefinition(
    name: 'agent_notify',
    description:
        'Show an immediate local notification for a long task. The user can turn agent notifications off. Example: title="Export ready", body="Your report is ready."',
    requiredPermissionCategory: AgentPermissionCategory.deviceNotification,
    purity: AgentCapabilityPurity.sideEffecting,
    costClass: AgentCapabilityCostClass.cheap,
    parameters: {
      'type': 'object',
      'required': ['title', 'body'],
      'properties': {
        'title': {
          'type': 'string',
          'minLength': 1,
          'maxLength': 120,
          'description': 'Short notification title.',
        },
        'body': {
          'type': 'string',
          'maxLength': 500,
          'description': 'Notification body.',
        },
      },
    },
  );

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    final title = call.arguments['title']?.toString().trim() ?? '';
    final body = call.arguments['body']?.toString().trim() ?? '';
    if (title.isEmpty || title.length > 120 || body.length > 500) {
      return AgentCapabilityResult.failure(
        'Use a title up to 120 characters and body up to 500.',
      );
    }
    final conversationId = call.run.conversationId;
    if (conversationId == null) {
      return AgentCapabilityResult.failure('This run has no conversation.');
    }
    try {
      final shown = await _service.notify(
        title: title,
        body: body,
        conversationId: conversationId,
      );
      return AgentCapabilityResult.ok({
        'shown': shown,
        'notifications_enabled': shown,
      });
      // log-hygiene: ignore notification error is returned in the tool result.
    } on AgentReminderException catch (error) {
      return _reminderFailure(error);
    }
  }
}
