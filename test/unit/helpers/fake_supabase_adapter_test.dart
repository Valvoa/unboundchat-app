// SPDX-License-Identifier: MIT
// Smoke tests for fake_supabase_adapter.dart. Verifies the fluent
// chain → FakeSyncServerClient translation works end-to-end for the
// surfaces SyncService, SyncAuthService, and AttachmentSyncService
// rely on.

import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../helpers/fake_supabase_adapter.dart';
import '../../helpers/fake_sync_server.dart';
import '../../helpers/sync_fixtures.dart';

void main() {
  late FakeSyncServer server;
  late FakeSyncServerClient client;
  late FakeSupabaseAdapter adapter;

  setUp(() {
    resetStubRowSequence();
    server = FakeSyncServer.entitled();
    client = server.newClient(userId: 'user-1');
    adapter = FakeSupabaseAdapter(client, userEmail: 'user-1@test.com');
  });

  group('from().select().eq().gt().order()', () {
    test('returns matching rows projected to expected column shape', () async {
      // Seed two folders at different timestamps.
      final f1 = buildEncryptedRow(syncId: 'f-1');
      await client.push(type: SyncEntityType.folder, batch: [f1]);
      final cursor = server
          .findRow(
            userId: 'user-1',
            type: SyncEntityType.folder,
            syncId: 'f-1',
          )!
          .serverUpdatedAt;
      await Future<void>.delayed(const Duration(milliseconds: 5));
      final f2 = buildEncryptedRow(syncId: 'f-2');
      await client.push(type: SyncEntityType.folder, batch: [f2]);

      final result = await adapter
          .from('sync_folders')
          .select()
          .eq('user_id', 'user-1')
          .gt('updated_at', cursor.toUtc().toIso8601String())
          .order('updated_at', ascending: true);

      final rows = result as List;
      expect(rows.length, 1);
      expect(rows.first['sync_id'], 'f-2');
      expect(rows.first['encrypted_data'], isA<String>());
      expect(rows.first.containsKey('encrypted_content'), isFalse);
      expect(rows.first['revision'], 1);
      expect(rows.first['is_deleted'], false);
      expect(rows.first['updated_at'], isA<String>());
    });

    test('.select("sync_id") narrows projection to a single column', () async {
      await client.push(
        type: SyncEntityType.folder,
        batch: [
          buildEncryptedRow(syncId: 'a'),
          buildEncryptedRow(syncId: 'b'),
        ],
      );

      final result = await adapter
          .from('sync_folders')
          .select('sync_id')
          .eq('user_id', 'user-1');

      final rows = (result as List).cast<Map<String, dynamic>>();
      expect(rows.length, 2);
      expect(rows.first.keys, {'sync_id'});
    });

    test('returns user_id only when explicitly selected', () async {
      await adapter.from('sync_conversations').upsert({
        'user_id': 'user-1',
        'sync_id': 'conversation-1',
        'encrypted_data': 'ct',
        'nonce': 'n',
        'revision': 1,
        'is_deleted': false,
      });
      await adapter.from('sync_messages').upsert({
        'user_id': 'user-1',
        'sync_id': 'message-1',
        'conversation_sync_id': 'conversation-1',
        'encrypted_data': 'ct',
        'nonce': 'n',
        'revision': 1,
        'is_deleted': false,
      });

      final wildcard = await adapter
          .from('sync_messages')
          .select()
          .eq('user_id', 'user-1');
      expect((wildcard as List).single, {
        'sync_id': 'message-1',
        'conversation_sync_id': 'conversation-1',
        'encrypted_data': 'ct',
        'nonce': 'n',
        'revision': 1,
        'is_deleted': false,
        'updated_at': isA<String>(),
      });

      final withoutOwner = await adapter
          .from('sync_messages')
          .select('sync_id, conversation_sync_id')
          .eq('user_id', 'user-1');
      expect((withoutOwner as List).single, {
        'sync_id': 'message-1',
        'conversation_sync_id': 'conversation-1',
      });

      final ownerOnly = await adapter
          .from('sync_messages')
          .select('user_id')
          .eq('user_id', 'user-1');
      expect((ownerOnly as List).single, {'user_id': 'user-1'});

      final withOwner = await adapter
          .from('sync_messages')
          .select('user_id, sync_id, conversation_sync_id')
          .eq('user_id', 'user-1');
      expect((withOwner as List).single, {
        'user_id': 'user-1',
        'sync_id': 'message-1',
        'conversation_sync_id': 'conversation-1',
      });
    });
  });

  group('from().upsert()', () {
    test('lands a row visible via the fake', () async {
      await adapter.from('sync_conversations').upsert({
        'user_id': 'user-1',
        'sync_id': 'conv-1',
        'encrypted_data': 'ct',
        'nonce': 'n',
        'is_deleted': false,
        'revision': 1,
        'updated_at': DateTime.now().toUtc().toIso8601String(),
      });

      expect(
        server.rowCount(userId: 'user-1', type: SyncEntityType.conversation),
        1,
      );
      final row = server.findRow(
        userId: 'user-1',
        type: SyncEntityType.conversation,
        syncId: 'conv-1',
      );
      expect(row, isNotNull);
      expect(row!.isDeleted, false);
    });
  });

  group('from("user_sync_profiles").update().eq()', () {
    test('mutates the profile row', () async {
      await client.writeProfile({'sync_version': 0, 'is_deleted': false});

      await adapter
          .from('user_sync_profiles')
          .update({'last_sync_at': '2026-01-01T00:00:00Z'})
          .eq('id', 'user-1');

      final profile = await client.readProfile();
      expect(profile, isNotNull);
      expect(profile!['last_sync_at'], '2026-01-01T00:00:00Z');
    });

    test('released client can initialize an empty profile once', () async {
      await client.writeProfile({
        'id': 'user-1',
        'encryption_salt': null,
        'is_deleted': false,
      });

      await adapter
          .from('user_sync_profiles')
          .update({
            'encryption_salt': 'first-salt',
            'verifier_ciphertext': 'first-verifier',
            'verifier_nonce': 'first-nonce',
          })
          .eq('id', 'user-1');

      final profile = await client.readProfile();
      expect(profile!['encryption_salt'], 'first-salt');
    });

    test('same-salt settings update works but replacement fails', () async {
      await client.writeProfile({
        'id': 'user-1',
        'encryption_salt': 'active-salt',
        'is_deleted': false,
        'verifier_ciphertext': 'active-verifier',
        'verifier_nonce': 'active-nonce',
      });

      await adapter
          .from('user_sync_profiles')
          .update({
            'encryption_salt': 'active-salt',
            'encrypted_settings': 'settings-ciphertext',
          })
          .eq('id', 'user-1');
      expect(
        (await client.readProfile())!['encrypted_settings'],
        'settings-ciphertext',
      );

      await expectLater(
        adapter
            .from('user_sync_profiles')
            .update({'encryption_salt': 'replacement-salt'})
            .eq('id', 'user-1'),
        throwsA(
          isA<StateError>().having(
            (error) => error.message,
            'message',
            contains('cannot be replaced'),
          ),
        ),
      );
      expect((await client.readProfile())!['encryption_salt'], 'active-salt');
    });

    test('legacy initialization kill switch is bounded', () async {
      await client.writeProfile({
        'id': 'user-1',
        'encryption_salt': null,
        'is_deleted': false,
      });
      server.setLegacyProfileInitializationEnabled(false);

      await expectLater(
        adapter
            .from('user_sync_profiles')
            .update({'encryption_salt': 'legacy-first-salt'})
            .eq('id', 'user-1'),
        throwsA(
          isA<StateError>().having(
            (error) => error.message,
            'message',
            contains('Legacy encryption initialization is disabled'),
          ),
        ),
      );

      await adapter.rpc<void>(
        'initialize_own_sync_encryption_v3',
        params: {
          'p_expected_owner': client.userId,
          'p_expected_generation': 0,
          'p_encryption_salt': 'AQEBAQEBAQEBAQEBAQEBAQ==',
          'p_verifier_ciphertext': 'rpc-verifier',
          'p_verifier_nonce': 'rpc-nonce',
        },
      );
      expect(
        (await client.readProfile())!['encryption_salt'],
        'AQEBAQEBAQEBAQEBAQEBAQ==',
      );

      await adapter
          .from('user_sync_profiles')
          .update({
            'encryption_salt': 'AQEBAQEBAQEBAQEBAQEBAQ==',
            'encrypted_settings': 'still-compatible',
          })
          .eq('id', 'user-1');
      expect(
        (await client.readProfile())!['encrypted_settings'],
        'still-compatible',
      );
    });

    test('released client cannot reactivate a deleted profile', () async {
      await client.writeProfile({
        'id': 'user-1',
        'encryption_salt': 'DELETED',
        'is_deleted': true,
      });

      await expectLater(
        adapter
            .from('user_sync_profiles')
            .update({'is_deleted': false})
            .eq('id', 'user-1'),
        throwsA(
          isA<StateError>().having(
            (error) => error.message,
            'message',
            contains('deletion state cannot be changed'),
          ),
        ),
      );
    });

    test('reset guard blocks a released-client upsert race', () async {
      await client.writeProfile({
        'id': 'user-1',
        'encryption_salt': 'old-salt',
        'is_deleted': false,
      });
      await client.wipeAllSyncData();

      await expectLater(
        adapter.from('user_sync_profiles').upsert({
          'id': 'user-1',
          'encryption_salt': 'old-salt',
          'is_deleted': false,
        }),
        throwsA(
          isA<StateError>().having(
            (error) => error.message,
            'message',
            contains('Explicit encryption reset initialization required'),
          ),
        ),
      );
      final profile = await client.readProfile();
      expect(profile!['encryption_salt'], 'DELETED');
      expect(profile['is_deleted'], isTrue);
    });
  });

  group('rpc("increment_sync_version")', () {
    test('bumps the sync_version on the fake', () async {
      expect(server.syncVersion('user-1'), 0);
      await adapter.rpc(
        'increment_sync_version',
        params: {'p_user_id': 'user-1'},
      );
      expect(server.syncVersion('user-1'), 1);
    });
  });

  group('channel().onPostgresChanges().subscribe()', () {
    test(
      'invokes the callback when the fake fires a profileChanges event',
      () async {
        final received = <int>[];
        final ch = adapter.channel('profile_changes_user-1');
        ch
            .onPostgresChanges(
              event: PostgresChangeEvent.update,
              schema: 'public',
              table: 'user_sync_profiles',
              filter: const PostgresChangeFilter(
                type: PostgresChangeFilterType.eq,
                column: 'id',
                value: 'user-1',
              ),
              callback: (payload) {
                received.add(payload.newRecord['sync_version'] as int);
              },
            )
            .subscribe();

        // Push a row → triggers _bumpSyncVersion on the server → fires
        // profileChanges.
        await client.push(
          type: SyncEntityType.folder,
          batch: [buildEncryptedRow(syncId: 'p1')],
        );
        // Give the stream listener a tick.
        await Future<void>.delayed(Duration.zero);
        await Future<void>.delayed(Duration.zero);

        expect(received, isNotEmpty);
        expect(received.last, server.syncVersion('user-1'));
      },
    );
  });

  group('storage', () {
    // The storage shim wraps the FakeSyncServerClient's per-user storage
    // map. AttachmentSyncService talks to it through the
    // `.storage.from(bucket)` chain; these tests pin the round-trip and
    // the SDK-shape return values down so future drift in the supabase
    // SDK surfaces as a load-time failure rather than a runtime quirk.

    test(
      'uploadBinary stores bytes the FakeSyncServer can read back',
      () async {
        final bytes = Uint8List.fromList([1, 2, 3, 4]);
        final returnedPath = await adapter.storage
            .from('sync-attachments')
            .uploadBinary('user-1/abc/file.bin', bytes);

        expect(returnedPath, 'user-1/abc/file.bin');
        expect(server.storageObject('user-1', 'user-1/abc/file.bin'), bytes);
      },
    );

    test('download returns previously uploaded bytes verbatim', () async {
      final bytes = Uint8List.fromList([9, 8, 7]);
      await client.uploadAttachment('user-1/x/file.bin', bytes);

      final got = await adapter.storage
          .from('sync-attachments')
          .download('user-1/x/file.bin');

      expect(got, bytes);
    });

    test('download surfaces a typed 404 for missing paths', () async {
      await expectLater(
        adapter.storage.from('sync-attachments').download('nope'),
        throwsA(
          isA<FakePostgrestException>().having((e) => e.code, 'code', '404'),
        ),
      );
    });

    test(
      'list returns immediate child FileObjects for the requested path',
      () async {
        await client.uploadAttachment('a/1.bin', Uint8List(1));
        await client.uploadAttachment('a/2.bin', Uint8List(1));
        await client.uploadAttachment('b/3.bin', Uint8List(1));

        final files = await adapter.storage
            .from('sync-attachments')
            .list(path: 'a/');

        expect(files.map((f) => f.name), unorderedEquals(['1.bin', '2.bin']));
        expect(files.first.bucketId, 'sync-attachments');
      },
    );

    test(
      'list with empty path is the bucket-existence happy-path probe',
      () async {
        // attachment_sync_service._ensureBucketExists calls
        // `.list(path: '', searchOptions: SearchOptions(limit: 1))` and
        // discards the result. The shim returns whatever the fake's storage
        // contains for the user — pin the no-throw contract.
        final files = await adapter.storage
            .from('sync-attachments')
            .list(path: '', searchOptions: const SearchOptions(limit: 1));
        expect(files, isEmpty);
      },
    );

    test('remove deletes the listed paths from the fake', () async {
      await client.uploadAttachment('a/1.bin', Uint8List(1));
      await client.uploadAttachment('a/2.bin', Uint8List(1));

      final removed = await adapter.storage.from('sync-attachments').remove([
        'a/1.bin',
      ]);

      expect(removed.map((f) => f.name), ['a/1.bin']);
      expect(await client.listAttachments(''), ['a/2.bin']);
    });
  });

  group('extras column round-trip', () {
    // sync_attachments rows carry non-canonical columns (encrypted_metadata,
    // storage_path, file_size) that the adapter records on upsert and
    // re-emits on select. Without this, AttachmentSyncService's download
    // path crashes on `remote['encrypted_metadata'] as String`.
    test(
      'upsert(sync_attachments) extras come back through select()',
      () async {
        // FakeSyncServer enforces FK: an attachment push without a live
        // parent message is rejected as fkMissing. Seed the conversation
        // and message chain first so the upsert lands.
        await client.push(
          type: SyncEntityType.conversation,
          batch: [buildEncryptedRow(syncId: 'conv-1')],
        );
        await client.push(
          type: SyncEntityType.message,
          batch: [buildEncryptedRow(syncId: 'msg-1', parentSyncId: 'conv-1')],
        );

        await adapter.from('sync_attachments').upsert({
          'user_id': 'user-1',
          'sync_id': 'att-1',
          'message_sync_id': 'msg-1',
          'nonce': 'noncebytes',
          'encrypted_metadata': 'metabytes',
          'storage_path': 'user-1/att-1/file.bin',
          'file_size': 1234,
          'is_deleted': false,
          'revision': 1,
        });

        final rows = await adapter
            .from('sync_attachments')
            .select()
            .eq('user_id', 'user-1')
            .eq('is_deleted', false);

        final row = (rows as List).first as Map<String, dynamic>;
        expect(row['sync_id'], 'att-1');
        expect(row['encrypted_metadata'], 'metabytes');
        expect(row['storage_path'], 'user-1/att-1/file.bin');
        expect(row['file_size'], 1234);
        expect(row['message_sync_id'], 'msg-1');
      },
    );
  });

  group('auth surface', () {
    test(
      'currentUser/currentSession reflect FakeSyncServerClient state',
      () async {
        expect(adapter.auth.currentUser, isNotNull);
        expect(adapter.auth.currentUser!.id, 'user-1');
        expect(adapter.auth.currentUser!.email, 'user-1@test.com');
        expect(adapter.auth.currentSession, isNotNull);

        // Sign out the underlying fake → currentUser flips to null.
        await client.signOut();
        expect(adapter.auth.currentUser, isNull);
        expect(adapter.auth.currentSession, isNull);
      },
    );

    test('onAuthStateChange emits signedOut after signOut()', () async {
      final events = <AuthChangeEvent>[];
      final sub = adapter.auth.onAuthStateChange.listen(
        (s) => events.add(s.event),
      );

      await client.signOut();
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);

      expect(events, contains(AuthChangeEvent.signedOut));
      await sub.cancel();
    });

    test('refreshSession clears the expired flag on the fake', () async {
      client.expireSession();
      expect(client.isAuthenticated, false);
      await adapter.auth.refreshSession();
      expect(client.isAuthenticated, true);
    });
  });
}
