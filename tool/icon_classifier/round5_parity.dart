// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:unboundchat/services/icon_classifier/icon_model.dart';

import 'data.dart';

/// Seal every held-out ranking and exact confidence before arithmetic tuning.
/// No predictions choose weights or settings; only aggregate hashes are stored.
void main(List<String> args) {
  final bytes = File('assets/models/conversation_icons.bin').readAsBytesSync();
  final model = ConversationIconModel.fromBytes(bytes);
  final predictions = StringBuffer();
  var count = 0;
  for (final row in readIconDataset()) {
    if (row.split == 'train') continue;
    final p = model.predict(row.title);
    predictions.writeln('${p.ranked.join(',')}:${p.confidence}');
    count++;
  }
  final receipt = {
    'assetSha256': sha256.convert(bytes).toString(),
    'rows': count,
    'predictionSha256': sha256.convert(utf8.encode('$predictions')).toString(),
  };
  final file = File('tool/icon_classifier/data/round5_work/parity_before.json');
  if (args.isNotEmpty && args.single == '--record') {
    if (file.existsSync()) throw StateError('Parity seal already exists');
    file.writeAsStringSync('${jsonEncode(receipt)}\n');
  } else {
    if (jsonEncode(receipt) !=
        jsonEncode(jsonDecode(file.readAsStringSync()))) {
      throw StateError('Held-out predictions changed');
    }
  }
  stdout.writeln('PARITY rows=$count sha256=${receipt['predictionSha256']}');
}
