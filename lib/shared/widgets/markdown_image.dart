// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

import '../../core/config/spacing.dart';
import 'assistant_remote_image.dart';

/// Every image-capable Markdown surface uses the same consent and load bounds.
/// Embedded data is validated locally; bundled assets never enter a network path.
Widget buildMarkdownImage(
  BuildContext context,
  String source,
  double? width,
  double? height,
) {
  final uri = Uri.tryParse(source);
  if (source.startsWith('assets/')) {
    return Image.asset(
      source,
      width: width,
      height: height,
      fit: BoxFit.contain,
    );
  }
  if (uri == null || !{'http', 'https', 'data'}.contains(uri.scheme)) {
    return const SizedBox.shrink();
  }
  return ClipRRect(
    borderRadius: AppRadius.rM,
    child: AssistantRemoteImage(
      key: ValueKey(source),
      imageUrl: source,
      placeholderWidth: 200,
      placeholderHeight: 200,
    ),
  );
}
