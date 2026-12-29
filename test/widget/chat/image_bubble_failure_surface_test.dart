// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:file_picker/src/api/file_picker_types.dart';
import 'package:file_picker/src/platform/file_picker_platform_interface.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/features/chat/presentation/widgets/bubbles/image_bubble.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';

const _malformedDataUrl = 'data:image/png;base64,private-image-data!';

final class _ThrowingFilePicker extends FilePickerPlatform {
  @override
  Future<String?> saveFile({
    String? dialogTitle,
    String? fileName,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    List<int>? bytes,
    bool lockParentWindow = false,
  }) async {
    throw StateError('private image destination');
  }
}

final class _TestPathProvider extends Fake
    with MockPlatformInterfaceMixin
    implements PathProviderPlatform {
  _TestPathProvider(this.root);

  final String root;

  String _directory(String name) {
    final directory = Directory(p.join(root, name));
    directory.createSync(recursive: true);
    return directory.path;
  }

  @override
  Future<String?> getTemporaryPath() async => _directory('tmp');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempRoot;
  late FilePickerPlatform originalFilePicker;
  late PathProviderPlatform originalPathProvider;
  late List<String> logLines;

  setUp(() async {
    await initTestPreferences();
    tempRoot = Directory.systemTemp.createTempSync(
      'image_bubble_failure_surface_',
    );
    originalFilePicker = FilePickerPlatform.instance;
    originalPathProvider = PathProviderPlatform.instance;
    FilePickerPlatform.instance = _ThrowingFilePicker();
    PathProviderPlatform.instance = _TestPathProvider(tempRoot.path);
    AppDirectories.clearCache();
    PlatformUI.debugIsDesktopOverride = true;
    logLines = [];
    AppLogger.instance.installSessionSink(logLines.add);
  });

  tearDown(() {
    PlatformUI.debugIsDesktopOverride = null;
    AppDirectories.clearCache();
    FilePickerPlatform.instance = originalFilePicker;
    PathProviderPlatform.instance = originalPathProvider;
    AppLogger.instance.clearSessionSink();
    if (tempRoot.existsSync()) {
      tempRoot.deleteSync(recursive: true);
    }
  });

  testWidgets('generated image failures never render raw exception text', (
    tester,
  ) async {
    Widget subject(String imageUrl) {
      return createTestApp(
        overrides: const [],
        child: Scaffold(
          body: GeneratedImageBubble(
            message: buildTestMessage(
              role: MessageRole.assistant,
              content: imageUrl,
            ),
            imageUrl: imageUrl,
          ),
        ),
      );
    }

    Future<void> pumpSubject(String imageUrl) async {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      await tester.pumpWidget(subject(imageUrl));
    }

    await pumpSubject(
      'data:image/png;base64,${base64Encode(const [1, 2, 3, 4])}',
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    final l10n = AppLocalizations.of(
      tester.element(find.byType(GeneratedImageBubble)),
    )!;

    expect(find.text(l10n.failedToLoadImage), findsOneWidget);
    expect(find.textContaining('Exception'), findsNothing);
    expect(find.text('Failed to decode image'), findsNothing);
    expect(
      logLines.any(
        (line) => line.contains(
          'event=${LogEvents.chatGeneratedImageDecodeFailed.id}',
        ),
      ),
      isTrue,
    );

    await pumpSubject(_malformedDataUrl);
    await tester.tap(find.text(l10n.tapToView), buttons: kSecondaryMouseButton);
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.text(l10n.saveToDevice));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.text(l10n.failedToSave(l10n.unknownError)), findsOneWidget);
    expect(find.textContaining('FormatException'), findsNothing);
    expect(
      logLines.any(
        (line) =>
            line.contains('event=${LogEvents.chatGeneratedImageSaveFailed.id}'),
      ),
      isTrue,
    );

    await pumpSubject(_malformedDataUrl);
    await tester.tap(find.text(l10n.tapToView), buttons: kSecondaryMouseButton);
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.text(l10n.copyImage));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.text(l10n.failedToCopyImage), findsOneWidget);
    expect(find.textContaining('FormatException'), findsNothing);
    expect(
      logLines.any(
        (line) =>
            line.contains('event=${LogEvents.chatGeneratedImageCopyFailed.id}'),
      ),
      isTrue,
    );

    PlatformUI.debugIsDesktopOverride = false;
    await pumpSubject(_malformedDataUrl);
    await tester.tap(find.text(l10n.tapToView));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip(l10n.saveToDevice));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.text(l10n.failedToSave(l10n.unknownError)), findsOneWidget);
    expect(find.textContaining('FormatException'), findsNothing);
    expect(
      logLines.any(
        (line) =>
            line.contains('event=${LogEvents.chatImageViewerSaveFailed.id}'),
      ),
      isTrue,
    );

    await pumpSubject(_malformedDataUrl);
    await tester.tap(find.text(l10n.tapToView));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip(l10n.share));
    await tester.pump();
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 50)),
    );
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.text(l10n.failedToShare(l10n.unknownError)), findsOneWidget);
    expect(find.textContaining('FormatException'), findsNothing);
    expect(
      logLines.any(
        (line) =>
            line.contains('event=${LogEvents.chatImageViewerShareFailed.id}'),
      ),
      isTrue,
    );
  });
}
