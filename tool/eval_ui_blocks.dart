// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'eval_ui_blocks/prompts.dart';
import 'eval_ui_blocks/client.dart';
import 'eval_ui_blocks/compare.dart';
import 'eval_ui_blocks/expectations.dart';
import 'eval_ui_blocks/worker.dart';

const evalUsage = '''Usage:
  dart run tool/eval_ui_blocks.dart --models vendor/model,... --out DIR
  dart run tool/eval_ui_blocks.dart --dry-run DIR --out DIR
  dart run tool/eval_ui_blocks.dart --rescore DIR [--out DIR]
  dart run tool/eval_ui_blocks.dart --compare DIR_A DIR_B
Options:
  --mode MODE          direct (default), direct-fewer, relay-v3, relay-v2
  --expectations FILE  default tool/eval_ui_blocks_expectations.json
  --prompts FILE       default tool/eval_ui_blocks_prompts.json
  --concurrency N      default 3 (1–3)
  --max-tokens N       default 1800
  --temperature N      default 0.3 (0–2)
  --repeat N           default 1
  --help
Live mode reads OPENROUTER_API_KEY. Dry-run never reads it or opens a socket.
''';

Future<void> main(List<String> args) async {
  try {
    exitCode = await runEvaluation(args);
  } on FormatException catch (error) {
    // These messages describe local validation only, never server responses.
    stderr.writeln('Invalid input: ${error.message}');
    exitCode = 64;
  } on FileSystemException {
    stderr.writeln(
      'Cannot read or write evaluation files. Check paths and permissions.',
    );
    exitCode = 74;
  } catch (error) {
    // Exception messages can contain request headers. Emit a safe type only.
    stderr.writeln('Evaluation stopped (${error.runtimeType}).');
    exitCode = 1;
  }
}

class EvalOptions {
  EvalOptions._(this.values);
  final Map<String, String> values;
  static EvalOptions parse(List<String> args) {
    const names = {
      'models',
      'mode',
      'expectations',
      'prompts',
      'out',
      'concurrency',
      'max-tokens',
      'temperature',
      'repeat',
      'dry-run',
      'rescore',
    };
    final values = <String, String>{};
    for (var i = 0; i < args.length; i++) {
      final arg = args[i];
      if (!arg.startsWith('--')) {
        throw const FormatException('Expected an option');
      }
      final equals = arg.indexOf('=');
      final name = arg.substring(2, equals < 0 ? arg.length : equals);
      if (!names.contains(name) || values.containsKey(name)) {
        throw const FormatException('Unknown or duplicate option');
      }
      String value;
      if (equals >= 0) {
        value = arg.substring(equals + 1);
      } else {
        if (++i >= args.length || args[i].startsWith('--')) {
          throw const FormatException('Missing option value');
        }
        value = args[i];
      }
      if (value.trim().isEmpty) {
        throw const FormatException('Empty option value');
      }
      values[name] = value;
    }
    final result = EvalOptions._(values);
    if (!values.containsKey('out') && result.rescore == null) {
      throw const FormatException('--out is required');
    }
    if (result.rescore != null &&
        (result.dryRun != null ||
            values.containsKey('models') ||
            values.containsKey('mode'))) {
      throw const FormatException(
        '--rescore cannot use --dry-run, --models or --mode',
      );
    }
    if (result.dryRun != null && values.containsKey('mode')) {
      throw const FormatException('Replay uses the saved mode');
    }
    if (result.dryRun == null &&
        result.rescore == null &&
        result.models.isEmpty) {
      throw const FormatException('--models is required for live mode');
    }
    if (result.models.toSet().length != result.models.length ||
        result.models.any((m) => !RegExp(r'^[A-Za-z0-9_.:/-]+$').hasMatch(m))) {
      throw const FormatException('Invalid or duplicate model ids');
    }
    guidanceForMode(result.mode);
    result.concurrency;
    result.maxTokens;
    result.repeat;
    result.temperature;
    return result;
  }

  int integer(String key, int fallback, {int? max}) {
    final number = int.tryParse(values[key] ?? '$fallback');
    if (number == null || number < 1 || (max != null && number > max)) {
      throw const FormatException(
        'Integer option is outside its allowed range',
      );
    }
    return number;
  }

  List<String> get models =>
      values['models']?.split(',').map((s) => s.trim()).toList() ?? [];
  String get mode => values['mode'] ?? 'direct';
  String get expectations =>
      values['expectations'] ?? 'tool/eval_ui_blocks_expectations.json';
  String get out => values['out'] ?? rescore!;
  String? get rescore => values['rescore'];
  String? get dryRun => values['dry-run'];
  String get prompts => values['prompts'] ?? 'tool/eval_ui_blocks_prompts.json';
  int get concurrency => integer('concurrency', 3, max: 3);
  int get maxTokens => integer('max-tokens', 1800);
  int get repeat => integer('repeat', 1);
  double get temperature {
    final value = double.tryParse(values['temperature'] ?? '0.3');
    if (value == null || !value.isFinite || value < 0 || value > 2) {
      throw const FormatException('Temperature must be between 0 and 2');
    }
    return value;
  }
}

typedef ReportWriter =
    Future<void> Function(List<Map<String, dynamic>> records, Directory out);

Future<int> runEvaluation(
  List<String> args, {
  EvalClient? client,
  ReportWriter? writeReport,
  void Function(String)? writeLine,
}) async {
  final emit = writeLine ?? stdout.writeln;
  if (args.length == 1 && args.single == '--help') {
    stdout.write(evalUsage);
    return 0;
  }
  if (args.isNotEmpty && args.first == '--compare') {
    if (args.length != 3) {
      throw const FormatException('--compare requires exactly two directories');
    }
    emit(await compareDirectories(args[1], args[2]));
    return 0;
  }
  final options = EvalOptions.parse(args);
  final expectations = parseExpectations(
    jsonDecode(await File(options.expectations).readAsString()),
  );
  final records = <Map<String, dynamic>>[];
  if (options.dryRun != null || options.rescore != null) {
    records.addAll(
      await readRaw(Directory(options.rescore ?? options.dryRun!)),
    );
  } else {
    final prompts = parsePrompts(
      jsonDecode(await File(options.prompts).readAsString()),
    );
    final apiKey = client == null
        ? Platform.environment['OPENROUTER_API_KEY']
        : null;
    if (client == null && (apiKey == null || apiKey.trim().isEmpty)) {
      throw const FormatException('Set OPENROUTER_API_KEY for live mode');
    }
    final network = client ?? EvalClient(apiKey: apiKey!);
    final jobs = <({String model, EvalPrompt prompt, int repeat, File file})>[];
    for (final model in options.models) {
      for (final prompt in prompts) {
        for (var repeat = 1; repeat <= options.repeat; repeat++) {
          final suffix = repeat == 1 ? '' : '.r$repeat';
          final file = File(
            '${options.out}/raw/${Uri.encodeComponent(model)}/${prompt.id}$suffix.json',
          );
          if (await file.exists()) {
            throw const FormatException(
              'Raw output exists; choose a fresh --out directory',
            );
          }
          jobs.add((model: model, prompt: prompt, repeat: repeat, file: file));
        }
      }
    }
    var next = 0;
    Future<void> worker() async {
      while (next < jobs.length) {
        final job = jobs[next++];
        final body = <String, dynamic>{
          'model': job.model,
          'max_tokens': options.maxTokens,
          'temperature': options.temperature,
          'stream': false,
          'usage': {'include': true},
          'messages': [
            {
              'role': 'system',
              'content': systemPrompt(job.prompt, mode: options.mode),
            },
            {'role': 'user', 'content': job.prompt.text},
          ],
        };
        final startedAt = DateTime.now().toUtc().toIso8601String();
        final result = await network.complete(body);
        final record = <String, dynamic>{
          'schemaVersion': 1,
          'model': job.model,
          'prompt': job.prompt.toJson(),
          'repeat': job.repeat,
          if (expectations[job.prompt.id] != null)
            'expectation': expectations[job.prompt.id]!.toJson(),
          'startedAt': startedAt,
          'request': {
            'endpoint': 'https://openrouter.ai/api/v1/chat/completions',
            'headers': {
              'HTTP-Referer': 'https://github.com/user/chatapp',
              'X-Title': 'ChatApp',
            },
            'mode': options.mode,
            'guidanceChars': guidanceForMode(options.mode).length,
            'body': body,
          },
          ...result,
        };
        // Scrub the complete snapshot too, in case a provider echoed the key.
        final saved = network.redact(
          const JsonEncoder.withIndent('  ').convert(record),
        );
        await job.file.parent.create(recursive: true);
        await job.file.writeAsString('$saved\n', flush: true);
        records.add(jsonDecode(saved) as Map<String, dynamic>);
        emit(
          'Saved call ${records.length}/${jobs.length}: ${result['outcome']}',
        );
      }
    }

    await Future.wait(List.generate(options.concurrency, (_) => worker()));
  }
  for (final record in records) {
    final id = (record['prompt'] as Map)['id'];
    // Replay applies the selected expectation file to the saved prompt snapshot.
    record.remove('expectation');
    if (expectations[id] != null) {
      record['expectation'] = expectations[id]!.toJson();
    }
  }
  final out = Directory(options.out);
  await out.create(recursive: true);
  await (writeReport ?? analyzeWithFlutter)(records, out);
  final unsuccessful = records.where((r) => r['outcome'] != 'ok').length;
  emit(
    'Report: ${records.length} calls, $unsuccessful failed or timed out; '
    'mode ${guidanceMetadata(records)['mode']}; '
    'guidance ${guidanceMetadata(records)['guidanceChars'] ?? 'unknown/mixed'} characters.',
  );
  return unsuccessful == 0 ? 0 : 2;
}

Future<List<Map<String, dynamic>>> readRaw(Directory directory) async {
  final nested = Directory('${directory.path}/raw');
  final root = await nested.exists() ? nested : directory;
  final files = await root
      .list(recursive: true, followLinks: false)
      .where(
        (entry) =>
            entry is File &&
            entry.path.endsWith('.json') &&
            !entry.path.endsWith('/report.json'),
      )
      .cast<File>()
      .toList();
  files.sort((a, b) => a.path.compareTo(b.path));
  if (files.isEmpty) throw const FormatException('No raw JSON responses found');
  final records = <Map<String, dynamic>>[];
  final identities = <String>{};
  for (final file in files) {
    Object? value;
    try {
      value = jsonDecode(await file.readAsString());
    } on FormatException {
      throw const FormatException('Malformed raw JSON file');
    }
    if (value is! Map<String, dynamic> ||
        value['model'] is! String ||
        value['prompt'] is! Map<String, dynamic> ||
        !{'ok', 'failed', 'timedOut'}.contains(value['outcome']) ||
        (value['repeat'] != null &&
            (value['repeat'] is! int || (value['repeat'] as int) < 1)) ||
        (value['latencyMs'] != null &&
            (value['latencyMs'] is! num || (value['latencyMs'] as num) < 0))) {
      throw const FormatException('Invalid raw response metadata');
    }
    final prompt = EvalPrompt.fromJson(value['prompt'] as Map<String, dynamic>);
    final identity = '${value['model']}/${prompt.id}/${value['repeat'] ?? 1}';
    if (!identities.add(identity)) {
      throw const FormatException('Duplicate raw response');
    }
    records.add(value);
  }
  return records;
}
