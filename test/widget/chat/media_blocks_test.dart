// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/features/chat/data/providers/chat_image_loader.dart';
import 'package:unboundchat/features/chat/data/providers/ui_block_state_provider.dart';
import 'package:unboundchat/features/chat/data/ui_blocks/event_calendar_handoff.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block_parser.dart';
import 'package:unboundchat/features/chat/presentation/widgets/ui_aware_markdown.dart';
import 'package:unboundchat/features/chat/presentation/widgets/ui_blocks/ui_block_view.dart';
import 'package:unboundchat/features/chat/presentation/widgets/ui_blocks/types/tabs/inline_answer.dart';
import 'package:unboundchat/shared/widgets/full_screen_image_view.dart';

import '../../fixtures/media_blocks.dart';
import '../../fixtures/media_image_loader.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_database.dart';
import '../../helpers/test_data_builders.dart';

void main() {
  setUpAll(initTestPreferences);

  for (final type in ['checklist', 'faq', 'tabs', 'recipe']) {
    testWidgets(
      '$type edits survive disposal through the saved message state',
      (tester) async {
        final db = createTestDatabase();
        addTearDown(db.close);
        final conversation = await insertTestConversation(db);
        final message = await insertTestMessage(
          db,
          conversationId: conversation.id,
        );
        final source = jsonEncode({'type': type, ...mediaExamples[type]!});
        Future<void> mount() async {
          await tester.pumpWidget(
            createTestApp(
              overrides: [databaseProvider.overrideWithValue(db)],
              child: Scaffold(
                body: SingleChildScrollView(
                  child: UiAwareMarkdown(
                    messageId: message.id,
                    text: '```ui\n$source\n```',
                    markdownBuilder: Text.new,
                  ),
                ),
              ),
            ),
          );
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 40)),
          );
          await tester.pumpAndSettle();
        }

        await mount();
        switch (type) {
          case 'checklist':
            expect(find.text('1 / 2'), findsOneWidget);
            await tester.tap(find.byKey(const ValueKey('checklist-1')));
          case 'faq':
            expect(
              tester.widget<UiInlineAnswer>(find.byType(UiInlineAnswer)).text,
              '**Tenerife**',
            );
            await tester.tap(find.byKey(const ValueKey('faq-0')));
            await tester.tap(find.byKey(const ValueKey('faq-1')));
          case 'tabs':
            await tester.tap(find.byKey(const ValueKey('tab-1')));
          case 'recipe':
            await tester.tap(find.byKey(const ValueKey('servings-minus')));
        }
        await tester.pumpAndSettle();
        final container = ProviderScope.containerOf(
          tester.element(find.byType(UiAwareMarkdown)),
        );
        await tester.runAsync(
          () => container.read(uiBlockStateWriterProvider).flush(),
        );
        await tester.pumpWidget(const SizedBox());
        await mount();
        switch (type) {
          case 'checklist':
            expect(find.text('2 / 2'), findsOneWidget);
          case 'faq':
            expect(
              tester.widget<UiInlineAnswer>(find.byType(UiInlineAnswer)).text,
              'October',
            );
          case 'tabs':
            expect(
              tester.widget<UiInlineAnswer>(find.byType(UiInlineAnswer)).text,
              'Take a taxi',
            );
          case 'recipe':
            expect(find.text('3'), findsOneWidget);
            expect(find.text('~2'), findsOneWidget);
        }
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox());
      },
    );
  }

  testWidgets(
    'links use the existing external link opener and truthful domain',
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
      final source = {
        'type': 'links',
        'items': [
          {
            'title': 'Source',
            'url': 'https://example.org/read',
            'domain': 'spoof.invalid',
          },
        ],
      };
      await tester.pumpWidget(
        createTestApp(
          overrides: const [],
          child: Scaffold(
            body: UiBlockView(block: parseUiBlock(jsonEncode(source))),
          ),
        ),
      );
      expect(find.text('example.org'), findsOneWidget);
      expect(find.text('spoof.invalid'), findsNothing);
      await tester.tap(
        find.byKey(const ValueKey('link-https://example.org/read')),
      );
      await tester.pumpAndSettle();
      expect(launched, ['https://example.org/read']);
    },
  );

  testWidgets('event calendar button uses the existing handoff', (
    tester,
  ) async {
    var shares = 0;
    // The provider seam keeps platform dialogs and private writes out of this test.
    final handoff = _FakeHandoff(() => shares++);
    await tester.pumpWidget(
      createTestApp(
        overrides: [eventCalendarHandoffProvider.overrideWithValue(handoff)],
        child: Scaffold(
          body: UiBlockView(
            block: parseUiBlock(
              jsonEncode({'type': 'event', ...mediaExamples['event']!}),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.byKey(const ValueKey('event-calendar')));
    await tester.pumpAndSettle();
    expect(shares, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'gallery loads only on consent; hidden images reach E8 Save/Share',
    (tester) async {
      final loader = MediaTestLoader();
      final images = List.generate(
        6,
        (i) => {'url': 'https://example.org/$i.png', 'caption': 'Coast $i'},
      );
      await tester.pumpWidget(
        createTestApp(
          overrides: [chatImageLoaderProvider.overrideWithValue(loader)],
          child: Scaffold(
            body: UiBlockView(
              block: parseUiBlock(
                jsonEncode({'type': 'gallery', 'images': images}),
              ),
            ),
          ),
        ),
      );
      expect(loader.calls, isEmpty);
      expect(find.text('+3'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('gallery-2')));
      await tester.pumpAndSettle();
      expect(loader.calls, isEmpty);
      expect(find.text('4 / 6'), findsOneWidget);
      await tester.tap(
        find.byKey(
          const ValueKey(
            'assistant-remote-image-load:https://example.org/3.png',
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(loader.calls, ['https://example.org/3.png']);
      expect(find.byType(FullScreenImageView), findsOneWidget);
      expect(
        find.byKey(const ValueKey('full-screen-image-save')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('full-screen-image-share')),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('gallery retains Markdown image errors and retry', (
    tester,
  ) async {
    final loader = MediaTestLoader()..fail = true;
    await tester.pumpWidget(
      createTestApp(
        overrides: [chatImageLoaderProvider.overrideWithValue(loader)],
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
    final load = find.byKey(
      const ValueKey(
        'assistant-remote-image-load:https://example.org/coast.png',
      ),
    );
    await tester.tap(load);
    await tester.pumpAndSettle();
    expect(find.text('Failed to load image'), findsOneWidget);
    loader.fail = false;
    await tester.tap(load);
    await tester.pumpAndSettle();
    expect(find.byType(FullScreenImageView), findsOneWidget);
    expect(loader.calls, hasLength(2));
    await tester.pumpWidget(const SizedBox());
  });
}

class _FakeHandoff extends EventCalendarHandoff {
  _FakeHandoff(this.called)
    : super(
        cacheDirectory: () => throw UnimplementedError(),
        shareFile: (_, origin) async {},
        isCurrent: () => true,
      );
  final VoidCallback called;
  @override
  Future<void> share(dynamic event, {Rect origin = Rect.zero}) async =>
      called();
}
