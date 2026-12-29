// SPDX-License-Identifier: MIT
// Private evaluation-only proof for complete text-layer PDF page delivery.
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:unboundchat/features/agent/domain/runtime/session_message.dart';
import 'package:unboundchat/features/workspace/domain/workspace_file_store.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';

import 'evaluation_seed_aliases.dart';

const fixedTerminalPdfWitnessContract = 'trusted_fixed_terminal_pdf_witness_v1';
final _sha256 = RegExp(r'^[0-9a-f]{64}$');
final _safePdfPath = RegExp(
  r'^/chat/[A-Za-z0-9._/-]+\.pdf$',
  caseSensitive: false,
);

Map<String, Object?> validateFixedTerminalPdfWitnessTask(
  Map<String, Object?> task,
) {
  final qualification = task['qualification'] as Map? ?? const {};
  final selected = qualification['local_source_contract'];
  final raw = qualification['fixed_terminal_pdf_witness'];
  if (selected != fixedTerminalPdfWitnessContract) {
    if (qualification.containsKey('fixed_terminal_pdf_witness')) {
      throw const FormatException('evaluation_pdf_witness_unselected');
    }
    return const {};
  }
  if (raw is! Map ||
      raw.keys.toSet().difference({
        'contract_version',
        'executable_path',
        'executable_sha256',
        'pages',
      }).isNotEmpty ||
      raw.length != 4 ||
      raw['contract_version'] != fixedTerminalPdfWitnessContract ||
      raw['executable_path'] != '/usr/bin/pdftotext' ||
      raw['executable_sha256'] is! String ||
      !_sha256.hasMatch(raw['executable_sha256'] as String) ||
      raw['pages'] is! List ||
      (raw['pages'] as List).isEmpty ||
      (raw['pages'] as List).length > 128) {
    throw const FormatException('evaluation_pdf_witness_contract');
  }

  final pages = <Map<String, Object?>>[];
  final seen = <String>{};
  for (final value in raw['pages'] as List) {
    if (value is! Map ||
        value.length != 4 ||
        value.keys.toSet().difference({
          'path',
          'source_sha256',
          'first_page',
          'last_page',
        }).isNotEmpty) {
      throw const FormatException('evaluation_pdf_witness_page');
    }
    final row = value.cast<String, Object?>();
    final path = row['path'];
    final first = row['first_page'];
    final last = row['last_page'];
    final parsed = path is String ? WorkspacePath.tryParse(path) : null;
    final parts = path is String && path.length > 1
        ? path.substring(1).split('/')
        : const <String>[];
    final identity = '$path:$first:$last';
    if (path is! String ||
        parsed == null ||
        parsed.display != path ||
        parsed.mount != WorkspaceMount.chat ||
        !_safePdfPath.hasMatch(path) ||
        path.contains('\\') ||
        parts.any((part) => part.isEmpty || part == '.' || part == '..') ||
        row['source_sha256'] is! String ||
        !_sha256.hasMatch(row['source_sha256'] as String) ||
        first is! int ||
        last is! int ||
        first < 1 ||
        last < first ||
        last - first + 1 > 16 ||
        !seen.add(identity)) {
      throw const FormatException('evaluation_pdf_witness_page');
    }
    pages.add(Map.unmodifiable(row));
  }

  final requirements = ((task['oracles'] as Map?)?['required_local_sources']);
  if (requirements is! List || requirements.isEmpty) {
    throw const FormatException('evaluation_pdf_witness_oracles');
  }
  final required = <String, String>{};
  for (final value in requirements) {
    if (value is! Map ||
        value.keys.toSet().difference({
          'path',
          'sha256',
          'required_tool',
          'source_url',
        }).isNotEmpty ||
        value['required_tool'] != 'pdf_read' ||
        value['path'] is! String ||
        value['sha256'] is! String ||
        required.containsKey(value['path'])) {
      throw const FormatException('evaluation_pdf_witness_oracles');
    }
    required[value['path'] as String] = value['sha256'] as String;
  }
  if (pages.map((row) => row['path']).toSet().length != required.length ||
      pages.any((row) => required[row['path']] != row['source_sha256'])) {
    throw const FormatException('evaluation_pdf_witness_oracle_binding');
  }

  final seeds = (task['seed_files'] as List? ?? const [])
      .whereType<Map>()
      .toList();
  final resolved = resolveEvaluationSeedBytes(seeds);
  for (final entry in required.entries) {
    final matching = seeds.where((seed) => seed['path'] == entry.key).toList();
    final bytes = resolved[entry.key];
    final rawMime = matching.length == 1 ? matching.single['mime_type'] : null;
    if (matching.length != 1 ||
        matching.single['sha256'] != entry.value ||
        rawMime is! String ||
        rawMime.split(';').first.trim().toLowerCase() != 'application/pdf' ||
        bytes == null ||
        bytes.length > 8 * 1024 * 1024 ||
        sha256.convert(bytes).toString() != entry.value) {
      throw const FormatException('evaluation_pdf_witness_seed_binding');
    }
  }
  return Map.unmodifiable({
    'contract_version': fixedTerminalPdfWitnessContract,
    'executable_path': raw['executable_path'],
    'executable_sha256': raw['executable_sha256'],
    'pages': List.unmodifiable(pages),
  });
}

Future<Map<String, Object?>> proveFixedTerminalPdfSource({
  required Map source,
  required Map seed,
  required WorkspaceFileStore files,
  required WorkspaceScopeBinding scope,
  required List<SessionMessage> messages,
  required List<Map<String, Object?>> requests,
  required String Function(String, String) decodeExternal,
  required Map<String, Object?> contract,
}) async {
  final path = WorkspacePath.parse(source['path'] as String);
  final entry = await files.stat(scope, path);
  final bytes = entry == null
      ? null
      : await files.readBytes(scope, path, maxBytes: 8 * 1024 * 1024);
  final unchanged =
      entry?.fileUuid == seed['file_uuid'] &&
      entry?.revision == seed['revision'] &&
      bytes != null &&
      bytes.length == seed['bytes'] &&
      sha256.convert(bytes).toString() == source['sha256'];
  return evaluateFixedTerminalPdfEvidence(
    source: source,
    seed: seed,
    messages: messages,
    requests: requests,
    decodeExternal: decodeExternal,
    contract: contract,
    sourceUnchanged: unchanged,
  );
}

Map<String, Object?> evaluateFixedTerminalPdfEvidence({
  required Map source,
  required Map seed,
  required List<SessionMessage> messages,
  required List<Map<String, Object?>> requests,
  required String Function(String, String) decodeExternal,
  required Map<String, Object?> contract,
  required bool sourceUnchanged,
}) {
  final path = source['path'];
  final ranges = (contract['pages'] as List? ?? const [])
      .whereType<Map>()
      .where((row) => row['path'] == path)
      .toList();
  final calls = <String, SessionToolCall>{};
  final duplicateCalls = <String>{};
  for (final message in messages.where(
    (row) => row.role == SessionRole.assistant,
  )) {
    for (final call in message.toolCalls) {
      if (calls.containsKey(call.id)) duplicateCalls.add(call.id);
      calls[call.id] = call;
    }
  }
  final tools = <String, SessionMessage>{};
  final duplicateTools = <String>{};
  for (final message in messages.where((row) => row.role == SessionRole.tool)) {
    final id = message.toolCallId;
    if (id == null) continue;
    if (tools.containsKey(id)) duplicateTools.add(id);
    tools[id] = message;
  }
  final requestSequences = <int>{};
  var requestsValid = true;
  for (final request in requests) {
    final sequence = request['sequence'];
    if (sequence is! int || sequence < 1 || !requestSequences.add(sequence)) {
      requestsValid = false;
    }
  }

  final observations = <Map<String, Object?>>[];
  for (final range in ranges) {
    final first = range['first_page'] as int;
    final last = range['last_page'] as int;
    final matching = <Map<String, Object?>>[];
    for (final entry in calls.entries) {
      final id = entry.key;
      final call = entry.value;
      final tool = tools[id];
      if (duplicateCalls.contains(id) ||
          duplicateTools.contains(id) ||
          call.name != 'pdf_read' ||
          tool == null ||
          !messages.any(
            (message) =>
                message.role == SessionRole.assistant &&
                message.seq < tool.seq &&
                message.toolCalls.any(
                  (candidate) => identical(candidate, call),
                ),
          ) ||
          tool.toolName != 'pdf_read' ||
          tool.display.outcome != SessionToolOutcome.ok) {
        continue;
      }
      Object? arguments;
      Object? body;
      try {
        arguments = jsonDecode(call.argumentsJson);
        body = jsonDecode(decodeExternal(tool.text, 'pdf_read'));
      } on FormatException {
        continue;
      }
      final expectedCount = last - first + 1;
      if (arguments is! Map ||
          arguments['path'] != path ||
          (arguments['page'] ?? 1) != first ||
          (arguments['pages'] ?? 1) != expectedCount ||
          (arguments['start_char'] ?? 0) != 0 ||
          body is! Map ||
          body['path'] != path ||
          body['truncated'] != false ||
          body['source'] is! Map ||
          (body['source'] as Map)['file_uuid'] != seed['file_uuid'] ||
          (body['source'] as Map)['revision'] != seed['revision'] ||
          (body['source'] as Map)['sha256'] != source['sha256'] ||
          body['pages'] is! List) {
        continue;
      }
      final pageRows = (body['pages'] as List).whereType<Map>().toList();
      if (pageRows.length != expectedCount ||
          pageRows.indexed.any((item) {
            final expectedPage = first + item.$1;
            final row = item.$2;
            final text = row['text'];
            return row['page'] != expectedPage ||
                text is! String ||
                text.isEmpty ||
                row['status'] != 'complete' ||
                row['start_char'] != 0 ||
                row['page_chars'] is! int ||
                row['end_char'] != row['page_chars'] ||
                text.length != row['page_chars'];
          })) {
        continue;
      }
      final delivered = <int>[];
      for (final request in requests) {
        final payload = request['payload'];
        if (payload is! Map ||
            payload['request_kind'] != 'main' ||
            payload['messages'] is! List) {
          continue;
        }
        final matchingId = (payload['messages'] as List)
            .whereType<Map>()
            .where(
              (message) =>
                  message['role'] == 'tool' && message['tool_call_id'] == id,
            )
            .toList();
        if (matchingId.length == 1 &&
            matchingId.single['content'] == tool.text &&
            request['sequence'] is int &&
            (request['sequence'] as int) > 1) {
          delivered.add(request['sequence'] as int);
        }
      }
      if (!requestsValid || delivered.isEmpty) continue;
      matching.add({
        'tool_call_id': id,
        'first_page': first,
        'last_page': last,
        'source_file_uuid': (body['source'] as Map)['file_uuid'],
        'source_revision': (body['source'] as Map)['revision'],
        'source_sha256': (body['source'] as Map)['sha256'],
        'tool_arguments_sha256': sha256
            .convert(utf8.encode(call.argumentsJson))
            .toString(),
        'tool_body_sha256': sha256.convert(utf8.encode(tool.text)).toString(),
        'page_text_sha256': [
          for (final row in pageRows)
            sha256.convert(utf8.encode(row['text'] as String)).toString(),
        ],
        'next_main_request_sequence': delivered.reduce((a, b) => a < b ? a : b),
      });
    }
    observations.addAll(matching);
  }
  final observedRanges = observations
      .map((row) => (row['first_page'], row['last_page']))
      .toSet();
  final complete =
      ranges.isNotEmpty &&
      ranges.every(
        (row) => observedRanges.contains((row['first_page'], row['last_page'])),
      );
  return {
    'oracle': 'required_local_source',
    'path': path,
    'required_tool': 'pdf_read',
    'passed': sourceUnchanged && complete,
    'seed_identity_unchanged': sourceUnchanged,
    'observed_successful_read': complete,
    'observed_page_ranges': observations,
    'selected_text_layer_only': true,
    'ocr_claimed': false,
    'layout_parity_claimed': false,
    'whole_question_claimed': false,
  };
}
