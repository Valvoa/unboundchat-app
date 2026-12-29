// SPDX-License-Identifier: MIT
enum TodoStatus { pending, inProgress, completed, cancelled }

class TodoItem {
  const TodoItem({
    required this.id,
    required this.content,
    required this.status,
    this.parent,
  });
  final String id;
  final String content;
  final TodoStatus status;
  final String? parent;
  Map<String, Object?> toJson() => {
    'id': id,
    'content': content,
    'status': status == TodoStatus.inProgress ? 'in_progress' : status.name,
    if (parent != null) 'parent': parent,
  };
  factory TodoItem.fromJson(Map<String, Object?> json) => TodoItem(
    id: json['id'] as String,
    content: json['content'] as String,
    status: TodoStatus.values.firstWhere(
      (value) =>
          (value == TodoStatus.inProgress ? 'in_progress' : value.name) ==
          json['status'],
    ),
    parent: json['parent'] as String?,
  );
}
