// SPDX-License-Identifier: MIT
import 'package:unboundchat/features/hermes/data/hermes_simple_mode_notice_store.dart';
import 'package:drift/drift.dart' show Value;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:unboundchat/core/database/database.dart'
    show ConversationsCompanion, Message;
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_message_day.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_message_history.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_unread_divider.dart';

import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart'
    show chatClockProvider;

import 'package:unboundchat/shared/widgets/app_canvas.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/hermes_send_fixture.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';
import 'helpers/hermes_rich_interaction_fixture.dart';
import 'helpers/hermes_rich_message_fixture.dart';

/// The reading moment every transcript in this file is measured against.
final DateTime _readThrough = DateTime(2026, 9, 18, 10, 30);

Message _entry(
  int id, {
  required MessageRole role,
  required DateTime createdAt,
  String? content,
}) => buildTestMessage(
  id: id,
  role: role,
  createdAt: createdAt,
  content: content ?? 'Message $id',
);

Widget _transcript(
  List<Message> messages, {
  DateTime? unreadSince,
  bool hasMoreOlder = false,
  String? statusNotice,
  HermesMessageHistoryController? controller,
  Locale locale = const Locale('en'),
  double textScale = 1,
}) => createTestApp(
  overrides: const [],
  locale: locale,
  child: Builder(
    builder: (context) => MediaQuery(
      data: MediaQuery.of(
        context,
      ).copyWith(textScaler: TextScaler.linear(textScale)),
      child: Scaffold(
        body: HermesMessageHistory(
          messages: messages,
          controller: controller ?? HermesMessageHistoryController(),
          unreadSince: unreadSince,
          statusNotice: statusNotice,
          hasMoreOlder: hasMoreOlder,
          onLoadOlder: hasMoreOlder ? () {} : null,
        ),
      ),
    ),
  ),
);

Finder _divider() => find.byType(HermesUnreadDivider);

/// A short transcript: two messages read, three Hermes replies unread.
List<Message> _twoReadThreeUnread() => <Message>[
  _entry(
    1,
    role: MessageRole.assistant,
    createdAt: _readThrough.subtract(const Duration(minutes: 20)),
    content: 'Read one',
  ),
  _entry(
    2,
    role: MessageRole.user,
    createdAt: _readThrough.subtract(const Duration(minutes: 10)),
    content: 'Read two',
  ),
  _entry(
    3,
    role: MessageRole.assistant,
    createdAt: _readThrough.add(const Duration(minutes: 1)),
    content: 'Unread one',
  ),
  _entry(
    4,
    role: MessageRole.assistant,
    createdAt: _readThrough.add(const Duration(minutes: 2)),
    content: 'Unread two',
  ),
  _entry(
    5,
    role: MessageRole.assistant,
    createdAt: _readThrough.add(const Duration(minutes: 3)),
    content: 'Unread three',
  ),
];

/// The relay clock of one fixture message, which is also the clock
/// `conversation.updatedAt` and `lastReadAt` are kept on.
DateTime _readMarkOf(HermesRichTestFixture fixture, String relayMessageId) =>
    fixture.richMessages
        .firstWhere(
          (entry) => entry.relayBinding?.relayMessageId == relayMessageId,
        )
        .message
        .createdAt;

/// Tears the screen down inside the test so the transcript's drift
/// subscriptions get the extra frame their close timer needs.
Future<void> _disposeScreen(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump(const Duration(milliseconds: 1));
}

/// Pretends the reader last left this conversation at [relayMessageId].
Future<void> _seedReadMark(
  HermesRichTestFixture fixture,
  String relayMessageId,
) =>
    (fixture.db.update(
      fixture.db.conversations,
    )..where((row) => row.id.equals(fixture.conversation.id))).write(
      ConversationsCompanion(
        lastReadAt: Value(_readMarkOf(fixture, relayMessageId)),
      ),
    );

void main() {
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));
  // Divider checks start after the one-time disclosure was acknowledged.
  setUp(
    () => initTestPreferences(
      values: {HermesSimpleModeNoticeStore.storageKey: true},
    ),
  );
  setUpAll(loadDesignGoldenFonts);

  for (final brightness in Brightness.values) {
    testWidgets('unread opening renders in ${brightness.name}', (tester) async {
      prepareDesignGoldenViewport(tester, DesignGoldenFormFactor.mobile);
      await pumpDesignGolden(
        tester,
        brightness: brightness,
        formFactor: DesignGoldenFormFactor.mobile,
        tickerModeEnabled: true,
        // Pinned so the day separator above the divider keeps saying
        // "TODAY" long after this baseline was authored.
        overrides: [chatClockProvider.overrideWithValue(() => _readThrough)],
        home: AppCanvas(
          child: Scaffold(
            backgroundColor: Colors.transparent,
            body: HermesMessageHistory(
              messages: _twoReadThreeUnread(),
              controller: HermesMessageHistoryController(),
              unreadSince: _readThrough,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(_divider(), findsOneWidget);
      expect(tester.getRect(_divider()).top, greaterThanOrEqualTo(0));
      expect(
        tester.getRect(_divider()).bottom,
        lessThanOrEqualTo(
          tester.getRect(find.byKey(const ValueKey('hermes-message-3'))).top,
        ),
      );
      await expectLater(
        find.byType(HermesMessageHistory),
        matchesGoldenFile(
          'goldens/hermes_unread_divider_${brightness.name}_mobile.png',
        ),
      );
    });
  }

  testWidgets('a conversation that was never read shows no divider', (
    tester,
  ) async {
    await tester.pumpWidget(_transcript(_twoReadThreeUnread()));
    await tester.pump();
    expect(_divider(), findsNothing);
  });

  testWidgets('the divider opens the first unread reply and appears once', (
    tester,
  ) async {
    await tester.pumpWidget(
      _transcript(_twoReadThreeUnread(), unreadSince: _readThrough),
    );
    await tester.pump();

    expect(_divider(), findsOneWidget);
    expect(find.text('UNREAD MESSAGES'), findsOneWidget);
    // Older messages sit higher in the reversed transcript, so the divider
    // must fall between the last read message and the first unread one.
    expect(
      tester.getBottomLeft(find.text('Read two')).dy,
      lessThanOrEqualTo(tester.getTopLeft(_divider()).dy),
    );
    expect(
      tester.getBottomLeft(_divider()).dy,
      lessThanOrEqualTo(tester.getTopLeft(find.text('Unread one')).dy),
    );
  });

  testWidgets('a message the reader sent is never unread', (tester) async {
    final messages = <Message>[
      _entry(
        1,
        role: MessageRole.assistant,
        createdAt: _readThrough.subtract(const Duration(minutes: 5)),
        content: 'Read one',
      ),
      _entry(
        2,
        role: MessageRole.user,
        createdAt: _readThrough.add(const Duration(minutes: 1)),
        content: 'My own words',
      ),
      _entry(
        3,
        role: MessageRole.assistant,
        createdAt: _readThrough.add(const Duration(minutes: 2)),
        content: 'The reply I have not seen',
      ),
    ];
    await tester.pumpWidget(_transcript(messages, unreadSince: _readThrough));
    await tester.pump();

    expect(_divider(), findsOneWidget);
    expect(
      tester.getBottomLeft(find.text('My own words')).dy,
      lessThanOrEqualTo(tester.getTopLeft(_divider()).dy),
    );
  });

  testWidgets('the day separator keeps its place above the divider', (
    tester,
  ) async {
    final messages = <Message>[
      _entry(
        1,
        role: MessageRole.assistant,
        createdAt: _readThrough.subtract(const Duration(days: 1)),
        content: 'Yesterday and read',
      ),
      _entry(
        2,
        role: MessageRole.assistant,
        createdAt: _readThrough.add(const Duration(minutes: 1)),
        content: 'Today and unread',
      ),
    ];
    await tester.pumpWidget(_transcript(messages, unreadSince: _readThrough));
    await tester.pump();

    final separator = find.byType(HermesMessageDay).last;
    expect(_divider(), findsOneWidget);
    expect(
      tester.getBottomLeft(separator).dy,
      lessThanOrEqualTo(tester.getTopLeft(_divider()).dy),
    );
    expect(
      tester.getBottomLeft(_divider()).dy,
      lessThanOrEqualTo(tester.getTopLeft(find.text('Today and unread')).dy),
    );
  });

  testWidgets('the first unread reply announces its sender again', (
    tester,
  ) async {
    // One minute apart and both from Hermes: without the divider these group
    // into one block and the second carries no header at all.
    final messages = <Message>[
      _entry(
        1,
        role: MessageRole.assistant,
        createdAt: _readThrough.subtract(const Duration(minutes: 1)),
        content: 'Read one',
      ),
      _entry(
        2,
        role: MessageRole.assistant,
        createdAt: _readThrough.add(const Duration(minutes: 1)),
        content: 'Unread one',
      ),
    ];
    expect(
      hermesShowsSenderHeader(
        message: messages[1],
        older: messages[0],
        startsDay: false,
      ),
      isFalse,
    );
    expect(
      hermesShowsSenderHeader(
        message: messages[1],
        older: messages[0],
        startsDay: false,
        startsUnreadRun: true,
      ),
      isTrue,
    );

    await tester.pumpWidget(_transcript(messages, unreadSince: _readThrough));
    await tester.pump();
    expect(find.text('Hermes'), findsNWidgets(2));
  });

  testWidgets('a reply arriving during the visit does not move the divider', (
    tester,
  ) async {
    final controller = HermesMessageHistoryController();
    final messages = _twoReadThreeUnread();
    await tester.pumpWidget(
      _transcript(messages, unreadSince: _readThrough, controller: controller),
    );
    await tester.pump();

    await tester.pumpWidget(
      _transcript(
        <Message>[
          ...messages,
          _entry(
            6,
            role: MessageRole.assistant,
            createdAt: _readThrough.add(const Duration(minutes: 4)),
            content: 'Arrived while reading',
          ),
        ],
        unreadSince: _readThrough,
        controller: controller,
      ),
    );
    await tester.pump();

    expect(_divider(), findsOneWidget);
    expect(
      tester.getBottomLeft(_divider()).dy,
      lessThanOrEqualTo(tester.getTopLeft(find.text('Unread one')).dy),
    );
    expect(
      tester.getBottomLeft(find.text('Unread three')).dy,
      lessThanOrEqualTo(
        tester.getTopLeft(find.text('Arrived while reading')).dy,
      ),
    );
  });

  testWidgets('an unread run that may start outside the window is not marked', (
    tester,
  ) async {
    // Every loaded message is unread, so the oldest loaded one cannot be
    // proven to be where the run begins.
    final messages = <Message>[
      for (var index = 0; index < 4; index++)
        _entry(
          index + 1,
          role: MessageRole.assistant,
          createdAt: _readThrough.add(Duration(minutes: index + 1)),
          content: 'Unread $index',
        ),
    ];
    await tester.pumpWidget(
      _transcript(messages, unreadSince: _readThrough, hasMoreOlder: true),
    );
    await tester.pump();
    expect(_divider(), findsNothing);
    // Bottom positioning is what the transcript keeps instead.
    expect(find.text('Unread 3'), findsOneWidget);

    await tester.pumpWidget(
      _transcript(messages, unreadSince: _readThrough, hasMoreOlder: false),
    );
    await tester.pump();
    expect(_divider(), findsOneWidget);
  });

  testWidgets('a long transcript opens on the divider, not on the bottom', (
    tester,
  ) async {
    final messages = <Message>[
      for (var index = 0; index < 40; index++)
        _entry(
          index + 1,
          role: index.isEven ? MessageRole.assistant : MessageRole.user,
          createdAt: _readThrough.add(Duration(minutes: index - 34)),
          content: 'Transcript line $index',
        ),
    ];
    // Indices 35..39 are newer than the read mark; 36 is the first of them
    // that Hermes wrote.
    await tester.pumpWidget(_transcript(messages, unreadSince: _readThrough));
    await tester.pumpAndSettle();

    expect(_divider(), findsOneWidget);
    expect(find.text('Transcript line 36'), findsOneWidget);
    final dividerTop = tester.getTopLeft(_divider()).dy;
    expect(dividerTop, greaterThanOrEqualTo(0));
    expect(
      dividerTop,
      lessThan(tester.view.physicalSize.height / tester.view.devicePixelRatio),
    );
  });

  testWidgets('a status notice keeps the newest message in view', (
    tester,
  ) async {
    final messages = <Message>[
      for (var index = 0; index < 40; index++)
        _entry(
          index + 1,
          role: index.isEven ? MessageRole.assistant : MessageRole.user,
          createdAt: _readThrough.add(Duration(minutes: index - 4)),
          content: 'Transcript line $index',
        ),
    ];
    // Almost everything is unread, so the divider would otherwise pull the
    // view to the top of the transcript and carry the notice off screen.
    await tester.pumpWidget(
      _transcript(
        messages,
        unreadSince: _readThrough,
        statusNotice: 'Some earlier activity may be missing.',
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Transcript line 39'), findsOneWidget);
    expect(find.text('Some earlier activity may be missing.'), findsOneWidget);
    expect(
      tester.getRect(find.text('Some earlier activity may be missing.')).bottom,
      lessThanOrEqualTo(tester.view.physicalSize.height),
    );
  });

  testWidgets('a fully read transcript still opens on the newest message', (
    tester,
  ) async {
    final messages = <Message>[
      for (var index = 0; index < 40; index++)
        _entry(
          index + 1,
          role: index.isEven ? MessageRole.assistant : MessageRole.user,
          createdAt: _readThrough.subtract(Duration(minutes: 40 - index)),
          content: 'Transcript line $index',
        ),
    ];
    await tester.pumpWidget(_transcript(messages, unreadSince: _readThrough));
    await tester.pump();
    await tester.pump();

    expect(_divider(), findsNothing);
    expect(find.text('Transcript line 39'), findsOneWidget);
    expect(find.text('Transcript line 0'), findsNothing);
  });

  testWidgets('the divider is announced once, as a header', (tester) async {
    final handle = tester.ensureSemantics();
    await tester.pumpWidget(
      _transcript(_twoReadThreeUnread(), unreadSince: _readThrough),
    );
    await tester.pump();

    expect(
      tester.getSemantics(_divider()),
      isSemantics(label: 'Unread messages', isHeader: true),
    );
    handle.dispose();
  });

  testWidgets('the divider survives a right-to-left locale at text scale 2', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(360, 720);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      _transcript(
        _twoReadThreeUnread(),
        unreadSince: _readThrough,
        locale: const Locale('ar'),
        textScale: 2,
      ),
    );
    await tester.pump();

    expect(tester.takeException(), isNull);
    expect(_divider(), findsOneWidget);
    expect(Directionality.of(tester.element(_divider())), TextDirection.rtl);
  });

  testWidgets('the divider outlives the mark-read write it races', (
    tester,
  ) async {
    final fixture = await HermesRichTestFixture.create();
    addTearDown(fixture.dispose);
    await _seedReadMark(fixture, 'rich-message-5');

    await tester.pumpWidget(
      hermesRichApp(fixture, fixture.repository, fixture.repository),
    );
    await tester.pumpAndSettle();

    final stored = await (fixture.db.select(
      fixture.db.conversations,
    )..where((row) => row.id.equals(fixture.conversation.id))).getSingle();
    // The screen really did erase the unread state in the database, and it
    // erased it past several of the messages the divider covers...
    expect(stored.lastReadAt, stored.updatedAt);
    expect(stored.lastReadAt, isNot(_readMarkOf(fixture, 'rich-message-5')));
    // ...and the divider, which snapshotted the mark before that write, is
    // still standing above the message that was first unread on arrival.
    expect(_divider(), findsOneWidget);
    final firstUnread = find.textContaining('transcript message 6 with');
    expect(firstUnread, findsOneWidget);
    expect(
      tester.getBottomLeft(_divider()).dy,
      lessThanOrEqualTo(tester.getTopLeft(firstUnread).dy),
    );
    await _disposeScreen(tester);
  });

  testWidgets('sending retires the divider for the rest of the visit', (
    tester,
  ) async {
    final fixture = await HermesRichTestFixture.create(
      tester: tester,
      transferReview: true,
    );
    addTearDown(fixture.dispose);
    await _seedReadMark(fixture, 'rich-message-5');

    await tester.pumpWidget(
      hermesRichApp(fixture, fixture.repository, fixture.repository),
    );
    await tester.pumpAndSettle();
    expect(_divider(), findsOneWidget);

    await tester.enterText(
      find.byKey(const ValueKey('hermes-text-field')),
      'Caught up, thanks',
    );
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('hermes-send-button')));
    await settleHermesSend(tester);
    await tester.pumpAndSettle();

    expect(_divider(), findsNothing);
    await _disposeScreen(tester);
  });
}
