// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../helpers/fake_supabase_adapter.dart';
import '../../helpers/fake_sync_server.dart';
import '../../helpers/sync_fixtures.dart';

void main() {
  const userId = 'production-fidelity-user';

  test('fake wire shapes match SQL and production parser fixtures', () async {
    final shapes =
        jsonDecode(
              File(
                'test/unit/sync/fixtures/provider_shapes.json',
              ).readAsStringSync(),
            )
            as Map<String, dynamic>;
    void matchesShape(Map<String, dynamic> actual, String fixtureName) {
      final expected = Map<String, dynamic>.from(shapes[fixtureName] as Map);
      expect(actual.keys.toSet(), expected.keys.toSet());
      for (final entry in expected.entries) {
        final value = actual[entry.key];
        switch (entry.value) {
          case 'int':
            expect(value, isA<int>(), reason: entry.key);
          case 'String':
            expect(value, isA<String>(), reason: entry.key);
          case 'bool':
            expect(value, isA<bool>(), reason: entry.key);
          case 'utcTimestamp':
            expect(value, isA<String>(), reason: entry.key);
            expect(DateTime.parse(value as String).isUtc, isTrue);
          default:
            expect(value, entry.value, reason: entry.key);
        }
      }
    }

    final server = FakeSyncServer.entitled();
    final client = server.newClient(userId: userId);
    final adapter = FakeSupabaseAdapter(client);
    final horizon = await adapter.rpc('get_sync_change_horizon');
    expect(horizon, isA<List>());
    expect(horizon, hasLength(1));
    matchesShape(
      Map<String, dynamic>.from((horizon as List).single as Map),
      'horizon',
    );

    await adapter.from('sync_conversations').upsert({
      'user_id': userId,
      'sync_id': 'shape-1',
      'encrypted_data': 'ciphertext',
      'nonce': 'nonce',
      'revision': 1,
      'base_revision': -1,
      'is_deleted': false,
    }, onConflict: 'user_id,sync_id');
    final rows = await adapter
        .from('sync_conversations')
        .select()
        .gt('change_seq', '0')
        .lte('change_seq', '100');
    expect(rows, hasLength(1));
    matchesShape(
      Map<String, dynamic>.from((rows as List).single as Map),
      'conversation',
    );

    // The same matcher must reject a single renamed provider column.
    final changed = Map<String, dynamic>.from(rows.single as Map)
      ..['ciphertext'] = 'ciphertext'
      ..remove('encrypted_data');
    expect(
      () => matchesShape(changed, 'conversation'),
      throwsA(isA<TestFailure>()),
    );

    try {
      await adapter.from('sync_conversations').upsert({
        'user_id': userId,
        'sync_id': 'shape-1',
        'encrypted_data': 'ciphertext-v2',
        'nonce': 'nonce-v2',
        'revision': 2,
        'is_deleted': false,
      }, onConflict: 'user_id,sync_id');
      fail('Missing base revision was accepted');
    } on PostgrestException catch (error) {
      matchesShape({
        'code': error.code,
        'message': error.message,
        'details': error.details,
      }, 'base_revision_error');
    }
  });

  test('profile sync write without entitlement is rejected by RLS', () async {
    final server = FakeSyncServer();
    final client = server.newClient(userId: userId);
    final adapter = FakeSupabaseAdapter(client);
    await client.writeProfile({
      'id': userId,
      'encryption_salt': 'existing-salt',
      'is_deleted': false,
      'encrypted_api_keys': 'old-ciphertext',
    });

    await expectLater(
      adapter
          .from('user_sync_profiles')
          .update({'encrypted_api_keys': 'new-ciphertext'})
          .eq('id', userId),
      throwsA(
        isA<PostgrestException>()
            .having((error) => error.code, 'code', '42501')
            .having(
              (error) => error.message,
              'message',
              'new row violates row-level security policy',
            ),
      ),
    );

    expect(
      (await client.readProfile())!['encrypted_api_keys'],
      'old-ciphertext',
    );
  });

  test('omitted mutable base_revision raises production SQLSTATE', () async {
    final server = FakeSyncServer.entitled();
    final client = server.newClient(userId: userId);
    final adapter = FakeSupabaseAdapter(client);
    await adapter.from('sync_conversations').upsert({
      'user_id': userId,
      'sync_id': 'conversation-1',
      'encrypted_data': 'ciphertext-v1',
      'nonce': 'nonce-v1',
      'revision': 1,
      'base_revision': -1,
      'is_deleted': false,
    }, onConflict: 'user_id,sync_id');

    await expectLater(
      adapter.from('sync_conversations').upsert({
        'user_id': userId,
        'sync_id': 'conversation-1',
        'encrypted_data': 'ciphertext-v2',
        'nonce': 'nonce-v2',
        'revision': 2,
        'is_deleted': false,
      }, onConflict: 'user_id,sync_id'),
      throwsA(
        isA<PostgrestException>()
            .having((error) => error.code, 'code', 'PT409')
            .having(
              (error) => error.message,
              'message',
              'SYNC_BASE_REVISION_REQUIRED',
            )
            .having(
              (error) => error.details,
              'details',
              'table=sync_conversations stored_revision=1',
            ),
      ),
    );

    expect(
      server
          .findRow(
            userId: userId,
            type: SyncEntityType.conversation,
            syncId: 'conversation-1',
          )!
          .encryptedContent,
      'ciphertext-v1',
    );
  });

  test('rows written by one statement share transaction timestamp', () async {
    var now = DateTime.utc(2026, 7, 29, 12);
    final server = FakeSyncServer.entitled(
      now: () {
        final result = now;
        now = now.add(const Duration(milliseconds: 1));
        return result;
      },
    );
    final client = server.newClient(userId: userId);
    final rows = [
      buildEncryptedRow(syncId: 'folder-1'),
      buildEncryptedRow(syncId: 'folder-2'),
    ];

    await client.push(type: SyncEntityType.folder, batch: rows);

    final first = server.findRow(
      userId: userId,
      type: SyncEntityType.folder,
      syncId: 'folder-1',
    );
    final second = server.findRow(
      userId: userId,
      type: SyncEntityType.folder,
      syncId: 'folder-2',
    );
    expect(first!.serverUpdatedAt, second!.serverUpdatedAt);
    expect(first.serverUpdatedAt, DateTime.utc(2026, 7, 29, 12));
  });

  test('network failure cannot partially commit a PostgREST batch', () async {
    final server = FakeSyncServer.entitled();
    final client = server.newClient(userId: userId);
    server.injectFailure(FakeFailure.networkDropMidBatch);

    await expectLater(
      client.push(
        type: SyncEntityType.folder,
        batch: [
          buildEncryptedRow(syncId: 'folder-1'),
          buildEncryptedRow(syncId: 'folder-2'),
          buildEncryptedRow(syncId: 'folder-3'),
          buildEncryptedRow(syncId: 'folder-4'),
        ],
      ),
      throwsA(isA<FakeNetworkException>()),
    );

    expect(server.rowCount(userId: userId, type: SyncEntityType.folder), 0);
    expect(server.committedHead(userId), 0);
    expect(server.syncVersion(userId), 0);
  });
}
