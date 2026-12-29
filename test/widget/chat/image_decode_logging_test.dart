// SPDX-License-Identifier: MIT
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/types/place/place.dart';
import 'package:unboundchat/features/chat/presentation/widgets/ui_blocks/types/place/ui_place.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_image_preview.dart';

import '../../helpers/test_app.dart';
import '../../helpers/silent_error_log_capture.dart';

void main() {
  late SilentErrorLogCapture logs;
  setUp(() => logs = SilentErrorLogCapture()..install());
  tearDown(() => logs.clear());

  for (final source in ['ui_place', 'chat_image_preview_stream']) {
    testWidgets('$source logs decode errors without the image name', (
      tester,
    ) async {
      final bytes = Uint8List.fromList([9, 8, 7]);
      await tester.pumpWidget(
        createTestApp(
          overrides: const [],
          child: Scaffold(
            body: source == 'ui_place'
                ? PlaceImage(
                    place: const UiPlace(
                      name: 'private-canary',
                      image: 'https://example.invalid/private-canary',
                    ),
                    thumbnail: true,
                    thumbnailBytes: bytes,
                  )
                : ChatImagePreview(
                    provider: MemoryImage(bytes),
                    cacheKey: 'private-canary',
                    placeholder: const Text('Loading'),
                    errorBuilder: (_, _, _) => const Text('Broken'),
                  ),
          ),
        ),
      );
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pump();
      logs.expectFailure(
        event: 'chat.image_render.degraded',
        source: source,
        code: 'image_render_failed',
      );
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }
}
