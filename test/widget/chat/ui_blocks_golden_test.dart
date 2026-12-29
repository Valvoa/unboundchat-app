// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block_parser.dart';
import 'package:unboundchat/features/chat/presentation/widgets/ui_blocks/ui_block_view.dart';
import '../../helpers/design_golden_harness.dart';
import 'ui_blocks_fixtures.dart';
import 'ui_blocks_info_fixtures.dart';

void main() {
  GoldenFileComparator? originalComparator;
  setUpAll(() async {
    await loadDesignGoldenFonts();
    final captureRoot = Platform.environment['UI_BLOCKS_CAPTURE_ROOT'];
    if (captureRoot != null) {
      originalComparator = goldenFileComparator;
      goldenFileComparator = _CaptureComparator(
        goldenFileComparator,
        Directory(captureRoot),
      );
    }
  });
  tearDownAll(() {
    if (originalComparator != null) goldenFileComparator = originalComparator!;
  });
  for (final brightness in Brightness.values) {
    for (final type in [
      ...uiBlockSources.keys,
      for (final type in infoBlockPayloads.keys) 'info_$type',
      'pie',
      'line',
      'stats_wide',
      'compare_wide',
    ]) {
      final wide = type.endsWith('_wide');
      final formFactor = wide
          ? DesignGoldenFormFactor.desktop
          : DesignGoldenFormFactor.mobile;
      final block = switch (type) {
        _ when type.startsWith('info_') => parseUiBlock(
          jsonEncode(infoBlockPayloads[type.substring(5)]),
        ),
        'pie' => parseUiBlock(
          '{"type":"chart","title":"Travel share","kind":"pie","labels":["Train","Car","Bus"],"series":[{"name":"Trips","values":[50,30,20]}]}',
        ),
        'line' => parseUiBlock(
          uiBlockSources['chart']!.replaceFirst('"bar"', '"line"'),
        ),
        _ => fixtureBlock(type.replaceFirst('_wide', '')),
      };
      testWidgets('$type ${brightness.name}', (tester) async {
        prepareDesignGoldenViewport(tester, formFactor);
        await pumpDesignGolden(
          tester,
          brightness: brightness,
          formFactor: formFactor,
          home: Scaffold(
            body: Center(
              child: RepaintBoundary(
                key: const ValueKey('visual'),
                child: Material(
                  child: SizedBox(
                    width: wide ? 900 : 380,
                    child: UiBlockView(block: block, onSend: (_) async => true),
                  ),
                ),
              ),
            ),
          ),
        );
        expect(tester.takeException(), isNull);
        await expectLater(
          find.byKey(const ValueKey('visual')),
          matchesGoldenFile('goldens/ui_${type}_${brightness.name}.png'),
        );
      });
    }
  }
}

/// Saves the actual PNG bytes while retaining the ordinary exact-pixel verdict.
class _CaptureComparator extends GoldenFileComparator {
  _CaptureComparator(this.delegate, this.directory);
  final GoldenFileComparator delegate;
  final Directory directory;

  @override
  Future<bool> compare(Uint8List imageBytes, Uri golden) async {
    await directory.create(recursive: true);
    await File(
      '${directory.path}/${golden.pathSegments.last}',
    ).writeAsBytes(imageBytes);
    return delegate.compare(imageBytes, golden);
  }

  @override
  Future<void> update(Uri golden, Uint8List imageBytes) =>
      delegate.update(golden, imageBytes);

  @override
  Uri getTestUri(Uri key, int? version) => delegate.getTestUri(key, version);
}
