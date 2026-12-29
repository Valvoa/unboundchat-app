// SPDX-License-Identifier: MIT
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

const _capture = bool.fromEnvironment('ADD_CODE_CAPTURE');

/// Capture review PNGs before the assertion/update step. Baselines are copied
/// separately before any render, so reviewing never overwrites the "before".
/// The copies are written only with `--dart-define=ADD_CODE_CAPTURE=true`;
/// otherwise this returns without rendering anything.
Future<void> captureAddCodeGolden(
  WidgetTester tester,
  Finder finder,
  String name,
) async {
  if (!_capture) return;
  await tester.runAsync(() async {
    final boundary = tester.renderObject<RenderRepaintBoundary>(finder);
    final rendered = await boundary.toImage(pixelRatio: 1);
    try {
      final bytes = await rendered.toByteData(format: ui.ImageByteFormat.png);
      final file = File('build/adddevui-goldens/after/$name.png');
      await file.parent.create(recursive: true);
      await file.writeAsBytes(bytes!.buffer.asUint8List());
    } finally {
      rendered.dispose();
    }
  });
}
