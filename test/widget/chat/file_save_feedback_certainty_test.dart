// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:unboundchat/core/config/interaction_budgets.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/features/chat/presentation/screens/image_gallery_screen.dart';
import 'package:unboundchat/features/chat/presentation/widgets/bubbles/image_bubble.dart';
import 'package:unboundchat/features/chat/presentation/widgets/diagram_block.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/file/image_saver_service.dart';

import 'package:unboundchat/features/chat/data/providers/chat_image_loader.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';

const _onePixelPng =
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4'
    'nGNgYGD4DwABBAEAX+XDSwAAAABJRU5ErkJggg==';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempRoot;
  late PathProviderPlatform originalPathProvider;

  setUp(() async {
    await initTestPreferences();
    tempRoot = Directory.systemTemp.createTempSync(
      'file_save_feedback_certainty_',
    );
    originalPathProvider = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _TestPathProvider(tempRoot.path);
    AppDirectories.clearCache();
    PlatformUI.debugIsDesktopOverride = false;
  });

  tearDown(() {
    PlatformUI.debugIsDesktopOverride = null;
    AppDirectories.clearCache();
    PathProviderPlatform.instance = originalPathProvider;
    if (tempRoot.existsSync()) {
      tempRoot.deleteSync(recursive: true);
    }
  });

  testWidgets('image bubble save copy distinguishes unknown and confirmed', (
    tester,
  ) async {
    Future<AppLocalizations> pumpBubble(FileSaveFailureType type) async {
      final error = FileSaveException('save failed', type: type);
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            fileSaverServiceProvider.overrideWithValue(
              _ThrowingFileSaver(error),
            ),
            chatImageLoaderProvider.overrideWithValue(_FixtureImageLoader()),
          ],
          child: Scaffold(
            body: GeneratedImageBubble(
              message: buildTestMessage(
                role: MessageRole.assistant,
                content: 'data:image/png;base64,$_onePixelPng',
              ),
              imageUrl: 'data:image/png;base64,$_onePixelPng',
            ),
          ),
        ),
      );
      await tester.pump();
      final l10n = AppLocalizations.of(
        tester.element(find.byType(GeneratedImageBubble)),
      )!;
      await tester.tap(find.text(l10n.tapToView));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip(l10n.saveToDevice));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      return l10n;
    }

    var l10n = await pumpBubble(FileSaveFailureType.galleryOutcomeUnknown);
    _expectWarning(tester, l10n.fileSaveUnconfirmed);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();

    l10n = await pumpBubble(FileSaveFailureType.permissionDenied);
    _expectError(tester, l10n.failedToSave(l10n.unknownError));
  });

  testWidgets(
    'save dialog cancellation is quiet and is not logged as failure',
    (tester) async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            fileSaverServiceProvider.overrideWithValue(
              _ThrowingFileSaver(const DownloadCancelled()),
            ),
          ],
          child: const FullScreenImageViewer(
            imagePath: '/private-test-image.png',
          ),
        ),
      );
      await tester.pump();
      final l10n = AppLocalizations.of(
        tester.element(find.byType(FullScreenImageViewer)),
      )!;
      await tester.tap(find.byTooltip(l10n.saveToDevice));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byType(SnackBar), findsNothing);
      expect(find.byType(MaterialBanner), findsNothing);
      expect(logs.join(), isNot(contains('event=chat.attachment_save.failed')));
    },
  );

  testWidgets('gallery save copy distinguishes unknown and confirmed', (
    tester,
  ) async {
    Future<AppLocalizations> pumpViewer(FileSaveFailureType type) async {
      final error = FileSaveException('save failed', type: type);
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            fileSaverServiceProvider.overrideWithValue(
              _ThrowingFileSaver(error),
            ),
          ],
          child: const FullScreenImageViewer(
            imagePath: '/tmp/private-gallery-image.png',
          ),
        ),
      );
      await tester.pump();
      final l10n = AppLocalizations.of(
        tester.element(find.byType(FullScreenImageViewer)),
      )!;
      await tester.tap(find.byTooltip(l10n.saveToDevice));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      return l10n;
    }

    var l10n = await pumpViewer(FileSaveFailureType.destinationOutcomeUnknown);
    _expectWarning(tester, l10n.fileSaveUnconfirmed);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();

    l10n = await pumpViewer(FileSaveFailureType.sourceUnavailable);
    _expectError(tester, l10n.failedToSave(l10n.unknownError));
  });

  testWidgets(
    'diagram export distinguishes typed unknown, confirmed, and timeout',
    (tester) async {
      Future<AppLocalizations> pumpDiagram({
        Object? error,
        bool neverComplete = false,
      }) async {
        final saver = _ThrowingFileSaver(error, neverComplete: neverComplete);
        await tester.pumpWidget(
          createTestApp(
            overrides: [fileSaverServiceProvider.overrideWithValue(saver)],
            child: Builder(
              builder: (context) => Scaffold(
                body: DiagramBlockWidget(
                  code:
                      '<svg xmlns="http://www.w3.org/2000/svg" '
                      'width="10" height="10"></svg>',
                  type: DiagramType.svg,
                  colorScheme: Theme.of(context).colorScheme,
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        final l10n = AppLocalizations.of(
          tester.element(find.byType(DiagramBlockWidget)),
        )!;
        await tester.tap(find.byTooltip(l10n.diagramExport));
        await tester.pump();
        for (var attempt = 0; attempt < 100; attempt++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 10)),
          );
          await tester.pump();
          if (saver.invoked.isCompleted) break;
        }
        expect(saver.invoked.isCompleted, isTrue);
        return l10n;
      }

      var l10n = await pumpDiagram(
        error: FileSaveException(
          'save failed',
          type: FileSaveFailureType.stagingOutcomeUnknown,
        ),
      );
      await tester.pump(const Duration(milliseconds: 300));
      _expectWarning(tester, l10n.fileSaveUnconfirmed);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();

      l10n = await pumpDiagram(
        error: FileSaveException(
          'save failed',
          type: FileSaveFailureType.permissionDenied,
        ),
      );
      await tester.pump(const Duration(milliseconds: 300));
      _expectError(tester, l10n.diagramError);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();

      l10n = await pumpDiagram(error: TimeoutException('write timed out'));
      await tester.pump(
        InteractionBudgets.network + const Duration(milliseconds: 1),
      );
      await tester.pump(const Duration(milliseconds: 300));
      _expectWarning(tester, l10n.fileSaveUnconfirmed);
    },
  );
}

void _expectWarning(WidgetTester tester, String message) {
  expect(find.text(message), findsOneWidget);
  expect(find.byType(SnackBar), findsOneWidget);
  expect(find.byType(MaterialBanner), findsNothing);
}

void _expectError(WidgetTester tester, String message) {
  expect(find.text(message), findsOneWidget);
  expect(find.byType(MaterialBanner), findsOneWidget);
  expect(find.byType(SnackBar), findsNothing);
}

final class _ThrowingFileSaver extends FileSaverService {
  _ThrowingFileSaver(this.error, {this.neverComplete = false})
    : super(useGallery: false);

  final Object? error;
  final bool neverComplete;
  final Completer<void> invoked = Completer<void>();

  Future<String> _fail() {
    if (!invoked.isCompleted) invoked.complete();
    if (neverComplete) return Completer<String>().future;
    return Future<String>.error(error!);
  }

  @override
  Future<String> saveFile(
    String sourcePath, {
    String? customName,
    bool Function()? isCurrent,
    bool promptIfUnconfigured = false,
  }) => _fail();

  @override
  Future<String> saveImage(String sourcePath, {String? customName}) => _fail();

  @override
  Future<String> saveImageBytes(Uint8List bytes, {required String fileName}) =>
      _fail();
}

final class _TestPathProvider extends Fake
    with MockPlatformInterfaceMixin
    implements PathProviderPlatform {
  _TestPathProvider(this.root);

  final String root;

  @override
  Future<String?> getTemporaryPath() async {
    final directory = Directory(p.join(root, 'tmp'));
    directory.createSync(recursive: true);
    return directory.path;
  }
}

class _FixtureImageLoader implements ChatImageLoader {
  @override
  Future<ChatImageData> load(
    String source, {
    Uint8List? cachedBytes,
    ChatImageLoadCancellation? cancellation,
  }) async => ChatImageData(
    bytes: cachedBytes ?? base64Decode(_onePixelPng),
    mimeType: 'image/png',
  );
}
