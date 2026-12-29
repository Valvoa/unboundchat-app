// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/anon_auth/anon_auth_providers.dart';
import 'package:unboundchat/services/anon_auth/anon_credential_service.dart';

final class _CountingCredentialService extends AnonCredentialService {
  final derivations = <String, Completer<AnonCredentials>>{};
  var calls = 0;

  @override
  Future<AnonCredentials> deriveCredentials(String normalizedPhrase) {
    calls++;
    final completer = Completer<AnonCredentials>();
    derivations[normalizedPhrase] = completer;
    return completer.future;
  }

  void completeFor(String normalizedPhrase) {
    derivations[normalizedPhrase]!.complete(_credentials);
  }
}

final _credentials = AnonCredentials(
  email: '00000000-0000-5000-8000-000000000000@anon.unboundchat.app',
  password: 'derived-password-for-test',
  encryptionSalt: Uint8List(16),
  displayId: '00000000',
  accountId: '00000000-0000-5000-8000-000000000000',
);

void main() {
  late _CountingCredentialService credentialService;
  late ProviderContainer container;

  setUp(() {
    credentialService = _CountingCredentialService();
    container = ProviderContainer(
      overrides: [
        anonCredentialServiceProvider.overrideWithValue(credentialService),
      ],
    );
  });

  tearDown(() => container.dispose());

  AnonAccountCreationNotifier notifier() =>
      container.read(anonAccountCreationProvider.notifier);

  List<String> phrase() => container.read(anonAccountCreationProvider).phrase!;

  test('generating a phrase starts the key derivation immediately', () {
    notifier().generatePhrase();

    expect(credentialService.calls, 1);
  });

  test(
    'confirming the generated phrase reuses the running derivation',
    () async {
      notifier().generatePhrase();
      final pending = notifier().credentialsFor(phrase());

      expect(credentialService.calls, 1);
      credentialService.completeFor(credentialService.derivations.keys.single);
      expect(await pending, same(_credentials));
      expect(credentialService.calls, 1);
    },
  );

  test('a different phrase derives its own credentials', () async {
    notifier().generatePhrase();
    final generated = phrase();
    final other = [...generated]
      ..[0] = generated.first == 'zoo' ? 'abandon' : 'zoo';

    final pending = notifier().credentialsFor(other);

    expect(credentialService.calls, 2);
    credentialService.completeFor(credentialService.derivations.keys.last);
    expect(await pending, same(_credentials));
  });

  test('a failed prefetch is not reused', () async {
    notifier().generatePhrase();
    final normalized = credentialService.derivations.keys.single;
    credentialService.derivations[normalized]!.completeError(
      StateError('isolate failed'),
    );
    await pumpEventQueue();

    final retry = notifier().credentialsFor(phrase());

    expect(credentialService.calls, 2);
    credentialService.completeFor(normalized);
    expect(await retry, same(_credentials));
  });

  test('reset drops the prefetched credentials', () {
    notifier().generatePhrase();
    final generated = phrase();
    notifier().reset();

    unawaited(notifier().credentialsFor(generated));

    expect(credentialService.calls, 2);
  });
  for (final lateFailure in [false, true]) {
    test('closing presentation settles before late derivation '
        '${lateFailure ? 'failure' : 'success'}', () async {
      final owner = notifier().beginPresentation();
      notifier().generatePhrase();
      final normalized = credentialService.derivations.keys.single;
      final pending = notifier().credentialsFor(phrase(), presentation: owner);
      final refusal = expectLater(
        pending,
        throwsA(isA<AnonAccountSetupCancelled>()),
      );
      notifier().endPresentation(owner);
      await refusal.timeout(const Duration(seconds: 2));
      await pumpEventQueue();
      expect(container.read(anonAccountCreationProvider).phrase, isNull);
      if (lateFailure) {
        credentialService.derivations[normalized]!.completeError(
          StateError('synthetic late derivation refusal'),
        );
      } else {
        credentialService.completeFor(normalized);
      }
      await pumpEventQueue();
      expect(owner.isCurrent, isFalse);
      expect(container.read(anonAccountCreationProvider).phrase, isNull);
    });
  }

  test('retired presentation cannot erase a fresh retry phrase', () async {
    final retired = notifier().beginPresentation();
    notifier().generatePhrase();
    final current = notifier().beginPresentation();
    notifier().generatePhrase();
    final fresh = List<String>.of(phrase());
    notifier().endPresentation(retired);
    await pumpEventQueue();
    expect(current.isCurrent, isTrue);
    expect(phrase(), fresh);
    expect(retired.isCurrent, isFalse);
  });
}
