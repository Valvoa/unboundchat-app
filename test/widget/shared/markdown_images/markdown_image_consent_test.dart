// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/shared/data/providers/chat_image_loader.dart';
import 'package:unboundchat/services/tools/public_image_loader.dart';
import 'package:unboundchat/services/tools/public_url_fetch_transport.dart';
import 'package:unboundchat/shared/widgets/media_preview/media_preview_markdown_body.dart';

import '../../../helpers/test_app.dart';
import '../../../helpers/silent_error_log_capture.dart';

const _url = 'https://images.example/pixel.png';
final _png = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4'
  'nGNgYGD4DwABBAEAX+XDSwAAAABJRU5ErkJggg==',
);

class _ObservedLoader extends GuardedChatImageLoader {
  _ObservedLoader({super.loader});
  final completed = Completer<void>();

  @override
  Future<ChatImageData> load(
    String source, {
    Uint8List? cachedBytes,
    ChatImageLoadCancellation? cancellation,
  }) async {
    try {
      return await super.load(
        source,
        cachedBytes: cachedBytes,
        cancellation: cancellation,
      );
    } finally {
      completed.complete();
    }
  }
}

// Native codec futures need real IO time while the widget's fake microtasks
// keep progressing. Wait on the operation itself, with a bounded wall deadline.
Future<void> _finishLoad(WidgetTester tester, _ObservedLoader loader) async {
  final elapsed = Stopwatch()..start();
  while (!loader.completed.isCompleted) {
    if (elapsed.elapsed > const Duration(seconds: 30)) {
      fail('The guarded image load did not complete');
    }
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
    await tester.pump();
  }
}

class _Client extends Mock implements HttpClient {}

class _Request extends Mock implements HttpClientRequest {}

class _Headers extends Mock implements HttpHeaders {}

class _Response extends Stream<List<int>> implements HttpClientResponse {
  @override
  int get statusCode => HttpStatus.ok;
  @override
  int get contentLength => _png.length;
  @override
  HttpClientResponseCompressionState get compressionState =>
      HttpClientResponseCompressionState.notCompressed;
  @override
  HttpHeaders get headers {
    final headers = _Headers();
    when(
      () => headers.value(HttpHeaders.contentTypeHeader),
    ).thenReturn('image/png');
    when(
      () => headers.value(HttpHeaders.contentLengthHeader),
    ).thenReturn('${_png.length}');
    return headers;
  }

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int>)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => Stream<List<int>>.value(_png).listen(
    onData,
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  for (final consent in [false, true]) {
    testWidgets(
      'Markdown preview ${consent ? 'loads after consent' : 'makes no request before consent'}',
      (tester) async {
        final semantics = tester.ensureSemantics();

        var requests = 0;
        var resolutions = 0;
        final client = _Client();
        final request = _Request();
        when(() => request.headers).thenReturn(_Headers());
        when(() => request.close()).thenAnswer((_) async => _Response());
        Future<HttpClientRequest> open() async {
          requests++;
          return request;
        }

        when(() => client.getUrl(Uri.parse(_url))).thenAnswer((_) => open());
        when(
          () => client.openUrl('GET', Uri.parse(_url)),
        ).thenAnswer((_) => open());
        final loader = _ObservedLoader(
          loader: PublicImageLoader(
            transport: PublicUrlFetchTransport(
              lookup: (_) async {
                resolutions++;
                return [InternetAddress('93.184.216.34')];
              },
            ),
          ),
        );
        try {
          await HttpOverrides.runZoned(() async {
            await tester.pumpWidget(
              createTestApp(
                overrides: [chatImageLoaderProvider.overrideWithValue(loader)],
                child: const Scaffold(
                  body: MediaPreviewMarkdownBody(source: '![pixel]($_url)'),
                ),
              ),
            );
            await tester.pump();
            expect(requests, 0);
            expect(resolutions, 0);
            expect(find.text('Tap to load image'), findsOneWidget);
            expect(
              find.bySemanticsLabel(
                'Tap to load image: Remote image from images.example',
              ),
              findsOneWidget,
            );
            if (consent) {
              await tester.tap(find.text('Tap to load image'));
              await _finishLoad(tester, loader);
              await tester.pumpAndSettle();
              expect(requests, 1);
              expect(resolutions, 1);
              expect(find.byType(Image), findsOneWidget);
              expect(find.text('Tap to load image'), findsNothing);
            }
            await tester.pumpWidget(const SizedBox.shrink());
          }, createHttpClient: (_) => client);
        } finally {
          semantics.dispose();
        }
      },
    );
  }
  testWidgets('embedded data renders locally without consent or network', (
    tester,
  ) async {
    var clients = 0;
    final loader = _ObservedLoader();
    await HttpOverrides.runZoned(
      () async {
        await tester.runAsync(() async {
          await tester.pumpWidget(
            createTestApp(
              overrides: [chatImageLoaderProvider.overrideWithValue(loader)],
              child: Scaffold(
                body: MediaPreviewMarkdownBody(
                  source:
                      '![pixel](data:image/png;base64,${base64Encode(_png)})',
                ),
              ),
            ),
          );
        });
        await _finishLoad(tester, loader);
        await tester.pumpAndSettle();
        expect(find.byType(Image), findsOneWidget);
        expect(find.text('Tap to load image'), findsNothing);
        expect(clients, 0);
        await tester.pumpWidget(const SizedBox.shrink());
      },
      createHttpClient: (_) {
        clients++;
        throw StateError('Embedded images must remain offline');
      },
    );
  });

  testWidgets('bundled asset images remain available offline', (tester) async {
    await tester.pumpWidget(
      createTestApp(
        overrides: [],
        child: const Scaffold(
          body: MediaPreviewMarkdownBody(
            source: '![logo](assets/icons/logo.png)',
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.widget<Image>(find.byType(Image)).image, isA<AssetImage>());
    expect(find.text('Tap to load image'), findsNothing);
  });

  testWidgets('blocked image reports a content-free failure and allows retry', (
    tester,
  ) async {
    final logs = SilentErrorLogCapture()..install();
    addTearDown(logs.clear);
    await tester.pumpWidget(
      createTestApp(
        overrides: [],
        child: const Scaffold(
          body: MediaPreviewMarkdownBody(
            source: '![private-canary](http://127.0.0.1/private-canary.png)',
          ),
        ),
      ),
    );
    await tester.tap(find.text('Tap to load image'));
    await tester.pumpAndSettle();
    expect(find.text('Failed to load image'), findsOneWidget);
    expect(find.text('Retry'), findsOneWidget);
    logs.expectFailure(
      event: 'chat.image_render.degraded',
      source: 'consent_image_load',
      code: 'image_render_failed',
    );
    await tester.tap(find.text('Retry'));
    await tester.pumpAndSettle();
    expect(find.text('Failed to load image'), findsOneWidget);
  });
}
