// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/types/recipe/recipe.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block_base.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block_invalid.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block_parser.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_blocks_plain_text.dart';

Map<String, dynamic> savedRecipe() =>
    jsonDecode(
          File(
            'test/unit/features/chat/ui_blocks/saved_recipe_78.json',
          ).readAsStringSync(),
        )
        as Map<String, dynamic>;

void main() {
  test(
    'saved message 78 keeps its 216 and 230 character steps in model and copy',
    () {
      final source = savedRecipe();
      final steps = (source['steps'] as List).cast<String>();
      expect(steps[1].length, 216);
      expect(steps[5].length, 230);
      final block = parseUiBlock(jsonEncode(source)) as UiRecipeBlock;
      expect(block.steps, steps);
      final copy = uiBlocksToPlainText(
        '```ui\n${jsonEncode(source)}\n```',
        style: UiPlainTextStyle.plain,
      );
      expect(copy, contains(source['ingredients'][0]['name'] as String));
      for (final step in steps) {
        expect(copy, contains(step));
      }
    },
  );

  for (final field in ['step', 'name', 'qty', 'unit']) {
    final ceiling = switch (field) {
      'qty' => 80,
      'unit' => 40,
      _ => 1000,
    };
    for (final glyph in ['a', '🥔']) {
      test('$field keeps $ceiling $glyph characters and rejects one more', () {
        Map<String, dynamic> source(int length) {
          final recipe = savedRecipe();
          final text = List.filled(length, glyph).join();
          if (field == 'step') {
            recipe['steps'] = [text];
          } else {
            (recipe['ingredients'] as List).first[field] = text;
          }
          return recipe;
        }

        final valid =
            parseUiBlock(jsonEncode(source(ceiling))) as UiRecipeBlock;
        final ingredient = valid.ingredients.first;
        expect(switch (field) {
          'step' => valid.steps.first,
          'name' => ingredient.name,
          'qty' => ingredient.qty,
          _ => ingredient.unit,
        }, List.filled(ceiling, glyph).join());
        final raw = jsonEncode(source(ceiling + 1));
        final invalid = parseUiBlock(raw) as UiBlockInvalid;
        expect(invalid.reason, UiBlockInvalidReason.outOfRange);
        expect(uiBlocksToPlainText('```ui\n$raw\n```'), contains(raw));
      });
    }
  }
  test('the overall wire size limit still applies', () {
    final source = savedRecipe()..['title'] = 'a' * (512 * 1024);
    final invalid = parseUiBlock(jsonEncode(source)) as UiBlockInvalid;
    expect(invalid.reason, UiBlockInvalidReason.tooLarge);
  });
}
