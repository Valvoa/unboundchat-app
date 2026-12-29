// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/hermes/hermes_prompt.dart';

void main() {
  const once = HermesPromptOption(
    id: 'once',
    label: 'Dopusti jednom',
    style: HermesPromptOptionStyle.primary,
  );
  const deny = HermesPromptOption(
    id: 'deny',
    label: 'Odbij',
    style: HermesPromptOptionStyle.danger,
  );
  const session = HermesPromptOption(id: 'session', label: 'Dopusti sesiju');
  const always = HermesPromptOption(id: 'always', label: 'Uvijek dopusti');
  bool valid(List<HermesPromptOption> options) =>
      isValidHermesPromptOptions(HermesPromptKind.approval, options);

  test(
    'stock choice sets preserve bounded translated labels and native order',
    () {
      for (final options in [
        [once, deny],
        [once, session, deny],
        [once, always, deny],
        [once, session, always, deny],
        [once, deny, session, always],
      ]) {
        expect(valid(options), isTrue);
      }
    },
  );

  test(
    'approval options reject unknown ids, duplicates and malformed labels',
    () {
      for (final options in [
        [once],
        [session, deny],
        [once, deny, once],
        [once, deny, const HermesPromptOption(id: 'unknown', label: 'Unknown')],
        [once, deny, const HermesPromptOption(id: 'session', label: '')],
        [once, deny, HermesPromptOption(id: 'session', label: 'x' * 76)],
        [once, deny, const HermesPromptOption(id: 'session', label: '\ud800')],
        [
          once,
          deny,
          const HermesPromptOption(
            id: 'session',
            label: 'Session',
            style: HermesPromptOptionStyle.primary,
          ),
        ],
      ]) {
        expect(valid(options), isFalse);
      }
    },
  );
}
