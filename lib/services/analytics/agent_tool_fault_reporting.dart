// SPDX-License-Identifier: MIT
part of 'analytics_service.dart';

// Admission, persisted replay and RPC send only reviewed codes, like AppLogger.
String? _diagnosticErrorCode(String event, String? code) {
  if (event == LogEvents.agentToolFaultFailed.id) {
    return AgentFaultCode.wireValue(code);
  }
  if (code != null && !reviewedRemoteErrorCodes.contains(code)) {
    return AgentFaultCode.unknown;
  }
  return code;
}

// Admission, persisted replay and RPC each apply the same field policy.
Map<String, dynamic>? _diagnosticFields(
  String event,
  Map<String, dynamic>? fields, {
  bool legacy = false,
}) {
  if (isAttachmentDownloadDiagnostic(event)) {
    return attachmentDownloadDiagnosticFields(event, fields);
  }
  final source = fields ?? const <String, dynamic>{};
  if (event == LogEvents.agentToolFaultFailed.id) {
    return {
      'tool': AgentToolLabel.wireValue(source['tool'], legacy: legacy),
      for (final entry in source.entries)
        entry.key: ?_toolFaultField(entry.key, entry.value),
    };
  }
  if (!source.containsKey('tool') &&
      !source.containsKey('name') &&
      !source.containsKey('origin')) {
    return fields;
  }
  final safe = Map<String, dynamic>.of(source);
  if (event == LogEvents.agentToolArgumentsDegraded.id &&
      safe.containsKey('tool')) {
    safe['tool'] = AgentToolLabel.wireValue(safe['tool'], legacy: legacy);
  } else {
    safe.remove('tool');
  }
  if (!_registeredLogEvents.contains(event) ||
      event == LogEvents.agentToolArgumentsDegraded.id) {
    safe.remove('name');
  }
  if (event == LogEvents.agentCapabilityExecutionFailed.id ||
      event == LogEvents.agentCapabilityExecutionTimedOut.id ||
      event == LogEvents.agentCapabilityExecutionBlocked.id ||
      event == LogEvents.agentCapabilityExecutionCancelled.id) {
    if (safe.containsKey('origin')) {
      safe['origin'] = AgentToolFaultDiagnostics.origin(safe['origin']);
    }
  }
  return safe.isEmpty ? null : safe;
}

final _registeredLogEvents = {for (final event in LogEvents.values) event.id};

const _faultProviderWireIds = {
  'openrouter',
  'openai',
  'chatgpt',
  'google',
  'selfhosted',
};

// Keep the queued identifiers as grouping keys. Project only the send copy.
Map<String, dynamic> _projectToolFaultIdentifiers(
  Map<String, dynamic> fields,
) => {
  ...fields,
  if (fields.containsKey('provider'))
    'provider': _faultProviderWireIds.contains(fields['provider'])
        ? fields['provider']
        : 'unknown',
  if (fields.containsKey('model'))
    'model': LogValue.modelId(
      fields['model'] is String ? fields['model'] as String : 'unknown',
    ).encoded,
};

final _faultCountPattern = RegExp(r'^(0|[1-9][0-9]{0,18})$');

Object? _toolFaultField(String key, Object? value) => switch (key) {
  'reason' || 'faultCode' => AgentFaultCode.wireValue(value),
  'origin' => AgentToolFaultDiagnostics.origin(value),
  'stage' =>
    AgentFaultStage.values.any((stage) => stage.name == value)
        ? value
        : 'unknown',
  'producerCode' => AgentToolFaultDiagnostics.producer(value),
  'failureReason' => AgentToolFaultDiagnostics.reason(value),
  'retryExhausted' => value == 'true' || value == 'false' ? value : null,
  'count' ||
  'firstAt' ||
  'lastAt' ||
  'recoveredCount' ||
  'unknownEffectCount' ||
  'durationMs' ||
  'toolCount' ||
  'droppedByQuota' =>
    value is String &&
            _faultCountPattern.hasMatch(value) &&
            int.tryParse(value) != null
        ? value
        : null,
  'provider' || 'model' => value is String ? value : null,
  _ => null,
};

final class _ToolFaultState {
  Timer? timer;
  int dropped = 0;
}

extension _AgentFaultTransport on AnalyticsService {
  void _clearToolFaultState() {
    _toolFaultState.timer?.cancel();
    _toolFaultState.timer = null;
    _toolFaultState.dropped = 0;
  }

  bool _isToolFault(Map<String, dynamic> row) =>
      row['event'] == LogEvents.agentToolFaultFailed.id;

  int _faultCount(Map<String, dynamic> row, String key) =>
      int.tryParse('${(row['fields'] as Map?)?[key]}') ?? 0;

  bool _toolFaultWindowOpen(Map<String, dynamic> row) =>
      _isToolFault(row) &&
      _clock().millisecondsSinceEpoch <
          _faultCount(row, 'firstAt') +
              const Duration(minutes: 10).inMilliseconds;

  bool _coalesceToolFault(Map<String, dynamic> incoming) {
    if (!_isToolFault(incoming)) return false;
    final fields = incoming['fields'] as Map<String, dynamic>;
    for (final row in _logBuffer) {
      if (!_toolFaultWindowOpen(row)) continue;
      final delta =
          _faultCount(incoming, 'firstAt') - _faultCount(row, 'firstAt');
      // Closed groups may already be in flight under their saved row id.
      if (delta < 0 ||
          delta >= const Duration(minutes: 10).inMilliseconds ||
          row['error_code'] != incoming['error_code'] ||
          row['app_version'] != incoming['app_version']) {
        continue;
      }
      final existing = row['fields'] as Map<String, dynamic>;
      if (![
        'tool',
        'stage',
        'model',
        'provider',
        'origin',
        'toolCount',
        'producerCode',
        'failureReason',
        'retryExhausted',
      ].every((key) => existing[key] == fields[key])) {
        continue;
      }
      for (final key in [
        'count',
        'recoveredCount',
        'unknownEffectCount',
        'durationMs',
      ]) {
        existing[key] = '${_faultCount(row, key) + _faultCount(incoming, key)}';
      }
      existing['lastAt'] = fields['lastAt'];
      _scheduleBufferPersist();
      return true;
    }
    return false;
  }

  void _armToolFaultFlush() {
    if (!_enabled ||
        !_uploadRetry.foreground ||
        _uploadRetry.timer != null ||
        _toolFaultState.timer != null) {
      return;
    }
    final faults = _logBuffer.where(_isToolFault);
    if (faults.isEmpty) return;
    final due =
        faults
            .map((row) => _faultCount(row, 'firstAt'))
            .reduce((a, b) => a < b ? a : b) +
        const Duration(minutes: 10).inMilliseconds;
    final wait = Duration(milliseconds: due - _clock().millisecondsSinceEpoch);
    _toolFaultState.timer = Timer(
      wait.isNegative ? const Duration(minutes: 1) : wait,
      () async {
        _toolFaultState.timer = null;
        try {
          await _flushBuffer(
            deadline: _RemoteReplayDeadline(_remoteReplayDeadline),
          );
          // log-hygiene: ignore _emitBufferDrainDegraded reports this outcome
        } catch (error) {
          _emitBufferDrainDegraded('tool_fault_flush', error);
        } finally {
          _armToolFaultFlush();
        }
      },
    );
  }

  void _noteToolFaultQuotaDrop(Map<String, dynamic> row) {
    if (!_isToolFault(row) || !_enabled) return;
    _toolFaultState.dropped +=
        _faultCount(row, 'count') + _faultCount(row, 'droppedByQuota');
    _scheduleBufferPersist();
  }

  Future<String> _recordRemoteLog(Map<String, dynamic> log) async {
    final event = log['event'] as String;
    final originalFields = log['fields'] as Map<String, dynamic>?;
    final isToolFault = _isToolFault(log);
    final fields = _diagnosticFields(
      event,
      isToolFault && originalFields != null
          ? _projectToolFaultIdentifiers(originalFields)
          : originalFields,
    );
    if (isToolFault && _enabled && fields != null) {
      fields['droppedByQuota'] =
          '${_faultCount(log, 'droppedByQuota') + _toolFaultState.dropped}';
      originalFields?['droppedByQuota'] = fields['droppedByQuota'];
      _toolFaultState.dropped = 0;
      _scheduleBufferPersist();
    }
    final params = {
      'p_event': event,
      'p_level': log['level'],
      'p_error_code': _diagnosticErrorCode(event, log['error_code'] as String?),
      'p_fields': fields,
      'p_stack_digest': log['stack_digest'],
      'p_device_id': log['device_id'],
      'p_device_model': log['device_model'],
      'p_os_version': log['os_version'],
      'p_app_version': log['app_version'],
      'p_client_row_id': log['client_row_id'],
      'p_session_id': log['session_id'],
    };
    final override = _rpcOverride;
    final result = override != null
        ? await override('record_app_log_v2', params)
        : await _supabase!.rpc('record_app_log_v2', params: params);
    return result as String;
  }
}

/// Tool faults share the bounded, persisted telemetry queue and its consent.
extension AgentToolFaultReporting on AnalyticsService {
  /// Adds one fault to a ten-minute device group; never sends a raw error.
  Future<void> recordAgentToolFault(
    AgentToolFault fault, {
    DateTime? occurredAt,
  }) async {
    if (!_enabled) return;
    final at = (occurredAt ?? _clock()).toUtc().millisecondsSinceEpoch;
    await _log(
      level: LogLevel.error,
      eventName: LogEvents.agentToolFaultFailed.id,
      errorCode: fault.faultCode,
      fields: {
        'tool': fault.toolLabel.logValue,
        'stage': LogValue.name(fault.stage),
        'reason': LogValue.errorCode(fault.faultCode),
        if (AgentToolFaultDiagnostics.producer(fault.producerCode)
            case final code?)
          'producerCode': LogValue.token(code),
        if (AgentToolFaultDiagnostics.reason(fault.failureReason)
            case final reason?)
          'failureReason': LogValue.token(reason),
        if (fault.retryExhausted) 'retryExhausted': LogValue.flag(true),
        'provider': LogValue.token(
          fault.providerId?.toLowerCase() ?? 'unknown',
        ),
        'origin': LogValue.token(
          AgentToolFaultDiagnostics.origin(fault.origin),
        ),
        if (fault.toolCount case final count?)
          'toolCount': LogValue.count(count),
        'model': LogValue.modelId(fault.modelId ?? 'unknown'),
        'count': LogValue.count(1),
        'firstAt': LogValue.count(at),
        'lastAt': LogValue.count(at),
        'recoveredCount': LogValue.count(fault.recovered == true ? 1 : 0),
        'unknownEffectCount': LogValue.count(fault.unknownEffect ? 1 : 0),
        'durationMs': LogValue.count(fault.durationMs),
      },
      remoteBufferOnly: true,
    );
  }
}
