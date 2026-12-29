// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/shared/widgets/full_screen_image_view.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/config/accent_presets.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../helpers/test_app.dart';
import '../../helpers/design_golden_harness.dart';

/// A 1x1 opaque PNG, small enough to keep the fixture literal.
final Uint8List _onePixelPng = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmM'
  'IQAAAABJRU5ErkJggg==',
);

Widget _host({
  VoidCallback? onSave,
  VoidCallback? onShare,
  bool canSave = true,
  bool canShare = true,
}) => createTestApp(
  overrides: const [],
  child: Builder(
    builder: (context) => Scaffold(
      body: Center(
        child: TextButton(
          onPressed: () => Navigator.of(context).push(
            FullScreenImageView.route(
              onImageError: _imageError,
              context: context,
              image: MemoryImage(_onePixelPng),
              semanticLabel: 'A shiba inu in a Japanese garden',
              onSave: onSave,
              onShare: onShare,
              canSave: canSave,
              canShare: canShare,
            ),
          ),
          child: const Text('open'),
        ),
      ),
    ),
  ),
);

Future<void> _open(WidgetTester tester) async {
  await tester.tap(find.text('open'));
  await tester.pumpAndSettle();
}

void main() {
  late Uint8List goldenImage;
  setUpAll(() async {
    await loadDesignGoldenFonts();
    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder);
    canvas.drawRect(
      const Rect.fromLTWH(0, 0, 320, 200),
      Paint()..color = const Color(0xFF206F80),
    );
    canvas.drawCircle(
      const Offset(240, 55),
      35,
      Paint()..color = const Color(0xFFF6C96A),
    );
    final shore = Path()
      ..moveTo(0, 160)
      ..lineTo(110, 90)
      ..lineTo(210, 165)
      ..lineTo(320, 120)
      ..lineTo(320, 200)
      ..lineTo(0, 200)
      ..close();
    canvas.drawPath(shore, Paint()..color = const Color(0xFF4D9B83));
    final image = await recorder.endRecording().toImage(320, 200);
    goldenImage = (await image.toByteData(
      format: ui.ImageByteFormat.png,
    ))!.buffer.asUint8List();
    image.dispose();
  });
  setUp(initTestPreferences);

  for (final brightness in Brightness.values) {
    for (final formFactor in DesignGoldenFormFactor.values) {
      testWidgets(
        '${brightness.name} ${formFactor.name} full screen image golden',
        (tester) async {
          prepareDesignGoldenViewport(tester, formFactor);
          await pumpDesignGolden(
            tester,
            brightness: brightness,
            formFactor: formFactor,
            home: Builder(
              builder: (context) => Scaffold(
                body: TextButton(
                  onPressed: () => Navigator.of(context).push(
                    FullScreenImageView.route(
                      onImageError: _imageError,
                      context: context,
                      image: MemoryImage(goldenImage),
                      semanticLabel: 'Coastal artwork',
                      onSave: () {},
                      onShare: () {},
                    ),
                  ),
                  child: const Opacity(opacity: 0, child: Text('open')),
                ),
              ),
            ),
          );
          await tester.tap(find.text('open'));
          await tester.pumpAndSettle();
          await expectLater(
            find.byType(MaterialApp),
            matchesGoldenFile(
              'goldens/full_screen_image_${brightness.name}_${formFactor.name}.png',
            ),
          );
        },
      );
    }
  }

  testWidgets('RTL full screen image golden', (tester) async {
    prepareDesignGoldenViewport(tester, DesignGoldenFormFactor.mobile);
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          locale: const Locale('ar'),
          supportedLocales: AppLocalizations.supportedLocales,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          theme: AppTheme.fromSeed(AccentPresets.defaultSeed, Brightness.light),
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () => Navigator.of(context).push(
                  FullScreenImageView.route(
                    onImageError: _imageError,
                    context: context,
                    image: MemoryImage(goldenImage),
                    semanticLabel: 'Coastal artwork',
                    onSave: () {},
                    onShare: () {},
                  ),
                ),
                child: const Opacity(opacity: 0, child: Text('open')),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    await expectLater(
      find.byType(MaterialApp),
      matchesGoldenFile('goldens/full_screen_image_light_mobile_ar.png'),
    );
  });

  testWidgets('the viewer zooms the picture and closes on its own control', (
    tester,
  ) async {
    await tester.pumpWidget(_host());
    await _open(tester);

    expect(find.byType(FullScreenImageView), findsOneWidget);
    final viewer = tester.widget<InteractiveViewer>(
      find.byType(InteractiveViewer),
    );
    expect(viewer.minScale, 1.0);
    expect(viewer.maxScale, 4.0);

    final close = find.byKey(const ValueKey('full-screen-image-close'));
    expect(tester.getSize(close).height, greaterThanOrEqualTo(44));
    expect(tester.getSize(close).width, greaterThanOrEqualTo(44));
    await tester.tap(close);
    await tester.pumpAndSettle();
    expect(find.byType(FullScreenImageView), findsNothing);
  });

  testWidgets('double tap toggles between 1× and 2×', (tester) async {
    await tester.pumpWidget(_host());
    await _open(tester);

    double scale() => tester
        .widget<InteractiveViewer>(find.byType(InteractiveViewer))
        .transformationController!
        .value
        .getMaxScaleOnAxis();

    final image = find.byType(InteractiveViewer);
    await tester.tap(image);
    await tester.pump(const Duration(milliseconds: 50));
    await tester.tap(image);
    await tester.pumpAndSettle();
    expect(scale(), closeTo(2, 0.01));

    await tester.tap(image);
    await tester.pump(const Duration(milliseconds: 50));
    await tester.tap(image);
    await tester.pumpAndSettle();
    expect(scale(), closeTo(1, 0.01));
  });

  testWidgets('image taps keep the viewer open; backdrop taps close it', (
    tester,
  ) async {
    await tester.pumpWidget(_host());
    await _open(tester);
    await tester.tap(find.byType(Image));
    await tester.pumpAndSettle();
    expect(find.byType(FullScreenImageView), findsOneWidget);

    await tester.tapAt(const Offset(120, 180));
    await tester.pumpAndSettle();
    expect(find.byType(FullScreenImageView), findsNothing);
  });

  testWidgets('reduced motion double tap reaches 2× in one frame', (
    tester,
  ) async {
    tester.platformDispatcher.accessibilityFeaturesTestValue =
        const FakeAccessibilityFeatures(disableAnimations: true);
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
    await tester.pumpWidget(_host());
    await _open(tester);
    final image = find.byType(InteractiveViewer);
    await tester.tap(image);
    await tester.pump(const Duration(milliseconds: 50));
    await tester.tap(image);
    await tester.pump();
    final scale = tester
        .widget<InteractiveViewer>(image)
        .transformationController!
        .value
        .getMaxScaleOnAxis();
    expect(scale, closeTo(2, 0.01));
    await tester.pump(const Duration(milliseconds: 50));
  });

  testWidgets('Escape dismisses the viewer', (tester) async {
    await tester.pumpWidget(_host());
    await _open(tester);

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.byType(FullScreenImageView), findsNothing);
  });

  testWidgets('save and share fire their callbacks when supplied', (
    tester,
  ) async {
    var saves = 0;
    var shares = 0;
    await tester.pumpWidget(
      _host(onSave: () => saves++, onShare: () => shares++),
    );
    await _open(tester);

    await tester.tap(find.byKey(const ValueKey('full-screen-image-save')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('full-screen-image-share')));
    await tester.pumpAndSettle();
    expect(saves, 1);
    expect(shares, 1);
  });

  testWidgets('no callbacks means no actions, and refusal means disabled', (
    tester,
  ) async {
    await tester.pumpWidget(_host());
    await _open(tester);
    expect(find.byKey(const ValueKey('full-screen-image-save')), findsNothing);
    expect(find.byKey(const ValueKey('full-screen-image-share')), findsNothing);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();

    var saves = 0;
    await tester.pumpWidget(
      _host(onSave: () => saves++, canSave: false, onShare: () {}),
    );
    await _open(tester);
    final save = find.descendant(
      of: find.byKey(const ValueKey('full-screen-image-save')),
      matching: find.byType(IconButton),
    );
    expect(tester.widget<IconButton>(save).onPressed, isNull);
    expect(saves, 0);
  });

  testWidgets('the picture carries its own semantic label', (tester) async {
    final handle = tester.ensureSemantics();
    await tester.pumpWidget(_host());
    await _open(tester);

    expect(
      find.bySemanticsLabel('A shiba inu in a Japanese garden'),
      findsOneWidget,
    );
    handle.dispose();
  });
}

void _imageError(Object error, StackTrace? stack) {}
