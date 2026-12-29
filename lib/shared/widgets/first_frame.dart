// SPDX-License-Identifier: MIT
import 'package:flutter/widgets.dart';

/// Paint the safe startup surface before admitting storage or account work.
Future<void> paintFirstFrame(Widget surface, {bool waitForFrame = true}) async {
  runApp(surface);
  // A microtask yield does not grant the scheduler a frame. Background-send
  // launches may never receive a visible frame, so they retain their own path.
  if (waitForFrame) {
    await WidgetsBinding.instance.endOfFrame;
  }
}
