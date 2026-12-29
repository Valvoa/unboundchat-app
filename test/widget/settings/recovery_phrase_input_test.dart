// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/services/anon_auth/anon_auth_providers.dart';
import 'package:unboundchat/features/settings/presentation/widgets/recovery_phrase_input.dart';

import '../../helpers/test_app.dart';

void main() {
  for (final separator in [',', '\t', '\r', '\u00a0']) {
    testWidgets('paste accepts separator ${separator.codeUnitAt(0)}', (
      tester,
    ) async {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final phrase = [...List.filled(11, 'abandon'), 'about'];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async => call.method == 'Clipboard.getData'
            ? {'text': phrase.join(separator)}
            : null,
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
            child: Scaffold(
              body: Consumer(
                builder: (context, ref, _) {
                  final state = ref.watch(anonAccountRecoveryProvider);
                  final notifier = ref.read(
                    anonAccountRecoveryProvider.notifier,
                  );
                  return RecoveryPhraseInput(
                    words: state.words,
                    wordValidation: state.wordValidation,
                    onWordChanged: notifier.updateWord,
                    onPhrasePasted: notifier.pastePhrase,
                    getSuggestions: notifier.getSuggestions,
                  );
                },
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Paste Phrase'));
      await tester.pumpAndSettle();
      expect(container.read(anonAccountRecoveryProvider).words, phrase);
      expect(container.read(anonAccountRecoveryProvider).isValid, isTrue);
    });
  }

  testWidgets(
    'autocomplete selection advances focus and keeps normal traversal',
    (tester) async {
      final words = List.filled(12, '');
      await tester.pumpWidget(
        createTestApp(
          overrides: const [],
          child: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) => RecoveryPhraseInput(
                words: words,
                wordValidation: List.filled(12, null),
                onWordChanged: (index, word) =>
                    setState(() => words[index] = word),
                onPhrasePasted: (_) {},
                getSuggestions: (prefix) => prefix == 'aba' ? ['abandon'] : [],
              ),
            ),
          ),
        ),
      );
      final fields = find.byType(TextField);
      await tester.enterText(fields.first, 'aba');
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(ListTile, 'abandon'));
      await tester.pumpAndSettle();
      expect(words.first, 'abandon');
      expect(
        tester.widget<TextField>(fields.first).controller!.text,
        'abandon',
      );
      expect(tester.widget<TextField>(fields.at(1)).focusNode!.hasFocus, true);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      expect(tester.widget<TextField>(fields.at(2)).focusNode!.hasFocus, true);
      await tester.enterText(fields.at(2), 'ability');
      await tester.testTextInput.receiveAction(TextInputAction.next);
      await tester.pumpAndSettle();
      expect(tester.widget<TextField>(fields.at(3)).focusNode!.hasFocus, true);
      await tester.enterText(fields.at(10), 'aba');
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(ListTile, 'abandon'));
      await tester.pumpAndSettle();
      expect(tester.widget<TextField>(fields.at(11)).focusNode!.hasFocus, true);
      await tester.enterText(fields.last, 'aba');
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(ListTile, 'abandon'));
      await tester.pumpAndSettle();
      expect(words.last, 'abandon');
      expect(tester.takeException(), isNull);
    },
  );
}
