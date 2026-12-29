// SPDX-License-Identifier: MIT
import 'dart:ui' show Tristate;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/onboarding/presentation/widgets/onboarding_pages.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/option_card.dart';
import '../../helpers/test_app.dart';

void main() {
  setUp(initTestPreferences);
  for (final busy in [false, true]) {
    testWidgets(
      'action cards busy=$busy have button semantics without selection',
      (tester) async {
        final handle = tester.ensureSemantics();
        var opened = 0;
        await tester.pumpWidget(
          createTestApp(
            overrides: const [],
            child: MediaQuery(
              data: const MediaQueryData(disableAnimations: true),
              child: Scaffold(
                body: OnboardingPage(
                  kind: OnboardingPageKind.start,
                  activeLocale: const Locale('en'),
                  onLanguageSelected: (_) {},
                  benefits: const [],
                  noAccountRequired: '',
                  manualOffered: true,
                  freeChatOffered: true,
                  routingChoice: busy ? 'start_chat' : null,
                  onConnect: busy ? null : () {},
                  onChat: busy ? null : () => opened++,
                  onApiKey: busy ? null : () {},
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        final first = find.byType(OptionCard).first;
        final second = find.byType(OptionCard).last;
        final node = tester.getSemantics(
          find.ancestor(of: first, matching: find.byType(Semantics)).first,
        );
        expect(node.flagsCollection.isButton, isTrue);
        expect(node.flagsCollection.isSelected != Tristate.none, isFalse);
        expect(node.flagsCollection.isEnabled.toBoolOrNull(), !busy);
        expect(node.label, 'Start chatting');
        expect(
          tester
              .getSemantics(
                find
                    .ancestor(of: second, matching: find.byType(Semantics))
                    .first,
              )
              .label,
          'Connect my agent',
        );
        expect(tester.getSize(first).height, greaterThanOrEqualTo(44));
        expect(tester.getSize(second).height, greaterThanOrEqualTo(44));
        expect(node.value, busy ? 'Loading...' : '');
        expect(
          tester
              .widget<Opacity>(
                find
                    .descendant(of: second, matching: find.byType(Opacity))
                    .first,
              )
              .opacity,
          busy ? .55 : 1,
        );
        await tester.tap(first);
        await tester.pump();
        expect(opened, busy ? 0 : 1);
        if (!busy) {
          // Normal Material keyboard actions support Enter and Space.
          await tester.sendKeyEvent(LogicalKeyboardKey.tab);
          await tester.pump();
          for (final key in [
            LogicalKeyboardKey.enter,
            LogicalKeyboardKey.space,
          ]) {
            await tester.pump();
            await tester.sendKeyEvent(key);
            await tester.pump();
          }
          expect(opened, 3);
        }
        handle.dispose();
      },
    );
  }
}
