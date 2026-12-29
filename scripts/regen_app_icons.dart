// SPDX-License-Identifier: MIT
// Regenerate Android launcher icons so the visual content sits CENTERED
// on the canvas. The previously-shipped icons had the chat-bubble visual
// placed in the upper-left of the canvas, which rendered as a left-shifted
// app icon on phone home/lock screens.
//
// Usage (from repo root):
//   dart run scripts/regen_app_icons.dart
//
// Inputs:
//   assets/icons/logo.png  (1024×1024, near-centered content with black bg)
//
// Outputs (overwrites in place):
//   android/app/src/main/res/mipmap-{m,h,xh,xxh,xxxh}dpi/
//     ic_launcher.png            (legacy square + rounded corners)
//     ic_launcher_round.png      (legacy circle mask)
//     ic_launcher_foreground.png (adaptive — content fills 100% of canvas;
//                                 launcher applies its own mask)
//
// The adaptive icon background stays the existing solid black defined in
// res/values/ic_launcher_background.xml. No package additions; uses the
// `image` package already in pubspec.

import 'dart:io';
import 'package:image/image.dart';

void main() async {
  final root = Directory.current.path;
  final sourcePath = '$root/assets/icons/logo.png';
  final source = decodePng(await File(sourcePath).readAsBytes());
  if (source == null) {
    stderr.writeln('Failed to decode $sourcePath');
    exit(1);
  }
  stderr.writeln(
      'Source: ${source.width}x${source.height}, channels=${source.numChannels}');

  // density → (legacy size in px, adaptive foreground size in px)
  const densities = <String, (int legacy, int foreground)>{
    'mdpi': (48, 108),
    'hdpi': (72, 162),
    'xhdpi': (96, 216),
    'xxhdpi': (144, 324),
    'xxxhdpi': (192, 432),
  };

  for (final entry in densities.entries) {
    final density = entry.key;
    final (legacy, fg) = entry.value;
    final dir = '$root/android/app/src/main/res/mipmap-$density';

    // Adaptive foreground — full source rescaled to the foreground canvas.
    // The source is square + already roughly centered, so a straight
    // resize gives a centered foreground. Android masks to the launcher's
    // adaptive shape (circle, squircle, rounded square) at runtime.
    final fgImg = copyResize(source,
        width: fg, height: fg, interpolation: Interpolation.cubic);
    await File('$dir/ic_launcher_foreground.png')
        .writeAsBytes(encodePng(fgImg));

    // Legacy launcher icon (rounded square mask). Pre-O Android uses this
    // PNG directly without applying its own shape mask, so the rounded
    // corners need to be baked into the bitmap.
    final base = copyResize(source,
        width: legacy, height: legacy, interpolation: Interpolation.cubic);
    final rounded = _applyRoundedCornerMask(base, legacy / 8);
    await File('$dir/ic_launcher.png').writeAsBytes(encodePng(rounded));

    // Round variant — full circle mask.
    final round = _applyCircleMask(base);
    await File('$dir/ic_launcher_round.png').writeAsBytes(encodePng(round));

    stderr.writeln(
        'Wrote $density: legacy=${legacy}px, foreground=${fg}px');
  }

  stderr.writeln('\nDone. Rebuild Android to pick up the new icons.');
}

/// Returns a copy of [src] with everything outside a rounded-square mask
/// replaced by transparent pixels.
Image _applyRoundedCornerMask(Image src, double radius) {
  final out = Image(
    width: src.width,
    height: src.height,
    numChannels: 4,
  );
  // Start fully transparent.
  for (var y = 0; y < out.height; y++) {
    for (var x = 0; x < out.width; x++) {
      out.setPixelRgba(x, y, 0, 0, 0, 0);
    }
  }
  for (var y = 0; y < src.height; y++) {
    for (var x = 0; x < src.width; x++) {
      if (_insideRoundedRect(x, y, src.width, src.height, radius)) {
        out.setPixel(x, y, src.getPixel(x, y));
      }
    }
  }
  return out;
}

/// Returns a copy of [src] cropped to a circle inscribed in the canvas.
Image _applyCircleMask(Image src) {
  final out = Image(
    width: src.width,
    height: src.height,
    numChannels: 4,
  );
  for (var y = 0; y < out.height; y++) {
    for (var x = 0; x < out.width; x++) {
      out.setPixelRgba(x, y, 0, 0, 0, 0);
    }
  }
  final cx = (src.width - 1) / 2;
  final cy = (src.height - 1) / 2;
  final r = src.width / 2;
  for (var y = 0; y < src.height; y++) {
    for (var x = 0; x < src.width; x++) {
      final dx = x - cx;
      final dy = y - cy;
      if (dx * dx + dy * dy <= r * r) {
        out.setPixel(x, y, src.getPixel(x, y));
      }
    }
  }
  return out;
}

bool _insideRoundedRect(int x, int y, int w, int h, double r) {
  // Inside the inner cross (always in)
  if (x >= r && x < w - r) return true;
  if (y >= r && y < h - r) return true;
  // Pick the relevant corner center
  double cx, cy;
  if (x < r && y < r) {
    cx = r;
    cy = r;
  } else if (x >= w - r && y < r) {
    cx = w - r;
    cy = r;
  } else if (x < r && y >= h - r) {
    cx = r;
    cy = h - r;
  } else {
    cx = w - r;
    cy = h - r;
  }
  final dx = x - cx;
  final dy = y - cy;
  return dx * dx + dy * dy <= r * r;
}
