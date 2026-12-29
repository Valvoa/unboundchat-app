// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/local_data/legacy_guest_workspace_service.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';
import 'package:unboundchat/services/sync/sync_identity_guard.dart';
import 'package:unboundchat/services/sync/sync_queue_manager.dart';

import '../../../helpers/test_data_builders.dart';
import '../../../helpers/mock_secure_storage_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;
  late File guestFile;
  late AppDatabase target;
  final targetIdentity = LocalDataIdentity.authenticated('target-user-id');

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    root = await Directory.systemTemp.createTemp('legacy-guest-fast-path-');
    guestFile = File(p.join(root.path, 'chatapp.sqlite'));
    target = AppDatabase.forTesting(
      NativeDatabase.memory(),
      localDataIdentity: targetIdentity,
    );
  });

  tearDown(() async {
    await target.close();
    if (await root.exists()) await root.delete(recursive: true);
  });

  Future<void> createGuestDatabase({required bool withConversation}) async {
    final guest = AppDatabase.forTesting(
      NativeDatabase(guestFile),
      localDataIdentity: const LocalDataIdentity.guest(),
      databaseFileOverride: guestFile,
    );
    await guest.customSelect('SELECT 1').getSingle();
    if (withConversation) {
      await insertTestConversation(guest, title: 'Guest conversation');
    }
    await guest.close();
  }

  LegacyGuestWorkspaceService buildService({
    required LegacyGuestSourceValidator sourceValidator,
    LocalDataDatabaseFileResolver? databaseFileResolver,
    SecureStorageService? guestSecureStorage,
  }) {
    return LegacyGuestWorkspaceService(
      targetIdentity: targetIdentity,
      targetDatabase: target,
      syncQueueManager: SyncQueueManager(target),
      ownershipGuard: SyncIdentityGuard(
        identity: targetIdentity,
        currentSupabaseUserId: () => 'target-user-id',
      ),
      replaceDatabase:
          ({
            required prepare,
            required install,
            required canResumePreviousDatabase,
            finalizeBeforeCommit,
            rollbackSidecars,
            onStage,
          }) async => throw StateError('detection must not replace data'),
      hasAnyRemoteSyncRows: () async => false,
      databaseFileResolver:
          databaseFileResolver ??
          (identity) async => identity.isGuest
              ? guestFile
              : File(p.join(root.path, 'chatapp.account.sqlite')),
      installSecretReader: () async => null,
      appVersionReader: () async => '1.5.124+509',
      sourceValidator: sourceValidator,
      guestSecureStorage: guestSecureStorage,
    );
  }

  test('an empty Guest database skips the full source validation', () async {
    await createGuestDatabase(withConversation: false);
    var validations = 0;
    final service = buildService(
      sourceValidator: (_) async {
        validations++;
      },
    );

    final detection = await service.detect();

    expect(detection.hasLegacyData, isFalse);
    expect(detection.rowCount, 0);
    expect(detection.automaticImportEligible, isFalse);
    expect(validations, 0);
  });

  test('a Guest database with content is still validated once', () async {
    await createGuestDatabase(withConversation: true);
    final validated = <String>[];
    final service = buildService(
      sourceValidator: (source) async => validated.add(source.path),
    );

    final detection = await service.detect();

    expect(detection.hasLegacyData, isTrue);
    expect(detection.rowCount, greaterThan(0));
    expect(validated, [guestFile.path]);
  });

  test(
    'a failed validation still blocks a Guest database with content',
    () async {
      await createGuestDatabase(withConversation: true);
      final service = buildService(
        sourceValidator: (_) async => throw StateError('corrupt'),
      );

      await expectLater(service.detect(), throwsA(isA<StateError>()));
    },
  );

  test('independent detection probes start before either completes', () async {
    await createGuestDatabase(withConversation: false);
    final gate = Completer<void>();
    final started = <String>{};
    final guestStorage = MockSecureStorageService();
    when(guestStorage.exportBackupEncryptionConfiguration).thenAnswer((
      _,
    ) async {
      started.add('guest_backup_configuration');
      await gate.future;
      return null;
    });
    final service = buildService(
      sourceValidator: (_) async {},
      guestSecureStorage: guestStorage,
      databaseFileResolver: (identity) async {
        if (!identity.isGuest) {
          return File(p.join(root.path, 'chatapp.account.sqlite'));
        }
        started.add('guest_database_file');
        await gate.future;
        return guestFile;
      },
    );

    final detection = service.detect();
    for (var turn = 0; turn < 200 && started.length < 2; turn++) {
      await Future<void>.delayed(Duration.zero);
    }

    expect(gate.isCompleted, isFalse);
    expect(started, {'guest_backup_configuration', 'guest_database_file'});

    gate.complete();
    expect((await detection).hasLegacyData, isFalse);
  });
}
