// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/config/typography.dart';

void main() {
  test('emoji font is bundled after the unchanged primary families', () {
    final manifest = File('pubspec.yaml').readAsStringSync();
    expect(manifest, contains('family: NotoColorEmoji'));
    for (final style in [
      AppTheme.light.textTheme.bodyMedium!,
      AppTheme.dark.textTheme.bodyLarge!,
      AppTheme.dark.primaryTextTheme.bodyMedium!,
    ]) {
      expect(style.fontFamilyFallback, contains('NotoColorEmoji'));
    }
    // Styles stay fallback-free so they inherit the theme's (and any test
    // harness's) fallback chain instead of replacing it.
    for (final style in [
      AppTypography.chatBody,
      AppTypography.mono,
      AppTypography.displaySerif,
    ]) {
      expect(style.fontFamilyFallback, isNull);
    }
    expect(AppTypography.chatBody.fontFamily, 'Inter');
    expect(AppTypography.mono.fontFamily, 'JetBrainsMono');
    expect(AppTypography.displaySerif.fontFamily, 'InstrumentSerif');
  });

  testWidgets('bundled emoji draws coloured pixels in the test engine', (
    tester,
  ) async {
    final manifest =
        jsonDecode(await rootBundle.loadString('FontManifest.json'))
            as List<dynamic>;
    final entry = manifest.cast<Map<String, dynamic>>().singleWhere(
      (font) => font['family'] == 'NotoColorEmoji',
    );
    final asset = (entry['fonts'] as List).first['asset'] as String;
    final loader = FontLoader('EmojiProof');
    loader.addFont(rootBundle.load(asset));
    await loader.load();
    const key = ValueKey('font-proof');
    await tester.pumpWidget(
      const Directionality(
        textDirection: TextDirection.ltr,
        child: Center(
          child: RepaintBoundary(
            key: key,
            child: ColoredBox(
              color: Colors.black,
              child: Text(
                '😂👍🎉 🇪🇸 🔥',
                style: TextStyle(
                  fontFamily: 'EmojiProof',
                  fontSize: 40,
                  color: Colors.white,
                ),
              ),
            ),
          ),
        ),
      ),
    );
    final boundary = tester.renderObject<RenderRepaintBoundary>(
      find.byKey(key),
    );
    await tester.runAsync(() async {
      final image = await boundary.toImage(pixelRatio: 2);
      final bytes = (await image.toByteData(
        format: ui.ImageByteFormat.rawRgba,
      ))!;
      var coloured = 0;
      for (var i = 0; i < bytes.lengthInBytes; i += 4) {
        final channels = [
          bytes.getUint8(i),
          bytes.getUint8(i + 1),
          bytes.getUint8(i + 2),
        ]..sort();
        if (channels.last - channels.first > 60) coloured++;
      }
      final png = await image.toByteData(format: ui.ImageByteFormat.png);
      await Directory('build/emoji').create(recursive: true);
      await File(
        'build/emoji/font-proof.png',
      ).writeAsBytes(png!.buffer.asUint8List());
      image.dispose();
      expect(
        coloured,
        greaterThan(500),
        reason: 'Bundled font must draw colour, not tofu or monochrome',
      );
    });
  });
  test('Noto OFL is available from the app licence registry', () async {
    LicenseRegistry.reset();
    AppTypography.registerFontLicenses();
    final licenses = await LicenseRegistry.licenses.toList();
    final noto = licenses.singleWhere(
      (license) => license.packages.contains('Noto Color Emoji'),
    );
    expect(
      noto.paragraphs.map((p) => p.text).join('\n'),
      contains('SIL OPEN FONT LICENSE'),
    );
  });
  testWidgets('emoji fallback leaves Latin and Cyrillic metrics unchanged', (
    tester,
  ) async {
    for (final style in [
      AppTypography.chatBody,
      AppTypography.mono,
      AppTypography.displaySerif,
    ]) {
      final loader = FontLoader(style.fontFamily!);
      final asset = switch (style.fontFamily) {
        'Inter' => 'assets/fonts/Inter-Regular.ttf',
        'JetBrainsMono' => 'assets/fonts/JetBrainsMono-Regular.ttf',
        _ => 'assets/fonts/InstrumentSerif-Regular.ttf',
      };
      loader.addFont(rootBundle.load(asset));
      await loader.load();
      final primary = TextPainter(
        text: TextSpan(
          text: 'Hello · Привет 123',
          style: style.copyWith(fontFamilyFallback: const []),
        ),
        textDirection: TextDirection.ltr,
      )..layout();
      final fallback = TextPainter(
        text: TextSpan(
          text: 'Hello · Привет 123',
          style: style.copyWith(
            fontFamilyFallback: AppTypography.emojiFallback,
          ),
        ),
        textDirection: TextDirection.ltr,
      )..layout();
      expect(fallback.size, primary.size);
      primary.dispose();
      fallback.dispose();
    }
  });

  testWidgets('app text inherits the emoji fallback from the theme', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.dark,
        home: const Material(
          child: Text('🚨 x', style: AppTypography.chatBody),
        ),
      ),
    );
    final rich = tester.widget<RichText>(find.byType(RichText).first);
    expect(rich.text.style!.fontFamilyFallback, contains('NotoColorEmoji'));
    expect(rich.text.style!.fontFamily, 'Inter');
  });
}
