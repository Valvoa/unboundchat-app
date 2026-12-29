// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/database/database.dart' show Conversation;
import 'package:unboundchat/core/database/tables.dart' show ConversationKind;
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/chat/presentation/screens/chat_screen.dart';
import 'package:unboundchat/features/chat/presentation/widgets/conversation_search_bar.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_chat_input.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_chat_header.dart';
import 'package:unboundchat/features/hermes/hermes_rich_message.dart';
import 'package:unboundchat/shared/widgets/app_canvas.dart';

import '../../helpers/test_app.dart';
import '../../helpers/android_edge_to_edge.dart';
import '../../helpers/test_data_builders.dart';
import 'helpers/hermes_rich_interaction_fixture.dart';
import 'helpers/hermes_rich_message_fixture.dart';

const _mobileSize = Size(412, 892);
const _desktopSize = Size(1000, 700);
const _phoneInsets = EdgeInsets.fromLTRB(12, 24, 18, 0);

Widget _mediaSurface({
  required Widget child,
  required EdgeInsets insets,
  required double textScale,
  required bool reducedMotion,
}) => Builder(
  builder: (context) => MediaQuery(
    data: MediaQuery.of(context).copyWith(
      padding: insets,
      viewPadding: insets,
      textScaler: TextScaler.linear(textScale),
      disableAnimations: reducedMotion,
      accessibleNavigation: reducedMotion,
    ),
    child: child,
  ),
);

Widget _fixtureApp(
  HermesRichTestFixture fixture, {
  required EdgeInsets insets,
  required ThemeData theme,
  required double textScale,
  required bool reducedMotion,
  bool desktopEmbedded = false,
}) => createTestApp(
  overrides: hermesRichOverrides(
    fixture,
    fixture.repository,
    fixture.repository,
  ),
  theme: theme,
  child: _mediaSurface(
    insets: insets,
    textScale: textScale,
    reducedMotion: reducedMotion,
    child: AppCanvas(
      child: desktopEmbedded
          ? Scaffold(
              body: ChatScreen(
                conversationId: fixture.conversation.id,
                desktopEmbedded: true,
              ),
            )
          : ChatScreen(conversationId: fixture.conversation.id),
    ),
  ),
);

Widget _restrictedApp({
  required int conversationId,
  required Stream<Conversation?> conversation,
  required ThemeData theme,
  required double textScale,
}) => createTestApp(
  theme: theme,
  overrides: [
    liveConversationProvider(conversationId).overrideWith((_) => conversation),
  ],
  child: _mediaSurface(
    insets: _phoneInsets,
    textScale: textScale,
    reducedMotion: true,
    child: AppCanvas(child: ChatScreen(conversationId: conversationId)),
  ),
);

void _setView(WidgetTester tester, Size size) {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  addTearDown(tester.view.resetDevicePixelRatio);
  addTearDown(tester.view.resetPhysicalSize);
}

void _expectStandaloneHeaderGeometry(
  WidgetTester tester, {
  required String title,
  required Finder body,
  required EdgeInsets insets,
  required Size viewport,
  required bool hasSearch,
}) {
  final back = find.byTooltip('Back');
  final titleFinder = find.text(title);
  final search = find.byKey(const ValueKey('hermes-search-button'));
  final toolbarBottom = insets.top + 56;

  expect(back, findsOneWidget);
  expect(titleFinder, findsOneWidget);
  expect(search, hasSearch ? findsOneWidget : findsNothing);

  final headerFinders = <Finder>[back, titleFinder, if (hasSearch) search];
  for (final finder in headerFinders) {
    final rect = tester.getRect(finder);
    expect(rect.top, greaterThanOrEqualTo(insets.top));
    expect(rect.bottom, lessThanOrEqualTo(toolbarBottom));
  }
  expect(tester.getRect(back).left, greaterThanOrEqualTo(insets.left));
  if (hasSearch) {
    expect(
      tester.getRect(search).right,
      lessThanOrEqualTo(viewport.width - insets.right),
    );
  }
  expect(
    tester.getTopLeft(body).dy,
    moreOrLessEquals(toolbarBottom, epsilon: 0.01),
  );
}

Finder _restrictedBody() => find.byWidgetPredicate(
  (widget) =>
      widget is Center &&
      (widget.child is Text || widget.child is CircularProgressIndicator),
);

void main() {
  late List<String> errorLogs;
  setUp(() {
    errorLogs = [];
    AppLogger.instance.installSessionSink(errorLogs.add);
  });
  tearDown(AppLogger.instance.clearSessionSink);

  testWidgets('Hermes composer clears tall Android bars and side cutout', (
    tester,
  ) async {
    _setView(tester, _mobileSize);
    final fixture = await HermesRichTestFixture.create();
    const insets = EdgeInsets.fromLTRB(18, 48, 0, 48);

    await tester.pumpWidget(
      _fixtureApp(
        fixture,
        insets: insets,
        theme: AppTheme.dark,
        textScale: 1,
        reducedMotion: true,
      ),
    );
    await tester.pumpAndSettle();

    expectInsideAndroidSafeRect(
      tester,
      find.byKey(const ValueKey('hermes-send-button')),
      insets: insets,
    );
    expectInsideAndroidSafeRect(
      tester,
      find.byKey(const ValueKey('hermes-search-button')),
      insets: insets,
    );
    await disposeHermesScreen(tester);
    await fixture.dispose();
  });

  testWidgets('the transcript leaves no dead band above its sibling', (
    tester,
  ) async {
    // The Hermes composer is a SIBLING under the list, not a layer over it,
    // and it applies its own bottom `SafeArea`. A list bottom inset sized for
    // a floating composer shows up here as empty canvas the owner reads as a
    // broken screen.
    _setView(tester, _mobileSize);
    final entries = [
      for (var index = 0; index < 3; index++)
        HermesConversationMessage(
          message: buildTestMessage(
            id: index + 1,
            content: 'Transcript message ${index + 1}',
            createdAt: DateTime(2026, 9, 18, 22, 48 + index),
          ),
          textFormat: HermesTextFormat.plain,
          reply: null,
          reactions: const [],
          relayBinding: null,
        ),
    ];
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        theme: AppTheme.dark,
        child: _mediaSurface(
          insets: _phoneInsets,
          textScale: 1,
          reducedMotion: true,
          child: Scaffold(
            body: Column(
              children: [
                Expanded(
                  child: HermesMessageHistory(
                    messages: entries.map((entry) => entry.message).toList(),
                    richMessages: entries,
                    controller: HermesMessageHistoryController(),
                  ),
                ),
                const SizedBox(
                  key: ValueKey('transcript-sibling'),
                  height: 64,
                  width: double.infinity,
                ),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final sibling = tester.getRect(
      find.byKey(const ValueKey('transcript-sibling')),
    );
    final newest = tester.getRect(
      find.byKey(const ValueKey('hermes-message-3')),
    );
    expect(newest.bottom, lessThan(sibling.top));
    expect(sibling.top - newest.bottom, lessThan(24));
  });

  testWidgets(
    'standalone Hermes header clears top and side system insets exactly once',
    (tester) async {
      _setView(tester, _mobileSize);
      final fixture = await HermesRichTestFixture.create();

      await tester.pumpWidget(
        _fixtureApp(
          fixture,
          insets: _phoneInsets,
          theme: AppTheme.dark,
          textScale: 1.4,
          reducedMotion: true,
        ),
      );
      await tester.pumpAndSettle();

      _expectStandaloneHeaderGeometry(
        tester,
        title: fixture.conversation.title,
        body: find.byType(HermesMessageHistory),
        insets: _phoneInsets,
        viewport: _mobileSize,
        hasSearch: true,
      );
      final title = tester.widget<Text>(find.text(fixture.conversation.title));
      expect(title.maxLines, 1);
      expect(title.overflow, TextOverflow.ellipsis);
      expect(tester.takeException(), isNull);

      await disposeHermesScreen(tester);
      await fixture.dispose();
    },
  );

  testWidgets('zero-inset and desktop embedded headers keep one 56px row', (
    tester,
  ) async {
    _setView(tester, _mobileSize);
    final fixture = await HermesRichTestFixture.create();

    await tester.pumpWidget(
      _fixtureApp(
        fixture,
        insets: EdgeInsets.zero,
        theme: AppTheme.light,
        textScale: 1,
        reducedMotion: false,
      ),
    );
    await tester.pumpAndSettle();
    _expectStandaloneHeaderGeometry(
      tester,
      title: fixture.conversation.title,
      body: find.byType(HermesMessageHistory),
      insets: EdgeInsets.zero,
      viewport: _mobileSize,
      hasSearch: true,
    );

    tester.view.physicalSize = _desktopSize;
    await tester.pumpWidget(
      _fixtureApp(
        fixture,
        insets: _phoneInsets,
        theme: AppTheme.dark,
        textScale: 1.4,
        reducedMotion: true,
        desktopEmbedded: true,
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byTooltip('Back'), findsNothing);
    expect(find.byKey(const ValueKey('hermes-search-button')), findsOneWidget);
    expect(
      tester.getRect(find.byKey(const ValueKey('hermes-search-button'))).bottom,
      lessThanOrEqualTo(56),
    );
    expect(
      tester.getTopLeft(find.byType(HermesMessageHistory)).dy,
      moreOrLessEquals(56, epsilon: 0.01),
    );
    expect(tester.takeException(), isNull);

    await disposeHermesScreen(tester);
    await fixture.dispose();
  });

  testWidgets('2x text keeps the Hermes header at 56px without overflow', (
    tester,
  ) async {
    _setView(tester, _mobileSize);
    final fixture = await HermesRichTestFixture.create();
    await tester.pumpWidget(
      _fixtureApp(
        fixture,
        insets: _phoneInsets,
        theme: AppTheme.dark,
        textScale: 2,
        reducedMotion: true,
      ),
    );
    await tester.pumpAndSettle();
    _expectStandaloneHeaderGeometry(
      tester,
      title: fixture.conversation.title,
      body: find.byType(HermesMessageHistory),
      insets: _phoneInsets,
      viewport: _mobileSize,
      hasSearch: true,
    );
    expect(tester.takeException(), isNull);
    await disposeHermesScreen(tester);
    await fixture.dispose();
  });

  testWidgets('unknown delivery shows no connection claim', (tester) async {
    _setView(tester, _mobileSize);
    final fixture = await HermesRichTestFixture.create();
    final repository = ControlledHermesRepository(fixture.repository);
    await tester.pumpWidget(hermesRichApp(fixture, repository, repository));
    await tester.pumpAndSettle();
    expect(find.byType(HermesChatHeader), findsOneWidget);
    expect(find.text('Connected'), findsNothing);
    expect(find.text('Not Connected'), findsNothing);
    await disposeHermesScreen(tester);
    await repository.dispose();
    await fixture.dispose();
  });

  testWidgets('restricted loading header clears system insets', (tester) async {
    _setView(tester, _mobileSize);
    final pending = StreamController<Conversation?>();

    await tester.pumpWidget(
      _restrictedApp(
        conversationId: 901,
        conversation: pending.stream,
        theme: AppTheme.light,
        textScale: 1,
      ),
    );
    await tester.pump();

    _expectStandaloneHeaderGeometry(
      tester,
      title: 'Loading...',
      body: _restrictedBody(),
      insets: _phoneInsets,
      viewport: _mobileSize,
      hasSearch: false,
    );
    expect(tester.takeException(), isNull);
    await pending.close();
  });

  testWidgets('restricted error header clears system insets', (tester) async {
    _setView(tester, _mobileSize);

    await tester.pumpWidget(
      _restrictedApp(
        conversationId: 902,
        conversation: Stream<Conversation?>.error(
          StateError('fixture failure'),
        ),
        theme: AppTheme.dark,
        textScale: 1,
      ),
    );
    await tester.pump();
    await tester.pump();

    expect(
      errorLogs,
      contains(
        allOf(
          contains('event=chat.conversation_load.failed'),
          contains('errorType=StateError'),
          contains('errorCode=async_read_failed'),
        ),
      ),
    );
    _expectStandaloneHeaderGeometry(
      tester,
      title: 'Chat',
      body: _restrictedBody(),
      insets: _phoneInsets,
      viewport: _mobileSize,
      hasSearch: false,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('restricted deleted header clears system insets', (tester) async {
    _setView(tester, _mobileSize);
    final now = DateTime.utc(2026, 9, 9);
    final deleted = Conversation(
      id: 903,
      title: 'Deleted Hermes chat',
      createdAt: now,
      updatedAt: now,
      isBookmarked: false,
      isAgentic: false,
      kind: ConversationKind.hermesRelay,
      localRevision: 1,
      pendingSync: false,
      isDeleted: true,
    );

    await tester.pumpWidget(
      _restrictedApp(
        conversationId: deleted.id,
        conversation: Stream.value(deleted),
        theme: AppTheme.light,
        textScale: 1.5,
      ),
    );
    await tester.pump();
    await tester.pump();

    _expectStandaloneHeaderGeometry(
      tester,
      title: 'Chat',
      body: _restrictedBody(),
      insets: _phoneInsets,
      viewport: _mobileSize,
      hasSearch: false,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('standalone Back pops its route and Search opens chat search', (
    tester,
  ) async {
    _setView(tester, _mobileSize);
    final fixture = await HermesRichTestFixture.create();

    await tester.pumpWidget(
      createTestApp(
        overrides: fixture.overrides,
        child: Builder(
          builder: (context) => Scaffold(
            body: Center(
              child: FilledButton(
                key: const ValueKey('open-hermes-chat'),
                onPressed: () {
                  unawaited(
                    Navigator.of(context).push<void>(
                      MaterialPageRoute<void>(
                        builder: (_) => _mediaSurface(
                          insets: _phoneInsets,
                          textScale: 1,
                          reducedMotion: true,
                          child: AppCanvas(
                            child: ChatScreen(
                              conversationId: fixture.conversation.id,
                            ),
                          ),
                        ),
                      ),
                    ),
                  );
                },
                child: const Text('Open Hermes chat'),
              ),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.byKey(const ValueKey('open-hermes-chat')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('hermes-search-button')));
    await tester.pumpAndSettle();
    expect(find.byType(ConversationSearchBar), findsOneWidget);

    await tester.tap(find.byTooltip('Back'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('open-hermes-chat')), findsOneWidget);
    expect(find.byType(HermesChatInput), findsNothing);

    await fixture.dispose();
  });
}
