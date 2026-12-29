// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/domain/conversation_icon_catalog.dart';
import 'package:unboundchat/services/icon_classifier/icon_model.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('the trained shipped asset is small, catalog-bound and bundled', () async {
    final file = File('assets/models/conversation_icons.bin');
    expect(
      file.existsSync(),
      isTrue,
      reason:
          'Generate the approved 31-language dataset and train the asset first',
    );
    final bytes = file.readAsBytesSync();
    expect(bytes.length, lessThanOrEqualTo(3000000));
    final model = ConversationIconModel.fromBytes(bytes);
    expect(model.bias.length, ConversationIconModel.outputs);
    final bundled = await rootBundle.load(
      'assets/models/conversation_icons.bin',
    );
    expect(bundled.lengthInBytes, bytes.length);
    expect(
      bundled.buffer.asUint8List(bundled.offsetInBytes, bundled.lengthInBytes),
      orderedEquals(bytes),
    );
  });

  test('the trained classifier recognizes a multilingual topic smoke set', () {
    final file = File('assets/models/conversation_icons.bin');
    expect(
      file.existsSync(),
      isTrue,
      reason: 'A random or hand-built fixture cannot qualify the shipped model',
    );
    final model = ConversationIconModel.fromBytes(file.readAsBytesSync());
    const smoke = {
      'Бухгалтерия': {'calculator', 'invoice', 'receipt', 'chart-bar'},
      'Vacation in Rome': {
        'airplane-tilt',
        'suitcase-rolling',
        'map-pin',
        'map-trifold',
        'globe',
        'suitcase',
        'city',
        'building-apartment',
      },
      'Aprender a tocar la guitarra': {'guitar', 'music-note'},
      'Recettes de pizza maison': {'pizza', 'chef-hat', 'cooking-pot', 'oven'},
    };
    for (final entry in smoke.entries) {
      final prediction = model.predict(entry.key);
      expect(prediction.ranked, isNotEmpty);
      final key = ConversationIconCatalog.entries[prediction.classIndex].key;
      expect(entry.value, contains(key), reason: entry.key);
    }
  });
}
