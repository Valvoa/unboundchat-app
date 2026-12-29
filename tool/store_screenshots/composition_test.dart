// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/shared/widgets/app_canvas.dart';
import 'package:unboundchat/shared/widgets/unbound_logo.dart';

import '../../test/store_screenshots/fonts.dart';
import 'composition.dart';
import 'rgb_png.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final content =
      jsonDecode(
            File('tool/store_screenshots/content/en.json').readAsStringSync(),
          )
          as Map<String, dynamic>;
  final captions = (content['captions'] as List).cast<String>();
  final headline = content['featureHeadline'] as String;

  setUpAll(loadStoreFonts);

  testWidgets('explicit phrase breaks preserve the full caption width', (
    tester,
  ) async {
    _viewport(tester, StoreTarget.playPhone.canvas, 1);
    const caption = 'Connect Hermes\nor OpenClaw';
    const composition = StoreComposition(
      target: StoreTarget.playPhone,
      caption: caption,
      canvasTone: AppCanvasTone.plain,
      screen: SizedBox.expand(),
    );
    await tester.pumpWidget(_app(composition));
    expect(tester.takeException(), isNull);
    final layout = composition.layout(
      tester.element(find.byWidget(composition)),
    );
    expect(layout.text.width, 312);
    expect(layout.text.lines, 2);
    expect(layout.card, StoreTarget.playPhone.card);
  });

  testWidgets('CJK phone captions reject a third line', (tester) async {
    _viewport(tester, StoreTarget.playPhone.canvas, 1);
    await tester.pumpWidget(
      _app(
        const StoreComposition(
          target: StoreTarget.playPhone,
          caption: '専用AI\nエージェントを\nアプリで',
          canvasTone: AppCanvasTone.plain,
          screen: SizedBox.expand(),
        ),
      ),
    );
    expect(tester.takeException(), isA<StateError>());
  });

  testWidgets('shortened Greek desktop privacy keeps the original card', (
    tester,
  ) async {
    final data =
        jsonDecode(
              File('tool/store_screenshots/content/el.json').readAsStringSync(),
            )
            as Map<String, dynamic>;
    _viewport(tester, StoreTarget.msDesktop.canvas, 1);
    final composition = StoreComposition(
      target: StoreTarget.msDesktop,
      caption: (data['captions'] as List)[1] as String,
      canvasTone: AppCanvasTone.plain,
      screen: const SizedBox.expand(),
    );
    await tester.pumpWidget(_app(composition));
    expect(tester.takeException(), isNull);
    final layout = composition.layout(
      tester.element(find.byWidget(composition)),
    );
    expect(layout.text.lines, 1);
    expect(layout.card, StoreTarget.msDesktop.card);
  });

  testWidgets('Persian privacy uses three balanced lines at the floor', (
    tester,
  ) async {
    final data =
        jsonDecode(
              File('tool/store_screenshots/content/fa.json').readAsStringSync(),
            )
            as Map<String, dynamic>;
    final caption = (data['captions'] as List)[1] as String;
    _viewport(tester, StoreTarget.playPhone.canvas, 1);
    final composition = StoreComposition(
      target: StoreTarget.playPhone,
      caption: caption,
      canvasTone: AppCanvasTone.plain,
      screen: const SizedBox.expand(),
    );
    await tester.pumpWidget(
      _app(
        Directionality(textDirection: TextDirection.rtl, child: composition),
      ),
    );
    expect(tester.takeException(), isNull);
    final layout = composition.layout(
      tester.element(find.byWidget(composition)),
    );
    expect(layout.text.lines, 3);
    expect(layout.text.style.fontSize, 26);
    expect(layout.card.top, closeTo(180.6, .001));
    expect(layout.card.bottom, 616);
    expect(
      tester.getRect(find.text(caption)).bottom,
      lessThan(layout.card.top),
    );
    expect(
      () => StoreTextLayout.fit(
        tester.element(find.byWidget(composition)),
        text: caption,
        width: 312,
        initialSize: 32,
        minimumSize: 26,
        maxLines: 2,
        maxHeight: 96,
        height: 1.1,
      ),
      throwsStateError,
      reason: 'The old two-line geometry cannot render this approved copy.',
    );
  });

  testWidgets(
    'all translated captions fit; third lines preserve card bottoms',
    (tester) async {
      final files = Directory('tool/store_screenshots/content')
          .listSync()
          .whereType<File>()
          .where((file) => file.path.endsWith('.json'));
      var thirdLines = 0;
      for (final file in files) {
        final locale = file.uri.pathSegments.last.split('.').first;
        final data =
            jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
        for (final target in StoreTarget.values) {
          _viewport(tester, target.canvas, target.pixelRatio);
          for (final caption in (data['captions'] as List).cast<String>()) {
            final composition = StoreComposition(
              target: target,
              caption: caption,
              canvasTone: AppCanvasTone.plain,
              screen: const SizedBox.expand(),
            );
            await tester.pumpWidget(
              _app(
                Directionality(
                  textDirection: ['ar', 'fa', 'he'].contains(locale)
                      ? TextDirection.rtl
                      : TextDirection.ltr,
                  child: composition,
                ),
              ),
            );
            expect(
              tester.takeException(),
              isNull,
              reason: '$locale/$target/$caption',
            );
            final layout = composition.layout(
              tester.element(find.byWidget(composition)),
            );
            final card = tester.getRect(find.byType(ClipRRect));
            expect(card.bottom, target.card.bottom);
            expect(card.width, target.card.width);
            expect(layout.text.lines, lessThanOrEqualTo(3));
            if (['ja', 'zh', 'zh_TW', 'ko'].contains(locale)) {
              expect(
                layout.text.lines,
                target.isDesktop ? 1 : 2,
                reason: '$locale/$target/$caption',
              );
              expect(layout.card, target.card);
              if (!target.isDesktop) {
                expect(
                  layout.text.width,
                  target.canvas.width - 2 * target.sidePad,
                );
              }
            }
            expect(
              tester.getRect(find.text(composition.displayCaption)).bottom,
              lessThanOrEqualTo(card.top),
            );
            if (layout.text.lines == 3) {
              thirdLines++;
              expect(layout.text.style.fontSize, target.captionSize - 6);
              final extra = (target.captionSize - 6) * 1.1;
              expect(card.top, closeTo(target.card.top + extra, .001));
              expect(layout.appSize.width, target.appSize.width);
              expect(
                layout.appSize.height,
                closeTo(
                  target.appSize.height -
                      extra * target.appSize.width / card.width,
                  .001,
                ),
              );
              final measure = TextPainter(
                text: TextSpan(text: caption, style: layout.text.style),
                textDirection: Directionality.of(
                  tester.element(find.text(caption)),
                ),
              )..layout(maxWidth: layout.text.width - 8);
              expect(measure.computeLineMetrics().length, greaterThan(3));
              measure.dispose();
            } else {
              expect(card, target.card);
            }
          }
        }
      }
      expect(thirdLines, greaterThan(0));
    },
  );

  testWidgets('four caption lines fail instead of clipping or ellipsizing', (
    tester,
  ) async {
    _viewport(tester, StoreTarget.playPhone.canvas, 1);
    await tester.pumpWidget(
      _app(
        StoreComposition(
          target: StoreTarget.playPhone,
          caption: List.filled(100, 'UnboundChat').join(' '),
          canvasTone: AppCanvasTone.plain,
          screen: const SizedBox.expand(),
        ),
      ),
    );
    expect(
      tester.takeException(),
      isA<StateError>().having(
        (error) => error.message,
        'layout diagnostic',
        allOf(
          contains('store_caption_does_not_fit'),
          contains('requiredLines='),
          contains('maxLines=3'),
          contains('fontSize=26.0'),
          contains('width=312.0'),
        ),
      ),
    );
  });

  test('English content has eight captions and a short feature headline', () {
    expect(captions, hasLength(8));
    expect(captions.every((caption) => caption.trim().isNotEmpty), isTrue);
    expect(headline.split(RegExp(r'\s+')).length, lessThanOrEqualTo(5));
    expect(UnboundLogo.assetPath, 'assets/icons/logo.svg');
  });

  for (final target in StoreTarget.values) {
    testWidgets('${target.id}: all captions fit above the complete app', (
      tester,
    ) async {
      _viewport(tester, target.canvas, target.pixelRatio);
      for (final caption in captions) {
        MediaQueryData? screenMedia;
        Size? screenSize;
        await tester.pumpWidget(
          _app(
            StoreComposition(
              target: target,
              caption: caption,
              canvasTone: AppCanvasTone.plain,
              screen: Builder(
                builder: (context) {
                  screenMedia = MediaQuery.of(context);
                  return LayoutBuilder(
                    builder: (context, constraints) {
                      screenSize = constraints.biggest;
                      return const SizedBox.expand();
                    },
                  );
                },
              ),
            ),
          ),
        );
        expect(tester.takeException(), isNull, reason: caption);
        expect(screenMedia!.size, target.appSize);
        expect(screenSize, target.appSize);
        expect(screenMedia!.padding, EdgeInsets.zero);
        expect(screenMedia!.viewInsets, EdgeInsets.zero);
        expect(screenMedia!.viewPadding, EdgeInsets.zero);
        expect(screenMedia!.systemGestureInsets, EdgeInsets.zero);
        final captionRect = tester.getRect(find.text(caption));
        expect(captionRect.top, target.topPad);
        final rendered = tester.widget<Text>(find.text(caption));
        final measure = TextPainter(
          text: TextSpan(text: caption, style: rendered.style),
          textDirection: TextDirection.ltr,
        )..layout(maxWidth: captionRect.width);
        final lines = measure.computeLineMetrics();
        if (lines.length == 2) {
          expect(lines.last.width / lines.first.width, greaterThan(.5));
          measure.layout(maxWidth: captionRect.width - 8);
          expect(measure.computeLineMetrics().length, greaterThan(2));
        }
        measure.dispose();
        expect(captionRect.bottom, lessThanOrEqualTo(target.card.top));
        expect(tester.getRect(find.byType(ClipRRect)), target.card);
        final fitted = tester.widget<FittedBox>(find.byType(FittedBox));
        expect(fitted.fit, BoxFit.contain);
        expect(
          tester
              .renderObject<RenderParagraph>(find.text(caption))
              .text
              .style!
              .decoration,
          TextDecoration.none,
        );
      }
    });
  }

  testWidgets(
    'caption reduces by two pixels and rejects copy below its floor',
    (tester) async {
      _viewport(tester, const Size(360, 640), 1);
      Widget fixture(String text, {double width = 100}) => _app(
        Center(
          child: SizedBox(
            width: width,
            child: StoreFittedText(
              text: text,
              initialSize: 32,
              minimumSize: 26,
              maxLines: 1,
              maxHeight: 100,
              height: 1.1,
            ),
          ),
        ),
      );
      await tester.pumpWidget(fixture('Unbound'));
      expect(tester.takeException(), isNull);
      final text = tester.widget<Text>(find.text('Unbound'));
      expect(text.style!.fontSize, lessThan(32));
      expect(text.style!.fontSize, greaterThanOrEqualTo(26));
      expect((32 - text.style!.fontSize!) % 2, 0);

      await tester.pumpWidget(fixture(List.filled(40, 'Unbound').join(' ')));
      expect(tester.takeException(), isA<StateError>());
      await tester.pumpWidget(fixture('W', width: 1));
      expect(tester.takeException(), isA<StateError>());
    },
  );

  for (final direction in TextDirection.values) {
    testWidgets('feature graphic ${direction.name}: geometry and capture', (
      tester,
    ) async {
      _viewport(tester, const Size(1024, 500), 1);
      const captureKey = ValueKey('store-feature-capture');
      await tester.pumpWidget(
        _app(
          Directionality(
            textDirection: direction,
            child: RepaintBoundary(
              key: captureKey,
              child: StoreFeatureGraphic(headline: headline),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      final logoRect = tester.getRect(find.byType(UnboundLogo));
      expect(logoRect.size, const Size(220, 220));
      expect(logoRect.top, 140);
      expect(
        direction == TextDirection.ltr ? logoRect.left : 1024 - logoRect.right,
        80,
      );
      final wordmark = tester.getRect(find.text('UnboundChat'));
      final headlineRect = tester.getRect(find.text(headline));
      expect(headlineRect.top - wordmark.bottom, closeTo(18, .001));
      expect((wordmark.top + headlineRect.bottom) / 2, closeTo(250, .001));
      final text = tester.widget<Text>(find.text(headline));
      for (final copy in ['UnboundChat', headline]) {
        expect(
          tester
              .renderObject<RenderParagraph>(find.text(copy))
              .text
              .style!
              .decoration,
          TextDecoration.none,
        );
      }
      expect(text.textAlign, TextAlign.start);
      expect(text.style!.fontSize, 78);
      expect(
        direction == TextDirection.ltr ? wordmark.left : 1024 - wordmark.right,
        340,
      );

      if (direction == TextDirection.ltr) {
        final boundary = tester.renderObject<RenderRepaintBoundary>(
          find.byKey(captureKey),
        );
        await tester.runAsync(() async {
          final image = await boundary.toImage();
          try {
            expect(image.width, 1024);
            expect(image.height, 500);
            final bytes = await encodeStoreRgbPng(image);
            expect(bytes[25], 2, reason: 'Store uploads must be RGB');
            final original = (await image.toByteData(
              format: ui.ImageByteFormat.rawStraightRgba,
            ))!;
            expect(
              img.decodePng(bytes)!.getBytes(order: img.ChannelOrder.rgba),
              original.buffer.asUint8List(
                original.offsetInBytes,
                original.lengthInBytes,
              ),
              reason: 'RGB encoding must preserve every rendered pixel',
            );
            final output = File(
              // Contract checks must not overwrite an upload or its manifest.
              'build/store_screenshots/contracts/feature_graphic.png',
            );
            output.parent.createSync(recursive: true);
            output.writeAsBytesSync(bytes);
          } finally {
            image.dispose();
          }
        });
      }
    });
  }
}

Widget _app(Widget home) => MaterialApp(
  debugShowCheckedModeBanner: false,
  theme: AppTheme.buildDark(),
  home: MediaQuery(
    data: const MediaQueryData(disableAnimations: true),
    child: home,
  ),
);

void _viewport(WidgetTester tester, Size size, double ratio) {
  tester.view.physicalSize = size * ratio;
  tester.view.devicePixelRatio = ratio;
  addTearDown(() {
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
  });
}
