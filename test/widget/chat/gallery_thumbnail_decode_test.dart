// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:unboundchat/core/config/app_icons.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/presentation/screens/image_gallery_screen.dart';

import '../../helpers/silent_error_log_capture.dart';
import '../../helpers/test_app.dart';

Future<void> _decodeGallery(WidgetTester tester) async {
  await tester.runAsync(() async {
    for (final element in find.byType(Image).evaluate().toList()) {
      await precacheImage((element.widget as Image).image, element);
    }
  });
  await tester.pumpAndSettle();
}

void main() {
  late Directory directory;
  late List<Attachment> attachments;
  late SilentErrorLogCapture logs;

  setUpAll(() {
    // Keep generated private-file fixtures inside this worktree.
    directory = Directory(
      'test/widget/chat',
    ).createTempSync('.gallery-decode-');
    attachments = [];
    for (final (index, size) in [
      (4000, 3000),
      (3000, 4000),
      (40, 30),
    ].indexed) {
      final bytes = img.encodeJpg(img.Image(width: size.$1, height: size.$2));
      final file = File('${directory.path}/$index.jpg')
        ..writeAsBytesSync(bytes);
      attachments.add(
        Attachment(
          id: index + 1,
          messageId: 1,
          filePath: file.absolute.path,
          fileName: 'private-canary-$index.jpg',
          type: AttachmentType.image,
          fileSize: bytes.length,
        ),
      );
    }
  });
  tearDownAll(() => directory.deleteSync(recursive: true));
  setUp(() async {
    await initTestPreferences();
    logs = SilentErrorLogCapture()..install();
  });
  tearDown(() {
    logs.clear();
    imageCache.clear();
    imageCache.clearLiveImages();
  });

  Widget gallery(List<Attachment> images) => createTestApp(
    overrides: [
      conversationImagesProvider(1).overrideWithValue(AsyncData(images)),
    ],
    child: const ImageGalleryScreen(conversationId: 1),
  );

  for (final (width, dpr) in [(320.0, 1.0), (1024.0, 3.0)]) {
    testWidgets('real JPEG thumbnails are tile-sized at $width / DPR $dpr', (
      tester,
    ) async {
      tester.view.devicePixelRatio = dpr;
      tester.view.physicalSize = Size(width * dpr, 800 * dpr);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      final originals = [
        for (final attachment in attachments)
          File(attachment.filePath).readAsBytesSync(),
      ];
      await tester.runAsync(() => tester.pumpWidget(gallery(attachments)));
      await _decodeGallery(tester);

      final thumbnails = find.byType(Image).evaluate().toList();
      expect(thumbnails, hasLength(3));
      for (var i = 0; i < thumbnails.length; i++) {
        final element = thumbnails[i];
        final decoded = tester
            .widget<RawImage>(
              find.descendant(
                of: find.byWidget(element.widget),
                matching: find.byType(RawImage),
              ),
            )
            .image!;
        final tile = tester.getSize(find.byWidget(element.widget));
        final maxWidth = (tile.width * dpr).ceil();
        final maxHeight = (tile.height * dpr).ceil();
        expect(
          decoded.width,
          lessThanOrEqualTo(maxWidth),
          reason: 'Thumbnail $i must not cache the full-resolution original',
        );
        expect(decoded.height, lessThanOrEqualTo(maxHeight));
        expect(
          decoded.width / decoded.height,
          closeTo(i == 1 ? 3 / 4 : 4 / 3, 0.02),
          reason: 'Decode must preserve aspect before BoxFit.cover crops',
        );
        if (i == 2) {
          expect((decoded.width, decoded.height), (40, 30));
        } else {
          expect(i == 0 ? decoded.width : decoded.height, maxWidth);
        }
      }

      // Opening a thumbnail must still resolve the original provider/size.
      await tester.runAsync(
        () => tester.tap(find.byWidget(thumbnails.first.widget)),
      );
      await tester.runAsync(() => tester.pump());
      await _decodeGallery(tester);
      final viewer = find.descendant(
        of: find.byType(FullScreenImageViewer),
        matching: find.byType(Image),
      );
      expect(tester.widget<Image>(viewer).image, isA<FileImage>());
      final original = tester
          .widget<RawImage>(
            find.descendant(of: viewer, matching: find.byType(RawImage)),
          )
          .image!;
      expect((original.width, original.height), (4000, 3000));
      for (var i = 0; i < attachments.length; i++) {
        expect(File(attachments[i].filePath).readAsBytesSync(), originals[i]);
      }
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets('changing DPR refreshes the thumbnail decode target', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(320, 800);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    await tester.runAsync(
      () => tester.pumpWidget(gallery([attachments.first])),
    );
    await _decodeGallery(tester);
    final first = tester.widget<RawImage>(find.byType(RawImage)).image!;
    final firstWidth = first.width;
    final tileWidth = tester.getSize(find.byType(Image)).width;
    expect(firstWidth, tileWidth.ceil());

    tester.view.devicePixelRatio = 3;
    tester.view.physicalSize = const Size(960, 2400);
    await tester.runAsync(() => tester.pump());
    await _decodeGallery(tester);
    final next = tester.widget<RawImage>(find.byType(RawImage)).image!;
    expect(tester.getSize(find.byType(Image)).width, tileWidth);
    expect(next.width, (tileWidth * 3).ceil());
    expect(next.width, greaterThan(firstWidth));
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('file decode failure retains the gallery diagnostic and surface', (
    tester,
  ) async {
    await tester.pumpWidget(
      gallery([
        attachments.first.copyWith(
          filePath: '${directory.path}/private-canary-missing.jpg',
        ),
      ]),
    );
    await tester.runAsync(() async {
      // Wait for the real file read to fail through the widget's errorBuilder.
      for (var i = 0; i < 100 && logs.lines.isEmpty; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
        await tester.pump();
      }
    });
    await tester.pumpAndSettle();
    logs.expectFailure(
      event: 'chat.image_render.degraded',
      source: 'image_gallery_thumbnail',
      code: 'image_render_failed',
    );
    expect(find.byIcon(AppIcons.brokenImage), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
