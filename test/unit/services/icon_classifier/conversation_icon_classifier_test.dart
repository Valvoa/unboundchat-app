// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:crypto/crypto.dart';
import 'package:unboundchat/services/icon_classifier/conversation_icon_classifier.dart';
import 'package:unboundchat/services/icon_classifier/icon_model.dart';
import '../../../helpers/icon_classifier_asset.dart';

import '../../../helpers/silent_error_log_capture.dart';

void main() {
  final logs = SilentErrorLogCapture();
  setUp(logs.install);
  tearDown(logs.clear);

  test(
    'loading is lazy and shared, decisions and logs never contain content',
    () async {
      var loads = 0;
      final asset = Completer<Uint8List>();
      final classifier = ConversationIconClassifier(
        loadAsset: () {
          loads++;
          return asset.future;
        },
      );
      expect(loads, 0);
      final first = classifier.choose(
        'private-canary',
        source: IconSource.hermes,
      );
      final second = classifier.choose(
        'another-private-title',
        source: IconSource.nativeFallback,
      );
      expect(loads, 1);
      asset.complete(testIconAsset());
      expect(await first, 'phosphor:briefcase@navy');
      expect(await second, 'phosphor:briefcase@navy');
      expect(loads, 1);
      final text = logs.lines.join('\n');
      expect(text, contains('model.icon_classifier_load.started'));
      expect(text, contains('model.icon_classifier_load.ok'));
      expect(text, contains('source=hermes'));
      expect(text, contains('source=native_fallback'));
      expect(text, contains('confidenceBucket=high'));
      expect(text, isNot(contains('private-canary')));
      expect(text, isNot(contains('another-private-title')));
      expect(text, isNot(contains('briefcase')));
    },
  );

  test(
    'bad digest and broken loader fail once and log a safe code and type',
    () async {
      for (final loader in <Future<Uint8List> Function()>[
        () async => testIconAsset()..[28] ^= 1,
        () async => throw StateError('private-canary'),
      ]) {
        final classifier = ConversationIconClassifier(loadAsset: loader);
        expect(
          await classifier.choose('private-canary', source: IconSource.hermes),
          'phosphor:chats@amber',
        );
        expect(
          await classifier.choose('private-canary', source: IconSource.hermes),
          'phosphor:chats@amber',
        );
      }
      expect(
        logs.lines.where(
          (l) => l.contains('event=model.icon_classifier_load.failed'),
        ),
        hasLength(2),
      );
      expect(logs.lines.join('\n'), contains('errorCode=async_read_failed'));
      expect(logs.lines.join('\n'), contains('errorRuntimeType='));
      expect(logs.lines.join('\n'), contains('reason=catalog'));
      expect(logs.lines.join('\n'), isNot(contains('private-canary')));
    },
  );

  test(
    'low confidence still chooses and logs only a confidence bucket',
    () async {
      final classifier = ConversationIconClassifier(
        loadAsset: () async => testIconAsset(biasValue: 0),
      );
      final result = await classifier.choose(
        'private-canary',
        source: IconSource.hermes,
      );
      expect(result, startsWith('phosphor:'));
      final text = logs.lines.join('\n');
      expect(text, contains('confidenceBucket=low'));
      expect(text, contains('alwaysChoose=true'));
      expect(text, contains('formatVersion=4'));
      expect(text, isNot(contains('private-canary')));
    },
  );

  test('a loader timeout has its own outcome and is not retried', () async {
    final asset = Completer<Uint8List>();
    final classifier = ConversationIconClassifier(
      loadAsset: () => asset.future,
      loadWithin: const Duration(milliseconds: 5),
    );
    expect(
      await classifier.choose('private-canary', source: IconSource.hermes),
      'phosphor:chats@amber',
    );
    asset.complete(testIconAsset());
    expect(
      await classifier.choose('private-canary', source: IconSource.hermes),
      'phosphor:chats@amber',
    );
    expect(
      logs.lines.join('\n'),
      contains('model.icon_classifier_load.timed_out'),
    );
    expect(logs.lines.join('\n'), isNot(contains('private-canary')));
  });

  test(
    'invalid packed weights and oversized assets log safe refusals',
    () async {
      final packed = testIconAsset();
      // Rehash so this exercises the reserved int4 code, not payload corruption.
      packed[104 + 16 * 4] = 0x08;
      packed.setRange(72, 104, sha256.convert(packed.sublist(104)).bytes);
      final odd = ConversationIconModel.encode(
        seed: 42,
        buckets: 16,
        dim: 3,
        embeddings: Float32List(48),
        weights: Float32List(ConversationIconModel.outputs * 3),
        bias: Float32List(ConversationIconModel.outputs),
      );
      odd[104 + 16 * 4 + 1] = 0x10;
      odd.setRange(72, 104, sha256.convert(odd.sublist(104)).bytes);
      for (final entry in [
        (reason: 'weights', bytes: packed),
        (reason: 'weights', bytes: odd),
        (
          reason: 'size',
          bytes: Uint8List(ConversationIconModel.maximumBytes + 1),
        ),
      ]) {
        logs.lines.clear();
        final classifier = ConversationIconClassifier(
          loadAsset: () async => entry.bytes,
        );
        expect(
          await classifier.choose('private-canary', source: IconSource.hermes),
          'phosphor:chats@amber',
        );
        final text = logs.lines.join('\n');
        expect(text, contains('model.icon_classifier_load.failed'));
        expect(text, contains('model.icon_classifier_fallback.degraded'));
        expect(text, contains('reason=${entry.reason}'));
        expect(text, contains('errorCode=async_read_failed'));
        expect(text, contains('errorRuntimeType='));
        expect(text, isNot(contains('private-canary')));
      }
    },
  );

  test('each asset refusal reason has a safe exported failure event', () async {
    final base = testIconAsset();
    Uint8List word(int offset, int value) {
      final bytes = Uint8List.fromList(base);
      ByteData.sublistView(bytes).setUint32(offset, value, Endian.little);
      return bytes;
    }

    final badWeights = Uint8List.fromList(base);
    ByteData.sublistView(badWeights).setFloat32(104, double.nan, Endian.little);
    badWeights.setRange(72, 104, sha256.convert(badWeights.sublist(104)).bytes);
    final cases = <String, Uint8List>{
      'size': base.sublist(0, 30),
      'magic': Uint8List.fromList(base)..[0] = 0,
      'version': word(8, 1),
      'shape': word(20, 0),
      'catalog': Uint8List.fromList(base)..[28] ^= 1,
      'features': word(60, 1),
      'calibration': word(68, 0),
      'payload': Uint8List.fromList(base)..[base.length - 1] ^= 1,
      'weights': badWeights,
    };
    for (final entry in cases.entries) {
      logs.lines.clear();
      final classifier = ConversationIconClassifier(
        loadAsset: () async => entry.value,
      );
      expect(
        await classifier.choose('private-canary', source: IconSource.hermes),
        'phosphor:chats@amber',
      );
      final text = logs.lines.join('\n');
      expect(text, contains('model.icon_classifier_load.failed'));
      expect(text, contains('model.icon_classifier_fallback.degraded'));
      expect(text, contains('reason=${entry.key}'));
      expect(text, contains('errorCode=async_read_failed'));
      expect(text, contains('errorRuntimeType='));
      expect(text, isNot(contains('private-canary')));
      expect(text, isNot(contains('briefcase')));
    }
  });
}
