// SPDX-License-Identifier: MIT
import 'dart:typed_data';

import 'package:unboundchat/services/icon_classifier/icon_model.dart';

Uint8List testIconAsset({double biasValue = 12}) =>
    ConversationIconModel.encode(
      seed: 42,
      buckets: 16,
      dim: 4,
      embeddings: Float32List(64),
      weights: Float32List(ConversationIconModel.outputs * 4),
      bias: (Float32List(ConversationIconModel.outputs)
        ..[0] = biasValue
        ..[394] = biasValue),
    );
