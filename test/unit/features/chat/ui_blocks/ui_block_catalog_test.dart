// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block_catalog.g.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block_catalog_entry.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block_guidance.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block_hint_text.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block_parser.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block_registry.g.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_blocks_plain_text.dart';
import 'package:unboundchat/features/chat/presentation/widgets/ui_blocks/ui_block_widgets.g.dart';

import '../../../../../tool/generate_ui_block_hint.dart';
import '../../../../helpers/public_copy.dart';

void main() {
  test('v2 app and relay require ui fences and an explicit JSON type', () {
    for (final relay in [false, true]) {
      final guidance = uiBlockGuidance(uiBlockCatalog, relay: relay);
      expect(
        guidance,
        contains(
          'The fence language is always ui, never the type name; the JSON always includes "type".',
        ),
      );
      expect(
        guidance,
        contains(
          '```ui\n{"type":"recipe","title":"Eggs","servings":1,"ingredients":[{"qty":1,"name":"egg"}],"steps":["Cook."]}\n```',
        ),
      );
    }
  });

  test(
    'generated catalog, dispatchers and TS match the per-type sources',
    () async {
      // Same render/compare guard as claude_design_tokens_test.dart.
      final files = await renderUiBlockFiles();
      for (final entry in files.entries) {
        expect(
          withoutLicenceLine(File(entry.key).readAsStringSync()),
          entry.value,
          reason:
              '${entry.key} is stale. Run dart run tool/generate_ui_block_hint.dart',
        );
      }
    },
  );

  test('every advertised type has exactly one parser, fallback and widget', () {
    final names = uiBlockCatalog.map((entry) => entry.type).toList();
    expect(names.toSet(), hasLength(names.length));
    expect(uiBlockDefinitions.map((entry) => entry.type), names);
    expect(uiBlockWidgetBuilders.keys, names);
    for (final entry in uiBlockCatalog) {
      final block = parseUiBlock(entry.example);
      expect(block, isNot(isA<UiBlockInvalid>()), reason: entry.type);
      expect(
        uiBlockDefinitions.where((definition) => definition.accepts(block)),
        hasLength(1),
      );
      for (final style in UiPlainTextStyle.values) {
        final text = uiBlocksToPlainText(
          '```ui\n${entry.example}\n```',
          style: style,
        );
        expect(text.trim(), isNotEmpty, reason: entry.type);
        expect(text, isNot(contains('```ui')), reason: entry.type);
      }
    }
  });

  test('v1 Hermes hint stays byte-identical to the shipped hint', () {
    final text = uiBlockGuidance(
      uiBlockCatalog,
      capability: UiBlockCapability.v1,
      relay: true,
    );
    expect(sha256.convert(utf8.encode(text)).toString(), legacyHintHash);
    expect(
      sha256.convert(utf8.encode(uiRelayPlatformHint)).toString(),
      '4cbcc4b485b10a27d9795b654a8327d693cda505cd74fe826bebbcf9169479d5',
    );
  });

  test('v1 native guidance also keeps its shipped wording', () {
    expect(
      sha256
          .convert(
            utf8.encode(
              uiBlockGuidance(
                uiBlockCatalog,
                capability: UiBlockCapability.v1,
                visuals: UiBlockVisuals.normal,
              ),
            ),
          )
          .toString(),
      '7eb6e6c227b8f3aac315773c1fde9e6cb83ce42ed521a9dcc9f0c8e9a211b293',
    );
    expect(
      sha256
          .convert(
            utf8.encode(
              uiBlockGuidance(
                uiBlockCatalog,
                capability: UiBlockCapability.v1,
                visuals: UiBlockVisuals.less,
              ),
            ),
          )
          .toString(),
      'f56847017ea3d61375b29fc06caa11ea4f0fc9fd547f2224f427b0905fb03cdb',
    );
  });

  test(
    'v2 guidance uses the catalog, follows visual preference and avoids invented data',
    () {
      const added = UiBlockCatalogEntry(
        type: 'weather',
        introducedIn: UiBlockCapability.v2,
        whenToUse: 'Use weather for verified weather data.',
        schema: '{"type":"weather","temperature":24}',
        limits: 'Verified data only.',
        example: '{"type":"weather","temperature":24}',
      );
      final catalog = [...uiBlockCatalog, added];
      final prompt = uiBlockGuidance(catalog);
      expect(prompt, contains(added.whenToUse));
      expect(prompt, contains(added.schema));
      expect(prompt, contains(added.example));
      expect(prompt, contains('Add blocks only when structure clearly helps'));
      expect(prompt, contains('Always state the key facts in prose too'));
      expect(prompt, contains('Never invent facts, numbers, quotes'));
      expect(prompt, contains('Prefer fewer, richer blocks'));
      expect(prompt, contains('Use at most 4 blocks per answer'));
      expect(
        uiBlockGuidance(catalog, capability: UiBlockCapability.v1),
        isNot(contains('weather')),
      );
      expect(
        uiBlockGuidance(catalog, visuals: UiBlockVisuals.less),
        contains('at most one block'),
      );
      expect(uiBlockGuidance(catalog, visuals: UiBlockVisuals.off), isEmpty);
      final relay = uiBlockGuidance(catalog, relay: true);
      expect(relay, contains(added.schema));
      expect(relay, contains('within ONE message'));
      expect(relay, contains('never inside a fence'));
    },
  );

  test('a future type preserves source in the unavailable path', () {
    const source =
        '{"v":1,"type":"future_v2_type","title":"Saved answer","text":"Keep me"}';
    final block = parseUiBlock(source) as UiBlockInvalid;
    expect(block.reason, UiBlockInvalidReason.unknownType);
    expect(block.source, source);
    expect(uiBlocksToPlainText('```ui\n$source\n```'), '```ui\n$source\n```');
  });
}

const legacyHintHash =
    '20e69200192ff2a769f9e599cbcf9bd8b712712a295fb13b80d32186fe81c206';
