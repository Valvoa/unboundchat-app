// SPDX-License-Identifier: MIT
import 'dart:convert';
import '../../../../core/database/database.dart';
import '../../../../features/agent/data/repositories/agent_workspace_repository.dart';
import '../../../../features/agent/domain/agent_capability.dart';
import '../../../../features/agent/domain/agent_connector_auth_recovery.dart';
import '../../../../features/agent/domain/agent_permission.dart';
import '../../../../features/connectors/data/sync/connector_metadata_sync_models.dart';
import '../../../../features/projects/data/repositories/project_repository.dart';
import '../../../document/agent_document_service.dart';
import '../../../logging/app_logger.dart';
import '../../../logging/log_events.dart';
import '../../agent_table_transform.dart';

String permissionCategoryDetail(List<AgentPermissionCategory> categories) {
  if (categories.isEmpty) return 'unknown_permission';
  return categories.map((category) => category.jsonName).join('+');
}

/// Shared workspace file resolution and reading for capability executors.
abstract class WorkspaceCapability implements AgentCapabilityExecutor {
  const WorkspaceCapability(this.workspaceRepository);

  final AgentWorkspaceRepository workspaceRepository;

  Future<WorkspaceFileResolution> resolveFile(AgentCapabilityCall call) async {
    final files = await workspaceRepository.getFiles(call.run.id);
    final rawId = call.arguments['file_id'];
    final rawName = call.arguments['file_name'];

    if (rawId != null) {
      final idText = rawId.toString().trim();
      if (idText.isEmpty || idText.length > maxIdChars) {
        return const WorkspaceFileResolution(
          error: 'Invalid workspace file id.',
        );
      }
      for (final file in files) {
        if (file.syncId == idText || file.id.toString() == idText) {
          return WorkspaceFileResolution(file: file);
        }
      }
    }

    if (rawName != null) {
      final name = rawName.toString().trim();
      if (!isSafeFileNameArgument(name)) {
        return const WorkspaceFileResolution(
          error: 'Invalid workspace file name.',
        );
      }
      final matches = files
          .where((file) => file.fileName == name)
          .toList(growable: false);
      if (matches.length == 1) {
        return WorkspaceFileResolution(file: matches.single);
      }
      if (matches.length > 1) {
        return const WorkspaceFileResolution(
          error: 'Ambiguous workspace file name. Use file_id.',
        );
      }
    }

    return const WorkspaceFileResolution(error: 'Workspace file not found.');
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

  Future<WorkspaceText> readWorkspaceText(
    AgentCapabilityCall call,
    AgentWorkspaceFile file, {
    required int maxChars,
    bool requireExtractedOrText = false,
    int? offset,
  }) async {
    final status = workspaceRepository.extractionStatusFor(file);
    final extracted = file.extractedText;
    if (extracted != null) {
      final start = (offset ?? 0).clamp(0, extracted.length);
      final end = (start + maxChars).clamp(start, extracted.length);
      return WorkspaceText(
        content: extracted.substring(start, end),
        totalChars: extracted.length,
        totalLines: extracted.isEmpty
            ? 0
            : '\n'.allMatches(extracted).length + 1,
        truncated: end < extracted.length,
        extractionStatus: status.name,
        supported: status != AgentWorkspaceExtractionStatus.unsupported,
      );
    }
    if (requireExtractedOrText && !_isLikelyTextFile(file)) {
      return WorkspaceText(
        content: '',
        totalChars: 0,
        truncated: false,
        extractionStatus: status.name,
        supported: false,
      );
    }
    if (offset != null) {
      final page = await workspaceRepository.readWorkspaceTextPage(
        run: call.run,
        path: file.filePath,
        offset: offset,
        maxChars: maxChars,
      );
      return WorkspaceText(
        content: page.content,
        totalChars: page.totalChars,
        totalLines: page.totalLines,
        truncated: offset + page.content.length < page.totalChars,
        extractionStatus: status.name,
        supported: true,
      );
    }
    final text = await workspaceRepository.readWorkspaceFile(
      run: call.run,
      path: file.filePath,
      maxChars: maxChars,
    );
    return WorkspaceText(
      content: text,
      totalChars: text.length,
      truncated: text.length >= maxChars,
      extractionStatus: status.name,
      supported: true,
    );
  }

  Future<LoadedTable> loadTable(
    AgentCapabilityCall call, {
    AgentDocumentService documentService = const AgentDocumentService(),
  }) async {
    final resolved = await resolveFile(call);
    final file = resolved.file;
    if (file == null) {
      return LoadedTable(error: resolved.error ?? 'Workspace file not found.');
    }
    final format = documentService.formatFor(
      fileName: file.fileName,
      mimeType: file.mimeType,
    );
    if (format == AgentDocumentFormat.xlsx) {
      if (file.fileSize > agentDocumentMaxOfficePackageBytes) {
        return const LoadedTable(
          error:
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
        return const LoadedTable(error: 'Workspace file not found.');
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
      if (!workbook.supported) {
        return LoadedTable(
          error: workbook.error ?? 'Workbook table could not be read.',
        );
      }
      final selection = _selectWorkbookSheet(call.arguments, workbook.sheets);
      if (selection.error != null) {
        return LoadedTable(error: selection.error);
      }
      final sheet = selection.sheet!;
      final rawHeaders = agentTableHeaderWithRowWidth(
        sheet.rawHeaders,
        sheet.rows,
        maxColumns: maxTableColumns,
      );
      final table = agentTableFromRows(
        columns: normalizeAgentTableColumns(
          rawHeaders,
          maxColumns: maxTableColumns,
        ),
        rawHeaders: rawHeaders,
        rawRows: sheet.rows,
        truncated: workbook.truncated || sheet.truncated,
      );
      if (table.columns.isEmpty) {
        return const LoadedTable(error: 'Workbook sheet table is empty.');
      }
      return LoadedTable(
        file: file,
        table: table,
        sourceFormat: 'xlsx',
        sheetIndex: selection.index,
        sheetName: sheet.sheetName,
        textTruncated: workbook.truncated || sheet.truncated,
      );
    }
    final text = await readWorkspaceText(
      call,
      file,
      maxChars: maxTableChars,
      requireExtractedOrText: true,
    );
    if (!text.supported) {
      return const LoadedTable(error: 'Workspace file is not text.');
    }
    final table = parseAgentCsvTable(
      text.content,
      maxRows: maxTableRows,
      maxColumns: maxTableColumns,
      maxCellChars: maxTableCellChars,
    );
    if (table.columns.isEmpty) {
      return const LoadedTable(error: 'CSV table is empty.');
    }
    return LoadedTable(
      file: file,
      table: table,
      sourceFormat: 'csv',
      textTruncated: text.truncated,
    );
  }

  bool _isLikelyTextFile(AgentWorkspaceFile file) {
    final mime = file.mimeType?.toLowerCase();
    if (mime != null &&
        (mime.startsWith('text/') ||
            mime == 'application/json' ||
            mime == 'application/xml' ||
            mime.endsWith('+json') ||
            mime.endsWith('+xml'))) {
      return true;
    }
    final name = file.fileName.toLowerCase();
    return name.endsWith('.txt') ||
        name.endsWith('.md') ||
        name.endsWith('.csv') ||
        name.endsWith('.json') ||
        name.endsWith('.xml') ||
        name.endsWith('.yaml') ||
        name.endsWith('.yml') ||
        name.endsWith('.html') ||
        name.endsWith('.htm') ||
        name.endsWith('.log');
  }
}

const maxIdChars = 80;
const maxFileNameChars = 120;
const maxArtifactContentChars = 500000;
const maxGeneratedDocumentBytes = 10 * 1024 * 1024;
const maxDocumentChars = 200000;
const maxProjectImageBytesForAgent = 10 * 1024 * 1024;
const maxTableChars = 1000000;
const maxTableRows = 5000;
const maxTableColumns = 80;
const maxTableCellChars = 2000;
const maxDocumentSheets = 120;
const supportedAgentImageMimeTypes = {
  'image/jpeg',
  'image/png',
  'image/webp',
  'image/gif',
};

/// A resolved workspace file or the reason resolution failed.
class WorkspaceFileResolution {
  const WorkspaceFileResolution({this.file, this.error});

  final AgentWorkspaceFile? file;
  final String? error;
}

/// A resolved project or the reason resolution failed.
class ProjectResolution {
  const ProjectResolution({this.project, this.error});

  final Project? project;
  final String? error;
}

/// A resolved project file or the reason resolution failed.
class ProjectFileResolution {
  const ProjectFileResolution({this.project, this.file, this.error});

  final Project? project;
  final ProjectFile? file;
  final String? error;
}

/// Workspace text with extraction status and pagination metadata.
class WorkspaceText {
  const WorkspaceText({
    required this.content,
    required this.totalChars,
    required this.truncated,
    required this.extractionStatus,
    required this.supported,
    this.totalLines,
  });

  final String content;
  final int totalChars;
  final int? totalLines;
  final bool truncated;
  final String extractionStatus;
  final bool supported;
}

/// A clipped string and whether content was truncated.
class ClipResult {
  const ClipResult(this.value, this.truncated);

  final String value;
  final bool truncated;
}

/// A loaded workspace table with source metadata or a loading error.
class LoadedTable {
  const LoadedTable({
    this.file,
    this.table,
    this.sourceFormat = 'csv',
    this.sheetIndex,
    this.sheetName,
    this.textTruncated = false,
    this.error,
  });

  final AgentWorkspaceFile? file;
  final AgentTableData? table;
  final String sourceFormat;
  final int? sheetIndex;
  final String? sheetName;
  final bool textTruncated;
  final String? error;
}

class _WorkbookSheetSelection {
  const _WorkbookSheetSelection({this.sheet, this.index, this.error});

  final AgentWorkbookSheetTable? sheet;
  final int? index;
  final String? error;
}

_WorkbookSheetSelection _selectWorkbookSheet(
  Map<String, dynamic> arguments,
  List<AgentWorkbookSheetTable> sheets,
) {
  if (sheets.isEmpty) {
    return const _WorkbookSheetSelection(error: 'Workbook has no sheets.');
  }
  final rawName = arguments['sheet_name']?.toString().trim();
  final rawIndex = arguments['sheet_index'];
  final hasName = rawName != null && rawName.isNotEmpty;
  final hasIndex = rawIndex != null;
  int? selectedIndex;
  if (hasIndex) {
    selectedIndex = rawIndex is num
        ? rawIndex.toInt()
        : int.tryParse(rawIndex.toString());
    if (selectedIndex == null ||
        selectedIndex < 0 ||
        selectedIndex >= sheets.length) {
      return const _WorkbookSheetSelection(error: 'Invalid sheet_index.');
    }
  }
  if (hasName) {
    final exactIndex = sheets.indexWhere((sheet) => sheet.sheetName == rawName);
    final index = exactIndex >= 0
        ? exactIndex
        : sheets.indexWhere(
            (sheet) => sheet.sheetName.toLowerCase() == rawName.toLowerCase(),
          );
    if (index < 0) {
      return const _WorkbookSheetSelection(error: 'Unknown sheet_name.');
    }
    if (selectedIndex != null && selectedIndex != index) {
      return const _WorkbookSheetSelection(
        error: 'sheet_name and sheet_index refer to different sheets.',
      );
    }
    selectedIndex = index;
  }
  final index = selectedIndex ?? 0;
  return _WorkbookSheetSelection(sheet: sheets[index], index: index);
}

ClipResult clipString(String value, int maxChars) {
  if (value.length <= maxChars) return ClipResult(value, false);
  return ClipResult(value.substring(0, maxChars), true);
}

bool isSafeFileNameArgument(String value) {
  if (value.isEmpty || value.length > maxFileNameChars) return false;
  if (value == '.' || value == '..' || value.contains('..')) return false;
  if (value.contains('/') || value.contains(r'\')) return false;
  for (var i = 0; i < value.length; i++) {
    final code = value.codeUnitAt(i);
    if (code < 0x20 || code == 0x7F) return false;
  }
  return true;
}

String? safeOperationFileNameArgument(Object? raw) {
  final value = raw?.toString().trim();
  if (value == null || value.isEmpty) return null;
  if (!isSafeFileNameArgument(value)) return null;
  if (value.endsWith('.') || value.endsWith(' ')) return null;
  if (RegExp(r'[<>:"/\\|?*\x00-\x1F]').hasMatch(value)) return null;
  return value;
}

String fileResolutionErrorType(String? error) {
  final text = error?.toLowerCase() ?? '';
  if (text.contains('ambiguous') && text.contains('target')) {
    return 'ambiguous_target';
  }
  if (text.contains('ambiguous')) return 'ambiguous_source';
  if (text.contains('invalid') && text.contains('id')) {
    return 'invalid_file_id';
  }
  if (text.contains('invalid') && text.contains('name')) {
    return 'invalid_file_name';
  }
  return 'file_not_found';
}

AgentCapabilityResult workspaceFileOperationFailure(
  AgentWorkspaceFileOperationException error,
  String subject,
) {
  return appFileOperationFailure(
    error.type.storageValue,
    error.message,
    subject: subject,
  );
}

AgentCapabilityResult projectFileOperationFailure(
  ProjectFileOperationException error,
  String subject,
) {
  return appFileOperationFailure(
    error.type.storageValue,
    error.message,
    subject: subject,
  );
}

AgentCapabilityResult appFileOperationFailure(
  String errorType,
  String message, {
  required String subject,
}) {
  return AgentCapabilityResult(
    data: {'status': 'failed', 'error_type': errorType, 'error': message},
    error: '$subject failed: $errorType.',
  );
}

/// Structured failure for a connector capability that found no connected
/// account, so the run UI can offer a "Connect Google" recovery shortcut.
AgentCapabilityResult connectorNotConnectedFailure({
  required AgentConnectorFamily family,
  required String message,
}) {
  return AgentCapabilityResult(
    data: {
      'status': 'failed',
      ...connectorAuthFailureResultFields(
        reason: AgentConnectorAuthBlockedReason.notConnected,
        family: family,
        scopeClass: AgentConnectorScopeClass.read,
      ),
      'error': message,
    },
    error: message,
  );
}

/// Maps a connector provider storage value ('drive', 'gmail', 'calendar',
/// 'contacts') to the agent-domain family token, or null when unknown.
AgentConnectorFamily? connectorFamilyForProviderStorageValue(String? provider) {
  return switch (provider) {
    'drive' => AgentConnectorFamily.drive,
    'gmail' => AgentConnectorFamily.gmail,
    'calendar' => AgentConnectorFamily.calendar,
    'contacts' => AgentConnectorFamily.contacts,
    _ => null,
  };
}

/// Annotates failure data whose `error_type` is a connector-auth token
/// (`not_connected` / `scope_missing`) with the provider family and missing
/// scope class so it can drive the Connect Google recovery card. Non-auth
/// failures pass through unchanged.
Map<String, dynamic> withConnectorAuthFamilyFields(
  Map<String, dynamic> data, {
  required AgentConnectorFamily family,
  required AgentConnectorScopeClass scopeClass,
}) {
  if (AgentConnectorAuthBlockedReason.fromJson(data['error_type']) == null) {
    return data;
  }
  return {
    ...data,
    agentConnectorProviderFamilyResultKey: family.jsonName,
    agentConnectorMissingScopeClassResultKey: scopeClass.jsonName,
  };
}

/// Sanitized provider detail (HTTP status + Google reason token) for a
/// connector sync failure result. Tokens and ints only — never body text.
Map<String, dynamic> connectorProviderDetailFields(
  ConnectorMetadataSyncException error,
) {
  return {
    if (error.status != null) 'http_status': error.status,
    if (error.reason != null) 'provider_reason': error.reason,
  };
}

/// Actionable model-facing guidance for provider-side connector failures so
/// the model stops presenting a 403 as a transient network error.
String connectorSyncFailureHint(ConnectorMetadataSyncErrorType type) {
  return switch (type) {
    ConnectorMetadataSyncErrorType.apiDisabled =>
      ' The Google API for this feature is not enabled in the app\'s Google '
          'Cloud project, so retrying or reconnecting will not help; the app '
          'developer must enable the API.',
    ConnectorMetadataSyncErrorType.permissionDenied =>
      ' Google denied access for the connected account. Ask the user to '
          'reconnect Google in Settings > Connectors to re-grant access.',
    _ => '',
  };
}

Future<ProjectFileResolution> resolveProjectCopyTarget({
  required AgentCapabilityCall call,
  required Project project,
  required ProjectRepository projectRepository,
  required String targetFileName,
}) async {
  final files = await projectRepository.getFiles(project.id);
  final rawId = call.arguments['overwrite_target_file_id'];
  if (rawId != null) {
    final idText = rawId.toString().trim();
    if (idText.isEmpty || idText.length > maxIdChars) {
      return const ProjectFileResolution(
        project: null,
        error: 'Invalid project file id.',
      );
    }
    for (final file in files) {
      if (file.syncId == idText || file.id.toString() == idText) {
        return ProjectFileResolution(project: project, file: file);
      }
    }
    return const ProjectFileResolution(
      project: null,
      error: 'Project copy target not found.',
    );
  }

  final rawName = call.arguments['overwrite_target_file_name'];
  final targetName = rawName == null
      ? targetFileName
      : safeOperationFileNameArgument(rawName);
  if (targetName == null) {
    return const ProjectFileResolution(
      project: null,
      error: 'Invalid project copy target name.',
    );
  }
  final matches = files
      .where((file) => file.fileName == targetName)
      .toList(growable: false);
  if (matches.length == 1) {
    return ProjectFileResolution(project: project, file: matches.single);
  }
  if (matches.length > 1) {
    return const ProjectFileResolution(
      project: null,
      error: 'Ambiguous project copy target. Use overwrite_target_file_id.',
    );
  }
  return const ProjectFileResolution(
    project: null,
    error: 'Project copy target not found.',
  );
}

int? attachedProjectId(AgentRun run) {
  final metadata = _decodeRunMetadata(run.metadata);
  final raw = metadata['attachedProjectId'];
  if (raw is int && raw > 0) return raw;
  if (raw is num && raw.toInt() > 0) return raw.toInt();
  final parsed = int.tryParse(raw?.toString() ?? '');
  return parsed != null && parsed > 0 ? parsed : null;
}

Map<String, dynamic> _decodeRunMetadata(String? metadata) {
  if (metadata == null || metadata.isEmpty) return <String, dynamic>{};
  try {
    final decoded = jsonDecode(metadata);
    if (decoded is Map<String, dynamic>) {
      return Map<String, dynamic>.from(decoded);
    }
    if (decoded is Map) {
      return decoded.map((key, value) => MapEntry(key.toString(), value));
    }
  } catch (error, stackTrace) {
    AppLogger.instance.event(
      LogEvents.agentRunMetadataDecodeDegraded,
      error: error,
      stackTrace: stackTrace,
    );
    return <String, dynamic>{};
  }
  AppLogger.instance.event(LogEvents.agentRunMetadataDecodeDegraded);
  return <String, dynamic>{};
}
