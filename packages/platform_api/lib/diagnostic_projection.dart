// SPDX-License-Identifier: MIT
import 'src/diagnostics.dart';

const _malformed = 'malformed';
const _dayMs = 86400000;

const _cronFire = {
  'agent.runtime_cron_fire.cancelled',
  'agent.runtime_cron_fire.failed',
  'agent.runtime_cron_fire.timed_out',
};
const _capabilityStarted = 'agent.capability_execution.started';
const _scheduleTerminals = {
  'agent.capability_execution.ok',
  'agent.capability_execution.blocked',
  'agent.capability_execution.failed',
  'agent.runtime_observation.degraded',
};
const _firePhases = {
  'fire',
  'manual_fire',
  'conversation_delete',
  'privacy_admission',
  'schedule_claim',
  'schedule_reclaim',
  'schedule_dispatch',
  'schedule_start',
  'schedule_heartbeat',
  'schedule_finish',
  'owner_cleanup',
};
const _scriptPhases = {'schedule_script', 'schedule_preprocessing'};
const _scheduleReasons = {
  'overlap',
  'conversation_deleted',
  'job_paused',
  'claim_lost',
  'permission_required',
  'context_changed',
  'retention_unavailable',
  'unavailable',
  'unspecified',
  'model_unavailable',
  'script_outcome_unknown',
  'script_failed',
};
const _scheduleErrors = {
  'agent_run_cancelled',
  'local_data_work_admission_blocked',
  'ai_transfer_permission_required',
  'ai_transfer_context_changed',
  'ai_transfer_retention_unavailable',
  'ai_transfer_unavailable',
  'agent_cron_failure_unclassified',
  'agent_cron_sqlite_busy',
  'agent_cron_sqlite_locked',
  'agent_cron_sqlite_read_only',
  'agent_cron_sqlite_cannot_open',
  'agent_cron_sqlite_full',
  'agent_cron_sqlite_io',
  'agent_cron_sqlite_corrupt',
  'agent_cron_sqlite_constraint',
  'agent_cron_sqlite_failed',
  'agent_cron_file_access_denied',
  'agent_cron_file_not_found',
  'agent_cron_file_locked',
  'agent_cron_file_full',
  'agent_cron_file_system_failed',
  'agent_cron_process_launch_failed',
  'agent_cron_platform_failed',
  'agent_cron_time_zone_unavailable',
  'agent_cron_time_zone_invalid',
  'agent_cron_time_zone_dst_disabled',
  'agent_cron_type_error',
  'agent_cron_unsupported',
  'agent_cron_native_cleanup_unproved',
  'agent_cron_storage_directory_unavailable',
  'agent_cron_file_lock_settlement_unknown',
  'agent_cron_timed_out',
  'agent_cron_worker_stopped',
  'platform_plugin_missing',
};

const _sshEvents = {
  _capabilityStarted,
  'agent.capability_execution.ok',
  'agent.capability_execution.failed',
  'agent.capability_execution.timed_out',
};
const _sshOnlyEvents = {
  'agent.ssh_execution.timed_out',
  'ui.ssh_stream.degraded',
};
const _boundedTerminals = {
  'performance.bounded_operation.timed_out',
  'performance.bounded_operation.cancelled',
  'performance.bounded_operation.degraded',
  'performance.bounded_operation.failed',
};
const _sshActions = {
  'agent_ssh_exec',
  'agent_ssh_sftp',
  'agent_ssh_heartbeat',
  'agent_ssh_local_forward',
  'agent_ssh_remote_forward',
  'ssh_authority_read',
  'ssh_authority_write',
  'ssh_authority_write_reconciled',
  'ssh_live_authorization',
  'ssh_job_start',
  'ssh_job_stop',
  'ssh_shell_completed',
};
const _sshEntities = {
  'ssh_authorization_changed',
  'ssh_control_service',
  'ssh_session_cleanup',
  'ssh_sftp_cleanup',
  'ssh_shell_completion',
  'ssh_shell_drain',
  'ssh_transport_cleanup',
  'ssh_tunnel_bridge',
  'ssh_tunnel_cleanup',
};
const _sshRequestedEvents = {
  'agent_ssh_execution_timed_out',
  'ui_ssh_stream_degraded',
};
const _sshAuthorizationUnavailable = 'ssh_authorization_unavailable';
const _sshErrors = {
  _sshAuthorizationUnavailable,
  'agent_ssh_action_failed',
  'ssh_stream_failed',
  'async_operation_cancelled',
  'bounded_operation_failed',
  'operation_timed_out',
  'remote_schema_unavailable',
  'remote_database_busy',
  'remote_permission_denied',
  'remote_unique_violation',
  'remote_foreign_key_violation',
  'remote_check_violation',
  'remote_not_null_violation',
  'remote_database_rejected',
  'auth_failed',
  'network_unavailable',
};
const _sshReasons = {
  ..._sshErrors,
  'deadline_exceeded',
  'unclassified_exception',
  'remote_unique_constraint',
  'remote_foreign_key_constraint',
  'remote_check_constraint',
  'remote_not_null_constraint',
  'remote_auth_rejected',
  'connection_refused',
  'connection_reset',
  'network_unreachable',
  'host_unreachable',
  'dns_failed',
  'socket_error',
};
const _serverCodes = {
  '42P01',
  'PGRST205',
  '55P03',
  '42501',
  '23505',
  '23503',
  '23514',
  '23502',
  'PGRST301',
  'PGRST302',
};
const _sshErrorTypes = {
  'ApplicationError',
  'AsyncOperationCancelledException',
  'PostgrestException',
  'SocketException',
  'SshAuthorizationUnavailable',
  'StateError',
  'TimeoutException',
};

// The SSH failure producer spreads fields from the underlying exception.
const _capabilityEventsWithCarriedFields = {
  'agent.capability_execution.failed',
  'agent.capability_execution.timed_out',
  'agent.capability_execution.cancelled',
};

const _capabilityExecutionFields = <String, Set<String>>{
  _capabilityStarted: {
    'name',
    'blockingCategory',
    'decision',
    'operationId',
    'jobId',
    'elapsedMs',
    'outputLimitBytes',
    'retentionDays',
    'count',
    'phase',
  },
  'agent.capability_execution.ok': {
    'name',
    'durationMs',
    'operationId',
    'elapsedMs',
    'accepted',
    'expectedRevision',
    'revision',
    'jobId',
    'outputLimitBytes',
    'retentionDays',
    'exitCode',
    'sessionId',
    'outputBytes',
    'truncated',
    'count',
    'phase',
    'status',
    'stdoutChars',
  },
  'agent.capability_execution.blocked': {
    'name',
    'reason',
    'errorCode',
    'errorRuntimeType',
    'phase',
    'origin',
    'durationMs',
    'attempt',
    'failureType',
    'jobId',
    'status',
    'stdoutChars',
  },
};

final _indexedArgumentKey = RegExp(r'^argKey[0-9]+$');

/// Recognizes the legacy numbered capability argument keys.
bool isIndexedArgumentKey(String key) => _indexedArgumentKey.hasMatch(key);

/// Keeps exception-carried fields and indexed arguments on the legacy path.
bool preservesLegacyBreadcrumbField(String? event, String key) =>
    _capabilityEventsWithCarriedFields.contains(event) ||
    isIndexedArgumentKey(key);

const _toolBreadcrumbFields = <String, Set<String>>{
  'agent.tool_fault.failed': {'tool', 'origin', 'faultCode', 'reason'},
  'chat.capability_execute.started': {},
  'chat.capability_execute.ok': {},
  'chat.capability_execute.failed': {},
  'chat.capability_run.ok': {},
  'tools.search_preprocess.trace': {},
  'tools.search_preprocess.ok': {},
  'tools.search_preprocess.degraded': {},
  'tools.web_search.started': {},
  'tools.web_search.failed': {},
  'tools.url_fetch.started': {'operationId', 'entityKind'},
  'tools.url_fetch.ok': {'operationId', 'entityKind', 'byteCount', 'elapsedMs'},
  'tools.url_fetch.degraded': {
    'failureType',
    'phase',
    'errorCode',
    'origin',
    'cleanupPhase',
  },
  'tools.url_fetch.timed_out': {
    'failureType',
    'operationId',
    'entityKind',
    'reason',
    'errorRuntimeType',
    'errorCode',
    'elapsedMs',
    'timedOut',
  },
  'tools.widget_geometry.trace': {},
};

/// Copies breadcrumb data, keeping only declared fields for tool breadcrumbs.
Map<String, Object?>? filterToolBreadcrumbFields(
  String? event,
  String? category,
  Map<String, Object?>? fields,
) {
  if (fields == null) return null;
  if (_capabilityEventsWithCarriedFields.contains(event)) return Map.of(fields);
  final allowed =
      _capabilityExecutionFields[event] ??
      _toolBreadcrumbFields[event] ??
      (category == 'tool' || category == 'tools' ? const <String>{} : null);
  return {
    for (final key in fields.keys)
      if (allowed == null || allowed.contains(key) || isIndexedArgumentKey(key))
        key: fields[key],
  };
}

/// Projects the reviewed schedule, SSH, and attachment timeout breadcrumbs.
/// A null result delegates untouched input to the existing breadcrumb path.
Map<String, Object?>? projectDiagnosticBreadcrumb(
  String? event,
  Map<String, Object?> fields, {
  bool encoded = false,
}) {
  final projected = _projectDiagnosticBreadcrumb(event, fields, encoded);
  if (projected == null || !_capabilityExecutionFields.containsKey(event)) {
    return projected;
  }
  return filterToolBreadcrumbFields(event, null, projected);
}

Map<String, Object?>? _projectDiagnosticBreadcrumb(
  String? event,
  Map<String, Object?> fields,
  bool encoded,
) {
  if (event == 'sync.attachment_download.timed_out') {
    final retriable = fields['retriable'];
    return {
      if (fields['stage'] case 'download') 'stage': 'download',
      if (fields['reason'] case 'deadline_exceeded')
        'reason': 'deadline_exceeded',
      if (retriable is String && (retriable == 'true' || retriable == 'false'))
        'retriable': retriable,
    };
  }
  if (_cronFire.contains(event)) {
    return {
      'phase': _closed(fields['phase'], _firePhases),
      if (fields.containsKey('reason'))
        'reason': _closed(fields['reason'], _scheduleReasons),
      if (fields.containsKey('errorCode'))
        'errorCode': _closed(fields['errorCode'], _scheduleErrors),
    };
  }
  if ((event == _capabilityStarted || _scheduleTerminals.contains(event)) &&
      _scriptPhases.contains(fields['phase'])) {
    return {
      'phase': _closed(fields['phase'], _scriptPhases),
      if (event != _capabilityStarted) ...{
        if (fields.containsKey('status'))
          'status': _closed(fields['status'], const {
            'completed',
            'blocked',
            'skipped',
            'unknown',
            'failed',
          }),
        if (fields.containsKey('reason'))
          'reason': _closed(fields['reason'], _scheduleReasons),
        if (fields.containsKey('errorCode'))
          'errorCode': _closed(fields['errorCode'], _scheduleErrors),
        if (fields.containsKey('stdoutChars'))
          'stdoutChars': _count(fields['stdoutChars'], 1048576, encoded),
        if (fields.containsKey('durationMs'))
          'durationMs': _count(fields['durationMs'], _dayMs, encoded),
      },
    };
  }
  if (_sshOnlyEvents.contains(event) ||
      ((_sshEvents.contains(event) || _boundedTerminals.contains(event)) &&
          (_sshActions.contains(fields['name']) ||
              _sshEntities.contains(fields['entityKind']) ||
              fields['errorCode'] == _sshAuthorizationUnavailable ||
              _sshRequestedEvents.contains(fields['boundedEvent'])))) {
    return _projectSsh(fields, encoded);
  }
  return null;
}

Map<String, Object?> _projectSsh(Map<String, Object?> fields, bool encoded) => {
  if (fields.containsKey('name')) 'name': _closed(fields['name'], _sshActions),
  if (fields.containsKey('entityKind'))
    'entityKind': _closed(fields['entityKind'], _sshEntities),
  if (fields.containsKey('boundedEvent'))
    'boundedEvent': _closed(fields['boundedEvent'], _sshRequestedEvents),
  if (fields.containsKey('reason'))
    'reason': _closed(fields['reason'], _sshReasons),
  if (fields.containsKey('errorCode'))
    'errorCode': _closed(fields['errorCode'], _sshErrors),
  if (fields.containsKey('errorRuntimeType'))
    'errorRuntimeType': _closed(fields['errorRuntimeType'], _sshErrorTypes),
  if (fields.containsKey('serverCode'))
    'serverCode': _closed(fields['serverCode'], _serverCodes),
  if (fields.containsKey('elapsedMs'))
    'elapsedMs': _count(fields['elapsedMs'], _dayMs, encoded),
  if (fields.containsKey('timedOut'))
    'timedOut': _flag(fields['timedOut'], encoded),
  if (fields.containsKey('accepted'))
    'accepted': _flag(fields['accepted'], encoded),
};

String _closed(Object? value, Set<String> values) =>
    value is String && values.contains(value) ? value : _malformed;

final _decimal = RegExp(r'^(0|[1-9][0-9]{0,7})$');

Object _count(Object? value, int max, bool encoded) {
  final amount = switch (value) {
    int() => value,
    String() when encoded && _decimal.hasMatch(value) => int.tryParse(value),
    _ => null,
  };
  return amount != null && amount >= 0 && amount <= max ? amount : _malformed;
}

Object _flag(Object? value, bool encoded) => switch (value) {
  bool() => value,
  'true' when encoded => true,
  'false' when encoded => false,
  _ => _malformed,
};

/// A recognized breadcrumb's category is a fixed SDK category.
String projectDiagnosticCategory(String? category) => _closed(category, const {
  'app',
  'app.lifecycle',
  'device.orientation',
  'http',
  'navigation',
  'ui.click',
  'ui.lifecycle',
});

/// A recognized breadcrumb's type is a fixed SDK type.
String projectDiagnosticType(String? type) =>
    _closed(type, const {'default', 'http', 'navigation', 'user'});

/// The HTTP interceptor declares one record code and no count fields.
({String label, DiagnosticLevel level, Map<String, int> counts})?
projectDiagnosticRecord(String code, DiagnosticLevel level) =>
    code == 'http' ? (label: 'http', level: level, counts: const {}) : null;
