// SPDX-License-Identifier: MIT
import 'dart:convert';

enum WorkspaceMount { chat, project, home }

/// A normalized path inside one app-owned workspace mount.
final class WorkspacePath {
  const WorkspacePath._(this.mount, this.relative);
  const WorkspacePath.root(this.mount) : relative = '';

  factory WorkspacePath.parse(
    String raw, {
    WorkspaceMount defaultMount = WorkspaceMount.chat,
  }) =>
      _tryParse(raw, defaultMount) ??
      (throw const FormatException('workspace_path_invalid'));

  static WorkspacePath? tryParse(
    String raw, {
    WorkspaceMount defaultMount = WorkspaceMount.chat,
  }) => _tryParse(raw, defaultMount);

  static WorkspacePath? _tryParse(String raw, WorkspaceMount defaultMount) {
    var value = raw.trim().replaceAll('\\', '/');
    value = value.replaceAll(RegExp('/+'), '/');
    if (value.length > 1024 ||
        value.runes.any((rune) => rune < 32 || (rune >= 127 && rune <= 159))) {
      return null;
    }
    final absolute = value.startsWith('/');
    final parts = value.split('/').where((part) => part.isNotEmpty).toList();
    var mount = defaultMount;
    if (absolute) {
      if (parts.isEmpty) return null;
      final parsedMount = WorkspaceMount.values
          .where((candidate) => candidate.name == parts.first)
          .firstOrNull;
      if (parsedMount == null) return null;
      mount = parsedMount;
      parts.removeAt(0);
    }
    if (parts.any(
      (part) => part == '.' || part == '..' || utf8.encode(part).length > 255,
    )) {
      return null;
    }
    return WorkspacePath._(mount, parts.join('/'));
  }

  final WorkspaceMount mount;
  final String relative;
  String get display => '/${mount.name}${relative.isEmpty ? '' : '/$relative'}';
  String get name => relative.isEmpty ? '' : relative.split('/').last;
  WorkspacePath? get parent {
    if (relative.isEmpty) return null;
    final index = relative.lastIndexOf('/');
    return WorkspacePath._(
      mount,
      index < 0 ? '' : relative.substring(0, index),
    );
  }

  WorkspacePath child(String name) {
    final child = WorkspacePath.parse(name, defaultMount: mount);
    if (name.startsWith('/') ||
        child.relative.isEmpty ||
        child.relative.contains('/')) {
      throw const FormatException('workspace_path_invalid');
    }
    return WorkspacePath.parse('$display/${child.relative}');
  }

  bool isWithin(WorkspacePath dir) =>
      mount == dir.mount &&
      (dir.relative.isEmpty ||
          relative == dir.relative ||
          relative.startsWith('${dir.relative}/'));

  @override
  bool operator ==(Object other) =>
      other is WorkspacePath &&
      other.mount == mount &&
      other.relative == relative;
  @override
  int get hashCode => Object.hash(mount, relative);
  @override
  String toString() => display;
}

class WorkspaceFileRef {
  const WorkspaceFileRef({
    required this.fileUuid,
    required this.path,
    this.revision,
  });
  final String fileUuid;
  final WorkspacePath path;
  final int? revision;
  Map<String, Object?> toJson() => {
    'fileUuid': fileUuid,
    'path': path.display,
    if (revision != null) 'revision': revision,
  };
  factory WorkspaceFileRef.fromJson(Map<String, Object?> j) => WorkspaceFileRef(
    fileUuid: j['fileUuid'] as String,
    path: WorkspacePath.parse(j['path'] as String),
    revision: j['revision'] as int?,
  );
}

class WorkspaceScopeBinding {
  const WorkspaceScopeBinding({this.conversationId, this.projectId});
  final int? conversationId;
  final int? projectId;
}

enum WorkspaceActor { user, agent, backgroundReview, curator, migration, sync }

enum WorkspaceImportMode { copy, adoptInPlace }
