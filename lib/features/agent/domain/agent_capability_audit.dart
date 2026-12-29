// SPDX-License-Identifier: MIT
import 'dart:convert';

import '../../../core/database/tables.dart';
import 'agent_permission.dart';

const agentCapabilityAuditVersion = 1;

class AgentCapabilityAudit {
  const AgentCapabilityAudit._();

  static Map<String, dynamic> inputSummary({
    required String capabilityName,
    required AgentPermissionCategory category,
    required AgentPermissionDecision permissionDecision,
    required Map<String, dynamic> arguments,
    List<AgentPermissionCategory> categories = const [],
  }) {
    final summarizedArguments = _argumentsForSummary(capabilityName, arguments);
    final fileOperation = _fileOperationSummary(
      capabilityName: capabilityName,
      values: summarizedArguments,
      phase: 'start',
    );
    return {
      'version': agentCapabilityAuditVersion,
      'capability': capabilityName,
      'category': category.jsonName,
      if (categories.length > 1) 'categories': _categoryNames(categories),
      'permissionDecision': permissionDecision.name,
      ..._argumentSummary(summarizedArguments),
      'fileOperation': ?fileOperation,
    };
  }

  /// Argument names are chosen by the model, so only names a registered
  /// capability declares are listed. Other top-level names and every nested
  /// name (such as an MCP tool's own arguments) are only counted.
  static Map<String, dynamic> _argumentSummary(Map<String, dynamic> values) {
    final keys = List<String>.unmodifiable(
      sortedKeys(values).where(_declaredArgumentNames.contains),
    );
    return {
      'argumentKeys': keys,
      'argumentCount': values.length,
      'arguments': {
        'type': 'object',
        'keyCount': values.length,
        'keys': keys,
        'estimatedJsonBytes': _estimatedJsonBytes(values),
        'fields': {
          for (final key in keys.take(50))
            key: switch (values[key]) {
              final Map nested => {
                'type': 'object',
                'keyCount': nested.length,
                'estimatedJsonBytes': _estimatedJsonBytes(nested),
              },
              final value => summarizeValue(value),
            },
        },
      },
    };
  }

  static Map<String, dynamic> outputSummary({
    required String capabilityName,
    required AgentPermissionCategory category,
    required AgentPermissionDecision permissionDecision,
    required AgentRunStepStatus status,
    Map<String, dynamic>? result,
    String? errorType,
    List<AgentPermissionCategory> categories = const [],
  }) {
    final resultErrorType = result == null
        ? errorType
        : (result['error_type']?.toString() ?? errorType);
    final fileOperation = _fileOperationSummary(
      capabilityName: capabilityName,
      values: result,
      phase: 'finish',
      status: status,
      errorType: resultErrorType,
    );
    return {
      'version': agentCapabilityAuditVersion,
      'capability': capabilityName,
      'category': category.jsonName,
      if (categories.length > 1) 'categories': _categoryNames(categories),
      'permissionDecision': permissionDecision.name,
      'status': status.name,
      if (result != null) ...{
        'resultKeys': sortedKeys(result),
        'resultKeyCount': result.length,
        'safeResultFields': safeScalarFields(result),
        'result': summarizeObject(result),
      },
      if (errorType != null) 'errorType': sanitizeErrorType(errorType),
      'fileOperation': ?fileOperation,
    };
  }

  static List<String> sortedKeys(Map<String, dynamic> values) {
    return values.keys.map((key) => key.toString()).toList()..sort();
  }

  static Map<String, dynamic> _argumentsForSummary(
    String capabilityName,
    Map<String, dynamic> arguments,
  ) {
    if (capabilityName != 'agent_browser_draft_form_fill') return arguments;
    final sanitized = Map<String, dynamic>.from(arguments);
    final rawValues = arguments['field_values'];
    if (rawValues is Map) {
      sanitized['field_values'] = {
        'field_value_count': rawValues.length,
        'field_ids':
            rawValues.keys
                .map((key) => key.toString())
                .where(
                  (key) => RegExp(r'^[A-Za-z0-9_.:-]{1,120}$').hasMatch(key),
                )
                .take(80)
                .toList(growable: false)
              ..sort(),
      };
    }
    return sanitized;
  }

  static Map<String, dynamic> summarizeObject(Map<String, dynamic> values) {
    final keys = sortedKeys(values);
    return {
      'type': 'object',
      'keyCount': values.length,
      'keys': keys,
      'estimatedJsonBytes': _estimatedJsonBytes(values),
      'fields': {
        for (final key in keys.take(50)) key: summarizeValue(values[key]),
      },
    };
  }

  static Map<String, dynamic> safeScalarFields(Map<String, dynamic> values) {
    const allowedKeys = {
      'artifact_type',
      'action_type',
      'action_kind',
      'agenda_item_count',
      'applied',
      'attendee_count',
      'attachment_count',
      'available_action_count',
      'base_revision',
      'blocked_field_count',
      'blocked_reason',
      'browser_draft_id',
      'browser_recovery_action',
      'browser_recovery_reason',
      'browser_recovery_status',
      'byte_count',
      'busy_interval_count',
      'calendar_count',
      'candidate_count',
      'changed',
      'changed_line_count',
      'chart_count',
      'childRunSyncId',
      'column_count',
      'confidence',
      'content_char_count',
      'content_kind',
      'conflict_count',
      'contact_count',
      'copied',
      'coordinate_count',
      'coordinate_status',
      'cross_domain',
      'current_host',
      'current_revision',
      'current_value_count',
      'csv_preview_count',
      'deleted_line_count',
      'destination',
      'decision_count',
      'direct_edit_supported',
      'draft_status',
      'duration_minutes',
      'duration_ms',
      'email_alias_count',
      'element_count',
      'error_type',
      'expires_in_seconds',
      'failure_category',
      'failure_recovery_action',
      'event_count',
      'extraction_status',
      'field_count',
      'field_value_count',
      'form_field_count',
      'fallback_option_count',
      'fallback_available',
      'feedback_byte_count',
      'follow_up_count',
      'format',
      'has_more',
      'has_calendar_target',
      'has_source_context',
      'host',
      'image_attached',
      'inserted_line_count',
      'item_kind',
      'issue_count',
      'kind',
      'length',
      'link_count',
      'matched_row_count',
      'max_bytes',
      'max_charts',
      'max_chart_points',
      'max_chart_series',
      'max_chars',
      'max_elements',
      'max_issues',
      'max_links',
      'max_pages',
      'max_same_domain_hops',
      'max_summary_chars',
      'max_text_chars',
      'max_table_rows',
      'max_tables',
      'message_count',
      'mime_type',
      'mode',
      'moved',
      'navigation_status',
      'new_char_count',
      'new_pdf_artifact_supported',
      'ocr_status',
      'old_char_count',
      'overwrote_existing',
      'operation_count',
      'output_column_count',
      'output_row_count',
      'page_count',
      'path',
      'persisted_source_count',
      'phone_count',
      'previous_revision',
      'previous_host',
      'preview_row_count',
      'provider',
      'purpose_char_count',
      'replacement_count',
      'resolved_count',
      'recipient_count',
      'renamed',
      'reply_draft_idea_count',
      'requires_external_confirmation',
      'returned_bytes',
      'returned_attachment_count',
      'returned_chars',
      'returned_count',
      'returned_group_count',
      'returned_record_count',
      'risk_level',
      'root_host',
      'row_count',
      'redacted_field_count',
      'section_count',
      'sensitive_field_count',
      'safe_current_value_count',
      'same_domain_hop_count',
      'searched_account_count',
      'selection_required',
      'session_id',
      'session_count',
      'size_bytes',
      'source_count',
      'source_column_count',
      'source_kind',
      'source_revision',
      'source_row_count',
      'source_text_char_count',
      'snapshot_text_char_count',
      'screenshot_supported',
      'status_code',
      'status',
      'suggestion_count',
      'summary_char_count',
      'supported',
      'submitted',
      'table_count',
      'task_count',
      'tag_count',
      'target_element_id',
      'target_count',
      'target_host',
      'target_form_id',
      'target_id',
      'target_revision',
      'text_extraction_supported',
      'timed_out',
      'total_bytes',
      'total_chars',
      'truncated',
      'ui_annotation_status',
      'write_eligibility',
      'working_hours_applied',
    };
    final safe = <String, dynamic>{};
    for (final entry in values.entries) {
      if (!allowedKeys.contains(entry.key)) continue;
      final value = entry.value;
      if (value == null || value is num || value is bool) {
        safe[entry.key] = value;
      } else if (value is String && value.length <= 80) {
        safe[entry.key] = value;
      }
    }
    return safe;
  }

  static Map<String, dynamic> summarizeValue(Object? value) {
    if (value == null) return const {'type': 'null'};
    if (value is String) {
      return {
        'type': 'string',
        'charCount': value.length,
        'byteCount': utf8.encode(value).length,
      };
    }
    if (value is num) return const {'type': 'number'};
    if (value is bool) return const {'type': 'boolean'};
    if (value is List) {
      return {
        'type': 'array',
        'itemCount': value.length,
        'estimatedJsonBytes': _estimatedJsonBytes(value),
      };
    }
    if (value is Map) {
      final keys = value.keys.map((key) => key.toString()).toList()..sort();
      return {
        'type': 'object',
        'keyCount': value.length,
        'keys': keys.take(50).toList(growable: false),
        'estimatedJsonBytes': _estimatedJsonBytes(value),
      };
    }
    return {'type': value.runtimeType.toString()};
  }

  static String sanitizeErrorType(String errorType) {
    final sanitized = errorType.replaceAll(RegExp(r'[^A-Za-z0-9_.$-]'), '_');
    return sanitized.isEmpty ? 'unknown_error' : sanitized;
  }

  static int _estimatedJsonBytes(Object? value) {
    try {
      return utf8.encode(jsonEncode(value)).length;
    } catch (error) {
      if (error is! JsonUnsupportedObjectError) rethrow;
      return 0;
    }
  }

  static List<String> _categoryNames(List<AgentPermissionCategory> values) {
    return values.map((category) => category.jsonName).toList(growable: false)
      ..sort();
  }

  static Map<String, dynamic>? _fileOperationSummary({
    required String capabilityName,
    required Map<String, dynamic>? values,
    required String phase,
    AgentRunStepStatus? status,
    String? errorType,
  }) {
    final definition = _fileOperationDefinition(capabilityName);
    if (definition == null) return null;

    final summary = <String, dynamic>{
      'operation_kind': definition.operationKind,
      'scope': definition.scope,
      'phase': phase,
      if (status != null) 'status': status.name,
    };
    final sourceId = _safeFileId(
      values?['source_file_id'] ?? values?['file_id'],
    );
    final sourceName = _safeDisplayFileName(
      values?['source_file_name'] ??
          values?['previous_file_name'] ??
          values?['file_name'],
    );
    final targetId = _safeFileId(
      values?['target_file_id'] ?? values?['overwrite_target_file_id'],
    );
    final targetName = _safeDisplayFileName(
      values?['target_file_name'] ??
          values?['new_file_name'] ??
          values?['output_file_name'] ??
          values?['overwrite_target_file_name'] ??
          values?['file_name'],
    );
    final fileId = _safeFileId(values?['file_id']);
    final fileName = _safeDisplayFileName(values?['file_name']);
    final mode = _safeToken(values?['mode']);
    final recoveryHintKey = _fileOperationRecoveryHintKey(errorType);

    if (fileId != null) summary['file_id'] = fileId;
    if (fileName != null) summary['file_name'] = fileName;
    if (sourceId != null) summary['source_file_id'] = sourceId;
    if (sourceName != null) summary['source_file_name'] = sourceName;
    if (targetId != null) summary['target_file_id'] = targetId;
    if (targetName != null) summary['target_file_name'] = targetName;
    if (mode != null) summary['mode'] = mode;

    for (final key in const [
      'base_revision',
      'current_revision',
      'expected_revision',
      'previous_revision',
      'source_expected_revision',
      'source_revision',
      'target_expected_revision',
      'target_revision',
      'size_bytes',
      'byte_count',
      'row_count',
      'column_count',
      'source_row_count',
      'source_column_count',
      'output_row_count',
      'output_column_count',
      'operation_count',
      'preview_row_count',
    ]) {
      final value = _safeInt(values?[key]);
      if (value != null) summary[key] = value;
    }

    for (final key in const [
      'changed',
      'copied',
      'deleted',
      'moved',
      'overwrote_existing',
      'renamed',
      'supported',
    ]) {
      final value = values?[key];
      if (value is bool) summary[key] = value;
    }

    if (errorType != null) {
      summary['error_type'] = sanitizeErrorType(errorType);
    }
    if (recoveryHintKey != null) {
      summary['recovery_hint_key'] = recoveryHintKey;
    }
    return summary;
  }

  static _FileOperationDefinition? _fileOperationDefinition(
    String capabilityName,
  ) {
    return _fileOperationDefinitions[capabilityName];
  }

  static String? _fileOperationRecoveryHintKey(String? errorType) {
    final type = errorType == null ? null : sanitizeErrorType(errorType);
    return switch (type) {
      'revision_conflict' => 'revision_conflict',
      'file_not_found' => 'file_not_found',
      'permission_denied' => 'permission_denied',
      'path_isolation_failed' ||
      'unsupported_operation' ||
      'unsupported_content_kind' ||
      'unsupported_attachments' ||
      'invalid_mode' ||
      'invalid_operation' => 'unsupported_operation',
      _ => null,
    };
  }

  static String? _safeDisplayFileName(Object? raw) {
    final value = raw?.toString().trim();
    if (value == null || value.isEmpty) return null;
    final parts = value
        .split(RegExp(r'[\\/]'))
        .where((part) => part.trim().isNotEmpty)
        .toList(growable: false);
    if (parts.isEmpty) return null;
    final normalized = parts.last.trim();
    if (normalized.isEmpty) return null;
    final collapsed = normalized
        .replaceAll(RegExp(r'[\x00-\x1F\x7F]+'), ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    if (collapsed.isEmpty || collapsed == '.' || collapsed == '..') {
      return null;
    }
    return collapsed.length <= 120
        ? collapsed
        : '${collapsed.substring(0, 119)}...';
  }

  static String? _safeFileId(Object? raw) {
    final value = raw?.toString().trim();
    if (value == null || value.isEmpty || value.length > 120) return null;
    if (!RegExp(r'^[A-Za-z0-9_.:-]+$').hasMatch(value)) return null;
    return value;
  }

  static String? _safeToken(Object? raw) {
    final value = raw?.toString().trim().toLowerCase();
    if (value == null || value.isEmpty || value.length > 40) return null;
    if (!RegExp(r'^[a-z0-9_.:-]+$').hasMatch(value)) return null;
    return value;
  }

  static int? _safeInt(Object? raw) {
    if (raw is int) return raw;
    if (raw is num) return raw.toInt();
    if (raw is String) return int.tryParse(raw);
    return null;
  }
}

class _FileOperationDefinition {
  const _FileOperationDefinition({
    required this.operationKind,
    required this.scope,
  });

  final String operationKind;
  final String scope;
}

const _fileOperationDefinitions = <String, _FileOperationDefinition>{
  'agent_workspace_rename_file': _FileOperationDefinition(
    operationKind: 'rename',
    scope: 'workspace',
  ),
  'agent_workspace_copy_file': _FileOperationDefinition(
    operationKind: 'copy',
    scope: 'workspace',
  ),
  'agent_workspace_move_file': _FileOperationDefinition(
    operationKind: 'move',
    scope: 'workspace',
  ),
  'agent_workspace_create_artifact': _FileOperationDefinition(
    operationKind: 'create',
    scope: 'workspace',
  ),
  'agent_workspace_write_markdown_artifact': _FileOperationDefinition(
    operationKind: 'write',
    scope: 'workspace',
  ),
  'agent_workspace_write_text_artifact': _FileOperationDefinition(
    operationKind: 'write',
    scope: 'workspace',
  ),
  'agent_workspace_write_json_artifact': _FileOperationDefinition(
    operationKind: 'write',
    scope: 'workspace',
  ),
  'agent_workspace_write_csv_artifact': _FileOperationDefinition(
    operationKind: 'write',
    scope: 'workspace',
  ),
  'agent_workspace_transform_table': _FileOperationDefinition(
    operationKind: 'write',
    scope: 'workspace',
  ),
  'agent_workspace_write_docx_artifact': _FileOperationDefinition(
    operationKind: 'write',
    scope: 'workspace',
  ),
  'agent_workspace_write_xlsx_artifact': _FileOperationDefinition(
    operationKind: 'write',
    scope: 'workspace',
  ),
  'agent_workspace_write_pptx_artifact': _FileOperationDefinition(
    operationKind: 'write',
    scope: 'workspace',
  ),
  'agent_workspace_write_pdf_artifact': _FileOperationDefinition(
    operationKind: 'write',
    scope: 'workspace',
  ),
  'agent_workspace_write_note': _FileOperationDefinition(
    operationKind: 'write',
    scope: 'workspace',
  ),
  'agent_workspace_create_email_draft': _FileOperationDefinition(
    operationKind: 'create',
    scope: 'workspace',
  ),
  'agent_workspace_create_calendar_event_draft': _FileOperationDefinition(
    operationKind: 'create',
    scope: 'workspace',
  ),
  'agent_workspace_create_agenda_summary': _FileOperationDefinition(
    operationKind: 'create',
    scope: 'workspace',
  ),
  'agent_workspace_create_email_follow_up_suggestions':
      _FileOperationDefinition(operationKind: 'create', scope: 'workspace'),
  'agent_connector_import_drive_file_to_workspace': _FileOperationDefinition(
    operationKind: 'import',
    scope: 'workspace',
  ),
  'agent_project_write_text_file': _FileOperationDefinition(
    operationKind: 'write',
    scope: 'project',
  ),
  'agent_project_copy_file': _FileOperationDefinition(
    operationKind: 'copy',
    scope: 'project',
  ),
  'agent_project_rename_file': _FileOperationDefinition(
    operationKind: 'rename',
    scope: 'project',
  ),
  'agent_project_move_file': _FileOperationDefinition(
    operationKind: 'move',
    scope: 'project',
  ),
  'agent_project_delete_file': _FileOperationDefinition(
    operationKind: 'delete',
    scope: 'project',
  ),
  'agent_project_execute_delete_file': _FileOperationDefinition(
    operationKind: 'delete',
    scope: 'project',
  ),
  'agent_project_rewrite_document_section': _FileOperationDefinition(
    operationKind: 'write',
    scope: 'project',
  ),
  'agent_connector_import_drive_file_to_project': _FileOperationDefinition(
    operationKind: 'import',
    scope: 'project',
  ),
};

/// Top-level parameter names declared by the registered capabilities.
/// agent_egress_declaration_test fails when a registered name is missing.
const _declaredArgumentNames = <String>{
  '_executeCodeCallId',
  '_workspace_conversation_id',
  '_workspace_file_uuid',
  '_workspace_path',
  '_workspace_project_id',
  '_workspace_revision',
  'accept',
  'account_id',
  'action',
  'activate',
  'agenda_items',
  'aggregations',
  'allow_file_discovery',
  'allow_free_text',
  'already_collected',
  'amount',
  'annotate',
  'arguments',
  'aspect_ratio',
  'at',
  'attach_to_session',
  'attachments',
  'attendee_calendar_aliases',
  'attendees',
  'attributes',
  'backend',
  'base_revision',
  'bcc',
  'body',
  'calendar_id_alias',
  'calendar_id_aliases',
  'calendar_target_alias',
  'case_sensitive',
  'cc',
  'char_limit',
  'checked',
  'choices',
  'clear',
  'code',
  'command',
  'conferencing_note',
  'confirmation_token',
  'content',
  'content_base64',
  'context',
  'context_chars',
  'context_from',
  'continuation',
  'continuity',
  'cwd',
  'data_url',
  'decisions',
  'dedupe',
  'delete_mode',
  'description',
  'destination',
  'destination_folder_item_uuid',
  'dialog_id',
  'direction',
  'doc',
  'domain',
  'draft_id',
  'drive_file_name',
  'drop_missing',
  'dry_run',
  'duration_minutes',
  'edits',
  'enabled_toolsets',
  'encoding',
  'end_date',
  'end_line',
  'end_time',
  'event_item_uuid',
  'events',
  'expect_name',
  'expected_file_uuid',
  'expected_revision',
  'expected_sha256',
  'fallback_backend',
  'fallback_url',
  'file_glob',
  'file_id',
  'file_name',
  'fill_missing',
  'filters',
  'follow_ups',
  'goal',
  'group_by',
  'input',
  'interactive_only',
  'item_uuid',
  'job_id',
  'key',
  'kind',
  'label_ids',
  'language',
  'limit',
  'local_port',
  'location',
  'max_bytes',
  'max_candidates',
  'max_chars',
  'max_chart_points',
  'max_chart_series',
  'max_charts',
  'max_conflicts',
  'max_elements',
  'max_excerpt_chars',
  'max_excerpts',
  'max_issues',
  'max_preview_rows',
  'max_results',
  'max_rows',
  'max_table_rows',
  'max_tables',
  'max_text_chars',
  'merge',
  'mime_type',
  'mime_types',
  'mode',
  'multi_select',
  'name',
  'new_file_name',
  'new_name',
  'new_string',
  'no_agent',
  'normalize_headers',
  'offset',
  'old_string',
  'operation',
  'operations',
  'options',
  'output_file_name',
  'output_format',
  'output_schema',
  'output_sheet_name',
  'overview',
  'overwrite_target_file_id',
  'overwrite_target_file_name',
  'owning_run_id',
  'page',
  'page_id',
  'pages',
  'parent_folder_item_uuid',
  'parent_item_uuid',
  'patch',
  'path',
  'pattern',
  'paused',
  'paused_reason',
  'pinned',
  'prefer_working_hours',
  'prompt',
  'prompt_text',
  'provider_account_alias',
  'purpose',
  'query',
  'question',
  'questions',
  'range_end',
  'range_start',
  'reason',
  'recipient_email',
  'ref',
  'ref_gone',
  'reminder_id',
  'remote_host',
  'remote_port',
  'repeat',
  'replace_all',
  'replacement_text',
  'reply_draft_ideas',
  'reply_thread_id',
  'role',
  'rows',
  'schedule',
  'scope_ref',
  'script',
  'select_columns',
  'selected_contact_item_uuid',
  'selected_email',
  'selector',
  'send_notification_email',
  'server_id',
  'session_id',
  'share_type',
  'sheet_index',
  'sheet_name',
  'sheets',
  'since_rev',
  'skills',
  'slides',
  'sort',
  'source_account_alias',
  'source_event_id',
  'source_event_ids',
  'source_expected_revision',
  'source_message_count',
  'source_thread_id',
  'source_thread_ids',
  'start_char',
  'start_date',
  'start_line',
  'start_time',
  'status',
  'step_minutes',
  'subject',
  'submit',
  'tab_id',
  'tags',
  'tail_bytes',
  'target',
  'target_expected_revision',
  'target_file_name',
  'target_id',
  'target_revision',
  'tasks',
  'text',
  'timeout_ms',
  'timeout_seconds',
  'timezone',
  'title',
  'to',
  'todos',
  'tool',
  'trim_whitespace',
  'url',
  'url_contains',
  'values_or_labels',
  'voice',
  'working_days',
  'working_hours_end',
  'working_hours_start',
  'x',
  'y',
};
