// SPDX-License-Identifier: MIT
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/hermes/hermes_messenger_provider.dart';

void main() {
  test(
    'media aliases the active messenger repository and follows its replacement',
    () async {
      final first = AppDatabase.forTesting(NativeDatabase.memory());
      AppDatabase? second;
      final container = ProviderContainer(
        overrides: [databaseProvider.overrideWithValue(first)],
      );
      addTearDown(() async {
        container.dispose();
        await first.close();
        await second?.close();
      });
      final media = container.read(hermesMediaStorageRepositoryProvider);
      expect(
        identical(media, container.read(hermesMessengerRepositoryProvider)),
        isTrue,
      );
      expect(
        identical(media, container.read(hermesRichMessengerRepositoryProvider)),
        isTrue,
      );
      expect(
        identical(
          media,
          container.read(hermesInteractiveMessengerRepositoryProvider),
        ),
        isTrue,
      );
      expect(
        identical(media, container.read(hermesRecoveryRepositoryProvider)),
        isTrue,
      );
      await first.close();
      second = AppDatabase.forTesting(NativeDatabase.memory());
      container.updateOverrides([databaseProvider.overrideWithValue(second)]);
      final replacement = container.read(hermesMediaStorageRepositoryProvider);
      expect(identical(media, replacement), isFalse);
      expect(
        identical(
          replacement,
          container.read(hermesMessengerRepositoryProvider),
        ),
        isTrue,
      );
    },
  );

  test(
    'Guest media access does not initialize a database or lifetime owner',
    () {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      expect(
        container.read(localDataIdentityProvider),
        const LocalDataIdentity.guest(),
      );
      expect(container.read(hermesMediaVaultProvider), isNull);
      expect(container.exists(databaseProvider), isFalse);
      expect(container.exists(hermesMediaStorageRepositoryProvider), isFalse);
    },
  );
}
