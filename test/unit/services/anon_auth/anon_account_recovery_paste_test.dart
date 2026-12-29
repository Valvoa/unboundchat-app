// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/anon_auth/anon_auth_providers.dart';
import 'package:unboundchat/services/anon_auth/anon_credential_service.dart';

import '../../../helpers/service_failure_logs.dart';

// Public BIP39 zero-entropy test vector, never an account credential.
final _phrase = [...List.filled(11, 'abandon'), 'about'];

class _CountingCredentialService extends AnonCredentialService {
  int calls = 0;

  @override
  Future<AnonCredentials> deriveCredentials(String normalizedPhrase) {
    calls++;
    return Future.error(StateError('Unexpected derivation of rejected input'));
  }
}

void main() {
  late ProviderContainer container;
  late AnonAccountRecoveryNotifier notifier;
  late _CountingCredentialService credentials;

  setUp(() {
    credentials = _CountingCredentialService();
    container = ProviderContainer(
      overrides: [anonCredentialServiceProvider.overrideWithValue(credentials)],
    );
    notifier = container.read(anonAccountRecoveryProvider.notifier);
  });

  tearDown(() => container.dispose());

  AnonAccountRecoveryState state() =>
      container.read(anonAccountRecoveryProvider);

  for (final count in [13, 15, 18, 21, 24]) {
    test('rejects $count words before accepting a valid prefix', () async {
      final logs = captureServiceFailureLogs();
      final before = state();
      final input = [..._phrase, ...List.filled(count - 12, 'zoo')].join(' ');

      notifier.pastePhrase(input);

      expect(state().words, before.words);
      expect(state().wordValidation, before.wordValidation);
      expect(state().isValid, isFalse);
      expect(await notifier.getCredentials(), isNull);
      expect(credentials.calls, 0);
      expect(
        logs,
        contains(
          allOf(
            contains('event=auth.account_recovery.failed'),
            contains('phase=paste'),
            contains('reason=excess_words'),
            contains('wordCount=$count'),
            contains('errorCode=operation_invalid_argument'),
            contains('errorRuntimeType=ArgumentError'),
          ),
        ),
      );
      expect(logs.join('\n'), isNot(contains(input)));
      expect(logs.join('\n'), isNot(contains('abandon')));
      expect(logs.join('\n'), isNot(contains('zoo')));
    });
  }

  for (final (input, reason) in [
    ('   \t', 'empty_phrase'),
    ('abandon', 'missing_words'),
    (List.filled(12, 'notaword').join(' '), 'invalid_word'),
    (List.filled(12, 'abandon').join(' '), 'invalid_checksum'),
    ([...List.filled(11, 'abandon'), 'аbout'].join(' '), 'invalid_word'),
  ]) {
    test('paste diagnoses $reason without content', () async {
      final logs = captureServiceFailureLogs();
      notifier.pastePhrase(input);
      expect(state().isValid, isFalse);
      expect(await notifier.getCredentials(), isNull);
      expect(credentials.calls, 0);
      expect(
        logs,
        contains(
          allOf(
            contains('event=auth.account_recovery.failed'),
            contains('phase=paste'),
            contains('reason=$reason'),
            contains('errorCode=operation_invalid_argument'),
          ),
        ),
      );
      expect(logs.join(), isNot(contains('abandon')));
      expect(logs.join(), isNot(contains('notaword')));
      expect(logs.join(), isNot(contains('аbout')));
    });
  }

  for (final (lastWord, reason) in [
    ('abandon', 'invalid_checksum'),
    ('аbout', 'invalid_word'),
  ]) {
    test('completed typing diagnoses $reason without content', () async {
      final logs = captureServiceFailureLogs();
      for (var i = 0; i < 11; i++) {
        notifier.updateWord(i, 'abandon');
      }
      notifier.updateWord(11, lastWord);
      expect(state().isValid, isFalse);
      expect(await notifier.getCredentials(), isNull);
      expect(credentials.calls, 0);
      expect(
        logs,
        contains(
          allOf(
            contains('event=auth.account_recovery.failed'),
            contains('phase=edit'),
            contains('reason=$reason'),
            contains('errorCode=operation_invalid_argument'),
          ),
        ),
      );
      expect(logs.join(), isNot(contains('abandon')));
      expect(logs.join(), isNot(contains(lastWord)));
    });
  }

  test('rejecting excess words retains partial entry', () {
    notifier.updateWord(0, 'zoo');
    final before = state();

    notifier.pastePhrase('${_phrase.join(' ')} zoo');

    expect(state().words, before.words);
    expect(state().wordValidation, before.wordValidation);
    expect(state().isValid, isFalse);
  });

  test(
    'rejected paste disables a previously valid phrase until corrected',
    () async {
      notifier.pastePhrase(_phrase.join(' '));
      expect(state().isValid, isTrue);
      final before = state();

      notifier.pastePhrase('${_phrase.join(' ')} zoo');

      expect(state().words, before.words);
      expect(state().wordValidation, before.wordValidation);
      expect(state().isValid, isFalse);
      expect(await notifier.getCredentials(), isNull);
      expect(credentials.calls, 0);

      notifier.pastePhrase(_phrase.join(' '));
      expect(state().isValid, isTrue);
    },
  );

  test('preserves mixed separators and case normalization', () {
    final separators = [' ', ',', '\n', '\r', '\t', ', \n'];
    final input = StringBuffer('  ');
    for (var i = 0; i < _phrase.length; i++) {
      input.write(_phrase[i].toUpperCase());
      input.write(separators[i % separators.length]);
    }

    notifier.pastePhrase(input.toString());

    expect(state().words, _phrase);
    expect(state().wordValidation, everyElement(isTrue));
    expect(state().isValid, isTrue);
  });

  test('pads partial input and permits completion by typing', () {
    notifier.pastePhrase(_phrase.take(11).join(',\t'));

    expect(state().words, [..._phrase.take(11), '']);
    expect(state().wordValidation, [...List.filled(11, true), null]);
    expect(state().isValid, isFalse);

    notifier.updateWord(11, 'ABOUT');
    expect(state().words, _phrase);
    expect(state().isValid, isTrue);
  });
}
