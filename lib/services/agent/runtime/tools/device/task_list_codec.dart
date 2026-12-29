// SPDX-License-Identifier: MIT
import 'dart:convert';

import '../../../../../core/errors/exceptions.dart';
import '../../../../../features/tasks/domain/task_item.dart';
import '../../../../logging/app_logger.dart';
import '../../../../logging/log_events.dart';
import '../../../../logging/log_fields.dart';

/// Shared validation keeps list fields identical under read and write authority.
TaskListFilter decodeRuntimeTaskList(Map item) {
  if (item['action'] != 'list' ||
      item.keys.any(
        (key) => !{'action', 'status', 'limit', 'cursor'}.contains(key),
      ) ||
      (item.containsKey('status') &&
          !{'open', 'completed', 'all'}.contains(item['status']))) {
    throw const FormatException('task_list_invalid');
  }
  final limit = item.containsKey('limit') ? item['limit'] : 100;
  if (limit is! int || limit < 1 || limit > 100) {
    throw const FormatException('task_list_limit_invalid');
  }
  final status = switch (item['status']) {
    'completed' => TaskStatus.done,
    'all' => null,
    _ => TaskStatus.open,
  };
  return TaskListFilter(
    status: status,
    limit: limit,
    after: item.containsKey('cursor')
        ? _decodeCursor(item['cursor'], status)
        : null,
  );
}

String _status(TaskStatus? status) => status?.name ?? 'all';

String encodeRuntimeTaskCursor(TaskCursor cursor, TaskStatus? status) =>
    base64Url.encode(
      utf8.encode(
        jsonEncode({
          'v': 1,
          'status': _status(status),
          'id': cursor.id,
          'due': cursor.dueAt?.millisecondsSinceEpoch,
          'all_day': cursor.allDay,
          'priority': cursor.priority.name,
          'completed': cursor.completedAt?.millisecondsSinceEpoch,
          'updated': cursor.updatedAt.millisecondsSinceEpoch,
          'created': cursor.createdAt.millisecondsSinceEpoch,
        }),
      ),
    );

TaskCursor _decodeCursor(Object? raw, TaskStatus? status) {
  try {
    return _decodeCursorValue(raw, status);
  } on FormatException {
    // Parser messages are not the public cursor contract.
    throw const FormatException('task_list_cursor_invalid');
  }
}

TaskCursor _decodeCursorValue(Object? raw, TaskStatus? status) {
  const invalid = FormatException('task_list_cursor_invalid');
  if (raw is! String || raw.isEmpty || raw.length > 2048) throw invalid;
  final decoded = jsonDecode(utf8.decode(base64Url.decode(raw)));
  const keys = {
    'v',
    'status',
    'id',
    'due',
    'all_day',
    'priority',
    'completed',
    'updated',
    'created',
  };
  if (decoded is! Map ||
      decoded.length != keys.length ||
      decoded.keys.any((key) => !keys.contains(key)) ||
      decoded['v'] is! int ||
      decoded['v'] != 1 ||
      decoded['status'] != _status(status) ||
      decoded['id'] is! int ||
      (decoded['id'] as int) <= 0 ||
      decoded['all_day'] is! bool ||
      !TaskPriority.values.any((value) => value.name == decoded['priority'])) {
    throw invalid;
  }
  DateTime? date(String key, {bool nullable = false}) {
    final value = decoded[key];
    if (value == null && nullable) return null;
    if (value is! int || value.abs() > 8640000000000000) throw invalid;
    return DateTime.fromMillisecondsSinceEpoch(value, isUtc: true);
  }

  return TaskCursor(
    id: decoded['id'] as int,
    dueAt: date('due', nullable: true),
    allDay: decoded['all_day'] as bool,
    priority: TaskPriority.values.byName(decoded['priority'] as String),
    completedAt: date('completed', nullable: true),
    updatedAt: date('updated')!,
    createdAt: date('created')!,
  );
}

Map<String, Object?> runtimeTaskListResultJson(
  int index,
  TaskPage page,
  TaskStatus? status,
  Map<String, Object?> Function(TaskItem) toJson,
) => {
  'operation_index': index,
  'tasks': page.items.map(toJson).toList(),
  'has_more': page.hasMore,
  'next_cursor': page.hasMore && page.next != null
      ? encodeRuntimeTaskCursor(page.next!, status)
      : null,
};

// The capability gateway owns operation start and terminal diagnostics. Input
// rejection here records only a stable code and type, never cursor contents.
void reportRuntimeTaskInputRejected(Object error) {
  AppLogger.instance.event(
    LogEvents.agentRuntimeTaskInputBlocked,
    fields: {
      'errorRuntimeType': LogValue.errorType(error),
      'errorCode': LogValue.errorCode(AppErrorCode.operationInvalidArgument),
    },
  );
}
