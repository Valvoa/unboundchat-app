// SPDX-License-Identifier: MIT
// P117 split: Composer insertion helper extracted from chat_input.dart.
import 'package:flutter/services.dart';

/// Inserts [insertion] into a composer draft with readable line separation.
///
/// An unfocused composer appends to the draft; a focused composer uses its
/// current selection extent as the caret without deleting selected text.
TextEditingValue composerValueWithInsertion(
  TextEditingValue current,
  String insertion, {
  required bool useCurrentCaret,
}) {
  final text = current.text;
  final selectionOffset = current.selection.extentOffset;
  final offset = useCurrentCaret && selectionOffset >= 0
      ? selectionOffset.clamp(0, text.length)
      : text.length;
  final before = text.substring(0, offset);
  final after = text.substring(offset);
  final leadingSeparator = before.isNotEmpty && !before.endsWith('\n')
      ? '\n'
      : '';
  final trailingSeparator = after.isNotEmpty && !after.startsWith('\n')
      ? '\n'
      : '';
  final inserted = '$leadingSeparator$insertion';
  final result = '$before$inserted$trailingSeparator$after';
  return TextEditingValue(
    text: result,
    selection: TextSelection.collapsed(offset: before.length + inserted.length),
  );
}
