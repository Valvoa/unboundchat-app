// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/app_icons.dart';
import 'package:unboundchat/shared/widgets/composer/media_draft_tray.dart';

import '../../../helpers/design_golden_harness.dart';
import '../../../helpers/test_app.dart';

/// A 1x1 opaque PNG, small enough to keep the fixture literal.
final Uint8List _onePixelPng = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmM'
  'IQAAAABJRU5ErkJggg==',
);

final _tiles = <MediaDraftTile>[
  MediaDraftTile(
    onImageError: _imageError,
    id: 'a',
    label: 'Synthetic preview.png',
    kindIcon: AppIcons.image,
    sizeBytes: 123456,
    thumbnail: MemoryImage(_onePixelPng),
  ),
  const MediaDraftTile(
    onImageError: _imageError,
    id: 'b',
    label: 'Synthetic notes for a very long September report.pdf',
    kindIcon: AppIcons.insertDriveFile,
    sizeBytes: 2048,
  ),
  const MediaDraftTile(
    onImageError: _imageError,
    id: 'c',
    label: 'Synthetic clip.mp4',
    kindIcon: AppIcons.video,
    sizeBytes: 900,
  ),
];

Finder _remove(String id) => find.byKey(ValueKey('media-draft-remove-$id'));

Future<void> _pumpTray(
  WidgetTester tester, {
  List<MediaDraftTile>? drafts,
  void Function(String id)? onRemove,
  bool enabled = true,
  double textScale = 1,
  TextDirection direction = TextDirection.ltr,
  bool reducedMotion = true,
}) => tester.pumpWidget(
  createTestApp(
    overrides: const [],
    child: Directionality(
      textDirection: direction,
      child: MediaQuery(
        data: MediaQueryData(
          textScaler: TextScaler.linear(textScale),
          disableAnimations: reducedMotion,
        ),
        child: Scaffold(
          body: Align(
            alignment: Alignment.topCenter,
            child: MediaDraftTray(
              drafts: drafts ?? _tiles,
              enabled: enabled,
              onRemove: onRemove ?? (_) {},
            ),
          ),
        ),
      ),
    ),
  ),
);

void main() {
  setUpAll(loadDesignGoldenFonts);
  setUp(initTestPreferences);

  testWidgets('an empty tray takes no space at all', (tester) async {
    await _pumpTray(tester, drafts: const []);
    expect(find.byKey(const ValueKey('hermes-media-draft-tray')), findsNothing);
  });

  testWidgets('a picture tile paints its thumbnail, others a kind face', (
    tester,
  ) async {
    await _pumpTray(tester);
    await tester.pump();

    expect(find.byType(Image), findsOneWidget);
    expect(find.text('PDF'), findsOneWidget);
    expect(find.text('2.0 KB'), findsOneWidget);
    expect(find.text('MP4'), findsOneWidget);
    expect(find.text('900 B'), findsOneWidget);
    // The picture tile shows the picture, not its extension.
    expect(find.text('PNG'), findsNothing);
  });

  testWidgets('every tile is 80 logical points with a 44 point remove target', (
    tester,
  ) async {
    await _pumpTray(tester);
    for (final id in ['a', 'b', 'c']) {
      expect(tester.getSize(_remove(id)), const Size(44, 44));
    }
    expect(
      tester.getSize(find.byType(MediaDraftTray)).height,
      greaterThanOrEqualTo(mediaDraftTileExtent),
    );
  });

  testWidgets('a tap over several frames removes exactly that draft', (
    tester,
  ) async {
    final removed = <String>[];
    await _pumpTray(tester, onRemove: removed.add);
    final gesture = await tester.startGesture(tester.getCenter(_remove('b')));
    await tester.pump(const Duration(milliseconds: 40));
    await tester.pump(const Duration(milliseconds: 40));
    await gesture.up();
    await tester.pump();
    await tester.pumpAndSettle();

    expect(removed, ['b']);
  });

  testWidgets('a disabled tray cannot be removed from', (tester) async {
    final removed = <String>[];
    await _pumpTray(tester, enabled: false, onRemove: removed.add);
    await tester.tap(_remove('a'));
    await tester.pump();

    expect(removed, isEmpty);
  });

  testWidgets('the remove control names its file to the screen reader', (
    tester,
  ) async {
    final handle = tester.ensureSemantics();
    await _pumpTray(tester);

    expect(find.bySemanticsLabel('Cancel: Synthetic clip.mp4'), findsOneWidget);
    expect(
      find.bySemanticsLabel('Synthetic preview.png, 120.6 KB'),
      findsOneWidget,
    );
    handle.dispose();
  });

  testWidgets('new tiles rise in and settle without losing remove actions', (
    tester,
  ) async {
    await _pumpTray(tester, reducedMotion: false);
    await tester.pump();
    final tiles = find.byType(MediaDraftEntrance);
    expect(tiles, findsNWidgets(3));
    await tester.pump(const Duration(milliseconds: 400));
    expect(tester.getSize(_remove('b')), const Size(44, 44));
  });

  for (final direction in TextDirection.values) {
    testWidgets('at 200 percent text and ${direction.name} nothing overflows', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(412, 892);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await _pumpTray(tester, textScale: 2, direction: direction);
      await tester.pump();

      expect(tester.takeException(), isNull);
      expect(tester.getSize(_remove('a')), const Size(44, 44));
      // The chip follows the reading direction, so it never covers the corner
      // the eye starts from.
      final tile = tester.getRect(find.byType(Image).first);
      final chip = tester.getCenter(_remove('a'));
      expect(
        direction == TextDirection.ltr
            ? chip.dx > tile.center.dx
            : chip.dx < tile.center.dx,
        isTrue,
      );
    });
  }

  for (final brightness in Brightness.values) {
    testWidgets('${brightness.name} media draft tray golden', (tester) async {
      prepareDesignGoldenViewport(tester, DesignGoldenFormFactor.mobile);
      await pumpDesignGolden(
        tester,
        brightness: brightness,
        formFactor: DesignGoldenFormFactor.mobile,
        home: Scaffold(
          body: Align(
            alignment: Alignment.topCenter,
            child: RepaintBoundary(
              key: const ValueKey('media-draft-tray-golden'),
              child: MediaDraftTray(drafts: _tiles, onRemove: (_) {}),
            ),
          ),
        ),
      );

      await expectLater(
        find.byKey(const ValueKey('media-draft-tray-golden')),
        matchesGoldenFile('goldens/media_draft_tray_${brightness.name}.png'),
      );
    });
  }
}

void _imageError(Object error, StackTrace? stack) {}
