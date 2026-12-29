// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

import 'shared_code_block.dart';

/// Ordinary-chat fenced code block with shared copy and wrap controls.
class CodeBubble extends StatelessWidget {
  const CodeBubble({
    super.key,
    required this.language,
    required this.code,
    this.freshArrival = false,
  });

  final String language;
  final String code;
  final bool freshArrival;

  @override
  Widget build(BuildContext context) => SharedCodeBlock(
    language: language,
    code: code,
    freshArrival: freshArrival,
    keyPrefix: 'chat-code',
    selectableBody: true,
  );
}
