// SPDX-License-Identifier: MIT
import 'dart:io';
import 'dart:ui' as ui;

/// Opt in to design-review PNGs with UNBOUND_WRITE_SCREENSHOTS=1.
///
/// Call after rendering and keep image assertions and disposal at the call site,
/// so ordinary test runs exercise the same rendering without encoding or I/O.
Future<void> writeScreenshotPng(ui.Image image, String path) async {
  if (Platform.environment['UNBOUND_WRITE_SCREENSHOTS'] != '1') return;

  final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
  final file = File(path);
  file.parent.createSync(recursive: true);
  file.writeAsBytesSync(
    bytes!.buffer.asUint8List(bytes.offsetInBytes, bytes.lengthInBytes),
  );
}
