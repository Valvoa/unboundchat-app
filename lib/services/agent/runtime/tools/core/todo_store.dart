// SPDX-License-Identifier: MIT
import 'dart:convert';

import '../../../../../features/agent/domain/runtime/todo_item.dart';

const _limit = 256;
const _maxContent = 4000;

/// Hermes-shaped todo state. The list order is the task priority.
class RuntimeTodoStore {
  RuntimeTodoStore({List<TodoItem> items = const [], this.revision = 0})
    : _items = List.of(items);
  List<TodoItem> _items;
  int revision;
  List<TodoItem> get items => List.unmodifiable(_items);

  List<TodoItem> write(
    List<Map<String, Object?>> incoming, {
    bool merge = false,
  }) {
    final before = jsonEncode(_items.map((item) => item.toJson()).toList());
    final deduped = <String, Map<String, Object?>>{};
    for (final item in incoming) {
      final id = (item['id'] as String? ?? '').trim();
      deduped.remove(id);
      deduped[id] = item;
    }
    if (!merge) _items = [];
    for (final raw in deduped.values) {
      final id = (raw['id'] as String? ?? '').trim();
      if (merge && id.isEmpty) continue;
      final index = _items.indexWhere((item) => item.id == id);
      final old = index < 0 ? null : _items[index];
      final content = (raw['content'] as String? ?? old?.content ?? '').trim();
      final statusText =
          (raw['status'] as String? ??
          (old == null ? 'pending' : old.toJson()['status'] as String));
      final status = TodoStatus.values.firstWhere(
        (value) =>
            (value == TodoStatus.inProgress ? 'in_progress' : value.name) ==
            statusText,
        orElse: () => TodoStatus.pending,
      );
      final parent = raw.containsKey('parent')
          ? (raw['parent'] as String?)?.trim()
          : old?.parent;
      final item = TodoItem(
        id: id.isEmpty ? '?' : id,
        content: content.isEmpty
            ? '(no description)'
            : content.length > _maxContent
            ? '${content.substring(0, _maxContent - 13)}… [truncated]'
            : content,
        status: status,
        parent: parent == null || parent.isEmpty || parent == id
            ? null
            : parent,
      );
      if (index < 0) {
        _items.add(item);
      } else {
        _items[index] = item;
      }
    }
    if (_items.length > _limit) {
      _items = _items.sublist(0, _limit);
    }
    var hasActive = false;
    _items = [
      for (final item in _items)
        if (item.status == TodoStatus.inProgress && hasActive)
          TodoItem(
            id: item.id,
            content: item.content,
            status: TodoStatus.pending,
            parent: item.parent,
          )
        else if (item.status == TodoStatus.inProgress)
          () {
            hasActive = true;
            return item;
          }()
        else
          item,
    ];
    final ids = _items.map((item) => item.id).toSet();
    _items = _items
        .map(
          (item) => TodoItem(
            id: item.id,
            content: item.content,
            status: item.status,
            parent:
                item.parent != null &&
                    ids.contains(item.parent) &&
                    !_cycles(item.id, item.parent!, _items)
                ? item.parent
                : null,
          ),
        )
        .toList();
    // Hermes lifts the active root above earlier pending roots.
    if (_items.every((item) => item.parent == null)) {
      final active = _items.indexWhere(
        (item) => item.status == TodoStatus.inProgress,
      );
      final pending = _items.indexWhere(
        (item) => item.status == TodoStatus.pending,
      );
      if (active > pending && pending >= 0) {
        _items.insert(pending, _items.removeAt(active));
      }
    }
    if (jsonEncode(_items.map((item) => item.toJson()).toList()) != before) {
      revision++;
    }
    return items;
  }

  bool _cycles(String id, String parent, List<TodoItem> items) {
    final seen = <String>{id};
    var cursor = parent;
    while (true) {
      if (!seen.add(cursor)) return true;
      final next = items.where((item) => item.id == cursor).firstOrNull?.parent;
      if (next == null) return false;
      cursor = next;
    }
  }

  Map<String, Object?> snapshot() => {
    'todos': _items.map((item) => item.toJson()).toList(),
    'revision': revision,
    'summary': {
      'total': _items.length,
      for (final status in TodoStatus.values)
        status == TodoStatus.inProgress ? 'in_progress' : status.name: _items
            .where((item) => item.status == status)
            .length,
    },
  };
}
