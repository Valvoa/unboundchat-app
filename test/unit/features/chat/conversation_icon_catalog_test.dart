// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:phosphor_flutter/phosphor_flutter.dart';
import 'package:unboundchat/features/chat/domain/conversation_icon_catalog.dart';
import 'package:unboundchat/features/chat/presentation/widgets/conversation_icon.dart';

void main() {
  test(
    '394 duotone topics keep the 76 shipped picker keys and their glyphs',
    () {
      const catalog = ConversationIconCatalog.entries;
      expect(catalog, hasLength(394));
      expect(catalog.map((e) => e.key).toSet(), hasLength(394));
      expect(ConversationIconCatalog.categories, hasLength(17));
      final legacy =
          jsonDecode(
                File(
                  'test/fixtures/conversation_icon_legacy.json',
                ).readAsStringSync(),
              )
              as Map<String, dynamic>;
      expect(phosphorIconNames(), legacy.keys.toList());
      for (final entry in catalog) {
        final glyph = phosphorIconByName(entry.key);
        expect(glyph, isA<PhosphorDuotoneIconData>(), reason: entry.key);
        expect(HueToken.values.map((e) => e.name), contains(entry.hue));
        expect(
          entry.hue,
          ConversationIconCatalog.categories
              .singleWhere((category) => category.name == entry.category)
              .hue,
        );
      }
      for (final entry in legacy.entries) {
        expect(ConversationIconCatalog.byKey(entry.key), isNotNull);
        expect(phosphorIconByName(entry.key)!.codePoint, entry.value);
      }
      expect(phosphorIconByName('not-an-icon'), isNull);
      expect(
        sha256
            .convert(
              utf8.encode(
                catalog
                    .map((e) => '${e.category}\t${e.hue}\t${e.key}\n')
                    .join(),
              ),
            )
            .toString(),
        ConversationIconCatalog.digest,
      );
      expect(ConversationIconCatalog.byKey('calculator')!.hue, 'green');
      expect(ConversationIconCatalog.byKey('airplane-tilt')!.hue, 'cyan');
      expect(ConversationIconCatalog.byKey('gear')!.hue, 'violet');
    },
  );
}
