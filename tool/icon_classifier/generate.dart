// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:unboundchat/features/chat/domain/conversation_icon_catalog.dart';
import 'package:unboundchat/services/icon_classifier/icon_features.dart';
import 'budget.dart';
import 'data.dart';

const generationModel = 'google/gemini-2.5-flash-lite';
const semanticGenerationModel = 'openai/gpt-4.1-mini';
const _dataDirectory = 'tool/icon_classifier/data';
const _titlesPerIcon = 12;
const _maxTokens = 12000;
const iconLocaleLanguages = {
  'ar': 'Arabic',
  'cs': 'Czech',
  'da': 'Danish (not Norwegian or Swedish)',
  'de': 'German',
  'el': 'Greek',
  'en': 'English',
  'es': 'Spanish',
  'fa': 'Persian',
  'fi': 'Finnish',
  'fr': 'French',
  'he': 'Hebrew',
  'hi': 'Hindi in Devanagari',
  'hu': 'Hungarian',
  'id': 'Indonesian',
  'it': 'Italian',
  'ja': 'Japanese',
  'ko': 'Korean',
  'ms': 'Malay',
  'nb': 'Norwegian Bokmål (not Danish or Swedish)',
  'nl': 'Dutch',
  'pl': 'Polish',
  'pt': 'Portuguese',
  'ro': 'Romanian',
  'ru': 'Russian',
  'sv': 'Swedish (not Danish or Norwegian)',
  'th': 'Thai',
  'tr': 'Turkish',
  'uk': 'Ukrainian (not Russian)',
  'vi': 'Vietnamese',
  'zh': 'Simplified Chinese',
  'zh_TW': 'Traditional Chinese',
};

/// The entire synthetic-data instruction. Persisted in README, not expanded
/// with any private conversation or user text.
String iconGenerationPrompt(String locale, List<String> keys, int count) =>
    '''
Create synthetic, realistic short chat titles in ${iconLocaleLanguages[locale]}
(app locale "$locale"). Every title must be in that language.
For EACH topic below, return $count diverse natural titles (2–7 words, or an
appropriate short phrase in languages without spaces). Use the language's
native writing system. zh=Simplified Chinese; zh_TW=Traditional Chinese;
nb=Norwegian Bokmål. Do not use English except established product names.
These are conversations people would actually have with an AI helper.
Vary intent: learning, planning, comparison, repair, advice, drafting, questions.
Avoid repeated templates and near duplicates. Make each topic specific enough
to distinguish from neighbouring topics. Do not merely translate the icon name.
Do not add icon names, topic tags, emoji, prefixes or explanations to titles.
"generic" means greetings or vague titles with NO inferable topic (e.g. hello,
help, question, new chat); use native-language variations, not concrete topics.
Return ONLY a JSON object {"icon-key": ["title", ...]} with these exact keys:
${jsonEncode(keys)}
Use the keys above verbatim. Parentheses below explain topics; they are NOT
part of a key:
${keys.map((key) {
      final entry = ConversationIconCatalog.byKey(key);
      return entry == null ? 'generic: no topic' : '$key (${entry.category})';
    }).join('\n')}
''';

/// Smaller retries retain every requested topic and eventually fit one topic.
List<List<String>> splitIconGenerationKeys(List<String> keys) {
  if (keys.length <= 1) return [keys];
  final middle = (keys.length / 2).ceil();
  return [keys.sublist(0, middle), keys.sublist(middle)];
}

/// Claim after a backoff await: another worker may already have drained it.
final class IconGenerationQueue<T extends Object> {
  IconGenerationQueue(List<T> jobs) : _jobs = [...jobs];
  final List<T> _jobs;
  var _next = 0;
  bool get hasNext => _next < _jobs.length;
  T? take() => hasNext ? _jobs[_next++] : null;
  void add(T job) => _jobs.add(job);
}

const _semanticMeanings = {
  'calculator':
      'the professional discipline ACCOUNTING/BOOKKEEPING. Use the native '
      'professional term for ACCOUNTING explicitly in most titles, in '
      'different phrases and grammatical forms, not just related finance '
      'or arithmetic. Do not discuss calculator hardware',
  'invoice': 'invoicing, business billing and accounting records',
  'chart-bar': 'accounting reports, financial reporting and business metrics',
  'airplane-tilt':
      'VACATION/HOLIDAY PLANNING and leisure trips abroad. Include the native '
      'word for VACATION in most titles, not just tickets or flight mechanics',
  'guitar':
      'learning to play GUITAR; include the native instrument name with '
      'learning, practice, playing and lessons',
  'city':
      'city vacations, city travel guides; include comparisons of two '
      'different real cities in some titles',
  'map-trifold': 'vacation itineraries, journey planning and travel routes',
};

String semanticIconGenerationPrompt(
  String locale,
  List<String> keys, [
  int count = 5,
]) =>
    '''
Write exactly $count natural chat titles per topic, in ${iconLocaleLanguages[locale]}.
Use native vocabulary and script, 1–4 words per title. No English except names.
Each key is an identifier. The MEANING after it is what the chat is about.
The first ${count >= 15 ? 10 : 3} titles MUST name the broad field explicitly in different short
phrases, using native subject terminology and different grammatical forms.
The remaining titles may be shorter synonyms or specific tasks from that field.
Do not merely describe the physical object named by an icon key.
Return only JSON {"key": ["title", ...]}. These are the exact keys:
${jsonEncode(keys)}
Meanings:
${keys.map((key) => '$key = ${_semanticMeanings[key] ?? '$key in ${ConversationIconCatalog.byKey(key)?.category}'}').join('\n')}
''';

Future<void> main(List<String> args) async {
  if (!args.contains('--allow-openrouter')) {
    stderr.writeln('No network request made. Requires --allow-openrouter.');
    exitCode = 64;
    return;
  }
  // Validate credentials before creating output files or reserving spend.
  final key = Platform.environment['OPENROUTER_API_KEY']?.trim() ?? '';
  if (key.isEmpty) {
    throw StateError(
      'OPENROUTER_API_KEY is unavailable. Take it from '
      'your secret store, '
      'put it in the environment and run '
      'dart run tool/icon_classifier/generate.dart --allow-openrouter ... '
      'once '
      'more.',
    );
  }
  final locales =
      Directory('lib/l10n')
          .listSync()
          .whereType<File>()
          .where((file) => file.path.endsWith('.arb'))
          .map(
            (file) => file.uri.pathSegments.last
                .substring(4)
                .replaceFirst('.arb', ''),
          )
          .toList()
        ..sort();
  if (locales.length != 31) throw StateError('Expected all 31 app locales');
  final semanticArgument = args.firstWhere(
    (arg) => arg.startsWith('--semantic-locales='),
    orElse: () => '',
  );
  final semantic = semanticArgument.isNotEmpty;
  final focused = args.contains('--focused-repair');
  final rejectTraining = args.contains('--reject-training');
  final repair = semantic || rejectTraining;
  final selectedModel = repair ? semanticGenerationModel : generationModel;
  final promptPrice = repair ? 0.4 : IconGenerationBudget.promptPerMillion;
  final completionPrice = repair
      ? 1.6
      : IconGenerationBudget.completionPerMillion;
  final generationLocales = semantic
      ? semanticArgument.split('=').last.split(',')
      : locales;
  if (generationLocales.any((locale) => !locales.contains(locale))) {
    throw ArgumentError('Unknown generation locale');
  }
  final chunkDirectory =
      '$_dataDirectory/${rejectTraining
          ? 'reject_chunks'
          : focused
          ? 'focused_chunks'
          : semantic
          ? 'semantic_chunks'
          : 'chunks'}';
  final outputPath = rejectTraining
      ? '$_dataDirectory/reject_training.jsonl.gz'
      : iconDatasetPath;
  Directory(chunkDirectory).createSync(recursive: true);
  final basePath = focused
      ? '$_dataDirectory/repair_base_titles.jsonl.gz'
      : '$_dataDirectory/base_titles.jsonl.gz';
  if (semantic && !File(basePath).existsSync()) {
    File(iconDatasetPath).copySync(basePath);
    File(
      '$_dataDirectory/manifest.json',
    ).copySync('$_dataDirectory/base_manifest.json');
  }
  final base = rejectTraining
      ? readIconDataset()
      : semantic
      ? readIconDataset(basePath)
      : <IconExample>[];
  List<IconExample> prepare(List<IconExample> rows) => rejectTraining
      ? prepareIconRejectExamples(base, rows)
      : semantic
      ? appendIconTrainingExamples(
          base,
          rows,
          excludedTitles: const [
            'Бухгалтерия',
            'Vacation in Rome',
            'Aprender a tocar la guitarra',
            'Recettes de pizza maison',
          ],
        )
      : prepareGeneratedIconDataset(rows);
  final budget = IconGenerationBudget(File('$_dataDirectory/cost.json'));
  try {
    if (budget.unknown != 0 && !args.contains('--carry-uncertain-cost')) {
      throw StateError('Unsettled request: reconcile before more spending');
    }
    // Never persist or print this key, or a response/request object containing it.
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 30);
    var stopped = false;
    var complete = 0;
    var retryAfter = DateTime.fromMillisecondsSinceEpoch(0);
    final interrupt = ProcessSignal.sigint.watch().listen((_) {
      stopped = true;
      stdout.writeln('Generation stopping after outstanding usage settles.');
    });
    try {
      for (var round = 0; round < 3; round++) {
        final rows = _readChunks(chunkDirectory);
        final counts = <String, int>{};
        for (final row in prepare(rows)) {
          final id = '${row.locale}:${row.key ?? 'generic'}';
          counts[id] = (counts[id] ?? 0) + 1;
        }
        final jobs =
            <({String locale, List<String> keys, int count, String path})>[];
        for (final locale in generationLocales) {
          final missing = ConversationIconCatalog.entries
              .map((e) => e.key)
              .where(
                (key) =>
                    !rejectTraining &&
                    (!focused ||
                        key ==
                            const {
                              'en': 'airplane-tilt',
                              'ru': 'calculator',
                              'es': 'guitar',
                            }[locale]) &&
                    (counts['$locale:$key'] ?? 0) < (semantic ? 15 : 10),
              )
              .toList();
          final batchSize = semantic ? 64 : 32;
          for (var i = 0; i < missing.length; i += batchSize) {
            final end = (i + batchSize).clamp(0, missing.length);
            final keys = missing.sublist(i, end);
            final batch = iconHash(keys.join(','), iconTrainingSeed);
            jobs.add((
              locale: locale,
              keys: keys,
              count: focused
                  ? 15
                  : semantic
                  ? 5
                  : _titlesPerIcon,
              path: '$chunkDirectory/$locale-r$round-b$batch.json.gz',
            ));
          }
          if (!semantic &&
              (counts['$locale:generic'] ?? 0) < (rejectTraining ? 20 : 60)) {
            jobs.add((
              locale: locale,
              keys: ['generic'],
              count: 100,
              path: '$chunkDirectory/$locale-r$round-generic.json.gz',
            ));
          }
        }
        final queue = IconGenerationQueue(jobs);
        final retries = <String, int>{};
        Future<void> worker() async {
          while (!stopped && queue.hasNext) {
            final pause = retryAfter.difference(DateTime.now());
            if (pause > Duration.zero) await Future<void>.delayed(pause);
            if (stopped) break;
            final job = queue.take();
            if (job == null) break;
            if (File(job.path).existsSync()) continue;
            final prompt = semantic
                ? semanticIconGenerationPrompt(job.locale, job.keys, job.count)
                : iconGenerationPrompt(job.locale, job.keys, job.count);
            var phase = 'reserve';
            try {
              final reservation = budget.reserve(
                prompt: prompt,
                maxTokens: _maxTokens,
                promptPrice: promptPrice,
                completionPrice: completionPrice,
              );
              phase = 'request';
              final request = await client.postUrl(
                Uri.parse('https://openrouter.ai/api/v1/chat/completions'),
              );
              request.headers.set(
                HttpHeaders.authorizationHeader,
                'Bearer $key',
              );
              request.headers.contentType = ContentType.json;
              request.write(
                jsonEncode({
                  'model': selectedModel,
                  'messages': [
                    {'role': 'user', 'content': prompt},
                  ],
                  'seed':
                      iconHash(
                        '${job.locale}:${job.path}:${retries[job.path] ?? 0}',
                        iconTrainingSeed,
                      ) &
                      0x7fffffff,
                  'temperature': 0.85,
                  'max_tokens': _maxTokens,
                  'response_format': {'type': 'json_object'},
                  'usage': {'include': true},
                  'provider': {
                    // Flex can queue a tiny batch for minutes, then reject it.
                    'ignore': ['google-ai-studio/flex'],
                    'max_price': {
                      'prompt': promptPrice,
                      'completion': completionPrice,
                      'request': 0,
                    },
                  },
                }),
              );
              final response = await request.close().timeout(
                const Duration(minutes: 3),
              );
              final body = await utf8.decoder
                  .bind(response)
                  .join()
                  .timeout(const Duration(minutes: 3));
              if (response.statusCode != 200) {
                // Body may contain a credential echo; never print it.
                phase = 'http_${response.statusCode}';
                throw StateError(
                  'OpenRouter HTTP status ${response.statusCode}',
                );
              }
              phase = 'privacy';
              if (body.contains(key)) {
                throw const FormatException('Credential echo refused');
              }
              phase = 'decode_envelope';
              final decoded = jsonDecode(body) as Map<String, dynamic>;
              phase = 'usage';
              budget.settle(
                reservation,
                decoded['usage'] as Map<String, dynamic>,
              );
              phase = 'decode_titles';
              final choices = decoded['choices'] as List;
              final choice = choices.first as Map;
              if (choice['finish_reason'] != 'stop') {
                phase = choice['finish_reason'] == 'length'
                    ? 'completion_limit'
                    : 'completion_incomplete';
                throw StateError('Incomplete generation');
              }
              final content = (choice['message'] as Map)['content'] as String;
              final generated = jsonDecode(content) as Map<String, dynamic>;
              final output = <Map<String, dynamic>>[];
              for (final topic in job.keys) {
                final titles = generated[topic];
                if (titles is! List) {
                  phase = 'missing_topic';
                  throw StateError('Missing requested topic');
                }
                for (final title in titles.whereType<String>()) {
                  if (title.trim().isEmpty || title.runes.length > 256) {
                    continue;
                  }
                  output.add(
                    IconExample(
                      job.locale,
                      topic == 'generic' ? null : topic,
                      title.trim(),
                      '',
                    ).toJson(),
                  );
                }
              }
              File(
                job.path,
              ).writeAsBytesSync(gzip.encode(utf8.encode(jsonEncode(output))));
              complete++;
              stdout.writeln(
                'batches=$complete actualUsd=${budget.actual.toStringAsFixed(6)} '
                'committedUsd=${budget.committed.toStringAsFixed(6)}',
              );
              await Future<void>.delayed(const Duration(seconds: 1));
            } catch (error) {
              final attempts = retries[job.path] ?? 0;
              if ((phase == 'completion_limit' || phase == 'missing_topic') &&
                  job.keys.length > 1) {
                // Keep returned usage charged; reduce output size, not coverage.
                for (final keys in splitIconGenerationKeys(job.keys)) {
                  final part = iconHash(keys.join(','), iconTrainingSeed);
                  queue.add((
                    locale: job.locale,
                    keys: keys,
                    count: job.count,
                    path: job.path.replaceFirst(
                      '.json.gz',
                      '-part$part.json.gz',
                    ),
                  ));
                }
                stderr.writeln(
                  'Generation split phase=$phase locale=${job.locale}; '
                  'returned usage retained.',
                );
                continue;
              }
              if (phase == 'http_429' && attempts < 8) {
                retries[job.path] = attempts + 1;
                queue.add(job);
                retryAfter = DateTime.now().add(const Duration(seconds: 30));
                stderr.writeln(
                  'Generation rateLimited retry=${attempts + 1}; '
                  'full cost reservation retained.',
                );
                continue;
              }
              if ((phase == 'missing_topic' ||
                      phase == 'decode_titles' ||
                      phase == 'completion_limit') &&
                  attempts < 3) {
                retries[job.path] = attempts + 1;
                queue.add(job);
                stderr.writeln(
                  'Generation retry phase=$phase locale=${job.locale} '
                  'attempt=${attempts + 1}; '
                  'returned usage retained.',
                );
                continue;
              }
              stopped = true;
              // Only the error TYPE is safe, never HTTP messages/bodies or key data.
              stderr.writeln(
                'Generation stopped phase=$phase type=${error.runtimeType}; cost ledger retained.',
              );
            }
          }
        }

        await Future.wait(List.generate(4, (_) => worker()));
        writeIconDataset(prepare(_readChunks(chunkDirectory)), outputPath);
        if (stopped || jobs.isEmpty) break;
      }
      final dataset = readIconDataset(outputPath);
      final finalCounts = <String, int>{};
      for (final row in dataset) {
        final group = '${row.locale}:${row.key ?? 'generic'}';
        finalCounts[group] = (finalCounts[group] ?? 0) + 1;
      }
      final coverageComplete = locales.every(
        (locale) =>
            (finalCounts['$locale:generic'] ?? 0) >=
                (rejectTraining ? 20 : 60) &&
            (rejectTraining ||
                ConversationIconCatalog.entries.every(
                  (icon) => (finalCounts['$locale:${icon.key}'] ?? 0) >= 10,
                )),
      );
      final manifest = {
        'model': selectedModel,
        'models': [generationModel, if (repair) semanticGenerationModel],
        'dateUtc': DateTime.now().toUtc().toIso8601String(),
        'seed': iconTrainingSeed,
        'catalogDigest': ConversationIconCatalog.digest,
        'actualUsd': budget.actual,
        'committedUsd': budget.committed,
        'unsettledRequests': budget.unknown,
        'requests': budget.requests,
        'coverageComplete': coverageComplete,
        'rows': dataset.length,
        'locales': locales,
        'generationLocales': generationLocales,
        'mode': rejectTraining
            ? 'reject_training'
            : semantic
            ? 'semantic_training_topups'
            : 'base',
        'stopped': stopped,
      };
      File(
        '$_dataDirectory/${rejectTraining ? 'reject_manifest' : 'manifest'}.json',
      ).writeAsStringSync('${jsonEncode(manifest)}\n');
      stdout.writeln(
        'DATASET rows=${dataset.length} actualUsd=${budget.actual.toStringAsFixed(6)} '
        'unsettled=${budget.unknown}',
      );
      if (stopped || !coverageComplete) exitCode = 1;
    } finally {
      await interrupt.cancel();
      client.close(force: true);
    }
  } finally {
    budget.close();
  }
}

List<IconExample> _readChunks(String directory) {
  final files =
      Directory(directory)
          .listSync()
          .whereType<File>()
          .where((file) => file.path.endsWith('.json.gz'))
          .toList()
        ..sort((a, b) => a.path.compareTo(b.path));
  return [
    for (final file in files)
      for (final row
          in (jsonDecode(utf8.decode(gzip.decode(file.readAsBytesSync())))
              as List))
        IconExample.fromJson((row as Map).cast<String, dynamic>()),
  ];
}
