// SPDX-License-Identifier: MIT
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:unboundchat/features/chat/domain/conversation_icon_catalog.dart';
import 'package:unboundchat/services/icon_classifier/icon_model.dart';
import 'data.dart';

/// Only validation rows set temperature. The model always returns a label.
({double temperature, Map<String, dynamic> report}) calibrateIconModel(
  Uint8List bytes,
  List<IconExample> rows,
) {
  final calibration = rows.where((row) => row.split == 'calibration').toList();
  if (calibration.isEmpty) throw StateError('No validation examples');
  var bestBrier = double.infinity;
  var temperature = 1.0;
  for (final candidate in [0.5, 0.75, 1.0, 1.25, 1.5, 2.0]) {
    final model = ConversationIconModel.fromBytes(
      calibrateIconBytes(bytes, temperature: candidate),
    );
    var brier = 0.0;
    for (final row in calibration) {
      final prediction = model.predict(row.title);
      final correct =
          ConversationIconCatalog.entries[prediction.classIndex].key ==
          (row.key ?? 'chats');
      brier += math.pow(prediction.confidence - (correct ? 1 : 0), 2);
    }
    brier /= calibration.length;
    if (brier < bestBrier) {
      bestBrier = brier;
      temperature = candidate;
    }
  }
  return (
    temperature: temperature,
    report: {
      'split': 'calibration',
      'brier': bestBrier,
      'rows': calibration.length,
      'temperature': temperature,
      'rule': 'Minimum winner Brier score on validation only',
      'confidenceRule':
          'Winner softmax probability; hierarchical assets use category times within-category probability',
      'alwaysChoose': true,
    },
  );
}

Uint8List calibrateIconBytes(Uint8List bytes, {required double temperature}) {
  final result = Uint8List.fromList(bytes);
  ByteData.sublistView(result).setFloat32(68, temperature, Endian.little);
  return result;
}

/// Exact labels, catalog category of the chosen icon, and predeclared synonyms.
/// A synonym hit never changes exact-label or category scores.
Map<String, dynamic> evaluateIconModel(
  ConversationIconModel model,
  List<IconExample> rows, {
  List<List<String>> acceptableGroups = const [],
}) {
  final selected = rows.where((row) => row.split == 'test').toList();
  final predictions = {
    for (final row in selected) row: model.predict(row.title),
  };
  Map<String, dynamic> measure(List<IconExample> subset) {
    var top1 = 0;
    var top3 = 0;
    var category = 0;
    var acceptable = 0;
    for (final row in subset) {
      final prediction = predictions[row]!;
      final keys = prediction.ranked
          .map((i) => ConversationIconCatalog.entries[i].key)
          .toList();
      final expected = row.key ?? 'chats';
      final correct = keys.first == expected;
      if (correct) top1++;
      if (keys.contains(expected)) top3++;
      if (ConversationIconCatalog.byKey(keys.first)!.category ==
          ConversationIconCatalog.byKey(expected)!.category) {
        category++;
      }
      if (correct ||
          acceptableGroups.any(
            (g) => g.contains(expected) && g.contains(keys.first),
          )) {
        acceptable++;
      }
    }
    final n = subset.length;
    return {
      'rows': n,
      'top1': n == 0 ? 0.0 : top1 / n,
      'top3': n == 0 ? 0.0 : top3 / n,
      'category': n == 0 ? 0.0 : category / n,
      'acceptable': n == 0 ? 0.0 : acceptable / n,
    };
  }

  Map<String, dynamic> cohort(List<IconExample> subset) {
    final locales = subset.map((r) => r.locale).toSet().toList()..sort();
    return {
      'overall': measure(subset),
      'perLanguage': {
        for (final locale in locales)
          locale: measure(subset.where((r) => r.locale == locale).toList()),
      },
    };
  }

  return {
    ...cohort(selected),
    'oldFrozenTopical': cohort(
      selected.where((r) => r.cohort == 'old' && !r.wasGeneric).toList(),
    ),
    'oldFrozenAll': cohort(selected.where((r) => r.cohort == 'old').toList()),
    'newTest': cohort(selected.where((r) => r.cohort == 'new').toList()),
    'lunaTest': cohort(selected.where((r) => r.cohort == 'luna').toList()),
    'genericAsChats': measure(selected.where((r) => r.wasGeneric).toList()),
  };
}
