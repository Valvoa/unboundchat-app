// SPDX-License-Identifier: MIT
import '../../ui_block_base.dart';
import '../../ui_block_definition.dart';
import '../../ui_block_validation.dart' as v;
import '../../ui_plain_text.dart';

/// Visible reply options for the existing send path.
final class UiChoicesBlock extends UiBlock {
  UiChoicesBlock({
    super.title,
    required List<UiChoiceOption> options,
    this.prompt,
  }) : options = List.unmodifiable(options);
  final List<UiChoiceOption> options;
  final String? prompt;
}

/// A label and optional distinct reply.
final class UiChoiceOption {
  const UiChoiceOption({required this.label, this.reply});
  final String label;
  final String? reply;
}

/// Validates the choices payload and its type-specific limits.
UiChoicesBlock parseUiChoices(Map<String, dynamic> map) {
  final title = v.optionalText(map, 'title');
  return UiChoicesBlock(
    title: title,
    prompt: v.optionalText(map, 'prompt'),
    options: v
        .objects(map, 'options', 2, 6)
        .map(
          (item) => UiChoiceOption(
            label: v.text(item, 'label'),
            reply: v.optionalText(item, 'reply'),
          ),
        )
        .toList(),
  );
}

/// Copy/search text uses saved labels and defaults, never local edits.
List<String> plainUiChoices(UiChoicesBlock block, UiPlainTextOptions options) {
  final lines = <String>[];
  final prompt = block.prompt;
  final options = block.options;
  if (prompt != null) lines.add(prompt);
  lines.addAll(options.map((option) => '- ${option.label}'));
  return lines;
}

const uiBlockDefinition = UiBlockDefinition<UiChoicesBlock>(
  type: 'choices',
  parse: parseUiChoices,
  plainText: plainUiChoices,
);
