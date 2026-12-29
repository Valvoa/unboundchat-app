// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_missed_messages_divider.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/features/hermes/hermes_missed_messages.dart';
import 'package:unboundchat/features/hermes/hermes_missed_messages_provider.dart';

void main() {
  test('hidden transcript rows share the preceding visible gap boundary', () {
    expect(hermesMissedMessageAnchors([1, 2, 3, 4], [2, 4]), {
      0: {0, 1},
      2: {2, 3},
      4: {4},
    });
  });

  for (final example in [
    ('en', 1, "1 message wasn't delivered to this device while it was away"),
    (
      'en',
      12,
      "12 messages weren't delivered to this device while it was away",
    ),
    (
      'ru',
      1,
      '1 сообщение не было доставлено на это устройство, пока оно было не в сети',
    ),
    (
      'ru',
      2,
      '2 сообщения не были доставлены на это устройство, пока оно было не в сети',
    ),
    (
      'ru',
      5,
      '5 сообщений не были доставлены на это устройство, пока оно было не в сети',
    ),
    (
      'ru',
      21,
      '21 сообщение не было доставлено на это устройство, пока оно было не в сети',
    ),
    (
      'ru',
      22,
      '22 сообщения не были доставлены на это устройство, пока оно было не в сети',
    ),
    (
      'ru',
      11,
      '11 сообщений не были доставлены на это устройство, пока оно было не в сети',
    ),
  ]) {
    testWidgets('${example.$1} ${example.$2}: text and one spoken label', (
      tester,
    ) async {
      final semantics = tester.ensureSemantics();
      try {
        await tester.pumpWidget(
          MaterialApp(
            locale: Locale(example.$1),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Scaffold(
              body: HermesMissedMessagesDivider(count: example.$2),
            ),
          ),
        );
        expect(find.text(example.$3), findsOneWidget);
        expect(find.bySemanticsLabel(example.$3), findsOneWidget);
      } finally {
        semantics.dispose();
      }
    });
  }
  for (final brightness in Brightness.values) {
    for (final width in [320.0, 1024.0]) {
      testWidgets('$brightness $width wraps long text at scale 3', (
        tester,
      ) async {
        tester.view.physicalSize = Size(width, 800);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        await tester.pumpWidget(
          MaterialApp(
            locale: const Locale('ar'),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            theme: ThemeData(
              brightness: brightness,
              colorSchemeSeed: brightness == Brightness.dark
                  ? Colors.red
                  : Colors.cyan,
            ),
            home: const MediaQuery(
              data: MediaQueryData(
                textScaler: TextScaler.linear(3),
                disableAnimations: true,
              ),
              child: Scaffold(
                body: HermesMissedMessagesDivider(count: 1000000),
              ),
            ),
          ),
        );
        expect(tester.takeException(), isNull);
        expect(find.byType(HermesMissedMessagesDivider), findsOneWidget);
      });
    }
  }

  testWidgets('a built notice is only frozen when scrolled into view', (
    tester,
  ) async {
    final scroll = ScrollController();
    addTearDown(scroll.dispose);
    final shown = <String>[];
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          hermesMissedMessagesProvider(1).overrideWith(
            (ref) => Stream.value(const [
              HermesMissedMessagesNotice(
                id: 'notice',
                messageCount: 12,
                afterMessageId: 5,
              ),
            ]),
          ),
          hermesMarkMissedMessagesShownProvider.overrideWithValue((
            conversationId,
            id,
          ) {
            expect(conversationId, 1);
            shown.add(id.id);
          }),
        ],
        child: MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: SingleChildScrollView(
              controller: scroll,
              child: const Column(
                children: [
                  SizedBox(height: 1000),
                  HermesMissedMessagesAtBoundary(
                    conversationId: 1,
                    afterMessageId: 5,
                  ),
                  SizedBox(height: 1000),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(shown, isEmpty);
    scroll.jumpTo(900);
    await tester.pumpAndSettle();
    expect(shown, ['notice']);
    scroll.jumpTo(910);
    await tester.pumpAndSettle();
    expect(shown, ['notice']);
  });
  testWidgets('a hidden reply can share its visible reading boundary', (
    tester,
  ) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          hermesMissedMessagesProvider(1).overrideWith(
            (ref) => Stream.value(const [
              HermesMissedMessagesNotice(
                id: 'notice',
                messageCount: 12,
                afterMessageId: 6,
              ),
            ]),
          ),
          hermesMarkMissedMessagesShownProvider.overrideWithValue(
            (conversationId, notice) {},
          ),
        ],
        child: const MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: HermesMissedMessagesAtBoundary(
              conversationId: 1,
              afterMessageId: 5,
              afterMessageIds: {6},
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(
      find.text(
        "12 messages weren't delivered to this device while it was away",
      ),
      findsOneWidget,
    );
  });
}
