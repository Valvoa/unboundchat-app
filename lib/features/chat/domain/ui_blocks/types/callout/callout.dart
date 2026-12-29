// SPDX-License-Identifier: MIT
import '../../ui_block_base.dart';
import '../../ui_block_definition.dart';
import '../../ui_block_validation.dart' as v;
import '../../ui_plain_text.dart';

import '../../../../../../core/utils/markdown_plain_text.dart';

/// The five practical note tones, independent of the current theme.
enum UiCalloutKind { tip, note, warning, important, success }

/// A short practical note with inline Markdown.
final class UiCalloutBlock extends UiBlock {
  const UiCalloutBlock({super.title, required this.kind, required this.text});
  final UiCalloutKind kind;
  final String text;
}

/// Validates the note and bounds its inline content.
UiCalloutBlock parseUiCallout(Map<String, dynamic> map) => UiCalloutBlock(
  title: v.optionalText(map, 'title'),
  kind: v.enumValue(map, 'kind', UiCalloutKind.values),
  text: v.text(map, 'text', cap: 2000),
);

/// Plain copies keep the meaning of emphasis and link destinations.
List<String> plainUiCallout(UiCalloutBlock block, UiPlainTextOptions options) =>
    [options.markdown ? block.text : markdownToPlainText(block.text)];

const uiBlockDefinition = UiBlockDefinition<UiCalloutBlock>(
  type: 'callout',
  parse: parseUiCallout,
  plainText: plainUiCallout,
);
