// SPDX-License-Identifier: MIT
import 'dart:typed_data';
import 'dart:math' as math;

import 'package:crypto/crypto.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/domain/conversation_icon_catalog.dart';
import 'package:unboundchat/services/icon_classifier/icon_model.dart';

void main() {
  test('more n-gram buckets fit the same bounded packed format', () {
    final bytes = ConversationIconModel.encode(
      seed: 42,
      buckets: 98304,
      dim: 4,
      embeddings: Float32List(98304 * 4),
      weights: Float32List(ConversationIconModel.outputs * 4),
      bias: Float32List(ConversationIconModel.outputs)..[0] = 10,
    );
    final model = ConversationIconModel.fromBytes(bytes);
    expect(model.buckets, 98304);
    expect(model.predict('a title').classIndex, 0);
    final badShape = Uint8List.fromList(bytes);
    ByteData.sublistView(badShape).setUint32(16, 131073, Endian.little);
    expect(
      () => ConversationIconModel.fromBytes(badShape),
      throwsA(
        isA<IconModelFormatException>().having(
          (e) => e.reason,
          'reason',
          IconModelFailure.shape,
        ),
      ),
    );
  });

  test('int4 rows round trip signs, odd padding and deterministic bytes', () {
    final embeddings = Float32List.fromList([0, 7, -7, 14, -14, 0]);
    final weights = Float32List(ConversationIconModel.outputs * 3)
      ..[0] = 127
      ..[1] = -127;
    Uint8List encode() => ConversationIconModel.encode(
      seed: 42,
      buckets: 2,
      dim: 3,
      embeddings: embeddings,
      weights: weights,
      bias: Float32List(ConversationIconModel.outputs),
    );
    final bytes = encode();
    expect(bytes, encode());
    final model = ConversationIconModel.fromBytes(bytes);
    final unaligned = Uint8List(bytes.length + 1)
      ..setRange(1, bytes.length + 1, bytes);
    final fromView = ConversationIconModel.fromBytes(
      Uint8List.sublistView(unaligned, 1),
    );
    expect(fromView.embeddings, model.embeddings);
    expect(fromView.embeddingScales, model.embeddingScales);
    expect(fromView.weights, model.weights);
    expect(fromView.bias, model.bias);
    expect(model.embeddings, [0, 7, -7, 7, -7, 0]);
    expect(model.embeddingScales, [1, 2]);
    expect(model.weights.take(3), [127, -127, 0]);
    expect(bytes.length, 104 + 2 * (4 + 2) + model.bias.length * 11);
    // Low nibble first; each odd row starts on a fresh byte.
    expect(bytes.sublist(112, 116), [0x70, 0x09, 0x97, 0x00]);
    expect(ByteData.sublistView(bytes).getUint32(8, Endian.little), 4);
    expect(ByteData.sublistView(bytes).getUint32(60, Endian.little), 4);
    for (final mutation in [0x08, 0x89, 0x19]) {
      final invalid = Uint8List.fromList(bytes)..[113] = mutation;
      invalid.setRange(72, 104, sha256.convert(invalid.sublist(104)).bytes);
      expect(
        () => ConversationIconModel.fromBytes(invalid),
        throwsA(
          isA<IconModelFormatException>().having(
            (e) => e.reason,
            'reason',
            IconModelFailure.weights,
          ),
        ),
      );
    }
  });

  test('every packed byte expands correctly or refuses a reserved nibble', () {
    final base = ConversationIconModel.encode(
      seed: 42,
      buckets: 1,
      dim: 4,
      embeddings: Float32List(4),
      weights: Float32List(ConversationIconModel.outputs * 4),
      bias: Float32List(ConversationIconModel.outputs),
    );
    for (var packed = 0; packed < 256; packed++) {
      for (var position = 0; position < 2; position++) {
        final bytes = Uint8List.fromList(base)..[108 + position] = packed;
        bytes.setRange(72, 104, sha256.convert(bytes.sublist(104)).bytes);
        final low = packed & 15;
        final high = packed >> 4;
        if (low == 8 || high == 8) {
          expect(
            () => ConversationIconModel.fromBytes(bytes),
            throwsA(
              isA<IconModelFormatException>().having(
                (e) => e.reason,
                'reason',
                IconModelFailure.weights,
              ),
            ),
          );
        } else {
          final model = ConversationIconModel.fromBytes(bytes);
          final expected = [
            low > 7 ? low - 16 : low,
            high > 7 ? high - 16 : high,
          ];
          expect(
            model.embeddings,
            position == 0 ? [...expected, 0, 0] : [0, 0, ...expected],
          );
        }
      }
    }
  });

  test('optimized dot products preserve serial Float64 rounding exactly', () {
    final model = ConversationIconModel.fromBytes(
      ConversationIconModel.encode(
        seed: 42,
        buckets: 16,
        dim: 11,
        embeddings: Float32List.fromList([
          for (var i = 0; i < 16 * 11; i++) (i % 17 - 8) * 0.173,
        ]),
        weights: Float32List.fromList([
          for (var i = 0; i < ConversationIconModel.outputs * 11; i++)
            (i % 13 - 6) * 0.13,
        ]),
        bias: Float32List(ConversationIconModel.outputs),
      ),
    );
    for (final features in [
      [15],
      [1, 1, 1, 1, 2, 2, 3, 3, 3, 1, 1, 1, 1, 1],
      List.filled(128, 7),
    ]) {
      // Reference the original, ungrouped arithmetic, including its order.
      final hidden = Float64List(model.dim);
      for (final feature in features) {
        final scale = model.embeddingScales[feature] / features.length;
        for (var d = 0; d < model.dim; d++) {
          hidden[d] += model.embeddings[feature * model.dim + d] * scale;
        }
      }
      final scores = Float64List(ConversationIconCatalog.entries.length);
      for (var c = 0; c < scores.length; c++) {
        var sum = 0.0;
        for (var d = 0; d < model.dim; d++) {
          sum += model.weights[c * model.dim + d] * hidden[d];
        }
        scores[c] =
            (sum * model.weightScales[c] + model.bias[c]) / model.temperature;
      }
      final maximum = scores.reduce(math.max);
      var denominator = 0.0;
      for (var c = 0; c < scores.length; c++) {
        scores[c] = math.exp(scores[c] - maximum);
        denominator += scores[c];
      }
      final ranked = List.generate(scores.length, (i) => i)
        ..sort((a, b) {
          final order = scores[b].compareTo(scores[a]);
          return order == 0 ? a.compareTo(b) : order;
        });
      final prediction = model.predictFeatures(features);
      expect(prediction.ranked, ranked.take(3));
      expect(prediction.confidence, scores[ranked.first] / denominator);
    }
  });

  test('the decimal 3 MB cap applies to encoding and decoding', () {
    expect(ConversationIconModel.maximumBytes, 3000000);
    expect(
      () => ConversationIconModel.encode(
        seed: 42,
        buckets: 65536,
        dim: 84,
        embeddings: Float32List(65536 * 84),
        weights: Float32List(ConversationIconModel.outputs * 84),
        bias: Float32List(ConversationIconModel.outputs),
      ),
      throwsArgumentError,
    );
    expect(
      () => ConversationIconModel.fromBytes(Uint8List(3000001)),
      throwsA(
        isA<IconModelFormatException>().having(
          (e) => e.reason,
          'reason',
          IconModelFailure.size,
        ),
      ),
    );
  });

  test(
    'a small candidate set can carry confidence without a dominant icon',
    () {
      final bias = Float32List(ConversationIconModel.outputs)
        ..fillRange(0, 394, -20);
      bias[0] = bias[1] = bias[2] = 8;
      bias[394] = 20;
      final model = ConversationIconModel.fromBytes(
        ConversationIconModel.encode(
          seed: 42,
          buckets: 16,
          dim: 4,
          embeddings: Float32List(64),
          weights: Float32List(ConversationIconModel.outputs * 4),
          bias: bias,
        ),
      );
      final prediction = model.predict('a topic');
      expect(prediction.ranked, [0, 1, 2]);
      expect(prediction.confidence, closeTo(1 / 3, 0.001));
    },
  );

  test(
    'category evidence and within-category evidence jointly choose the icon',
    () {
      final bias = Float32List(ConversationIconModel.outputs)
        ..fillRange(0, ConversationIconModel.outputs, -20);
      bias[0] = 20;
      final calculator = ConversationIconCatalog.entries.indexWhere(
        (c) => c.key == 'calculator',
      );
      bias[calculator] = 10;
      // The category head favours finance despite a larger work-icon logit.
      bias[394] = 0;
      bias[395] = 12;
      final model = ConversationIconModel.fromBytes(
        ConversationIconModel.encode(
          seed: 42,
          buckets: 16,
          dim: 4,
          embeddings: Float32List(64),
          weights: Float32List(ConversationIconModel.outputs * 4),
          bias: bias,
          hierarchical: true,
        ),
      );
      expect(model.predict('a title').encoded, 'phosphor:calculator@green');
      expect(model.predict('a title').ranked.toSet(), hasLength(3));
    },
  );

  test(
    'versioned packed asset round trips and refuses a different catalog',
    () {
      final bytes = ConversationIconModel.encode(
        seed: 42,
        buckets: 16,
        dim: 4,
        embeddings: Float32List(16 * 4),
        weights: Float32List(ConversationIconModel.outputs * 4),
        bias: Float32List(ConversationIconModel.outputs)
          ..[0] = 10
          ..[394] = 12,
      );
      final model = ConversationIconModel.fromBytes(bytes);
      final result = model.predict('private-canary');
      expect(result.classIndex, 0);
      expect(result.confidence, greaterThan(0.9));
      expect(result.encoded, ConversationIconCatalog.entries.first.encoded);
      expect(model.predict(' ').encoded, 'phosphor:chats@amber');
      expect(model.predict('🐕').encoded, 'phosphor:chats@amber');
      final wrongCatalog = Uint8List.fromList(bytes)..[28] ^= 1;
      expect(
        () => ConversationIconModel.fromBytes(wrongCatalog),
        throwsFormatException,
      );
      final wrongVersion = Uint8List.fromList(bytes)..[8] = 99;
      expect(
        () => ConversationIconModel.fromBytes(wrongVersion),
        throwsFormatException,
      );
      final oldFeatures = Uint8List.fromList(bytes);
      ByteData.sublistView(oldFeatures).setUint32(60, 1, Endian.little);
      expect(
        () => ConversationIconModel.fromBytes(oldFeatures),
        throwsFormatException,
      );
      final wrongMagic = Uint8List.fromList(bytes)..[0] = 0;
      expect(
        () => ConversationIconModel.fromBytes(wrongMagic),
        throwsFormatException,
      );
      expect(
        () => ConversationIconModel.fromBytes(bytes.sublist(0, 50)),
        throwsFormatException,
      );
      final corrupt = Uint8List.fromList(bytes)..[bytes.length - 1] ^= 1;
      expect(
        () => ConversationIconModel.fromBytes(corrupt),
        throwsFormatException,
      );
      expect(
        () => ConversationIconModel.fromBytes(Uint8List(3000001)),
        throwsFormatException,
      );
    },
  );
}
