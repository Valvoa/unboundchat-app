// SPDX-License-Identifier: MIT
import '../../ui_block_base.dart';
import '../../ui_block_definition.dart';
import '../../ui_block_validation.dart' as v;
import '../../ui_plain_text.dart';

/// A recipe's immutable base quantities, never repeatedly rounded edits.
final class UiRecipeBlock extends UiBlock {
  UiRecipeBlock({
    super.title,
    required this.servings,
    this.time,
    required List<UiIngredient> ingredients,
    required List<String> steps,
  }) : ingredients = List.unmodifiable(ingredients),
       steps = List.unmodifiable(steps);
  final int servings;
  final String? time;
  final List<UiIngredient> ingredients;
  final List<String> steps;
}

final class UiIngredient {
  const UiIngredient({required this.qty, this.unit, required this.name});
  final Object qty;
  final String? unit;
  final String name;

  /// Whole individual foods get an approximation mark when rounded.
  String scaledQuantity(int servings, int base) {
    final numeric = qty is num
        ? (qty as num).toDouble()
        : double.tryParse(qty as String);
    if (numeric == null) return qty.toString();
    final value = numeric * servings / base;
    final normalizedUnit = unit?.toLowerCase().replaceAll('.', '').trim();
    final explicitCount = const {
      'egg',
      'eggs',
      'pc',
      'pcs',
      'piece',
      'pieces',
      'unit',
      'units',
      'шт',
      'szt',
      'stück',
      'uova',
    }.contains(normalizedUnit);
    final countable =
        explicitCount ||
        (numeric == numeric.roundToDouble() &&
            (normalizedUnit == null || normalizedUnit.isEmpty));
    if (countable) {
      return value == value.roundToDouble()
          ? value.toInt().toString()
          : '~${value.round().clamp(1, 100000000)}';
    }
    if (value > 0 && value < 4) {
      final quarters = (value * 4).round();
      if (quarters > 0) {
        final whole = quarters ~/ 4;
        final fraction = const ['', '¼', '½', '¾'][quarters % 4];
        return '${whole == 0 ? '' : whole}$fraction';
      }
    }
    // Keep tiny measures nonzero and larger weights easy to read.
    if (value == value.roundToDouble()) return value.toInt().toString();
    return double.parse(value.toStringAsPrecision(3)).toString();
  }
}

// Instructions and ingredient names must survive copy/share without lost text.
// Reject excess so the existing raw-source fallback preserves the whole answer.
String _recipeText(Object? value, {int cap = 1000}) {
  if (value is! String) throw UiBlockInvalidReason.wrongType;
  final text = value.trim();
  if (text.runes.length > cap) throw UiBlockInvalidReason.outOfRange;
  return text;
}

UiRecipeBlock parseUiRecipe(Map<String, dynamic> map) {
  final servings = v.required(map, 'servings');
  if (servings is! int) throw UiBlockInvalidReason.wrongType;
  if (servings < 1 || servings > 100) throw UiBlockInvalidReason.outOfRange;
  final ingredients = <UiIngredient>[];
  for (final item in v.objects(map, 'ingredients', 1, 40)) {
    final qty = v.required(item, 'qty');
    if (qty is! String && qty is! num) throw UiBlockInvalidReason.wrongType;
    final numeric = qty is num ? v.number(qty) : double.tryParse(qty as String);
    if (numeric != null &&
        (!numeric.isFinite || numeric < 0 || numeric > 1000000)) {
      throw UiBlockInvalidReason.outOfRange;
    }
    ingredients.add(
      UiIngredient(
        qty: qty is String ? _recipeText(qty, cap: 80) : qty!,
        unit: item.containsKey('unit')
            ? _recipeText(item['unit'], cap: 40)
            : null,
        name: _recipeText(v.required(item, 'name')),
      ),
    );
  }
  return UiRecipeBlock(
    // Like every block type, the title is optional ("All types accept an
    // optional title" in the guidance).
    title: v.optionalText(map, 'title'),
    servings: servings,
    time: v.optionalText(map, 'time'),
    ingredients: ingredients,
    steps: v.list(map, 'steps', 1, 30).map(_recipeText).toList(),
  );
}

List<String> plainUiRecipe(UiRecipeBlock block, UiPlainTextOptions options) => [
  '× ${block.servings}',
  if (block.time != null) block.time!,
  for (final item in block.ingredients)
    '${item.qty}${uiPlainUnit(item.unit)} ${item.name}',
  for (var i = 0; i < block.steps.length; i++) '${i + 1}. ${block.steps[i]}',
];

Map<String, dynamic> restoreUiRecipe(UiRecipeBlock block, Map saved) {
  final servings = saved['servings'];
  return servings is int && servings >= 1 && servings <= 100
      ? {'servings': servings}
      : {};
}

const uiBlockDefinition = UiBlockDefinition<UiRecipeBlock>(
  type: 'recipe',
  parse: parseUiRecipe,
  plainText: plainUiRecipe,
  validateState: restoreUiRecipe,
);
