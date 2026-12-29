/// Device tool schemas: send_notification and reminder.
///
/// New for UnboundChat (Hermes has no device tools; its closest relative is
/// the gateway `send_message`). Written in Hermes' schema style: a lead
/// sentence, when to use it, and what not to use it for.
library;

/// New: sends one notification to the user's device now.
const Map<String, dynamic> sendNotificationToolSchema = {
  'name': 'send_notification',
  'description':
      "Send a notification to the user's device right now. Use it when "
      'long-running work finishes or needs the user while they are likely '
      'away from the chat — not to repeat a reply they are already reading. '
      'For a notification at a later time use reminder; for recurring work '
      'use cronjob.',
  'parameters': {
    'type': 'object',
    'properties': {
      'title': {
        'type': 'string',
        'description': 'Short notification title (max 120 characters).',
      },
      'body': {
        'type': 'string',
        'description': 'Notification text (max 500 characters).',
      },
    },
    'required': ['title'],
  },
};

/// New: schedules, lists and cancels local reminders. Reminders fire from
/// the device's notification scheduler, so they arrive even when the app is
/// closed and never cost a model call — unlike cronjob, which runs an agent.
const Map<String, dynamic> reminderToolSchema = {
  'name': 'reminder',
  'description':
      "Manage local reminders on the user's device: action='create' "
      "schedules one; 'list' shows pending reminders with their ids; "
      "'cancel' removes one by reminder_id (list first — never guess ids). "
      'A reminder is a notification at a set time, delivered even when the '
      'app is closed, with no agent run. Use it for "remind me to…" '
      'requests; use cronjob when work must happen at that time. The '
      "prompt's Conversation started line gives the date and timezone; for "
      'the exact current time, check with execute_code before scheduling '
      'something minutes away.',
  'parameters': {
    'type': 'object',
    'properties': {
      'action': {
        'type': 'string',
        'enum': ['create', 'list', 'cancel'],
        'description':
            "One of: create, list, cancel. create needs 'title' and 'at'.",
      },
      'title': {
        'type': 'string',
        'description': 'For create: short reminder title (max 120 characters).',
      },
      'body': {
        'type': 'string',
        'description':
            'For create: optional reminder text (max 500 characters).',
      },
      'at': {
        'type': 'string',
        'description':
            'For create: a future ISO 8601 time with offset '
            "('2026-10-01T09:00:00+02:00') or wall time with an IANA zone "
            "('2026-10-01T09:00:00[Europe/Zagreb]').",
      },
      'repeat': {
        'type': 'string',
        'enum': ['none', 'daily', 'weekly'],
        'description': "For create: repeat rule (default 'none').",
      },
      'reminder_id': {
        'type': 'integer',
        'description': "For cancel: id from create or action='list'.",
      },
    },
    'required': ['action'],
  },
};
