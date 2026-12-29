// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:unboundchat/services/icon_classifier/icon_model.dart';
import 'data.dart';
import 'evaluation.dart';
import 'training.dart';

void main(List<String> args) {
  final rows = readIconDataset();
  final trainer = IconNetTrainer();
  final watch = Stopwatch()..start();
  trainer.train(
    rows,
    progress: (epoch, loss) {
      stdout.writeln(
        'epoch=$epoch loss=${loss.toStringAsFixed(5)} elapsedSeconds=${watch.elapsed.inSeconds}',
      );
    },
  );
  final calibration = calibrateIconModel(trainer.encode(), rows);
  final bytes = trainer.encode(temperature: calibration.temperature);
  File(
    'assets/models/conversation_icons.bin',
  ).writeAsBytesSync(bytes, flush: true);
  final model = ConversationIconModel.fromBytes(bytes);
  final report = evaluateIconModel(model, [
    for (final row in rows)
      if (row.split == 'calibration')
        IconExample(
          row.locale,
          row.key,
          row.title,
          'test',
          cohort: row.cohort,
          wasGeneric: row.wasGeneric,
        ),
  ]);
  File('tool/icon_classifier/data/calibration.json').writeAsStringSync(
    '${const JsonEncoder.withIndent('  ').convert(calibration.report)}\n',
  );
  File('tool/icon_classifier/data/validation.json').writeAsStringSync(
    '${const JsonEncoder.withIndent('  ').convert({'split': 'calibration', 'testRowsUsed': 0, 'trainingRowsInDataset': rows.length, 'head': trainer.hierarchical ? 'hierarchical' : 'flat_with_auxiliary_category', 'featureDropout': 0.125, 'bestEpoch': trainer.bestEpoch, 'history': trainer.history, 'metrics': report})}\n',
  );
  stdout.writeln(
    'TRAINED bytes=${bytes.length} temperature=${calibration.temperature} bestEpoch=${trainer.bestEpoch} elapsedSeconds=${watch.elapsed.inSeconds}',
  );
}
