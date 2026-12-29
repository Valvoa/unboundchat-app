// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';

import 'agent_log_export_reconstruct.dart';
import 'agent_log_export_report.dart';
import 'agent_log_export_safety.dart';

/// Creates a private ZIP. Run this pure function on a worker isolate.
///
/// The input is a captured database/trace snapshot, with no live database,
/// provider, filesystem or UI objects crossing the isolate boundary.
Uint8List buildAgentLogZip(Map<String, Object?> snapshot) {
  final full = snapshot['includeFullContent'] == true;
  final safety = AgentLogSafety(fullContent: full);
  final gaps = <String>{
    'Image, audio and PDF bytes are omitted. Credentials are always stripped.',
    if (!full) 'Arguments and results are capped at 2 KiB each.',
    if (full)
      'Text is capped at 64 KiB per result; upstream truncation cannot be recovered.',
    for (final gap in snapshot['gaps'] as List? ?? const [])
      safety.text('$gap'),
  };
  final runs = <Map<String, Object?>>[];
  for (final raw in (snapshot['runs'] as List? ?? const [])) {
    final input = Map<String, Object?>.from(raw as Map);
    final metadataValue = decodeAgentLogJson(input['metadata']);
    final metadata = metadataValue is Map ? metadataValue : const {};
    input['model'] ??= metadata['modelId'];
    input['stopReason'] = metadata['statusReason'] ?? input['stopReason'];
    input['usage'] = metadata['agentUsage'];
    final trace = [...(input['records'] as List? ?? const [])]
      ..sort(
        (a, b) =>
            ((a as Map)['seq'] as int).compareTo((b as Map)['seq'] as int),
      );
    if (trace.isNotEmpty) {
      final first = trace.first as Map;
      final at = DateTime.parse(first['at'] as String);
      input['start'] = at
          .subtract(Duration(milliseconds: first['elapsedMs'] as int))
          .toUtc()
          .toIso8601String();
      final ended =
          trace.where((r) => (r as Map)['kind'] == 'runEnded').lastOrNull
              as Map?;
      if (ended != null) input['end'] = ended['at'];
    }
    final source = trace.isEmpty ? 'reconstructed' : 'trace';
    if (trace.isEmpty) {
      gaps.add(
        'Run ${input['id']}: reconstructed (partial: no model attempts or timings).',
      );
    } else if (!trace.any((r) => (r as Map)['kind'] == 'runEnded')) {
      gaps.add(
        'Run ${input['id']}: trace has no end record; run is active or the trace is incomplete.',
      );
    }
    final records = <Map<String, Object?>>[];
    for (final record in reconstructAgentLog(input)) {
      final safe = Map<String, Object?>.from(safety.clean(record) as Map);
      records.add(safe);
      if (record['kind'] == 'gap') {
        gaps.add(
          'Run ${input['id']}: trace records were dropped; see gap records.',
        );
      }
    }
    final end = records.where((r) => r['kind'] == 'runEnded').lastOrNull;
    final endData = end?['data'] as Map?;
    final started = records.where((r) => r['kind'] == 'runStarted').firstOrNull;
    final startData = started?['data'] as Map?;
    final modelRequest = records
        .where((r) => r['kind'] == 'modelRequest')
        .firstOrNull;
    final modelData = modelRequest?['data'] as Map?;
    final savedAnswer = input['answer'];
    final answer = savedAnswer is String && savedAnswer.trim().isNotEmpty
        ? savedAnswer
        : _lastAnswer(input['messages'] as List? ?? []);
    runs.add({
      'id': safety.clean('${input['id']}', key: 'runId'),
      if (input['parentRunId'] != null)
        'parentRunId': safety.clean(
          '${input['parentRunId']}',
          key: 'parentRunId',
        ),
      'start': input['start'],
      'end': input['end'],
      'model': safety.text(
        '${startData?['model'] ?? modelData?['model'] ?? input['model'] ?? 'unknown'}',
      ),
      'stopReason': safety.text(
        '${endData?['stopReason'] ?? input['stopReason'] ?? 'unknown'}',
      ),
      'source': source,
      'storedStatus': input['status'],
      if (input['error'] != null) 'error': safety.text('${input['error']}'),
      if (input['query'] != null)
        'query': safety.clean(input['query'], key: 'query'),
      if (input['metadata'] != null)
        'metadata': safety.clean(metadata, key: 'metadata'),
      if (input['runType'] != null)
        'runType': safety.text('${input['runType']}'),
      'answer': answer == null ? null : safety.text(answer),
      'records': records,
      if (input['usage'] != null) 'usage': safety.content(input['usage']),
      'traceRunIds': trace
          .map((r) => safety.clean((r as Map)['runId'], key: 'runId'))
          .toSet()
          .toList(),
      if (input['costs'] != null) 'costs': safety.clean(input['costs']),
    });
  }
  runs.sort((a, b) {
    final time = '${a['start']}'.compareTo('${b['start']}');
    return time != 0 ? time : '${a['id']}'.compareTo('${b['id']}');
  });
  final knownGaps = gaps.map(safety.text).toSet().toList()..sort();
  final manifest = {
    'schemaVersion': 1,
    'appVersion': safety.text('${snapshot['appVersion']}'),
    'exportedAt': snapshot['exportedAt'],
    'chatId': safety.clean(snapshot['chatId'], key: 'conversationId'),
    'runs': [
      for (final run in runs)
        {
          for (final entry in run.entries)
            if (entry.key != 'records' && entry.key != 'answer')
              entry.key: entry.value,
        },
    ],
    'options': {
      'includeFullContent': full,
      'contentLimitBytes': safety.contentLimit,
      'identifierPolicy': 'Stable SHA-256 for redacted identifiers',
    },
    'knownGaps': knownGaps,
    if (full)
      'spilledResults': [
        for (final (index, spill)
            in (snapshot['spills'] as List? ?? const []).indexed)
          {
            'file': 'tool_results/${index + 1}.txt',
            'path': safety.text('${(spill as Map)['path']}'),
            if (spill['callId'] != null)
              'callId': safety.clean(spill['callId'], key: 'callId'),
          },
      ],
    if (snapshot['costs'] != null)
      'unassignedChatCosts': safety.clean(snapshot['costs']),
  };
  final archive = Archive();
  void add(String name, String content) {
    final bytes = utf8.encode(content);
    archive.addFile(ArchiveFile(name, bytes.length, bytes)..lastModTime = 0);
  }

  add('manifest.json', const JsonEncoder.withIndent('  ').convert(manifest));
  final lines = [
    for (final run in runs)
      for (final record in run['records'] as List) jsonEncode(record),
  ].join('\n');
  add('trace.jsonl', lines.isEmpty ? '' : '$lines\n');
  add('report.md', agentLogReport(runs, knownGaps));
  if (full) {
    var index = 0;
    for (final spill in (snapshot['spills'] as List? ?? const [])) {
      final item = spill as Map;
      final clean = safety.content(_spillText(item['content']));
      add(
        'tool_results/${++index}.txt',
        clean is String ? clean : jsonEncode(clean),
      );
    }
  }
  return Uint8List.fromList(ZipEncoder().encode(archive));
}

String _spillText(Object? value) {
  if (value is! List<int>) return '$value';
  // Keep a safety margin for credentials that cross the exported boundary.
  var end = value.length > 64 * 1024 + 512 ? 64 * 1024 + 512 : value.length;
  while (end < value.length && end > 0 && (value[end] & 0xc0) == 0x80) {
    end--;
  }
  final text = utf8.decode(value.sublist(0, end), allowMalformed: true);
  if (text.contains('\u0000') ||
      text.contains('\ufffd') ||
      text.startsWith('%PDF-') ||
      text.startsWith('RIFF') ||
      text.startsWith('ID3') ||
      text.startsWith('GIF8')) {
    return '[binary omitted]';
  }
  return end < value.length
      ? '$text\n[truncated at export content limit]'
      : text;
}

String? _lastAnswer(List messages) {
  for (final raw in messages.reversed) {
    final message = raw as Map;
    if (message['role'] != 'assistant' ||
        (message['toolCalls'] != null && message['toolCalls'] != '[]')) {
      continue;
    }
    final content = decodeAgentLogJson(message['content']);
    if (content is List) {
      final text = content
          .whereType<Map>()
          .map((p) => p['text'] ?? '')
          .join('\n');
      if (text.trim().isNotEmpty) return text;
    }
  }
  return null;
}
