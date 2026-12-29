// SPDX-License-Identifier: MIT
import '../../ui_block_base.dart';
import '../../ui_block_definition.dart';
import '../../ui_block_validation.dart' as v;
import '../../ui_plain_text.dart';

/// Advantages and tradeoffs of a single decision.
final class UiProsconsBlock extends UiBlock {
  UiProsconsBlock({
    super.title,
    required List<String> pros,
    required List<String> cons,
  }) : pros = List.unmodifiable(pros),
       cons = List.unmodifiable(cons);
  final List<String> pros;
  final List<String> cons;
}

/// Allows one empty side, but never an empty decision card.
UiProsconsBlock parseUiProscons(Map<String, dynamic> map) {
  final pros = v.strings(map, 'pros', 0, 8);
  final cons = v.strings(map, 'cons', 0, 8);
  if (pros.isEmpty && cons.isEmpty) throw UiBlockInvalidReason.outOfRange;
  return UiProsconsBlock(
    title: v.optionalText(map, 'title'),
    pros: pros,
    cons: cons,
  );
}

/// Uses the copy caller's translated advantage/tradeoff labels.
List<String> plainUiProscons(
  UiProsconsBlock block,
  UiPlainTextOptions options,
) => [
  if (block.pros.isNotEmpty) '${options.pros}:',
  ...block.pros.map((text) => '- $text'),
  if (block.cons.isNotEmpty) '${options.cons}:',
  ...block.cons.map((text) => '- $text'),
];

const uiBlockDefinition = UiBlockDefinition<UiProsconsBlock>(
  type: 'proscons',
  parse: parseUiProscons,
  plainText: plainUiProscons,
);
