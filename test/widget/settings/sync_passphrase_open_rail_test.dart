// SPDX-License-Identifier: MIT
import 'dart:ui' show CheckedState, Tristate;

import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/settings/presentation/widgets/dialog_primitives.dart';
import 'package:unboundchat/features/settings/presentation/widgets/sync_passphrase_dialog.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';
import 'package:unboundchat/shared/utils/app_overlays.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/password_strength_meter.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/test_app.dart';

void main() {
  setUpAll(loadDesignGoldenFonts);

  for (final key in [LogicalKeyboardKey.enter, LogicalKeyboardKey.space]) {
    testWidgets('acknowledgement supports keyboard ${key.keyLabel}', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(800, 1200);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        createTestApp(
          overrides: const [],
          child: const Scaffold(body: SyncPassphraseDialog(isNewUser: true)),
        ),
      );
      await tester.enterText(find.byType(TextField).first, 'LongPassphrase123');
      await tester.enterText(find.byType(TextField).last, 'LongPassphrase123');
      await tester.pump();
      final warning = find.text(
        AppLocalizationsEn().iUnderstandPassphraseWarning,
      );
      final submit = find.widgetWithText(
        AppDialogButton,
        AppLocalizationsEn().createAndContinue,
      );
      expect(tester.widget<AppDialogButton>(submit).onPressed, isNull);
      for (var tabs = 0; tabs < 12; tabs++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pump();
        if (tester.getSemantics(warning).flagsCollection.isFocused ==
            Tristate.isTrue) {
          break;
        }
      }
      expect(
        tester.getSemantics(warning).flagsCollection.isFocused ==
            Tristate.isTrue,
        true,
      );
      expect(
        tester.getSemantics(warning).flagsCollection.isChecked !=
            CheckedState.none,
        true,
      );
      expect(
        tester
            .getSemantics(warning)
            .getSemanticsData()
            .hasAction(SemanticsAction.tap),
        true,
      );
      expect(
        tester.getSemantics(warning).flagsCollection.isChecked ==
            CheckedState.isTrue,
        false,
      );
      await tester.sendKeyEvent(key);
      await tester.pump();
      expect(
        tester.getSemantics(warning).flagsCollection.isChecked ==
            CheckedState.isTrue,
        true,
      );
      expect(tester.widget<AppDialogButton>(submit).onPressed, isNotNull);
      await tester.sendKeyEvent(key);
      await tester.pump();
      expect(
        tester.getSemantics(warning).flagsCollection.isChecked ==
            CheckedState.isTrue,
        false,
      );
      expect(tester.widget<AppDialogButton>(submit).onPressed, isNull);
    });
  }

  for (final scale in [1.5, 2.0]) {
    testWidgets('passphrase actions wrap at 320dp and text scale $scale', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(320, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final anchor = GlobalKey();
      await tester.pumpWidget(
        createTestApp(
          overrides: const [],
          child: Scaffold(body: SizedBox(key: anchor)),
        ),
      );
      final result = showAppDialog<PassphraseDialogResult>(
        context: anchor.currentContext!,
        builder: (context) => MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(textScaler: TextScaler.linear(scale)),
          child: const SyncPassphraseDialog(isNewUser: true),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      final cancel = find.widgetWithText(
        AppDialogButton,
        AppLocalizationsEn().cancel,
      );
      final create = find.widgetWithText(
        AppDialogButton,
        AppLocalizationsEn().createAndContinue,
      );
      final cancelRect = tester.getRect(cancel);
      final createRect = tester.getRect(create);
      expect(createRect.top, greaterThanOrEqualTo(cancelRect.bottom));
      final dialogRect = tester.getRect(find.byType(AppDialog));
      for (final rect in [cancelRect, createRect]) {
        expect(rect.width, greaterThanOrEqualTo(44));
        expect(rect.height, greaterThanOrEqualTo(44));
        expect(rect.left, greaterThanOrEqualTo(dialogRect.left));
        expect(rect.right, lessThanOrEqualTo(dialogRect.right));
        expect(rect.bottom, lessThanOrEqualTo(800));
      }
      await tester.tap(cancel);
      await tester.pumpAndSettle();
      expect((await result)!.passphrase, isNull);
    });
  }

  testWidgets('passphrase strength and repeated value update as typed', (
    tester,
  ) async {
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: const Scaffold(body: SyncPassphraseDialog(isNewUser: true)),
      ),
    );
    expect(
      tester.getSemantics(find.byType(PasswordStrengthMeter)).value,
      '0 / 4',
    );
    await tester.enterText(find.byType(TextField).first, 'LongPassphrase123');
    await tester.pump();
    expect(
      tester.getSemantics(find.byType(PasswordStrengthMeter)).value,
      '4 / 4',
    );
    await tester.enterText(find.byType(TextField).last, 'different');
    await tester.pump();
    expect(find.text('Passphrases do not match'), findsOneWidget);
  });

  testWidgets('submitted mismatch appears once', (tester) async {
    tester.view.physicalSize = const Size(800, 2000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: const Scaffold(body: SyncPassphraseDialog(isNewUser: true)),
      ),
    );
    await tester.enterText(find.byType(TextField).first, 'LongPassphrase123');
    await tester.enterText(find.byType(TextField).last, 'LongPassphrase12X');
    await tester.tap(find.text('I understand I must remember this passphrase'));
    await tester.pump();
    await tester.tap(find.text('Create & Continue'));
    await tester.pump();
    expect(find.text('Passphrases do not match'), findsOneWidget);
  });

  // chatapp-vi098: unlocking an existing passphrase must not tell the user to
  // invent a new one.
  for (final isNewUser in [true, false]) {
    testWidgets('passphrase field hint fits the mode (isNewUser=$isNewUser)', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(800, 1600);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        createTestApp(
          overrides: const [],
          child: Scaffold(body: SyncPassphraseDialog(isNewUser: isNewUser)),
        ),
      );
      final l10n = AppLocalizationsEn();
      final expected = isNewUser
          ? l10n.passphraseHint
          : l10n.passphraseUnlockHint;
      final unexpected = isNewUser
          ? l10n.passphraseUnlockHint
          : l10n.passphraseHint;
      final field = find.byType(TextField).first;
      expect(tester.widget<TextField>(field).decoration?.hintText, expected);
      expect(find.text(unexpected), findsNothing);
      final data = tester.getSemantics(field).getSemanticsData();
      expect('${data.label} ${data.hint}', contains(l10n.passphrase));
      expect('${data.label} ${data.hint}', contains(expected));
    });
  }

  // chatapp-7uhu0: the remaining count shows from the first wrong attempt,
  // with one line saying what happens at the limit.
  group('remaining attempts', () {
    const limit = 10;
    final l10n = AppLocalizationsEn();

    Future<void> pumpUnlock(
      WidgetTester tester, {
      int? remaining,
      bool isLockedOut = false,
      bool identityResetOffered = false,
    }) async {
      tester.view.physicalSize = const Size(800, 1600);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        createTestApp(
          overrides: const [],
          child: Scaffold(
            body: SyncPassphraseDialog(
              isNewUser: false,
              remainingAttempts: remaining,
              maxAttempts: limit,
              isLockedOut: isLockedOut,
              identityResetOffered: identityResetOffered,
            ),
          ),
        ),
      );
    }

    for (final remaining in [9, 1]) {
      testWidgets('shows the count and the limit at $remaining remaining', (
        tester,
      ) async {
        final semantics = tester.ensureSemantics();
        await pumpUnlock(tester, remaining: remaining);
        final count = l10n.passphraseAttemptsRemaining(remaining);
        final note = l10n.passphraseLockoutLimitNote(limit);
        expect(find.text(count), findsOneWidget);
        expect(find.text(note), findsOneWidget);
        expect(note, contains('$limit'));
        // One live region carries both lines, so the change is announced.
        final data = tester.getSemantics(find.text(count)).getSemanticsData();
        expect(data.flagsCollection.isLiveRegion, isTrue);
        expect(data.label, contains(count));
        expect(data.label, contains(note));
        semantics.dispose();
      });
    }

    for (final remaining in [null, limit]) {
      testWidgets('shows no count before a wrong attempt or after a correct '
          'passphrase reset the counter (remaining=$remaining)', (
        tester,
      ) async {
        await pumpUnlock(tester, remaining: remaining);
        expect(find.textContaining('remaining'), findsNothing);
        expect(find.text(l10n.passphraseLockoutLimitNote(limit)), findsNothing);
      });
    }

    for (final offered in [false, true]) {
      testWidgets('locked-out dialog is unchanged (resetOffered=$offered)', (
        tester,
      ) async {
        await pumpUnlock(
          tester,
          remaining: 0,
          isLockedOut: true,
          identityResetOffered: offered,
        );
        expect(find.text(l10n.passphraseLockedOut), findsOneWidget);
        expect(find.text(l10n.passphraseAttemptsRemaining(0)), findsNothing);
        expect(find.text(l10n.passphraseLockoutLimitNote(limit)), findsNothing);
        expect(find.byType(TextField), findsNothing);
      });
    }

    for (final (factor, brightness) in [
      (DesignGoldenFormFactor.mobile, Brightness.light),
      (DesignGoldenFormFactor.mobile, Brightness.dark),
      (DesignGoldenFormFactor.desktop, Brightness.light),
    ]) {
      final size = factor == DesignGoldenFormFactor.mobile
          ? 'phone'
          : 'desktop';
      final mode = brightness == Brightness.light ? 'light' : 'dark';
      testWidgets('sync passphrase unlock count $size $mode golden', (
        tester,
      ) async {
        prepareDesignGoldenViewport(tester, factor);
        await pumpDesignGolden(
          tester,
          home: Scaffold(
            body: Center(
              child: Dialog(
                child: SyncPassphraseDialog(
                  isNewUser: false,
                  remainingAttempts: 9,
                  maxAttempts: limit,
                  errorMessage: l10n.wrongPassphrase,
                ),
              ),
            ),
          ),
          brightness: brightness,
          formFactor: factor,
        );
        await expectLater(
          find.byType(Scaffold),
          matchesGoldenFile(
            'goldens/sync_passphrase_unlock_count_${mode}_$size.png',
          ),
        );
      });
    }
  });

  testWidgets('sync passphrase unlock desktop light golden', (tester) async {
    prepareDesignGoldenViewport(tester, DesignGoldenFormFactor.desktop);
    await pumpDesignGolden(
      tester,
      home: const Scaffold(
        body: Center(
          child: Dialog(child: SyncPassphraseDialog(isNewUser: false)),
        ),
      ),
      brightness: Brightness.light,
      formFactor: DesignGoldenFormFactor.desktop,
    );
    await expectLater(
      find.byType(Scaffold),
      matchesGoldenFile('goldens/sync_passphrase_unlock_light_desktop.png'),
    );
  });

  for (final factor in DesignGoldenFormFactor.values) {
    for (final brightness in Brightness.values) {
      final size = factor == DesignGoldenFormFactor.mobile
          ? 'phone'
          : 'desktop';
      final mode = brightness == Brightness.light ? 'light' : 'dark';
      testWidgets('sync passphrase $size $mode golden', (tester) async {
        prepareDesignGoldenViewport(tester, factor);
        await pumpDesignGolden(
          tester,
          home: const Scaffold(
            body: Center(
              child: Dialog(child: SyncPassphraseDialog(isNewUser: true)),
            ),
          ),
          brightness: brightness,
          formFactor: factor,
        );
        await expectLater(
          find.byType(Scaffold),
          matchesGoldenFile('goldens/sync_passphrase_${mode}_$size.png'),
        );
      });
    }
  }
}
