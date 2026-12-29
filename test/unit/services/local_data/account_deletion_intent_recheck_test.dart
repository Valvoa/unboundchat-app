// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/main.dart' as startup;
import 'package:unboundchat/services/local_data/riverpod_local_data_partition_hooks.dart';

import '../../../helpers/departure_erasure_harness.dart';

/// The production intent record. A foreign intent is written raw, as only an
/// outside writer could: the production `create` refuses to replace one.
const _intentKey = 'unboundchat.pending_local_account_erasure_user_id_v1';

String _encodeIntent(LocalDataAccountErasureIntent intent) => jsonEncode({
  'version': 1,
  'user_id': intent.identity.userId,
  'capability': intent.capability,
});

/// One account's on-disk partition: its database file plus `-wal`, a
/// preference and a directory, all under the harness temp root.
final class _Partition {
  _Partition(this.files, this.directory, this.preference);

  final List<File> files;
  final Directory directory;
  final String preference;

  static Future<_Partition> create(LocalDataIdentity identity) async {
    final database = await AppDatabase.getDatabaseFile(identity: identity);
    final files = [database, File('${database.path}-wal')];
    for (final file in files) {
      await file.parent.create(recursive: true);
      await file.writeAsString('synthetic-partition');
    }
    final directory = await AppDirectories.getAttachmentsDirectory(
      identity: identity,
    );
    await File(p.join(directory.path, 'probe.txt')).writeAsString('probe');
    final preference = 'local_data_account_v1.${identity.namespace}.probe';
    final preferences = await SharedPreferences.getInstance();
    await preferences.setString(preference, 'synthetic-preference');
    return _Partition(files, directory, preference);
  }

  Future<bool> intact() async {
    final preferences = await SharedPreferences.getInstance();
    for (final file in files) {
      if (!await file.exists()) return false;
      if (await file.readAsString() != 'synthetic-partition') return false;
    }
    return await File(p.join(directory.path, 'probe.txt')).exists() &&
        preferences.getString(preference) == 'synthetic-preference';
  }

  Future<bool> erased() async {
    final preferences = await SharedPreferences.getInstance();
    for (final file in files) {
      if (await file.exists()) return false;
    }
    return !await directory.exists() && !preferences.containsKey(preference);
  }
}

// Guard B: with another account B present, a cold-start deletion of A touches
// only A's partition and never signs B out. The production intent store runs
// over the harness's in-memory secure-storage plugin.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final h = DepartureErasureHarness();
  late LocalDataAccountErasureIntentPersistence intents;
  late LocalDataAccountErasureIntent sent;

  setUp(() async {
    await h.setUp();
    intents = h.container.read(
      localDataAccountErasureIntentPersistenceProvider,
    );
    sent = await intents.create(h.account);
  });
  tearDown(h.tearDown);

  test('B present: A\'s intent absent after a confirmed send erases only '
      'A', () async {
    final a = await _Partition.create(h.account);
    final b = await _Partition.create(h.other);
    h.signInAs(h.other);
    final requests = <LocalDataAccountErasureIntent>[];

    final identity = await startup.initializeStartupLocalDataIdentity(
      h.container,
      restoredClient: h.client,
      allowPersistedFallback: false,
      hasPendingSetAside: (_) async => false,
      deleteRemoteAccount: (value, {required bool retryHermesCleanup}) async {
        requests.add(value);
        await intents.clear(value);
      },
    );

    expect(identity, h.other);
    expect(requests, [sent]);
    expect(await intents.read(), isNull);
    expect(await a.erased(), isTrue);
    expect(await h.recordsErased(h.accountRecords), isTrue);
    expect(await b.intact(), isTrue);
    expect(await h.recordsKept(h.otherRecords), isTrue);
    expect(await h.otherKeysKept(), isTrue);
    expect(h.user?.id, h.other.userId);
    verifyNever(() => h.auth.signOut(scope: SignOutScope.local));
  });

  test('B present: B\'s intent written during A\'s confirmed send erases '
      'nothing of A or B, and B\'s intent is kept', () async {
    final a = await _Partition.create(h.account);
    final b = await _Partition.create(h.other);
    final foreign = LocalDataAccountErasureIntent(
      identity: h.other,
      capability: base64Encode(List.filled(32, 3)),
    );
    var sends = 0;

    final resumed = await resumePendingLocalAccountErasure(
      h.container,
      returnBlockedIdentity: true,
      deleteRemoteAccount: (_, {required bool retryHermesCleanup}) async {
        sends++;
        h.storage.data[_intentKey] = _encodeIntent(foreign);
      },
    );

    expect(resumed, h.account);
    expect(sends, 1);
    expect(await intents.read(), foreign);
    expect(await h.accountKeysKept(), isTrue);
    expect(await a.intact(), isTrue);
    expect(await b.intact(), isTrue);
    expect(await h.otherKeysKept(), isTrue);
    expect(h.container.read(localDataIdentityProvider), h.account);
  });
}
