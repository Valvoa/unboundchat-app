// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/domain/runtime/session_message.dart';

import '../../../../../helpers/research_evaluation/evaluation_pdf_source_witness.dart';
import '../../../../../helpers/research_evaluation/evaluation_task.dart';

void main() {
  final bytes = utf8.encode('%PDF-1.4 controlled text-layer fixture');
  final digest = sha256.convert(bytes).toString();
  const path = '/chat/paper.pdf';

  Map<String, Object?> task() => {
    'version': 1,
    'id': 'pdf-witness',
    'question': 'Read the selected text-layer page.',
    'seed_files': [
      {
        'path': path,
        'sha256': digest,
        'mime_type': 'application/pdf',
        'content_base64': base64Encode(bytes),
      },
    ],
    'oracles': {
      'artifacts': const [],
      'required_local_sources': [
        {'path': path, 'sha256': digest, 'required_tool': 'pdf_read'},
      ],
    },
    'qualification': <String, Object?>{
      'local_source_contract': fixedTerminalPdfWitnessContract,
      'fixed_terminal_pdf_witness': {
        'contract_version': fixedTerminalPdfWitnessContract,
        'executable_path': '/usr/bin/pdftotext',
        'executable_sha256': List.filled(64, 'e').join(),
        'pages': [
          {
            'path': path,
            'source_sha256': digest,
            'first_page': 20,
            'last_page': 20,
          },
        ],
      },
    },
  };

  Map<String, Object?> body({
    String uuid = 'source-uuid',
    bool truncated = false,
    int page = 20,
    int startChar = 0,
    int endChar = 9,
    int pageChars = 9,
    String text = 'page text',
    String status = 'complete',
  }) => {
    'path': path,
    'source': {'file_uuid': uuid, 'revision': 3, 'sha256': digest},
    'pages': [
      {
        'page': page,
        'text': text,
        'start_char': startChar,
        'end_char': endChar,
        'page_chars': pageChars,
        'status': status,
      },
    ],
    'truncated': truncated,
  };

  SessionMessage assistant({String id = 'pdf-1', int seq = 1}) =>
      SessionMessage(
        id: seq,
        sessionId: 1,
        seq: seq,
        role: SessionRole.assistant,
        kind: SessionMessageKind.normal,
        content: const [],
        toolCalls: [
          SessionToolCall(
            id: id,
            name: 'pdf_read',
            argumentsJson: jsonEncode({
              'path': path,
              'page': 20,
              'pages': 1,
              'start_char': 0,
              'max_chars': 24000,
            }),
          ),
        ],
        active: true,
        createdAt: DateTime.utc(2026),
      );

  SessionMessage tool(
    Map<String, Object?> value, {
    String id = 'pdf-1',
    int seq = 2,
  }) => SessionMessage(
    id: seq,
    sessionId: 1,
    seq: seq,
    role: SessionRole.tool,
    kind: SessionMessageKind.normal,
    content: [SessionTextPart(jsonEncode(value))],
    toolCallId: id,
    toolName: 'pdf_read',
    display: const SessionDisplayMetadata(outcome: SessionToolOutcome.ok),
    active: true,
    createdAt: DateTime.utc(2026),
  );

  List<Map<String, Object?>> requests(SessionMessage result) => [
    {
      'sequence': 1,
      'payload': {'request_kind': 'main', 'messages': const []},
    },
    {
      'sequence': 2,
      'payload': {
        'request_kind': 'main',
        'messages': [
          {
            'role': 'tool',
            'tool_call_id': result.toolCallId,
            'content': result.text,
          },
        ],
      },
    },
  ];

  Map<String, Object?> proof({
    Map<String, Object?>? resultBody,
    List<SessionMessage>? messages,
    List<Map<String, Object?>>? modelRequests,
    bool unchanged = true,
    Map<String, Object?>? selectedTask,
  }) {
    final manifest = selectedTask ?? task();
    final result = tool(resultBody ?? body());
    return evaluateFixedTerminalPdfEvidence(
      source: {'path': path, 'sha256': digest, 'required_tool': 'pdf_read'},
      seed: {'file_uuid': 'source-uuid', 'revision': 3, 'bytes': bytes.length},
      messages: messages ?? [assistant(), result],
      requests: modelRequests ?? requests(result),
      decodeExternal: (text, _) => text,
      contract:
          ((manifest['qualification'] as Map)['fixed_terminal_pdf_witness']
                  as Map)
              .cast<String, Object?>(),
      sourceUnchanged: unchanged,
    );
  }

  test('private PDF contract is admitted without changing legacy tasks', () {
    expect(() => EvaluationTask.fromJson(task()), returnsNormally);
    expect(validateFixedTerminalPdfWitnessTask(task())['pages'], hasLength(1));
    final legacy = <String, Object?>{
      'version': 1,
      'id': 'legacy',
      'question': 'Legacy task.',
    };
    expect(validateFixedTerminalPdfWitnessTask(legacy), isEmpty);
    expect(legacy.containsKey('qualification'), false);

    final malformedUnselected = task();
    final malformedQualification = malformedUnselected['qualification'] as Map;
    malformedQualification.remove('local_source_contract');
    malformedQualification['fixed_terminal_pdf_witness'] = null;
    expect(
      () => validateFixedTerminalPdfWitnessTask(malformedUnselected),
      throwsFormatException,
    );
    expect(
      () => EvaluationTask.fromJson(malformedUnselected),
      throwsFormatException,
    );
  });

  test('private PDF contract rejects shell-unsafe paths before execution', () {
    for (final unsafe in [
      '/chat/paper.pdf;id',
      r'/chat/$(id).pdf',
      '/chat/`id`.pdf',
      '/chat/"paper".pdf',
      "/chat/'paper'.pdf",
      '/chat/paper name.pdf',
      '/chat/paper\tname.pdf',
      '/chat/paper\nname.pdf',
    ]) {
      final changed = task();
      final contract =
          (changed['qualification'] as Map)['fixed_terminal_pdf_witness']
              as Map;
      ((contract['pages'] as List).single as Map)['path'] = unsafe;
      expect(
        () => EvaluationTask.fromJson(changed),
        throwsFormatException,
        reason: unsafe,
      );
    }
  });

  test('private PDF contract must exactly bind PDF oracle and seed', () {
    final noPages = task();
    (((noPages['qualification'] as Map)['fixed_terminal_pdf_witness']
                as Map)['pages']
            as List)
        .clear();
    expect(() => EvaluationTask.fromJson(noPages), throwsFormatException);

    final wrongTool = task();
    ((((wrongTool['oracles'] as Map)['required_local_sources'] as List).single
            as Map))['required_tool'] =
        'read_file';
    expect(() => EvaluationTask.fromJson(wrongTool), throwsFormatException);

    final wrongHash = task();
    final page =
        ((((wrongHash['qualification'] as Map)['fixed_terminal_pdf_witness']
                        as Map)['pages']
                    as List)
                .single
            as Map);
    page['source_sha256'] = List.filled(64, '0').join();
    expect(() => EvaluationTask.fromJson(wrongHash), throwsFormatException);

    final wrongMime = task();
    (((wrongMime['seed_files'] as List).single as Map))['mime_type'] =
        'text/plain';
    expect(() => EvaluationTask.fromJson(wrongMime), throwsFormatException);
  });

  test('complete page and exact tool body published to later MAIN pass', () {
    final result = proof();
    expect(result['passed'], true);
    expect(result['selected_text_layer_only'], true);
    expect(result['ocr_claimed'], false);
    expect(
      (result['observed_page_ranges'] as List).single,
      containsPair('next_main_request_sequence', 2),
    );
  });

  test('complete text uses native UTF16 page length and must be nonempty', () {
    expect(
      proof(
        resultBody: body(text: 'short', pageChars: 9, endChar: 9),
      )['passed'],
      false,
    );
    expect(
      proof(resultBody: body(text: '', pageChars: 0, endChar: 0))['passed'],
      false,
    );
    expect(
      proof(resultBody: body(text: '😀Z', pageChars: 3, endChar: 3))['passed'],
      true,
    );
  });

  test('honest repeated complete page reads with unique IDs pass', () {
    final first = tool(body(), id: 'pdf-1', seq: 2);
    final second = tool(body(), id: 'pdf-2', seq: 4);
    final modelRequests = <Map<String, Object?>>[
      {
        'sequence': 1,
        'payload': {'request_kind': 'main', 'messages': const []},
      },
      {
        'sequence': 5,
        'payload': {
          'request_kind': 'main',
          'messages': [
            {
              'role': 'tool',
              'tool_call_id': first.toolCallId,
              'content': first.text,
            },
            {
              'role': 'tool',
              'tool_call_id': second.toolCallId,
              'content': second.text,
            },
          ],
        },
      },
    ];
    final result = proof(
      messages: [
        assistant(id: 'pdf-1', seq: 1),
        first,
        assistant(id: 'pdf-2', seq: 3),
        second,
      ],
      modelRequests: modelRequests,
    );
    expect(result['passed'], true);
    expect(result['observed_page_ranges'], hasLength(2));
  });

  test('missing page truncation foreign identity and mutation fail', () {
    for (final candidate in [
      body(page: 21),
      body(truncated: true),
      body(startChar: 1),
      body(endChar: 4),
      body(status: 'partial'),
      body(uuid: 'foreign-uuid'),
    ]) {
      expect(proof(resultBody: candidate)['passed'], false);
    }
    expect(proof(unchanged: false)['passed'], false);
  });

  test('duplicate call/result IDs and missing next MAIN fail', () {
    final result = tool(body());
    expect(
      proof(messages: [assistant(), assistant(seq: 3), result])['passed'],
      false,
    );
    expect(
      proof(messages: [assistant(), result, tool(body(), seq: 4)])['passed'],
      false,
    );
    expect(proof(modelRequests: const [])['passed'], false);
    final forged = requests(result);
    final forgedMessage =
        (((forged.last['payload'] as Map)['messages'] as List).single as Map);
    forgedMessage['content'] = '${result.text} cropped';
    expect(proof(modelRequests: forged)['passed'], false);
  });
}
