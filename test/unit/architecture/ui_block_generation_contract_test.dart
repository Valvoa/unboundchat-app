// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block_catalog_entry.dart';

void main() {
  test('every block catalog uses a supported capability generation', () {
    final catalogs = Directory('lib/features/chat/domain/ui_blocks/types')
        .listSync(recursive: true)
        .whereType<File>()
        .where((file) => file.uri.pathSegments.last == 'catalog.json');
    expect(catalogs, isNotEmpty);
    for (final file in catalogs) {
      final catalog = jsonDecode(file.readAsStringSync()) as Map;
      expect(catalog['introducedIn'], isA<int>(), reason: file.path);
      expect(
        catalog['introducedIn'],
        inInclusiveRange(1, UiBlockCapability.values.length),
        reason: file.path,
      );
    }
  });
}
