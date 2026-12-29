// SPDX-License-Identifier: MIT
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:image/image.dart' as img;

/// Encode a store artifact without an alpha channel or changing its pixels.
///
/// Flutter's PNG encoder emits RGBA even for opaque captures. Reject unexpected
/// transparency rather than silently flattening it onto an invented background.
/// Errors propagate to the store runner's structured generation-failure report.
Future<Uint8List> encodeStoreRgbPng(ui.Image image) async {
  final data = (await image.toByteData(
    format: ui.ImageByteFormat.rawStraightRgba,
  ))!;
  final rgba = data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
  final rgb = Uint8List(image.width * image.height * 3);
  for (var source = 0, target = 0; source < rgba.length; source += 4) {
    if (rgba[source + 3] != 255) {
      throw StateError('store_image_not_opaque');
    }
    rgb[target++] = rgba[source];
    rgb[target++] = rgba[source + 1];
    rgb[target++] = rgba[source + 2];
  }
  return img.encodePng(
    img.Image.fromBytes(
      width: image.width,
      height: image.height,
      bytes: rgb.buffer,
      numChannels: 3,
    ),
  );
}
