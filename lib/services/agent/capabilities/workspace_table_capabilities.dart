// SPDX-License-Identifier: MIT
part of '../agent_capability_kernel.dart';

/// Parses a workspace CSV into bounded preview rows.
class AgentParseCsvCapability extends WorkspaceCapability {
  const AgentParseCsvCapability(super.workspaceRepository);

  @override
  AgentCapabilityDefinition get definition => const AgentCapabilityDefinition(
    name: 'agent_workspace_parse_csv',
    description: 'Parse a CSV workspace file and return preview rows.',
    requiredPermissionCategory: AgentPermissionCategory.workspaceContentRead,
    purity: AgentCapabilityPurity.pureRead,
    costClass: AgentCapabilityCostClass.moderate,
    parameters: {
      'type': 'object',
      'properties': {
        'file_id': {'type': 'string'},
        'file_name': {'type': 'string'},
        'max_rows': {'type': 'integer', 'minimum': 1, 'maximum': 500},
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

    final maxRows = intArg(call, 'max_rows', fallback: 50, min: 1, max: 500);
    final text = await readWorkspaceText(
      call,
      file,
      maxChars: maxTableChars,
      requireExtractedOrText: true,
    );
    call.throwIfCancelled();
    if (!text.supported) {
      return AgentCapabilityResult.failure('Workspace file is not text.');
    }
    final table = parseAgentCsvTable(
      text.content,
      maxRows: maxTableRows,
      maxColumns: maxTableColumns,
      maxCellChars: maxTableCellChars,
    );
    call.throwIfCancelled();
    if (table.columns.isEmpty) {
      return AgentCapabilityResult.ok({
        'file_id': file.syncId ?? file.id.toString(),
        'file_name': file.fileName,
        'columns': const [],
        'row_count': 0,
        'column_count': 0,
        'preview': const [],
      });
    }

    return AgentCapabilityResult.ok({
      'file_id': file.syncId ?? file.id.toString(),
      'file_name': file.fileName,
      'columns': table.columns,
      'row_count': table.rows.length,
      'column_count': table.columns.length,
      'preview': table.preview(maxRows),
      'numeric_summary': agentNumericSummary(table.columns, table.rawRows),
      'truncated': table.truncated || text.truncated,
    });
  }
}

/// Profiles bounded CSV or XLSX data and proposes cleaning without mutating it.
class AgentProfileTableCapability extends WorkspaceCapability {
  const AgentProfileTableCapability(
    super.workspaceRepository, [
    this.documentService = const AgentDocumentService(),
  ]);

  final AgentDocumentService documentService;

  @override
  AgentCapabilityDefinition get definition => const AgentCapabilityDefinition(
    name: 'agent_workspace_profile_table',
    description:
        'Profile a CSV or XLSX workbook workspace file with row/column counts, '
        'missing values, inferred types, duplicates, numeric summaries, '
        'date candidates, header issues, and a plan-only cleaning plan.',
    requiredPermissionCategory: AgentPermissionCategory.workspaceContentRead,
    purity: AgentCapabilityPurity.pureRead,
    costClass: AgentCapabilityCostClass.moderate,
    parameters: {
      'type': 'object',
      'properties': {
        'file_id': {'type': 'string'},
        'file_name': {'type': 'string'},
        'max_preview_rows': {'type': 'integer', 'minimum': 1, 'maximum': 50},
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
    final maxPreviewRows = intArg(
      call,
      'max_preview_rows',
      fallback: 10,
      min: 1,
      max: 50,
    );

    final format = documentService.formatFor(
      fileName: file.fileName,
      mimeType: file.mimeType,
    );
    if (format == AgentDocumentFormat.xlsx) {
      return _profileWorkbook(
        call: call,
        file: file,
        maxPreviewRows: maxPreviewRows,
      );
    }

    final text = await readWorkspaceText(
      call,
      file,
      maxChars: maxTableChars,
      requireExtractedOrText: true,
    );
    call.throwIfCancelled();
    if (!text.supported) {
      return AgentCapabilityResult.failure('Workspace file is not text.');
    }
    final table = parseAgentCsvTable(
      text.content,
      maxRows: maxTableRows,
      maxColumns: maxTableColumns,
      maxCellChars: maxTableCellChars,
    );
    call.throwIfCancelled();
    if (table.columns.isEmpty) {
      return AgentCapabilityResult.ok({
        'file_id': file.syncId ?? file.id.toString(),
        'file_name': file.fileName,
        'format': 'csv',
        'plan_only': true,
        'cleaning_plan': const [],
        'row_count': 0,
        'column_count': 0,
        'columns': const [],
        'missing_counts': const {},
        'inferred_types': const {},
        'duplicate_rows': const {
          'duplicate_row_count': 0,
          'duplicate_group_count': 0,
          'groups': [],
          'groups_truncated': false,
        },
        'numeric_summary': const {},
        'date_candidates': const {},
        'header_issues': const [],
        'preview': const [],
        'truncated': table.truncated || text.truncated,
      });
    }
    final profile = buildAgentTableProfile(
      columns: table.columns,
      rawRows: table.rawRows,
      rawHeaders: table.rawHeaders,
      truncated: table.truncated || text.truncated,
      maxPreviewRows: maxPreviewRows,
    );
    return AgentCapabilityResult.ok({
      'file_id': file.syncId ?? file.id.toString(),
      'file_name': file.fileName,
      'format': 'csv',
      ...profile,
    });
  }

  Future<AgentCapabilityResult> _profileWorkbook({
    required AgentCapabilityCall call,
    required AgentWorkspaceFile file,
    required int maxPreviewRows,
  }) async {
    if (file.fileSize > agentDocumentMaxOfficePackageBytes) {
      return AgentCapabilityResult.failure(
        'Workbook file is too large to process. Maximum supported '
        'package size is 25 MB.',
      );
    }
    final bytes = await workspaceRepository.readStoredFileBytes(
      runId: call.run.id,
      fileId: file.id,
    );
    call.throwIfCancelled();
    if (bytes == null) {
      return AgentCapabilityResult.failure('Workspace file not found.');
    }
    final workbook = await documentService.readWorkbookTables(
      bytes: bytes,
      fileName: file.fileName,
      mimeType: file.mimeType,
      maxRows: maxTableRows + 1,
      maxColumns: maxTableColumns,
      maxCellChars: maxTableCellChars,
      cancellationSignal: call.cancellationSignal,
    );
    call.throwIfCancelled();
    if (!workbook.supported) {
      return AgentCapabilityResult.failure(
        workbook.error ?? 'Workbook could not be profiled.',
      );
    }

    final sheetProfiles = <Map<String, dynamic>>[];
    var totalRows = 0;
    var maxColumnCount = 0;
    var truncated = workbook.truncated;
    for (final sheet in workbook.sheets) {
      final rawHeaders = agentTableHeaderWithRowWidth(
        sheet.rawHeaders,
        sheet.rows,
        maxColumns: maxTableColumns,
      );
      final columns = normalizeAgentTableColumns(
        rawHeaders,
        maxColumns: maxTableColumns,
      );
      final profile = buildAgentTableProfile(
        columns: columns,
        rawRows: sheet.rows,
        rawHeaders: rawHeaders,
        truncated: sheet.truncated,
        maxPreviewRows: maxPreviewRows,
        sheetName: sheet.sheetName,
      );
      totalRows += sheet.rows.length;
      if (columns.length > maxColumnCount) maxColumnCount = columns.length;
      if (sheet.truncated) truncated = true;
      sheetProfiles.add({
        'sheet_name': sheet.sheetName,
        'dimension': sheet.dimension,
        'non_empty_cell_count': sheet.nonEmptyCellCount,
        ...profile,
      });
    }
    final cleaningPlan = sheetProfiles
        .expand(
          (sheet) => (sheet['cleaning_plan'] as List<dynamic>? ?? const []),
        )
        .take(50)
        .toList(growable: false);
    return AgentCapabilityResult.ok({
      'file_id': file.syncId ?? file.id.toString(),
      'file_name': file.fileName,
      'format': 'xlsx',
      'plan_only': true,
      'cleaning_plan': cleaningPlan,
      'sheet_count': workbook.sheets.length,
      'row_count': totalRows,
      'column_count': maxColumnCount,
      'sheets': sheetProfiles,
      'truncated': truncated,
    });
  }
}

/// Runs bounded filters, sorting, selection, and aggregation over CSV or XLSX data.
class AgentQueryTableCapability extends WorkspaceCapability {
  const AgentQueryTableCapability(
    super.workspaceRepository, [
    this.documentService = const AgentDocumentService(),
  ]);

  final AgentDocumentService documentService;

  @override
  AgentCapabilityDefinition get definition => const AgentCapabilityDefinition(
    name: 'agent_workspace_query_table',
    description:
        'Query a CSV/table or XLSX workspace file with strict filters, '
        'sorting, selected columns, bounded records, and optional grouped '
        'aggregates. XLSX reads cached sheet cell values only. Supported '
        'filter operators: eq, neq, contains, gt, gte, lt, lte, is_empty, '
        'not_empty. Supported aggregate operations: count, sum, avg, min, max.',
    requiredPermissionCategory: AgentPermissionCategory.workspaceContentRead,
    purity: AgentCapabilityPurity.pureRead,
    costClass: AgentCapabilityCostClass.moderate,
    parameters: {
      'type': 'object',
      'properties': {
        'file_id': {'type': 'string'},
        'file_name': {'type': 'string'},
        'sheet_index': {'type': 'integer', 'minimum': 0, 'maximum': 200},
        'sheet_name': {'type': 'string'},
        'select_columns': {
          'type': 'array',
          'items': {'type': 'string'},
          'maxItems': maxTableColumns,
        },
        'filters': {
          'type': 'array',
          'items': {
            'type': 'object',
            'required': ['column', 'op'],
            'properties': {
              'column': {'type': 'string'},
              'op': {
                'type': 'string',
                'enum': [
                  'eq',
                  'neq',
                  'contains',
                  'gt',
                  'gte',
                  'lt',
                  'lte',
                  'is_empty',
                  'not_empty',
                ],
              },
              'value': {'type': 'string'},
            },
          },
        },
        'sort': {
          'type': 'object',
          'properties': {
            'column': {'type': 'string'},
            'direction': {
              'type': 'string',
              'enum': ['asc', 'desc'],
            },
          },
        },
        'group_by': {'type': 'string'},
        'aggregations': {
          'type': 'array',
          'items': {
            'type': 'object',
            'required': ['op'],
            'properties': {
              'op': {
                'type': 'string',
                'enum': ['count', 'sum', 'avg', 'min', 'max'],
              },
              'column': {'type': 'string'},
              'as': {'type': 'string'},
            },
          },
        },
        'limit': {'type': 'integer', 'minimum': 1, 'maximum': 100},
      },
    },
  );

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    call.throwIfCancelled();
    final loaded = await loadTable(call, documentService: documentService);
    if (loaded.error != null) {
      return AgentCapabilityResult.failure(loaded.error!);
    }
    final table = loaded.table!;
    final file = loaded.file!;
    final filters = parseAgentTableFilters(
      call.arguments['filters'],
      table.columns,
    );
    if (filters.error != null) {
      return AgentCapabilityResult.failure(filters.error!);
    }
    final sort = parseAgentTableSort(call.arguments['sort'], table.columns);
    if (sort.error != null) return AgentCapabilityResult.failure(sort.error!);
    final select = parseAgentTableSelectColumns(
      call.arguments['select_columns'],
      table.columns,
    );
    if (select.error != null) {
      return AgentCapabilityResult.failure(select.error!);
    }
    final limit = intArg(call, 'limit', fallback: 25, min: 1, max: 100);
    final groupBy = call.arguments['group_by']?.toString().trim();
    var aggregations = const <AgentTableAggregation>[];
    if (groupBy != null && groupBy.isNotEmpty) {
      if (!table.columns.contains(groupBy)) {
        return AgentCapabilityResult.failure('Unknown group_by column.');
      }
      final parsed = parseAgentTableAggregations(
        call.arguments['aggregations'],
        table.columns,
      );
      if (parsed.error != null) {
        return AgentCapabilityResult.failure(parsed.error!);
      }
      aggregations = parsed.aggregations;
    }
    final result = queryAgentTable(
      table,
      AgentTableQueryRequest(
        filters: filters.filters,
        sort: sort.sort,
        selectColumns: select.columns,
        groupBy: groupBy == null || groupBy.isEmpty ? null : groupBy,
        aggregations: aggregations,
        limit: limit,
      ),
    );
    final sheetFields = {
      if (loaded.sheetIndex != null) 'sheet_index': loaded.sheetIndex,
      if (loaded.sheetName != null) 'sheet_name': loaded.sheetName,
    };
    if (result.groupBy != null) {
      return AgentCapabilityResult.ok({
        'file_id': file.syncId ?? file.id.toString(),
        'file_name': file.fileName,
        'format': loaded.sourceFormat,
        ...sheetFields,
        'row_count': result.rowCount,
        'matched_row_count': result.matchedRowCount,
        'group_by': result.groupBy,
        'groups': result.groups,
        'returned_group_count': result.returnedGroupCount,
        'truncated': result.truncated || loaded.textTruncated,
      });
    }
    return AgentCapabilityResult.ok({
      'file_id': file.syncId ?? file.id.toString(),
      'file_name': file.fileName,
      'format': loaded.sourceFormat,
      ...sheetFields,
      'row_count': result.rowCount,
      'matched_row_count': result.matchedRowCount,
      'columns': select.columns ?? table.columns,
      'records': result.records,
      'returned_record_count': result.returnedRecordCount,
      'truncated': result.truncated || loaded.textTruncated,
    });
  }
}

/// Creates a derived CSV or XLSX artifact without mutating the source workbook.
class AgentTransformTableCapability extends WorkspaceCapability {
  const AgentTransformTableCapability(
    super.workspaceRepository,
    this.documentService,
  );

  final AgentDocumentService documentService;

  @override
  AgentCapabilityDefinition get definition => const AgentCapabilityDefinition(
    name: 'agent_workspace_transform_table',
    description:
        'Create a derived CSV or XLSX artifact from a CSV/table or XLSX '
        'workspace file using bounded filters, sorts, selected columns, '
        'grouped aggregates, dedupe, trim whitespace, normalize headers, '
        'fill missing cells, and drop missing rows. This never mutates the '
        'source workbook and XLSX reads cached sheet values only.',
    requiredPermissionCategory: AgentPermissionCategory.workspaceArtifactWrite,
    purity: AgentCapabilityPurity.sideEffecting,
    costClass: AgentCapabilityCostClass.moderate,
    requiredPermissionCategories: [
      AgentPermissionCategory.workspaceContentRead,
      AgentPermissionCategory.workspaceArtifactWrite,
    ],
    parameters: {
      'type': 'object',
      'properties': {
        'file_id': {'type': 'string'},
        'file_name': {'type': 'string'},
        'sheet_index': {'type': 'integer', 'minimum': 0, 'maximum': 200},
        'sheet_name': {'type': 'string'},
        'output_file_name': {'type': 'string', 'maxLength': maxFileNameChars},
        'output_format': {
          'type': 'string',
          'enum': ['csv', 'xlsx', 'draft'],
        },
        'output_sheet_name': {'type': 'string', 'maxLength': 31},
        'dry_run': {'type': 'boolean'},
        'max_preview_rows': {'type': 'integer', 'minimum': 1, 'maximum': 50},
        'operations': {
          'type': 'array',
          'maxItems': 20,
          'items': {
            'type': 'object',
            'required': ['op'],
            'properties': {
              'op': {
                'type': 'string',
                'enum': [
                  'filter',
                  'sort',
                  'select_columns',
                  'group_by',
                  'dedupe',
                  'trim_whitespace',
                  'normalize_headers',
                  'fill_missing',
                  'drop_missing',
                ],
              },
              'column': {'type': 'string'},
              'columns': {
                'type': 'array',
                'items': {'type': 'string'},
                'maxItems': maxTableColumns,
              },
              'value': {'type': 'string'},
              'direction': {
                'type': 'string',
                'enum': ['asc', 'desc'],
              },
              'filters': {
                'type': 'array',
                'items': {
                  'type': 'object',
                  'required': ['column', 'op'],
                  'properties': {
                    'column': {'type': 'string'},
                    'op': {
                      'type': 'string',
                      'enum': [
                        'eq',
                        'neq',
                        'contains',
                        'gt',
                        'gte',
                        'lt',
                        'lte',
                        'is_empty',
                        'not_empty',
                      ],
                    },
                    'value': {'type': 'string'},
                  },
                },
              },
              'sort': {
                'type': 'object',
                'properties': {
                  'column': {'type': 'string'},
                  'direction': {
                    'type': 'string',
                    'enum': ['asc', 'desc'],
                  },
                },
              },
              'aggregations': {
                'type': 'array',
                'items': {
                  'type': 'object',
                  'required': ['op'],
                  'properties': {
                    'op': {
                      'type': 'string',
                      'enum': ['count', 'sum', 'avg', 'min', 'max'],
                    },
                    'column': {'type': 'string'},
                    'as': {'type': 'string'},
                  },
                },
              },
            },
          },
        },
        'filters': {
          'type': 'array',
          'items': {
            'type': 'object',
            'required': ['column', 'op'],
            'properties': {
              'column': {'type': 'string'},
              'op': {
                'type': 'string',
                'enum': [
                  'eq',
                  'neq',
                  'contains',
                  'gt',
                  'gte',
                  'lt',
                  'lte',
                  'is_empty',
                  'not_empty',
                ],
              },
              'value': {'type': 'string'},
            },
          },
        },
        'sort': {
          'type': 'object',
          'properties': {
            'column': {'type': 'string'},
            'direction': {
              'type': 'string',
              'enum': ['asc', 'desc'],
            },
          },
        },
        'select_columns': {
          'type': 'array',
          'items': {'type': 'string'},
          'maxItems': maxTableColumns,
        },
        'group_by': {'type': 'string'},
        'aggregations': {
          'type': 'array',
          'items': {
            'type': 'object',
            'required': ['op'],
            'properties': {
              'op': {
                'type': 'string',
                'enum': ['count', 'sum', 'avg', 'min', 'max'],
              },
              'column': {'type': 'string'},
              'as': {'type': 'string'},
            },
          },
        },
        'dedupe': {
          'type': 'object',
          'properties': {
            'columns': {
              'type': 'array',
              'items': {'type': 'string'},
              'maxItems': maxTableColumns,
            },
          },
        },
        'trim_whitespace': {'type': 'boolean'},
        'normalize_headers': {'type': 'boolean'},
        'fill_missing': {
          'type': 'object',
          'properties': {
            'column': {'type': 'string'},
            'columns': {
              'type': 'array',
              'items': {'type': 'string'},
              'maxItems': maxTableColumns,
            },
            'value': {'type': 'string'},
          },
        },
        'drop_missing': {
          'type': 'object',
          'properties': {
            'column': {'type': 'string'},
            'columns': {
              'type': 'array',
              'items': {'type': 'string'},
              'maxItems': maxTableColumns,
            },
          },
        },
      },
    },
  );

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    call.throwIfCancelled();
    final loaded = await loadTable(call, documentService: documentService);
    if (loaded.error != null) {
      return AgentCapabilityResult.failure(loaded.error!);
    }
    final table = loaded.table!;
    final source = loaded.file!;
    final maxPreviewRows = intArg(
      call,
      'max_preview_rows',
      fallback: 10,
      min: 1,
      max: 50,
    );
    final parsed = parseAgentTableTransformRequest(
      call.arguments,
      table.columns,
      previewLimit: maxPreviewRows,
    );
    if (parsed.error != null) {
      return AgentCapabilityResult.failure(parsed.error!);
    }
    final transformed = transformAgentTable(table, parsed.request!);
    final outputRows = transformed.table.toDelimitedRows();
    final dryRun =
        call.arguments['dry_run'] == true ||
        call.arguments['output_format']?.toString().trim() == 'draft';
    final outputFormat = dryRun
        ? 'draft'
        : _tableTransformOutputFormat(
            call.arguments['output_format'],
            call.arguments['output_file_name'],
          );
    if (outputFormat == null) {
      return AgentCapabilityResult.failure('Invalid output_format.');
    }

    final baseResult = <String, dynamic>{
      'source_file_id': source.syncId ?? source.id.toString(),
      'source_file_name': source.fileName,
      'source_format': loaded.sourceFormat,
      if (loaded.sheetIndex != null) 'sheet_index': loaded.sheetIndex,
      if (loaded.sheetName != null) 'sheet_name': loaded.sheetName,
      'artifact_type': 'table_transform',
      'format': outputFormat,
      'row_count': table.rowCount,
      'column_count': table.columnCount,
      'source_row_count': table.rowCount,
      'source_column_count': table.columnCount,
      'output_row_count': transformed.table.rowCount,
      'output_column_count': transformed.table.columnCount,
      'operation_count': parsed.request!.operations.length,
      'preview_row_count': transformed.preview.length,
      'summary': transformed.summary,
      'preview': transformed.preview,
      'truncated':
          loaded.textTruncated || transformed.summary['truncated'] == true,
    };

    if (dryRun) {
      return AgentCapabilityResult.ok({
        ...baseResult,
        'draft_transformation': true,
      });
    }

    final outputFileName = call.arguments['output_file_name']?.toString();
    if (outputFileName == null || outputFileName.trim().isEmpty) {
      return AgentCapabilityResult.failure(
        'Missing required output_file_name.',
      );
    }
    if (outputFormat == 'csv') {
      final safeName = typedArtifactFileName(outputFileName, '.csv');
      if (safeName == null) {
        return AgentCapabilityResult.failure('Invalid output_file_name.');
      }
      final content = agentTableRowsToCsv(outputRows);
      if (content.length > maxArtifactContentChars) {
        return AgentCapabilityResult.failure(
          'Transformed CSV artifact is too large.',
        );
      }
      final file = await workspaceRepository.createArtifact(
        run: call.run,
        fileName: safeName,
        content: content,
        mimeType: 'text/csv',
        metadata: {
          'artifactType': 'table_transform',
          'format': 'csv',
          'sourceFormat': loaded.sourceFormat,
          'rowCount': transformed.table.rowCount,
          'columnCount': transformed.table.columnCount,
          'operationCount': parsed.request!.operations.length,
          'generatedBy': 'agent_capability',
        },
      );
      call.throwIfCancelled();
      return AgentCapabilityResult.ok({
        ...baseResult,
        'target_file_id': file.syncId ?? file.id.toString(),
        'target_file_name': file.fileName,
        'file_id': file.syncId ?? file.id.toString(),
        'file_name': file.fileName,
        'kind': file.kind.name,
        'mime_type': file.mimeType,
        'size_bytes': file.fileSize,
      });
    }

    final safeName = typedArtifactFileName(outputFileName, '.xlsx');
    if (safeName == null) {
      return AgentCapabilityResult.failure('Invalid output_file_name.');
    }
    final generated = await documentService.buildXlsx(
      fileName: safeName,
      rows: outputRows,
      sheetName: _tableTransformSheetName(
        call.arguments['output_sheet_name'],
        loaded.sheetName,
      ),
    );
    if (generated.bytes.length > maxGeneratedDocumentBytes) {
      return AgentCapabilityResult.failure(
        'Transformed XLSX artifact is too large.',
      );
    }
    final file = await workspaceRepository.createBinaryArtifact(
      run: call.run,
      fileName: generated.fileName,
      bytes: generated.bytes,
      mimeType: generated.mimeType,
      extractedText: outputRows.map((row) => row.join('\t')).join('\n'),
      metadata: {
        'artifactType': 'table_transform',
        'format': 'xlsx',
        'sourceFormat': loaded.sourceFormat,
        'byteCount': generated.bytes.length,
        'rowCount': transformed.table.rowCount,
        'columnCount': transformed.table.columnCount,
        'operationCount': parsed.request!.operations.length,
        'generatedBy': 'agent_capability',
      },
    );
    call.throwIfCancelled();
    return AgentCapabilityResult.ok({
      ...baseResult,
      'target_file_id': file.syncId ?? file.id.toString(),
      'target_file_name': file.fileName,
      'file_id': file.syncId ?? file.id.toString(),
      'file_name': file.fileName,
      'kind': file.kind.name,
      'mime_type': file.mimeType,
      'size_bytes': file.fileSize,
    });
  }
}

String? _tableTransformOutputFormat(Object? rawFormat, Object? rawFileName) {
  final format = rawFormat?.toString().trim().toLowerCase();
  if (format == null || format.isEmpty) {
    final fileName = rawFileName?.toString().trim().toLowerCase();
    if (fileName != null && fileName.endsWith('.xlsx')) return 'xlsx';
    if (fileName != null && fileName.endsWith('.csv')) return 'csv';
    return 'csv';
  }
  return switch (format) {
    'csv' => 'csv',
    'xlsx' => 'xlsx',
    'draft' => 'draft',
    _ => null,
  };
}

String _tableTransformSheetName(Object? raw, String? fallback) {
  final value = raw?.toString().trim();
  var name = value == null || value.isEmpty
      ? (fallback == null || fallback.trim().isEmpty
            ? 'Transformed'
            : fallback.trim())
      : value;
  name = name
      .replaceAll(RegExp(r'[\[\]:*?/\\]'), ' ')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
  if (name.isEmpty) name = 'Transformed';
  return name.length > 31 ? name.substring(0, 31) : name;
}

/// Parses a workspace JSON file and returns a bounded shape summary.
class AgentParseJsonCapability extends WorkspaceCapability {
  const AgentParseJsonCapability(super.workspaceRepository);

  @override
  AgentCapabilityDefinition get definition => const AgentCapabilityDefinition(
    name: 'agent_workspace_parse_json',
    description: 'Parse a JSON workspace file and summarize its shape.',
    requiredPermissionCategory: AgentPermissionCategory.workspaceContentRead,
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
    final file = resolved.file;
    if (file == null) {
      return AgentCapabilityResult.failure(
        resolved.error ?? 'Workspace file not found.',
      );
    }

    final text = await readWorkspaceText(
      call,
      file,
      maxChars: maxTableChars,
      requireExtractedOrText: true,
    );
    if (!text.supported) {
      return AgentCapabilityResult.failure('Workspace file is not text.');
    }
    call.throwIfCancelled();
    final decoded = jsonDecode(text.content);
    call.throwIfCancelled();

    return AgentCapabilityResult.ok({
      'file_id': file.syncId ?? file.id.toString(),
      'file_name': file.fileName,
      'summary': jsonSummary(decoded),
    });
  }
}
