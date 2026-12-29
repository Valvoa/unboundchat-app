// SPDX-License-Identifier: MIT
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/config/spacing.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/presentation/widgets/attachments_grid.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_image_preview.dart';

import '../../helpers/test_app.dart';

Future<Uint8List> previewPng(int width, int height) async {
  final recorder = ui.PictureRecorder();
  Canvas(recorder).drawColor(Colors.blue, BlendMode.src);
  final picture = recorder.endRecording();
  final image = await picture.toImage(width, height);
  final bytes = (await image.toByteData(format: ui.ImageByteFormat.png))!;
  image.dispose();
  picture.dispose();
  return bytes.buffer.asUint8List();
}

Future<void> settlePreview(WidgetTester tester) async {
  await tester.runAsync(
    () => Future<void>.delayed(const Duration(milliseconds: 100)),
  );
  await tester.pumpAndSettle();
}

void main() {
  setUp(() async => initTestPreferences());

  for (final sample in <(int, int, double, Size, BoxFit)>[
    (1600, 900, 400, const Size(280, 157.5), BoxFit.contain),
    (900, 1600, 400, const Size(180, 320), BoxFit.contain),
    (3000, 500, 400, const Size(280, 120), BoxFit.cover),
    (40, 40, 400, const Size(96, 96), BoxFit.contain),
    (160, 120, 400, const Size(160, 120), BoxFit.contain),
    (500, 3000, 400, const Size(320 * 9 / 21, 320), BoxFit.cover),
    (1600, 900, 200, const Size(200, 112.5), BoxFit.contain),
  ]) {
    testWidgets('natural preview ${sample.$1}x${sample.$2} in ${sample.$3}', (
      tester,
    ) async {
      final bytes = (await tester.runAsync(
        () => previewPng(sample.$1, sample.$2),
      ))!;
      await tester.pumpWidget(
        MaterialApp(
          home: Center(
            child: SizedBox(
              width: sample.$3,
              child: ChatImagePreview(
                provider: MemoryImage(bytes),
                cacheKey: sample,
                placeholder: const SizedBox(width: 280, height: 210),
                errorBuilder: (_, error, _) => Text('$error'),
              ),
            ),
          ),
        ),
      );
      await settlePreview(tester);
      final size = tester.getSize(find.byType(Image));
      expect(size.width, closeTo(sample.$4.width, 1));
      expect(size.height, closeTo(sample.$4.height, 1));
      expect(tester.widget<Image>(find.byType(Image)).fit, sample.$5);
    });
  }

  testWidgets('decode errors keep the caller surface and shared radius', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Center(
          child: ChatImagePreview(
            provider: MemoryImage(Uint8List.fromList([0])),
            cacheKey: 'broken',
            placeholder: const SizedBox(),
            errorBuilder: (_, _, _) => const Text('caller error'),
          ),
        ),
      ),
    );
    await settlePreview(tester);
    expect(find.text('caller error'), findsOneWidget);
    final clip = find.ancestor(
      of: find.text('caller error'),
      matching: find.byType(ClipRRect),
    );
    expect(tester.widget<ClipRRect>(clip).borderRadius, AppRadius.rM);
    expect(tester.takeException(), isNull);
  });

  testWidgets('decode preserves aspect with fit policy', (tester) async {
    final bytes = (await tester.runAsync(() => previewPng(1600, 900)))!;
    await tester.pumpWidget(
      MaterialApp(
        home: Center(
          child: ChatImagePreview(
            provider: MemoryImage(bytes),
            cacheKey: 'decode',
            placeholder: const SizedBox(),
            errorBuilder: (_, error, _) => Text('$error'),
          ),
        ),
      ),
    );
    await settlePreview(tester);
    final provider =
        tester.widget<Image>(find.byType(Image)).image as ResizeImage;
    expect(provider.policy, ResizeImagePolicy.fit);
    expect(provider.allowUpscaling, isFalse);
  });

  testWidgets('remount uses cached dimensions before the new frame', (
    tester,
  ) async {
    final bytes = (await tester.runAsync(() => previewPng(1600, 900)))!;
    Widget subject() => MaterialApp(
      home: Center(
        child: ChatImagePreview(
          provider: MemoryImage(Uint8List.fromList(bytes)),
          cacheKey: 'remount',
          placeholder: const SizedBox(
            key: ValueKey('loading'),
            width: 280,
            height: 210,
          ),
          errorBuilder: (_, error, _) => Text('$error'),
        ),
      ),
    );
    await tester.pumpWidget(subject());
    await settlePreview(tester);
    final size = tester.getSize(find.byType(Image));
    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(subject());
    expect(tester.getSize(find.byType(Image)), size);
    expect(find.byKey(const ValueKey('loading')), findsNothing);
    await settlePreview(tester);
  });

  testWidgets(
    'ordinary single image keeps shape and multiple images stay square',
    (tester) async {
      final bytes = (await tester.runAsync(() => previewPng(1600, 900)))!;
      final file = File('test/widget/chat/.preview-test.png');
      await tester.runAsync(() => file.writeAsBytes(bytes));
      addTearDown(() async {
        if (await file.exists()) await file.delete();
      });
      final attachment = Attachment(
        id: 1,
        messageId: 1,
        filePath: file.absolute.path,
        fileName: 'image.png',
        type: AttachmentType.image,
        fileSize: bytes.length,
      );
      var taps = 0;
      Widget subject(int count) => createTestApp(
        overrides: const [],
        child: Scaffold(
          body: AttachmentsGrid(
            attachments: List.filled(count, attachment),
            isUser: false,
            onTapImage: (_) => taps++,
          ),
        ),
      );
      await tester.runAsync(() async {
        await tester.pumpWidget(subject(1));
        await Future<void>.delayed(const Duration(milliseconds: 100));
      });
      await settlePreview(tester);
      final size = tester.getSize(find.byType(Image));
      expect(size.width, 280);
      expect(size.height, closeTo(157.5, 1));
      await tester.tap(find.byType(Image));
      expect(taps, 1);
      await tester.runAsync(() async {
        await tester.pumpWidget(subject(2));
        await Future<void>.delayed(const Duration(milliseconds: 100));
      });
      await settlePreview(tester);
      expect(find.byType(ChatImagePreview), findsNothing);
      for (final element in find.byType(Image).evaluate()) {
        expect(
          tester.getSize(find.byWidget(element.widget)),
          const Size(100, 100),
        );
      }
    },
  );
}
