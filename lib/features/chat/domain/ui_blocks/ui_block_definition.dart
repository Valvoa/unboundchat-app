// SPDX-License-Identifier: MIT
import 'ui_block_base.dart';
import 'ui_plain_text.dart';

/// One trusted native type. Untrusted JSON can only choose a registered parser.
class UiBlockDefinition<T extends UiBlock> {
  const UiBlockDefinition({
    required this.type,
    required this.parse,
    required this.plainText,
    this.validateState,
  });
  final String type;
  final T Function(Map<String, dynamic>) parse;
  final List<String> Function(T, UiPlainTextOptions) plainText;
  final Map<String, dynamic> Function(T, Map)? validateState;
  bool get hasLocalState => validateState != null;
  Map<String, dynamic> restoreState(UiBlock block, Map saved) =>
      validateState?.call(block as T, saved) ?? {};
  bool accepts(UiBlock block) => block is T;
  List<String> renderText(UiBlock block, UiPlainTextOptions options) =>
      plainText(block as T, options);
}
