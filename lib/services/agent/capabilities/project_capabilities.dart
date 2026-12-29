// SPDX-License-Identifier: MIT
part of '../agent_capability_kernel.dart';

abstract class _ProjectCapability implements AgentCapabilityExecutor {
  const _ProjectCapability(this.projectRepository);

  final ProjectRepository projectRepository;

  Future<ProjectResolution> resolveProject(AgentCapabilityCall call) async {
    final projectId = attachedProjectId(call.run);
    if (projectId == null) {
      return const ProjectResolution(
        error: 'No project vault is attached to this agent run.',
      );
    }
    final project = await projectRepository.getProject(projectId);
    if (project == null) {
      return const ProjectResolution(
        error: 'Attached project vault is unavailable.',
      );
    }
    return ProjectResolution(project: project);
  }

  Future<ProjectFileResolution> resolveFile(AgentCapabilityCall call) async {
    final projectResolution = await resolveProject(call);
    final project = projectResolution.project;
    if (project == null) {
      return ProjectFileResolution(error: projectResolution.error);
    }
    final files = await projectRepository.getFiles(project.id);
    final rawId = call.arguments['file_id'];
    final rawName = call.arguments['file_name'];

    if (rawId != null) {
      final idText = rawId.toString().trim();
      if (idText.isEmpty || idText.length > maxIdChars) {
        return const ProjectFileResolution(error: 'Invalid project file id.');
      }
      for (final file in files) {
        if (file.syncId == idText || file.id.toString() == idText) {
          return ProjectFileResolution(project: project, file: file);
        }
      }
    }

    if (rawName != null) {
      final name = rawName.toString().trim();
      if (!isSafeFileNameArgument(name)) {
        return const ProjectFileResolution(error: 'Invalid project file name.');
      }
      final matches = files
          .where((file) => file.fileName == name)
          .toList(growable: false);
      if (matches.length == 1) {
        return ProjectFileResolution(project: project, file: matches.single);
      }
      if (matches.length > 1) {
        return const ProjectFileResolution(
          error: 'Ambiguous project file name. Use file_id.',
        );
      }
    }

    return ProjectFileResolution(
      project: project,
      error: 'Project file not found.',
    );
  }

  int intArg(
    AgentCapabilityCall call,
    String key, {
    required int fallback,
    required int min,
    required int max,
  }) {
    final raw = call.arguments[key];
    final parsed = raw is num
        ? raw.toInt()
        : int.tryParse(raw?.toString() ?? '');
    return (parsed ?? fallback).clamp(min, max);
  }
}

/// Lists metadata, but not content, for files in the run's attached project.
class AgentListProjectFilesCapability extends _ProjectCapability {
  const AgentListProjectFilesCapability(super.projectRepository);

  @override
  AgentCapabilityDefinition get definition => const AgentCapabilityDefinition(
    name: 'agent_project_list_files',
    description:
        'List metadata for files in the project vault attached to this run. '
        'This does not load file contents.',
    requiredPermissionCategory: AgentPermissionCategory.projectVaultRead,
    purity: AgentCapabilityPurity.pureRead,
    costClass: AgentCapabilityCostClass.cheap,
    parameters: {
      'type': 'object',
      'properties': {
        'kind': {'type': 'string'},
        'limit': {'type': 'integer', 'minimum': 1, 'maximum': 100},
      },
    },
  );

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    call.throwIfCancelled();
    final resolved = await resolveProject(call);
    final project = resolved.project;
    if (project == null) {
      return AgentCapabilityResult.failure(
        resolved.error ?? 'Project vault unavailable.',
      );
    }
    final rawKind = call.arguments['kind']?.toString().trim().toLowerCase();
    final limit = intArg(call, 'limit', fallback: 50, min: 1, max: 100);
    final files = await projectRepository.getFiles(project.id);
    call.throwIfCancelled();
    final filtered = files
        .where((file) {
          if (rawKind == null || rawKind.isEmpty) return true;
          return file.kind.name == rawKind;
        })
        .take(limit);

    return AgentCapabilityResult.ok({
      'project': {
        'id': project.syncId ?? project.id.toString(),
        'name': project.name,
      },
      'files': filtered
          .map(
            (file) => {
              'id': file.syncId ?? file.id.toString(),
              'name': file.fileName,
              'kind': file.kind.name,
              'mime_type': file.mimeType,
              'size_bytes': file.fileSize,
              'current_revision': file.currentRevision,
              'has_extracted_text': file.extractedText != null,
              'updated_at': file.updatedAt.toUtc().toIso8601String(),
            },
          )
          .toList(growable: false),
      'returned_count': filtered.length,
      'total_count': files.length,
    });
  }
}

/// Reads bounded extracted text from a file in the attached project vault.
class AgentReadProjectFileCapability extends _ProjectCapability {
  const AgentReadProjectFileCapability(super.projectRepository);

  @override
  AgentCapabilityDefinition get definition => const AgentCapabilityDefinition(
    name: 'agent_project_read_file',
    description:
        'Read text from a project file by file_id or exact file_name. '
        'Page with offset and limit in characters, or 1-based inclusive '
        'start_line and end_line. Binary files return supported=false.',
    requiredPermissionCategory: AgentPermissionCategory.projectVaultRead,
    purity: AgentCapabilityPurity.pureRead,
    costClass: AgentCapabilityCostClass.cheap,
    parameters: {
      'type': 'object',
      'properties': {
        'file_id': {'type': 'string'},
        'file_name': {'type': 'string'},
        'max_chars': {'type': 'integer', 'minimum': 1000, 'maximum': 200000},
        'offset': {
          'type': 'integer',
          'minimum': 0,
          'description': 'Zero-based character offset.',
        },
        'limit': {
          'type': 'integer',
          'minimum': 1,
          'maximum': 200000,
          'description': 'Maximum characters to return.',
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
    final project = resolved.project;
    final file = resolved.file;
    if (project == null || file == null) {
      return AgentCapabilityResult.failure(
        resolved.error ?? 'Project file not found.',
      );
    }
    final maxChars = intArg(
      call,
      'max_chars',
      fallback: 30000,
      min: 1000,
      max: maxDocumentChars,
    );
    if (!_validTextRangeArguments(call.arguments)) {
      return AgentCapabilityResult.failure(
        'Use valid non-negative offset/limit or 1-based line bounds, not both.',
      );
    }
    final text =
        file.extractedText ??
        await projectRepository.readProjectFileText(
          projectId: project.id,
          fileId: file.id,
          maxChars: 500000,
        );
    call.throwIfCancelled();
    final status = projectRepository.extractionStatusFor(file);
    if (text == null) {
      return AgentCapabilityResult.ok({
        'file_id': file.syncId ?? file.id.toString(),
        'file_name': file.fileName,
        'content': '',
        'supported': false,
        'extraction_status': status.name,
        'truncated': false,
        'total_chars': 0,
        'total_lines': 0,
        'returned_range': {'start_offset': 0, 'end_offset': 0},
        'next_offset': null,
      });
    }
    final pageChars = call.arguments['limit'] is int
        ? (call.arguments['limit'] as int).clamp(1, 200000)
        : maxChars;
    final page = _agentTextPage(text, call.arguments, pageChars);
    return AgentCapabilityResult.ok({
      'file_id': file.syncId ?? file.id.toString(),
      'file_name': file.fileName,
      'content': page.content,
      'supported': true,
      'extraction_status': status.name,
      'truncated': page.nextOffset != null,
      'total_chars': text.length,
      'total_lines': page.totalLines,
      'returned_range': page.range,
      'next_offset': page.nextOffset,
      'current_revision': file.currentRevision,
    });
  }
}

/// Attaches a project image to the next turn for a vision-capable model.
class AgentViewProjectImageCapability extends _ProjectCapability {
  const AgentViewProjectImageCapability(super.projectRepository);

  @override
  AgentCapabilityDefinition get definition => const AgentCapabilityDefinition(
    name: 'agent_project_view_image',
    description:
        'Attach one image from the project vault to the next agent model turn '
        'so a vision-capable model can inspect or OCR it. Use file_id or exact '
        'file_name. Non-images and non-vision models are rejected.',
    requiredPermissionCategory: AgentPermissionCategory.projectVaultRead,
    purity: AgentCapabilityPurity.pureRead,
    costClass: AgentCapabilityCostClass.moderate,
    parameters: {
      'type': 'object',
      'properties': {
        'file_id': {'type': 'string'},
        'file_name': {'type': 'string'},
        'purpose': {'type': 'string'},
      },
    },
  );

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    call.throwIfCancelled();
    if (!call.modelSupportsVision) {
      return AgentCapabilityResult.failure(
        'The selected agent model does not support image inputs.',
      );
    }

    final resolved = await resolveFile(call);
    final project = resolved.project;
    final file = resolved.file;
    if (project == null || file == null) {
      return AgentCapabilityResult.failure(
        resolved.error ?? 'Project image not found.',
      );
    }

    final mimeType = _projectImageMimeType(file);
    if (mimeType == null) {
      return AgentCapabilityResult.failure(
        'Project file is not a supported image.',
      );
    }
    if (file.fileSize > maxProjectImageBytesForAgent) {
      return AgentCapabilityResult.failure(
        'Project image is too large for agent vision.',
      );
    }

    final bytes = await projectRepository.readProjectFileBytes(
      projectId: project.id,
      fileId: file.id,
    );
    call.throwIfCancelled();
    if (bytes == null) {
      return AgentCapabilityResult.failure('Project image not found.');
    }
    if (bytes.length > maxProjectImageBytesForAgent) {
      return AgentCapabilityResult.failure(
        'Project image is too large for agent vision.',
      );
    }

    final purpose = call.arguments['purpose']?.toString().trim();
    return AgentCapabilityResult.ok(
      {
        'file_id': file.syncId ?? file.id.toString(),
        'file_name': file.fileName,
        'kind': file.kind.name,
        'mime_type': mimeType,
        'size_bytes': bytes.length,
        'image_attached': true,
        if (purpose != null && purpose.isNotEmpty)
          'purpose_char_count': purpose.length,
      },
      imageAttachments: [
        AgentCapabilityImageAttachment(
          base64Data: base64Encode(bytes),
          mimeType: mimeType,
          fileName: file.fileName,
        ),
      ],
    );
  }

  String? _projectImageMimeType(ProjectFile file) {
    if (file.kind != ProjectFileKind.image) return null;

    final rawMime = file.mimeType?.trim().toLowerCase();
    if (supportedAgentImageMimeTypes.contains(rawMime)) return rawMime;
    if (rawMime != null && rawMime.startsWith('image/')) return null;

    final lowerName = file.fileName.toLowerCase();
    final inferred = lowerName.endsWith('.jpg') || lowerName.endsWith('.jpeg')
        ? 'image/jpeg'
        : lowerName.endsWith('.png')
        ? 'image/png'
        : lowerName.endsWith('.webp')
        ? 'image/webp'
        : lowerName.endsWith('.gif')
        ? 'image/gif'
        : null;
    return inferred;
  }
}

/// Creates or revisions a bounded text file inside the attached project vault.
class AgentEditProjectFileCapability extends _ProjectCapability {
  const AgentEditProjectFileCapability(super.projectRepository);

  @override
  AgentCapabilityDefinition get definition => const AgentCapabilityDefinition(
    name: 'agent_project_edit_file',
    description:
        'Make 1 to 20 exact text replacements in a project text file. Each old_text must occur once unless replace_all=true. Example: edits=[{"old_text":"old heading","new_text":"new heading"}]. The whole batch fails if any edit fails; a successful batch creates one new revision.',
    requiredPermissionCategory: AgentPermissionCategory.projectVaultWrite,
    requiredPermissionCategories: [
      AgentPermissionCategory.projectVaultRead,
      AgentPermissionCategory.projectVaultWrite,
    ],
    purity: AgentCapabilityPurity.sideEffecting,
    costClass: AgentCapabilityCostClass.moderate,
    parameters: {
      'type': 'object',
      'required': ['edits'],
      'properties': {
        'file_id': {'type': 'string', 'description': 'Project file ID.'},
        'file_name': {
          'type': 'string',
          'description': 'Exact project file name.',
        },
        'expected_revision': {
          'type': 'integer',
          'minimum': 1,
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
    final project = resolved.project;
    final file = resolved.file;
    if (project == null || file == null) {
      return AgentCapabilityResult.failure(
        resolved.error ?? 'Project file not found.',
      );
    }
    if (!_editableAgentTextFile(file.fileName, file.mimeType)) {
      return AgentCapabilityResult.failure(
        'Project file is not editable text.',
      );
    }
    final revision = call.arguments['expected_revision'];
    if (revision != null &&
        (revision is! int || revision != file.currentRevision)) {
      return AgentCapabilityResult.failure('Project file revision changed.');
    }
    final source = await projectRepository.readProjectFileText(
      projectId: project.id,
      fileId: file.id,
      maxChars: 500001,
    );
    if (source == null || source.length > 500000) {
      return AgentCapabilityResult.failure(
        'Project text is unavailable or too large to edit.',
      );
    }
    final edited = _applyAgentTextEdits(source, call.arguments['edits']);
    if (edited.error != null) {
      return AgentCapabilityResult.failure(edited.error!);
    }
    if (edited.content!.length > 500000) {
      return AgentCapabilityResult.failure('Edited text is too large.');
    }
    call.throwIfCancelled();
    try {
      final updated = await projectRepository.writeTextFile(
        projectId: project.id,
        fileId: file.id,
        fileName: file.fileName,
        content: edited.content!,
        mode: ProjectVaultWriteMode.overwrite,
        mimeType: file.mimeType,
        expectedRevision: file.currentRevision,
        createdBy: 'agent',
        agentRunId: call.run.id,
      );
      return AgentCapabilityResult.ok({
        'file_id': updated.syncId ?? updated.id.toString(),
        'file_name': updated.fileName,
        'current_revision': updated.currentRevision,
        'edit_count': (call.arguments['edits'] as List).length,
      });
      // log-hygiene: ignore revision conflict is returned in the tool result.
    } on StateError {
      return AgentCapabilityResult.failure('Project file revision changed.');
    }
  }
}

/// Creates, overwrites or appends to a revisioned project text file.
class AgentWriteProjectTextFileCapability extends _ProjectCapability {
  const AgentWriteProjectTextFileCapability(super.projectRepository);

  @override
  AgentCapabilityDefinition get definition => const AgentCapabilityDefinition(
    name: 'agent_project_write_text_file',
    description:
        'Create or overwrite a bounded text file in the attached project '
        'vault. Overwrites create an auditable new revision.',
    requiredPermissionCategory: AgentPermissionCategory.projectVaultWrite,
    purity: AgentCapabilityPurity.sideEffecting,
    costClass: AgentCapabilityCostClass.moderate,
    parameters: {
      'type': 'object',
      'required': ['file_name', 'content'],
      'properties': {
        'file_id': {'type': 'string'},
        'file_name': {'type': 'string'},
        'content': {'type': 'string'},
        'mode': {
          'type': 'string',
          'enum': ['create', 'overwrite', 'append'],
        },
        'mime_type': {'type': 'string'},
        'expected_revision': {'type': 'integer', 'minimum': 1},
      },
    },
  );

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    call.throwIfCancelled();
    final projectResolution = await resolveProject(call);
    final project = projectResolution.project;
    if (project == null) {
      return AgentCapabilityResult.failure(
        projectResolution.error ?? 'Project vault unavailable.',
      );
    }
    final fileName = call.arguments['file_name']?.toString().trim();
    final content = call.arguments['content']?.toString();
    if (fileName == null || fileName.isEmpty) {
      return AgentCapabilityResult.failure('Missing required file_name.');
    }
    if (content == null) {
      return AgentCapabilityResult.failure('Missing required content.');
    }
    if (!isSafeFileNameArgument(fileName)) {
      return AgentCapabilityResult.failure('Invalid project file name.');
    }
    if (content.length > maxArtifactContentChars) {
      return AgentCapabilityResult.failure(
        'Project file content is too large.',
      );
    }
    final modeText =
        call.arguments['mode']?.toString().trim().toLowerCase() ?? 'create';
    if (modeText != 'create' &&
        modeText != 'overwrite' &&
        modeText != 'append') {
      return AgentCapabilityResult.failure('Invalid write mode.');
    }
    final rawFileId = call.arguments['file_id']?.toString().trim();
    final fileId = rawFileId == null || rawFileId.isEmpty
        ? null
        : int.tryParse(rawFileId);
    final expectedRevision = optionalPositiveIntArgument(
      call.arguments['expected_revision'],
    );
    if (call.arguments.containsKey('expected_revision') &&
        expectedRevision == null) {
      return appFileOperationFailure(
        'invalid_expected_revision',
        'Invalid expected_revision.',
        subject: 'Project text write',
      );
    }
    if (modeText == 'create') {
      final existing = await projectRepository.findFileByName(
        projectId: project.id,
        fileName: fileName,
      );
      if (existing != null) {
        return appFileOperationFailure(
          'target_conflict',
          'A project file with that name already exists.',
          subject: 'Project text write',
        );
      }
    }
    var writeContent = content;
    var writeFileId = fileId;
    var writeExpectedRevision = expectedRevision;
    String? writeMimeType = safeLegacyArtifactMime(call.arguments['mime_type']);
    if (modeText == 'append') {
      final existing = fileId == null
          ? await projectRepository.findFileByName(
              projectId: project.id,
              fileName: fileName,
            )
          : await projectRepository.getFile(
              projectId: project.id,
              fileId: fileId,
            );
      if (existing == null) {
        return AgentCapabilityResult.failure('Project file not found.');
      }
      if (!_editableAgentTextFile(existing.fileName, existing.mimeType)) {
        return AgentCapabilityResult.failure(
          'Project file is not editable text.',
        );
      }
      if (expectedRevision != null &&
          existing.currentRevision != expectedRevision) {
        return AgentCapabilityResult.failure('Project file revision changed.');
      }
      final oldContent = await projectRepository.readProjectFileText(
        projectId: project.id,
        fileId: existing.id,
        maxChars: 500001,
      );
      if (oldContent == null || oldContent.length + content.length > 500000) {
        return AgentCapabilityResult.failure(
          'Project text is unavailable or too large to append.',
        );
      }
      writeContent = oldContent + content;
      writeFileId = existing.id;
      writeExpectedRevision = existing.currentRevision;
      writeMimeType = existing.mimeType;
    }
    final ProjectFile file;
    try {
      file = await projectRepository.writeTextFile(
        projectId: project.id,
        fileId: writeFileId,
        fileName: fileName,
        content: writeContent,
        mode: modeText == 'overwrite' || modeText == 'append'
            ? ProjectVaultWriteMode.overwrite
            : ProjectVaultWriteMode.create,
        mimeType: writeMimeType,
        expectedRevision: writeExpectedRevision,
        createdBy: 'agent',
        agentRunId: call.run.id,
      );
    } on StateError {
      return appFileOperationFailure(
        'revision_conflict',
        'Project file revision changed.',
        subject: 'Project text write',
      );
    } on ArgumentError {
      return appFileOperationFailure(
        'file_not_found',
        'Project file not found.',
        subject: 'Project text write',
      );
    }
    call.throwIfCancelled();

    return AgentCapabilityResult.ok({
      'file_id': file.syncId ?? file.id.toString(),
      'file_name': file.fileName,
      'kind': file.kind.name,
      'mime_type': file.mimeType,
      'size_bytes': file.fileSize,
      'current_revision': file.currentRevision,
      'mode': modeText,
    });
  }
}

/// Copies a project file into a new file or auditable target revision.
class AgentCopyProjectFileCapability extends _ProjectCapability {
  const AgentCopyProjectFileCapability(super.projectRepository);

  @override
  AgentCapabilityDefinition get definition => const AgentCapabilityDefinition(
    name: 'agent_project_copy_file',
    description:
        'Copy one file inside the attached project vault. In create mode this '
        'creates a new project file. In overwrite mode this copies over an '
        'existing project file as a new auditable revision. All names must be '
        'plain filenames, never paths.',
    requiredPermissionCategory: AgentPermissionCategory.projectVaultWrite,
    purity: AgentCapabilityPurity.sideEffecting,
    costClass: AgentCapabilityCostClass.moderate,
    parameters: {
      'type': 'object',
      'required': ['target_file_name'],
      'properties': {
        'file_id': {'type': 'string'},
        'file_name': {'type': 'string'},
        'target_file_name': {'type': 'string', 'maxLength': 120},
        'mode': {
          'type': 'string',
          'enum': ['create', 'overwrite'],
        },
        'overwrite_target_file_id': {'type': 'string'},
        'overwrite_target_file_name': {'type': 'string'},
        'source_expected_revision': {'type': 'integer', 'minimum': 1},
        'target_expected_revision': {'type': 'integer', 'minimum': 1},
      },
    },
  );

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    call.throwIfCancelled();
    final sourceResolution = await resolveFile(call);
    final project = sourceResolution.project;
    final source = sourceResolution.file;
    if (project == null || source == null) {
      return appFileOperationFailure(
        fileResolutionErrorType(sourceResolution.error),
        sourceResolution.error ?? 'Project file not found.',
        subject: 'Project file copy',
      );
    }
    final targetName = safeOperationFileNameArgument(
      call.arguments['target_file_name'],
    );
    if (targetName == null) {
      return appFileOperationFailure(
        'invalid_file_name',
        'Invalid target_file_name.',
        subject: 'Project file copy',
      );
    }
    final mode =
        call.arguments['mode']?.toString().trim().toLowerCase() ?? 'create';
    if (mode != 'create' && mode != 'overwrite') {
      return appFileOperationFailure(
        'invalid_mode',
        'Invalid project copy mode.',
        subject: 'Project file copy',
      );
    }
    final sourceExpectedRevision = optionalPositiveIntArgument(
      call.arguments['source_expected_revision'],
    );
    final targetExpectedRevision = optionalPositiveIntArgument(
      call.arguments['target_expected_revision'],
    );
    if ((call.arguments.containsKey('source_expected_revision') &&
            sourceExpectedRevision == null) ||
        (call.arguments.containsKey('target_expected_revision') &&
            targetExpectedRevision == null)) {
      return appFileOperationFailure(
        'invalid_expected_revision',
        'Invalid expected revision.',
        subject: 'Project file copy',
      );
    }

    int? overwriteTargetFileId;
    ProjectFile? targetBefore;
    if (mode == 'overwrite') {
      final targetResolution = await resolveProjectCopyTarget(
        call: call,
        project: project,
        projectRepository: projectRepository,
        targetFileName: targetName,
      );
      targetBefore = targetResolution.file;
      if (targetBefore == null) {
        return appFileOperationFailure(
          fileResolutionErrorType(targetResolution.error),
          targetResolution.error ?? 'Project copy target not found.',
          subject: 'Project file copy',
        );
      }
      overwriteTargetFileId = targetBefore.id;
    }

    try {
      final copied = await projectRepository.copyFile(
        projectId: project.id,
        sourceFileId: source.id,
        targetFileName: targetName,
        sourceExpectedRevision: sourceExpectedRevision,
        overwriteTargetFileId: overwriteTargetFileId,
        targetExpectedRevision: targetExpectedRevision,
        createdBy: 'agent',
        agentRunId: call.run.id,
      );
      call.throwIfCancelled();
      return AgentCapabilityResult.ok({
        'file_id': copied.syncId ?? copied.id.toString(),
        'file_name': copied.fileName,
        'source_file_id': source.syncId ?? source.id.toString(),
        'source_file_name': source.fileName,
        'kind': copied.kind.name,
        'mime_type': copied.mimeType,
        'size_bytes': copied.fileSize,
        'current_revision': copied.currentRevision,
        'source_revision': source.currentRevision,
        if (targetBefore != null)
          'previous_revision': targetBefore.currentRevision,
        'mode': mode,
        'copied': true,
        'overwrote_existing': targetBefore != null,
      });
    } on ProjectFileOperationException catch (error) {
      return projectFileOperationFailure(error, 'Project file copy');
    }
  }
}

/// Renames a file while keeping it confined to the attached project vault.
class AgentRenameProjectFileCapability extends _ProjectCapability {
  const AgentRenameProjectFileCapability(super.projectRepository);

  @override
  AgentCapabilityDefinition get definition => const AgentCapabilityDefinition(
    name: 'agent_project_rename_file',
    description:
        'Rename a file in the attached project vault by file_id or exact '
        'file_name. The file remains inside the project vault.',
    requiredPermissionCategory: AgentPermissionCategory.projectVaultWrite,
    purity: AgentCapabilityPurity.sideEffecting,
    costClass: AgentCapabilityCostClass.cheap,
    parameters: {
      'type': 'object',
      'required': ['new_file_name'],
      'properties': {
        'file_id': {'type': 'string'},
        'file_name': {'type': 'string'},
        'new_file_name': {'type': 'string'},
        'expected_revision': {'type': 'integer', 'minimum': 1},
      },
    },
  );

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    call.throwIfCancelled();
    final resolved = await resolveFile(call);
    final project = resolved.project;
    final file = resolved.file;
    if (project == null || file == null) {
      return AgentCapabilityResult.failure(
        resolved.error ?? 'Project file not found.',
      );
    }
    final newName = call.arguments['new_file_name']?.toString().trim();
    if (newName == null || !isSafeFileNameArgument(newName)) {
      return AgentCapabilityResult.failure('Invalid new_file_name.');
    }
    final expectedRevision = optionalPositiveIntArgument(
      call.arguments['expected_revision'],
    );
    if (call.arguments.containsKey('expected_revision') &&
        expectedRevision == null) {
      return appFileOperationFailure(
        'invalid_expected_revision',
        'Invalid expected_revision.',
        subject: 'Project file rename',
      );
    }
    try {
      final updated = await projectRepository.renameFile(
        projectId: project.id,
        fileId: file.id,
        newFileName: newName,
        expectedRevision: expectedRevision,
      );
      call.throwIfCancelled();
      if (updated == null) {
        return appFileOperationFailure(
          'file_not_found',
          'Project file not found.',
          subject: 'Project file rename',
        );
      }
      return AgentCapabilityResult.ok({
        'file_id': updated.syncId ?? updated.id.toString(),
        'file_name': updated.fileName,
        'previous_file_name': file.fileName,
        'current_revision': updated.currentRevision,
        'renamed': true,
      });
    } on ProjectFileOperationException catch (error) {
      return projectFileOperationFailure(error, 'Project file rename');
    }
  }
}

/// Moves a file within the flat project vault by assigning a safe filename.
class AgentMoveProjectFileCapability extends _ProjectCapability {
  const AgentMoveProjectFileCapability(super.projectRepository);

  @override
  AgentCapabilityDefinition get definition => const AgentCapabilityDefinition(
    name: 'agent_project_move_file',
    description:
        'Move one file inside the flat attached project vault by assigning a '
        'new plain filename. Folder paths, traversal, and host paths are '
        'rejected. This does not delete the file.',
    requiredPermissionCategory: AgentPermissionCategory.projectVaultWrite,
    purity: AgentCapabilityPurity.sideEffecting,
    costClass: AgentCapabilityCostClass.cheap,
    parameters: {
      'type': 'object',
      'required': ['target_file_name'],
      'properties': {
        'file_id': {'type': 'string'},
        'file_name': {'type': 'string'},
        'target_file_name': {'type': 'string', 'maxLength': 120},
        'expected_revision': {'type': 'integer', 'minimum': 1},
      },
    },
  );

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    call.throwIfCancelled();
    final resolved = await resolveFile(call);
    final project = resolved.project;
    final file = resolved.file;
    if (project == null || file == null) {
      return appFileOperationFailure(
        fileResolutionErrorType(resolved.error),
        resolved.error ?? 'Project file not found.',
        subject: 'Project file move',
      );
    }
    final targetName = safeOperationFileNameArgument(
      call.arguments['target_file_name'],
    );
    if (targetName == null) {
      return appFileOperationFailure(
        'invalid_file_name',
        'Invalid target_file_name.',
        subject: 'Project file move',
      );
    }
    final expectedRevision = optionalPositiveIntArgument(
      call.arguments['expected_revision'],
    );
    if (call.arguments.containsKey('expected_revision') &&
        expectedRevision == null) {
      return appFileOperationFailure(
        'invalid_expected_revision',
        'Invalid expected_revision.',
        subject: 'Project file move',
      );
    }
    try {
      final moved = await projectRepository.moveFile(
        projectId: project.id,
        fileId: file.id,
        newFileName: targetName,
        expectedRevision: expectedRevision,
      );
      call.throwIfCancelled();
      if (moved == null) {
        return appFileOperationFailure(
          'file_not_found',
          'Project file not found.',
          subject: 'Project file move',
        );
      }
      return AgentCapabilityResult.ok({
        'file_id': moved.syncId ?? moved.id.toString(),
        'file_name': moved.fileName,
        'previous_file_name': file.fileName,
        'current_revision': moved.currentRevision,
        'moved': true,
      });
    } on ProjectFileOperationException catch (error) {
      return projectFileOperationFailure(error, 'Project file move');
    }
  }
}

/// Prepares a confirmation-bound tombstone draft without deleting the project file.
class AgentDeleteProjectFileCapability extends _ProjectCapability {
  const AgentDeleteProjectFileCapability(
    this.runRepository,
    super.projectRepository,
  );

  final AgentRunRepository runRepository;

  @override
  AgentCapabilityDefinition get definition => const AgentCapabilityDefinition(
    name: 'agent_project_delete_file',
    description:
        'Prepare confirmation for tombstoning a file in the attached project '
        'vault by file_id or exact file_name. This returns a confirmation '
        'draft only and never deletes the file.',
    requiredPermissionCategory: AgentPermissionCategory.projectVaultWrite,
    purity: AgentCapabilityPurity.sideEffecting,
    costClass: AgentCapabilityCostClass.cheap,
    parameters: {
      'type': 'object',
      'properties': {
        'file_id': {'type': 'string'},
        'file_name': {'type': 'string'},
        'reason': {'type': 'string'},
      },
    },
  );

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    call.throwIfCancelled();
    final resolved = await resolveFile(call);
    final project = resolved.project;
    final file = resolved.file;
    if (project == null || file == null) {
      return appFileOperationFailure(
        fileResolutionErrorType(resolved.error),
        resolved.error ?? 'Project file not found.',
        subject: 'Project file delete confirmation',
      );
    }
    final binding = projectFileTombstoneBinding(project: project, file: file);
    final draft = await runRepository.createExternalActionDraft(
      runId: call.run.id,
      provider: projectFileExternalActionProvider,
      actionType: AgentExternalActionType.projectFileTombstone,
      targetSummary: 'Project file ${file.fileName}',
      riskLevel: AgentExternalActionRiskLevel.high,
      sanitizedPayloadSummary:
          'Tombstone this app-owned project vault file; current revision '
          '${file.currentRevision}; restorable from local project history.',
      expiresAt: DateTime.now().toUtc().add(projectFileTombstoneTtl),
      context: {
        'project_id': project.id,
        'file_id': file.syncId ?? file.id.toString(),
        'current_revision': file.currentRevision,
      },
      operationBindingHash: binding,
    );
    return AgentCapabilityResult.ok(
      projectFileTombstoneDraftResult(
        draft,
        file: file,
        operationBindingHash: binding,
      ),
    );
  }
}

/// Tombstones a project file only when its confirmed identity and revision match.
class AgentExecuteProjectFileDeleteCapability extends _ProjectCapability {
  const AgentExecuteProjectFileDeleteCapability(
    this.runRepository,
    super.projectRepository,
  );

  final AgentRunRepository runRepository;

  @override
  AgentCapabilityDefinition get definition => const AgentCapabilityDefinition(
    name: 'agent_project_execute_delete_file',
    description:
        'Tombstone a project vault file only after a matching confirmed '
        'project file delete draft. The project id, file identity, file name, '
        'and current revision must match the confirmation binding.',
    requiredPermissionCategory: AgentPermissionCategory.projectVaultWrite,
    purity: AgentCapabilityPurity.sideEffecting,
    costClass: AgentCapabilityCostClass.cheap,
    parameters: {
      'type': 'object',
      'required': ['draft_id', 'confirmation_token'],
      'properties': {
        'draft_id': {'type': 'string', 'maxLength': 120},
        'confirmation_token': {'type': 'string', 'maxLength': 120},
        'file_id': {'type': 'string'},
        'file_name': {'type': 'string'},
      },
    },
  );

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    call.throwIfCancelled();
    final resolved = await resolveFile(call);
    final project = resolved.project;
    final file = resolved.file;
    if (project == null || file == null) {
      return appFileOperationFailure(
        fileResolutionErrorType(resolved.error),
        resolved.error ?? 'Project file not found.',
        subject: 'Project file delete',
      );
    }
    final binding = projectFileTombstoneBinding(project: project, file: file);
    final started = await beginConfirmedDraftExecution(
      runRepository: runRepository,
      call: call,
      actionType: AgentExternalActionType.projectFileTombstone,
      operationBindingHash: binding,
      provider: projectFileExternalActionProvider,
      failurePrefix: 'Project file delete',
    );
    if (started != null) return started;
    final deleted = await projectRepository.tombstoneFile(
      projectId: project.id,
      fileId: file.id,
      deletedBy: 'agent',
    );
    final completion = await completeConfirmedDraftExecution(
      runRepository: runRepository,
      call: call,
      actionType: AgentExternalActionType.projectFileTombstone,
      operationBindingHash: binding,
      provider: projectFileExternalActionProvider,
      failurePrefix: 'Project file delete',
    );
    if (completion != null) return completion;
    call.throwIfCancelled();
    return AgentCapabilityResult.ok({
      'file_id': file.syncId ?? file.id.toString(),
      'file_name': file.fileName,
      'deleted': deleted,
      'mode': 'tombstone',
    });
  }
}

/// Inspects supported project documents and returns stable bounded section selectors.
class AgentProjectDocumentOutlineCapability extends _ProjectCapability {
  const AgentProjectDocumentOutlineCapability(
    super.projectRepository,
    this.documentService,
  );

  final AgentDocumentService documentService;

  @override
  AgentCapabilityDefinition get definition => const AgentCapabilityDefinition(
    name: 'agent_project_document_outline',
    description:
        'Inspect a DOCX, XLSX, or PPTX project file and return stable section '
        'selectors for bounded document edits. For PDFs, returns honest '
        'unsupported status and safe fallback options without extracting text. '
        'Does not modify files.',
    requiredPermissionCategory: AgentPermissionCategory.projectVaultRead,
    purity: AgentCapabilityPurity.pureRead,
    costClass: AgentCapabilityCostClass.moderate,
    parameters: {
      'type': 'object',
      'properties': {
        'file_id': {'type': 'string'},
        'file_name': {'type': 'string'},
      },
    },
  );

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    call.throwIfCancelled();
    final resolved = await resolveFile(call);
    final project = resolved.project;
    final file = resolved.file;
    if (project == null || file == null) {
      return AgentCapabilityResult.failure(
        resolved.error ?? 'Project file not found.',
      );
    }
    final bytes = await projectRepository.readProjectFileBytes(
      projectId: project.id,
      fileId: file.id,
    );
    call.throwIfCancelled();
    if (bytes == null) {
      return AgentCapabilityResult.failure('Project file not found.');
    }
    final outline = await documentService.outline(
      bytes: bytes,
      fileName: file.fileName,
      mimeType: file.mimeType,
      cancellationSignal: call.cancellationSignal,
    );
    final fallback = outline.format == AgentDocumentFormat.pdf
        ? _pdfFallbackResultFields()
        : const <String, dynamic>{};
    return AgentCapabilityResult.ok({
      'file_id': file.syncId ?? file.id.toString(),
      'file_name': file.fileName,
      'current_revision': file.currentRevision,
      ...outline.toJson(),
      ...fallback,
    });
  }
}

/// Rewrites one supported document section as a new immutable project revision.
class AgentProjectRewriteDocumentSectionCapability extends _ProjectCapability {
  const AgentProjectRewriteDocumentSectionCapability(
    super.projectRepository,
    this.documentService,
  );

  final AgentDocumentService documentService;

  @override
  AgentCapabilityDefinition get definition => const AgentCapabilityDefinition(
    name: 'agent_project_rewrite_document_section',
    description:
        'Rewrite one stable DOCX/XLSX/PPTX section selector in the attached '
        'project vault and save the result as a new immutable file revision. '
        'Unsupported selectors are rejected. PDFs are never edited in place; '
        'PDF calls return safe fallback options instead.',
    requiredPermissionCategory: AgentPermissionCategory.projectVaultWrite,
    purity: AgentCapabilityPurity.sideEffecting,
    costClass: AgentCapabilityCostClass.moderate,
    parameters: {
      'type': 'object',
      'required': ['selector', 'replacement_text'],
      'properties': {
        'file_id': {'type': 'string'},
        'file_name': {'type': 'string'},
        'selector': {'type': 'string'},
        'replacement_text': {'type': 'string'},
        'expected_revision': {'type': 'integer', 'minimum': 1},
      },
    },
  );

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    call.throwIfCancelled();
    final resolved = await resolveFile(call);
    final project = resolved.project;
    final file = resolved.file;
    if (project == null || file == null) {
      return AgentCapabilityResult.failure(
        resolved.error ?? 'Project file not found.',
      );
    }
    final selector = call.arguments['selector']?.toString().trim();
    final replacementText = call.arguments['replacement_text']?.toString();
    if (selector == null || selector.isEmpty) {
      return AgentCapabilityResult.failure('Missing required selector.');
    }
    if (replacementText == null) {
      return AgentCapabilityResult.failure(
        'Missing required replacement_text.',
      );
    }
    final bytes = await projectRepository.readProjectFileBytes(
      projectId: project.id,
      fileId: file.id,
    );
    call.throwIfCancelled();
    if (bytes == null) {
      return AgentCapabilityResult.failure('Project file not found.');
    }
    final AgentDocumentRewriteResult rewrite;
    try {
      rewrite = await documentService.rewrite(
        bytes: bytes,
        fileName: file.fileName,
        mimeType: file.mimeType,
        selector: selector,
        replacementText: replacementText,
        cancellationSignal: call.cancellationSignal,
      );
    } on FormatException catch (error) {
      final format = documentService.formatFor(
        fileName: file.fileName,
        mimeType: file.mimeType,
      );
      if (format == AgentDocumentFormat.pdf) {
        return _pdfFallbackFailure(
          error.message.isEmpty
              ? agentDocumentPdfRewriteUnsupportedMessage
              : error.message,
        );
      }
      return AgentCapabilityResult.failure(error.message);
    }
    final expectedRevision =
        (call.arguments['expected_revision'] as num?)?.toInt() ??
        file.currentRevision;
    final ProjectFile updated;
    try {
      updated = await projectRepository.writeBinaryFile(
        projectId: project.id,
        fileId: file.id,
        fileName: file.fileName,
        bytes: rewrite.bytes,
        mode: ProjectVaultWriteMode.overwrite,
        mimeType: rewrite.mimeType,
        expectedRevision: expectedRevision,
        createdBy: 'agent',
        agentRunId: call.run.id,
      );
    } on StateError {
      return appFileOperationFailure(
        'revision_conflict',
        'Project file revision changed.',
        subject: 'Project document rewrite',
      );
    }
    call.throwIfCancelled();
    return AgentCapabilityResult.ok({
      'file_id': updated.syncId ?? updated.id.toString(),
      'file_name': updated.fileName,
      'kind': updated.kind.name,
      'mime_type': updated.mimeType,
      'format': rewrite.format.name,
      'current_revision': updated.currentRevision,
      'previous_revision': file.currentRevision,
      'rewritten_selector': rewrite.rewrittenSelector,
      'replacement_count': rewrite.replacementCount,
      'size_bytes': updated.fileSize,
    });
  }
}

AgentCapabilityResult _pdfFallbackFailure(String error) {
  return AgentCapabilityResult(
    data: {'error': error, ..._pdfFallbackResultFields()},
    error: error,
  );
}

Map<String, dynamic> _pdfFallbackResultFields() {
  return {
    'format': AgentDocumentFormat.pdf.name,
    'supported': false,
    'direct_edit_supported': false,
    'text_extraction_supported': false,
    'new_pdf_artifact_supported': true,
    'fallback_option_count': agentDocumentPdfFallbackOptions.length,
    'fallback_options': agentDocumentPdfFallbackOptions
        .map((option) => Map<String, dynamic>.from(option))
        .toList(growable: false),
  };
}

/// Returns a bounded text diff between two supported project document revisions.
class AgentProjectCompareDocumentVersionsCapability extends _ProjectCapability {
  const AgentProjectCompareDocumentVersionsCapability(
    super.projectRepository,
    this.documentService,
  );

  final AgentDocumentService documentService;

  @override
  AgentCapabilityDefinition get definition => const AgentCapabilityDefinition(
    name: 'agent_project_compare_document_versions',
    description:
        'Compare two revisions of a DOCX/XLSX/PPTX project file and return a '
        'bounded text diff summary. Raw project paths are never returned.',
    requiredPermissionCategory: AgentPermissionCategory.projectVaultRead,
    purity: AgentCapabilityPurity.pureRead,
    costClass: AgentCapabilityCostClass.moderate,
    parameters: {
      'type': 'object',
      'properties': {
        'file_id': {'type': 'string'},
        'file_name': {'type': 'string'},
        'base_revision': {'type': 'integer', 'minimum': 1},
        'target_revision': {'type': 'integer', 'minimum': 1},
        'max_excerpts': {'type': 'integer', 'minimum': 0, 'maximum': 80},
      },
    },
  );

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    call.throwIfCancelled();
    final resolved = await resolveFile(call);
    final project = resolved.project;
    final file = resolved.file;
    if (project == null || file == null) {
      return AgentCapabilityResult.failure(
        resolved.error ?? 'Project file not found.',
      );
    }
    final targetRevision =
        (call.arguments['target_revision'] as num?)?.toInt() ??
        file.currentRevision;
    final baseRevision =
        (call.arguments['base_revision'] as num?)?.toInt() ??
        (targetRevision > 1 ? targetRevision - 1 : targetRevision);
    final maxExcerpts = intArg(
      call,
      'max_excerpts',
      fallback: 40,
      min: 0,
      max: 80,
    );
    final oldBytes = await projectRepository.readProjectFileRevisionBytes(
      projectId: project.id,
      fileId: file.id,
      revisionNumber: baseRevision,
    );
    final newBytes = await projectRepository.readProjectFileRevisionBytes(
      projectId: project.id,
      fileId: file.id,
      revisionNumber: targetRevision,
    );
    call.throwIfCancelled();
    if (oldBytes == null || newBytes == null) {
      return AgentCapabilityResult.failure('Requested revision not found.');
    }
    final diff = await documentService.compare(
      oldBytes: oldBytes,
      newBytes: newBytes,
      fileName: file.fileName,
      mimeType: file.mimeType,
      maxExcerpts: maxExcerpts,
      cancellationSignal: call.cancellationSignal,
    );
    return AgentCapabilityResult.ok({
      'file_id': file.syncId ?? file.id.toString(),
      'file_name': file.fileName,
      'base_revision': baseRevision,
      'target_revision': targetRevision,
      ...diff.toJson(),
    });
  }
}
