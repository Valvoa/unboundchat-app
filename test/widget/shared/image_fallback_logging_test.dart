// SPDX-License-Identifier: MIT
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/logging/log_fields.dart';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/shared/widgets/composer/media_draft_tray.dart';
import 'package:unboundchat/shared/widgets/full_screen_image_view.dart';

import '../../helpers/test_app.dart';
import '../../helpers/silent_error_log_capture.dart';

void main() {
  late SilentErrorLogCapture logs;
  setUp(() => logs = SilentErrorLogCapture()..install());
  tearDown(() => logs.clear());

  for (final surface in ['media_draft_tray', 'full_screen_image_view']) {
    testWidgets('$surface logs a failed image and keeps its fallback', (
      tester,
    ) async {
      void onImageError(Object error, StackTrace? stack) {
        AppLogger.instance.event(
          LogEvents.uiImageRenderDegraded,
          fields: {
            'entityKind': LogValue.token(surface),
            'errorRuntimeType': LogValue.errorType(error),
            'errorCode': LogValue.errorCode(AppErrorCode.imageRenderFailed),
          },
          error: error,
        );
      }

      final image = MemoryImage(Uint8List.fromList([1, 2, 3]));
      await tester.pumpWidget(
        createTestApp(
          overrides: const [],
          child: Scaffold(
            body: surface == 'media_draft_tray'
                ? MediaDraftTray(
                    drafts: [
                      MediaDraftTile(
                        onImageError: onImageError,
                        id: '1',
                        label: 'private-canary',
                        kindIcon: Icons.image,
                        thumbnail: image,
                      ),
                    ],
                    onRemove: (_) {},
                  )
                : FullScreenImageView(
                    onImageError: onImageError,
                    image: image,
                    semanticLabel: 'private-canary',
                  ),
          ),
        ),
      );
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pump();
      logs.expectFailure(
        event: 'ui.image_render.degraded',
        source: surface,
        code: 'image_render_failed',
      );
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }
}
