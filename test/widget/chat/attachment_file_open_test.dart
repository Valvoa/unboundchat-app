// SPDX-License-Identifier: MIT
import 'dart:io';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/presentation/widgets/attachments_grid.dart';
import 'package:unboundchat/features/chat/presentation/screens/image_gallery_screen.dart';
import 'package:unboundchat/features/workspace/data/file_preview_actions.dart';
import 'package:unboundchat/features/workspace/presentation/widgets/csv_table_view.dart';

import '../../helpers/test_app.dart';

void main() {
  setUp(() async => initTestPreferences());

  test(
    'local previews accept attachments beyond the workspace size limit',
    () async {
      final file = File('build/p161-files/large-attachment.bin');
      await file.parent.create(recursive: true);
      addTearDown(() async {
        if (await file.exists()) await file.delete();
      });
      final source = await file.open(mode: FileMode.write);
      const size = 26 * 1024 * 1024;
      await source.truncate(size);
      await source.close();
      final container = ProviderContainer();
      addTearDown(container.dispose);

      final bytes = await container
          .read(filePreviewActionsProvider)
          .readLocal(file.path);

      expect(bytes.length, size);
    },
  );

  testWidgets('tapping a CSV attachment opens its table', (tester) async {
    final file = File('build/p161-files/attachment.csv');
    await tester.runAsync(() async {
      await file.parent.create(recursive: true);
      await file.writeAsString('name,total\nLunch,12\n');
    });
    addTearDown(() async {
      if (await file.exists()) await file.delete();
    });
    final attachment = Attachment(
      id: 1,
      messageId: 1,
      filePath: file.absolute.path,
      fileName: 'attachment.csv',
      type: AttachmentType.document,
      fileSize: 20,
    );
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: Scaffold(
          body: AttachmentsGrid(attachments: [attachment], isUser: true),
        ),
      ),
    );
    await tester.runAsync(() async {
      await tester.tap(find.text('attachment.csv'));
      await tester.pump();
      await Future<void>.delayed(const Duration(milliseconds: 100));
    });
    await tester.pumpAndSettle();
    expect(find.byType(CsvTableView), findsOneWidget);
    expect(find.text('Lunch'), findsOneWidget);
  });
  testWidgets('a CSV attachment opens from keyboard focus', (tester) async {
    final file = File('build/p161-files/attachment.csv');
    await tester.runAsync(() async {
      await file.parent.create(recursive: true);
      await file.writeAsString('name,total\nLunch,12\n');
    });
    addTearDown(() async {
      if (await file.exists()) await file.delete();
    });
    final attachment = Attachment(
      id: 1,
      messageId: 1,
      filePath: file.absolute.path,
      fileName: 'attachment.csv',
      type: AttachmentType.document,
      fileSize: 20,
    );
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: Scaffold(
          body: AttachmentsGrid(attachments: [attachment], isUser: true),
        ),
      ),
    );
    await tester.runAsync(() async {
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      await Future<void>.delayed(const Duration(milliseconds: 100));
    });
    await tester.pumpAndSettle();
    expect(find.byType(CsvTableView), findsOneWidget);
    expect(find.text('Lunch'), findsOneWidget);
  });
  testWidgets('the local image viewer offers both Save and Share', (
    tester,
  ) async {
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: const FullScreenImageViewer(
          imagePath: 'build/p161-files/missing.png',
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byTooltip('Save to device'), findsOneWidget);
    expect(find.byTooltip('Share'), findsOneWidget);
  });

  testWidgets('gallery images offer Save and Share after opening', (
    tester,
  ) async {
    const image = Attachment(
      id: 2,
      messageId: 1,
      filePath: 'build/p161-files/missing.png',
      fileName: 'photo.png',
      type: AttachmentType.image,
      fileSize: 10,
    );
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          conversationImagesProvider(
            1,
          ).overrideWithValue(const AsyncData([image])),
        ],
        child: const ImageGalleryScreen(conversationId: 1),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('photo.png'));
    await tester.pumpAndSettle();
    expect(find.byTooltip('Save to device'), findsOneWidget);
    expect(find.byTooltip('Share'), findsOneWidget);
  });

  testWidgets('an unsupported attachment opens with Share available', (
    tester,
  ) async {
    final file = File('build/p161-files/attachment.bin');
    await tester.runAsync(() async {
      await file.parent.create(recursive: true);
      await file.writeAsBytes([0, 1, 2]);
    });
    addTearDown(() async {
      if (await file.exists()) await file.delete();
    });
    final attachment = Attachment(
      id: 3,
      messageId: 1,
      filePath: file.absolute.path,
      fileName: 'attachment.bin',
      type: AttachmentType.document,
      fileSize: 3,
    );
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: Scaffold(
          body: AttachmentsGrid(attachments: [attachment], isUser: true),
        ),
      ),
    );
    await tester.runAsync(() async {
      await tester.tap(find.text('attachment.bin'));
      await tester.pump();
      await Future<void>.delayed(const Duration(milliseconds: 100));
    });
    await tester.pumpAndSettle();
    expect(find.byTooltip('Share'), findsOneWidget);
    expect(find.byTooltip('Save to device'), findsOneWidget);
  });
  testWidgets('an image attachment with a generic type opens as an image', (
    tester,
  ) async {
    final file = File('build/p161-files/attachment.png');
    await tester.runAsync(() async {
      await file.parent.create(recursive: true);
      await file.writeAsBytes(
        base64Decode(
          'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4'
          'nGNgYGD4DwABBAEAX+XDSwAAAABJRU5ErkJggg==',
        ),
      );
    });
    addTearDown(() async {
      if (await file.exists()) await file.delete();
    });
    final attachment = Attachment(
      id: 4,
      messageId: 1,
      filePath: file.absolute.path,
      fileName: 'attachment.png',
      type: AttachmentType.image,
      fileSize: 70,
      mimeType: 'application/octet-stream',
    );
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: Scaffold(
          body: AttachmentsGrid(attachments: [attachment], isUser: true),
        ),
      ),
    );
    await tester.runAsync(() async {
      for (var attempt = 0; attempt < 150; attempt++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
        await tester.pump();
        if (find.byType(CircularProgressIndicator).evaluate().isEmpty) break;
      }
      await tester.tap(find.byType(Image).first);
      await tester.pump();
      await Future<void>.delayed(const Duration(milliseconds: 100));
    });
    await tester.pumpAndSettle();
    expect(find.byType(InteractiveViewer), findsOneWidget);
    expect(find.byTooltip('Save to device'), findsOneWidget);
    expect(find.byTooltip('Share'), findsOneWidget);
  });
}
