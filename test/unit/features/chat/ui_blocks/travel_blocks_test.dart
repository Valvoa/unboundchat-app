// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block_parser.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_blocks_plain_text.dart';

void main() {
  final fixtures = <Map<String, dynamic>>[
    {'type': 'place', 'name': 'Plaza de España', 'address': 'Santa Cruz'},
    {
      'type': 'places',
      'items': [
        {'name': 'Plaza de España'},
        {'name': 'Auditorio'},
      ],
    },
    {
      'type': 'dayplan',
      'title': 'Anaga',
      'duration': '7 h',
      'items': [
        {'time': '09:00', 'title': 'Breakfast', 'cost': '€12'},
      ],
    },
    {
      'type': 'weather',
      'location': 'Santa Cruz',
      'source': 'AEMET',
      'now': {'temp': 24, 'condition': 'clear'},
      'daily': [
        {'day': 'Sun', 'min': 18, 'max': 25, 'condition': 'clear'},
      ],
    },
  ];
  for (final fixture in fixtures) {
    test(
      '${fixture['type']} accepts a small payload and has readable text',
      () {
        final source = jsonEncode(fixture);
        expect(parseUiBlock(source), isNot(isA<UiBlockInvalid>()));
        final plain = uiBlocksToPlainText('```ui\n$source\n```');
        expect(plain, isNot(contains('```')));
        expect(
          plain,
          contains(
            fixture['name'] ??
                fixture['location'] ??
                fixture['title'] ??
                'Plaza',
          ),
        );
      },
    );
  }
}
