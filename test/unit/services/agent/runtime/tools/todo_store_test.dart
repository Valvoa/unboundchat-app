// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/agent/runtime/tools/core/todo_store.dart';

void main() {
  test('replace, merge, one active item and parent links', () {
    final store = RuntimeTodoStore();
    store.write([
      {'id': 'a', 'content': 'Parent', 'status': 'pending'},
      {'id': 'b', 'content': 'Child', 'status': 'in_progress', 'parent': 'a'},
    ]);
    expect(store.items[1].parent, 'a');
    store.write([
      {'id': 'a', 'status': 'in_progress'},
    ], merge: true);
    expect(
      store.items.where((item) => item.status.name == 'inProgress').length,
      1,
    );
    expect(store.items[1].parent, 'a');
    store.write([
      {'id': 'c', 'content': 'New', 'status': 'pending'},
    ]);
    expect(store.items.single.id, 'c');
    expect(store.revision, 3);
  });

  test('dangling and cyclic parent links are removed', () {
    final store = RuntimeTodoStore();
    store.write([
      {'id': 'a', 'content': 'A', 'status': 'pending', 'parent': 'b'},
      {'id': 'b', 'content': 'B', 'status': 'pending', 'parent': 'a'},
      {'id': 'c', 'content': 'C', 'status': 'pending', 'parent': 'lost'},
    ]);
    expect(store.items.where((item) => item.parent != null), isEmpty);
  });
}
