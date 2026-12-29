// SPDX-License-Identifier: MIT
import 'dart:io';
import 'package:file_picker/src/api/file_picker_types.dart';
import 'package:file_picker/src/platform/file_picker_platform_interface.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/presentation/widgets/attachments_grid.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';

import '../../helpers/test_app.dart';

const _saveExceptionText = 'private attachment save path';
const _shareExceptionText = 'private attachment share path';

final class _ThrowingFilePicker extends FilePickerPlatform {
  @override
  Future<String?> saveFile({
    String? dialogTitle,
    String? fileName,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Uint8List? bytes,
    bool lockParentWindow = false,
  }) async {
    throw StateError(_saveExceptionText);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const shareChannel = MethodChannel('dev.fluttercommunity.plus/share');
  late FilePickerPlatform originalFilePicker;
  late List<String> logLines;

  setUp(() async {
    await initTestPreferences();
    originalFilePicker = FilePickerPlatform.instance;
    FilePickerPlatform.instance = _ThrowingFilePicker();
    logLines = [];
    AppLogger.instance.installSessionSink(logLines.add);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(shareChannel, (call) async {
          if (call.method == 'share') {
            throw PlatformException(
              code: 'share_failed',
              message: _shareExceptionText,
            );
          }
          return null;
        });
  });

  tearDown(() {
    FilePickerPlatform.instance = originalFilePicker;
    AppLogger.instance.clearSessionSink();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(shareChannel, null);
  });

  testWidgets('attachment share provides an origin at the initiating control', (
    tester,
  ) async {
    Map<dynamic, dynamic>? share;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(shareChannel, (call) async {
          share = call.arguments as Map;
          return 'fixture';
        });
    const attachment = Attachment(
      id: 9,
      messageId: 1,
      filePath: '/fixture/attachment.pdf',
      fileName: 'attachment.pdf',
      type: AttachmentType.document,
      fileSize: 42,
    );
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: const Scaffold(
          body: AttachmentsGrid(attachments: [attachment], isUser: false),
        ),
      ),
    );
    final l10n = AppLocalizations.of(
      tester.element(find.byType(AttachmentsGrid)),
    )!;
    final position = tester.getCenter(find.text(attachment.fileName));
    await tester.longPressAt(position);
    await tester.pumpAndSettle();
    final control = tester.getRect(
      find.ancestor(of: find.text(l10n.share), matching: find.byType(Row)),
    );
    await tester.tap(find.text(l10n.share));
    await tester.pumpAndSettle();
    expect(share, isNotNull);
    expect(share!['originWidth'], greaterThan(0));
    expect(share!['originHeight'], greaterThan(0));
    final origin = Rect.fromLTWH(
      share!['originX'] as double,
      share!['originY'] as double,
      share!['originWidth'] as double,
      share!['originHeight'] as double,
    );
    expect(origin, control);
  });

  testWidgets(
    'attachment save and share failures show localized copy without exceptions',
    (tester) async {
      final file = File('build/p161-files/failure-attachment.pdf');
      await tester.runAsync(() async {
        await file.parent.create(recursive: true);
        await file.writeAsString('fixture');
      });
      addTearDown(() async {
        if (await file.exists()) await file.delete();
      });
      final attachment = Attachment(
        id: 1,
        messageId: 1,
        filePath: file.absolute.path,
        fileName: 'attachment.pdf',
        type: AttachmentType.document,
        fileSize: 42,
      );

      Widget subject() {
        return createTestApp(
          overrides: const [],
          child: Scaffold(
            body: AttachmentsGrid(attachments: [attachment], isUser: false),
          ),
        );
      }

      await tester.pumpWidget(subject());
      final l10n = AppLocalizations.of(
        tester.element(find.byType(AttachmentsGrid)),
      )!;

      await tester.longPress(find.text(attachment.fileName));
      await tester.pump(const Duration(milliseconds: 300));
      await tester.runAsync(() async {
        await tester.tap(find.text(l10n.saveToDevice));
        await Future<void>.delayed(const Duration(milliseconds: 100));
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      for (var attempt = 0; attempt < 100; attempt++) {
        if (find.text(l10n.fileSaveUnconfirmed).evaluate().isNotEmpty) break;
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump();
      }
      expect(find.text(l10n.fileSaveUnconfirmed), findsOneWidget);
      expect(find.textContaining(_saveExceptionText), findsNothing);
      expect(
        logLines.any(
          (line) =>
              line.contains('event=${LogEvents.chatAttachmentSaveFailed.id}'),
        ),
        isTrue,
      );

      ScaffoldMessenger.of(
        tester.element(find.byType(Scaffold)),
      ).clearMaterialBanners();
      await tester.pump();
      await tester.longPress(find.text(attachment.fileName));
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.text(l10n.share));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      expect(find.text(l10n.failedToShare(l10n.unknownError)), findsOneWidget);
      expect(find.textContaining(_shareExceptionText), findsNothing);
      expect(
        logLines.any(
          (line) =>
              line.contains('event=${LogEvents.chatAttachmentShareFailed.id}'),
        ),
        isTrue,
      );
    },
  );
}
