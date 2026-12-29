// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block_catalog_entry.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block_guidance.dart';

import '../../../tool/generate_ui_block_hint.dart';

const _domain = 'lib/features/chat/domain/ui_blocks';
const _fixture = 'test/unit/tooling/fixtures/ui_block_gen3_catalog.json';
const _frozenHints = {
  'UI_BLOCKS_PLATFORM_HINT':
      'b87832863647fce57fe2ebc699d0f3dc43eafdc063421b22b50e3cd6b8c80dc4',
  // Re-pin the clarified v2 text; future v3 additions must not change it.
  'UI_BLOCKS_V2_PLATFORM_HINT':
      'df8491217a34ab26a09294223b35a8cef9f2732349a4f2f2d2d53b78c69199c9',
};

String _hint(String source, String name) => RegExp(
  'export const $name = String.raw`[\\s\\S]*?`;',
).firstMatch(source)!.group(0)!;

void main() {
  late Directory root;
  late File added;

  setUp(() {
    // Keep test writes inside this checkout, including temporary catalogs.
    final scratch = Directory('.dart_tool/ui-block-generator-tests')
      ..createSync(recursive: true);
    root = scratch.createTempSync('catalog-');
    final names =
        (jsonDecode(File('$_domain/ui_block_registry.json').readAsStringSync())
                as List)
            .cast<String>();
    for (final name in names) {
      final copy = File('${root.path}/$_domain/types/$name/catalog.json');
      copy.parent.createSync(recursive: true);
      copy.writeAsBytesSync(
        File('$_domain/types/$name/catalog.json').readAsBytesSync(),
      );
    }
    File(
      '${root.path}/$_domain/ui_block_registry.json',
    ).writeAsStringSync(jsonEncode([...names, 'fixture_gen3']));
    added = File('${root.path}/$_domain/types/fixture_gen3/catalog.json');
    added.parent.createSync(recursive: true);
    added.writeAsBytesSync(File(_fixture).readAsBytesSync());
  });
  tearDown(() => root.deleteSync(recursive: true));

  test(
    'v3 accepts a fixture type while v1 and v2 stay byte-identical',
    () async {
      final files = await renderUiBlockFiles(root: root.path);
      final hints = files['relay/src/presentation-hint.ts']!;
      for (final frozen in _frozenHints.entries) {
        final declaration = _hint(hints, frozen.key);
        expect(
          sha256.convert(utf8.encode(declaration)).toString(),
          frozen.value,
        );
        expect(declaration, isNot(contains('fixture_gen3')));
      }
      final baseline = await renderUiBlockFiles();
      for (final name in [
        'UI_BLOCKS_PLATFORM_HINT',
        'UI_BLOCKS_V2_PLATFORM_HINT',
      ]) {
        expect(
          _hint(hints, name),
          _hint(baseline['relay/src/presentation-hint.ts']!, name),
        );
        expect(_hint(hints, name), isNot(contains('fixture_gen3')));
      }
      final v3 = _hint(hints, 'UI_BLOCKS_V3_PLATFORM_HINT');
      expect(v3, contains('"fixture_gen3"'));
      expect(v3.indexOf('- "chart"'), lessThan(v3.indexOf('- "fixture_gen3"')));
      expect(
        files['$_domain/ui_block_catalog.g.dart'],
        contains('introducedIn: UiBlockCapability.v3'),
      );
    },
  );

  test('direct chat defaults to the newest registered generation', () {
    final json = jsonDecode(File(_fixture).readAsStringSync()) as Map;
    final entry = UiBlockCatalogEntry(
      type: json['type'] as String,
      introducedIn: UiBlockCapability.values.byName('v3'),
      whenToUse: json['whenToUse'] as String,
      schema: json['schema'] as String,
      limits: json['limits'] as String,
      example: jsonEncode(json['example']),
    );
    expect(uiBlockGuidance([entry]), contains('fixture_gen3'));
    expect(
      uiBlockGuidance([entry], capability: UiBlockCapability.v2),
      isNot(contains('fixture_gen3')),
    );
  });

  test(
    'generator rejects generations outside the supported integer range',
    () async {
      final catalog = jsonDecode(added.readAsStringSync()) as Map;
      for (final invalid in [
        0,
        UiBlockCapability.values.length + 1,
        1.5,
        '3',
        null,
      ]) {
        added.writeAsStringSync(
          jsonEncode({...catalog, 'introducedIn': invalid}),
        );
        await expectLater(
          renderUiBlockFiles(root: root.path),
          throwsA(isA<FormatException>()),
        );
      }
    },
  );
}
