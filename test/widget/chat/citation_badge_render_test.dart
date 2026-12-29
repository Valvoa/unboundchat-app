// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/presentation/widgets/bubbles/text_bubble.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';

const _wiki = 'https://en.wikipedia.org/wiki/Pelje%C5%A1ac_Bridge';
const _europa = 'https://ec.europa.eu/regional_policy/south-dalmatia';
const _meteo = 'https://api.open-meteo.com/v1/forecast';
const _dhmz = 'https://meteo.hr/prognoze';

// N22 (phone check 1.5.157): GPT-6.1 Sol wrote plain "[1]" markers. The answer
// had no block syntax, so the inline-only renderer showed them as inert text.
const _plainMarkers =
    'The **Pelješac Bridge** opened on 26 July 2022.[1] The EU paid about '
    '€357 million.[2]\n\n**Sources:**\n'
    '[1] [Pelješac Bridge — Wikipedia]($_wiki)\n'
    '[2] [European Commission — South Dalmatia road connection]($_europa)';

// The "Zadar Weather Check" answer, whose a11y tree read "Sources: · ".
const _sourcesLine =
    '- **Rain** is likely [1]\n\n'
    'Sources: [1] [Open-Meteo]($_meteo) · [2] [DHMZ]($_dhmz)';

void main() {
  const urlLauncherChannel = MethodChannel('plugins.flutter.io/url_launcher');
  final launched = <Object?>[];

  setUp(() async {
    await initTestPreferences();
    PlatformUI.debugIsDesktopOverride = false;
    launched.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(urlLauncherChannel, (call) async {
          if (call.method == 'launch') {
            launched.add((call.arguments as Map)['url']);
          }
          return true;
        });
  });

  tearDown(() {
    PlatformUI.debugIsDesktopOverride = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(urlLauncherChannel, null);
  });

  Future<void> pumpAnswer(
    WidgetTester tester,
    String content, {
    double width = 360,
    bool hermes = false,
  }) async {
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        theme: AppTheme.light.copyWith(platform: TargetPlatform.android),
        child: Scaffold(
          body: SingleChildScrollView(
            child: SizedBox(
              width: width,
              child: TextBubble(
                message: buildTestMessage(
                  role: MessageRole.assistant,
                  content: content,
                ),
                isUser: false,
                selectionOwnedByAncestor: hermes,
                richContentPolicy: hermes
                    ? MessageTextRichContentPolicy.nativeUi
                    : MessageTextRichContentPolicy.full,
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
  }

  /// Every semantics label, in the order a screen reader visits it.
  List<SemanticsNode> readingOrder(WidgetTester tester) {
    final nodes = <SemanticsNode>[];
    void visit(SemanticsNode node) {
      nodes.add(node);
      for (final child in node.debugListChildrenInOrder(
        DebugSemanticsDumpOrder.traversalOrder,
      )) {
        visit(child);
      }
    }

    for (final view in tester.binding.renderViews) {
      visit(view.owner!.semanticsOwner!.rootSemanticsNode!);
    }
    return nodes;
  }

  void performTap(SemanticsNode node) =>
      node.owner!.performAction(node.id, SemanticsAction.tap);

  for (final hermes in [false, true]) {
    testWidgets('plain [n] markers in an inline-only answer open their '
        'source (hermes=$hermes)', (tester) async {
      final semantics = tester.ensureSemantics();
      try {
        await pumpAnswer(tester, _plainMarkers, hermes: hermes);

        await tester.tap(find.text('2').first);
        await tester.pumpAndSettle();
        expect(launched, [_europa]);

        expect(find.text('en.wikipedia.org'), findsOneWidget);
        expect(
          find.bySemanticsLabel(RegExp('Pelješac Bridge — Wikipedia')),
          findsOneWidget,
        );
      } finally {
        semantics.dispose();
      }
    }, variant: TargetPlatformVariant.only(TargetPlatform.android));
  }

  testWidgets(
    'a badge is a named link a screen reader can open',
    (tester) async {
      final semantics = tester.ensureSemantics();
      await pumpAnswer(tester, _sourcesLine, width: 900);

      final badge = find.bySemanticsLabel('Source 2, meteo.hr');
      expect(badge, findsOneWidget);
      expect(
        tester.getSemantics(badge),
        isSemantics(isLink: true, hasTapAction: true),
      );
      performTap(tester.getSemantics(badge));
      await tester.pumpAndSettle();
      expect(launched, [_dhmz]);
      semantics.dispose();
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );

  testWidgets(
    'a link opens from its screen reader action on a phone',
    (tester) async {
      final semantics = tester.ensureSemantics();
      await pumpAnswer(tester, _sourcesLine, width: 900);

      final link = find.bySemanticsLabel('Open-Meteo');
      expect(
        tester.getSemantics(link),
        isSemantics(isLink: true, hasTapAction: true),
      );
      performTap(tester.getSemantics(link));
      await tester.pumpAndSettle();
      expect(launched, [_meteo]);

      // A finger tap still opens it exactly once.
      launched.clear();
      await tester.tap(find.textContaining('DHMZ', findRichText: true).last);
      await tester.pumpAndSettle();
      expect(launched, [_dhmz]);
      semantics.dispose();
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );

  testWidgets(
    'the message text keeps its link labels, in place',
    (tester) async {
      final semantics = tester.ensureSemantics();
      await pumpAnswer(tester, _sourcesLine, width: 900);

      final nodes = readingOrder(tester);
      final line = nodes.firstWhere((node) => node.label.contains('Sources:'));
      final words = line.label.replaceAll(RegExp(r'\s+'), ' ');
      expect(
        words,
        contains('Sources: Source 1 Open-Meteo · Source 2 DHMZ'),
        reason: line.label,
      );
      expect(
        line.getSemanticsData().flagsCollection.isLink,
        isFalse,
        reason: 'the sentence itself is not a link',
      );

      // A badge inside a list item must not turn the item into a link.
      final item = nodes.firstWhere(
        (node) => node.label.contains('Rain is likely'),
      );
      expect(item.label, contains('Source 1'));
      expect(
        item.getSemanticsData().flagsCollection.isLink,
        isFalse,
        reason: item.label,
      );
      semantics.dispose();
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );

  testWidgets(
    'a sentence with one link stays a sentence',
    (tester) async {
      final semantics = tester.ensureSemantics();
      await pumpAnswer(
        tester,
        '# Note\n\nSee [Wikipedia]($_wiki) for the history.',
        width: 900,
      );

      final sentence = readingOrder(
        tester,
      ).firstWhere((node) => node.label.contains('for the history'));
      expect(
        sentence.label.replaceAll(RegExp(r'\s+'), ' '),
        contains('See Wikipedia for the history.'),
      );
      expect(sentence.getSemanticsData().flagsCollection.isLink, isFalse);
      expect(
        tester.getSemantics(find.bySemanticsLabel('Wikipedia')),
        isSemantics(isLink: true, hasTapAction: true),
      );
      semantics.dispose();
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );

  testWidgets(
    'a numbered source keeps its badge on the line its link starts on',
    (tester) async {
      await pumpAnswer(
        tester,
        '## Sources\n\n'
        '[1] [Zadar regional tourism board](https://zadar.hr/a)\n'
        '[3] [Jadrolinija: Zadar–Preko route and timetables]'
        '(https://jadrolinija.hr/c)',
        width: 300,
      );

      final badge = tester.getRect(find.text('3'));
      final link = tester.getRect(find.text('jadrolinija.hr'));
      expect(link.top, lessThan(badge.bottom), reason: '$badge vs $link');
      expect(link.left, greaterThan(badge.right), reason: '$badge vs $link');

      await tester.tap(find.text('3'));
      await tester.pumpAndSettle();
      expect(launched, ['https://jadrolinija.hr/c']);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );
}
