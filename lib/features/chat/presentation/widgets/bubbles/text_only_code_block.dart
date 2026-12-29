// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

import 'shared_code_block.dart';

/// Hermes fenced code block using the shared chat controls and visuals.
class TextOnlyCodeBlock extends StatelessWidget {
  const TextOnlyCodeBlock({
    super.key,
    required this.language,
    required this.code,
    this.keySuffix,
    this.initiallyWrapped = false,
  });

  final String language;
  final String code;
  final String? keySuffix;
  final bool initiallyWrapped;

  @override
  Widget build(BuildContext context) => SharedCodeBlock(
    language: language,
    code: code,
    keySuffix: keySuffix,
    initiallyWrapped: initiallyWrapped,
  );
}
