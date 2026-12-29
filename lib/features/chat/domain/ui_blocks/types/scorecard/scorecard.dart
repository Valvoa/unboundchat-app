// SPDX-License-Identifier: MIT
import '../../ui_block_base.dart';
import '../../ui_block_definition.dart';
import '../../ui_block_validation.dart' as v;
import '../../ui_plain_text.dart';

/// A supplied score and its explicitly supplied criteria.
final class UiScorecardBlock extends UiBlock {
  UiScorecardBlock({
    super.title,
    required this.score,
    this.outOf = 10,
    required this.caption,
    required List<UiScoreCriterion> criteria,
  }) : criteria = List.unmodifiable(criteria);
  final double score;
  final double outOf;
  final String caption;
  final List<UiScoreCriterion> criteria;
}

/// A criterion on the same scale as the overall score.
final class UiScoreCriterion {
  const UiScoreCriterion({required this.label, required this.score});
  final String label;
  final double score;
}

/// Rejects nonfinite, negative and out-of-scale ratings.
UiScorecardBlock parseUiScorecard(Map<String, dynamic> map) {
  final outOf = v.optionalNumber(map, 'outOf') ?? 10;
  if (outOf <= 0) throw UiBlockInvalidReason.outOfRange;
  final score = v.number(v.required(map, 'score'));
  v.inRange(score, 0, outOf);
  return UiScorecardBlock(
    title: v.optionalText(map, 'title'),
    score: score,
    outOf: outOf,
    caption: v.text(map, 'caption', cap: 400),
    criteria: v.objects(map, 'criteria', 1, 8).map((item) {
      final value = v.number(v.required(item, 'score'));
      v.inRange(value, 0, outOf);
      return UiScoreCriterion(label: v.text(item, 'label'), score: value);
    }).toList(),
  );
}

/// Compact source numbers, without rounding away a supplied score.
String uiScoreText(double value) => value == value.truncateToDouble()
    ? value.toStringAsFixed(0)
    : value.toString();

/// Includes the scale so copied scores cannot lose their meaning.
List<String> plainUiScorecard(
  UiScorecardBlock block,
  UiPlainTextOptions options,
) => [
  '${uiScoreText(block.score)} / ${uiScoreText(block.outOf)}',
  block.caption,
  for (final item in block.criteria)
    '${item.label}: ${uiScoreText(item.score)} / ${uiScoreText(block.outOf)}',
];

const uiBlockDefinition = UiBlockDefinition<UiScorecardBlock>(
  type: 'scorecard',
  parse: parseUiScorecard,
  plainText: plainUiScorecard,
);
