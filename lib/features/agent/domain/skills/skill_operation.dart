// SPDX-License-Identifier: MIT
sealed class SkillOperation {
  const SkillOperation(this.name);
  final String name;
}

class SkillCreate extends SkillOperation {
  const SkillCreate({
    required String name,
    required this.content,
    this.category,
  }) : super(name);
  final String content;
  final String? category;
}

class SkillPatchReplace extends SkillOperation {
  const SkillPatchReplace({
    required String name,
    required this.oldString,
    required this.newString,
    this.replaceAll = false,
    this.filePath,
  }) : super(name);
  final String oldString;
  final String newString;
  final bool replaceAll;
  final String? filePath;
}

class SkillPatchRewrite extends SkillOperation {
  const SkillPatchRewrite({required String name, required this.content})
    : super(name);
  final String content;
}

class SkillWriteFile extends SkillOperation {
  const SkillWriteFile({
    required String name,
    required this.filePath,
    required this.fileContent,
  }) : super(name);
  final String filePath;
  final String fileContent;
}

class SkillRemoveFile extends SkillOperation {
  const SkillRemoveFile({required String name, required this.filePath})
    : super(name);
  final String filePath;
}

class SkillDelete extends SkillOperation {
  const SkillDelete({required String name, this.absorbedInto}) : super(name);
  final String? absorbedInto;
}

class SkillOperationException extends FormatException {
  const SkillOperationException(super.message);
}

List<SkillOperation> decodeSkillOperations(Map<String, Object?> input) {
  final raw = input['operations'];
  if (raw == null) return [decodeSkillOperation(input)];
  if (raw is! List || raw.isEmpty) {
    throw const SkillOperationException(
      'operations must be a non-empty array.',
    );
  }
  if (raw.length > 20) {
    throw const SkillOperationException('operations exceeds 20 items.');
  }
  return [
    for (var i = 0; i < raw.length; i++)
      if (raw[i] is Map<String, Object?>)
        decodeSkillOperation(raw[i] as Map<String, Object?>)
      else
        throw SkillOperationException('operations[$i] must be an object.'),
  ];
}

SkillOperation decodeSkillOperation(Map<String, Object?> raw) {
  final name = raw['name'];
  final action = raw['action'];
  if (name is! String || name.isEmpty) {
    throw const SkillOperationException(
      "Operation needs a 'name' (the skill it targets).",
    );
  }
  if (action is! String) {
    throw const SkillOperationException('action is required.');
  }
  switch (action) {
    case 'create':
      _keys(raw, {'action', 'name', 'content', 'category'});
      return SkillCreate(
        name: name,
        content: _string(raw, 'content'),
        category: _optionalString(raw, 'category'),
      );
    case 'edit':
      _keys(raw, {'action', 'name', 'content'});
      return SkillPatchRewrite(name: name, content: _string(raw, 'content'));
    case 'patch':
      if (raw.containsKey('content')) {
        _keys(raw, {'action', 'name', 'content'});
        return SkillPatchRewrite(name: name, content: _string(raw, 'content'));
      }
      _keys(raw, {
        'action',
        'name',
        'old_string',
        'new_string',
        'replace_all',
        'file_path',
      });
      final replaceAll = raw['replace_all'];
      if (replaceAll != null && replaceAll is! bool) {
        throw const SkillOperationException('replace_all must be a boolean.');
      }
      return SkillPatchReplace(
        name: name,
        oldString: _string(raw, 'old_string'),
        newString: _string(raw, 'new_string'),
        replaceAll: replaceAll == true,
        filePath: _optionalString(raw, 'file_path'),
      );
    case 'write_file':
      _keys(raw, {'action', 'name', 'file_path', 'file_content'});
      return SkillWriteFile(
        name: name,
        filePath: _string(raw, 'file_path'),
        fileContent: _string(raw, 'file_content'),
      );
    case 'remove_file':
      _keys(raw, {'action', 'name', 'file_path'});
      return SkillRemoveFile(name: name, filePath: _string(raw, 'file_path'));
    case 'delete':
      _keys(raw, {'action', 'name', 'absorbed_into'});
      return SkillDelete(
        name: name,
        absorbedInto: _optionalString(raw, 'absorbed_into'),
      );
    default:
      throw SkillOperationException(
        "Unknown action '$action'. Use: create, edit, patch, delete, write_file, remove_file",
      );
  }
}

void _keys(Map<String, Object?> raw, Set<String> allowed) {
  for (final key in raw.keys) {
    if (!allowed.contains(key)) {
      throw SkillOperationException(
        "Unexpected field '$key' for action '${raw['action']}'.",
      );
    }
  }
}

String _string(Map<String, Object?> raw, String key) {
  final value = raw[key];
  if (value is String) return value;
  throw SkillOperationException('$key is required for ${raw['action']}.');
}

String? _optionalString(Map<String, Object?> raw, String key) {
  final value = raw[key];
  if (value == null) return null;
  if (value is String) return value;
  throw SkillOperationException('$key must be a string.');
}
