// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/features/chat/data/providers/chat_utility_providers.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/widgets/interactive.dart';
import 'package:unboundchat/features/chat/presentation/widgets/bubbles/message_actions.dart';
import 'package:unboundchat/features/chat/data/repositories/message_repository_impl.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';
import '../../helpers/test_provider_overrides.dart';

class _Clipboard extends Mock implements ChatClipboardController {}

void main() {
  group('MessageActions history actions', () {
    late AppDatabase db;
    late Conversation conversation;
    late List<Override> overrides;

    setUp(() async {
      final result = createTestOverrides();
      db = result.db;
      overrides = result.overrides;
      conversation = await insertTestConversation(db, title: 'Actions');
    });

    tearDown(() => db.close());

    testWidgets(
      'Copy retains unfinished visual source after a terminal status',
      (tester) async {
        const source = 'Before\n```ui\n{"type":"stats",';
        final clipboard = _Clipboard();
        when(
          () => clipboard.copyAsRichText(any()),
        ).thenAnswer((_) async => true);
        await tester.pumpWidget(
          createTestApp(
            overrides: [
              ...overrides,
              chatClipboardControllerProvider.overrideWithValue(clipboard),
            ],
            child: Scaffold(
              body: Builder(
                builder: (context) => MessageActions(
                  message: buildTestMessage(
                    content: source,
                    status: MessageStatus.interrupted,
                    role: MessageRole.assistant,
                  ),
                  colorScheme: Theme.of(context).colorScheme,
                  isUser: false,
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('Copy'));
        await tester.pumpAndSettle();
        verify(() => clipboard.copyAsRichText(source)).called(1);
        await tester.pumpWidget(const SizedBox());
      },
    );

    testWidgets('assistant visual copy and every share format are readable', (
      tester,
    ) async {
      const source =
          '```ui\n{"type":"stats","items":[{"label":"https://example.com/image.png","value":"12"}]}\n```';
      final message = await insertTestMessage(
        db,
        conversationId: conversation.id,
        role: MessageRole.assistant,
        content: source,
      );
      final clipboard = _Clipboard();
      when(() => clipboard.copyAsRichText(any())).thenAnswer((_) async => true);
      when(() => clipboard.copyPlainText(any())).thenAnswer((_) async {});
      final shares = <MethodCall>[];
      const channel = MethodChannel('dev.fluttercommunity.plus/share');
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
        call,
      ) async {
        shares.add(call);
        return 'dev.fluttercommunity.plus/share/success';
      });
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          channel,
          null,
        ),
      );
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            ...overrides,
            chatClipboardControllerProvider.overrideWithValue(clipboard),
          ],
          child: Scaffold(
            body: Builder(
              builder: (context) => MessageActions(
                message: message,
                colorScheme: Theme.of(context).colorScheme,
                isUser: false,
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Copy'));
      await tester.pumpAndSettle();
      verify(
        () => clipboard.copyAsRichText('https://example.com/image.png: 12'),
      ).called(1);
      for (final label in ['Copy text', 'Copy as Markdown', 'More…']) {
        await tester.tap(find.text('Share'));
        await tester.pumpAndSettle();
        await tester.tap(find.text(label));
        await tester.pumpAndSettle();
      }
      verify(
        () => clipboard.copyPlainText('https://example.com/image.png: 12'),
      ).called(2);
      expect(
        (shares.single.arguments as Map)['text'],
        'https://example.com/image.png: 12',
      );
      expect((await db.select(db.messages).getSingle()).content, source);
      const table =
          '```ui\n{"type":"table","columns":[{"label":"Name"},{"label":"N"}],"rows":[["A",2]]}\n```';
      for (final isUser in [false, true]) {
        await tester.pumpWidget(
          createTestApp(
            overrides: [
              ...overrides,
              chatClipboardControllerProvider.overrideWithValue(clipboard),
            ],
            child: Scaffold(
              body: Builder(
                builder: (context) => MessageActions(
                  message: message.copyWith(content: table),
                  isUser: isUser,
                  colorScheme: Theme.of(context).colorScheme,
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('Share'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Copy as Markdown'));
        await tester.pumpAndSettle();
        verify(
          () => clipboard.copyPlainText(
            isUser ? table : '| Name | N |\n| --- | --- |\n| A | 2 |',
          ),
        ).called(1);
      }
    });

    testWidgets('Share copies rendered text or the Markdown source', (
      tester,
    ) async {
      const source = '**bold**\n- one\n- two\n```dart\nprint(1);\n```';
      final message = await insertTestMessage(
        db,
        conversationId: conversation.id,
        content: source,
      );
      final copied = <String>[];
      final shares = <MethodCall>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') {
            copied.add((call.arguments as Map)['text'] as String);
          }
          return null;
        },
      );
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('dev.fluttercommunity.plus/share'),
        (call) async {
          shares.add(call);
          return 'dev.fluttercommunity.plus/share/success';
        },
      );
      addTearDown(() {
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        );
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          const MethodChannel('dev.fluttercommunity.plus/share'),
          null,
        );
      });
      await tester.pumpWidget(
        createTestApp(
          overrides: overrides,
          child: Scaffold(
            body: Builder(
              builder: (context) => MessageActions(
                message: message,
                colorScheme: Theme.of(context).colorScheme,
                isUser: true,
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Share'));
      await tester.pumpAndSettle();
      expect(find.text('Copy text'), findsOneWidget);
      expect(find.text('Copy as Markdown'), findsOneWidget);
      expect(find.text('More…'), findsOneWidget);
      expect(shares, isEmpty);
      for (final label in ['Copy text', 'Copy as Markdown', 'More…']) {
        final tile = find.byWidgetPredicate(
          (widget) => widget is Interactive && widget.semanticLabel == label,
        );
        expect(tile, findsOneWidget);
        expect(tester.getSize(tile).height, greaterThanOrEqualTo(44));
      }

      await tester.tap(find.text('Copy text'));
      await tester.pumpAndSettle();
      expect(copied, ['bold\n\n• one\n• two\n\nprint(1);']);
      expect(find.text('Copied to clipboard'), findsWidgets);

      await tester.tap(find.text('Share'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Copy as Markdown'));
      await tester.pumpAndSettle();
      expect(copied, ['bold\n\n• one\n• two\n\nprint(1);', source]);

      await tester.tap(find.text('Share'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('More…'));
      await tester.pumpAndSettle();
      expect(shares, hasLength(1));
      expect(shares.single.method, 'share');
      final arguments = shares.single.arguments as Map;
      expect(arguments['text'], source);
      expect(arguments['originWidth'], greaterThan(0));
      expect(arguments['originHeight'], greaterThan(0));
    });

    testWidgets('Share keeps the old clean image text for plain copy', (
      tester,
    ) async {
      const source = 'Look here\n![image](https://example.com/image.png)';
      final message = await insertTestMessage(
        db,
        conversationId: conversation.id,
        content: source,
      );
      final copied = <String>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') {
            copied.add((call.arguments as Map)['text'] as String);
          }
          return null;
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        ),
      );
      await tester.pumpWidget(
        createTestApp(
          overrides: overrides,
          child: Scaffold(
            body: Builder(
              builder: (context) => MessageActions(
                message: message,
                colorScheme: Theme.of(context).colorScheme,
                isUser: true,
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Share'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Copy text'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Share'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Copy as Markdown'));
      await tester.pumpAndSettle();
      expect(copied, ['Look here', source]);
    });

    testWidgets('assistant Share copies rendered text', (tester) async {
      final message = await insertTestMessage(
        db,
        conversationId: conversation.id,
        content: '**answer**',
        role: MessageRole.assistant,
      );
      final copied = <String>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') {
            copied.add((call.arguments as Map)['text'] as String);
          }
          return null;
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        ),
      );
      await tester.pumpWidget(
        createTestApp(
          overrides: overrides,
          child: Scaffold(
            body: Builder(
              builder: (context) => MessageActions(
                message: message,
                colorScheme: Theme.of(context).colorScheme,
                isUser: false,
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Share'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Copy text'));
      await tester.pumpAndSettle();
      expect(copied, ['answer']);
    });

    testWidgets('user chips follow visual Tab order and Edit accepts Enter', (
      tester,
    ) async {
      final message = await insertTestMessage(
        db,
        conversationId: conversation.id,
        content: 'Keyboard prompt',
      );
      var edits = 0;
      await tester.pumpWidget(
        createTestApp(
          overrides: overrides,
          child: Scaffold(
            body: Builder(
              builder: (context) => MessageActions(
                message: message,
                colorScheme: Theme.of(context).colorScheme,
                isUser: true,
                onEdit: () => edits++,
              ),
            ),
          ),
        ),
      );

      final chips = find.descendant(
        of: find.byType(MessageActions),
        matching: find.byType(Interactive),
      );
      expect(chips, findsNWidgets(4));
      for (var i = 0; i < 4; i++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pump();
        final decoration = tester.widget<AnimatedContainer>(
          find
              .descendant(
                of: chips.at(i),
                matching: find.byType(AnimatedContainer),
              )
              .first,
        );
        expect((decoration.decoration as BoxDecoration).boxShadow, isNotEmpty);
        if (i == 0) {
          await tester.sendKeyEvent(LogicalKeyboardKey.enter);
          expect(edits, 1);
        }
      }
    });

    testWidgets(
      'assistant chips follow visual Tab order and Retry accepts Space',
      (tester) async {
        final message = await insertTestMessage(
          db,
          conversationId: conversation.id,
          content: 'Keyboard answer',
          role: MessageRole.assistant,
        );
        var regenerations = 0;
        await tester.pumpWidget(
          createTestApp(
            overrides: overrides,
            child: Scaffold(
              body: Builder(
                builder: (context) => MessageActions(
                  message: message,
                  colorScheme: Theme.of(context).colorScheme,
                  isUser: false,
                  onRegenerate: () => regenerations++,
                ),
              ),
            ),
          ),
        );

        final chips = find.descendant(
          of: find.byType(MessageActions),
          matching: find.byType(Interactive),
        );
        expect(chips, findsNWidgets(6));
        for (var i = 0; i < 6; i++) {
          await tester.sendKeyEvent(LogicalKeyboardKey.tab);
          await tester.pump();
          final decoration = tester.widget<AnimatedContainer>(
            find
                .descendant(
                  of: chips.at(i),
                  matching: find.byType(AnimatedContainer),
                )
                .first,
          );
          expect(
            (decoration.decoration as BoxDecoration).boxShadow,
            isNotEmpty,
          );
          if (i == 0) {
            await tester.sendKeyEvent(LogicalKeyboardKey.space);
            expect(regenerations, 1);
          }
        }
      },
    );

    testWidgets('user message exposes semantic Edit action when enabled', (
      tester,
    ) async {
      final message = await insertTestMessage(
        db,
        conversationId: conversation.id,
        content: 'Editable prompt',
      );
      var edits = 0;

      await tester.pumpWidget(
        createTestApp(
          overrides: overrides,
          child: Scaffold(
            body: Builder(
              builder: (context) => MessageActions(
                message: message,
                colorScheme: Theme.of(context).colorScheme,
                isUser: true,
                onEdit: () => edits++,
              ),
            ),
          ),
        ),
      );

      expect(
        find.byWidgetPredicate(
          (widget) => widget is Semantics && widget.properties.label == 'Edit',
        ),
        findsOneWidget,
      );
      expect(find.text('Regenerate'), findsNothing);
      await tester.tap(find.text('Edit'));
      await tester.pump();
      expect(edits, 1);
    });

    testWidgets(
      'assistant message exposes semantic Regenerate action when enabled',
      (tester) async {
        final message = await insertTestMessage(
          db,
          conversationId: conversation.id,
          content: 'Generated response',
          role: MessageRole.assistant,
        );
        var regenerations = 0;

        await tester.pumpWidget(
          createTestApp(
            overrides: overrides,
            child: Scaffold(
              body: Builder(
                builder: (context) => MessageActions(
                  message: message,
                  colorScheme: Theme.of(context).colorScheme,
                  isUser: false,
                  onRegenerate: () => regenerations++,
                ),
              ),
            ),
          ),
        );

        expect(
          find.byWidgetPredicate(
            (widget) =>
                widget is Semantics && widget.properties.label == 'Regenerate',
          ),
          findsOneWidget,
        );
        expect(find.text('Edit'), findsNothing);
        await tester.tap(find.text('Regenerate'));
        await tester.pump();
        expect(regenerations, 1);
      },
    );

    testWidgets('history actions stay hidden without safe callbacks', (
      tester,
    ) async {
      final message = await insertTestMessage(
        db,
        conversationId: conversation.id,
        content: 'Read only',
      );

      await tester.pumpWidget(
        createTestApp(
          overrides: overrides,
          child: Scaffold(
            body: Builder(
              builder: (context) => MessageActions(
                message: message,
                colorScheme: Theme.of(context).colorScheme,
                isUser: true,
              ),
            ),
          ),
        ),
      );

      expect(find.text('Edit'), findsNothing);
      expect(find.text('Regenerate'), findsNothing);
      expect(find.text('Copy'), findsOneWidget);
    });

    for (final state in ['legacy', 'exact', 'ordinary', 'pending']) {
      testWidgets('$state response cost keeps its accuracy label', (
        tester,
      ) async {
        final message = await insertTestMessage(
          db,
          conversationId: conversation.id,
          role: MessageRole.assistant,
          requestMetadata: state == 'ordinary'
              ? null
              : '{"agentRunSyncId":"run-1"}',
        );
        final repository = MessageRepositoryImpl(db);
        if (state == 'exact') {
          await repository.settleAgentCost(message.id, 'generation-1', 0.25);
        } else if (state == 'pending') {
          await repository.holdAgentCost(message.id, 'generation-1', null);
        } else {
          await repository.updateCost(message.id, 0.25);
        }
        final current = await repository.getMessage(message.id);
        await tester.pumpWidget(
          createTestApp(
            overrides: overrides,
            child: Scaffold(
              body: Builder(
                builder: (context) => MessageActions(
                  message: current!,
                  colorScheme: Theme.of(context).colorScheme,
                  isUser: false,
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.text('Info'));
        await tester.pumpAndSettle();
        expect(
          find.text(
            state == 'legacy'
                ? '≈ \$0.250000'
                : state == 'pending'
                ? 'Cost pending'
                : '\$0.250000',
          ),
          findsOneWidget,
        );
        const explanation =
            'Cost split for this older message is approximate; the total is exact.';
        expect(
          find.byTooltip(explanation),
          state == 'legacy' ? findsOneWidget : findsNothing,
        );
        if (state == 'legacy') {
          expect(
            find.byWidgetPredicate(
              (widget) =>
                  widget is Semantics &&
                  widget.properties.label?.contains(explanation) == true,
            ),
            findsOneWidget,
          );
        }
      });
    }
  });
}
