// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/e2e/data/hermes_migration_store.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late List<String> logs;
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    logs = [];
    AppLogger.instance.installSessionSink(logs.add);
  });
  tearDown(AppLogger.instance.clearSessionSink);

  test(
    'local association survives restart and remains isolated per identity',
    () async {
      final a = LocalDataIdentity.authenticated('a');
      final b = LocalDataIdentity.authenticated('b');
      final container = ProviderContainer();
      addTearDown(container.dispose);
      container.read(localDataIdentityProvider.notifier).setForTesting(a);
      final store = container.read(hermesMigrationStoreProvider);
      await Future.wait([
        store.record('simple-a', 'encrypted-a'),
        store.record('simple-b', 'encrypted-b'),
      ]);
      final reopened = HermesMigrationStore(
        LocalDataPreferences.getInstance(a),
        requireCurrent: () {},
      );
      expect(await reopened.load(), {
        'simple-a': 'encrypted-a',
        'simple-b': 'encrypted-b',
      });
      container.read(localDataIdentityProvider.notifier).setForTesting(b);
      expect(await container.read(hermesMigrationsProvider.future), isEmpty);
      await store.record('retired', 'new');
      expect(await container.read(hermesMigrationsProvider.future), isEmpty);
      expect(
        logs.any(
          (l) =>
              l.contains('ui.hermes_migration_preference.failed') &&
              l.contains('errorCode=hermes_migration_preference_failed'),
        ),
        isTrue,
      );
    },
  );

  test('pending preference read cannot write into a retired owner', () async {
    final preferences = Completer<LocalDataPreferences>();
    var current = true;
    final store = HermesMigrationStore(
      preferences.future,
      requireCurrent: () {
        if (!current) throw StateError('private-canary');
      },
    );
    final write = store.record('old', 'encrypted');
    current = false;
    preferences.complete(
      await LocalDataPreferences.getInstance(const LocalDataIdentity.guest()),
    );
    await write;
    expect(
      (await SharedPreferences.getInstance()).getString(
        HermesMigrationStore.storageKey,
      ),
      isNull,
    );
    expect(
      logs.any((l) => l.contains('ui.hermes_migration_preference.failed')),
      isTrue,
    );
    expect(logs.join(), isNot(contains('private-canary')));
  });

  for (final writing in [false, true]) {
    test(
      'preference ${writing ? 'write' : 'read'} failure is diagnosed without content',
      () async {
        final container = ProviderContainer(
          overrides: [
            localDataSharedPreferencesProvider(
              const LocalDataIdentity.guest(),
            ).overrideWith((_) async {
              if (!writing) throw StateError('private-canary');
              return _RefusingPreferences();
            }),
          ],
        );
        addTearDown(container.dispose);
        final store = container.read(hermesMigrationStoreProvider);
        if (writing) {
          await store.record('simple', 'encrypted');
        } else {
          await expectLater(store.load(), throwsStateError);
        }
        expect(
          logs.any(
            (l) =>
                l.contains('ui.hermes_migration_preference.failed') &&
                l.contains('errorCode=hermes_migration_preference_failed') &&
                l.contains('errorRuntimeType=StateError'),
          ),
          isTrue,
        );
        expect(logs.join(), isNot(contains('private-canary')));
      },
    );
  }

  for (final (source, encrypted) in [
    ('', 'encrypted'),
    ('simple', ''),
    ('same', 'same'),
  ]) {
    test(
      'invalid migration association never persists ($source, $encrypted)',
      () async {
        final store = HermesMigrationStore(
          LocalDataPreferences.getInstance(const LocalDataIdentity.guest()),
          requireCurrent: () {},
        );
        await store.record(source, encrypted);
        expect(
          (await SharedPreferences.getInstance()).getString(
            HermesMigrationStore.storageKey,
          ),
          isNull,
        );
        expect(
          logs.any(
            (line) =>
                line.contains('ui.hermes_migration_preference.failed') &&
                line.contains('errorCode=hermes_migration_preference_failed'),
          ),
          isTrue,
        );
      },
    );
  }

  test('malformed local metadata is diagnosed and never guessed', () async {
    SharedPreferences.setMockInitialValues({
      HermesMigrationStore.storageKey: 'private-canary',
    });
    final store = HermesMigrationStore(
      LocalDataPreferences.getInstance(const LocalDataIdentity.guest()),
      requireCurrent: () {},
    );
    await expectLater(store.load(), throwsFormatException);
    expect(
      logs.any(
        (l) =>
            l.contains('ui.hermes_migration_preference.failed') &&
            l.contains('errorRuntimeType=FormatException'),
      ),
      isTrue,
    );
    expect(logs.join(), isNot(contains('private-canary')));
  });
}

class _RefusingPreferences implements SharedPreferences {
  @override
  String? getString(String key) => null;
  @override
  Future<bool> setString(String key, String value) async => false;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
