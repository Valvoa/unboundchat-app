// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/features/settings/presentation/screens/recovery_phrase_entry_screen.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/anon_auth/anon_auth_providers.dart';

import '../../helpers/service_failure_logs.dart';
import '../../helpers/test_app.dart';

void main() {
  // Public BIP39 zero-entropy vector, never an account credential.
  final phrase = [...List.filled(11, 'abandon'), 'about'];
  for (final (input, message, reason) in [
    (
      '${phrase.join(' ')} zoo',
      'Enter exactly 12 words. The pasted phrase contains more than 12.',
      'excess_words',
    ),
    (
      List.filled(12, 'abandon').join(' '),
      'Check every word and its order against your saved recovery phrase.',
      'invalid_checksum',
    ),
    (
      'abandon',
      'Enter all 12 words from your recovery phrase.',
      'missing_words',
    ),
  ]) {
    testWidgets('recovery explains $reason and clears it on correction', (
      tester,
    ) async {
      final logs = captureServiceFailureLogs();
      final container = ProviderContainer();
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox());
        container.dispose();
      });
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async =>
            call.method == 'Clipboard.getData' ? {'text': input} : null,
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        ),
      );
      await tester.pumpWidget(
        createTestApp(
          overrides: const [],
          child: UncontrolledProviderScope(
            container: container,
            child: const RecoveryPhraseEntryScreen(),
          ),
        ),
      );
      // A single word intentionally uses the existing per-word paste path.
      if (reason == 'missing_words') {
        container.read(anonAccountRecoveryProvider.notifier).pastePhrase(input);
      } else {
        await tester.tap(find.text('Paste Phrase'));
      }
      await tester.pumpAndSettle();
      expect(find.text(message), findsOneWidget);
      expect(container.read(anonAccountRecoveryProvider).isValid, isFalse);
      expect(logs.join(), contains('reason=$reason'));
      expect(logs.join(), isNot(contains('abandon')));
      container
          .read(anonAccountRecoveryProvider.notifier)
          .pastePhrase(phrase.join(' '));
      await tester.pumpAndSettle();
      expect(find.text(message), findsNothing);
      expect(container.read(anonAccountRecoveryProvider).isValid, isTrue);
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
    });
  }

  testWidgets('Back returns no result, the same as system back', (
    tester,
  ) async {
    final container = ProviderContainer();
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox());
      container.dispose();
    });
    final results = <bool?>[];
    // The only provider scope lives inside the pushed route and leaves with
    // it. The screen resets its form provider in dispose, and Riverpod's
    // debug check rejects that under a scope that is still mounted.
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        theme: AppTheme.light,
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () async => results.add(
              await Navigator.of(context).push<bool>(
                MaterialPageRoute(
                  builder: (_) => UncontrolledProviderScope(
                    container: container,
                    child: const RecoveryPhraseEntryScreen(),
                  ),
                ),
              ),
            ),
            child: const Text('open'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    expect(find.byType(RecoveryPhraseEntryScreen), findsOneWidget);

    await tester.tap(find.byTooltip('Back'));
    await tester.pumpAndSettle();

    expect(find.byType(RecoveryPhraseEntryScreen), findsNothing);
    expect(results, [null]);
  });
}
