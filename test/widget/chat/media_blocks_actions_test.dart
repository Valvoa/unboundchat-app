// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/data/providers/chat_image_loader.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block_parser.dart';
import 'package:unboundchat/features/chat/presentation/widgets/ui_blocks/ui_block_view.dart';
import 'package:unboundchat/features/workspace/data/file_preview_actions.dart';
import 'package:unboundchat/shared/widgets/full_screen_image_view.dart';

import '../../fixtures/media_blocks.dart';
import '../../fixtures/media_image_loader.dart';
import '../../helpers/test_app.dart';

class _PreviewActions extends FilePreviewActions {
  _PreviewActions(super.ref);
  final saves = <String>[];
  final shares = <String>[];
  @override
  Future<String?> save({
    required Uint8List bytes,
    required String name,
    required String? mimeType,
    required String dialogTitle,
  }) async {
    expect(bytes, mediaPng);
    expect(mimeType, 'image/png');
    saves.add(name);
    return 'saved';
  }

  @override
  Future<void> share({
    required Uint8List bytes,
    required String name,
    required String? mimeType,
    required Rect origin,
  }) async {
    expect(bytes, mediaPng);
    expect(mimeType, 'image/png');
    expect(origin.width, greaterThan(0));
    shares.add(name);
  }
}

void main() {
  setUpAll(initTestPreferences);
  testWidgets(
    'gallery Save and Share use attachment actions and reuse loaded bytes',
    (tester) async {
      final loader = MediaTestLoader();
      late _PreviewActions actions;
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            chatImageLoaderProvider.overrideWithValue(loader),
            filePreviewActionsProvider.overrideWith(
              (ref) => actions = _PreviewActions(ref),
            ),
          ],
          child: Scaffold(
            body: UiBlockView(
              block: parseUiBlock(
                jsonEncode({'type': 'gallery', ...mediaExamples['gallery']!}),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.byKey(const ValueKey('gallery-0')));
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(
          const ValueKey(
            'assistant-remote-image-load:https://example.org/coast.png',
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('full-screen-image-save')));
      await tester.pumpAndSettle();
      expect(actions.saves, ['image.png']);
      expect(find.byType(FullScreenImageView), findsNothing);
      // Save returns to the full list, with the decoded image still cached.
      expect(find.text('1 / 2'), findsOneWidget);
      await tester.tap(
        find.descendant(of: find.byType(Dialog), matching: find.byType(Image)),
      );
      await tester.pumpAndSettle();
      expect(find.byType(FullScreenImageView), findsOneWidget);
      expect(loader.calls, hasLength(1));
      await tester.tap(find.byKey(const ValueKey('full-screen-image-share')));
      await tester.pumpAndSettle();
      expect(actions.shares, ['image.png']);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'cached gallery keeps all five photos reachable from every tile',
    (tester) async {
      final loader = MediaTestLoader();
      await tester.pumpWidget(
        createTestApp(
          overrides: [chatImageLoaderProvider.overrideWithValue(loader)],
          child: Scaffold(
            body: UiBlockView(
              block: parseUiBlock(
                jsonEncode({
                  'type': 'gallery',
                  'images': List.generate(
                    5,
                    (i) => {
                      'url': 'https://example.org/$i.png',
                      'caption': 'Photo ${i + 1}',
                    },
                  ),
                }),
              ),
            ),
          ),
        ),
      );
      Future<void> closeViewer() async {
        Navigator.of(tester.element(find.byType(FullScreenImageView))).pop();
        await tester.pumpAndSettle();
      }

      Future<void> closePicker() async {
        if (find.byType(Dialog).evaluate().isNotEmpty) {
          await tester.tap(find.text('Close'));
          await tester.pumpAndSettle();
        }
      }

      // Load all three tile images before testing the cached branch.
      for (var i = 0; i < 3; i++) {
        await tester.tap(find.byKey(ValueKey('gallery-$i')));
        await tester.pumpAndSettle();
        if (i == 2 && find.text('4 / 5').evaluate().isNotEmpty) {
          await tester.tap(find.byKey(const ValueKey('gallery-previous')));
          await tester.pumpAndSettle();
        }
        await tester.tap(
          find.byKey(
            ValueKey('assistant-remote-image-load:https://example.org/$i.png'),
          ),
        );
        await tester.pumpAndSettle();
        await closeViewer();
        await closePicker();
      }
      expect(loader.calls, hasLength(3));
      await tester.tap(find.text('+2'));
      await tester.pumpAndSettle();
      expect(find.text('4 / 5'), findsOneWidget);
      await tester.tap(
        find.byKey(
          const ValueKey(
            'assistant-remote-image-load:https://example.org/3.png',
          ),
        ),
      );
      await tester.pumpAndSettle();
      await closeViewer();
      expect(find.text('4 / 5'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('gallery-next')));
      await tester.pumpAndSettle();
      expect(find.text('5 / 5'), findsOneWidget);
      loader.fail = true;
      final last = find.byKey(
        const ValueKey('assistant-remote-image-load:https://example.org/4.png'),
      );
      await tester.tap(last);
      await tester.pumpAndSettle();
      expect(find.text('Failed to load image'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('gallery-previous')));
      await tester.pumpAndSettle();
      expect(find.text('4 / 5'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('gallery-next')));
      await tester.pumpAndSettle();
      expect(last, findsOneWidget);
      loader.fail = false;
      await tester.tap(last);
      await tester.pumpAndSettle();
      await closeViewer();
      await closePicker();
      for (var i = 0; i < 2; i++) {
        await tester.tap(find.byKey(ValueKey('gallery-$i')));
        await tester.pumpAndSettle();
        expect(find.text('${i + 1} / 5'), findsOneWidget);
        expect(loader.calls, hasLength(6));
        await closePicker();
      }
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'link thumbnails keep consent and open their source after loading',
    (tester) async {
      final launched = <String>[];
      const channel = MethodChannel('plugins.flutter.io/url_launcher');
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
        call,
      ) async {
        if (call.method == 'launch') {
          launched.add((call.arguments as Map)['url'] as String);
        }
        return true;
      });
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          channel,
          null,
        ),
      );
      final loader = MediaTestLoader();
      await tester.pumpWidget(
        createTestApp(
          overrides: [chatImageLoaderProvider.overrideWithValue(loader)],
          child: Scaffold(
            body: UiBlockView(
              block: parseUiBlock(
                jsonEncode({
                  'type': 'links',
                  'items': [
                    {
                      'title': 'Coast',
                      'url': 'https://example.org/read',
                      'image': 'https://example.org/coast.png',
                    },
                  ],
                }),
              ),
            ),
          ),
        ),
      );
      expect(loader.calls, isEmpty);
      await tester.tap(find.byIcon(Icons.image_outlined));
      await tester.pumpAndSettle();
      expect(loader.calls, isEmpty);
      await tester.tap(
        find.byKey(
          const ValueKey(
            'assistant-remote-image-load:https://example.org/coast.png',
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(loader.calls, ['https://example.org/coast.png']);
      expect(find.byType(FullScreenImageView), findsNothing);
      await tester.tap(find.byType(Image));
      await tester.pumpAndSettle();
      expect(launched, ['https://example.org/read']);
      await tester.pumpWidget(const SizedBox());
    },
  );
}
