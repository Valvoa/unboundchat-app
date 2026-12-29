// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:drift/drift.dart' show Value;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/features/chat/data/providers/chat_image_loader.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/chat/presentation/widgets/search_image_gallery.dart';
import 'package:unboundchat/services/tools/public_image_loader.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/tools/public_url_fetch_transport.dart';

import '../../helpers/test_app.dart';

const _png =
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4'
    'nGNgYGD4DwABBAEAX+XDSwAAAABJRU5ErkJggg==';

SearchImage result({String? thumbnail, String? source}) => SearchImage(
  id: 1,
  messageId: 100,
  url: 'https://images.example/full.png',
  thumbnailUrl: thumbnail,
  sourceUrl: source,
  title: 'Fixture',
  createdAt: DateTime.utc(2030),
);

void main() {
  const launcherChannel = MethodChannel('plugins.flutter.io/url_launcher');
  final launches = <MethodCall>[];
  final logLines = <String>[];
  var canLaunch = true;
  var launchSucceeds = true;

  setUp(() {
    launches.clear();
    logLines.clear();
    canLaunch = true;
    launchSucceeds = true;
    AppLogger.instance.installSessionSink(logLines.add);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(launcherChannel, (call) async {
          launches.add(call);
          return call.method == 'canLaunch' ? canLaunch : launchSucceeds;
        });
  });

  tearDown(() {
    AppLogger.instance.clearSessionSink();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(launcherChannel, null);
  });

  Future<void> openSource(WidgetTester tester, String? source) async {
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          messageSearchImagesProvider(
            100,
          ).overrideWith((_) => Stream.value([result(source: source)])),
          chatImageLoaderProvider.overrideWithValue(_FixtureLoader()),
        ],
        child: const Scaffold(body: SearchImageGallery(messageId: 100)),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byType(Image).first);
    await tester.pumpAndSettle();
    await tester.tap(find.text(AppLocalizationsEn().sourceLabel));
    await tester.pumpAndSettle();
  }

  void expectSourceFailure({String code = 'operation_invalid_state'}) {
    final l10n = AppLocalizationsEn();
    expect(find.text(l10n.couldNotOpenUrl(l10n.unknownError)), findsOneWidget);
    expect(
      logLines,
      contains(
        allOf(
          contains('event=${LogEvents.chatSearchImageSourceOpenFailed.id}'),
          contains('errorCode=$code'),
          contains('errorRuntimeType='),
        ),
      ),
    );
    expect(logLines.join('\n'), isNot(contains('private-canary')));
  }

  for (final source in <String?>[
    'custom-app://private-canary/open',
    'file:///private-canary',
    'javascript:private-canary()',
    '//private-canary.example/source',
    'https:private-canary',
    'https:///private-canary',
    'https://bad host/private-canary',
    'https://[invalid/private-canary',
    null,
  ]) {
    testWidgets('source rejects non-web or invalid destination: $source', (
      tester,
    ) async {
      await openSource(tester, source);
      expect(launches, isEmpty);
      expectSourceFailure(
        code: source == 'https://[invalid/private-canary'
            ? 'operation_invalid_format'
            : 'operation_invalid_state',
      );
      expect(tester.takeException(), isNull);
    });
  }

  for (final source in [
    'http://example.com/private-canary',
    'https://example.com/private-canary',
    'https://münchen.example/private-canary',
    'https://[2001:db8::1]/private-canary',
  ]) {
    testWidgets('$source opens in the external browser', (tester) async {
      await openSource(tester, source);
      expect(launches.map((call) => call.method), ['canLaunch', 'launch']);
      expect(launches.last.arguments['url'], Uri.parse(source).toString());
      expect(launches.last.arguments['useWebView'], isFalse);
      expect(launches.last.arguments['useSafariVC'], isFalse);
      expect(logLines.join('\n'), isNot(contains('private-canary')));
      expect(tester.takeException(), isNull);
    });
  }

  for (final refusedAt in ['canLaunch', 'launch']) {
    testWidgets('source keeps feedback when $refusedAt refuses', (
      tester,
    ) async {
      canLaunch = refusedAt != 'canLaunch';
      launchSucceeds = refusedAt != 'launch';
      await openSource(tester, 'https://example.com/private-canary');
      expectSourceFailure();
      expect(tester.takeException(), isNull);
    });
  }

  for (final entry in ['overflow', 'thumbnail']) {
    testWidgets('$entry opens every search result in order', (tester) async {
      final loader = _FixtureLoader();
      final images = List.generate(
        6,
        (index) =>
            result(
              thumbnail: 'https://images.example/thumb$index.png',
              source: 'https://example.com/source$index',
            ).copyWith(
              id: index + 1,
              url: 'https://images.example/full$index.png',
              title: Value('Result $index'),
              sourceName: Value('Source $index'),
            ),
      );
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            messageSearchImagesProvider(
              100,
            ).overrideWith((_) => Stream.value(images)),
            chatImageLoaderProvider.overrideWithValue(loader),
          ],
          child: const Scaffold(body: SearchImageGallery(messageId: 100)),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(Image), findsNWidgets(4));
      expect(loader.sources, hasLength(4));
      await tester.tap(
        entry == 'overflow' ? find.text('+2') : find.byType(Image).at(1),
      );
      await tester.pumpAndSettle();
      final start = entry == 'overflow' ? 3 : 1;
      expect(find.text('Result $start'), findsOneWidget);
      expect(find.text('Source $start'), findsOneWidget);
      final pages = find.byType(PageView);
      expect(pages, findsOneWidget);
      for (var index = start + 1; index < images.length; index++) {
        if (entry == 'thumbnail') {
          await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
        } else {
          await tester.drag(pages, const Offset(-600, 0));
        }
        await tester.pumpAndSettle();
        expect(find.text('Result $index'), findsOneWidget);
        expect(find.text('Source $index'), findsOneWidget);
        expect(loader.sources, contains(images[index].url));
      }
      for (var index = images.length - 2; index >= 0; index--) {
        if (entry == 'thumbnail') {
          await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
        } else {
          await tester.drag(pages, const Offset(600, 0));
        }
        await tester.pumpAndSettle();
        expect(find.text('Result $index'), findsOneWidget);
      }
      await tester.tap(find.text(AppLocalizationsEn().sourceLabel));
      await tester.pumpAndSettle();
      expect(launches.last.arguments['url'], images.first.sourceUrl);
      await tester.pumpWidget(const SizedBox.shrink());
      expect(loader.cancellations.every((item) => item.isCancelled), isTrue);
      for (final phase in ['started', 'page', 'ok']) {
        expect(
          logLines,
          contains(
            allOf(
              contains('event=${LogEvents.uiNavigationStackObserved.id}'),
              contains('section=chat_search_images'),
              contains('phase=$phase'),
              contains('count=6'),
            ),
          ),
        );
      }
      expect(logLines.join('\n'), isNot(contains('https://images.example')));
      expect(logLines.join('\n'), isNot(contains('Result ')));
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('search thumbnails reject private URLs before transport', (
    tester,
  ) async {
    final transport = _BlockedTransport();
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          messageSearchImagesProvider(100).overrideWith(
            (_) => Stream.value([
              result(thumbnail: 'http://127.0.0.1/private.png'),
            ]),
          ),
          chatImageLoaderProvider.overrideWithValue(
            GuardedChatImageLoader(
              loader: PublicImageLoader(transport: transport),
            ),
          ),
        ],
        child: const Scaffold(body: SearchImageGallery(messageId: 100)),
      ),
    );
    await tester.pumpAndSettle();
    expect(transport.calls, 0);
    expect(find.byType(Image), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'gallery checks both thumbnail and full image through its loader',
    (tester) async {
      final loader = _FixtureLoader();
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            messageSearchImagesProvider(100).overrideWith(
              (_) => Stream.value([
                result(thumbnail: 'https://images.example/thumb.png'),
              ]),
            ),
            chatImageLoaderProvider.overrideWithValue(loader),
          ],
          child: const Scaffold(body: SearchImageGallery(messageId: 100)),
        ),
      );
      await tester.pumpAndSettle();
      expect(loader.sources, ['https://images.example/thumb.png']);
      await tester.tap(find.byType(Image).first);
      await tester.pumpAndSettle();
      expect(loader.sources, [
        'https://images.example/thumb.png',
        'https://images.example/full.png',
      ]);
      await tester.tap(find.text('Close'));
      await tester.pumpAndSettle();
      expect(loader.cancellations.last.isCancelled, isTrue);
      await tester.pumpWidget(const SizedBox.shrink());
      expect(loader.cancellations.every((item) => item.isCancelled), isTrue);
      expect(tester.takeException(), isNull);
    },
  );
}

class _BlockedTransport extends PublicUrlFetchTransport {
  int calls = 0;
  @override
  Future<PublicUrlFetchResponse> get(
    Uri uri, {
    Future<void>? cancellationSignal,
  }) {
    calls++;
    throw StateError('Private URL reached transport');
  }
}

class _FixtureLoader implements ChatImageLoader {
  final sources = <String>[];
  final cancellations = <ChatImageLoadCancellation>[];
  @override
  Future<ChatImageData> load(
    String source, {
    Uint8List? cachedBytes,
    ChatImageLoadCancellation? cancellation,
  }) async {
    sources.add(source);
    cancellations.add(cancellation!);
    return ChatImageData(bytes: base64Decode(_png), mimeType: 'image/png');
  }
}
