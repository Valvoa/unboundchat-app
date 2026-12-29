// SPDX-License-Identifier: MIT
import 'dart:convert';

/// Human-readable timeline, with child runs directly below their parent.
String agentLogReport(List<Map<String, Object?>> runs, List<String> gaps) {
  final out = StringBuffer('# Agent log\n\n');
  for (final gap in gaps) {
    out.writeln('> ${_line(gap)}');
  }
  final visited = <String>{};
  void render(Map<String, Object?> run, int depth) {
    final id = '${run['id']}';
    if (!visited.add(id)) return;
    final records = (run['records'] as List).cast<Map<String, Object?>>();
    final failures = records.where(_nonOk).toList();
    final tools = records
        .where((r) => r['kind'] == 'toolCall' || r['kind'] == 'toolResult')
        .map((r) => r['callId'] ?? 'record:${r['seq']}')
        .toSet()
        .length;
    final savedSteps = records
        .where((r) => (r['data'] as Map?)?.containsKey('savedStep') == true)
        .length;
    final confirmedFailures = failures
        .where((r) => r['status'] == 'error' || r['status'] == 'denied')
        .length;
    final timeouts = failures.where((r) => r['status'] == 'timeout').length;
    final endRecord = records.where((r) => r['kind'] == 'runEnded').lastOrNull;
    final summary = endRecord?['data'] as Map? ?? const {};
    final start = DateTime.parse(run['start'] as String);
    final end = DateTime.tryParse('${run['end']}');
    out
      ..writeln('\n${'#' * (depth.clamp(0, 3) + 2)} Run ${_line(id)}')
      ..writeln()
      ..writeln('- Model: ${_line(run['model'])}')
      ..writeln('- Start: ${run['start']}')
      ..writeln(
        '- Duration: ${end == null ? 'in progress (snapshot)' : _clock(end.difference(start).inMilliseconds)}',
      )
      ..writeln('- Stop reason: ${_line(run['stopReason'])}')
      ..writeln(
        '- Source: ${run['source'] == 'trace' ? 'trace' : 'reconstructed (partial: no model attempts or timings)'}',
      )
      ..writeln(
        '- Steps: ${summary['steps'] ?? (savedSteps > 0 ? savedSteps : records.where((r) => r['kind'] == 'modelRequest').length)}; tool calls: ${summary['toolCalls'] ?? tools}; failures: $confirmedFailures; timeouts: $timeouts; non-ok outcomes: ${failures.length}',
      )
      ..writeln('\nTimeline\n');
    final timeline = [...records]
      ..sort((a, b) {
        final delta = (a['elapsedMs'] as int).compareTo(b['elapsedMs'] as int);
        return delta != 0
            ? delta
            : (a['seq'] as int).compareTo(b['seq'] as int);
      });
    for (final record in timeline) {
      out.writeln('- ${_timeline(record)}');
    }
    out.writeln('\nWhat went wrong\n');
    final savedError = run['error'];
    if (failures.isEmpty && savedError == null) {
      out.writeln('No recorded non-ok outcomes.');
    }
    for (final record in failures) {
      out.writeln(
        '- ${_where(record)} — ${_line(record['faultCode'] ?? record['status'])}: ${_line(record['errorMessage'] ?? 'cause not recorded')}${record['status'] == 'timeout' ? ' (effect unknown)' : ''}',
      );
    }
    if (savedError != null &&
        !failures.any((r) => r['errorMessage'] == savedError)) {
      out.writeln('- saved run row — unknown: ${_line(savedError)}');
    }
    out.writeln('\nFinal answer\n');
    final answer = run['answer'] as String?;
    out.writeln(
      answer == null || answer.trim().isEmpty
          ? 'no answer — ${_line(run['stopReason'])}'
          : answer,
    );
    for (final child in runs.where((r) => r['parentRunId'] == id)) {
      render(child, depth + 1);
    }
  }

  final ids = runs.map((r) => r['id']).toSet();
  for (final run in runs.where((r) => !ids.contains(r['parentRunId']))) {
    render(run, 0);
  }
  // Damaged historical parent links must not make any run disappear.
  for (final run in runs) {
    render(run, 0);
  }
  return out.toString();
}

bool _nonOk(Map<String, Object?> r) =>
    r['status'] != null && r['status'] != 'ok';

String _timeline(Map<String, Object?> r) {
  final data = r['data'] as Map? ?? const {};
  final status = r['status'];
  final mark = switch (status) {
    'ok' => '✓',
    'timeout' => '? timeout (effect unknown)',
    'cancelled' => 'cancelled',
    'unknown' => '? unknown',
    null => '',
    _ => '✗',
  };
  final milliseconds = r['durationMs'] ?? data['latencyMs'];
  final duration = milliseconds is num
      ? '${(milliseconds / 1000).toStringAsFixed(1)}s'
      : '';
  final detail = switch (r['kind']) {
    'modelResult' =>
      'input ${data['inputTokens'] ?? '?'} / output ${data['outputTokens'] ?? '?'} tokens; ${data['finishReason'] ?? ''}',
    'modelRequest' => 'attempt ${r['attempt'] ?? '?'}; ${data['model'] ?? ''}',
    'userWait' =>
      '${data['waitKind'] ?? ''} ${data['phase'] ?? ''} ${data['outcome'] ?? ''}',
    'budget' || 'guard' =>
      '${data['decision'] ?? data['action'] ?? ''} ${data['reason'] ?? data['detail'] ?? ''}',
    'modelRetry' || 'modelFallback' =>
      '${data['cause'] ?? ''} delay ${data['delayMs'] ?? '?'}ms',
    'runEnded' => '${data['stopReason'] ?? ''}',
    'delivery' =>
      data['savedTranscript'] == true
          ? '${data['role']} transcript'
          : 'delivered: ${data['delivered'] ?? 'unknown'}',
    'gap' => '${data['reason'] ?? ''}; dropped ${data['droppedCount'] ?? '?'}',
    _ => '',
  };
  final nested = r['parentCallId'] == null ? '' : '↳ ';
  final cause = r['errorMessage'] == null
      ? ''
      : ' — ${_line(r['errorMessage'])}';
  final name = r['name'] ?? r['kind'];
  return '+${_clock(r['elapsedMs'] as int)}  $nested${_line(name)}  $mark $duration ${_line(detail)}$cause [#${r['seq']}${r['callId'] == null ? '' : ', ${_line(r['callId'])}'}]'
      .trimRight();
}

String _where(Map<String, Object?> r) =>
    '+${_clock(r['elapsedMs'] as int)} ${_line(r['name'] ?? r['kind'])} #${r['seq']}${r['callId'] == null ? '' : ' call ${_line(r['callId'])}'} at ${_line(r['errorOrigin'] ?? 'location not recorded')}';

String _clock(int ms) {
  final seconds = ms < 0 ? 0 : ms ~/ 1000;
  return '${(seconds ~/ 60).toString().padLeft(2, '0')}:${(seconds % 60).toString().padLeft(2, '0')}';
}

String _line(Object? text) =>
    (text is Map || text is List ? jsonEncode(text) : '${text ?? 'unknown'}')
        .replaceAll(RegExp(r'[\r\n]'), ' ');
