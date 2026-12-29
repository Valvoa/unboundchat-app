// SPDX-License-Identifier: MIT
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/design_golden_harness.dart';

const storeFontFallbacks = [
  'NotoColorEmoji',
  'Store',
  'StoreArabic',
  'StoreHebrew',
  'StoreDevanagari',
  'StoreThai',
  'StoreCjk',
];

/// Test engines lack OS script fallback. Keep bundled product faces intact and
/// load a separate family per script so Skia can match each missing character.
Future<void> loadStoreFonts() async {
  await loadDesignGoldenFonts();
  for (final script in ['', 'Arabic', 'Hebrew', 'Devanagari', 'Thai', 'Cjk']) {
    final loader = FontLoader('Store$script');
    final paths = script == 'Cjk'
        ? [
            Platform.environment['STORE_CJK_FONT'] ??
                '/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc',
          ]
        : [
            for (final weight in ['Regular', 'Bold'])
              '/usr/share/fonts/truetype/noto/NotoSans$script-$weight.ttf',
          ];
    for (final path in paths) {
      if (!File(path).existsSync()) {
        throw FileSystemException('store_font_missing: $path');
      }
      loader.addFont(
        Future.value(ByteData.sublistView(await File(path).readAsBytes())),
      );
    }
    await loader.load();
  }
}

TextStyle storeTextStyle(TextStyle? style, {String? inheritedFamily}) =>
    (style ?? const TextStyle()).copyWith(
      fontFamily: style?.fontFamily ?? inheritedFamily ?? 'Inter',
      fontFamilyFallback: {
        ...?style?.fontFamilyFallback,
        ...storeFontFallbacks,
      }.toList(),
    );

InlineSpan _fallbackSpan(InlineSpan span, {String? inheritedFamily}) {
  if (span is! TextSpan) return span;
  final family = span.style?.fontFamily ?? inheritedFamily ?? 'Inter';
  // Package icon styles prefix every fallback with their package name. They
  // contain glyph IDs, not localized text, and retain their loaded icon font.
  if (family == 'MaterialIcons' || family.startsWith('packages/')) {
    return span;
  }
  final children = span.children
      ?.map((child) => _fallbackSpan(child, inheritedFamily: family))
      .toList();
  final complete = storeFontFallbacks.every(
    (family) => span.style?.fontFamilyFallback?.contains(family) ?? false,
  );
  if (complete &&
      (children == null ||
          List.generate(
            children.length,
            (index) => identical(children[index], span.children![index]),
          ).every((same) => same))) {
    return span;
  }
  return TextSpan(
    text: span.text,
    style: storeTextStyle(span.style, inheritedFamily: family),
    children: children,
    recognizer: span.recognizer,
    mouseCursor: span.mouseCursor,
    onEnter: span.onEnter,
    onExit: span.onExit,
    semanticsLabel: span.semanticsLabel,
    semanticsIdentifier: span.semanticsIdentifier,
    locale: span.locale,
    spellOut: span.spellOut,
  );
}

/// Supply the OS fallback that the Flutter test engine omits, including styles
/// that explicitly replace the theme's fallback list. Only font resolution is
/// supplemented; shipped text, widgets, dimensions and primary fonts survive.
Future<void> applyStoreFontFallbacks(WidgetTester tester) async {
  for (var pass = 0; pass < 8; pass++) {
    var changed = false;
    for (final element
        in find.byType(RichText, skipOffstage: false).evaluate()) {
      final paragraph = element.renderObject;
      if (paragraph is! RenderParagraph) continue;
      final updated = _fallbackSpan(paragraph.text);
      if (!identical(updated, paragraph.text)) {
        paragraph.text = updated;
        changed = true;
      }
    }
    // Lightweight assistant prose uses SelectableText.rich, whose renderer
    // is RenderEditable rather than the RichText/RenderParagraph path above.
    for (final element
        in find.byType(EditableText, skipOffstage: false).evaluate()) {
      final editable = (element as StatefulElement).state as EditableTextState;
      final render = editable.renderEditable;
      final original = render.text;
      if (original == null) continue;
      final updated = _fallbackSpan(original);
      if (!identical(updated, original)) {
        render.text = updated;
        changed = true;
      }
    }
    if (!changed) return;
    // Flush the render pipeline directly: a widget frame would re-install the
    // product spans before paint, undoing the test-engine-only fallback.
    final pipeline = tester.binding.rootPipelineOwner;
    pipeline.flushLayout();
    pipeline.flushCompositingBits();
    pipeline.flushPaint();
  }
  throw StateError('store_font_fallback_did_not_settle');
}

/// Compare actual rasterized glyphs with the engine's .notdef glyph, including
/// explicit styles without theme fallbacks (Copy/Share use these in the app).
/// A negative control proves the detector rejects missing glyphs.
Future<void> verifyStoreGlyphs(String locale, String text) async {
  for (final family in ['Inter', 'InstrumentSerif', 'JetBrainsMono']) {
    final tofu = await _glyphPixels(0x10ffff, family);
    for (final rune in text.runes.toSet()) {
      if (String.fromCharCode(rune).trim().isEmpty ||
          [0x200c, 0x200d, 0x200e, 0x200f].contains(rune)) {
        continue;
      }
      final pixels = await _glyphPixels(rune, family);
      if (pixels == tofu) {
        throw StateError(
          'store_glyph_missing: $locale/$family/U+${rune.toRadixString(16)}',
        );
      }
    }
  }
}

Future<String> _glyphPixels(int rune, String family) async {
  final painter = TextPainter(
    text: TextSpan(
      text: String.fromCharCode(rune),
      style: storeTextStyle(
        TextStyle(
          fontFamily: family,
          fontSize: 32,
          color: const ui.Color(0xffffffff),
        ),
      ),
    ),
    textDirection: TextDirection.ltr,
  )..layout(maxWidth: 128);
  final recorder = ui.PictureRecorder();
  painter.paint(ui.Canvas(recorder), const ui.Offset(8, 8));
  final picture = recorder.endRecording();
  final image = await picture.toImage(144, 96);
  try {
    final data = await image.toByteData();
    return String.fromCharCodes(data!.buffer.asUint8List());
  } finally {
    image.dispose();
    picture.dispose();
    painter.dispose();
  }
}
