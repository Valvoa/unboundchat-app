// SPDX-License-Identifier: MIT
part of '../agent_capability_kernel.dart';

Map<String, dynamic> _withArtifactFileNameNote(
  Map<String, dynamic> result, {
  required String query,
  required String createdFileName,
}) {
  final candidates = RegExp(
    r'[A-Za-z0-9_\-]+\.[A-Za-z0-9]{1,5}',
  ).allMatches(query).map((match) => match.group(0)!).toList();
  if (candidates.isEmpty ||
      candidates.length > 3 ||
      result.containsKey('note')) {
    return result;
  }

  final normalizedCreatedFileName = createdFileName.toLowerCase();
  if (candidates.any(
    (candidate) => candidate.toLowerCase() == normalizedCreatedFileName,
  )) {
    return result;
  }

  return {
    ...result,
    'note':
        "The user's request mentions '${candidates.first}'; if that exact "
        'filename was requested, create the artifact under that name.',
  };
}

/// Creates a bounded text artifact inside the current run workspace.
class AgentCreateArtifactCapability extends WorkspaceCapability {
  const AgentCreateArtifactCapability(super.workspaceRepository);

  @override
  AgentCapabilityDefinition get definition => const AgentCapabilityDefinition(
    name: 'agent_workspace_create_artifact',
    description: 'Create a text artifact inside the agent workspace.',
    requiredPermissionCategory: AgentPermissionCategory.workspaceArtifactWrite,
    purity: AgentCapabilityPurity.sideEffecting,
    costClass: AgentCapabilityCostClass.moderate,
    parameters: {
      'type': 'object',
      'required': ['file_name', 'content'],
      'properties': {
        'file_name': {'type': 'string'},
        'content': {'type': 'string'},
        'mime_type': {'type': 'string'},
      },
    },
  );

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    call.throwIfCancelled();
    final fileName = call.arguments['file_name'] as String?;
    final content = call.arguments['content'] as String?;
    if (fileName == null || fileName.trim().isEmpty) {
      return AgentCapabilityResult.failure('Missing required file_name.');
    }
    if (content == null) {
      return AgentCapabilityResult.failure('Missing required content.');
    }
    if (!isSafeFileNameArgument(fileName.trim())) {
      return AgentCapabilityResult.failure('Invalid artifact file name.');
    }
    if (content.length > maxArtifactContentChars) {
      return AgentCapabilityResult.failure('Artifact content is too large.');
    }

    final file = await workspaceRepository.createArtifact(
      run: call.run,
      fileName: fileName,
      content: content,
      mimeType: safeLegacyArtifactMime(call.arguments['mime_type']),
      metadata: {
        'artifactType': 'text',
        'contentCharCount': content.length,
        'generatedBy': 'agent_capability',
      },
    );
    call.throwIfCancelled();

    return AgentCapabilityResult.ok(
      _withArtifactFileNameNote(
        {
          'file_id': file.syncId ?? file.id.toString(),
          'file_name': file.fileName,
          'kind': file.kind.name,
          'mime_type': file.mimeType,
          'size_bytes': file.fileSize,
        },
        query: call.run.query,
        createdFileName: file.fileName,
      ),
    );
  }
}

abstract class _TypedArtifactCapability extends WorkspaceCapability {
  const _TypedArtifactCapability(
    super.workspaceRepository, {
    required this.capabilityName,
    required this.description,
    required this.artifactType,
    required this.expectedExtension,
    required this.mimeType,
  });

  final String capabilityName;
  final String description;
  final String artifactType;
  final String expectedExtension;
  final String mimeType;

  @override
  AgentCapabilityDefinition get definition => AgentCapabilityDefinition(
    name: capabilityName,
    description: description,
    requiredPermissionCategory: AgentPermissionCategory.workspaceArtifactWrite,
    purity: AgentCapabilityPurity.sideEffecting,
    costClass: AgentCapabilityCostClass.moderate,
    parameters: const {
      'type': 'object',
      'required': ['file_name', 'content'],
      'properties': {
        'file_name': {'type': 'string'},
        'content': {'type': 'string'},
      },
    },
  );

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    call.throwIfCancelled();
    final fileName = call.arguments['file_name'] as String?;
    final content = call.arguments['content'] as String?;
    if (fileName == null || fileName.trim().isEmpty) {
      return AgentCapabilityResult.failure('Missing required file_name.');
    }
    if (content == null) {
      return AgentCapabilityResult.failure('Missing required content.');
    }
    final safeName = typedArtifactFileName(fileName, expectedExtension);
    if (safeName == null) {
      return AgentCapabilityResult.failure('Invalid artifact file name.');
    }
    if (content.length > maxArtifactContentChars) {
      return AgentCapabilityResult.failure('Artifact content is too large.');
    }
    final validationError = validateContent(content);
    if (validationError != null) {
      return AgentCapabilityResult.failure(validationError);
    }
    final file = await workspaceRepository.createArtifact(
      run: call.run,
      fileName: safeName,
      content: content,
      mimeType: mimeType,
      metadata: {
        'artifactType': artifactType,
        'format': expectedExtension.replaceFirst('.', ''),
        'contentCharCount': content.length,
        'generatedBy': 'agent_capability',
      },
    );
    call.throwIfCancelled();
    return AgentCapabilityResult.ok(
      _withArtifactFileNameNote(
        {
          'file_id': file.syncId ?? file.id.toString(),
          'file_name': file.fileName,
          'kind': file.kind.name,
          'mime_type': file.mimeType,
          'artifact_type': artifactType,
          'size_bytes': file.fileSize,
        },
        query: call.run.query,
        createdFileName: file.fileName,
      ),
    );
  }

  String? validateContent(String content) => null;
}

/// Writes bounded Markdown to a generated workspace file without executing it.
class AgentWriteMarkdownArtifactCapability extends _TypedArtifactCapability {
  const AgentWriteMarkdownArtifactCapability(super.workspaceRepository)
    : super(
        capabilityName: 'agent_workspace_write_markdown_artifact',
        description:
            'Write a bounded Markdown artifact into the agent workspace. This '
            'does not execute code and only creates a generated .md file.',
        artifactType: 'markdown',
        expectedExtension: '.md',
        mimeType: 'text/markdown',
      );
}

/// Writes bounded plain text to a generated workspace file.
class AgentWriteTextArtifactCapability extends _TypedArtifactCapability {
  const AgentWriteTextArtifactCapability(super.workspaceRepository)
    : super(
        capabilityName: 'agent_workspace_write_text_artifact',
        description:
            'Write a bounded plain-text artifact into the agent workspace. This '
            'does not execute code and only creates a generated .txt file.',
        artifactType: 'text',
        expectedExtension: '.txt',
        mimeType: 'text/plain',
      );
}

/// Validates and writes bounded JSON to a generated workspace file.
class AgentWriteJsonArtifactCapability extends _TypedArtifactCapability {
  const AgentWriteJsonArtifactCapability(super.workspaceRepository)
    : super(
        capabilityName: 'agent_workspace_write_json_artifact',
        description:
            'Write a bounded JSON artifact into the agent workspace after '
            'validating it with JSON decoding.',
        artifactType: 'json',
        expectedExtension: '.json',
        mimeType: 'application/json',
      );

  @override
  String? validateContent(String content) {
    String? validationError;
    try {
      jsonDecode(content);
      return null;
    } on FormatException {
      validationError = 'JSON artifact content is invalid.';
    }
    return validationError;
  }
}

/// Validates bounded CSV rows before writing a generated workspace file.
class AgentWriteCsvArtifactCapability extends _TypedArtifactCapability {
  const AgentWriteCsvArtifactCapability(super.workspaceRepository)
    : super(
        capabilityName: 'agent_workspace_write_csv_artifact',
        description:
            'Write a bounded CSV artifact into the agent workspace after '
            'validating that it contains non-empty bounded rows.',
        artifactType: 'csv',
        expectedExtension: '.csv',
        mimeType: 'text/csv',
      );

  @override
  String? validateContent(String content) {
    final parsed = parseAgentCsvRowsBounded(
      content,
      maxRows: 1000,
      maxColumns: maxTableColumns,
      maxCellChars: maxTableCellChars,
    );
    if (parsed.rows.isEmpty || parsed.rows.first.isEmpty) {
      return 'CSV artifact content is empty.';
    }
    return null;
  }
}

abstract class _GeneratedDocumentArtifactCapability
    extends WorkspaceCapability {
  const _GeneratedDocumentArtifactCapability(
    super.workspaceRepository,
    this.documentService, {
    required this.capabilityName,
    required this.description,
    required this.artifactType,
    required this.expectedExtension,
  });

  final AgentDocumentService documentService;
  final String capabilityName;
  final String description;
  final String artifactType;
  final String expectedExtension;

  @override
  AgentCapabilityDefinition get definition => AgentCapabilityDefinition(
    name: capabilityName,
    description: description,
    requiredPermissionCategory: AgentPermissionCategory.workspaceArtifactWrite,
    purity: AgentCapabilityPurity.sideEffecting,
    costClass: AgentCapabilityCostClass.moderate,
    parameters: parameters,
  );

  Map<String, dynamic> get parameters;

  Future<AgentGeneratedDocument> buildDocument(
    AgentCapabilityCall call,
    String safeName,
  );

  String extractedPreviewText(AgentCapabilityCall call);

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    call.throwIfCancelled();
    final fileName = call.arguments['file_name']?.toString().trim();
    if (fileName == null || fileName.isEmpty) {
      return AgentCapabilityResult.failure('Missing required file_name.');
    }
    final safeName = typedArtifactFileName(fileName, expectedExtension);
    if (safeName == null) {
      return AgentCapabilityResult.failure('Invalid artifact file name.');
    }
    final AgentGeneratedDocument generated;
    try {
      generated = await buildDocument(call, safeName);
    } on FormatException catch (error) {
      return AgentCapabilityResult.failure(error.message);
    }
    if (generated.bytes.length > maxGeneratedDocumentBytes) {
      return AgentCapabilityResult.failure('Generated document is too large.');
    }
    final file = await workspaceRepository.createBinaryArtifact(
      run: call.run,
      fileName: generated.fileName,
      bytes: generated.bytes,
      mimeType: generated.mimeType,
      extractedText: extractedPreviewText(call),
      metadata: {
        'artifactType': artifactType,
        'format': generated.format.name,
        'byteCount': generated.bytes.length,
        'generatedBy': 'agent_capability',
      },
    );
    call.throwIfCancelled();
    return AgentCapabilityResult.ok(
      _withArtifactFileNameNote(
        {
          'file_id': file.syncId ?? file.id.toString(),
          'file_name': file.fileName,
          'kind': file.kind.name,
          'mime_type': file.mimeType,
          'artifact_type': artifactType,
          'format': generated.format.name,
          'size_bytes': file.fileSize,
        },
        query: call.run.query,
        createdFileName: file.fileName,
      ),
    );
  }
}

/// Generates a new DOCX artifact locally from bounded plain text.
class AgentWriteDocxArtifactCapability
    extends _GeneratedDocumentArtifactCapability {
  const AgentWriteDocxArtifactCapability(
    super.workspaceRepository,
    super.documentService,
  ) : super(
        capabilityName: 'agent_workspace_write_docx_artifact',
        description:
            'Create a generated DOCX artifact from bounded plain text. This '
            'does not edit existing files or execute external converters.',
        artifactType: 'docx',
        expectedExtension: '.docx',
      );

  @override
  Map<String, dynamic> get parameters => const {
    'type': 'object',
    'required': ['file_name', 'content'],
    'properties': {
      'file_name': {'type': 'string'},
      'content': {'type': 'string'},
    },
  };

  @override
  Future<AgentGeneratedDocument> buildDocument(
    AgentCapabilityCall call,
    String safeName,
  ) {
    final content = call.arguments['content']?.toString();
    if (content == null) {
      throw const FormatException('Missing required content.');
    }
    if (content.length > maxArtifactContentChars) {
      throw const FormatException('Document content is too large.');
    }
    return documentService.buildDocx(fileName: safeName, content: content);
  }

  @override
  String extractedPreviewText(AgentCapabilityCall call) {
    return call.arguments['content']?.toString() ?? '';
  }
}

/// Generates a new PDF artifact locally without editing an existing PDF.
class AgentWritePdfArtifactCapability
    extends _GeneratedDocumentArtifactCapability {
  const AgentWritePdfArtifactCapability(
    super.workspaceRepository,
    super.documentService,
  ) : super(
        capabilityName: 'agent_workspace_write_pdf_artifact',
        description:
            'Create a generated PDF artifact from bounded plain text using '
            'the app-owned PDF renderer. This can create a new annotated PDF '
            'fallback, but it does not edit an existing PDF.',
        artifactType: 'pdf',
        expectedExtension: '.pdf',
      );

  @override
  Map<String, dynamic> get parameters => const {
    'type': 'object',
    'required': ['file_name', 'content'],
    'properties': {
      'file_name': {'type': 'string'},
      'content': {'type': 'string'},
    },
  };

  @override
  Future<AgentGeneratedDocument> buildDocument(
    AgentCapabilityCall call,
    String safeName,
  ) {
    final content = call.arguments['content']?.toString();
    if (content == null) {
      throw const FormatException('Missing required content.');
    }
    // Match the renderer's 300 nonempty-paragraph bound before publication,
    // so the persisted searchable preview never claims omitted PDF content.
    if (content.length > maxArtifactContentChars ||
        content
                .replaceAll('\r\n', '\n')
                .replaceAll('\r', '\n')
                .split('\n')
                .where((line) => line.trim().isNotEmpty)
                .length >
            300) {
      throw const FormatException('Document content is too large.');
    }
    return documentService.buildPdf(fileName: safeName, content: content);
  }

  @override
  String extractedPreviewText(AgentCapabilityCall call) {
    return call.arguments['content']?.toString() ?? '';
  }
}

/// Generates a bounded single- or multi-sheet XLSX workspace artifact.
class AgentWriteXlsxArtifactCapability
    extends _GeneratedDocumentArtifactCapability {
  const AgentWriteXlsxArtifactCapability(
    super.workspaceRepository,
    super.documentService,
  ) : super(
        capabilityName: 'agent_workspace_write_xlsx_artifact',
        description:
            'Create a generated XLSX artifact from bounded rows. Provide rows '
            'as an array of arrays or as delimited text.',
        artifactType: 'xlsx',
        expectedExtension: '.xlsx',
      );

  @override
  Map<String, dynamic> get parameters => const {
    'type': 'object',
    'required': ['file_name'],
    'properties': {
      'file_name': {'type': 'string'},
      'sheet_name': {'type': 'string'},
      'rows': {
        'type': 'array',
        'items': {
          'type': 'array',
          'items': {'type': 'string'},
        },
      },
      'sheets': {
        'type': 'array',
        'maxItems': maxDocumentSheets,
        'items': {
          'type': 'object',
          'properties': {
            'sheet_name': {'type': 'string'},
            'rows': {
              'type': 'array',
              'items': {
                'type': 'array',
                'items': {'type': 'string'},
              },
            },
            'content': {'type': 'string'},
          },
        },
      },
      'content': {'type': 'string'},
    },
  };

  @override
  Future<AgentGeneratedDocument> buildDocument(
    AgentCapabilityCall call,
    String safeName,
  ) {
    final sheets = xlsxSheetsFromArgument(call.arguments['sheets']);
    if (sheets != null) {
      if (sheets.isEmpty) {
        throw const FormatException('Spreadsheet sheets are required.');
      }
      return documentService.buildXlsxWorkbook(
        fileName: safeName,
        sheets: sheets,
      );
    }
    final rows = rowsFromArgument(
      call.arguments['rows'],
      fallbackText: call.arguments['content']?.toString(),
    );
    if (rows.isEmpty) {
      throw const FormatException('Spreadsheet rows are required.');
    }
    final sheetName =
        call.arguments['sheet_name']?.toString().trim() ?? 'Sheet1';
    return documentService.buildXlsx(
      fileName: safeName,
      rows: rows,
      sheetName: sheetName.isEmpty ? 'Sheet1' : sheetName,
    );
  }

  @override
  String extractedPreviewText(AgentCapabilityCall call) {
    final sheets = xlsxSheetsFromArgument(call.arguments['sheets']);
    if (sheets != null) {
      return sheets
          .expand((sheet) => sheet.rows)
          .map((row) => row.join('\t'))
          .join('\n');
    }
    return rowsFromArgument(
      call.arguments['rows'],
      fallbackText: call.arguments['content']?.toString(),
    ).map((row) => row.join('\t')).join('\n');
  }
}

/// Generates a PPTX workspace artifact locally from bounded slide specifications.
class AgentWritePptxArtifactCapability
    extends _GeneratedDocumentArtifactCapability {
  const AgentWritePptxArtifactCapability(
    super.workspaceRepository,
    super.documentService,
  ) : super(
        capabilityName: 'agent_workspace_write_pptx_artifact',
        description:
            'Create a generated PPTX artifact from bounded slide title/body '
            'objects. This is local OOXML generation only.',
        artifactType: 'pptx',
        expectedExtension: '.pptx',
      );

  @override
  Map<String, dynamic> get parameters => const {
    'type': 'object',
    'required': ['file_name', 'slides'],
    'properties': {
      'file_name': {'type': 'string'},
      'slides': {
        'type': 'array',
        'items': {
          'type': 'object',
          'properties': {
            'title': {'type': 'string'},
            'body': {'type': 'string'},
          },
        },
      },
    },
  };

  @override
  Future<AgentGeneratedDocument> buildDocument(
    AgentCapabilityCall call,
    String safeName,
  ) {
    final slides = slidesFromArgument(call.arguments['slides']);
    if (slides.isEmpty) {
      throw const FormatException('Slides are required.');
    }
    return documentService.buildPptx(fileName: safeName, slides: slides);
  }

  @override
  String extractedPreviewText(AgentCapabilityCall call) {
    return slidesFromArgument(
      call.arguments['slides'],
    ).map((slide) => '${slide.title}\n${slide.body}'.trim()).join('\n\n');
  }
}

/// Writes a note as Markdown without copying its body into run metadata.
class AgentWriteNoteCapability extends WorkspaceCapability {
  const AgentWriteNoteCapability(super.workspaceRepository);

  @override
  AgentCapabilityDefinition get definition => const AgentCapabilityDefinition(
    name: 'agent_workspace_write_note',
    description:
        'Write a structured note as a generated Markdown artifact. This stores '
        'the note body only in the artifact file, not in run metadata.',
    requiredPermissionCategory: AgentPermissionCategory.workspaceArtifactWrite,
    purity: AgentCapabilityPurity.sideEffecting,
    costClass: AgentCapabilityCostClass.moderate,
    parameters: {
      'type': 'object',
      'required': ['title', 'body'],
      'properties': {
        'title': {'type': 'string'},
        'body': {'type': 'string'},
        'tags': {
          'type': 'array',
          'items': {'type': 'string'},
        },
        'file_name': {'type': 'string'},
      },
    },
  );

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    call.throwIfCancelled();
    final title = call.arguments['title']?.toString().trim();
    final body = call.arguments['body']?.toString();
    if (title == null || title.isEmpty) {
      return AgentCapabilityResult.failure('Missing required title.');
    }
    if (body == null || body.trim().isEmpty) {
      return AgentCapabilityResult.failure('Missing required body.');
    }
    if (title.length > 160 || body.length > maxArtifactContentChars) {
      return AgentCapabilityResult.failure('Note content is too large.');
    }
    final tags = safeTags(call.arguments['tags']);
    final rawFileName = call.arguments['file_name']?.toString();
    final fileName = typedArtifactFileName(
      rawFileName ?? fileStemFromTitle(title),
      '.md',
    );
    if (fileName == null) {
      return AgentCapabilityResult.failure('Invalid note file name.');
    }
    final markdown = noteMarkdown(title: title, body: body, tags: tags);
    final file = await workspaceRepository.createArtifact(
      run: call.run,
      fileName: fileName,
      content: markdown,
      mimeType: 'text/markdown',
      metadata: {
        'artifactType': 'note',
        'format': 'markdown',
        'contentCharCount': markdown.length,
        'noteTagCount': tags.length,
        'generatedBy': 'agent_capability',
      },
    );
    call.throwIfCancelled();
    return AgentCapabilityResult.ok(
      _withArtifactFileNameNote(
        {
          'file_id': file.syncId ?? file.id.toString(),
          'file_name': file.fileName,
          'kind': file.kind.name,
          'mime_type': file.mimeType,
          'artifact_type': 'note',
          'tag_count': tags.length,
          'size_bytes': file.fileSize,
        },
        query: call.run.query,
        createdFileName: file.fileName,
      ),
    );
  }
}
