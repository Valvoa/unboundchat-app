// SPDX-License-Identifier: MIT
part of '../agent_capability_kernel.dart';

/// A bounded view of text, with coordinates in the original file.
({String content, int totalLines, Map<String, int> range, int? nextOffset})
_agentTextPage(String source, Map<String, dynamic> arguments, int maxChars) {
  final lines = source.isEmpty ? <String>[] : source.split('\n');
  final startLine = arguments['start_line'] as int?;
  final endLine = arguments['end_line'] as int?;
  final offset = arguments['offset'] as int?;
  final limit = arguments['limit'] as int?;
  var start = 0;
  var end = source.length;
  int? returnedStartLine;
  int? returnedEndLine;
  if (startLine != null || endLine != null) {
    if (lines.isEmpty) {
      return (
        content: '',
        totalLines: 0,
        range: {'start_offset': 0, 'end_offset': 0},
        nextOffset: null,
      );
    }
    final first = (startLine ?? 1).clamp(1, lines.length);
    final last = (endLine ?? lines.length).clamp(first, lines.length);
    returnedStartLine = first;
    start = 0;
    for (var index = 1; index < first; index++) {
      start += lines[index - 1].length + 1;
    }
    end = start;
    for (var index = first; index <= last; index++) {
      end += lines[index - 1].length;
      if (index < last) end += 1;
    }
  } else if (offset != null || limit != null) {
    start = (offset ?? 0).clamp(0, source.length);
    end = (start + (limit ?? maxChars)).clamp(start, source.length);
  }
  end = end.clamp(start, start + maxChars);
  if (returnedStartLine != null) {
    returnedEndLine =
        returnedStartLine +
        '\n'.allMatches(source.substring(start, end)).length;
  }
  return (
    content: source.substring(start, end),
    totalLines: lines.length,
    range: {
      'start_offset': start,
      'end_offset': end,
      'start_line': ?returnedStartLine,
      'end_line': ?returnedEndLine,
    },
    nextOffset: end < source.length ? end : null,
  );
}

/// Lists metadata for files in the current run workspace.
class AgentListWorkspaceFilesCapability extends WorkspaceCapability {
  const AgentListWorkspaceFilesCapability(super.workspaceRepository);

  @override
  AgentCapabilityDefinition get definition => const AgentCapabilityDefinition(
    name: 'agent_workspace_list_files',
    description: 'List files available in the current agent workspace.',
    requiredPermissionCategory: AgentPermissionCategory.workspaceMetadataList,
    purity: AgentCapabilityPurity.pureRead,
    costClass: AgentCapabilityCostClass.cheap,
    parameters: {'type': 'object', 'properties': {}},
  );

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    call.throwIfCancelled();
    final files = await workspaceRepository.getFiles(call.run.id);
    call.throwIfCancelled();
    return AgentCapabilityResult.ok({
      'files': files
          .map(
            (file) => {
              'id': file.syncId ?? file.id.toString(),
              'name': file.fileName,
              'kind': file.kind.name,
              'mime_type': file.mimeType,
              'size_bytes': file.fileSize,
              'has_extracted_text': file.extractedText != null,
            },
          )
          .toList(),
    });
  }
}

/// Reads bounded extracted text from a file in the current run workspace.
class AgentReadWorkspaceFileCapability extends WorkspaceCapability {
  const AgentReadWorkspaceFileCapability(super.workspaceRepository);

  @override
  AgentCapabilityDefinition get definition => const AgentCapabilityDefinition(
    name: 'agent_workspace_read_file',
    description:
        'Read text from a workspace file. Page large files with offset and limit (character counts), or use 1-based inclusive start_line and end_line. For example, offset=30000, limit=30000 reads the next page.',
    requiredPermissionCategory: AgentPermissionCategory.workspaceContentRead,
    purity: AgentCapabilityPurity.pureRead,
    costClass: AgentCapabilityCostClass.cheap,
    parameters: {
      'type': 'object',
      'properties': {
        'file_id': {'type': 'string'},
        'file_name': {'type': 'string'},
        'max_chars': {'type': 'integer', 'minimum': 1000},
        'offset': {
          'type': 'integer',
          'minimum': 0,
          'description': 'Zero-based character offset.',
        },
        'limit': {
          'type': 'integer',
          'minimum': 1,
          'maximum': 200000,
          'description': 'Maximum characters to return from offset.',
        },
        'start_line': {
          'type': 'integer',
          'minimum': 1,
          'description': 'First line, 1-based and inclusive.',
        },
        'end_line': {
          'type': 'integer',
          'minimum': 1,
          'description': 'Last line, 1-based and inclusive.',
        },
      },
    },
  );

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    call.throwIfCancelled();
    final resolved = await resolveFile(call);
    final file = resolved.file;
    if (file == null) {
      return AgentCapabilityResult.failure(
        resolved.error ?? 'Workspace file not found.',
      );
    }

    final maxChars = intArg(
      call,
      'max_chars',
      fallback: 30000,
      min: 1000,
      max: 200000,
    );
    if (!_validTextRangeArguments(call.arguments)) {
      return AgentCapabilityResult.failure(
        'Use valid non-negative offset/limit or 1-based line bounds, not both.',
      );
    }
    final text = await readWorkspaceText(
      call,
      file,
      maxChars: 500000,
      offset: call.arguments['offset'] as int? ?? 0,
      requireExtractedOrText: true,
    );
    call.throwIfCancelled();
    if (!text.supported) {
      return AgentCapabilityResult.ok({
        'file_id': file.syncId ?? file.id.toString(),
        'file_name': file.fileName,
        'content': '',
        'supported': false,
        'extraction_status': text.extractionStatus,
        'truncated': false,
        'total_chars': 0,
        'total_lines': 0,
        'returned_range': {'start_offset': 0, 'end_offset': 0},
        'next_offset': null,
      });
    }

    final byLine =
        call.arguments.containsKey('start_line') ||
        call.arguments.containsKey('end_line');
    final fullContent = byLine
        ? file.extractedText ?? text.content
        : text.content;
    final sourceOffset = call.arguments['offset'] as int? ?? 0;
    final pageChars = call.arguments['limit'] is int
        ? (call.arguments['limit'] as int).clamp(1, 200000)
        : maxChars;
    final page = _agentTextPage(fullContent, {
      ...call.arguments,
      if (call.arguments.containsKey('offset')) 'offset': 0,
    }, pageChars);
    final start = sourceOffset.clamp(0, text.totalChars);
    final end = start + page.range['end_offset']!;
    final nextOffset = end < text.totalChars ? end : null;

    return AgentCapabilityResult.ok({
      'file_id': file.syncId ?? file.id.toString(),
      'file_name': file.fileName,
      'content': page.content,
      'supported': text.supported,
      'extraction_status': text.extractionStatus,
      'truncated': nextOffset != null,
      'source_truncated': start + fullContent.length < text.totalChars,
      'total_chars': text.totalChars,
      'total_lines': text.totalLines ?? page.totalLines,
      'returned_range': {
        ...page.range,
        'start_offset': start + page.range['start_offset']!,
        'end_offset': end,
      },
      'next_offset': nextOffset,
    });
  }
}

bool _validTextRangeArguments(Map<String, dynamic> arguments) {
  final byLine =
      arguments.containsKey('start_line') || arguments.containsKey('end_line');
  final byOffset =
      arguments.containsKey('offset') || arguments.containsKey('limit');
  if (byLine && byOffset) return false;
  for (final key in ['start_line', 'end_line', 'limit']) {
    if (arguments.containsKey(key) &&
        (arguments[key] is! int || (arguments[key] as int) < 1)) {
      return false;
    }
  }
  if (arguments.containsKey('offset') &&
      (arguments['offset'] is! int || (arguments['offset'] as int) < 0)) {
    return false;
  }
  final first = arguments['start_line'] as int?;
  final last = arguments['end_line'] as int?;
  return first == null || last == null || last >= first;
}

({String? content, String? error}) _applyAgentTextEdits(
  String source,
  Object? rawEdits,
) {
  if (rawEdits is! List || rawEdits.isEmpty || rawEdits.length > 20) {
    return (content: null, error: 'Provide 1 to 20 edits.');
  }
  var content = source;
  for (var index = 0; index < rawEdits.length; index++) {
    final raw = rawEdits[index];
    if (raw is! Map ||
        raw['old_text'] is! String ||
        (raw['old_text'] as String).isEmpty ||
        raw['new_text'] is! String ||
        (raw['replace_all'] != null && raw['replace_all'] is! bool)) {
      return (
        content: null,
        error:
            'Edit ${index + 1}: provide nonempty old_text, new_text, and optional replace_all.',
      );
    }
    final oldText = raw['old_text'] as String;
    final newText = raw['new_text'] as String;
    final matches = oldText.allMatches(content).length;
    if (matches == 0 || (matches > 1 && raw['replace_all'] != true)) {
      final search = oldText.split('\n').first.trim();
      final hint = content
          .split('\n')
          .firstWhere(
            (line) =>
                search.isNotEmpty &&
                line.contains(search.substring(0, search.length.clamp(0, 20))),
            orElse: () => content.split('\n').first,
          );
      return (
        content: null,
        error:
            'Edit ${index + 1}: ${matches == 0 ? 'old_text not found' : '$matches matches; use replace_all'}. Nearest line: ${hint.length > 200 ? hint.substring(0, 200) : hint}',
      );
    }
    content = raw['replace_all'] == true
        ? content.replaceAll(oldText, newText)
        : content.replaceFirst(oldText, newText);
  }
  return (content: content, error: null);
}

bool _editableAgentTextFile(String name, String? mimeType) {
  final lower = name.toLowerCase();
  return mimeType?.startsWith('text/') == true ||
      [
        '.txt',
        '.md',
        '.json',
        '.csv',
        '.html',
        '.xml',
        '.yaml',
        '.yml',
        '.sql',
      ].any(lower.endsWith);
}

/// Edits a workspace text artifact and stores one new artifact revision.
class AgentEditWorkspaceFileCapability extends WorkspaceCapability {
  const AgentEditWorkspaceFileCapability(super.workspaceRepository);

  @override
  AgentCapabilityDefinition get definition => const AgentCapabilityDefinition(
    name: 'agent_workspace_edit_file',
    description:
        'Make 1 to 20 exact text replacements in a workspace text artifact. Each old_text must occur once unless replace_all=true. Example: edits=[{"old_text":"old heading","new_text":"new heading"}]. The whole batch fails if any edit fails.',
    requiredPermissionCategory: AgentPermissionCategory.workspaceArtifactWrite,
    requiredPermissionCategories: [
      AgentPermissionCategory.workspaceContentRead,
      AgentPermissionCategory.workspaceArtifactWrite,
    ],
    purity: AgentCapabilityPurity.sideEffecting,
    costClass: AgentCapabilityCostClass.cheap,
    parameters: {
      'type': 'object',
      'required': ['edits'],
      'properties': {
        'file_id': {'type': 'string', 'description': 'Workspace file ID.'},
        'file_name': {
          'type': 'string',
          'description': 'Exact workspace file name.',
        },
        'expected_revision': {
          'type': 'integer',
          'minimum': 0,
          'description': 'Revision seen by the caller.',
        },
        'edits': {
          'type': 'array',
          'minItems': 1,
          'maxItems': 20,
          'description': 'Exact replacements in order.',
          'items': {
            'type': 'object',
            'required': ['old_text', 'new_text'],
            'properties': {
              'old_text': {'type': 'string', 'minLength': 1},
              'new_text': {'type': 'string'},
              'replace_all': {'type': 'boolean'},
            },
          },
        },
      },
    },
  );

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    call.throwIfCancelled();
    final resolved = await resolveFile(call);
    final file = resolved.file;
    if (file == null) {
      return AgentCapabilityResult.failure(
        resolved.error ?? 'Workspace file not found.',
      );
    }
    if (file.kind != AgentWorkspaceFileKind.artifact ||
        !_editableAgentTextFile(file.fileName, file.mimeType)) {
      return AgentCapabilityResult.failure(
        'Only workspace text artifacts can be edited safely.',
      );
    }
    final revision = call.arguments['expected_revision'];
    if (revision != null &&
        (revision is! int || revision != file.localRevision)) {
      return const AgentCapabilityResult(
        data: {'error_type': 'revision_conflict'},
        error: 'Workspace file revision changed.',
      );
    }
    final source = await readWorkspaceText(
      call,
      file,
      maxChars: 500000,
      requireExtractedOrText: true,
    );
    if (!source.supported || source.truncated) {
      return AgentCapabilityResult.failure(
        'Workspace text is unavailable or too large to edit.',
      );
    }
    final edited = _applyAgentTextEdits(
      source.content,
      call.arguments['edits'],
    );
    if (edited.error != null) {
      return AgentCapabilityResult.failure(edited.error!);
    }
    if (edited.content!.length > 500000) {
      return AgentCapabilityResult.failure('Edited text is too large.');
    }
    call.throwIfCancelled();
    final updated = await workspaceRepository.updateArtifactContent(
      runId: call.run.id,
      fileId: file.id,
      content: edited.content!,
      expectedRevision: file.localRevision,
      mimeType: file.mimeType,
    );
    if (updated == null) {
      return const AgentCapabilityResult(
        data: {'error_type': 'revision_conflict'},
        error: 'Workspace file changed during edit.',
      );
    }
    return AgentCapabilityResult.ok({
      'file_id': updated.syncId ?? updated.id.toString(),
      'file_name': updated.fileName,
      'current_revision': updated.localRevision,
      'edit_count': (call.arguments['edits'] as List).length,
    });
  }
}

/// Renames a workspace file using a safe plain filename rather than a host path.
class AgentRenameWorkspaceFileCapability extends WorkspaceCapability {
  const AgentRenameWorkspaceFileCapability(super.workspaceRepository);

  @override
  AgentCapabilityDefinition get definition => const AgentCapabilityDefinition(
    name: 'agent_workspace_rename_file',
    description:
        'Rename one file already stored in the current agent workspace. '
        'Only exact file_id or file_name handles are accepted; target names '
        'must be plain filenames, never paths.',
    requiredPermissionCategory: AgentPermissionCategory.workspaceArtifactWrite,
    purity: AgentCapabilityPurity.sideEffecting,
    costClass: AgentCapabilityCostClass.cheap,
    requiredPermissionCategories: [
      AgentPermissionCategory.workspaceMetadataList,
      AgentPermissionCategory.workspaceArtifactWrite,
    ],
    parameters: {
      'type': 'object',
      'required': ['new_file_name'],
      'properties': {
        'file_id': {'type': 'string'},
        'file_name': {'type': 'string'},
        'new_file_name': {'type': 'string', 'maxLength': 120},
      },
    },
  );

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    call.throwIfCancelled();
    final resolved = await resolveFile(call);
    final file = resolved.file;
    if (file == null) {
      return appFileOperationFailure(
        fileResolutionErrorType(resolved.error),
        resolved.error ?? 'Workspace file not found.',
        subject: 'Workspace file rename',
      );
    }
    final newName = safeOperationFileNameArgument(
      call.arguments['new_file_name'],
    );
    if (newName == null) {
      return appFileOperationFailure(
        'invalid_file_name',
        'Invalid new_file_name.',
        subject: 'Workspace file rename',
      );
    }
    try {
      final updated = await workspaceRepository.renameFile(
        run: call.run,
        fileId: file.id,
        newFileName: newName,
      );
      call.throwIfCancelled();
      return AgentCapabilityResult.ok({
        'file_id': updated.syncId ?? updated.id.toString(),
        'file_name': updated.fileName,
        'previous_file_name': file.fileName,
        'kind': updated.kind.name,
        'mime_type': updated.mimeType,
        'size_bytes': updated.fileSize,
        'current_revision': updated.localRevision,
        'renamed': true,
      });
    } on AgentWorkspaceFileOperationException catch (error) {
      return workspaceFileOperationFailure(error, 'Workspace file rename');
    }
  }
}

/// Copies a workspace file to a new safe name within app-owned storage.
class AgentCopyWorkspaceFileCapability extends WorkspaceCapability {
  const AgentCopyWorkspaceFileCapability(super.workspaceRepository);

  @override
  AgentCapabilityDefinition get definition => const AgentCapabilityDefinition(
    name: 'agent_workspace_copy_file',
    description:
        'Copy one file already stored in the current agent workspace to a new '
        'workspace file. This never accepts host paths and target names must '
        'be plain filenames, never paths.',
    requiredPermissionCategory: AgentPermissionCategory.workspaceArtifactWrite,
    purity: AgentCapabilityPurity.sideEffecting,
    costClass: AgentCapabilityCostClass.moderate,
    requiredPermissionCategories: [
      AgentPermissionCategory.workspaceContentRead,
      AgentPermissionCategory.workspaceArtifactWrite,
    ],
    parameters: {
      'type': 'object',
      'required': ['target_file_name'],
      'properties': {
        'file_id': {'type': 'string'},
        'file_name': {'type': 'string'},
        'target_file_name': {'type': 'string', 'maxLength': 120},
      },
    },
  );

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    call.throwIfCancelled();
    final resolved = await resolveFile(call);
    final file = resolved.file;
    if (file == null) {
      return appFileOperationFailure(
        fileResolutionErrorType(resolved.error),
        resolved.error ?? 'Workspace file not found.',
        subject: 'Workspace file copy',
      );
    }
    final targetName = safeOperationFileNameArgument(
      call.arguments['target_file_name'],
    );
    if (targetName == null) {
      return appFileOperationFailure(
        'invalid_file_name',
        'Invalid target_file_name.',
        subject: 'Workspace file copy',
      );
    }
    try {
      final copied = await workspaceRepository.copyFile(
        run: call.run,
        sourceFileId: file.id,
        targetFileName: targetName,
      );
      call.throwIfCancelled();
      return AgentCapabilityResult.ok({
        'file_id': copied.syncId ?? copied.id.toString(),
        'file_name': copied.fileName,
        'source_file_id': file.syncId ?? file.id.toString(),
        'source_file_name': file.fileName,
        'kind': copied.kind.name,
        'mime_type': copied.mimeType,
        'size_bytes': copied.fileSize,
        'current_revision': copied.localRevision,
        'copied': true,
      });
    } on AgentWorkspaceFileOperationException catch (error) {
      return workspaceFileOperationFailure(error, 'Workspace file copy');
    }
  }
}

/// Moves a file within the flat workspace by assigning a safe filename.
class AgentMoveWorkspaceFileCapability extends WorkspaceCapability {
  const AgentMoveWorkspaceFileCapability(super.workspaceRepository);

  @override
  AgentCapabilityDefinition get definition => const AgentCapabilityDefinition(
    name: 'agent_workspace_move_file',
    description:
        'Move one file inside the flat current agent workspace by assigning a '
        'new plain filename. Folder paths, traversal, and host paths are '
        'rejected.',
    requiredPermissionCategory: AgentPermissionCategory.workspaceArtifactWrite,
    purity: AgentCapabilityPurity.sideEffecting,
    costClass: AgentCapabilityCostClass.cheap,
    requiredPermissionCategories: [
      AgentPermissionCategory.workspaceMetadataList,
      AgentPermissionCategory.workspaceArtifactWrite,
    ],
    parameters: {
      'type': 'object',
      'required': ['target_file_name'],
      'properties': {
        'file_id': {'type': 'string'},
        'file_name': {'type': 'string'},
        'target_file_name': {'type': 'string', 'maxLength': 120},
      },
    },
  );

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    call.throwIfCancelled();
    final resolved = await resolveFile(call);
    final file = resolved.file;
    if (file == null) {
      return appFileOperationFailure(
        fileResolutionErrorType(resolved.error),
        resolved.error ?? 'Workspace file not found.',
        subject: 'Workspace file move',
      );
    }
    final targetName = safeOperationFileNameArgument(
      call.arguments['target_file_name'],
    );
    if (targetName == null) {
      return appFileOperationFailure(
        'invalid_file_name',
        'Invalid target_file_name.',
        subject: 'Workspace file move',
      );
    }
    try {
      final moved = await workspaceRepository.moveFile(
        run: call.run,
        fileId: file.id,
        newFileName: targetName,
      );
      call.throwIfCancelled();
      return AgentCapabilityResult.ok({
        'file_id': moved.syncId ?? moved.id.toString(),
        'file_name': moved.fileName,
        'previous_file_name': file.fileName,
        'kind': moved.kind.name,
        'mime_type': moved.mimeType,
        'size_bytes': moved.fileSize,
        'current_revision': moved.localRevision,
        'moved': true,
      });
    } on AgentWorkspaceFileOperationException catch (error) {
      return workspaceFileOperationFailure(error, 'Workspace file move');
    }
  }
}
