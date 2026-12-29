// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/data/providers/chat_diagram_render_provider.dart';
import 'package:unboundchat/features/chat/data/providers/chat_image_loader.dart';
import 'package:unboundchat/features/chat/presentation/widgets/citation_section.dart';
import 'package:unboundchat/features/chat/presentation/widgets/assistant_remote_image.dart';
import 'package:unboundchat/features/chat/presentation/widgets/bubbles/text_bubble.dart';
import 'package:unboundchat/features/chat/presentation/widgets/diagram_block.dart';
import 'package:unboundchat/features/chat/presentation/widgets/message_bubble.dart';
import 'package:unboundchat/features/chat/presentation/widgets/message_links_section.dart';
import 'package:unboundchat/features/chat/presentation/widgets/offline_site_icon.dart';
import 'package:unboundchat/features/chat/presentation/widgets/url_preview_card.dart';
import 'package:unboundchat/services/tools/public_image_loader.dart';
import 'package:unboundchat/services/tools/public_url_fetch_transport.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';
import '../../helpers/test_provider_overrides.dart';

const _onePixelPngBase64 =
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4'
    'nGNgYGD4DwABBAEAX+XDSwAAAABJRU5ErkJggg==';

void main() {
  testWidgets('a consented image can retry a transient load failure', (
    tester,
  ) async {
    await initTestPreferences();
    final loader = _FixtureImageLoader(failuresRemaining: 1);
    await tester.pumpWidget(
      createTestApp(
        overrides: [chatImageLoaderProvider.overrideWithValue(loader)],
        child: const Scaffold(
          body: AssistantRemoteImage(
            imageUrl: 'https://images.example/retry.png',
            placeholderWidth: 200,
            placeholderHeight: 200,
          ),
        ),
      ),
    );
    expect(loader.networkLoads, 0);
    await tester.tap(
      find.byKey(
        const ValueKey(
          'assistant-remote-image-load:https://images.example/retry.png',
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Retry'), findsOneWidget);
    await tester.tap(find.text('Retry'));
    await tester.pumpAndSettle();
    expect(loader.networkLoads, 2);
    expect(find.text('Retry'), findsNothing);
    expect(find.byType(Image), findsOneWidget);
  });

  testWidgets(
    'Hermes text-only markdown never opens image or diagram render seams',
    (tester) async {
      await initTestPreferences();
      var clientCreationAttempts = 0;
      final message = buildTestMessage(
        id: 70,
        role: MessageRole.assistant,
        content: '''
![remote](https://private.example/image.png)

![inline](data:image/png;base64,AAAA)

```mermaid
graph TD; A-->B
```

```svg
<svg><text>private diagram source</text></svg>
```
''',
      );

      await HttpOverrides.runZoned(
        () async {
          await tester.pumpWidget(
            createTestApp(
              overrides: [
                chatDiagramRenderControllerProvider.overrideWith(
                  (_) =>
                      throw StateError('Hermes mounted the diagram renderer'),
                ),
              ],
              child: Scaffold(
                body: SelectionArea(
                  child: TextBubble(
                    message: message,
                    isUser: false,
                    selectionOwnedByAncestor: true,
                    richContentPolicy: MessageTextRichContentPolicy.textOnly,
                  ),
                ),
              ),
            ),
          );
          await tester.pump();
        },
        createHttpClient: (_) {
          clientCreationAttempts++;
          throw StateError('Hermes attempted to create a network client');
        },
      );

      expect(tester.takeException(), isNull);
      expect(clientCreationAttempts, 0);
      expect(
        find.byKey(const ValueKey('hermes-rich-image-placeholder')),
        findsNWidgets(2),
      );
      expect(
        find.byKey(const ValueKey('hermes-rich-code-mermaid')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('hermes-rich-code-svg')),
        findsOneWidget,
      );
      expect(find.textContaining('graph TD'), findsOneWidget);
      expect(find.textContaining('private diagram source'), findsOneWidget);
      expect(find.byType(AssistantRemoteImage), findsNothing);
      expect(find.byType(CachedNetworkImage), findsNothing);
      expect(find.byType(DiagramBlockWidget), findsNothing);
      expect(find.byType(SelectionArea), findsOneWidget);
    },
  );

  for (final generated in [false, true]) {
    testWidgets(
      '${generated ? 'generated' : 'markdown'} remote image waits for a tap and blocks a private URL',
      (tester) async {
        await initTestPreferences();
        final (:overrides, :db) = createTestOverrides();
        addTearDown(db.close);
        final transport = _FakeImageTransport(
          (_) => fail('A private URL reached the transport.'),
        );
        final message = buildTestMessage(
          id: 71,
          role: MessageRole.assistant,
          content:
              '![${generated ? 'Generated Image' : 'tracking pixel'}](http://127.0.0.1:8765/private/beacon.png)',
        );

        await tester.pumpWidget(
          createTestApp(
            overrides: [
              ...overrides,
              ...streamOverrides(settled: true),
              chatImageLoaderProvider.overrideWithValue(
                GuardedChatImageLoader(
                  loader: PublicImageLoader(transport: transport),
                ),
              ),
            ],
            child: Scaffold(body: MessageBubble(message: message)),
          ),
        );
        await tester.pump();

        expect(find.text('Remote image from 127.0.0.1'), findsOneWidget);
        expect(find.text('Tap to load image'), findsOneWidget);
        expect(find.text('Tap to view'), findsNothing);
        expect(find.byType(CachedNetworkImage), findsNothing);

        await tester.tap(
          find.byKey(
            const ValueKey(
              'assistant-remote-image-load:'
              'http://127.0.0.1:8765/private/beacon.png',
            ),
          ),
        );
        await tester.pump();
        await tester.pump();

        expect(transport.requestedUris, isEmpty);
        expect(find.text('Failed to load image'), findsOneWidget);
        expect(find.byType(CachedNetworkImage), findsNothing);
        expect(
          find.text('Tap to view'),
          generated ? findsOneWidget : findsNothing,
        );
      },
    );
  }

  testWidgets('assistant remote image loads guarded bytes after consent', (
    tester,
  ) async {
    await initTestPreferences();
    final loader = _FixtureImageLoader();

    await tester.pumpWidget(
      createTestApp(
        overrides: [chatImageLoaderProvider.overrideWithValue(loader)],
        child: const Scaffold(
          body: AssistantRemoteImage(
            imageUrl: 'https://images.example/pixel.png',
            placeholderWidth: 200,
            placeholderHeight: 200,
          ),
        ),
      ),
    );

    expect(find.text('Tap to load image'), findsOneWidget);
    expect(loader.networkLoads, 0);

    await tester.tap(
      find.byKey(
        const ValueKey(
          'assistant-remote-image-load:https://images.example/pixel.png',
        ),
      ),
    );
    await tester.pump();
    await tester.pump();

    expect(loader.networkLoads, 1);
    expect(find.byType(Image), findsOneWidget);
    expect(find.byType(CachedNetworkImage), findsNothing);

    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('fullscreen viewer reuses the guarded bytes already loaded', (
    tester,
  ) async {
    await initTestPreferences();
    final (:overrides, :db) = createTestOverrides();
    addTearDown(db.close);
    final loader = _FixtureImageLoader();
    final message = buildTestMessage(
      id: 73,
      role: MessageRole.assistant,
      content: '![Generated Image](https://images.example/pixel.png)',
    );

    await tester.pumpWidget(
      createTestApp(
        overrides: [
          ...overrides,
          ...streamOverrides(settled: true),
          chatImageLoaderProvider.overrideWithValue(loader),
        ],
        child: Scaffold(body: MessageBubble(message: message)),
      ),
    );
    await tester.tap(
      find.byKey(
        const ValueKey(
          'assistant-remote-image-load:https://images.example/pixel.png',
        ),
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(loader.networkLoads, 1);

    await tester.tap(find.text('Tap to view'));
    await tester.pump();
    await tester.pump();
    await tester.pumpAndSettle();

    expect(find.text('Generated Image'), findsOneWidget);
    expect(loader.networkLoads, 1);

    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('disposing a remote image cancels and closes its response', (
    tester,
  ) async {
    await initTestPreferences();
    final body = StreamController<List<int>>();
    addTearDown(body.close);
    var closed = false;
    final transport = _FakeImageTransport(
      (_) async => PublicUrlFetchResponse(
        uri: Uri.parse('https://images.example/stalled.png'),
        statusCode: HttpStatus.ok,
        body: body.stream,
        headerReader: (name) =>
            name == HttpHeaders.contentTypeHeader ? 'image/png' : null,
        close: () => closed = true,
      ),
    );

    await tester.pumpWidget(
      createTestApp(
        overrides: [
          chatImageLoaderProvider.overrideWithValue(
            GuardedChatImageLoader(
              loader: PublicImageLoader(transport: transport),
            ),
          ),
        ],
        child: const Scaffold(
          body: AssistantRemoteImage(
            imageUrl: 'https://images.example/stalled.png',
            placeholderWidth: 200,
            placeholderHeight: 200,
          ),
        ),
      ),
    );
    await tester.tap(
      find.byKey(
        const ValueKey(
          'assistant-remote-image-load:https://images.example/stalled.png',
        ),
      ),
    );
    await tester.pump();
    expect(closed, isFalse);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();

    await tester.runAsync(() async {
      await Future<void>.delayed(Duration.zero);
    });
    await tester.pump();
    expect(closed, isTrue);
  });

  testWidgets('replacing a remote image URL cancels and closes the old load', (
    tester,
  ) async {
    await initTestPreferences();
    final body = StreamController<List<int>>();
    addTearDown(body.close);
    var closed = false;
    final currentUrl = ValueNotifier(
      'https://images.example/first-stalled.png',
    );
    addTearDown(currentUrl.dispose);
    final transport = _FakeImageTransport(
      (_) async => PublicUrlFetchResponse(
        uri: Uri.parse(currentUrl.value),
        statusCode: HttpStatus.ok,
        body: body.stream,
        headerReader: (name) =>
            name == HttpHeaders.contentTypeHeader ? 'image/png' : null,
        close: () => closed = true,
      ),
    );

    await tester.pumpWidget(
      createTestApp(
        overrides: [
          chatImageLoaderProvider.overrideWithValue(
            GuardedChatImageLoader(
              loader: PublicImageLoader(transport: transport),
            ),
          ),
        ],
        child: Scaffold(
          body: ValueListenableBuilder<String>(
            valueListenable: currentUrl,
            builder: (context, imageUrl, child) => AssistantRemoteImage(
              imageUrl: imageUrl,
              placeholderWidth: 200,
              placeholderHeight: 200,
            ),
          ),
        ),
      ),
    );
    await tester.tap(
      find.byKey(
        const ValueKey(
          'assistant-remote-image-load:'
          'https://images.example/first-stalled.png',
        ),
      ),
    );
    await tester.pump();
    expect(closed, isFalse);

    currentUrl.value = 'https://images.example/replacement.png';
    await tester.pump();
    await tester.pump();

    await tester.runAsync(() async {
      await Future<void>.delayed(Duration.zero);
    });
    await tester.pump();
    expect(closed, isTrue);
    expect(find.text('Tap to load image'), findsOneWidget);
  });

  testWidgets('assistant markdown with a base64 image is not gated', (
    tester,
  ) async {
    // The gate is remote-only: canInteractWithImage = isBase64 ||
    // _remoteLoadRequested. A local/base64 image must render without the
    // tap-to-load placeholder. (The complementary AttachmentsGrid file path
    // is exercised in the field, not here: Image.file decode never completes
    // in the headless test harness — see chatapp-lxxh.)
    await initTestPreferences();
    final (:overrides, :db) = createTestOverrides();
    addTearDown(db.close);
    const onePixelPng =
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4'
        'nGNgYGD4DwABBAEAX+XDSwAAAABJRU5ErkJggg==';
    final message = buildTestMessage(
      id: 72,
      role: MessageRole.assistant,
      content: '![local pixel](data:image/png;base64,$onePixelPng)',
    );

    await tester.pumpWidget(
      createTestApp(
        overrides: [...overrides, ...streamOverrides(settled: true)],
        child: Scaffold(body: MessageBubble(message: message)),
      ),
    );
    await tester.pump();

    // No remote-load gate for local content, and no network image widget.
    expect(find.text('Tap to load image'), findsNothing);
    expect(find.textContaining('Remote image from'), findsNothing);
    expect(find.byType(CachedNetworkImage), findsNothing);

    // Release any pending in-memory image stream before teardown.
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('citations and URL previews use only the offline site marker', (
    tester,
  ) async {
    await initTestPreferences();
    final (:overrides, :db) = createTestOverrides();
    addTearDown(db.close);
    final citation = buildTestCitation(
      id: 9,
      messageId: 22,
      url: 'https://private-source.example/report',
      title: 'Private source',
      snippet: 'A cited result.',
    );

    await tester.pumpWidget(
      createTestApp(
        overrides: [
          ...overrides,
          ...streamOverrides(
            settled: true,
            messageCitations: {
              22: [citation],
            },
          ),
        ],
        child: Scaffold(
          body: SingleChildScrollView(
            child: Column(
              children: [
                const CitationSection(messageId: 22, webSearchUsed: true),
                UrlPreviewCard(citation: citation, compact: true),
                const MessageLinksSection(
                  messageContent:
                      'More at https://another-private.example/details',
                ),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    expect(find.byType(OfflineSiteIcon), findsOneWidget);
    await tester.tap(find.bySemanticsLabel(RegExp('Expand sources')));
    await tester.pump();
    expect(find.byType(OfflineSiteIcon), findsNWidgets(2));
    expect(find.byType(CachedNetworkImage), findsNothing);
    expect(
      tester
          .widgetList<Image>(find.byType(Image))
          .where((image) => image.image is NetworkImage),
      isEmpty,
    );

    await tester.tap(find.text('Links'));
    await tester.pump();

    expect(find.byType(OfflineSiteIcon), findsNWidgets(3));
    expect(find.byType(CachedNetworkImage), findsNothing);
    expect(
      tester
          .widgetList<Image>(find.byType(Image))
          .where((image) => image.image is NetworkImage),
      isEmpty,
    );
  });
}

class _FakeImageTransport extends PublicUrlFetchTransport {
  _FakeImageTransport(this._get);

  final Future<PublicUrlFetchResponse> Function(Uri uri) _get;
  final requestedUris = <Uri>[];

  @override
  Future<PublicUrlFetchResponse> get(
    Uri uri, {
    Future<void>? cancellationSignal,
  }) {
    requestedUris.add(uri);
    return _get(uri);
  }
}

// Native decoding is covered by public_image_loader_test. Widget tests keep
// that boundary synchronous so FakeAsync cannot stall the engine decoder.
class _FixtureImageLoader implements ChatImageLoader {
  _FixtureImageLoader({this.failuresRemaining = 0});
  int failuresRemaining;
  int networkLoads = 0;

  @override
  Future<ChatImageData> load(
    String source, {
    Uint8List? cachedBytes,
    ChatImageLoadCancellation? cancellation,
  }) async {
    if (cachedBytes == null) networkLoads++;
    if (failuresRemaining > 0) {
      failuresRemaining--;
      throw StateError('temporary fixture failure');
    }
    return ChatImageData(
      bytes: cachedBytes ?? base64Decode(_onePixelPngBase64),
      mimeType: 'image/png',
    );
  }
}
