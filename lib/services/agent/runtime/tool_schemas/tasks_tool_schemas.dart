/// The personal `tasks` tool schema.
///
/// New for UnboundChat: the user's own to-do list (the Tasks screen), not the
/// agent's per-message checklist, which is `todo_list`. Written in Hermes'
/// batch style: one call carries an ordered `operations` array, and each
/// action is its own `additionalProperties: false` shape exactly like
/// Hermes' skill_manage ops (tools/skill_manager_tool.py `_op_schema`), so a
/// grammar-constrained backend cannot put one action's fields on another.
library;

const Map<String, dynamic> _title = {
  'type': 'string',
  'description': 'Short task title.',
};

const Map<String, dynamic> _notes = {
  'type': 'string',
  'description': 'Optional details.',
};

const Map<String, dynamic> _dueAt = {
  'type': 'string',
  'description':
      'Due date YYYY-MM-DD when no time was requested (e.g. 2026-10-16). '
      'For a timed deadline use ISO 8601 with offset '
      '(e.g. 2026-10-01T09:00:00+02:00).',
};

const Map<String, dynamic> _allDay = {
  'type': 'boolean',
  'description': 'Due any time that day; date-only due_at always implies true.',
};

const Map<String, dynamic> _priority = {
  'type': 'string',
  'enum': ['low', 'medium', 'high'],
  'description': "Optional priority (default 'medium').",
};

const Map<String, dynamic> _remind = {
  'type': 'boolean',
  'description': 'Notify the user at due_at (requires due_at).',
};

const Map<String, dynamic> _id = {
  'type': 'string',
  'description': "Task id from a create result or a 'list' op.",
};

/// New: manages the user's tasks in one atomic batch.
const Map<String, dynamic> tasksToolSchema = {
  'name': 'tasks',
  'description':
      "Manage the user's personal task list (the Tasks screen) — to-dos "
      'they want to keep beyond this chat, with optional due times and '
      'reminders. Not for your own step-by-step plan; use todo_list for '
      'that. The call is an operations array (a single change is a list of '
      'one) applied in order: create, update (change only the fields you '
      'pass), complete, delete, and list (returns tasks with their ids — '
      'list before updating, never guess ids). Due times are ISO 8601 with '
      'an offset. If no time was requested, use YYYY-MM-DD: the task is '
      'all-day and becomes overdue after that day ends. all_day=true also '
      'marks a date as all-day. remind=true notifies the user at due_at.',
  'parameters': {
    'type': 'object',
    'properties': {
      'operations': {
        'type': 'array',
        'minItems': 1,
        'description':
            'Ordered ops. Each action is its own shape; another action\'s '
            'fields are invalid.',
        'items': {
          'anyOf': [
            {
              'type': 'object',
              'additionalProperties': false,
              'properties': {
                'action': {
                  'type': 'string',
                  'enum': ['create'],
                },
                'title': _title,
                'notes': _notes,
                'due_at': _dueAt,
                'all_day': _allDay,
                'priority': _priority,
                'remind': _remind,
              },
              'required': ['action', 'title'],
            },
            {
              'type': 'object',
              'additionalProperties': false,
              'properties': {
                'action': {
                  'type': 'string',
                  'enum': ['update'],
                },
                'id': _id,
                'title': _title,
                'notes': _notes,
                'due_at': _dueAt,
                'all_day': _allDay,
                'priority': _priority,
                'remind': _remind,
              },
              'required': ['action', 'id'],
            },
            {
              'type': 'object',
              'additionalProperties': false,
              'properties': {
                'action': {
                  'type': 'string',
                  'enum': ['complete'],
                },
                'id': _id,
              },
              'required': ['action', 'id'],
            },
            {
              'type': 'object',
              'additionalProperties': false,
              'properties': {
                'action': {
                  'type': 'string',
                  'enum': ['delete'],
                },
                'id': _id,
              },
              'required': ['action', 'id'],
            },
            {
              'type': 'object',
              'additionalProperties': false,
              'properties': {
                'action': {
                  'type': 'string',
                  'enum': ['list'],
                },
                'status': {
                  'type': 'string',
                  'enum': ['open', 'completed', 'all'],
                  'description': "Which tasks to list (default 'open').",
                },
                'limit': {
                  'type': 'integer',
                  'minimum': 1,
                  'maximum': 100,
                  'description': 'Page size (default 100).',
                },
                'cursor': {
                  'type': 'string',
                  'maxLength': 2048,
                  'description':
                      'next_cursor from list_results for the same status. Continue while has_more is true.',
                },
              },
              'required': ['action'],
            },
          ],
        },
      },
    },
    'required': ['operations'],
  },
};
