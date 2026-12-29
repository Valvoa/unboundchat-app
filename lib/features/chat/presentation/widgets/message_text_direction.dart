// SPDX-License-Identifier: MIT
import 'package:flutter/widgets.dart';

/// Uses the first strong script so English text reads correctly in RTL UI.
TextDirection messageTextDirection(String text) {
  final first = RegExp(r'[A-Za-z\u0590-\u08FF]').firstMatch(text)?.group(0);
  if (first == null) return TextDirection.ltr;
  return RegExp(r'[\u0590-\u08FF]').hasMatch(first)
      ? TextDirection.rtl
      : TextDirection.ltr;
}
