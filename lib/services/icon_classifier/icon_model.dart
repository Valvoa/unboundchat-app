// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import '../../features/chat/domain/conversation_icon_catalog.dart';
import 'icon_features.dart';

/// Content-free reasons an asset is refused, stable across obfuscation.
enum IconModelFailure {
  size,
  magic,
  version,
  shape,
  catalog,
  features,
  calibration,
  payload,
  weights,
}

/// Keeps a precise refusal reason without exposing any asset contents.
final class IconModelFormatException extends FormatException {
  const IconModelFormatException(this.reason) : super('Invalid icon model');
  final IconModelFailure reason;
}

/// A local model decision; class IDs and topics never belong in logs.
final class IconPrediction {
  const IconPrediction(this.ranked, this.confidence);
  final List<int> ranked;

  /// Probability of the chosen icon, used only for coarse local diagnostics.
  final double confidence;
  int get classIndex => ranked.first;
  String get encoded => ConversationIconCatalog.entries[classIndex].encoded;
  String get confidenceBucket => confidence >= 0.8
      ? 'high'
      : confidence >= 0.5
      ? 'medium'
      : 'low';
}

/// Quantized embedding mean with flat or hierarchical softmax heads.
/// The complete payload is hashed as well as the compiled catalog identity.
final class ConversationIconModel {
  ConversationIconModel._(
    this.seed,
    this.buckets,
    this.dim,
    this.temperature,
    this.hierarchical,
    this.embeddingScales,
    this.embeddings,
    this.weightScales,
    this.weights,
    this.bias,
  );
  static const maximumBytes = 3000000;
  static const formatVersion = 4;
  static const featureVersion = 4;
  static const headerBytes = 104;
  static const _magic = 'UBICON04';
  // Bit 16 carries the reserved-code verdict alongside both decoded bytes.
  static final _expandedPairs = Uint32List.fromList([
    for (var byte = 0; byte < 256; byte++)
      (byte & 15 | (byte & 8 == 0 ? 0 : 240)) |
          ((byte >> 4 | (byte & 128 == 0 ? 0 : 240)) << 8) |
          ((byte & 15) == 8 || byte >> 4 == 8 ? 1 << 16 : 0),
  ]);
  final int seed;
  final int buckets;
  final int dim;
  final double temperature;

  /// Whether probabilities use a category head before the icon head.
  final bool hierarchical;
  final Float32List embeddingScales;
  final Int8List embeddings;
  final Float32List weightScales;
  final Int8List weights;
  final Float32List bias;

  /// Immutable catalog mapping, shared by training and inference.
  static final categoryOf = List<int>.unmodifiable([
    for (final icon in ConversationIconCatalog.entries)
      ConversationIconCatalog.categories.indexWhere(
        (c) => c.name == icon.category,
      ),
  ]);

  /// Number of fixed catalog categories.
  static int get categories => ConversationIconCatalog.categories.length;

  /// Icon logits followed by category logits.
  static int get outputs => ConversationIconCatalog.entries.length + categories;

  /// The ordinary catalog label for empty or generic titles.
  static int get defaultClass =>
      ConversationIconCatalog.entries.indexWhere((c) => c.key == 'chats');

  static ConversationIconModel fromBytes(Uint8List bytes) {
    void require(bool valid, IconModelFailure reason) {
      if (!valid) throw IconModelFormatException(reason);
    }

    require(
      bytes.length >= headerBytes && bytes.length <= maximumBytes,
      IconModelFailure.size,
    );
    final data = ByteData.sublistView(bytes);
    require(
      ascii.decode(bytes.sublist(0, 8), allowInvalid: true) == _magic,
      IconModelFailure.magic,
    );
    require(
      data.getUint32(8, Endian.little) == formatVersion,
      IconModelFailure.version,
    );
    final seed = data.getUint32(12, Endian.little);
    final buckets = data.getUint32(16, Endian.little);
    final dim = data.getUint32(20, Endian.little);
    final classes = data.getUint32(24, Endian.little);
    require(
      buckets > 0 && buckets <= 131072 && dim > 0 && dim <= 128,
      IconModelFailure.shape,
    );
    require(
      classes == ConversationIconCatalog.entries.length,
      IconModelFailure.shape,
    );
    final digest = bytes
        .sublist(28, 60)
        .map((v) => v.toRadixString(16).padLeft(2, '0'))
        .join();
    require(digest == ConversationIconCatalog.digest, IconModelFailure.catalog);
    require(
      data.getUint32(60, Endian.little) == featureVersion,
      IconModelFailure.features,
    );
    final temperature = data.getFloat32(68, Endian.little);
    require(
      data.getUint32(64, Endian.little) <= 1,
      IconModelFailure.calibration,
    );
    require(
      temperature.isFinite && temperature > 0,
      IconModelFailure.calibration,
    );
    require(
      bytes.length ==
          headerBytes + buckets * (4 + (dim + 1) ~/ 2) + outputs * (8 + dim),
      IconModelFailure.shape,
    );
    require(
      _sameBytes(
        bytes.sublist(72, 104),
        sha256.convert(Uint8List.sublistView(bytes, headerBytes)).bytes,
      ),
      IconModelFailure.payload,
    );
    var offset = headerBytes;
    Float32List floats(int count, {bool positive = false}) {
      final values = Float32List(count);
      for (var i = 0; i < count; i++) {
        final value = data.getFloat32(offset, Endian.little);
        require(
          value.isFinite && (!positive || value > 0),
          IconModelFailure.weights,
        );
        values[i] = value;
        offset += 4;
      }
      return values;
    }

    Int8List ints(int count) {
      // Retain only output weights, not the packed embedding payload as well.
      final values = Int8List.fromList(
        Int8List.sublistView(bytes, offset, offset + count),
      );
      offset += count;
      return values;
    }

    final embeddingScales = floats(buckets, positive: true);
    // Expand once at load: inference keeps the same int8 arithmetic and cost.
    final embeddings = Int8List(buckets * dim);
    final expanded = ByteData.sublistView(embeddings);
    var destination = 0;
    var invalid = 0;
    final pairs = dim ~/ 2;
    for (var row = 0; row < buckets; row++) {
      var pairIndex = 0;
      for (; pairIndex + 1 < pairs; pairIndex += 2) {
        final packed = data.getUint16(offset, Endian.little);
        offset += 2;
        final low = _expandedPairs[packed & 255];
        final high = _expandedPairs[packed >> 8];
        expanded.setUint32(
          destination,
          (low & 65535) | ((high & 65535) << 16),
          Endian.little,
        );
        destination += 4;
        invalid |= (low | high) >> 16;
      }
      for (; pairIndex < pairs; pairIndex++) {
        final packed = bytes[offset++];
        final decoded = _expandedPairs[packed];
        expanded.setUint16(destination, decoded & 65535, Endian.little);
        destination += 2;
        invalid |= decoded >> 16;
      }
      if (dim.isOdd) {
        final packed = bytes[offset++];
        final pair = _expandedPairs[packed];
        embeddings[destination++] = pair;
        invalid |= (pair >> 16) | (packed >> 4);
      }
    }
    require(invalid == 0, IconModelFailure.weights);
    final weightScales = floats(outputs, positive: true);
    final weights = ints(outputs * dim);
    final bias = floats(outputs);
    return ConversationIconModel._(
      seed,
      buckets,
      dim,
      temperature,
      data.getUint32(64, Endian.little) == 1,
      embeddingScales,
      embeddings,
      weightScales,
      weights,
      bias,
    );
  }

  IconPrediction predict(String title) =>
      predictFeatures(iconFeatures(title, buckets: buckets, seed: seed));

  IconPrediction predictFeatures(List<int> features) {
    if (features.isEmpty) {
      return IconPrediction([defaultClass], 1);
    }
    final hidden = Float64List(dim);
    final count = features.length;
    for (var i = 0; i < count;) {
      final feature = features[i++];
      final start = i;
      while (i < count && features[i] == feature) {
        i++;
      }
      final copies = i - start + 1;
      final offset = feature * dim;
      final scale = embeddingScales[feature] / count;
      if (copies == 1) {
        for (var d = 0; d < dim; d++) {
          hidden[d] += embeddings[offset + d] * scale;
        }
      } else {
        // Reuse the product, retaining the exact serial addition order. A
        // multiplication by copies would change Float64 rounding and ties.
        for (var d = 0; d < dim; d++) {
          final term = embeddings[offset + d] * scale;
          var sum = hidden[d];
          sum += term;
          sum += term;
          if (copies > 2) sum += term;
          if (copies > 3) sum += term;
          for (var copy = 4; copy < copies; copy++) {
            sum += term;
          }
          hidden[d] = sum;
        }
      }
    }
    final classes = ConversationIconCatalog.entries.length;
    // The auxiliary training head is not needed by flat inference.
    final scores = Float64List(hierarchical ? bias.length : classes);
    for (var c = 0; c < scores.length; c++) {
      var score = 0.0;
      final offset = c * dim;
      // Keep serial Float64 addition order while reducing loop overhead.
      var d = 0;
      for (; d + 7 < dim; d += 8) {
        score += weights[offset + d] * hidden[d];
        score += weights[offset + d + 1] * hidden[d + 1];
        score += weights[offset + d + 2] * hidden[d + 2];
        score += weights[offset + d + 3] * hidden[d + 3];
        score += weights[offset + d + 4] * hidden[d + 4];
        score += weights[offset + d + 5] * hidden[d + 5];
        score += weights[offset + d + 6] * hidden[d + 6];
        score += weights[offset + d + 7] * hidden[d + 7];
      }
      for (; d < dim; d++) {
        score += weights[offset + d] * hidden[d];
      }
      scores[c] = (score * weightScales[c] + bias[c]) / temperature;
    }
    final probabilities = Float64List(classes);
    if (!hierarchical) {
      var maximum = double.negativeInfinity;
      for (var c = 0; c < classes; c++) {
        maximum = math.max(maximum, scores[c]);
      }
      var sum = 0.0;
      for (var c = 0; c < classes; c++) {
        probabilities[c] = math.exp(scores[c] - maximum);
        sum += probabilities[c];
      }
      for (var c = 0; c < classes; c++) {
        probabilities[c] /= sum;
      }
    } else {
      final categoryMax = scores.skip(classes).reduce(math.max);
      var categorySum = 0.0;
      final iconMax = Float64List(categories)
        ..fillRange(0, categories, double.negativeInfinity);
      final iconSum = Float64List(categories);
      for (var c = 0; c < categories; c++) {
        categorySum += math.exp(scores[classes + c] - categoryMax);
      }
      for (var c = 0; c < classes; c++) {
        final group = categoryOf[c];
        iconMax[group] = math.max(iconMax[group], scores[c]);
      }
      for (var c = 0; c < classes; c++) {
        final group = categoryOf[c];
        iconSum[group] += math.exp(scores[c] - iconMax[group]);
      }
      for (var c = 0; c < classes; c++) {
        final group = categoryOf[c];
        probabilities[c] =
            math.exp(scores[classes + group] - categoryMax) /
            categorySum *
            math.exp(scores[c] - iconMax[group]) /
            iconSum[group];
      }
    }
    final best = <int>[];
    for (var c = 0; c < classes; c++) {
      final probability = probabilities[c];
      var position = 0;
      while (position < best.length &&
          probabilities[best[position]] >= probability) {
        position++;
      }
      if (position < 3) {
        best.insert(position, c);
        if (best.length > 3) best.removeLast();
      }
    }
    return IconPrediction(best, probabilities[best.first]);
  }

  /// Version 4 packs symmetric int4 embeddings, with int8 output weights.
  /// Each row has a float32 scale; odd embedding rows have zero high padding.
  /// Kept here so validation always measures the shipped quantization.
  static Uint8List encode({
    required int seed,
    required int buckets,
    required int dim,
    required Float32List embeddings,
    required Float32List weights,
    required Float32List bias,
    double temperature = 1,
    bool hierarchical = false,
  }) {
    if (embeddings.length != buckets * dim ||
        weights.length != outputs * dim ||
        bias.length != outputs) {
      throw ArgumentError('Icon model dimensions disagree');
    }
    final bytes = Uint8List(
      headerBytes + buckets * (4 + (dim + 1) ~/ 2) + outputs * (8 + dim),
    );
    if (bytes.length > maximumBytes) {
      throw ArgumentError('Icon model too large');
    }
    final data = ByteData.sublistView(bytes);
    bytes.setRange(0, 8, ascii.encode(_magic));
    for (final pair in [
      (8, formatVersion),
      (12, seed),
      (16, buckets),
      (20, dim),
      (24, ConversationIconCatalog.entries.length),
      (60, featureVersion),
    ]) {
      data.setUint32(pair.$1, pair.$2, Endian.little);
    }
    bytes.setRange(28, 60, [
      for (var i = 0; i < 64; i += 2)
        int.parse(
          ConversationIconCatalog.digest.substring(i, i + 2),
          radix: 16,
        ),
    ]);
    data.setUint32(64, hierarchical ? 1 : 0, Endian.little);
    data.setFloat32(68, temperature, Endian.little);
    var offset = headerBytes;
    void quantize(Float32List values, int rows, {bool packed = false}) {
      final limit = packed ? 7 : 127;
      final scales = Float32List(rows);
      for (var row = 0; row < rows; row++) {
        var largest = 0.0;
        for (var d = 0; d < dim; d++) {
          largest = math.max(largest, values[row * dim + d].abs());
        }
        scales[row] = largest == 0 ? 1 : largest / limit;
        data.setFloat32(offset, scales[row], Endian.little);
        offset += 4;
      }
      for (var row = 0; row < rows; row++) {
        for (var d = 0; d < dim; d++) {
          final value = (values[row * dim + d] / scales[row]).round().clamp(
            -limit,
            limit,
          );
          if (packed) {
            if (d.isEven) {
              bytes[offset] = value & 15;
              if (d + 1 == dim) offset++;
            } else {
              bytes[offset++] |= (value & 15) << 4;
            }
          } else {
            data.setInt8(offset++, value);
          }
        }
      }
    }

    quantize(embeddings, buckets, packed: true);
    quantize(weights, outputs);
    for (final value in bias) {
      data.setFloat32(offset, value, Endian.little);
      offset += 4;
    }
    bytes.setRange(
      72,
      104,
      sha256.convert(Uint8List.sublistView(bytes, headerBytes)).bytes,
    );
    // Training must fail here rather than ship an unreadable artifact.
    fromBytes(bytes);
    return bytes;
  }
}

bool _sameBytes(List<int> first, List<int> second) {
  if (first.length != second.length) return false;
  for (var i = 0; i < first.length; i++) {
    if (first[i] != second[i]) return false;
  }
  return true;
}
