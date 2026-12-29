// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/data/providers/chat_image_loader.dart';
import 'package:unboundchat/features/chat/presentation/widgets/bubbles/image_bubble.dart';
import 'package:unboundchat/features/chat/presentation/widgets/bubbles/pixel_dissolve.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';

class _ImageLoader implements ChatImageLoader {
  int loads = 0;
  ChatImageLoadCancellation? cancellation;
  static final bytes = base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJ'
    'AAAADUlEQVR42mP8z8BQDwAEhQGAhKmM'
    'IQAAAABJRU5ErkJggg==',
  );

  @override
  Future<ChatImageData> load(
    String source, {
    Uint8List? cachedBytes,
    ChatImageLoadCancellation? cancellation,
  }) async {
    loads++;
    this.cancellation = cancellation;
    return ChatImageData(bytes: bytes, mimeType: 'image/png');
  }
}

void main() {
  setUp(initTestPreferences);

  testWidgets('fresh remote image stays loaded after consent and dissolve', (
    tester,
  ) async {
    final loader = _ImageLoader();
    const url = 'https://example.invalid/generated.png';
    await tester.pumpWidget(
      createTestApp(
        overrides: [chatImageLoaderProvider.overrideWithValue(loader)],
        child: Scaffold(
          body: GeneratedImageBubble(
            message: buildTestMessage(
              role: MessageRole.assistant,
              content: url,
            ),
            imageUrl: url,
            freshArrival: true,
          ),
        ),
      ),
    );
    expect(loader.loads, 0);
    await tester.tap(
      find.byKey(const ValueKey('assistant-remote-image-load:$url')),
    );
    await tester.pump();
    await tester.pumpAndSettle();
    expect(find.byType(Image), findsOneWidget);
    expect(
      find.byKey(const ValueKey('assistant-remote-image-load:$url')),
      findsNothing,
    );
    expect(loader.loads, 1);
    expect(loader.cancellation!.isCancelled, isFalse);
    await tester.pumpWidget(const SizedBox.shrink());
    expect(loader.cancellation!.isCancelled, isTrue);
  });

  testWidgets('completed dissolve paints no cells over a 280 by 320 image', (
    tester,
  ) async {
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: const Scaffold(
          body: SizedBox(
            width: 280,
            height: 320,
            child: PixelDissolve(child: ColoredBox(color: Colors.white)),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final paint = tester.widget<CustomPaint>(
      find.descendant(
        of: find.byType(PixelDissolve),
        matching: find.byType(CustomPaint),
      ),
    );
    final recorder = ui.PictureRecorder();
    paint.painter!.paint(Canvas(recorder), const Size(280, 320));
    final picture = recorder.endRecording();
    final image = (await tester.runAsync(() => picture.toImage(280, 320)))!;
    final bytes = await tester.runAsync(() => image.toByteData());
    expect(bytes!.buffer.asUint8List().where((byte) => byte != 0), isEmpty);
    image.dispose();
    picture.dispose();
  });

  for (final (fresh, reduced, expected) in <(bool, bool, bool)>[
    (true, false, true),
    (false, false, false),
    (true, true, false),
  ]) {
    testWidgets('image dissolve fresh=$fresh reduced=$reduced', (tester) async {
      const imageUrl = 'data:image/png;base64,fixture';
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            chatImageLoaderProvider.overrideWithValue(_ImageLoader()),
          ],
          child: MediaQuery(
            data: MediaQueryData(
              size: const Size(800, 600),
              disableAnimations: reduced,
            ),
            child: Scaffold(
              body: GeneratedImageBubble(
                message: buildTestMessage(
                  id: 900,
                  role: MessageRole.assistant,
                  content: imageUrl,
                ),
                imageUrl: imageUrl,
                freshArrival: fresh,
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump();
      expect(
        find.descendant(
          of: find.byType(PixelDissolve),
          matching: find.byType(CustomPaint),
        ),
        expected ? findsOneWidget : findsNothing,
      );
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }
}
