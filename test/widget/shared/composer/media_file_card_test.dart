// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/app_icons.dart';
import 'package:unboundchat/shared/widgets/composer/media_file_card.dart';

import '../../../helpers/design_golden_harness.dart';
import '../../../helpers/test_app.dart';

Future<void> _pumpCard(
  WidgetTester tester, {
  String name = 'test-document.pdf',
  String? mimeType = 'application/pdf',
  int? sizeBytes = 2048,
  double? progress,
  bool enabled = true,
  void Function(Offset position)? onTap,
  void Function(Offset position)? onLongPress,
  double textScale = 1,
  TextDirection direction = TextDirection.ltr,
}) => tester.pumpWidget(
  createTestApp(
    overrides: const [],
    child: Directionality(
      textDirection: direction,
      child: MediaQuery(
        data: MediaQueryData(
          textScaler: TextScaler.linear(textScale),
          disableAnimations: true,
        ),
        child: Scaffold(
          body: Align(
            alignment: Alignment.topCenter,
            child: MediaFileCard(
              name: name,
              icon: iconForMediaFile(mimeType: mimeType, fileName: name),
              sizeBytes: sizeBytes,
              progress: progress,
              enabled: enabled,
              onTap: onTap,
              onLongPress: onLongPress,
            ),
          ),
        ),
      ),
    ),
  ),
);

void main() {
  setUpAll(loadDesignGoldenFonts);
  setUp(initTestPreferences);

  testWidgets('a pdf reads as one card: name, PDF, size, pdf glyph', (
    tester,
  ) async {
    await _pumpCard(tester);

    expect(find.text('test-document.pdf'), findsOneWidget);
    expect(find.text('PDF · 2.0 KB'), findsOneWidget);
    expect(tester.widget<Icon>(find.byType(Icon)).icon, AppIcons.filePdf);
  });

  testWidgets('an archive draws the archive glyph, not the same page', (
    tester,
  ) async {
    await _pumpCard(
      tester,
      name: 'test-files.zip',
      mimeType: 'application/zip',
      sizeBytes: 1536,
    );

    expect(find.text('test-files.zip'), findsOneWidget);
    expect(find.text('ZIP · 1.5 KB'), findsOneWidget);
    final icon = tester.widget<Icon>(find.byType(Icon)).icon;
    expect(icon, AppIcons.fileArchive);
    expect(icon, isNot(AppIcons.filePdf));
    expect(icon, isNot(AppIcons.insertDriveFile));
  });

  testWidgets('an unknown size still shows the type alone', (tester) async {
    await _pumpCard(tester, sizeBytes: null);

    expect(find.text('PDF'), findsOneWidget);
  });

  testWidgets('the whole card is one touch target of at least 44 points', (
    tester,
  ) async {
    await _pumpCard(tester);
    final size = tester.getSize(find.byType(MediaFileCard));

    expect(size.height, greaterThanOrEqualTo(44));
    expect(size.width, greaterThanOrEqualTo(44));
    expect(size.width, lessThanOrEqualTo(mediaFileCardMaximumWidth));
  });

  testWidgets('the screen reader hears the name, the type and the size', (
    tester,
  ) async {
    final handle = tester.ensureSemantics();
    await _pumpCard(tester, onTap: (_) {});

    expect(
      find.bySemanticsLabel('test-document.pdf, PDF · 2.0 KB'),
      findsOneWidget,
    );
    handle.dispose();
  });

  testWidgets('semantic activation opens the file and menu at card center', (
    tester,
  ) async {
    final handle = tester.ensureSemantics();
    try {
      final taps = <Offset>[];
      final holds = <Offset>[];
      await _pumpCard(tester, onTap: taps.add, onLongPress: holds.add);
      final node = tester.getSemantics(
        find.bySemanticsLabel('test-document.pdf, PDF · 2.0 KB'),
      );
      expect(node.getSemanticsData().hasAction(SemanticsAction.tap), isTrue);
      expect(
        node.getSemanticsData().hasAction(SemanticsAction.longPress),
        isTrue,
      );
      final target = find.semantics.byLabel('test-document.pdf, PDF · 2.0 KB');
      tester.semantics.tap(target);
      tester.semantics.longPress(target);
      final center = tester.getCenter(find.byType(MediaFileCard));
      expect(taps, [center]);
      expect(holds, [center]);
    } finally {
      handle.dispose();
    }
  });

  testWidgets('keyboard activation opens the file and menu at card center', (
    tester,
  ) async {
    final taps = <Offset>[];
    final holds = <Offset>[];
    await _pumpCard(tester, onTap: taps.add, onLongPress: holds.add);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.f10);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.contextMenu);
    final center = tester.getCenter(find.byType(MediaFileCard));
    expect(taps, [center, center]);
    expect(holds, [center, center]);
  });

  testWidgets('disabled cards expose no semantic or keyboard activation', (
    tester,
  ) async {
    final handle = tester.ensureSemantics();
    try {
      final calls = <Offset>[];
      await _pumpCard(
        tester,
        enabled: false,
        onTap: calls.add,
        onLongPress: calls.add,
      );
      final data = tester
          .getSemantics(
            find.bySemanticsLabel('test-document.pdf, PDF · 2.0 KB'),
          )
          .getSemanticsData();
      expect(data.hasAction(SemanticsAction.tap), isFalse);
      expect(data.hasAction(SemanticsAction.longPress), isFalse);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.sendKeyEvent(LogicalKeyboardKey.contextMenu);
      expect(calls, isEmpty);
    } finally {
      handle.dispose();
    }
  });

  testWidgets('a tap over several frames reports the finger position once', (
    tester,
  ) async {
    final taps = <Offset>[];
    await _pumpCard(tester, onTap: taps.add);

    final target =
        tester.getTopLeft(find.byType(MediaFileCard)) + const Offset(12, 12);
    final gesture = await tester.startGesture(target);
    await tester.pump(const Duration(milliseconds: 40));
    await tester.pump(const Duration(milliseconds: 40));
    await gesture.up();
    await tester.pump();
    await tester.pumpAndSettle();

    expect(taps, hasLength(1));
    expect(taps.single, target);
  });

  testWidgets('a long press reports its own position and no tap', (
    tester,
  ) async {
    final taps = <Offset>[];
    final holds = <Offset>[];
    await _pumpCard(tester, onTap: taps.add, onLongPress: holds.add);

    final target =
        tester.getTopLeft(find.byType(MediaFileCard)) + const Offset(12, 12);
    final gesture = await tester.startGesture(target);
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump(const Duration(milliseconds: 400));
    await gesture.up();
    await tester.pumpAndSettle();

    expect(holds, hasLength(1));
    expect(holds.single, target);
    expect(taps, isEmpty);
  });

  testWidgets('a disabled card calls nobody back', (tester) async {
    final taps = <Offset>[];
    final holds = <Offset>[];
    await _pumpCard(
      tester,
      enabled: false,
      onTap: taps.add,
      onLongPress: holds.add,
    );

    await tester.tap(find.byType(MediaFileCard));
    await tester.longPress(find.byType(MediaFileCard));
    await tester.pumpAndSettle();

    expect(taps, isEmpty);
    expect(holds, isEmpty);
    // The name is the only place the file is identified, so it stays legible.
    expect(find.text('test-document.pdf'), findsOneWidget);
  });

  testWidgets('an unknown transfer amount never starts a ticker', (
    tester,
  ) async {
    await _pumpCard(tester, progress: -1);
    final bar = tester.widget<LinearProgressIndicator>(
      find.byType(LinearProgressIndicator),
    );

    // The harness pumps with `disableAnimations`, which is reduced motion.
    expect(bar.value, 0);
  });

  for (final direction in TextDirection.values) {
    testWidgets('at 200 percent text and ${direction.name} nothing overflows', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(412, 892);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await _pumpCard(
        tester,
        name: 'Synthetic notes for a very long document name — September.pdf',
        textScale: 2,
        direction: direction,
      );
      await tester.pump();

      expect(tester.takeException(), isNull);
      final size = tester.getSize(find.byType(MediaFileCard));
      expect(size.width, lessThanOrEqualTo(mediaFileCardMaximumWidth));
      expect(size.height, greaterThanOrEqualTo(44));
    });
  }

  for (final brightness in Brightness.values) {
    testWidgets('${brightness.name} media file card golden', (tester) async {
      prepareDesignGoldenViewport(tester, DesignGoldenFormFactor.mobile);
      await pumpDesignGolden(
        tester,
        brightness: brightness,
        formFactor: DesignGoldenFormFactor.mobile,
        home: Scaffold(
          body: Align(
            alignment: Alignment.topCenter,
            child: RepaintBoundary(
              key: const ValueKey('media-file-card-golden'),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  MediaFileCard(
                    name: 'test-document.pdf',
                    icon: iconForMediaFile(mimeType: 'application/pdf'),
                    sizeBytes: 2048,
                    onTap: (_) {},
                  ),
                  const SizedBox(height: 8),
                  MediaFileCard(
                    name: 'test-files.zip',
                    icon: iconForMediaFile(mimeType: 'application/zip'),
                    sizeBytes: 1536,
                    onTap: (_) {},
                  ),
                  const SizedBox(height: 8),
                  MediaFileCard(
                    name:
                        'Synthetic notes for a very long document name — '
                        'September.pdf',
                    icon: iconForMediaFile(fileName: 'September.pdf'),
                    sizeBytes: 5 * 1024 * 1024,
                    progress: 0.4,
                    onTap: (_) {},
                  ),
                  const SizedBox(height: 8),
                  MediaFileCard(
                    name: 'unavailable.bin',
                    icon: iconForMediaFile(fileName: 'unavailable.bin'),
                    sizeBytes: 900,
                    enabled: false,
                  ),
                ],
              ),
            ),
          ),
        ),
      );

      await expectLater(
        find.byKey(const ValueKey('media-file-card-golden')),
        matchesGoldenFile('goldens/media_file_card_${brightness.name}.png'),
      );
    });
  }
}
