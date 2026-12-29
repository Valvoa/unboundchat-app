// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/data/providers/chat_image_loader.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block_parser.dart';
import 'package:unboundchat/features/chat/presentation/widgets/assistant_remote_image.dart';
import 'package:unboundchat/features/chat/presentation/widgets/ui_blocks/ui_block_view.dart';
import '../../helpers/test_app.dart';
import 'travel_fixtures.dart';

class _LoadedImages implements ChatImageLoader {
  _LoadedImages(this.bytes);
  final Uint8List bytes;
  int calls = 0;
  @override
  Future<ChatImageData> load(
    String source, {
    Uint8List? cachedBytes,
    ChatImageLoadCancellation? cancellation,
  }) async {
    calls++;
    return ChatImageData(bytes: bytes, mimeType: 'image/png');
  }
}

void main() {
  testWidgets('list photos get readable consent before a cached thumbnail', (
    tester,
  ) async {
    final asset = await tester.runAsync(
      () => rootBundle.load('assets/icons/logo.png'),
    );
    final images = _LoadedImages(asset!.buffer.asUint8List());
    Map<String, dynamic>? saved;
    await tester.pumpWidget(
      createTestApp(
        overrides: [chatImageLoaderProvider.overrideWithValue(images)],
        child: Scaffold(
          body: SingleChildScrollView(
            child: UiBlockView(
              block: parseUiBlock(jsonEncode(travelFixtures['places_remote'])),
              onChanged: (state) => saved = state,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(images.calls, 0);
    expect(find.byType(AssistantRemoteImage), findsNothing);
    await tester.tap(find.byKey(const ValueKey('place-row-0')));
    await tester.pumpAndSettle();
    expect(saved, {
      'expanded': [0],
    });
    expect(images.calls, 0);
    expect(find.byType(AssistantRemoteImage), findsOneWidget);
    expect(find.text('Tap to load image'), findsOneWidget);
    await tester.tap(
      find.byKey(
        const ValueKey(
          'assistant-remote-image-load:https://example.org/demoport.jpg',
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(images.calls, 1);
    expect(
      find.byKey(
        const ValueKey('place-thumbnail:https://example.org/demoport.jpg'),
      ),
      findsOneWidget,
    );
    expect(saved, {
      'expanded': [0],
    });
    await tester.tap(find.byKey(const ValueKey('place-row-0')));
    await tester.pumpAndSettle();
    expect(find.byType(AssistantRemoteImage), findsNothing);
    expect(
      find.byKey(
        const ValueKey('place-thumbnail:https://example.org/demoport.jpg'),
      ),
      findsOneWidget,
    );
    expect(images.calls, 1);
    expect(tester.takeException(), isNull);
  });
}
