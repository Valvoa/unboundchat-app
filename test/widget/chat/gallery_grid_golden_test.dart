// SPDX-License-Identifier: MIT
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/presentation/screens/image_gallery_screen.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/test_app.dart';

void main() {
  late Uint8List imageBytes;
  setUpAll(() async {
    await loadDesignGoldenFonts();
    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder);
    canvas.drawRect(
      const Rect.fromLTWH(0, 0, 240, 240),
      Paint()..color = const Color(0xFF1B7182),
    );
    canvas.drawCircle(
      const Offset(174, 63),
      33,
      Paint()..color = const Color(0xFFF5C56F),
    );
    final shore = Path()
      ..moveTo(0, 142)
      ..lineTo(65, 100)
      ..lineTo(150, 161)
      ..lineTo(240, 127)
      ..lineTo(240, 240)
      ..lineTo(0, 240)
      ..close();
    canvas.drawPath(shore, Paint()..color = const Color(0xFF5A9C86));
    final image = await recorder.endRecording().toImage(240, 240);
    imageBytes = (await image.toByteData(
      format: ui.ImageByteFormat.png,
    ))!.buffer.asUint8List();
    image.dispose();
  });
  setUp(initTestPreferences);

  const names = [
    'lighthouse, glass, dusk',
    'lighthouse, light on',
    'coastline, wide',
    'Split riva at night',
    'kitchen moodboard',
    'grandmother portrait sketch',
    'sunlit workspace',
    'harbor at dawn',
  ];
  final images = [
    for (var i = 0; i < names.length; i++)
      Attachment(
        id: i + 1,
        messageId: i + 1,
        filePath: 'fixture/gallery-$i.png',
        fileName: names[i],
        type: AttachmentType.image,
        fileSize: 1,
      ),
  ];

  for (final brightness in Brightness.values) {
    for (final formFactor in DesignGoldenFormFactor.values) {
      testWidgets('${brightness.name} ${formFactor.name} gallery grid golden', (
        tester,
      ) async {
        prepareDesignGoldenViewport(tester, formFactor);
        final thumbnail = MemoryImage(imageBytes);
        await pumpDesignGolden(
          tester,
          brightness: brightness,
          formFactor: formFactor,
          overrides: [
            conversationImagesProvider(1).overrideWithValue(AsyncData(images)),
          ],
          home: ImageGalleryScreen(
            conversationId: 1,
            thumbnailProvider: (_) => thumbnail,
          ),
        );
        await tester.runAsync(
          () => precacheImage(
            thumbnail,
            tester.element(find.byType(ImageGalleryScreen)),
          ),
        );
        await tester.pumpAndSettle();
        await expectLater(
          find.byType(ImageGalleryScreen),
          matchesGoldenFile(
            'goldens/gallery_grid_${brightness.name}_${formFactor.name}.png',
          ),
        );
      });
    }
  }
}
