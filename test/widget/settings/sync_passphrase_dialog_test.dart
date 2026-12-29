// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/settings/presentation/widgets/sync_passphrase_dialog.dart';
import 'package:unboundchat/features/settings/presentation/widgets/sync_reset_paused_dialog.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/shared/utils/app_overlays.dart';

import '../../helpers/test_app.dart';

/// Opens the dialog the way its hosts do and records what it returns.
Future<List<PassphraseDialogResult?>> _open(
  WidgetTester tester, {
  required bool isLockedOut,
  required bool identityResetOffered,
}) async {
  final results = <PassphraseDialogResult?>[];
  await tester.pumpWidget(
    createTestApp(
      overrides: const [],
      child: Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () async {
              results.add(
                await showAppDialog<PassphraseDialogResult>(
                  context: context,
                  barrierDismissible: false,
                  builder: (_) => SyncPassphraseDialog(
                    isNewUser: false,
                    isLockedOut: isLockedOut,
                    remainingAttempts: isLockedOut ? 0 : 10,
                    identityResetOffered: identityResetOffered,
                  ),
                ),
              );
            },
            child: const Text('Open'),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('Open'));
  await tester.pumpAndSettle();
  return results;
}

/// The remote-wipe blocked lines logged while the test runs.
Iterable<String> Function() _captureBlocked() {
  final logs = <String>[];
  AppLogger.instance.installSessionSink(logs.add);
  addTearDown(AppLogger.instance.clearSessionSink);
  return () =>
      logs.where((line) => line.contains('event=sync.remote_wipe.blocked'));
}

Matcher _pausedAt(String entry) =>
    allOf(contains('reason=identity_reset_paused'), contains('entry=$entry'));

void main() {
  final l10n = lookupAppLocalizations(const Locale('en'));

  group('while wiping is paused', () {
    testWidgets('Forgot passphrase explains the pause and goes back to the '
        'passphrase without a wipe', (tester) async {
      final semantics = tester.ensureSemantics();
      final blocked = _captureBlocked();
      final results = await _open(
        tester,
        isLockedOut: false,
        identityResetOffered: false,
      );

      // The entry stays where it was.
      await tester.tap(find.text(l10n.forgotPassphrase));
      await tester.pumpAndSettle();

      expect(find.text(l10n.forgotPassphraseTitle), findsOneWidget);
      // Announced once: no second node repeats the title.
      expect(find.bySemanticsLabel(l10n.forgotPassphraseTitle), findsOneWidget);
      expect(find.text(l10n.syncForgotPassphrasePausedBody), findsOneWidget);
      expect(find.text(l10n.syncResetPausedLocalSafe), findsOneWidget);
      expect(find.text(l10n.wipeAndStartFresh), findsNothing);
      expect(blocked(), [_pausedAt('forgot')]);

      await tester.tap(find.text(l10n.syncBackToPassphrase));
      await tester.pumpAndSettle();

      expect(find.byType(SyncResetPausedDialog), findsNothing);
      expect(find.text(l10n.enterPassphrase), findsOneWidget);
      expect(results, isEmpty, reason: 'the passphrase dialog stays open');

      await tester.tap(find.text(l10n.cancel));
      await tester.pumpAndSettle();
      expect(results.single?.forgotPassphrase, isFalse);
      semantics.dispose();
    });

    testWidgets('locked out shows the paused content and Close cancels', (
      tester,
    ) async {
      final semantics = tester.ensureSemantics();
      final blocked = _captureBlocked();
      final results = await _open(
        tester,
        isLockedOut: true,
        identityResetOffered: false,
      );

      expect(find.text(l10n.passphraseLockedOut), findsOneWidget);
      expect(find.bySemanticsLabel(l10n.passphraseLockedOut), findsOneWidget);
      expect(find.text(l10n.syncLockedOutPausedBody), findsOneWidget);
      expect(find.text(l10n.syncResetPausedLocalSafe), findsOneWidget);
      expect(find.text(l10n.wipeAndStartFresh), findsNothing);
      // Rebuilds do not log again.
      await tester.pump();
      expect(blocked(), [_pausedAt('locked_out')]);

      await tester.tap(find.text(l10n.close));
      await tester.pumpAndSettle();
      semantics.dispose();

      expect(results, hasLength(1));
      expect(results.single?.forgotPassphrase, isFalse);
      expect(results.single?.passphrase, isNull);
    });
  });

  group('once wiping is offered', () {
    testWidgets('Forgot passphrase still confirms and returns forgot', (
      tester,
    ) async {
      final results = await _open(
        tester,
        isLockedOut: false,
        identityResetOffered: true,
      );
      await tester.tap(find.text(l10n.forgotPassphrase));
      await tester.pumpAndSettle();
      expect(find.text(l10n.syncForgotPassphrasePausedBody), findsNothing);

      await tester.tap(find.text(l10n.wipeAndStartFresh));
      await tester.pumpAndSettle();

      expect(results.single?.forgotPassphrase, isTrue);
    });

    testWidgets('locked out still offers Wipe & Start Fresh', (tester) async {
      final blocked = _captureBlocked();
      final results = await _open(
        tester,
        isLockedOut: true,
        identityResetOffered: true,
      );
      expect(find.text(l10n.syncLockedOutPausedBody), findsNothing);
      expect(blocked(), isEmpty);

      await tester.tap(find.text(l10n.wipeAndStartFresh));
      await tester.pumpAndSettle();

      expect(results.single?.forgotPassphrase, isTrue);
    });
  });
}
