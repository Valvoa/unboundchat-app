// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/tasks/domain/task_item.dart';

void main() {
  test('decodes all task operation shapes', () {
    final operations = decodeTaskOperations({
      'operations': [
        {
          'action': 'create',
          'title': 'Call',
          'priority': 'high',
          'due': '2026-09-28',
          'remind_at': '2026-09-27T09:00:00',
        },
        {
          'action': 'update',
          'id': 'a',
          'title': 'Call later',
          'clear_due': true,
          'clear_remind': true,
        },
        {'action': 'complete', 'id': 'a'},
        {'action': 'reopen', 'id': 'a'},
        {'action': 'delete', 'id': 'a'},
      ],
    });
    expect(operations.map((op) => op.runtimeType).toList(), [
      TaskCreate,
      TaskUpdate,
      TaskComplete,
      TaskReopen,
      TaskDelete,
    ]);
    expect((operations.first as TaskCreate).priority, TaskPriority.high);
    expect((operations.first as TaskCreate).allDay, isTrue);
    expect((operations[1] as TaskUpdate).clearDue, isTrue);
    expect(
      decodeTaskOperations({'action': 'complete', 'id': 'a'}).single,
      isA<TaskComplete>(),
    );
    expect(
      () => decodeTaskOperations({'action': 'delete'}),
      throwsFormatException,
    );
    expect(
      () => decodeTaskOperations({'action': 'unknown'}),
      throwsFormatException,
    );
  });
}
