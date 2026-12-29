// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/agent/data/providers/agent_runtime_provider.dart';
import 'package:unboundchat/features/agent/data/runtime/agent_runtime_api.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart'
    show chatNowProvider;
import 'package:unboundchat/features/chat/presentation/widgets/bubbles/text_bubble.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_message_history.dart';
import 'package:unboundchat/features/chat/presentation/widgets/runtime_v2_streaming_answer.dart';
import 'package:unboundchat/features/hermes/hermes_rich_message.dart';
import 'package:unboundchat/features/hermes/hermes_missed_messages_provider.dart';

import '../../fixtures/media_blocks.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';
import 'ui_blocks_fixtures.dart';

const _flight =
    '```ui\n{"type":"flight","number":"OU456",'
    '"from":{"code":"ZAG"},"to":{"code":"LHR"}}\n```';

String _block(Map<String, Object?> payload) =>
    '```ui\n${jsonEncode(payload)}\n```';

Widget _subject(
  String content, {
  TargetPlatform platform = TargetPlatform.android,
  Future<bool> Function(String)? onSend,
}) {
  final bubble = TextBubble.content(
    content: content,
    isUser: false,
    onUiBlockSend: onSend ?? (_) async => true,
  );
  return createTestApp(
    overrides: [
      chatNowProvider.overrideWithValue(DateTime(2026, 10, 19)),
      hermesMissedMessagesRepositoryProvider.overrideWithValue(null),
    ],
    theme: AppTheme.light.copyWith(platform: platform),
    child: Scaffold(
      body: SingleChildScrollView(child: SizedBox(width: 360, child: bubble)),
    ),
  );
}

void main() {
  final copies = <String>[];
  final launched = <String>[];
  const launcher = MethodChannel('plugins.flutter.io/url_launcher');
  setUp(() async {
    await initTestPreferences();
    PlatformUI.debugIsDesktopOverride = false;
    copies.clear();
    launched.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(launcher, (call) async {
          if (call.method == 'launch') {
            launched.add((call.arguments as Map)['url'] as String);
          }
          return true;
        });
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
          if (call.method == 'Clipboard.setData') {
            copies.add((call.arguments as Map)['text'] as String);
          }
          return null;
        });
  });
  tearDown(() {
    PlatformUI.debugIsDesktopOverride = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(launcher, null);
  });

  testWidgets(
    'local flight long press copies only the flight number',
    (tester) async {
      await tester.pumpWidget(_subject('Your flight:\n\n$_flight'));
      await tester.pumpAndSettle();
      await tester.longPress(find.text('OU456'));
      await tester.pumpAndSettle();

      expect(find.text('Copy'), findsOneWidget);
      final state = tester.state<SelectionAreaState>(
        find.ancestor(
          of: find.text('OU456'),
          matching: find.byType(SelectionArea),
        ),
      );
      expect(state.selectableRegion.selectionOverlay, isNotNull);
      expect(
        state.selectableRegion.selectionOverlay!.startHandlesVisible?.value ??
            true,
        isTrue,
      );
      expect(
        state.selectableRegion.selectionOverlay!.endHandlesVisible?.value ??
            true,
        isTrue,
      );
      for (final link in [
        state.selectableRegion.selectionOverlay!.startHandleLayerLink,
        state.selectableRegion.selectionOverlay!.endHandleLayerLink,
      ]) {
        expect(
          find.byWidgetPredicate(
            (widget) =>
                widget is CompositedTransformFollower && widget.link == link,
          ),
          findsOneWidget,
        );
      }
      await tester.tap(find.text('Copy'));
      await tester.pump();
      expect(copies, ['OU456']);
      expect(tester.takeException(), isNull);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );

  testWidgets('card links still open with one tap', (tester) async {
    const url = 'https://example.org/flight';
    await tester.pumpWidget(
      _subject(
        _block({
          'type': 'links',
          'items': [
            {'title': 'Flight details', 'url': url},
          ],
        }),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Flight details'));
    await tester.pumpAndSettle();
    expect(launched, [url]);
    expect(find.text('Copy'), findsNothing);

    launched.clear();
    await tester.pumpWidget(
      _subject(
        _block({
          'type': 'tabs',
          'tabs': [
            {'label': 'Guide', 'content': '[Read the guide]($url)'},
            {'label': 'Other', 'content': 'Other details'},
          ],
        }),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.textContaining('Read the guide', findRichText: true));
    await tester.pumpAndSettle();
    expect(launched, [url]);
  });

  testWidgets('checklist text and checkbox keep their one-tap toggle', (
    tester,
  ) async {
    await tester.pumpWidget(
      _subject(_block({'type': 'checklist', ...mediaExamples['checklist']!})),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('checklist-box-1')));
    await tester.pump();
    expect(find.text('2 / 2'), findsOneWidget);
    await tester.tap(find.text('Hat'));
    await tester.pump();
    expect(find.text('1 / 2'), findsOneWidget);
  });

  testWidgets('form field keeps editing selection and submit', (tester) async {
    final sent = <String>[];
    await tester.pumpWidget(
      _subject(
        _block({
          'type': 'form',
          'title': 'Passenger',
          'fields': [
            {'id': 'name', 'label': 'Name', 'kind': 'text'},
          ],
        }),
        onSend: (text) async {
          sent.add(text);
          return true;
        },
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byType(TextFormField));
    await tester.enterText(find.byType(TextFormField), 'Alpha bravo');
    await tester.pump();
    final edit = tester.state<EditableTextState>(find.byType(EditableText));
    await tester.longPressAt(
      tester.getTopLeft(find.byType(EditableText)) + const Offset(12, 10),
    );
    await tester.pumpAndSettle();
    expect(
      edit.textEditingValue.selection.textInside(edit.textEditingValue.text),
      'Alpha',
    );
    tester.testTextInput.enterText('Charlie');
    await tester.pump();
    expect(edit.textEditingValue.text, 'Charlie');
    await tester.tap(find.byType(FilledButton));
    await tester.pumpAndSettle();
    expect(sent, ['Passenger\nName: Charlie']);
    expect(tester.takeException(), isNull);
  });

  testWidgets('choice buttons and tab chips still take one tap', (
    tester,
  ) async {
    final sent = <String>[];
    await tester.pumpWidget(
      _subject(
        '```ui\n${uiBlockSources['choices']}\n```',
        onSend: (text) async {
          sent.add(text);
          return true;
        },
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Train'));
    await tester.pump();
    expect(sent, ['Show train options']);
    await tester.pumpWidget(
      _subject(_block({'type': 'tabs', ...mediaExamples['tabs']!})),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Comfort'));
    await tester.pump();
    expect(
      find.textContaining('Take a taxi', findRichText: true),
      findsOneWidget,
    );
  });

  testWidgets('calculator keeps field editing and slider dragging', (
    tester,
  ) async {
    await tester.pumpWidget(_subject('```ui\n${uiBlockSources['calc']}\n```'));
    await tester.pumpAndSettle();
    await tester.tap(find.byType(TextField));
    await tester.enterText(find.byType(TextField), '3');
    await tester.pump();
    expect(tester.widget<Slider>(find.byType(Slider)).value, 3);
    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pumpAndSettle();
    await tester.drag(find.byType(Slider), const Offset(60, 0));
    await tester.pumpAndSettle();
    expect(tester.widget<Slider>(find.byType(Slider)).value, greaterThan(3));
    expect(tester.takeException(), isNull);
  });

  testWidgets('gallery tap still opens its consent dialog', (tester) async {
    await tester.pumpWidget(
      _subject(_block({'type': 'gallery', ...mediaExamples['gallery']!})),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('gallery-0')));
    await tester.pumpAndSettle();
    expect(find.byType(Dialog), findsOneWidget);
    expect(
      find.byKey(
        const ValueKey(
          'assistant-remote-image-load:https://example.org/coast.png',
        ),
      ),
      findsOneWidget,
    );
    expect(launched, isEmpty);
  });

  testWidgets('place map still opens with one tap', (tester) async {
    await tester.pumpWidget(
      _subject(
        _block({
          'type': 'place',
          'name': 'Airport',
          'address': 'Zagreb Airport',
        }),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Map'));
    await tester.pumpAndSettle();
    expect(launched, hasLength(1));
    expect(launched.single, contains('Zagreb'));
    expect(tester.takeException(), isNull);
  });

  for (final platform in [
    TargetPlatform.android,
    TargetPlatform.iOS,
    TargetPlatform.windows,
  ]) {
    testWidgets('$platform streaming selection stays inside live card', (
      tester,
    ) async {
      PlatformUI.debugIsDesktopOverride = platform == TargetPlatform.windows;
      await tester.pumpWidget(_subject(_flight, platform: platform));
      await tester.pumpAndSettle();
      await tester.longPress(find.text('OU456'));
      await tester.pumpAndSettle();
      expect(find.text('Copy'), findsOneWidget);
      // Prose can grow without replacing the card or losing its selection.
      await tester.pumpWidget(
        _subject('$_flight\n\nMore text', platform: platform),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      // A changed block replaces its keyed subtree while the old handles exist.
      await tester.pumpWidget(
        _subject(_flight.replaceAll('OU456', 'OU789'), platform: platform),
      );
      await tester.pumpAndSettle();
      FocusManager.instance.primaryFocus?.unfocus();
      await tester.pump();
      expect(tester.takeException(), isNull);
      await tester.longPress(find.text('OU789'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Copy'));
      await tester.pump();
      expect(copies.last, 'OU789');
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });

    testWidgets('$platform Hermes card uses only its existing selection area', (
      tester,
    ) async {
      PlatformUI.debugIsDesktopOverride = platform == TargetPlatform.windows;
      final controller = HermesMessageHistoryController();
      addTearDown(controller.dispose);
      final message = buildTestMessage(
        role: MessageRole.assistant,
        content: 'Flight:\n\n$_flight',
      );
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            chatNowProvider.overrideWithValue(DateTime(2026, 10, 19)),
            hermesMissedMessagesRepositoryProvider.overrideWithValue(null),
          ],
          theme: AppTheme.light.copyWith(platform: platform),
          child: Scaffold(
            body: HermesMessageHistory(
              controller: controller,
              messages: [message],
              richMessages: [
                HermesConversationMessage(
                  message: message,
                  textFormat: HermesTextFormat.markdown,
                  reply: null,
                  reactions: const [],
                  relayBinding: null,
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(SelectionArea), findsOneWidget);
      expect(find.byType(SelectableText), findsNothing);
      await tester.longPress(find.text('OU456'));
      await tester.pumpAndSettle();
      await tester.tap(
        find.descendant(
          of: find.byType(AdaptiveTextSelectionToolbar),
          matching: find.text('Copy'),
        ),
      );
      await tester.pump();
      expect(copies.last, 'OU456');
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('table scrolls sideways and chat scrolls vertically', (
    tester,
  ) async {
    await tester.pumpWidget(
      _subject(
        '${_block({
          'type': 'table',
          'columns': List.generate(6, (i) => {'label': 'Column $i'}),
          'rows': List.generate(5, (i) => List.generate(6, (j) => 'Value $i $j')),
        })}\n\n${'Paragraph\n\n' * 60}',
      ),
    );
    await tester.pumpAndSettle();
    final horizontal = find.byWidgetPredicate(
      (widget) =>
          widget is Scrollable && widget.axisDirection == AxisDirection.right,
    );
    await tester.longPressAt(
      tester.getTopLeft(find.text('Value 0 0')) + const Offset(12, 10),
    );
    await tester.pumpAndSettle();
    expect(find.text('Copy'), findsOneWidget);
    final position = tester.state<ScrollableState>(horizontal).position;
    await tester.drag(horizontal, const Offset(-180, 0));
    await tester.pumpAndSettle();
    expect(position.pixels, greaterThan(0));
    final chat = find.byType(Scrollable).first;
    final chatPosition = tester.state<ScrollableState>(chat).position;
    await tester.dragFrom(const Offset(120, 450), const Offset(0, -250));
    await tester.pumpAndSettle();
    expect(chatPosition.pixels, greaterThan(0));
    expect(tester.takeException(), isNull);
  });

  testWidgets('live runtime card stays selectable while its answer grows', (
    tester,
  ) async {
    Future<void> pump(String text) async {
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            chatNowProvider.overrideWithValue(DateTime(2026, 10, 19)),
            runtimeTurnStateProvider(1).overrideWithValue(
              AsyncData(
                RuntimeTurnState(
                  conversationId: 1,
                  active: true,
                  runSyncId: 'flight-run',
                  streamingText: text,
                ),
              ),
            ),
          ],
          theme: AppTheme.light.copyWith(platform: TargetPlatform.android),
          child: const Scaffold(
            body: SingleChildScrollView(
              child: RuntimeV2StreamingAnswer(
                conversationId: 1,
                runSyncId: 'flight-run',
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    await pump(_flight);
    await tester.longPress(find.text('OU456'));
    await tester.pumpAndSettle();
    expect(find.text('Copy'), findsOneWidget);
    await pump('$_flight\n\nMore text');
    await tester.tap(find.text('Copy'));
    await tester.pump();
    expect(copies, ['OU456']);
    await tester.longPress(find.text('OU456'));
    await tester.pumpAndSettle();
    await pump(_flight.replaceAll('OU456', 'OU789'));
    expect(tester.takeException(), isNull);
    await tester.longPress(find.text('OU789'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Copy'));
    await tester.pump();
    expect(copies.last, 'OU789');
  });

  testWidgets('local card selection survives lazy row removal', (tester) async {
    final messages = List.generate(40, (i) => i);
    final scroll = ScrollController();
    addTearDown(scroll.dispose);
    Future<void> pump() async {
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            chatNowProvider.overrideWithValue(DateTime(2026, 10, 19)),
          ],
          theme: AppTheme.light.copyWith(platform: TargetPlatform.android),
          child: Scaffold(
            body: ListView.builder(
              controller: scroll,
              itemCount: messages.length,
              itemBuilder: (context, i) => TextBubble.content(
                key: ValueKey(messages[i]),
                content: _flight.replaceAll('OU456', 'OU${messages[i]}'),
                isUser: false,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    await pump();
    await tester.longPress(find.text('OU0'));
    await tester.pumpAndSettle();
    expect(find.text('Copy'), findsOneWidget);
    scroll.jumpTo(scroll.position.maxScrollExtent);
    await tester.pumpAndSettle();
    expect(find.text('OU0'), findsNothing);
    messages.removeAt(0);
    FocusManager.instance.primaryFocus?.unfocus();
    await pump();
    expect(tester.takeException(), isNull);
    for (final element in find.byType(Scrollable).evaluate()) {
      expect(
        find.ancestor(
          of: find.byWidget(element.widget),
          matching: find.byType(SelectionArea),
        ),
        findsNothing,
      );
    }
  });
}
