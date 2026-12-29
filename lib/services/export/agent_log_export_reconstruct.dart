// SPDX-License-Identifier: MIT
import 'dart:convert';

import '../../features/agent/domain/agent_failure_taxonomy.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';

/// Converts saved rows into trace-shaped records without inventing attempts.
List<Map<String, Object?>> reconstructAgentLog(Map<String, Object?> run) {
  final records = <Map<String, Object?>>[
    for (final record in (run['records'] as List? ?? const []))
      Map<String, Object?>.from(record as Map),
  ]..sort((a, b) => (a['seq'] as int).compareTo(b['seq'] as int));
  final hasTrace = records.isNotEmpty;
  final start = DateTime.parse(run['start'] as String);
  final supplements = <Map<String, Object?>>[];
  final tracedCalls = {
    for (final r in records)
      if (r['kind'] == 'toolResult') r['callId'],
  };
  void add(String kind, Object? at, Map<String, Object?> fields) {
    final time = DateTime.tryParse('$at') ?? start;
    supplements.add({
      'v': 1,
      'runId': run['id'],
      'at': time.toUtc().toIso8601String(),
      'elapsedMs': time.difference(start).inMilliseconds,
      'kind': kind,
      'source': 'reconstructed',
      ...fields,
    });
  }

  if (!hasTrace) {
    add('runStarted', run['start'], {
      'data': {
        'model': run['model'],
        'metadata': decodeAgentLogJson(run['metadata']),
      },
    });
  }
  for (final raw in (run['messages'] as List? ?? const [])) {
    final message = Map<String, Object?>.from(raw as Map);
    final content = decodeAgentLogJson(message['content']);
    final display = decodeAgentLogJson(message['display']);
    final detail = display is Map ? display : const {};
    final calls = decodeAgentLogJson(message['toolCalls']);
    if (calls is List) {
      for (final rawCall in calls.whereType<Map>()) {
        if (records.any(
          (r) => r['kind'] == 'toolCall' && r['callId'] == rawCall['id'],
        )) {
          continue;
        }
        add('toolCall', message['at'], {
          'name': rawCall['name'],
          'callId': rawCall['id'],
          'data': {'arguments': decodeAgentLogJson(rawCall['arguments'])},
        });
      }
    }
    if (message['role'] == 'tool') {
      if (tracedCalls.contains(message['callId'])) continue;
      final resultText = _text(content);
      final decodedResult = decodeAgentLogJson(resultText);
      final result = decodedResult is Map ? decodedResult : const {};
      final outcome = detail['outcome'] ?? result['status'];
      final status = switch (outcome) {
        'ok' || 'success' || 'completed' => 'ok',
        'timeout' || 'timedOut' => 'timeout',
        'error' || 'failed' => 'error',
        'denied' => 'denied',
        'cancelled' => 'cancelled',
        _ =>
          result['success'] == true
              ? 'ok'
              : result['success'] == false || result['error'] != null
              ? 'error'
              : 'unknown',
      };
      add('toolResult', message['at'], {
        'name': message['name'],
        'callId': message['callId'],
        'status': status,
        'faultCode':
            result['faultCode']?.toString() ??
            result['code']?.toString() ??
            (status == 'ok' ? null : 'unknown'),
        'errorMessage':
            result['cause']?.toString() ??
            result['error']?.toString() ??
            (status == 'ok'
                ? null
                : 'Saved result has no confirmed outcome or cause'),
        'errorOrigin': 'session transcript',
        'data': {
          'result': content,
          'display': display,
          'effect': message['effect'],
        },
      });
      final nested = detail['rpcCalls'];
      if (nested is List) {
        for (final (index, receipt) in nested.whereType<Map>().indexed) {
          final outcome = receipt['outcome'];
          final nestedStatus =
              const {
                'ok',
                'error',
                'timeout',
                'denied',
                'cancelled',
                'unknown',
              }.contains(outcome)
              ? outcome
              : 'unknown';
          add('toolResult', message['at'], {
            'name': receipt['tool'],
            'callId': 'reconstructed:${message['callId']}:$index',
            'parentCallId': message['callId'],
            'status': nestedStatus,
            'durationMs': receipt['durationMs'],
            if (nestedStatus != 'ok') ...{
              'faultCode': 'unknown',
              'errorMessage': 'Nested result and cause were not saved',
            },
            'errorOrigin': 'saved nested tool receipt',
            'data': {'receiptOnly': true},
          });
        }
      }
      final extra = detail['extra'];
      if (extra is Map &&
          extra['rpcCallsOmitted'] is num &&
          (extra['rpcCallsOmitted'] as num) > 0) {
        add('gap', message['at'], {
          'data': {
            'reason':
                'Nested tool receipts were omitted from the saved display',
            'droppedCount': extra['rpcCallsOmitted'],
          },
        });
      }
    } else {
      add('delivery', message['at'], {
        'data': {
          'role': message['role'],
          'content': content,
          'reasoning': message['reasoning'],
          'savedTranscript': true,
        },
      });
    }
  }
  final hasToolLedger = [
    ...records,
    ...supplements,
  ].any((r) => r['kind'] == 'toolCall' || r['kind'] == 'toolResult');
  for (final raw in (run['steps'] as List? ?? const [])) {
    final step = Map<String, Object?>.from(raw as Map);
    final output = decodeAgentLogJson(step['output']);
    final safeFields = output is Map ? output['safeResultFields'] : null;
    final failure = classifyAgentFailureToken(
      safeFields is Map ? safeFields['error_type'] : null,
    );
    final tool =
        !hasToolLedger &&
        step['capability'] != null &&
        const {'running', 'completed', 'failed'}.contains(step['status']);
    add(
      tool
          ? (step['status'] == 'running' ? 'toolCall' : 'toolResult')
          : 'guard',
      step['end'] ?? step['start'] ?? step['createdAt'],
      {
        'name': step['name'],
        if (tool) 'callId': 'reconstructed:step:${step['id'] ?? step['index']}',
        'status': switch (step['status']) {
          'completed' => 'ok',
          'failed' => 'error',
          _ => 'unknown',
        },
        if (step['status'] == 'failed')
          'faultCode': failure?.jsonName ?? 'unknown',
        if (step['error'] != null) 'errorMessage': step['error'],
        'errorOrigin': 'saved step ${step['index']}',
        'data': {
          'savedStep': step,
          'arguments': decodeAgentLogJson(step['input']),
          'result': output,
        },
      },
    );
  }
  final persistedStatus = run['status'] ?? run['stopReason'];
  if (!hasTrace &&
      const {'completed', 'failed', 'cancelled'}.contains(persistedStatus)) {
    add('runEnded', run['end'] ?? run['start'], {
      'status': switch (persistedStatus) {
        'completed' => 'ok',
        'failed' => 'error',
        'cancelled' => 'cancelled',
        _ => 'unknown',
      },
      'errorMessage': run['error'],
      'data': {'stopReason': run['stopReason'], 'usage': run['usage']},
    });
  }
  supplements.sort((a, b) => (a['at'] as String).compareTo(b['at'] as String));
  var seq = records.isEmpty ? 0 : records.last['seq'] as int;
  for (final record in supplements) {
    record['seq'] = ++seq;
    records.add(record);
  }
  return records;
}

/// Decodes saved JSON while keeping malformed historical text readable.
Object? decodeAgentLogJson(Object? raw) {
  if (raw is! String) return raw;
  final trimmed = raw.trimLeft();
  // Spill/truncation notes also start with '['. They are ordinary text, not
  // broken JSON, and must not generate a decode warning during export.
  if (!RegExp(
    r'^(?:\{\s*(?:"|})|\[\s*(?:[\[{"\]\d-]|true\b|false\b|null\b))',
  ).hasMatch(trimmed)) {
    return raw;
  }
  try {
    return jsonDecode(raw);
  } on FormatException catch (error) {
    AppLogger.instance.event(
      LogEvents.agentRunMetadataDecodeDegraded,
      fields: {
        'phase': LogValue.token('agent_log_export'),
        'causeType': LogValue.errorType(error),
      },
    );
    return '[Saved JSON could not be parsed; retained as text]\n$raw';
  }
}

String _text(Object? content) => content is List
    ? content.whereType<Map>().map((p) => p['text'] ?? '').join('\n')
    : '$content';
