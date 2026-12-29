// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/services/local_data/riverpod_local_data_partition_hooks.dart';

// Start fresh replaces a database whose open failed (decrypt_failed on a live
// power-cut repro). Closing it must not retry that open, or set-aside never
// moves a file and the user stays on the startup error screen.
void main() {
  final hooksProvider = Provider((ref) => RiverpodLocalDataPartitionHooks(ref));

  test('closing a database that never opened does not open it', () async {
    var opens = 0;
    final database = AppDatabase.forTesting(
      LazyDatabase(() async {
        opens++;
        throw StateError('unreadable database');
      }),
    );
    final container = ProviderContainer(
      overrides: [databaseProvider.overrideWithValue(database)],
    );
    addTearDown(container.dispose);
    container.read(databaseProvider);

    await container.read(hooksProvider).closeDatabaseIfActive();

    expect(database.hasOpened, isFalse);
    expect(opens, 0);
  });

  test('an opened database reports that it opened', () async {
    final database = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(database.close);
    await database.customSelect('SELECT 1').get();
    expect(database.hasOpened, isTrue);
  });
}
