// SPDX-License-Identifier: MIT
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;

import 'contact_sheet.dart';
import 'rgb_png.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('store PNG is RGB and preserves every opaque pixel', () async {
    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder);
    const colors = [0xff123456, 0xffabcdef, 0xff000000, 0xffffffff];
    for (var i = 0; i < colors.length; i++) {
      canvas.drawRect(
        ui.Rect.fromLTWH(i.toDouble(), 0, 1, 1),
        ui.Paint()
          ..color = ui.Color(colors[i])
          ..isAntiAlias = false,
      );
    }
    final picture = recorder.endRecording();
    final image = await picture.toImage(colors.length, 1);
    try {
      final png = await encodeStoreRgbPng(image);
      // IHDR color type 2 is truecolor RGB; type 6 is RGBA even if opaque.
      expect(png[25], 2, reason: 'Google Play rejects an alpha channel');
      final decoded = img.decodePng(png)!;
      expect(decoded.width, colors.length);
      expect(decoded.height, 1);
      expect(decoded.numChannels, 3);
      final original = img.decodePng(
        (await image.toByteData(
          format: ui.ImageByteFormat.png,
        ))!.buffer.asUint8List(),
      )!;
      for (var x = 0; x < colors.length; x++) {
        final pixel = decoded.getPixel(x, 0);
        final source = original.getPixel(x, 0);
        expect([pixel.r, pixel.g, pixel.b], [source.r, source.g, source.b]);
        expect(
          [pixel.r, pixel.g, pixel.b],
          [(colors[x] >> 16) & 255, (colors[x] >> 8) & 255, colors[x] & 255],
        );
        expect(pixel.a, 255);
      }
    } finally {
      image.dispose();
      picture.dispose();
    }
  });

  test('store PNG rejects transparency instead of changing pixels', () async {
    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder);
    canvas.drawColor(const ui.Color(0x80123456), ui.BlendMode.src);
    final picture = recorder.endRecording();
    final image = await picture.toImage(2, 1);
    try {
      await expectLater(
        encodeStoreRgbPng(image),
        throwsA(
          isA<StateError>().having(
            (error) => error.message,
            'diagnostic',
            'store_image_not_opaque',
          ),
        ),
      );
    } finally {
      image.dispose();
      picture.dispose();
    }
  });

  test('resized demo fixture stays opaque and keeps every pixel', () async {
    final codec = await ui.instantiateImageCodec(
      await File('assets/icons/logo.png').readAsBytes(),
      targetWidth: 96,
    );
    final image = (await codec.getNextFrame()).image;
    try {
      final png = await encodeStoreRgbPng(image);
      expect(png[25], 2);
      final original = (await image.toByteData(
        format: ui.ImageByteFormat.rawStraightRgba,
      ))!;
      expect(
        img.decodePng(png)!.getBytes(order: img.ChannelOrder.rgba),
        original.buffer.asUint8List(
          original.offsetInBytes,
          original.lengthInBytes,
        ),
      );
    } finally {
      image.dispose();
      codec.dispose();
    }
  });

  test('contact sheet writer emits RGB with unchanged source pixels', () async {
    final root = Directory('build/store_screenshots/contracts');
    await root.create(recursive: true);
    final output = await root.createTemp('rgb-');
    final recorder = ui.PictureRecorder();
    ui.Canvas(recorder).drawColor(const ui.Color(0xff123456), ui.BlendMode.src);
    final picture = recorder.endRecording();
    final image = await picture.toImage(4, 2);
    try {
      final source = File('${output.path}/en/feature_graphic.png');
      await source.parent.create(recursive: true);
      await source.writeAsBytes(await encodeStoreRgbPng(image));
      await writeStoreContactSheets(output.path, [
        {
          'file': 'en/feature_graphic.png',
          'width': 4,
          'height': 2,
          'bytes': await source.length(),
        },
      ]);
      final png = await File(
        '${output.path}/review/en/feature_graphic/1.png',
      ).readAsBytes();
      expect(png[25], 2);
      final sheet = img.decodePng(png)!;
      expect(sheet.width, 4);
      expect(sheet.height, 26);
      for (var y = 24; y < 26; y++) {
        for (var x = 0; x < 4; x++) {
          final pixel = sheet.getPixel(x, y);
          expect([pixel.r, pixel.g, pixel.b], [0x12, 0x34, 0x56]);
        }
      }
    } finally {
      image.dispose();
      picture.dispose();
      await output.delete(recursive: true);
    }
  });
}
