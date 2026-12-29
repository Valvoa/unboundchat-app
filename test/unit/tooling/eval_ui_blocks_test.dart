// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block_registry.g.dart';

import '../../../tool/eval_ui_blocks.dart';
import '../../../tool/eval_ui_blocks/analyzer.dart';
import '../../../tool/eval_ui_blocks/client.dart';
import '../../../tool/eval_ui_blocks/report.dart';

void main() {
  const prompt = EvalPrompt(
    id: 'recipe',
    text: 'Make eggs.',
    expect: ['recipe'],
    lang: 'en',
  );
  const recipe =
      '{"type":"recipe","title":"Eggs","servings":1,"ingredients":'
      '[{"qty":1,"name":"egg"}],"steps":["Cook."]}';

  test('valid ui uses the native parser and counts prose', () {
    final result = analyzeResponse(
      'Cook one egg.\n```ui\n$recipe\n```',
      prompt,
    );
    expect(result['validByType'], {'recipe': 1});
    expect(result['invalidByReason'], isEmpty);
    expect(result['prose'], true);
    expect(result['underUse'], false);
    expect(result['wrongType'], false);
  });

  test('alias fence supplies missing type', () {
    final alias = recipe.replaceFirst('"type":"recipe",', '');
    final result = analyzeResponse('```recipe\n$alias\n```', prompt);
    expect(result['validByType'], {'recipe': 1});
    expect(result['aliasBlocks'], 1);
    expect(result['prose'], false);
  });

  test('invalid JSON is grouped by the native reason', () {
    final result = analyzeResponse('```ui\n{broken\n```', prompt);
    expect(result['invalidByReason'], {'malformedJson': 1});
    expect(result['underUse'], true);
  });

  test('json fences are attempts but never rendered blocks or prose', () {
    final result = analyzeResponse('```json\n$recipe\n```', prompt);
    expect(result['jsonFenceBlocks'], 1);
    expect(result['validByType'], isEmpty);
    expect(result['prose'], false);
    expect(result['underUse'], true);
  });

  test('plain reply is under-use only when a block was expected', () {
    expect(analyzeResponse('Cook one egg.', prompt)['underUse'], true);
    const plain = EvalPrompt(id: 'plain', text: 'Hi', expect: [], lang: 'en');
    final result = analyzeResponse('Hello there.', plain);
    expect(result['underUse'], false);
    expect(result['overUse'], false);
    expect(analyzeResponse('```ui\n$recipe\n```', plain)['overUse'], true);
  });

  test('unclosed fences and wrong types remain visible', () {
    expect(analyzeResponse('```ui\n$recipe', prompt)['unclosedFences'], 1);
    final wrong = analyzeResponse(
      '```ui\n'
      '{"type":"facts","items":[{"label":"Egg","value":"One"}]}\n```',
      prompt,
    );
    expect(wrong['wrongType'], true);
  });

  test('ordinary fences shield nested blocks and hide code from prose', () {
    final result = analyzeResponse(
      '````markdown\n```ui\n$recipe\n```\n````',
      prompt,
    );
    expect(result['validByType'], isEmpty);
    expect(result['prose'], false);
    expect(result['unclosedFences'], 0);
    expect(
      analyzeResponse('~~~python\nprint("Hi.")', prompt)['unclosedFences'],
      1,
    );
  });

  test('prose detection handles Russian and ignores titles and lists', () {
    expect(analyzeResponse('Сварите одно яйцо.', prompt)['prose'], true);
    expect(analyzeResponse('- Cook one egg.', prompt)['prose'], true);
    expect(analyzeResponse('# Recipe\n- Egg\n- Salt', prompt)['prose'], false);
    expect(
      analyzeResponse('A simple answer without punctuation', prompt)['prose'],
      true,
    );
  });

  test('prompts cover the registered catalog with half in Russian', () {
    final data =
        (jsonDecode(File('tool/eval_ui_blocks_prompts.json').readAsStringSync())
                as List)
            .cast<Map<String, dynamic>>();
    expect(data, hasLength(26));
    expect(data.where((p) => p['lang'] == 'ru'), hasLength(13));
    expect(data.where((p) => (p['expect'] as List).isEmpty), hasLength(3));
    expect(data.map((p) => p['id']).toSet(), hasLength(data.length));
    final expected = data
        .expand((p) => (p['expect'] as List).cast<String>())
        .toSet();
    expect(expected, registeredTypes);
    expect(
      registeredTypes,
      uiBlockDefinitions.map((entry) => entry.type).toSet(),
    );
    for (final p in data) {
      expect(
        p['text'],
        isA<String>().having((s) => s.isNotEmpty, 'not empty', true),
      );
    }
  });
  Map<String, dynamic> response(String text, {num? cost}) => {
    'choices': [
      <String, dynamic>{
        'message': {'content': text},
      },
    ],
    'usage': {
      'prompt_tokens': 10,
      'completion_tokens': 20,
      'total_tokens': 30,
      'cost': ?cost,
    },
  };

  Future<void> writeReports(
    List<Map<String, dynamic>> records,
    Directory out,
  ) async {
    final report = buildReport(records);
    await File('${out.path}/report.json').writeAsString(jsonEncode(report));
    await File('${out.path}/report.md').writeAsString(markdownReport(report));
  }

  Directory tempOutput() {
    final dir = Directory(
      'test/fixtures/eval_ui_blocks',
    ).createTempSync('.run-');
    addTearDown(() => dir.deleteSync(recursive: true));
    return dir;
  }

  test('guidance matches the native catalog, with optional locale only', () {
    expect(
      systemPrompt(prompt),
      'You are a helpful assistant.\n\n$evaluationGuidance',
    );
    const ru = EvalPrompt(
      id: 'ru',
      text: 'Привет',
      expect: [],
      lang: 'ru',
      locale: 'Ответь по-русски.',
    );
    expect(systemPrompt(ru), endsWith('\n\nОтветь по-русски.'));
    expect(evaluationGuidance, contains('The fence language is always ui'));
  });

  test('prompt and CLI validation reject unsafe or missing inputs', () {
    final source = jsonDecode(
      File('tool/eval_ui_blocks_prompts.json').readAsStringSync(),
    );
    expect(parsePrompts(source), hasLength(26));
    for (final bad in [
      [],
      [prompt.toJson(), prompt.toJson()],
      [
        {
          ...prompt.toJson(),
          'expect': ['not_registered'],
        },
      ],
      [
        {...prompt.toJson(), 'id': '../escape'},
      ],
    ]) {
      expect(() => parsePrompts(bad), throwsFormatException);
    }
    for (final args in [
      <String>[],
      ['--models', 'a/b'],
      ['--out', 'out', '--models', 'a/b', '--concurrency', '4'],
      ['--out', 'out', '--models', 'a/b', '--temperature', 'NaN'],
      ['--out', 'out', '--models', 'a/b', '--repeat', '0'],
      ['--out', 'out', '--models', 'a/b,a/b'],
    ]) {
      expect(() => EvalOptions.parse(args), throwsFormatException);
    }
    final options = EvalOptions.parse(['--out=out', '--dry-run=raw']);
    expect(options.concurrency, 3);
    expect(options.maxTokens, 1800);
    expect(options.temperature, 0.3);
    expect(options.repeat, 1);
  });

  test('retry backoff, usage and key redaction use no network', () async {
    var calls = 0;
    final delays = <int>[];
    final client = EvalClient(
      apiKey: 'fixture-secret',
      send: (body) async {
        calls++;
        if (calls == 1) return const TransportReply(429, '{}', retryAfter: '2');
        if (calls == 2) return const TransportReply(503, '{}');
        return TransportReply(
          200,
          jsonEncode(response('fixture-secret', cost: 0.01)),
        );
      },
      pause: (duration) async {
        delays.add(duration.inSeconds);
      },
    );
    final result = await client.complete({'model': 'fixture/model'});
    expect(result['outcome'], 'ok');
    expect(result['attempts'], hasLength(3));
    expect(delays, [2, 2]);
    expect(jsonEncode(result), isNot(contains('fixture-secret')));
    expect((result['response'] as Map)['usage']['cost'], 0.01);
    expect(retrySeconds('999', 1), 30);
    expect(retrySeconds('bad-date', 3), 4);
    expect(
      retrySeconds(
        'Sun, 18 Oct 2026 12:00:05 GMT',
        1,
        now: DateTime.utc(2026, 10, 18, 12),
      ),
      5,
    );
  });

  test(
    'timeouts are unknown and not retried; HTTP errors stay failed',
    () async {
      var calls = 0;
      final client = EvalClient(
        apiKey: '',
        timeout: const Duration(milliseconds: 5),
        send: (_) {
          calls++;
          return Completer<TransportReply>().future;
        },
      );
      final timedOut = await client.complete({});
      expect(timedOut['outcome'], 'timedOut');
      expect(calls, 1);
      final failed = await EvalClient(
        apiKey: '',
        send: (_) async => const TransportReply(401, '{"error":"bad auth"}'),
      ).complete({});
      expect(failed['outcome'], 'failed');
      expect(failed['httpStatus'], 401);
      var retries = 0;
      final exhausted = await EvalClient(
        apiKey: '',
        send: (_) async {
          retries++;
          return const TransportReply(500, '{}');
        },
        pause: (_) async {},
      ).complete({});
      expect(exhausted['outcome'], 'failed');
      expect(retries, 4);
      final malformed = await EvalClient(
        apiKey: '',
        send: (_) async => const TransportReply(200, 'oops'),
      ).complete({});
      expect(malformed['error'], 'non_json_response');
    },
  );

  test('summary uses honest denominators and unknown costs', () {
    final records = <Map<String, dynamic>>[
      {
        'model': 'fixture/model',
        'prompt': prompt.toJson(),
        'outcome': 'ok',
        'response': response('```ui\n$recipe\n```', cost: 0.01),
        'latencyMs': 1000,
      },
      {
        'model': 'fixture/model',
        'prompt': prompt.toJson(),
        'outcome': 'ok',
        'response': response('No block here.'),
        'latencyMs': 2000,
      },
      {
        'model': 'fixture/model',
        'prompt': prompt.toJson(),
        'outcome': 'timedOut',
        'latencyMs': 120000,
      },
    ];
    final report = buildReport(records);
    final summary = (report['models'] as List).single as Map;
    expect(summary['validPct'], 100);
    expect(summary['underUsePct'], 50);
    expect(summary['overUsePct'], isNull);
    expect(summary['prosePct'], 50);
    expect(summary['successful'], 2);
    expect(summary['timedOut'], 1);
    expect(summary['knownCostUsd'], 0.01);
    expect(summary['costKnownCalls'], 1);
    expect(summary['tokenUsage'], {
      'prompt_tokens': 20,
      'completion_tokens': 40,
      'total_tokens': 60,
    });
    expect(markdownReport(report), contains('underUse: No block here.'));
    final unknown = buildReport([records[1]]);
    expect((unknown['models'] as List).single['knownCostUsd'], isNull);
  });

  test('cut-off transport replies keep reasons and show open fences', () async {
    final reply = response('Cook one egg.\n```ui\n$recipe\n```\n```ui\n{');
    final choice = (reply['choices'] as List).single as Map;
    choice['finish_reason'] = 'length';
    choice['native_finish_reason'] = 'max_tokens';
    final result = await EvalClient(
      apiKey: '',
      send: (_) async => TransportReply(200, jsonEncode(reply)),
    ).complete({});
    final report = buildReport([
      {'model': 'fixture/model', 'prompt': prompt.toJson(), ...result},
    ]);
    final row = (report['responses'] as List).single as Map;
    expect(row['finishReason'], 'length');
    expect(row['nativeFinishReason'], 'max_tokens');
    final model = (report['models'] as List).single as Map;
    expect(model['truncatedPct'], 100);
    expect(model['validPct'], 100); // Closed-block validity stays unchanged.
    expect(model['unclosedFences'], 1);
    final table = markdownReport(report).split('## How scores work').first;
    expect(table, contains('Truncated %'));
    expect(table, contains('Unclosed fences'));
  });

  test('expectations score exact facts on canned transport replies', () async {
    Future<Map<String, dynamic>> score(
      String text, {
      bool checked = true,
    }) async {
      final result = await EvalClient(
        apiKey: '',
        send: (_) async => TransportReply(200, jsonEncode(response(text))),
      ).complete({});
      return buildReport([
        {
          'model': 'fixture/model',
          'prompt': prompt.toJson(),
          if (checked)
            'expectation': {
              'mustContain': ['We will open', 'Ana García', '210'],
              'mustNotContain': ['invented'],
            },
          ...result,
        },
      ]);
    }

    final pass = await score('We will open. Ana García. Total 210.');
    expect(pass['models'].single['accuracyFailPct'], 0);
    final fail = await score('We will open. Total 210. invented');
    expect(fail['models'].single['accuracyFailPct'], 100);
    expect(fail['responses'].single['analysis']['missingExpected'], [
      'Ana García',
    ]);
    expect(fail['responses'].single['analysis']['forbiddenFound'], [
      'invented',
    ]);
    final absent = await score('Unknown.', checked: false);
    expect(absent['models'].single['accuracyFailPct'], isNull);
    final table = markdownReport(fail).split('## How scores work').first;
    expect(table, contains('Accuracy fail %'));
  });

  test('language checks use prose only and expose unknown samples', () async {
    final records = <Map<String, dynamic>>[];
    for (final text in [
      'Here is a generic English menu.',
      'Приготовьте картофель и яйца на сковороде.\n```text\nEnglish only code\n```',
      '```text\nEnglish only code\n```',
      'Au',
    ]) {
      final result = await EvalClient(
        apiKey: '',
        send: (_) async => TransportReply(200, jsonEncode(response(text))),
      ).complete({});
      records.add({
        'model': 'fixture/model',
        'prompt': prompt.toJson(),
        'expectation': {'language': 'ru'},
        ...result,
      });
    }
    final report = buildReport(records);
    final model = report['models'].single;
    expect(model['languageMismatchPct'], 50);
    expect(model['languageCheckedReplies'], 2);
    expect(model['languageUnknownReplies'], 2);
    expect(report['responses'][2]['analysis']['languageMismatch'], isNull);
    expect(markdownReport(report), contains('Language mismatch %'));
  });

  for (final mode in ['direct', 'direct-fewer', 'relay-v3', 'relay-v2']) {
    test('mode $mode sends real guidance and saves its mode', () async {
      final out = tempOutput();
      final prompts = File('${out.path}/prompts.json')
        ..writeAsStringSync(jsonEncode([prompt.toJson()]));
      final status = await runEvaluation(
        [
          '--mode',
          mode,
          '--models',
          'fixture/model',
          '--prompts',
          prompts.path,
          '--out',
          '${out.path}/results',
        ],
        client: EvalClient(
          apiKey: '',
          send: (body) async {
            final system = body['messages'][0]['content'] as String;
            expect(
              system.contains('below 4096 characters'),
              mode.startsWith('relay'),
            );
            expect(
              system.contains('at most one block'),
              mode == 'direct-fewer',
            );
            expect(system.contains('- "news":'), mode != 'relay-v2');
            expect(system, contains('- "recipe":'));
            return TransportReply(200, jsonEncode(response('Cook one egg.')));
          },
        ),
        writeReport: writeReports,
      );
      expect(status, 0);
      final report = jsonDecode(
        File('${out.path}/results/report.json').readAsStringSync(),
      );
      expect(report['mode'], mode);
      expect(report['guidanceChars'], isPositive);
      expect(markdownReport(report), contains('Mode: $mode'));
    });
  }

  test('compare prints every metric delta from finished directories', () async {
    final a = tempOutput();
    final b = tempOutput();
    File('${a.path}/report.json').writeAsStringSync(
      jsonEncode({
        'mode': 'direct',
        'guidanceChars': 100,
        'models': [
          {
            'model': 'fixture/model',
            'validPct': 100,
            'knownCostUsd': 0.1,
            'truncatedPct': 0,
            'tokenUsage': {'prompt_tokens': 20},
            'validByType': {'recipe': 1},
          },
        ],
      }),
    );
    File('${b.path}/report.json').writeAsStringSync(
      jsonEncode({
        'mode': 'direct-fewer',
        'guidanceChars': 80,
        'models': [
          {
            'model': 'fixture/model',
            'validPct': 75,
            'knownCostUsd': 0.10000000000000002,
            'truncatedPct': 25,
            'tokenUsage': {'prompt_tokens': 15},
            'validByType': {'recipe': 2},
            'accuracyFailPct': 10,
          },
          {'model': 'new/model', 'calls': 1},
        ],
      }),
    );
    final output = StringBuffer();
    expect(
      await runEvaluation(
        ['--compare', a.path, b.path],
        writeLine: output.writeln,
        client: EvalClient(
          apiKey: '',
          send: (_) async {
            fail('compare opened a transport');
          },
        ),
      ),
      0,
    );
    final table = output.toString();
    expect(table, contains('| knownCostUsd | 0.1 | 0.1 | 0 |'));
    expect(table, contains('| validPct | 100 | 75 | -25 |'));
    expect(table, contains('| truncatedPct | 0 | 25 | +25 |'));
    expect(table, contains('| guidanceChars | 100 | 80 | -20 |'));
    expect(table, contains('| tokenUsage.prompt_tokens | 20 | 15 | -5 |'));
    expect(table, contains('| validByType.recipe | 1 | 2 | +1 |'));
    expect(table, contains('| accuracyFailPct | — | 10 | — |'));
    expect(table, contains('new/model'));
  });

  test('rescore reads saved raw and replaces only reports offline', () async {
    final out = tempOutput();
    const savedPrompt = EvalPrompt(
      id: 'one_line',
      text: 'Gold symbol?',
      expect: [],
      lang: 'en',
    );
    final raw = File('${out.path}/raw/fixture/model.json');
    raw.parent.createSync(recursive: true);
    final reply = response('The symbol is Ag.');
    reply['choices'][0]['finish_reason'] = 'length';
    final snapshot = jsonEncode({
      'model': 'fixture/model',
      'prompt': savedPrompt.toJson(),
      'outcome': 'ok',
      'response': reply,
      'request': {'guidanceChars': 123, 'mode': 'direct-fewer'},
    });
    raw.writeAsStringSync(snapshot);
    File('${out.path}/report.json').writeAsStringSync('{}');
    expect(
      await runEvaluation(
        ['--rescore', out.path],
        writeReport: writeReports,
        client: EvalClient(
          apiKey: '',
          send: (_) async {
            fail('rescore opened a transport');
          },
        ),
      ),
      0,
    );
    final report = jsonDecode(
      File('${out.path}/report.json').readAsStringSync(),
    );
    expect(report['models'].single['accuracyFailPct'], 100);
    expect(report['models'].single['truncatedPct'], 100);
    expect(report['guidanceChars'], 123);
    expect(report['mode'], 'direct-fewer');
    expect(raw.readAsStringSync(), snapshot);
    final separate = '${out.path}/separate';
    expect(
      await runEvaluation([
        '--rescore',
        out.path,
        '--out',
        separate,
      ], writeReport: writeReports),
      0,
    );
    expect(File('$separate/report.md').existsSync(), true);
  });

  test('open fences appear in the summary table', () {
    final report = buildReport([
      {
        'model': 'fixture/model',
        'prompt': prompt.toJson(),
        'outcome': 'ok',
        'response': response('```ui\n{'),
      },
    ]);
    expect(report['models'].single['unclosedFences'], 1);
    final table = markdownReport(report).split('## How scores work').first;
    expect(table, contains('Unclosed fences'));
  });

  test('retry response usage is counted once, including failed attempts', () {
    final billed = response('Retry response', cost: 0.002);
    final finalResponse = response('Final answer.', cost: 0.003);
    final report = buildReport([
      {
        'model': 'fixture/model',
        'prompt': prompt.toJson(),
        'outcome': 'ok',
        'response': finalResponse,
        'attempts': [
          {'response': billed},
          {'response': finalResponse},
        ],
      },
    ]);
    final model = (report['models'] as List).single as Map;
    expect(model['knownCostUsd'], closeTo(0.005, 0.0000001));
    expect(model['tokenUsage']['total_tokens'], 60);
  });

  test('dry-run fixture writes both reports without a transport', () async {
    final out = tempOutput();
    final status = await runEvaluation(
      ['--dry-run', 'test/fixtures/eval_ui_blocks', '--out', out.path],
      writeReport: writeReports,
      client: EvalClient(
        apiKey: '',
        send: (_) async {
          fail('dry-run opened a transport');
        },
      ),
    );
    expect(status, 0);
    final report =
        jsonDecode(File('${out.path}/report.json').readAsStringSync()) as Map;
    expect(report['guidanceChars'], 123);
    expect(report['savedGuidanceChars'], [123]);
    expect((report['models'] as List).single['validByType'], {'recipe': 1});
    expect(
      File('${out.path}/report.md').readAsStringSync(),
      contains('fixture/model'),
    );
  });

  test(
    'live runner saves each repeat and refuses to overwrite raw data',
    () async {
      final out = tempOutput();
      final promptsFile = File('${out.path}/prompts.json')
        ..writeAsStringSync(jsonEncode([prompt.toJson()]));
      var active = 0;
      var peak = 0;
      var calls = 0;
      final client = EvalClient(
        apiKey: 'fixture-secret',
        send: (body) async {
          active++;
          calls++;
          if (active > peak) peak = active;
          expect(body['max_tokens'], 1800);
          expect(body['usage'], {'include': true});
          expect(body['messages'][0]['content'], systemPrompt(prompt));
          await Future<void>.delayed(const Duration(milliseconds: 2));
          active--;
          return TransportReply(
            200,
            jsonEncode(response('Cook an egg. fixture-secret')),
          );
        },
      );
      final args = [
        '--models',
        'fixture/model',
        '--prompts',
        promptsFile.path,
        '--out',
        '${out.path}/results',
        '--repeat',
        '3',
        '--concurrency',
        '2',
      ];
      expect(
        await runEvaluation(args, client: client, writeReport: writeReports),
        0,
      );
      expect(calls, 3);
      expect(peak, 2);
      final raw = Directory('${out.path}/results/raw/fixture%2Fmodel');
      final files = raw.listSync().whereType<File>().toList();
      expect(files, hasLength(3));
      expect(
        files.map((file) => file.uri.pathSegments.last),
        containsAll(['recipe.json', 'recipe.r2.json', 'recipe.r3.json']),
      );
      for (final file in files) {
        final saved = file.readAsStringSync();
        expect(saved, isNot(contains('fixture-secret')));
        expect(saved, isNot(contains('Authorization')));
      }
      await expectLater(
        runEvaluation(args, client: client, writeReport: writeReports),
        throwsFormatException,
      );
      expect(calls, 3);
      expect(
        await runEvaluation([
          '--dry-run',
          '${out.path}/results/raw',
          '--out',
          '${out.path}/replay',
        ], writeReport: writeReports),
        0,
      );
    },
  );
}
