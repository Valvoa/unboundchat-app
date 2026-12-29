// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/accent_presets.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/app_icons.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/database/database.dart' show Message;
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_message_actions.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_message_history.dart';
import 'package:unboundchat/features/hermes/hermes_messenger.dart';
import 'package:unboundchat/features/hermes/hermes_prompt.dart';
import 'package:unboundchat/features/hermes/hermes_rich_message.dart';

import '../../helpers/test_app.dart';

const String _eyes = '\u{1F440}';
const String _tick = '\u{2705}';
const String _cross = '\u{274C}';

final DateTime _base = DateTime(2026, 9, 18, 22, 48);

Message _message(
  String content, {
  required int id,
  MessageRole role = MessageRole.user,
  DateTime? createdAt,
}) => Message(
  id: id,
  conversationId: 3,
  content: content,
  role: role,
  status: MessageStatus.sent,
  createdAt: createdAt ?? _base,
  webSearchUsed: false,
  localRevision: 1,
  pendingSync: false,
  isDeleted: false,
);

HermesConversationMessage _rich(
  String content, {
  required int id,
  MessageRole role = MessageRole.user,
  List<HermesReaction> reactions = const [],
  DateTime? createdAt,
  HermesPrompt? prompt,
  bool replyable = false,
}) => HermesConversationMessage(
  message: _message(content, id: id, role: role, createdAt: createdAt),
  textFormat: HermesTextFormat.plain,
  reply: null,
  reactions: reactions,
  relayBinding: replyable
      ? HermesRelayMessageBinding(relayMessageId: 'relay-$id')
      : null,
  prompt: prompt,
);

List<HermesReaction> _hermesReactions(List<String> emojis) => emojis
    .map(
      (emoji) =>
          HermesReaction(actor: HermesReactionActor.hermes, emoji: emoji),
    )
    .toList(growable: false);

HermesMessageDelivery _delivery(
  int id,
  HermesMessageDeliveryStatus status, {
  bool canRetry = false,
  bool canCancel = false,
}) => HermesMessageDelivery(
  localMessageId: id,
  status: status,
  canRetry: canRetry,
  canCancel: canCancel,
);

Widget _transcript(
  List<HermesConversationMessage> entries, {
  Map<int, HermesMessageDelivery> delivery = const {},
  Brightness brightness = Brightness.dark,
  bool canReply = false,
  ValueChanged<HermesConversationMessage>? onReply,
  Size size = const Size(412, 892),
}) => createTestApp(
  overrides: const [],
  theme: AppTheme.fromSeed(AccentPresets.defaultSeed, brightness),
  child: MediaQuery(
    data: MediaQueryData(size: size, disableAnimations: true),
    child: Scaffold(
      body: SizedBox(
        width: size.width,
        height: size.height,
        child: HermesMessageHistory(
          messages: entries.map((entry) => entry.message).toList(),
          richMessages: entries,
          deliveryByMessageId: delivery,
          canReply: canReply,
          onReply: onReply,
          controller: HermesMessageHistoryController(),
        ),
      ),
    ),
  ),
);

Finder _glyph(int id) => find.byKey(ValueKey('hermes-turn-signal-$id'));

Icon _glyphIcon(WidgetTester tester, int id) => tester.widget<Icon>(
  find.descendant(of: _glyph(id), matching: find.byType(Icon)),
);

void main() {
  setUp(initTestPreferences);

  testWidgets('a picked-up message folds the eyes into one muted glyph', (
    tester,
  ) async {
    await tester.pumpWidget(
      _transcript(
        [
          _rich('Offline test', id: 1, reactions: _hermesReactions([_eyes])),
        ],
        delivery: {1: _delivery(1, HermesMessageDeliveryStatus.sent)},
      ),
    );
    await tester.pumpAndSettle();

    // The complaint that started this: no round chip, no colour emoji.
    expect(
      find.byKey(const ValueKey('hermes-reaction-hermes-$_eyes')),
      findsNothing,
    );
    expect(find.text(_eyes), findsNothing);
    expect(_glyph(1), findsOneWidget);
    expect(_glyphIcon(tester, 1).icon, AppIcons.checkCheck);
    expect(tester.getSemantics(_glyph(1)).label, 'Hermes is working…');

    final context = tester.element(_glyph(1));
    expect(_glyphIcon(tester, 1).color, context.chroma.textDisabled);
  });

  testWidgets('a completed turn is an accent double check, failed is danger', (
    tester,
  ) async {
    await tester.pumpWidget(
      _transcript(
        [
          _rich('Done', id: 1, reactions: _hermesReactions([_tick])),
          _rich('Broken', id: 2, reactions: _hermesReactions([_cross])),
        ],
        delivery: {
          1: _delivery(1, HermesMessageDeliveryStatus.sent),
          2: _delivery(2, HermesMessageDeliveryStatus.sent),
        },
      ),
    );
    await tester.pumpAndSettle();

    final chroma = tester.element(_glyph(1)).chroma;
    expect(_glyphIcon(tester, 1).icon, AppIcons.checkCheck);
    expect(_glyphIcon(tester, 1).color, chroma.accent);
    expect(tester.getSemantics(_glyph(1)).label, 'Hermes finished this');

    expect(_glyphIcon(tester, 2).icon, AppIcons.warning);
    expect(_glyphIcon(tester, 2).color, chroma.danger);
    expect(
      tester.getSemantics(_glyph(2)).label,
      'Hermes could not finish this',
    );

    // "Sent" as a word under every message is what the glyph replaced.
    expect(find.byKey(const ValueKey('hermes-delivery-1')), findsNothing);
    expect(find.text('Sent'), findsNothing);
  });

  testWidgets('delivery drives the glyph while the message is still ours', (
    tester,
  ) async {
    await tester.pumpWidget(
      _transcript(
        [
          _rich('Queued', id: 1),
          _rich('Sending', id: 2),
          _rich('Sent', id: 3),
          // A stale pick-up from an earlier attempt must not outrank the fact
          // that this copy has not left the device yet.
          _rich('Requeued', id: 4, reactions: _hermesReactions([_eyes])),
        ],
        delivery: {
          1: _delivery(1, HermesMessageDeliveryStatus.queued),
          2: _delivery(2, HermesMessageDeliveryStatus.sending),
          3: _delivery(3, HermesMessageDeliveryStatus.sent),
          4: _delivery(4, HermesMessageDeliveryStatus.queued),
        },
      ),
    );
    await tester.pumpAndSettle();

    expect(_glyphIcon(tester, 1).icon, AppIcons.schedule);
    expect(tester.getSemantics(_glyph(1)).label, 'Queued');
    expect(_glyphIcon(tester, 2).icon, AppIcons.schedule);
    expect(tester.getSemantics(_glyph(2)).label, 'Sending');
    expect(_glyphIcon(tester, 3).icon, AppIcons.check);
    expect(tester.getSemantics(_glyph(3)).label, 'Sent');
    expect(_glyphIcon(tester, 4).icon, AppIcons.schedule);
  });

  testWidgets('failure delivery states keep their words and their buttons', (
    tester,
  ) async {
    final retries = <int>[];
    final cancels = <int>[];
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: Scaffold(
          body: HermesMessageHistory(
            messages: const [],
            richMessages: [
              _rich('Not sent', id: 1, reactions: _hermesReactions([_eyes])),
            ],
            deliveryByMessageId: {
              1: _delivery(
                1,
                HermesMessageDeliveryStatus.notSent,
                canRetry: true,
                canCancel: true,
              ),
            },
            onRetry: retries.add,
            onCancel: cancels.add,
            controller: HermesMessageHistoryController(),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Not sent'), findsWidgets);
    expect(find.byKey(const ValueKey('hermes-delivery-1')), findsOneWidget);
    expect(find.byKey(const ValueKey('hermes-retry-1')), findsOneWidget);
    expect(find.byKey(const ValueKey('hermes-cancel-1')), findsOneWidget);
    // No contradictory tick beside an honest failure.
    expect(_glyph(1), findsNothing);

    await tester.tap(find.byKey(const ValueKey('hermes-retry-1')));
    await tester.pumpAndSettle();
    expect(retries, [1]);
  });

  testWidgets('an unknown emoji and a Hermes reaction still render as chips', (
    tester,
  ) async {
    await tester.pumpWidget(
      _transcript([
        // On Hermes' own message even the stock vocabulary stays a chip: the
        // relay never sets it there, so it is somebody's real reaction.
        _rich(
          'Answer',
          id: 1,
          role: MessageRole.assistant,
          reactions: _hermesReactions([_tick]),
        ),
        _rich('Mine', id: 2, reactions: _hermesReactions(['\u{2665}', _eyes])),
      ]),
    );
    await tester.pumpAndSettle();

    expect(
      find.byKey(const ValueKey('hermes-reaction-hermes-$_tick')),
      findsOneWidget,
    );
    expect(_glyph(1), findsNothing);
    expect(
      find.byKey(const ValueKey('hermes-reaction-hermes-\u{2665}')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('hermes-reaction-hermes-$_eyes')),
      findsNothing,
    );
  });

  testWidgets('a chip stays inert across frames when tapped', (tester) async {
    final replies = <int>[];
    await tester.pumpWidget(
      _transcript(
        [
          _rich(
            'Answer',
            id: 1,
            role: MessageRole.assistant,
            reactions: _hermesReactions(['\u{2665}']),
            replyable: true,
          ),
        ],
        canReply: true,
        onReply: (entry) => replies.add(entry.message.id),
      ),
    );
    await tester.pumpAndSettle();

    final chip = find.byKey(const ValueKey('hermes-reaction-hermes-\u{2665}'));
    await tester.tap(chip);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(replies, isEmpty);

    await tester.tap(find.byKey(const ValueKey('hermes-reply-1')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(replies, [1]);
    expect(tester.takeException(), isNull);
  });

  testWidgets('the owner gets Copy and Share, never Reply to themselves', (
    tester,
  ) async {
    await tester.pumpWidget(
      _transcript(
        [
          _rich('Mine', id: 1, replyable: true),
          _rich('Hermes', id: 2, role: MessageRole.assistant, replyable: true),
        ],
        canReply: true,
        onReply: (_) {},
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('hermes-copy-1')), findsOneWidget);
    expect(find.byKey(const ValueKey('hermes-share-text-1')), findsOneWidget);
    expect(find.byKey(const ValueKey('hermes-reply-1')), findsNothing);
    expect(find.byKey(const ValueKey('hermes-reply-2')), findsOneWidget);
  });

  testWidgets('a prompt card carries no action row of its own', (tester) async {
    final prompt = HermesPrompt(
      body: 'Allow the exact authenticated operation?',
      promptId: 'abcdef.12345678',
      kind: HermesPromptKind.approval,
      options: const [
        HermesPromptOption(id: 'once', label: 'Allow Once'),
        HermesPromptOption(id: 'deny', label: 'Deny'),
      ],
      state: HermesPromptState.open,
      ownerEvidence: HermesPromptOwnerEvidence.matching,
      selectedOptionId: null,
    );
    await tester.pumpWidget(
      _transcript([
        _rich(
          'Allow the exact authenticated operation?',
          id: 1,
          role: MessageRole.assistant,
          prompt: prompt,
        ),
      ]),
    );
    await tester.pumpAndSettle();

    expect(find.byType(HermesMessageActions), findsNothing);
    expect(find.text('Allow Once'), findsOneWidget);
  });

  group('sender grouping', () {
    List<HermesConversationMessage> run(List<Duration> offsets) => [
      for (var index = 0; index < offsets.length; index++)
        _rich(
          'Part ${index + 1}',
          id: index + 1,
          role: MessageRole.assistant,
          createdAt: _base.add(offsets[index]),
        ),
    ];

    testWidgets('three messages inside the window announce Hermes once', (
      tester,
    ) async {
      await tester.pumpWidget(
        _transcript(
          run(const [
            Duration.zero,
            Duration(minutes: 2),
            Duration(minutes: 4, seconds: 59),
          ]),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Hermes'), findsOneWidget);
    });

    testWidgets('a six-minute pause starts a new block', (tester) async {
      await tester.pumpWidget(
        _transcript(
          run(const [
            Duration.zero,
            Duration(minutes: 2),
            Duration(minutes: 8),
          ]),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Hermes'), findsNWidgets(2));
    });

    testWidgets('a new day starts a new block however close the clock is', (
      tester,
    ) async {
      await tester.pumpWidget(
        _transcript([
          _rich(
            'Yesterday',
            id: 1,
            role: MessageRole.assistant,
            createdAt: DateTime(2026, 9, 18, 23, 59),
          ),
          _rich(
            'Today',
            id: 2,
            role: MessageRole.assistant,
            createdAt: DateTime(2026, 9, 19, 0, 1),
          ),
        ]),
      );
      await tester.pumpAndSettle();

      expect(find.text('Hermes'), findsNWidgets(2));
    });

    testWidgets('the owner speaking in between breaks the block', (
      tester,
    ) async {
      await tester.pumpWidget(
        _transcript([
          _rich('Part 1', id: 1, role: MessageRole.assistant, createdAt: _base),
          _rich(
            'Mine',
            id: 2,
            createdAt: _base.add(const Duration(minutes: 1)),
          ),
          _rich(
            'Part 2',
            id: 3,
            role: MessageRole.assistant,
            createdAt: _base.add(const Duration(minutes: 2)),
          ),
        ]),
      );
      await tester.pumpAndSettle();

      expect(find.text('Hermes'), findsNWidgets(2));
    });

    test('the rule itself, without a widget tree', () {
      Message at(Duration offset, {MessageRole role = MessageRole.assistant}) =>
          _message('x', id: 1, role: role, createdAt: _base.add(offset));

      expect(
        hermesShowsSenderHeader(
          message: at(const Duration(minutes: 1)),
          older: null,
          startsDay: true,
        ),
        isTrue,
      );
      expect(
        hermesShowsSenderHeader(
          message: at(const Duration(minutes: 1)),
          older: at(Duration.zero),
          startsDay: false,
        ),
        isFalse,
      );
      expect(
        hermesShowsSenderHeader(
          message: at(const Duration(minutes: 5)),
          older: at(Duration.zero),
          startsDay: false,
        ),
        isFalse,
      );
      expect(
        hermesShowsSenderHeader(
          message: at(const Duration(minutes: 5, seconds: 1)),
          older: at(Duration.zero),
          startsDay: false,
        ),
        isTrue,
      );
      expect(
        hermesShowsSenderHeader(
          message: at(const Duration(minutes: 1)),
          older: at(Duration.zero, role: MessageRole.user),
          startsDay: false,
        ),
        isTrue,
      );
      expect(
        hermesShowsSenderHeader(
          message: at(Duration.zero, role: MessageRole.user),
          older: null,
          startsDay: true,
        ),
        isFalse,
      );
    });
  });
}
