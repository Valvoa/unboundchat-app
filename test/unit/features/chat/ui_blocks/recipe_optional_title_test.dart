// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/types/recipe/recipe.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block_parser.dart';

void main() {
  test('a recipe without a title is still a recipe', () {
    // The guidance says every type accepts an optional title; a model that
    // omits it must not lose the whole card.
    final block = parseUiBlock(
      jsonEncode({
        'type': 'recipe',
        'servings': 2,
        'ingredients': [
          {'qty': 2, 'name': 'eggs'},
        ],
        'steps': ['Cook.'],
      }),
    );
    expect(block, isA<UiRecipeBlock>());
    expect((block as UiRecipeBlock).title, isNull);
    expect(block.servings, 2);
  });
}
