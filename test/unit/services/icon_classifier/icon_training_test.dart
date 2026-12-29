// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/icon_classifier/icon_model.dart';

import '../../../../tool/icon_classifier/data.dart';
import '../../../../tool/icon_classifier/training.dart';

void main() {
  test(
    'compact-locale weighting is bounded and training stays deterministic',
    () {
      for (final invalid in [0.0, -1.0, double.nan, double.infinity]) {
        expect(
          () => IconNetTrainer(compactLocaleWeight: invalid),
          throwsArgumentError,
        );
      }
      final rows = [
        for (var i = 0; i < 12; i++) ...[
          const IconExample('zh', 'calculator', '會計預算計算', 'train'),
          const IconExample('en', 'guitar', 'music guitar lessons', 'train'),
        ],
      ];
      IconNetTrainer fit(List<IconExample> examples) =>
          IconNetTrainer(buckets: 512, dim: 16, compactLocaleWeight: 2)
            ..train(examples, epochs: 30);
      final first = fit(rows).encode();
      final second = fit([
        ...rows,
        const IconExample('zh', 'guitar', '會計預算計算', 'test'),
      ]).encode();
      expect(
        first,
        second,
        reason: 'Test rows must never update weights or IDF',
      );
      final unweighted = IconNetTrainer(buckets: 512, dim: 16)
        ..train(rows, epochs: 30);
      expect(first, isNot(orderedEquals(unweighted.encode())));
      final model = ConversationIconModel.fromBytes(first);
      expect(model.predict('會計預算計算').encoded, 'phosphor:calculator@green');
      expect(
        model.predict('music guitar lessons').encoded,
        'phosphor:guitar@violet',
      );
    },
  );
}
