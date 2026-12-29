// SPDX-License-Identifier: MIT
import 'dart:math';
import 'dart:ui' show Tristate;

import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/settings/presentation/widgets/dialog_primitives.dart';
import 'package:unboundchat/features/settings/presentation/widgets/recovery_phrase_confirm_dialog.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/shake.dart';

import '../../helpers/test_app.dart';

const _phrase = [
  'abandon',
  'ability',
  'able',
  'about',
  'above',
  'absent',
  'absorb',
  'abstract',
  'absurd',
  'abuse',
  'access',
  'accident',
];

void main() {
  for (final indices in [
    [0, 1, 2],
    [0, 5, 11],
  ]) {
    testWidgets('repeated words fill independent slots: $indices', (
      tester,
    ) async {
      final phrase = [...List.filled(11, 'abandon'), 'about'];
      await tester.pumpWidget(
        createTestApp(
          overrides: const [],
          child: RecoveryPhraseConfirmDialog(
            phrase: phrase,
            random: _ChallengeRandom(indices),
          ),
        ),
      );
      await tester.pump();
      final pool = find.byType(Wrap).first;
      final abandon = find.descendant(of: pool, matching: find.text('abandon'));
      final count = indices.where((i) => i < 11).length;
      for (var i = 0; i < count; i++) {
        await tester.tap(abandon);
        await tester.pump();
        expect(find.text('abandon'), findsNWidgets(i + 2));
      }
      // The pool cannot supply more occurrences than the challenge contains.
      await tester.tap(abandon);
      await tester.pump();
      expect(find.text('abandon'), findsNWidgets(count + 1));
      await tester.tap(find.text('abandon').first);
      await tester.pump();
      expect(find.text('abandon'), findsNWidgets(count));
      await tester.tap(abandon);
      await tester.pump();
      if (indices.contains(11)) {
        await tester.tap(
          find.descendant(of: pool, matching: find.text('about')),
        );
        await tester.pump();
      }
      final confirm = tester.widget<AppDialogButton>(
        find.widgetWithText(
          AppDialogButton,
          AppLocalizationsEn().phraseConfirm,
        ),
      );
      expect(confirm.onPressed, isNotNull);
      expect(find.text(AppLocalizationsEn().wordsIncorrect), findsNothing);
    });
  }

  for (final key in [LogicalKeyboardKey.enter, LogicalKeyboardKey.space]) {
    testWidgets('recovery choices support keyboard ${key.keyLabel}', (
      tester,
    ) async {
      await tester.pumpWidget(
        createTestApp(
          overrides: const [],
          child: RecoveryPhraseConfirmDialog(
            phrase: _phrase,
            random: _ChallengeRandom([0, 1, 2]),
          ),
        ),
      );
      await tester.pump();
      final pool = find.byType(Wrap).first;
      for (final word in _phrase.take(3)) {
        final option = find.descendant(of: pool, matching: find.text(word));
        for (var tabs = 0; tabs < 24; tabs++) {
          await tester.sendKeyEvent(LogicalKeyboardKey.tab);
          await tester.pump();
          if (tester.getSemantics(option).flagsCollection.isFocused ==
              Tristate.isTrue) {
            break;
          }
        }
        expect(
          tester.getSemantics(option).flagsCollection.isFocused ==
              Tristate.isTrue,
          true,
        );
        expect(tester.getSemantics(option).flagsCollection.isButton, true);
        expect(
          tester
              .getSemantics(option)
              .getSemanticsData()
              .hasAction(SemanticsAction.tap),
          true,
        );
        await tester.sendKeyEvent(key);
        await tester.pump();
        expect(find.text(word), findsNWidgets(2));
        expect(
          tester.getSemantics(option).flagsCollection.isSelected ==
              Tristate.isTrue,
          true,
        );
      }
      expect(
        tester
            .widget<AppDialogButton>(
              find.widgetWithText(
                AppDialogButton,
                AppLocalizationsEn().phraseConfirm,
              ),
            )
            .onPressed,
        isNotNull,
      );
      // Keyboard users must also be able to clear a slot and correct a choice.
      final filledSlot = find.text(_phrase.first).first;
      for (var tabs = 0; tabs < 24; tabs++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pump();
        if (tester.getSemantics(filledSlot).flagsCollection.isFocused ==
            Tristate.isTrue) {
          break;
        }
      }
      expect(
        tester.getSemantics(filledSlot).flagsCollection.isFocused ==
            Tristate.isTrue,
        true,
      );
      await tester.sendKeyEvent(key);
      await tester.pump();
      expect(find.text(_phrase.first), findsOneWidget);
      expect(
        tester
            .widget<AppDialogButton>(
              find.widgetWithText(
                AppDialogButton,
                AppLocalizationsEn().phraseConfirm,
              ),
            )
            .onPressed,
        isNull,
      );
    });
  }

  for (final reduce in [false, true]) {
    testWidgets('wrong recovery words cannot confirm; reduced=$reduce', (
      tester,
    ) async {
      await tester.pumpWidget(
        createTestApp(
          overrides: const [],
          child: MediaQuery(
            data: MediaQueryData(disableAnimations: reduce),
            child: const RecoveryPhraseConfirmDialog(phrase: _phrase),
          ),
        ),
      );
      await tester.pump();

      final decoys = tester
          .widgetList<Text>(find.byType(Text))
          .map((widget) => widget.data)
          .whereType<String>()
          .where((text) => RegExp(r'^[a-z]+$').hasMatch(text))
          .where((text) => !_phrase.contains(text))
          .take(3)
          .toList();
      expect(decoys, hasLength(3));
      for (final word in decoys) {
        await tester.ensureVisible(find.text(word));
        await tester.tap(find.text(word));
        await tester.pump();
      }
      final l10n = AppLocalizationsEn();
      expect(find.text(l10n.wordsIncorrect), findsOneWidget);
      final confirm = tester.widget<AppDialogButton>(
        find.widgetWithText(AppDialogButton, l10n.phraseConfirm),
      );
      expect(confirm.onPressed, isNull);
      final shakeTransform = find
          .descendant(
            of: find.byType(ShakeTransition),
            matching: find.byType(Transform),
          )
          .first;
      await tester.pump(const Duration(milliseconds: 100));
      final during = tester
          .widget<Transform>(shakeTransform)
          .transform
          .storage[12];
      if (reduce) {
        expect(during, 0);
      } else {
        expect(during, isNot(0));
      }
      await tester.pumpAndSettle();
      expect(tester.widget<Transform>(shakeTransform).transform.storage[12], 0);
    });
  }
}

class _ChallengeRandom implements Random {
  _ChallengeRandom(this.indices);

  final List<int> indices;
  final _random = Random(42);
  int _index = 0;

  @override
  int nextInt(int max) =>
      _index < indices.length ? indices[_index++] : _random.nextInt(max);

  @override
  bool nextBool() => _random.nextBool();

  @override
  double nextDouble() => _random.nextDouble();
}
