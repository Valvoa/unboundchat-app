// SPDX-License-Identifier: MIT
import 'package:flutter/services.dart';

import '../application/add_code_input.dart';

/// Retains the caret's symbol offset when grouping inserts/removes separators.
class AddCodeInputFormatter extends TextInputFormatter {
  const AddCodeInputFormatter();

  @override
  TextEditingValue formatEditUpdate(
    TextEditingValue oldValue,
    TextEditingValue newValue,
  ) {
    final text = normalizeAddCodeInput(newValue.text);
    int offset(int original) {
      if (original < 0) return text.length;
      final prefix = newValue.text.substring(0, original);
      final symbols = prefix.replaceAll(RegExp(r'[\s._-]'), '').length;
      if (symbols == 0) return 0;
      return (symbols + (symbols - 1) ~/ 4).clamp(0, text.length);
    }

    return TextEditingValue(
      text: text,
      selection: TextSelection(
        baseOffset: offset(newValue.selection.baseOffset),
        extentOffset: offset(newValue.selection.extentOffset),
      ),
    );
  }
}
