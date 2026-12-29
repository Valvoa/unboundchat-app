// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:unboundchat/features/chat/domain/conversation_icon_catalog.dart';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/icon_classifier/icon_features.dart';
import 'package:unboundchat/services/icon_classifier/icon_model.dart';
import 'package:unboundchat/services/icon_classifier/unicode_normalization.dart';

import '../../../../tool/icon_classifier/budget.dart';
import '../../../../tool/icon_classifier/data.dart';
import '../../../../tool/icon_classifier/generate.dart';
import '../../../../tool/icon_classifier/evaluation.dart';
import '../../../../tool/icon_classifier/training.dart';

void main() {
  test(
    'acceptable groups match the semantic review made before evaluation',
    () {
      final bytes = File(
        'tool/icon_classifier/data/acceptable_icons.json',
      ).readAsBytesSync();
      expect(
        sha256.convert(bytes).toString(),
        '9f4c14882597094b65beef3ea1effde082db2b17e18abc37cc038c65f726ffa3',
      );
      final json = jsonDecode(utf8.decode(bytes)) as Map;
      for (final group in (json['groups'] as List).cast<List>()) {
        expect(group.length, greaterThanOrEqualTo(2));
        expect(group.toSet().length, group.length);
      }
    },
  );

  test('validation selects epochs without letting final test rows train', () {
    final rows = [
      for (var i = 0; i < 12; i++) ...[
        const IconExample('en', 'calculator', 'accounting budget', 'train'),
        const IconExample('en', 'guitar', 'guitar chords', 'train'),
      ],
      const IconExample('en', 'calculator', 'accounting budget', 'calibration'),
    ];
    final first = IconNetTrainer(buckets: 512, dim: 8)
      ..train(rows, epochs: 8, patience: 1);
    final second = IconNetTrainer(buckets: 512, dim: 8)
      ..train(
        [
          ...rows,
          const IconExample('en', 'guitar', 'accounting budget', 'test'),
          const IconExample(
            'en',
            'guitar',
            'accounting budget',
            'test',
            cohort: 'luna',
          ),
        ],
        epochs: 8,
        patience: 1,
      );
    expect(first.history, isNotEmpty);
    expect(first.bestEpoch, greaterThan(0));
    expect(first.encode(), second.encode());
  });

  test('Luna and prior test cohorts keep separate score denominators', () {
    final model = ConversationIconModel.fromBytes(
      ConversationIconModel.encode(
        seed: 42,
        buckets: 16,
        dim: 4,
        embeddings: Float32List(64),
        weights: Float32List(ConversationIconModel.outputs * 4),
        bias: Float32List(ConversationIconModel.outputs)..[0] = 12,
      ),
    );
    final key = ConversationIconCatalog.entries.first.key;
    final report = evaluateIconModel(model, [
      IconExample('en', key, 'old topic', 'test'),
      IconExample('en', key, 'new topic', 'test', cohort: 'new'),
      IconExample('en', key, 'luna topic', 'test', cohort: 'luna'),
      const IconExample('en', 'guitar', 'wrong', 'test', cohort: 'luna'),
      const IconExample(
        'en',
        'guitar',
        'unseen',
        'calibration',
        cohort: 'luna',
      ),
    ]);
    expect((report['overall'] as Map)['rows'], 4);
    expect(((report['oldFrozenTopical'] as Map)['overall'] as Map)['rows'], 1);
    expect(((report['newTest'] as Map)['overall'] as Map)['rows'], 1);
    final luna = (report['lunaTest'] as Map)['overall'] as Map;
    expect(luna['rows'], 2);
    expect(luna['top1'], 0.5);
  });

  test('Luna weight and smoothing affect learning but never use test rows', () {
    final rows = [
      for (var i = 0; i < 15; i++) ...[
        const IconExample('en', 'calculator', 'budget planning', 'train'),
        const IconExample(
          'en',
          'guitar',
          'guitar lessons',
          'train',
          cohort: 'luna',
        ),
      ],
    ];
    final base = IconNetTrainer(buckets: 256, dim: 8)..train(rows, epochs: 4);
    final weighted = IconNetTrainer(
      buckets: 256,
      dim: 8,
      labelSmoothing: 0.02,
      lunaWeight: 0.5,
      learningRate: 0.4,
    )..train(rows, epochs: 4);
    final withTest =
        IconNetTrainer(
          buckets: 256,
          dim: 8,
          labelSmoothing: 0.02,
          lunaWeight: 0.5,
          learningRate: 0.4,
        )..train([
          ...rows,
          const IconExample(
            'en',
            'calculator',
            'guitar lessons',
            'test',
            cohort: 'luna',
          ),
        ], epochs: 4);
    expect(weighted.encode(), isNot(orderedEquals(base.encode())));
    expect(weighted.encode(), orderedEquals(withTest.encode()));
    expect(() => IconNetTrainer(labelSmoothing: 1), throwsArgumentError);
    expect(() => IconNetTrainer(lunaWeight: 0), throwsArgumentError);
    expect(() => IconNetTrainer(learningRate: double.nan), throwsArgumentError);
  });

  test(
    'acceptable scoring is symmetric and never joins groups transitively',
    () {
      final winner = ConversationIconCatalog.entries.indexWhere(
        (i) => i.key == 'fork-knife',
      );
      final model = ConversationIconModel.fromBytes(
        ConversationIconModel.encode(
          seed: 42,
          buckets: 16,
          dim: 4,
          embeddings: Float32List(64),
          weights: Float32List(ConversationIconModel.outputs * 4),
          bias: Float32List(ConversationIconModel.outputs)..[winner] = 20,
        ),
      );
      final report = evaluateIconModel(
        model,
        const [
          IconExample('en', 'fork-knife', 'dinner', 'test'),
          IconExample('en', 'bowl-food', 'rice', 'test'),
          IconExample('en', 'pizza', 'pizza', 'test'),
        ],
        acceptableGroups: const [
          ['fork-knife', 'bowl-food'],
          ['bowl-food', 'pizza'],
        ],
      );
      final overall = report['overall'] as Map;
      expect(overall['top1'], 1 / 3);
      expect(overall['acceptable'], 2 / 3);
      expect(overall['category'], 1);
    },
  );

  test('generic titles train the ordinary chats label', () {
    final rows = [
      for (var i = 0; i < 60; i++) ...[
        IconExample('en', 'calculator', 'finance accounting $i', 'train'),
        IconExample('en', 'chats', 'hello friend $i', 'train'),
      ],
    ];
    final trainer = IconNetTrainer(buckets: 4096, dim: 8)
      ..train(rows, epochs: 12);
    final model = ConversationIconModel.fromBytes(trainer.encode());
    expect(model.predict('hello friend').encoded, 'phosphor:chats@amber');
    expect(
      model.predict('finance accounting').encoded,
      'phosphor:calculator@green',
    );
  });

  test(
    'temperature uses validation only and never changes a label to null',
    () {
      const buckets = 16;
      final bytes = ConversationIconModel.encode(
        seed: 42,
        buckets: buckets,
        dim: 4,
        embeddings: Float32List(buckets * 4),
        weights: Float32List(ConversationIconModel.outputs * 4),
        bias: Float32List(ConversationIconModel.outputs)
          ..[0] = 12
          ..[394] = 12,
      );
      const rows = [IconExample('en', 'briefcase', 'finance', 'calibration')];
      final first = calibrateIconModel(bytes, rows);
      final second = calibrateIconModel(bytes, [
        ...rows,
        for (var i = 0; i < 100; i++)
          IconExample('en', 'calculator', 'wrong test $i', 'test'),
      ]);
      expect(first.report, second.report);
      expect(first.report['alwaysChoose'], isTrue);
    },
  );

  test(
    'independent generic training cannot copy old positives or holdouts',
    () {
      const base = [
        IconExample('en', 'briefcase', 'Work plans', 'train'),
        IconExample('en', null, 'Hello', 'test'),
        IconExample('en', null, 'café', 'calibration'),
      ];
      const extra = [
        IconExample('en', null, 'WORK PLANS', ''),
        IconExample('en', null, 'hello!', ''),
        IconExample('en', null, 'CAFE\u0301', ''),
        IconExample('en', 'briefcase', 'another topic', ''),
        IconExample('en', null, 'hello friend', ''),
      ];
      final rows = prepareIconRejectExamples(base, extra);
      expect(rows, hasLength(1));
      expect(rows.single.title, 'hello friend');
      expect(rows.single.split, 'train');
      validateIconRejectExamples(base, rows);
      expect(() => validateIconRejectExamples(base, extra), throwsStateError);
      expect(
        () => validateIconRejectExamples(base, [...rows, ...rows]),
        throwsStateError,
      );
    },
  );

  test(
    'training feature weights survive quantization without extra runtime data',
    () {
      final rows = [
        for (var i = 0; i < 10; i++) ...[
          const IconExample(
            'en',
            'calculator',
            'common work accounting',
            'train',
          ),
          const IconExample('en', 'guitar', 'common work guitar', 'train'),
        ],
      ];
      final trainer = IconNetTrainer(buckets: 8192, dim: 8)
        ..train(rows, epochs: 4);
      final common = iconHash('w:common', iconTrainingSeed) % trainer.buckets;
      final topical =
          iconHash('w:accounting', iconTrainingSeed) % trainer.buckets;
      expect(
        trainer.featureWeights[common],
        lessThan(trainer.featureWeights[topical]),
      );
      final unused = trainer.featureWeights.indexWhere((weight) => weight == 0);
      expect(unused, greaterThanOrEqualTo(0));
      final before = trainer.embeddings.toList();
      final bytes = trainer.encode();
      expect(trainer.embeddings, before);
      expect(trainer.encode(), bytes);
      final model = ConversationIconModel.fromBytes(bytes);
      for (final feature in [common, topical, unused]) {
        for (var d = 0; d < trainer.dim; d++) {
          final offset = feature * trainer.dim + d;
          expect(
            model.embeddings[offset] * model.embeddingScales[feature],
            closeTo(
              before[offset] * trainer.featureWeights[feature],
              model.embeddingScales[feature] * 0.51 + 1e-8,
            ),
          );
        }
      }
      expect(
        model.embeddings
            .sublist(unused * trainer.dim, (unused + 1) * trainer.dim)
            .every((value) => value == 0),
        isTrue,
      );
    },
  );

  test(
    'workers can wake after a backoff when the last job is already claimed',
    () async {
      final queue = IconGenerationQueue([1]);
      final wake = Completer<void>();
      final workers = List.generate(4, (_) async {
        await wake.future;
        return queue.take();
      });
      wake.complete();
      expect(await Future.wait(workers), [1, null, null, null]);
      queue.add(2);
      expect(queue.hasNext, isTrue);
      expect(queue.take(), 2);
      expect(queue.take(), isNull);
    },
  );

  test('extra training rows cannot move or copy held-out titles', () {
    final base = [
      const IconExample('en', 'briefcase', 'keep train', 'train'),
      const IconExample('en', 'briefcase', 'keep calibration', 'calibration'),
      const IconExample('en', 'briefcase', 'keep test', 'test'),
      const IconExample('en', null, 'hello', 'test'),
    ];
    final extra = [
      const IconExample('ru', 'calculator', 'KEEP TEST', ''),
      const IconExample('en', 'briefcase', 'reserved probe', ''),
      const IconExample('en', null, 'another greeting', ''),
      for (var i = 0; i < 30; i++)
        IconExample('en', 'briefcase', 'extra $i', 'test'),
    ];
    final rows = appendIconTrainingExamples(
      base,
      extra,
      excludedTitles: ['reserved probe'],
    );
    expect(
      rows.take(base.length).map((row) => row.toJson()),
      base.map((row) => row.toJson()),
    );
    expect(rows.where((row) => row.key == 'briefcase'), hasLength(15));
    expect(rows.skip(base.length).every((row) => row.split == 'train'), isTrue);
    expect(rows.where((row) => row.key == 'calculator'), isEmpty);
    expect(rows.where((row) => row.key == null), hasLength(1));
    expect(rows.where((row) => row.title == 'reserved probe'), isEmpty);
  });

  late Directory scratch;
  setUp(() {
    final root = Directory('build/icon-classifier-tests')
      ..createSync(recursive: true);
    scratch = root.createTempSync('run-');
  });
  tearDown(() => scratch.deleteSync(recursive: true));

  test('simultaneous process owners cannot overwrite reservations', () async {
    final ledger = File('${scratch.path}/cost.json');
    final budget = IconGenerationBudget(ledger);
    addTearDown(budget.close);
    final helper = File('${scratch.path}/contender.dart');
    helper.writeAsStringSync("""
import '${File('tool/icon_classifier/budget.dart').absolute.uri}';
import 'dart:io';
void main(List<String> args) {
  IconGenerationBudget budget;
  try {
    budget = IconGenerationBudget(File(args.first));
  } catch (error) {
    stderr.writeln(error);
    stdout.writeln('refused');
    exitCode = 2;
    return;
  }
  try {
    if (args.length == 1) {
      stdout.writeln('loaded');
      stdin.readLineSync();
    }
    budget.reserve(prompt: '', maxTokens: 7500000);
  } finally {
    budget.close();
  }
}
""");
    final contender = await Process.start('dart', [helper.path, ledger.path]);
    addTearDown(() => contender.kill());
    final errors = contender.stderr.transform(utf8.decoder).join();
    final state = await contender.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .first;
    budget.reserve(prompt: '', maxTokens: 7500000);
    if (state == 'loaded') contender.stdin.writeln('reserve');
    await contender.stdin.close();
    expect(await contender.exitCode, 2);
    expect(await errors, contains('lock'));
    expect(jsonDecode(ledger.readAsStringSync())['requests'], hasLength(1));
    expect(() => IconGenerationBudget(ledger), throwsStateError);
    budget.close();
    final afterRelease = await Process.run('dart', [
      helper.path,
      ledger.path,
      'once',
    ]);
    expect(afterRelease.exitCode, isNot(0));
    expect(afterRelease.stderr, contains('USD 5 budget fence'));
    final reopened = IconGenerationBudget(ledger);
    addTearDown(reopened.close);
    expect(reopened.unknown, 1);
    expect(reopened.committed, greaterThan(3));
    expect(() => budget.reserve(prompt: '', maxTokens: 1), throwsStateError);
  });

  test(
    'a killed process releases ownership but retains uncertain charges',
    () async {
      final ledger = File('${scratch.path}/cost.json');
      final helper = File('${scratch.path}/crashed_owner.dart');
      helper.writeAsStringSync("""
import '${File('tool/icon_classifier/budget.dart').absolute.uri}';
import 'dart:io';
void main(List<String> args) {
  final budget = IconGenerationBudget(File(args.single));
  budget.reserve(prompt: '', maxTokens: 7500000);
  stdout.writeln('reserved');
  stdin.readLineSync();
  budget.close();
}
""");
      final owner = await Process.start('dart', [helper.path, ledger.path]);
      addTearDown(() => owner.kill());
      final errors = owner.stderr.transform(utf8.decoder).join();
      expect(
        await owner.stdout
            .transform(utf8.decoder)
            .transform(const LineSplitter())
            .first,
        'reserved',
      );
      expect(owner.kill(ProcessSignal.sigkill), isTrue);
      await owner.exitCode;
      await owner.stdin.close();
      expect(await errors, isEmpty);
      final recovered = IconGenerationBudget(ledger);
      addTearDown(recovered.close);
      expect(recovered.unknown, 1);
      expect(
        () => recovered.reserve(prompt: '', maxTokens: 7500000),
        throwsStateError,
      );
    },
  );

  test('classifier input identity matches the Python leakage audit', () async {
    final titles = [
      'Welcher Käfer ist das?',
      'Welcher Käfer ist das',
      'CAFE\u0301!',
      '①',
      'a_b—c',
      '你好，世界',
      'İSTANBUL',
      'ΟΣ',
      'a' * 256 + 'z',
    ];
    final result = await Process.run('python3', [
      '-c',
      'import sys,json; sys.path.insert(0,"tool/icon_classifier"); '
          'from round4_data import classifier_identity; '
          'print(json.dumps([classifier_identity(t) for t in json.loads(sys.argv[1])]))',
      jsonEncode(titles),
    ]);
    expect(result.exitCode, 0);
    expect(
      jsonDecode(result.stdout as String),
      titles.map((title) => iconWords(title).join(' ')).toList(),
    );
  });

  test('a crashed request keeps its budget reservation after restart', () {
    final file = File('${scratch.path}/cost.json');
    var budget = IconGenerationBudget(file);
    addTearDown(() => budget.close());
    final request = budget.reserve(prompt: 'synthetic', maxTokens: 12000);
    expect(budget.unknown, 1);
    final before = budget.committed;
    budget.close();
    budget = IconGenerationBudget(file);
    expect(budget.committed, before);
    expect(budget.unknown, 1);
    budget.settle(request, {
      'cost': 0.001,
      'prompt_tokens': 20,
      'completion_tokens': 50,
    });
    expect(budget.actual, 0.001);
    expect(budget.unknown, 0);
    expect(
      () => budget.reserve(prompt: '', maxTokens: 20000000),
      throwsStateError,
    );
    budget.close();
    final reopened = IconGenerationBudget(file);
    addTearDown(reopened.close);
    expect(reopened.actual, 0.001);
  });

  test('higher priced repairs reserve their full cost under the same cap', () {
    final budget = IconGenerationBudget(File('${scratch.path}/cost.json'));
    addTearDown(budget.close);
    budget.reserve(prompt: 'synthetic', maxTokens: 1000);
    final cheap = budget.committed;
    budget.reserve(
      prompt: 'synthetic',
      maxTokens: 1000,
      promptPrice: 0.4,
      completionPrice: 1.6,
    );
    expect(budget.committed, closeTo(cheap * 5, 1e-12));
    expect(
      () => budget.reserve(
        prompt: '',
        maxTokens: 4000000,
        promptPrice: 0.4,
        completionPrice: 1.6,
      ),
      throwsStateError,
    );
    expect(budget.unknown, 2);
    expect(
      () => budget.reserve(prompt: '', maxTokens: 100, promptPrice: double.nan),
      throwsStateError,
    );
  });

  test(
    'missing or excessive billed usage stops generation without resetting spend',
    () {
      final file = File('${scratch.path}/cost.json');
      final budget = IconGenerationBudget(file);
      addTearDown(budget.close);
      final request = budget.reserve(prompt: 'synthetic', maxTokens: 10);
      expect(() => budget.settle(request, {}), throwsStateError);
      expect(budget.unknown, 1);
      expect(() => budget.settle(request, {'cost': 1.0}), throwsStateError);
      expect(budget.actual, 1.0);
      budget.close();
      expect(() => IconGenerationBudget(file), throwsStateError);
    },
  );

  test('uncertain charges stay fully reserved while later usage settles', () {
    final file = File('${scratch.path}/cost.json');
    var budget = IconGenerationBudget(file);
    addTearDown(() => budget.close());
    budget.reserve(prompt: 'uncertain synthetic batch', maxTokens: 12000);
    final held = budget.committed;
    budget.close();
    budget = IconGenerationBudget(file);
    final request = budget.reserve(prompt: 'next batch', maxTokens: 12000);
    budget.settle(request, {'cost': 0.001});
    expect(budget.unknown, 1);
    expect(budget.committed, closeTo(held + 0.001, 1e-12));
    final committed = budget.committed;
    budget.close();
    budget = IconGenerationBudget(file);
    expect(budget.committed, committed);
    expect(
      () => budget.reserve(prompt: '', maxTokens: 12500000),
      throwsStateError,
    );
  });

  test('truncated batches split without losing topics or retrying forever', () {
    final keys = List.generate(31, (index) => 'topic_$index');
    var batches = [keys];
    for (var round = 0; round < 5; round++) {
      batches = [
        for (final batch in batches) ...splitIconGenerationKeys(batch),
      ];
      expect(batches.expand((batch) => batch), keys);
      expect(batches.every((batch) => batch.isNotEmpty), isTrue);
    }
    expect(batches.every((batch) => batch.length == 1), isTrue);
    expect(keys, hasLength(31));
  });

  test(
    'global NFC deduplication and per-language holdout cannot leak titles',
    () {
      final input = [
        for (final locale in ['en', 'ru'])
          for (var i = 0; i < 100; i++)
            IconExample(locale, 'briefcase', '$locale title $i', ''),
        const IconExample('en', 'coffee', 'café', ''),
        const IconExample('ru', 'coffee', 'CAFE\u0301', ''),
        const IconExample('en', null, 'hello', ''),
      ];
      final rows = splitIconDataset(input);
      expect(
        rows.where((row) => normalizeIconTitle(row.title) == 'café'),
        hasLength(1),
      );
      expect(
        rows
            .where((row) => row.key == null)
            .every((row) => row.split != 'train'),
        isTrue,
      );
      for (final locale in ['en', 'ru']) {
        final local = rows
            .where((row) => row.locale == locale && row.key != null)
            .toList();
        expect(
          local.where((row) => row.split != 'train'),
          hasLength((local.length * 0.1).round()),
        );
      }
      final path = '${scratch.path}/titles.jsonl.gz';
      writeIconDataset(rows, path);
      expect(
        readIconDataset(path).map((row) => row.toJson()),
        rows.map((row) => row.toJson()),
      );
      expect(
        iconGenerationPrompt('ru', ['calculator'], 12),
        contains('calculator (Money & finance)'),
      );
    },
  );

  test(
    'the Dart trainer fits a tiny fixture and reproduces the same int8 asset',
    () {
      final rows = [
        for (var i = 0; i < 12; i++) ...[
          const IconExample(
            'en',
            'calculator',
            'accounting budget calculator',
            'train',
          ),
          const IconExample(
            'ru',
            'calculator',
            'Бухгалтерия и расчёты',
            'train',
          ),
          const IconExample(
            'en',
            'airplane-tilt',
            'Vacation in Rome flight',
            'train',
          ),
        ],
      ];
      final first = IconNetTrainer(buckets: 512, dim: 16)
        ..train(rows, epochs: 30);
      final second = IconNetTrainer(buckets: 512, dim: 16)
        ..train(rows, epochs: 30);
      final bytes = first.encode();
      expect(bytes, second.encode());
      final model = ConversationIconModel.fromBytes(bytes);
      expect(
        model.predict('Бухгалтерия и расчёты').encoded,
        'phosphor:calculator@green',
      );
      expect(
        model.predict('Vacation in Rome flight').encoded,
        'phosphor:airplane-tilt@cyan',
      );
    },
  );
}
