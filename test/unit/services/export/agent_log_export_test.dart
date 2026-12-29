// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/domain/agent_email_draft.dart';
import 'package:unboundchat/features/agent/domain/agent_email_draft_provider_action.dart';
import 'package:unboundchat/services/export/agent_log_export.dart';
import 'package:unboundchat/services/export/agent_log_export_reconstruct.dart';

Map<String, Object?> fixture() => {
  'chatId': 'chat-opaque',
  'appVersion': '1.0.0',
  'exportedAt': '2026-01-01T09:14:00.000Z',
  'runs': [
    {
      'id': 'run-1',
      'start': '2026-01-01T09:00:00.000Z',
      'end': '2026-01-01T09:14:00.000Z',
      'model': 'example/model',
      'stopReason': 'cancelled',
      'records': [
        {
          'v': 1,
          'runId': 'run-1',
          'seq': 1,
          'at': '2026-01-01T09:00:01.000Z',
          'elapsedMs': 1000,
          'kind': 'toolResult',
          'name': 'vision_analyze_file',
          'callId': 'vision-1',
          'status': 'error',
          'faultCode': 'arguments_invalid',
          'errorMessage': 'image argument is required',
          'errorOrigin': 'vision.arguments',
          'durationMs': 10,
        },
      ],
    },
  ],
};

Map<String, String> unpack(List<int> bytes) => {
  for (final file in ZipDecoder().decodeBytes(bytes).files)
    file.name: utf8.decode(file.content as List<int>),
};

void main() {
  engineCases();
  test('trace ZIP has manifest, JSONL and every failure in its report', () {
    final files = unpack(buildAgentLogZip(fixture()));
    expect(files.keys, ['manifest.json', 'trace.jsonl', 'report.md']);
    final manifest = jsonDecode(files['manifest.json']!) as Map;
    expect(manifest['runs'][0]['source'], 'trace');
    expect(files['trace.jsonl'], contains('arguments_invalid'));
    expect(files['report.md'], contains('image argument is required'));
    expect(files['report.md'], contains('vision.arguments'));
    expect(files['report.md'], contains('no answer — cancelled'));
  });
}

Map<String, Object?> cancelledRun() {
  final input = fixture();
  final run = (input['runs'] as List).single as Map<String, Object?>;
  final records = run['records'] as List;
  void add(
    int seq,
    int elapsed,
    String kind, {
    String? name,
    String? call,
    String? parentCall,
    String? status,
    int? duration,
    String? code,
    String? cause,
    String? origin,
    Map<String, Object?> data = const {},
  }) {
    records.add({
      'v': 1,
      'runId': 'run-1',
      'seq': seq,
      'at': DateTime.utc(
        2026,
        1,
        1,
        9,
      ).add(Duration(milliseconds: elapsed)).toIso8601String(),
      'elapsedMs': elapsed,
      'kind': kind,
      'name': ?name,
      'callId': ?call,
      'parentCallId': ?parentCall,
      'status': ?status,
      'durationMs': ?duration,
      'faultCode': ?code,
      'errorMessage': ?cause,
      'errorOrigin': ?origin,
      if (data.isNotEmpty) 'data': data,
    });
  }

  add(
    2,
    3000,
    'toolResult',
    name: 'ocr',
    call: 'ocr-1',
    status: 'ok',
    duration: 1500,
  );
  add(
    3,
    4000,
    'toolCall',
    name: 'execute_code',
    call: 'code-1',
    data: {
      'arguments': {'code': 'read_file("notes.txt")'},
    },
  );
  add(
    4,
    5000,
    'toolResult',
    name: 'read_file',
    call: 'read-1',
    parentCall: 'code-1',
    status: 'ok',
    duration: 500,
  );
  add(
    5,
    6000,
    'toolResult',
    name: 'execute_code',
    call: 'code-1',
    status: 'ok',
    duration: 2000,
  );
  add(
    6,
    11000,
    'toolResult',
    name: 'web_extract',
    call: 'web-1',
    status: 'timeout',
    duration: 5000,
    code: 'timeout',
    cause: 'reader deadline reached',
    origin: 'web.fetch',
  );
  add(
    7,
    16000,
    'toolResult',
    name: 'web_extract',
    call: 'web-2',
    status: 'timeout',
    duration: 5000,
    code: 'timeout',
    cause: 'second reader deadline reached',
    origin: 'web.fetch',
  );
  add(
    8,
    136000,
    'modelResult',
    name: 'example/model',
    status: 'ok',
    duration: 120000,
    data: {
      'inputTokens': 100000,
      'outputTokens': 100,
      'finishReason': 'tool_calls',
    },
  );
  add(9, 137000, 'userWait', data: {'waitKind': 'approval', 'phase': 'start'});
  add(
    10,
    840000,
    'budget',
    data: {'action': 'stop', 'reason': 'user cancelled'},
  );
  add(
    11,
    840000,
    'runEnded',
    status: 'cancelled',
    data: {'stopReason': 'cancelled', 'steps': 9, 'toolCalls': 8},
  );
  return input;
}

void engineCases() {
  test('historical numeric codes and structured causes keep trace types', () {
    final input = fixture();
    final run = (input['runs'] as List).single as Map;
    run['records'] = [];
    run['messages'] = [
      {
        'role': 'tool',
        'name': 'web_extract',
        'callId': 'legacy-web',
        'at': run['start'],
        'content': jsonEncode([
          {
            'type': 'text',
            'text': jsonEncode({
              'status': 'failed',
              'code': 429,
              'cause': {'reason': 'rate_limit'},
            }),
          },
        ]),
      },
    ];
    final result = unpack(buildAgentLogZip(input))['trace.jsonl']!
        .trim()
        .split('\n')
        .map((l) => jsonDecode(l) as Map)
        .singleWhere((r) => r['kind'] == 'toolResult');
    expect(result['faultCode'], '429');
    expect(result['errorMessage'], isA<String>());
    expect(result['errorMessage'], contains('rate_limit'));
  });

  test('manifest uses trace timing and model', () {
    final input = fixture();
    final run = (input['runs'] as List).single as Map;
    run['start'] = '2026-01-01T08:00:00.000Z';
    final record = (run['records'] as List).single as Map;
    record['kind'] = 'modelRequest';
    record['name'] = 'actual-model';
    record['data'] = {'model': 'actual-model'};
    for (final field in [
      'status',
      'faultCode',
      'errorMessage',
      'errorOrigin',
      'durationMs',
    ]) {
      record.remove(field);
    }
    final files = unpack(buildAgentLogZip(input));
    final manifest = jsonDecode(files['manifest.json']!) as Map;
    expect(manifest['runs'][0]['start'], '2026-01-01T09:00:00.000Z');
    expect(manifest['runs'][0]['model'], 'actual-model');
    expect(files['report.md'], contains('Duration: 14:00'));
  });

  test('legacy tool steps work without a session transcript', () {
    final input = fixture();
    final run = (input['runs'] as List).single as Map;
    run['records'] = [];
    run['steps'] = [
      {
        'id': 101,
        'index': 1,
        'name': 'web_extract',
        'capability': 'web_extract',
        'status': 'failed',
        'error': 'reader refused',
        'start': run['start'],
        'input': '{"url":"https://example.org"}',
        'output': '{"error":"no route"}',
      },
    ];
    final files = unpack(buildAgentLogZip(input));
    expect(
      files['report.md'],
      contains('Steps: 1; tool calls: 1; failures: 1'),
    );
    expect(files['trace.jsonl'], contains('"kind":"toolResult"'));
    expect(files['report.md'], contains('reader refused'));
    expect(files['trace.jsonl'], contains('example.org'));
  });

  test('trace exports complement saved run error and metadata', () {
    final input = fixture();
    final run = (input['runs'] as List).single as Map;
    run['status'] = 'failed';
    run['stopReason'] = 'failed';
    run['error'] = 'final provider refused';
    run['metadata'] = '{"statusReason":"provider_refused"}';
    final files = unpack(buildAgentLogZip(input));
    expect(files['manifest.json'], contains('final provider refused'));
    expect(files['manifest.json'], contains('statusReason'));
    expect(
      files['report.md'],
      contains('saved run row — unknown: final provider refused'),
    );
  });

  test('full ASCII results keep a visible truncation marker at 64 KiB', () {
    final input = fixture()..['includeFullContent'] = true;
    final row =
        (((input['runs'] as List).single as Map)['records'] as List).single
            as Map;
    row['data'] = {'result': List.filled(10000, 'page text ').join()};
    final exported =
        jsonDecode(unpack(buildAgentLogZip(input))['trace.jsonl']!.trim())
            as Map;
    expect(exported['data']['result'], contains('truncated'));
    expect(
      utf8.encode(exported['data']['result'] as String).length,
      lessThanOrEqualTo(65536),
    );
  });

  test('redacted identifiers stay distinct and child links stay usable', () {
    final input = fixture();
    final run = (input['runs'] as List).single as Map;
    final first = (run['records'] as List).single as Map;
    first['callId'] = 'call_AbCdEfGhIjKlMnOpQrStUvWxYz0123456789-one';
    first['data'] = {'childRunId': '00000000-0000-4000-8000-000000000001'};
    run['records'] = [
      first,
      {
        ...first,
        'seq': 2,
        'callId': 'call_AbCdEfGhIjKlMnOpQrStUvWxYz0123456789-two',
      },
    ];
    final rows = unpack(buildAgentLogZip(input))['trace.jsonl']!
        .trim()
        .split('\n')
        .map((line) => jsonDecode(line) as Map)
        .toList();
    expect(rows[0]['callId'], isNot(rows[1]['callId']));
    expect(
      rows[0]['data']['childRunId'],
      '00000000-0000-4000-8000-000000000001',
    );
  });

  test('trace strings keep their schema when they contain JSON', () {
    final input = fixture();
    final record =
        (((input['runs'] as List).single as Map)['records'] as List).single
            as Map;
    record['errorMessage'] =
        '{"code":"provider_error","detail":"missing image"}';
    final files = unpack(buildAgentLogZip(input));
    final row = jsonDecode(files['trace.jsonl']!.trim()) as Map;
    expect(row['errorMessage'], isA<String>());
    expect(row['errorMessage'], contains('missing image'));
  });

  test(
    'old active snapshots have no invented end; failed runs keep their status',
    () {
      final input = fixture();
      final run = (input['runs'] as List).single as Map;
      run['records'] = [];
      run['status'] = 'running';
      run['stopReason'] = 'running';
      run['messages'] = [
        {
          'at': run['start'],
          'role': 'assistant',
          'content': '[]',
          'toolCalls': '[{"id":"active-call","name":"ocr","arguments":"{}"}]',
        },
      ];
      run.remove('end');
      final active = unpack(buildAgentLogZip(input));
      expect(active['trace.jsonl'], isNot(contains('"kind":"runEnded"')));
      expect(active['report.md'], contains('in progress (snapshot)'));
      expect(active['report.md'], contains('tool calls: 1'));
      run['status'] = 'failed';
      run['stopReason'] = 'failed';
      run['error'] = 'provider refused';
      final failed = unpack(buildAgentLogZip(input));
      final end = failed['trace.jsonl']!
          .trim()
          .split('\n')
          .map((line) => jsonDecode(line) as Map)
          .last;
      expect(end['kind'], 'runEnded');
      expect(end['status'], 'error');
      expect(failed['report.md'], contains('provider refused'));
    },
  );

  test(
    'a cancelled run keeps all faults, nested calls, tokens and its late stop',
    () {
      final report = unpack(buildAgentLogZip(cancelledRun()))['report.md']!;
      expect(
        report,
        File(
          'test/unit/services/export/fixtures/cancelled_run_report.md',
        ).readAsStringSync(),
      );
      expect(report, contains('+00:03  ocr  ✓ 1.5s'));
      expect(report, contains('+00:05  ↳ read_file  ✓ 0.5s'));
      expect(report, contains('input 100000 / output 100 tokens'));
      expect(report, contains('approval start'));
      expect(report, contains('stop user cancelled'));
      expect(report, contains('Duration: 14:00'));
      final failures = report.split('What went wrong').last;
      for (final call in ['vision-1', 'web-1', 'web-2']) {
        expect(failures, contains('call $call'));
      }
      expect(
        failures,
        contains('second reader deadline reached (effect unknown)'),
      );
    },
  );

  test('saved web extraction failures use only the known error taxonomy', () {
    for (final token in [
      'navigation_timeout',
      'captcha_required',
      'https://private-canary.example/secret',
    ]) {
      final records = reconstructAgentLog({
        'id': 'saved-run',
        'start': '2026-01-01T09:00:00Z',
        'steps': [
          {
            'index': 1,
            'name': 'v2_web_extract_url',
            'capability': 'v2_web_extract_url',
            'status': 'failed',
            'output': jsonEncode({
              'safeResultFields': {'error_type': token},
            }),
          },
        ],
      });
      final fault = records.singleWhere(
        (r) => r['kind'] == 'toolResult',
      )['faultCode'];
      expect(
        fault,
        token == 'navigation_timeout'
            ? 'network'
            : token == 'captcha_required'
            ? 'captcha_required'
            : 'unknown',
      );
    }
  });

  test('old runs reconstruct calls, results, reasoning and saved step errors', () {
    final input = fixture();
    final run = (input['runs'] as List).single as Map;
    run['records'] = [];
    run.remove('model');
    run['metadata'] = '{"modelId":"legacy-model","statusReason":"cancelled"}';
    run['messages'] = [
      {
        'at': run['start'],
        'role': 'assistant',
        'content': '[{"type":"text","text":"checking"}]',
        'reasoning': 'look at the picture',
        'toolCalls':
            '[{"id":"ocr-old","name":"ocr","arguments":"{\\"path\\":\\"image.png\\"}"}]',
      },
      {
        'at': run['start'],
        'role': 'tool',
        'callId': 'ocr-old',
        'name': 'ocr',
        'content': '[{"type":"text","text":"found aircraft"}]',
        'display':
            '{"outcome":"ok","rpcCalls":[{"tool":"read_file","outcome":"unknown","durationMs":500}]}',
      },
      {
        'at': run['end'],
        'role': 'assistant',
        'content': '[{"type":"text","text":"It is an aircraft."}]',
      },
    ];
    run['steps'] = [
      {
        'index': 1,
        'name': 'web_extract',
        'status': 'failed',
        'error': 'host refused',
        'start': run['start'],
      },
    ];
    final files = unpack(buildAgentLogZip(input));
    expect(
      files['report.md'],
      contains('reconstructed (partial: no model attempts or timings)'),
    );
    expect(files['report.md'], contains('legacy-model'));
    expect(files['report.md'], contains('host refused'));
    expect(files['report.md'], contains('It is an aircraft.'));
    expect(files['report.md'], contains('↳ read_file'));
    expect(files['report.md'], contains('saved nested tool receipt'));
    expect(files['trace.jsonl'], contains('look at the picture'));
    expect(files['trace.jsonl'], contains('"source":"reconstructed"'));
    expect(files['trace.jsonl'], isNot(contains('modelRequest')));
  });

  test('mixed chat nests children directly after parent in the report', () {
    final input = fixture();
    final root = (input['runs'] as List).single as Map;
    input['runs'] = [
      {
        'id': 'other',
        'start': '2026-01-01T09:01:00Z',
        'records': [],
        'stopReason': 'completed',
      },
      {
        'id': 'child',
        'parentRunId': 'run-1',
        'start': '2026-01-01T09:02:00Z',
        'records': [],
        'stopReason': 'completed',
      },
      root,
    ];
    final files = unpack(buildAgentLogZip(input));
    final report = files['report.md']!;
    expect(
      report.indexOf('### Run child'),
      greaterThan(report.indexOf('## Run run-1')),
    );
    expect(
      report.indexOf('### Run child'),
      lessThan(report.indexOf('## Run other')),
    );
    final manifest = jsonDecode(files['manifest.json']!) as Map;
    expect((manifest['runs'] as List).map((r) => r['source']), [
      'trace',
      'reconstructed',
      'reconstructed',
    ]);
  });

  test('credentials are removed from all members in both content modes', () {
    for (final full in [false, true]) {
      final input = fixture()..['includeFullContent'] = full;
      final run = (input['runs'] as List).single as Map;
      const key = 'sk-fakeSecretApiKey123456789';
      run['answer'] = 'Cookie: session=private-cookie\nkey $key';
      run['model'] = key;
      final record = (run['records'] as List).single as Map;
      record['errorMessage'] =
          'Authorization: Bearer $key\nCookie: private-cookie';
      record['data'] = {
        'arguments':
            '{"api_key":"$key","cookie":"private-cookie","nested":{"password":"private-password"},"auth":{"username":"private-user","pass":"private-pass"},"pwd":"private-pin"}',
        'result': {
          'headers': {'set-cookie': 'private-cookie'},
          'body': 'Bearer $key',
          'connection':
              'https://private-user:private-pass@127.0.0.1/a?sig=private-signature',
        },
      };
      input['spills'] = [
        {'content': 'Cookie: private-cookie\n$key'},
      ];
      final files = unpack(buildAgentLogZip(input));
      for (final text in files.values) {
        expect(text, isNot(contains(key)));
        expect(text, isNot(contains('private-cookie')));
        expect(text, isNot(contains('private-password')));
        expect(text, isNot(contains('private-user')));
        expect(text, isNot(contains('private-pass')));
        expect(text, isNot(contains('private-pin')));
        expect(text, isNot(contains('private-signature')));
      }
      expect(files['trace.jsonl'], contains('[REDACTED]'));
    }
  });

  test('email match hashes are removed from every member', () {
    final keys = agentEmailMatchKeys(
      const AgentEmailDraft(
        to: ['ann@example.test'],
        bcc: ['hidden@example.test'],
        subject: 'Monthly report',
        body: 'Here is the report.',
        status: AgentEmailDraftStatus.ready,
      ),
    );
    expect(keys, hasLength(3));
    final metadata = {
      'statusReason': 'completed',
      'drafts': [
        {'actionType': 'email_send', 'context': keys},
      ],
      'nested': jsonEncode({'context': keys}),
    };
    for (final full in [false, true]) {
      for (final stored in [metadata, jsonEncode(metadata)]) {
        for (final reconstructed in [false, true]) {
          final input = fixture()..['includeFullContent'] = full;
          final run = (input['runs'] as List).single as Map;
          run['metadata'] = stored;
          if (reconstructed) run['records'] = [];
          final files = unpack(buildAgentLogZip(input));
          for (final text in files.values) {
            for (final hash in keys.values) {
              expect(text, isNot(contains(hash)));
            }
          }
          final manifest = jsonDecode(files['manifest.json']!) as Map;
          final exported = [
            manifest['runs'][0]['metadata'],
            if (reconstructed)
              (jsonDecode(files['trace.jsonl']!.split('\n').first)
                  as Map)['data']['metadata'],
          ];
          for (final value in exported) {
            expect(value['drafts'][0]['context'], {
              for (final key in keys.keys) key: '[REDACTED]',
            });
          }
        }
      }
    }
  });

  test(
    'content limits apply to whole arguments and results, full adds spills',
    () {
      final input = fixture();
      final record =
          (((input['runs'] as List).single as Map)['records'] as List).single
              as Map;
      final bulk = List.filled(3000, 'page text 中文 ').join();
      record['data'] = {
        'arguments': {'a': bulk, 'b': bulk},
        'result': bulk,
      };
      input['spills'] = [
        {
          'path': '/chat/.tool_results/test.txt',
          'content': Uint8List.fromList(utf8.encode(bulk)),
        },
      ];
      final compact = unpack(buildAgentLogZip(input));
      final compactRow = jsonDecode(compact['trace.jsonl']!.trim()) as Map;
      for (final key in ['arguments', 'result']) {
        expect(
          utf8.encode(compactRow['data'][key] as String).length,
          lessThanOrEqualTo(2048),
        );
      }
      expect(compact.length, 3);
      expect(compact['trace.jsonl'], contains('truncated'));
      input['includeFullContent'] = true;
      final full = unpack(buildAgentLogZip(input));
      expect(
        full['trace.jsonl']!.length,
        greaterThan(compact['trace.jsonl']!.length),
      );
      expect(full.keys, contains('tool_results/1.txt'));
      expect(
        utf8.encode(full['tool_results/1.txt']!).length,
        lessThanOrEqualTo(65536),
      );
    },
  );

  test('image, audio, PDF and raw byte payloads are omitted', () {
    final input = fixture()..['includeFullContent'] = true;
    input['spills'] = [
      {'content': Uint8List.fromList(utf8.encode('%PDF-1.7 private-spill'))},
      {
        'content': Uint8List.fromList(
          utf8.encode(
            jsonEncode({
              'mime': 'audio/pcm',
              'data': 'private-spill-pcm',
              'text': 'transcript',
            }),
          ),
        ),
      },
    ];
    final row =
        (((input['runs'] as List).single as Map)['records'] as List).single
            as Map;
    row['data'] = {
      'result': [
        {'type': 'image', 'data': 'private-image', 'caption': 'Aircraft tail'},
        {'mime': 'audio/wav', 'data': 'private-audio'},
        {
          'mimeType': 'application/pdf',
          'data': 'private-pdf',
          'text': 'Readable page text',
        },
        {'type': 'attachment', 'mime': 'audio/pcm', 'data': 'private-pcm'},
        {
          'bytes': [12, 34, 56],
          'base64': 'private-encoded',
        },
        {'text': 'data:image/png;base64,abcd'},
      ],
    };
    final files = unpack(buildAgentLogZip(input));
    expect(files['tool_results/1.txt'], '[binary omitted]');
    expect(files['tool_results/2.txt'], isNot(contains('private-spill-pcm')));
    expect(files['tool_results/2.txt'], contains('transcript'));
    final text = files.values.join();
    for (final secret in [
      'private-image',
      'private-audio',
      'private-pdf',
      'private-pcm',
      'private-encoded',
      'base64,abcd',
    ]) {
      expect(text, isNot(contains(secret)));
    }
    expect(text, contains('binary omitted'));
    expect(text, contains('Aircraft tail'));
    expect(text, contains('Readable page text'));
  });

  test('record ordering and ZIP bytes are deterministic', () {
    final input = cancelledRun();
    final first = buildAgentLogZip(input);
    final run = (input['runs'] as List).single as Map;
    run['records'] = (run['records'] as List).reversed.toList();
    final second = buildAgentLogZip(input);
    expect(second, first);
    final lines = unpack(first)['trace.jsonl']!
        .trim()
        .split('\n')
        .map((l) => (jsonDecode(l) as Map)['seq'])
        .toList();
    expect(lines, List.generate(11, (i) => i + 1));
  });
}
