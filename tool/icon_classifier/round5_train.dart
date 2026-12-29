// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:unboundchat/services/icon_classifier/icon_model.dart';

import 'data.dart';
import 'evaluation.dart';
import 'training.dart';

/// One offline trial. It cannot see test rows, even during calibration.
void main(List<String> args) {
  if (args.length != 9) {
    throw ArgumentError(
      'id dim buckets epochs rate smoothing lunaWeight head compactLocaleWeight',
    );
  }
  final id = args[0];
  if (!RegExp(r'^[a-z0-9_]+$').hasMatch(id)) {
    throw ArgumentError('Invalid trial ID');
  }
  final rows = readIconDataset().where((r) => r.split != 'test').toList();
  final epochs = int.parse(args[3]);
  final trainer = IconNetTrainer(
    dim: int.parse(args[1]),
    buckets: int.parse(args[2]),
    learningRate: double.parse(args[4]),
    labelSmoothing: double.parse(args[5]),
    lunaWeight: double.parse(args[6]),
    hierarchical: args[7] == 'hierarchical',
    compactLocaleWeight: double.parse(args[8]),
  );
  final watch = Stopwatch()..start();
  trainer.train(
    rows,
    epochs: epochs,
    patience: 4,
    progress: (epoch, loss) {
      stdout.writeln(
        'TRIAL $id epoch=$epoch loss=${loss.toStringAsFixed(5)} seconds=${watch.elapsed.inSeconds}',
      );
    },
  );
  final calibration = calibrateIconModel(trainer.encode(), rows);
  final bytes = trainer.encode(temperature: calibration.temperature);
  final model = ConversationIconModel.fromBytes(bytes);
  final metrics = evaluateIconModel(model, [
    for (final r in rows)
      if (r.split == 'calibration')
        IconExample(
          r.locale,
          r.key,
          r.title,
          'test',
          cohort: r.cohort,
          wasGeneric: r.wasGeneric,
        ),
  ]);
  final old = (metrics['oldFrozenTopical'] as Map)['overall'] as Map;
  final luna = (metrics['lunaTest'] as Map)['overall'] as Map;
  final score =
      0.7 * ((old['top1'] as num) + (old['top3'] as num)) / 2 +
      0.3 * ((luna['top1'] as num) + (luna['top3'] as num)) / 2;
  final report = {
    'id': id,
    'split': 'calibration',
    'testRowsUsed': 0,
    'selectionRule':
        '0.7 * mean(old topical top1, top3) + 0.3 * mean(Luna top1, top3), validation only',
    'selectionScore': score,
    'hyperparameters': {
      'dim': trainer.dim,
      'buckets': trainer.buckets,
      'epochs': epochs,
      'learningRate': trainer.learningRate,
      'labelSmoothing': trainer.labelSmoothing,
      'lunaWeight': trainer.lunaWeight,
      'compactLocaleWeight': trainer.compactLocaleWeight,
      'formatVersion': ConversationIconModel.formatVersion,
      'featureVersion': ConversationIconModel.featureVersion,
      'oldWeight': 1,
      'head': trainer.hierarchical ? 'hierarchical' : 'flat_auxiliary',
      'featureDropout': 0.125,
      'patience': 4,
      'seed': trainer.seed,
    },
    'bestEpoch': trainer.bestEpoch,
    'epochsRun': trainer.history.last['epoch'],
    'assetBytes': bytes.length,
    'calibration': calibration.report,
    'validationMetrics': metrics,
    'history': trainer.history,
    'elapsedSeconds': watch.elapsed.inSeconds,
  };
  final prefix = 'tool/icon_classifier/data/round5_work/$id';
  File('$prefix.bin').writeAsBytesSync(bytes);
  File('$prefix.json').writeAsStringSync(
    '${const JsonEncoder.withIndent('  ').convert(report)}\n',
  );
  stdout.writeln(
    'TRIAL_DONE id=$id score=$score oldTop1=${old['top1']} oldTop3=${old['top3']} lunaTop1=${luna['top1']} lunaTop3=${luna['top3']} bytes=${bytes.length} bestEpoch=${trainer.bestEpoch}',
  );
}
