// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/data/providers/chat_image_loader.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/types/gallery/gallery.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/types/links/links.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/types/news/news.dart';
import 'package:unboundchat/features/chat/presentation/widgets/ui_blocks/types/gallery/ui_gallery.dart';
import 'package:unboundchat/features/chat/presentation/widgets/ui_blocks/types/links/ui_links.dart';
import 'package:unboundchat/features/chat/presentation/widgets/ui_blocks/types/news/ui_news.dart';

import '../../helpers/test_app.dart';
import '../../helpers/silent_error_log_capture.dart';

const _url = 'https://example.invalid/private-canary.png';

class _Images implements ChatImageLoader {
  @override
  Future<ChatImageData> load(
    String source, {
    Uint8List? cachedBytes,
    ChatImageLoadCancellation? cancellation,
  }) async => ChatImageData(
    mimeType: 'image/png',
    bytes: base64Decode(
      'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGNgYGD4DwABBAEAX+XDSwAAAABJRU5ErkJggg==',
    ),
  );
}

void main() {
  for (final source in ['ui_gallery', 'ui_links', 'ui_news']) {
    testWidgets('$source reports a decoder failure after image consent', (
      tester,
    ) async {
      final logs = SilentErrorLogCapture()..install();
      addTearDown(logs.clear);
      final Widget child = switch (source) {
        'ui_gallery' => UiGallery(
          block: UiGalleryBlock(
            images: const [
              UiGalleryImage(_url, 'private-canary'),
              UiGalleryImage(_url, null),
            ],
          ),
        ),
        'ui_links' => UiLinks(
          block: UiLinksBlock(
            items: const [
              UiLinkItem(
                title: 'private-canary',
                url: 'https://example.invalid',
                image: _url,
              ),
            ],
          ),
        ),
        _ => UiNews(
          block: UiNewsBlock(
            title: 'private-canary',
            summary: 'Private story',
            image: _url,
          ),
        ),
      };
      await tester.pumpWidget(
        createTestApp(
          overrides: [chatImageLoaderProvider.overrideWithValue(_Images())],
          child: Scaffold(body: SingleChildScrollView(child: child)),
        ),
      );
      await tester.pumpAndSettle();
      if (source == 'ui_gallery') {
        await tester.tap(find.byKey(const ValueKey('gallery-0')));
      } else if (source == 'ui_news') {
        await tester.tap(find.byKey(const ValueKey('news-image')));
      } else {
        await tester.tap(find.bySemanticsLabel('Tap to load image'));
      }
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const ValueKey('assistant-remote-image-load:$_url')),
      );
      await tester.pumpAndSettle();
      // The platform image decoder owns this callback. Inject its failure at
      // that boundary, after the real consent and loaded-image state changes.
      for (final element
          in find.byType(Image, skipOffstage: false).evaluate()) {
        final image = element.widget as Image;
        image.errorBuilder?.call(
          element,
          StateError('private-canary'),
          StackTrace.current,
        );
      }
      logs.expectFailure(
        event: 'chat.image_render.degraded',
        source: source,
        code: 'image_render_failed',
        type: 'StateError',
      );
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }
}
