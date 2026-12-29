// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/accent_presets.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/features/hermes/hermes_rich_message.dart';

import '../../helpers/test_app.dart';
import 'helpers/hermes_rich_interaction_fixture.dart';
import 'helpers/hermes_rich_message_fixture.dart';

TextStyle? _resolvedStyle(InlineSpan span, String needle, TextStyle inherited) {
  if (span is! TextSpan) return null;
  final current = inherited.merge(span.style);
  if (span.text?.contains(needle) ?? false) return current;
  for (final child in span.children ?? const <InlineSpan>[]) {
    final found = _resolvedStyle(child, needle, current);
    if (found != null) return found;
  }
  return null;
}

({Finder text, TextStyle style, List<Color> backgrounds}) _resolvedLink(
  WidgetTester tester,
  String label,
  List<Color> expectedBackgrounds,
) {
  final matches = tester
      .widgetList<RichText>(find.byType(RichText))
      .where((widget) => widget.text.toPlainText().contains(label));
  final richText = matches.single;
  final finder = find.byWidget(richText);
  final style = _resolvedStyle(richText.text, label, const TextStyle());
  expect(style, isNotNull, reason: 'resolved link style for $label');
  final backgrounds = tester
      .widgetList<DecoratedBox>(
        find.ancestor(of: finder, matching: find.byType(DecoratedBox)),
      )
      .map((box) => box.decoration)
      .whereType<BoxDecoration>()
      .map((decoration) => decoration.gradient)
      .whereType<LinearGradient>()
      .single
      .colors;
  expect(backgrounds, expectedBackgrounds);
  return (text: finder, style: style!, backgrounds: backgrounds);
}

void main() {
  setUpAll(initTestPreferences);

  testWidgets('simple and complex outgoing links meet 4.5 contrast', (
    tester,
  ) async {
    final fixture = await HermesRichTestFixture.create();
    final repository = ControlledHermesRepository(fixture.repository);
    addTearDown(repository.dispose);
    addTearDown(fixture.dispose);
    const simpleLabel = 'SimpleOutgoingLink';
    const complexLabel = 'ComplexOutgoingLink';
    final simple = richMessageWithContent(
      fixture.richMessages.singleWhere(
        (entry) =>
            entry.message.id == fixture.localIdsByRelayId['rich-message-23'],
      ),
      '[$simpleLabel](https://example.com/simple-outgoing)',
    );
    final complex = richMessageWithContent(
      fixture.richMessages.singleWhere(
        (entry) => entry.message.id == fixture.complexMessageId,
      ),
      '# Complex\n\n- [$complexLabel](https://example.com/complex-outgoing)',
    );
    final accents = <({String name, Color color})>[
      (name: 'first', color: AccentPresets.all.first.color),
      (name: 'default', color: AccentPresets.defaultSeed),
      (name: 'last', color: AccentPresets.all.last.color),
    ];

    for (final accent in accents) {
      for (final brightness in Brightness.values) {
        final theme = AppTheme.fromSeed(accent.color, brightness);
        await tester.pumpWidget(
          hermesRichApp(fixture, repository, repository, theme: theme),
        );
        await tester.pumpAndSettle();
        repository.emitRich(<HermesConversationMessage>[simple, complex]);
        repository.emitDelivery(availableDelivery());
        await pumpHermesFrames(tester);

        for (final label in <String>[simpleLabel, complexLabel]) {
          final link = _resolvedLink(tester, label, [
            theme.extension<AppChroma>()!.bubbleTop,
            theme.extension<AppChroma>()!.bubbleBottom,
          ]);
          expect(link.style.color, isNotNull);
          for (final background in link.backgrounds) {
            expect(
              AppChroma.contrastRatio(link.style.color!, background),
              greaterThanOrEqualTo(4.5),
              reason: '${accent.name} ${brightness.name} $label',
            );
          }
          expect(link.style.decoration, TextDecoration.underline);
        }
      }
    }
    await disposeHermesScreen(tester);
  });
}
