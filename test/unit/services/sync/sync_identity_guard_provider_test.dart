// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';

// Inject stale publications independently of the notifier's activation fence:
// the upload boundary must reject mismatched ownership on its own.
class _ConfirmationPublications extends LocalDataSyncConfirmationNotifier {
  @override
  LocalDataSyncConfirmationState build() => LocalDataSyncConfirmationState(
    identity: ref.read(localDataIdentityProvider),
    isRequired: true,
  );

  void publish(LocalDataIdentity identity, {required bool required}) {
    state = LocalDataSyncConfirmationState(
      identity: identity,
      isRequired: required,
    );
  }

  Future<void> publishLateConfirmation(
    LocalDataIdentity identity,
    Future<void> settlement,
  ) async {
    await settlement;
    publish(identity, required: false);
  }
}

void main() {
  test(
    'account A late confirmation never opens account B upload gate',
    () async {
      final first = LocalDataIdentity.authenticated('account-a');
      final second = LocalDataIdentity.authenticated('account-b');
      final publications = _ConfirmationPublications();
      final container = ProviderContainer(
        overrides: [
          localDataSyncConfirmationProvider.overrideWith(() => publications),
        ],
      );
      addTearDown(container.dispose);
      final identities = container.read(localDataIdentityProvider.notifier);
      identities.setForTesting(first);
      container.read(localDataSyncConfirmationProvider);
      final settlement = Completer<void>();
      final outgoing = publications.publishLateConfirmation(
        first,
        settlement.future,
      );

      identities.setForTesting(second);
      publications.publish(second, required: true);
      expect(
        container.read(syncIdentityGuardProvider).syncConfirmationRequired,
        isTrue,
      );

      settlement.complete();
      await outgoing;
      expect(container.read(localDataSyncConfirmationProvider).identity, first);
      final guard = container.read(syncIdentityGuardProvider);
      expect(guard.identity, second);
      expect(guard.syncConfirmationRequired, isTrue);

      // Only consent owned by B can open B's upload gate.
      publications.publish(second, required: false);
      expect(
        container.read(syncIdentityGuardProvider).syncConfirmationRequired,
        isFalse,
      );
    },
  );

  test('another account required confirmation also keeps upload blocked', () {
    final first = LocalDataIdentity.authenticated('account-a');
    final second = LocalDataIdentity.authenticated('account-b');
    final publications = _ConfirmationPublications();
    final container = ProviderContainer(
      overrides: [
        localDataSyncConfirmationProvider.overrideWith(() => publications),
      ],
    );
    addTearDown(container.dispose);
    container.read(localDataIdentityProvider.notifier).setForTesting(second);
    container.read(localDataSyncConfirmationProvider);
    publications.publish(first, required: true);

    expect(
      container.read(syncIdentityGuardProvider).syncConfirmationRequired,
      isTrue,
    );
  });
}
