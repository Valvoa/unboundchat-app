// SPDX-License-Identifier: MIT
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:unboundchat/features/chat/domain/conversation_icon_catalog.dart';
import 'package:unboundchat/services/icon_classifier/icon_features.dart';
import 'package:unboundchat/services/icon_classifier/icon_model.dart';
import 'data.dart';

/// Low-rank icon net with optional hierarchy and auxiliary category loss.
/// Validation picks a checkpoint; final test rows never enter this routine.
final class IconNetTrainer {
  IconNetTrainer({
    this.buckets = 65536,
    this.dim = 64,
    this.seed = iconTrainingSeed,
    this.hierarchical = false,
    this.learningRate = 0.65,
    this.labelSmoothing = 0,
    this.lunaWeight = 1,
    this.compactLocaleWeight = 1,
  }) {
    if (learningRate <= 0 ||
        !learningRate.isFinite ||
        labelSmoothing < 0 ||
        labelSmoothing >= 1 ||
        !labelSmoothing.isFinite ||
        lunaWeight <= 0 ||
        !lunaWeight.isFinite ||
        compactLocaleWeight <= 0 ||
        !compactLocaleWeight.isFinite) {
      throw ArgumentError('Invalid training hyperparameters');
    }
    final random = math.Random(seed);
    embeddings = Float32List(buckets * dim);
    for (var i = 0; i < embeddings.length; i++) {
      embeddings[i] = (random.nextDouble() - 0.5) / dim;
    }
    weights = Float32List(ConversationIconModel.outputs * dim);
    bias = Float32List(ConversationIconModel.outputs);
    featureWeights = Float32List(buckets)..fillRange(0, buckets, 1);
  }
  final int buckets;
  final int dim;
  final int seed;
  final bool hierarchical;
  final double learningRate;
  final double labelSmoothing;
  final double lunaWeight;
  final double compactLocaleWeight;
  int get classes => ConversationIconCatalog.entries.length;
  late final Float32List embeddings;
  late final Float32List weights;
  late final Float32List bias;
  late final Float32List featureWeights;

  /// Validation-only checkpoint scores.
  final history = <Map<String, num>>[];

  /// Chosen validation checkpoint; zero means no validation rows were supplied.
  int bestEpoch = 0;

  void train(
    List<IconExample> data, {
    int epochs = 48,
    int patience = 5,
    bool dropFeatures = true,
    void Function(int epoch, double loss)? progress,
  }) {
    final indices = {
      for (var i = 0; i < classes; i++)
        ConversationIconCatalog.entries[i].key: i,
    };
    final samples = data
        .where((row) => row.split == 'train')
        .map(
          (row) => (
            features: iconFeatures(row.title, buckets: buckets, seed: seed),
            target: indices[row.key ?? 'chats']!,
            weight:
                (row.cohort == 'luna' ? lunaWeight : 1.0) *
                (const {'zh', 'zh_TW', 'ja', 'ko'}.contains(row.locale)
                    ? compactLocaleWeight
                    : 1.0),
          ),
        )
        .where((row) => row.features.isNotEmpty)
        .toList();
    if (samples.isEmpty) throw StateError('No training examples');
    final validation = data
        .where((row) => row.split == 'calibration')
        .map(
          (row) => (
            features: iconFeatures(row.title, buckets: buckets, seed: seed),
            target: indices[row.key ?? 'chats']!,
            cohort: row.cohort,
            generic: row.wasGeneric,
          ),
        )
        .toList();
    final documents = Uint32List(buckets);
    final occurrences = Uint32List(buckets);
    final classCounts = Uint32List(classes);
    for (final sample in samples) {
      classCounts[sample.target]++;
      for (final feature in sample.features) {
        occurrences[feature]++;
      }
      for (final feature in sample.features.toSet()) {
        documents[feature]++;
      }
    }
    var weightedSum = 0.0;
    var count = 0;
    for (var f = 0; f < buckets; f++) {
      final value = 1 + math.log((samples.length + 1) / (documents[f] + 1));
      featureWeights[f] = documents[f] == 0 ? 0 : value;
      weightedSum += value * occurrences[f];
      count += occurrences[f];
    }
    for (var f = 0; f < buckets; f++) {
      featureWeights[f] = math.min(
        2,
        featureWeights[f] / (weightedSum / count),
      );
    }
    final balance = [
      for (final n in classCounts)
        n == 0
            ? 1.0
            : math.sqrt(
                samples.length /
                    (classCounts.where((count) => count > 0).length * n),
              ),
    ];
    final groups = [
      for (var g = 0; g < ConversationIconModel.categories; g++)
        [
          for (var c = 0; c < classes; c++)
            if (ConversationIconModel.categoryOf[c] == g) c,
        ],
    ];
    final categoryOutputs = List.generate(
      ConversationIconModel.categories,
      (g) => classes + g,
    );
    final random = math.Random(seed);
    final allClasses = List.generate(classes, (c) => c);
    final hidden = Float64List(dim);
    final gradient = Float64List(dim);
    final scores = Float64List(ConversationIconModel.outputs);
    var bestMetric = double.negativeInfinity;
    var stale = 0;
    Float32List? bestEmbedding;
    Float32List? bestWeights;
    Float32List? bestBias;
    for (var epoch = 0; epoch < epochs; epoch++) {
      samples.shuffle(random);
      final rate = learningRate * math.pow(0.96, epoch) + 0.04;
      var loss = 0.0;
      for (final sample in samples) {
        hidden.fillRange(0, dim, 0);
        gradient.fillRange(0, dim, 0);
        final dropoutMask = dropFeatures ? random.nextInt(8) : -1;
        // One mask per title drops a feature and all its repeated copies.
        // The correction keeps the expected mean equal to inference's mean.
        final inverse = (dropFeatures ? 8 / 7 : 1) / sample.features.length;
        for (final f in sample.features) {
          if (dropFeatures && (f & 7) == dropoutMask) {
            continue;
          }
          final offset = f * dim;
          final scale = featureWeights[f] * inverse;
          for (var d = 0; d < dim; d++) {
            hidden[d] += embeddings[offset + d] * scale;
          }
        }
        final group = ConversationIconModel.categoryOf[sample.target];
        final selectedIcons = hierarchical
            ? groups[group]
            : (epoch >= epochs - 4 || epoch % 8 == 7)
            ? allClasses
            : <int>[sample.target];
        if (!hierarchical && !identical(selectedIcons, allClasses)) {
          final seen = <int>{sample.target};
          while (selectedIcons.length < math.min(49, classes)) {
            final candidate = random.nextInt(classes);
            if (seen.add(candidate)) selectedIcons.add(candidate);
          }
        }
        for (final selected in [categoryOutputs, selectedIcons]) {
          final target = identical(selected, categoryOutputs)
              ? classes + group
              : sample.target;
          var maximum = double.negativeInfinity;
          for (final c in selected) {
            var score = bias[c].toDouble();
            for (var d = 0; d < dim; d++) {
              score += weights[c * dim + d] * hidden[d];
            }
            scores[c] = score;
            maximum = math.max(maximum, score);
          }
          var sum = 0.0;
          for (final c in selected) {
            scores[c] = math.exp(scores[c] - maximum);
            sum += scores[c];
          }
          loss -= math.log(math.max(1e-30, scores[target] / sum));
          for (final c in selected) {
            final step =
                rate *
                (identical(selected, categoryOutputs) && !hierarchical
                    ? 0.15
                    : 1) *
                balance[sample.target] *
                sample.weight *
                (scores[c] / sum -
                    ((c == target ? 1 - labelSmoothing : 0) +
                        labelSmoothing / selected.length));
            for (var d = 0; d < dim; d++) {
              final offset = c * dim + d;
              gradient[d] += step * weights[offset];
              weights[offset] -= step * hidden[d];
            }
            bias[c] -= step;
          }
        }
        for (final f in sample.features) {
          if (dropFeatures && (f & 7) == dropoutMask) {
            continue;
          }
          final offset = f * dim;
          final scale = featureWeights[f] * inverse;
          for (var d = 0; d < dim; d++) {
            embeddings[offset + d] -= gradient[d] * scale;
          }
        }
      }
      progress?.call(epoch + 1, loss / samples.length);
      if (validation.isEmpty || (epoch + 1).isOdd && epoch + 1 != epochs) {
        continue;
      }
      final model = ConversationIconModel.fromBytes(encode());
      var correct = 0;
      var top3 = 0;
      var oldN = 0;
      var oldCorrect = 0;
      var oldTop3 = 0;
      var lunaN = 0;
      var lunaCorrect = 0;
      var lunaTop3 = 0;
      for (final row in validation) {
        final prediction = model.predictFeatures(row.features);
        if (prediction.classIndex == row.target) correct++;
        if (prediction.ranked.contains(row.target)) top3++;
        if (row.cohort == 'old' && !row.generic) {
          oldN++;
          if (prediction.classIndex == row.target) oldCorrect++;
          if (prediction.ranked.contains(row.target)) oldTop3++;
        } else if (row.cohort == 'luna') {
          lunaN++;
          if (prediction.classIndex == row.target) lunaCorrect++;
          if (prediction.ranked.contains(row.target)) lunaTop3++;
        }
      }
      // Freeze this objective before trials: protect the old data distribution
      // while rewarding transfer to Luna. Tests never enter this calculation.
      final metric = oldN > 0 && lunaN > 0
          ? 0.7 * (oldCorrect + oldTop3) / (2 * oldN) +
                0.3 * (lunaCorrect + lunaTop3) / (2 * lunaN)
          : (correct + top3) / (2 * validation.length);
      history.add({
        'epoch': epoch + 1,
        'top1': correct / validation.length,
        'top3': top3 / validation.length,
        'selectionScore': metric,
        if (oldN > 0) 'oldTopicalTop1': oldCorrect / oldN,
        if (oldN > 0) 'oldTopicalTop3': oldTop3 / oldN,
        if (lunaN > 0) 'lunaTop1': lunaCorrect / lunaN,
        if (lunaN > 0) 'lunaTop3': lunaTop3 / lunaN,
      });
      if (metric > bestMetric + 0.0001) {
        bestMetric = metric;
        bestEpoch = epoch + 1;
        stale = 0;
        bestEmbedding = Float32List.fromList(embeddings);
        bestWeights = Float32List.fromList(weights);
        bestBias = Float32List.fromList(bias);
      } else if (++stale >= patience) {
        break;
      }
    }
    if (bestEmbedding != null) {
      embeddings.setAll(0, bestEmbedding);
      weights.setAll(0, bestWeights!);
      bias.setAll(0, bestBias!);
    }
  }

  Uint8List encode({double temperature = 1}) {
    final folded = Float32List(embeddings.length);
    for (var f = 0; f < buckets; f++) {
      for (var d = 0; d < dim; d++) {
        folded[f * dim + d] = embeddings[f * dim + d] * featureWeights[f];
      }
    }
    return ConversationIconModel.encode(
      seed: seed,
      buckets: buckets,
      dim: dim,
      embeddings: folded,
      weights: weights,
      bias: bias,
      temperature: temperature,
      hierarchical: hierarchical,
    );
  }
}
