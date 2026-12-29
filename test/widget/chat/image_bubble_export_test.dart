// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/features/chat/data/providers/chat_image_loader.dart';
import 'package:unboundchat/features/chat/data/providers/chat_utility_providers.dart';
import 'package:unboundchat/features/chat/presentation/widgets/bubbles/image_bubble.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';

final _png = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJ'
  'AAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==',
);

final _images = <String, Uint8List>{
  'image/png': _png,
  'image/jpeg': Uint8List.fromList(
    img.encodeJpg(img.Image(width: 1, height: 1)),
  ),
  'image/gif': Uint8List.fromList(
    img.encodeGif(img.Image(width: 1, height: 1)),
  ),
  'image/webp': base64Decode(
    'UklGRiIAAABXRUJQVlA4IBYAAAAwAQCdASoBAAEADsD+JaQAA3AAAAAA',
  ),
};

class _Loader implements ChatImageLoader {
  _Loader(this.mime);
  final String mime;
  @override
  Future<ChatImageData> load(
    String source, {
    Uint8List? cachedBytes,
    ChatImageLoadCancellation? cancellation,
  }) async => ChatImageData(bytes: _images[mime]!, mimeType: mime);
}

class _Saver extends Fake implements ChatFileSaveController {
  String? name;
  Uint8List? bytes;
  @override
  Future<String> saveImageBytes(
    Uint8List bytes, {
    required String fileName,
  }) async {
    name = fileName;
    this.bytes = bytes;
    return fileName;
  }
}

class _Paths extends Fake
    with MockPlatformInterfaceMixin
    implements PathProviderPlatform {
  _Paths(this.root);
  final String root;
  @override
  Future<String?> getTemporaryPath() async => root;
}

void main() {
  const channel = MethodChannel('dev.fluttercommunity.plus/share');
  late PathProviderPlatform originalPaths;
  late Directory root;
  late _Saver saver;
  late List<Map<dynamic, dynamic>> shares;
  late List<Uint8List> sharedBytes;

  setUp(() async {
    await initTestPreferences();
    root = Directory('build/lane-chat5/export-fixture');
    root.createSync(recursive: true);
    originalPaths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _Paths(root.absolute.path);
    AppDirectories.clearCache();
    saver = _Saver();
    shares = [];
    sharedBytes = [];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          final share = call.arguments as Map;
          shares.add(share);
          sharedBytes.add(
            File((share['paths'] as List).single as String).readAsBytesSync(),
          );
          return 'fixture';
        });
  });
  tearDown(() {
    PathProviderPlatform.instance = originalPaths;
    AppDirectories.clearCache();
    PlatformUI.debugIsDesktopOverride = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
    root.deleteSync(recursive: true);
  });

  Widget subject(String mime) => createTestApp(
    overrides: [
      chatImageLoaderProvider.overrideWithValue(_Loader(mime)),
      chatFileSaveControllerProvider.overrideWithValue(saver),
    ],
    child: Scaffold(
      body: GeneratedImageBubble(
        message: buildTestMessage(role: MessageRole.assistant, content: ''),
        imageUrl: 'data:$mime;base64,fixture',
      ),
    ),
  );

  for (final (mime, extension) in [
    ('image/jpeg', 'jpg'),
    ('image/webp', 'webp'),
    ('image/gif', 'gif'),
    ('image/png', 'png'),
  ]) {
    testWidgets('exports preserve $mime payload and extension', (tester) async {
      PlatformUI.debugIsDesktopOverride = true;
      await tester.pumpWidget(subject(mime));
      await tester.pumpAndSettle();
      await tester.tap(
        find.text('Tap to view'),
        buttons: kSecondaryMouseButton,
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Save to device'));
      await tester.pumpAndSettle();
      expect(saver.name, endsWith('.$extension'));
      expect(saver.bytes, _images[mime]);

      await tester.tap(find.text('Tap to view'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Save to device'));
      await tester.pumpAndSettle();
      expect(saver.name, endsWith('.$extension'));
      expect(saver.bytes, _images[mime]);
      await tester.tap(find.byTooltip('Share'));
      await tester.pump();
      for (var i = 0; i < 100; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)),
        );
        await tester.pump();
        if (shares.isNotEmpty &&
            find.byType(CircularProgressIndicator).evaluate().isEmpty) {
          break;
        }
      }
      await tester.pumpAndSettle();
      expect(shares, hasLength(1));
      final share = shares.single;
      expect((share['paths'] as List).single, endsWith('.$extension'));
      expect(share['mimeTypes'], [mime]);
      expect(sharedBytes.single, _images[mime]);
      await tester.pumpWidget(const SizedBox());
    });
  }

  for (final outcome in ['success', 'dismissed', 'failed', 'cleanup_failed']) {
    testWidgets('share copy lifecycle handles $outcome after viewer closes', (
      tester,
    ) async {
      final completion = Completer<String>();
      final logLines = <String>[];
      AppLogger.instance.installSessionSink(logLines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            shares.add(call.arguments as Map);
            return completion.future;
          });
      await tester.pumpWidget(subject('image/png'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Tap to view'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Share'));
      for (var i = 0; i < 100 && shares.isEmpty; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)),
        );
        await tester.pump();
      }
      expect(shares, hasLength(1));
      final exported = File((shares.single['paths'] as List).single as String);
      expect(exported.readAsBytesSync(), _png);
      // Disposing the viewer must not retire a file still used by the handoff.
      await tester.pumpWidget(const SizedBox());
      expect(exported.existsSync(), isTrue);
      if (outcome == 'cleanup_failed') {
        exported.deleteSync();
        Directory(exported.path).createSync();
      }
      if (outcome == 'failed') {
        completion.completeError(PlatformException(code: 'share_failed'));
      } else {
        completion.complete(outcome == 'dismissed' ? '' : 'fixture');
      }
      final expectsFailureLog =
          outcome == 'failed' || outcome == 'cleanup_failed';
      for (var i = 0; i < 100; i++) {
        if (!exported.existsSync() &&
            (!expectsFailureLog ||
                logLines.any(
                  (line) => line.contains(
                    'event=${LogEvents.chatImageViewerShareFailed.id}',
                  ),
                ))) {
          break;
        }
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)),
        );
        await tester.pump();
      }
      expect(exported.existsSync(), isFalse);
      if (outcome == 'failed' || outcome == 'cleanup_failed') {
        expect(
          logLines.any(
            (line) => line.contains(
              'event=${LogEvents.chatImageViewerShareFailed.id}',
            ),
          ),
          isTrue,
        );
      }
    });
  }

  testWidgets('image share anchors the popover to the share control', (
    tester,
  ) async {
    await tester.pumpWidget(subject('image/png'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Tap to view'));
    await tester.pumpAndSettle();
    final control = tester.getRect(
      find.ancestor(
        of: find.byTooltip('Share'),
        matching: find.byType(IconButton),
      ),
    );
    await tester.tap(find.byTooltip('Share'));
    await tester.pump();
    for (var i = 0; i < 100; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 5)),
      );
      await tester.pump();
      if (shares.isNotEmpty &&
          find.byType(CircularProgressIndicator).evaluate().isEmpty) {
        break;
      }
    }
    await tester.pumpAndSettle();
    final share = shares.single;
    expect(share['originX'], control.left);
    expect(share['originY'], control.top);
    expect(share['originWidth'], control.width);
    expect(share['originHeight'], control.height);
    await tester.pumpWidget(const SizedBox());
  });
}
