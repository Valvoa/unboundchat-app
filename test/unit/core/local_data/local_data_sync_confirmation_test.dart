// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';

final class _ConfirmationPersistence
    implements LocalDataSyncConfirmationPersistence {
  final requiredIdentities = <LocalDataIdentity>{};
  Completer<void>? writeGate;
  Completer<void>? readGate;

  @override
  Future<bool> isRequired(LocalDataIdentity identity) async {
    final required = requiredIdentities.contains(identity);
    await readGate?.future;
    return required;
  }

  @override
  Future<void> clear(LocalDataIdentity identity) async {
    await writeGate?.future;
    requiredIdentities.remove(identity);
  }

  @override
  Future<void> setRequired(LocalDataIdentity identity) async {
    await writeGate?.future;
    requiredIdentities.add(identity);
  }
}

void main() {
  for (final require in [false, true]) {
    for (final returnToFirst in [false, true]) {
      test(
        'late confirmation write is fenced (require=$require, return=$returnToFirst)',
        () async {
          final first = LocalDataIdentity.authenticated('first');
          final second = LocalDataIdentity.authenticated('second');
          final persistence = _ConfirmationPersistence()
            ..requiredIdentities.addAll([first, second]);
          final container = ProviderContainer(
            overrides: [
              localDataSyncConfirmationPersistenceProvider.overrideWithValue(
                persistence,
              ),
            ],
          );
          addTearDown(container.dispose);
          final identities = container.read(localDataIdentityProvider.notifier);
          identities.setForTesting(first);
          final controller = container.read(
            localDataSyncConfirmationProvider.notifier,
          );
          await controller.activate(first);
          final gate = Completer<void>();
          persistence.writeGate = gate;
          final write = require
              ? controller.requireConfirmation(first)
              : controller.confirm(first);
          identities.setForTesting(second);
          await controller.activate(second);
          final target = returnToFirst ? first : second;
          if (returnToFirst) {
            if (require) persistence.requiredIdentities.remove(first);
            identities.setForTesting(first);
            await controller.activate(first);
          }
          final expectedRequired = persistence.requiredIdentities.contains(
            target,
          );
          gate.complete();
          await write;
          final state = container.read(localDataSyncConfirmationProvider);
          expect(state.identity, target);
          expect(state.isRequired, expectedRequired);
          expect(persistence.requiredIdentities.contains(first), require);
        },
      );
    }
  }

  test(
    'pending and superseded activation cannot grant upload consent',
    () async {
      final first = LocalDataIdentity.authenticated('first');
      final second = LocalDataIdentity.authenticated('second');
      final persistence = _ConfirmationPersistence()
        ..requiredIdentities.add(second);
      final container = ProviderContainer(
        overrides: [
          localDataSyncConfirmationPersistenceProvider.overrideWithValue(
            persistence,
          ),
        ],
      );
      addTearDown(container.dispose);
      final identities = container.read(localDataIdentityProvider.notifier);
      identities.setForTesting(first);
      final controller = container.read(
        localDataSyncConfirmationProvider.notifier,
      );
      final gate = Completer<void>();
      persistence.readGate = gate;
      final firstActivation = controller.activate(first);
      final pending = container
          .read(localDataSyncConfirmationProvider)
          .isRequired;
      identities.setForTesting(second);
      persistence.readGate = null;
      await controller.activate(second);
      gate.complete();
      await firstActivation;
      expect(pending, isTrue);
      expect(
        container.read(localDataSyncConfirmationProvider).identity,
        second,
      );
      expect(controller.isRequiredFor(second), isTrue);
      expect(controller.isRequiredFor(first), isTrue);
    },
  );
}
