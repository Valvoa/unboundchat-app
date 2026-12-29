// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/services/sync/attachment_sync_service.dart';
import 'package:unboundchat/services/sync/remote_blob_store.dart';
import 'package:unboundchat/services/sync/sync_encryption_service.dart';

import '../../../helpers/fake_supabase_adapter.dart';
import '../../../helpers/fake_sync_server.dart';
import '../../../helpers/mock_services.dart';
import '../../../helpers/sync_fixtures.dart';
import '../../../helpers/test_database.dart';

final class _MemoryBlobStore implements RemoteBlobStore {
  final Map<String, Uint8List> objects = {};

  @override
  Future<void> deleteObjects(List<String> keys) async {
    for (final key in keys) {
      objects.remove(key);
    }
  }

  @override
  Future<bool> ensureAvailable() async => true;

  @override
  Future<Uint8List> getObject(String key, {int? expectedSize}) async {
    final value = objects[key];
    if (value == null) throw StateError('Missing test object');
    return Uint8List.fromList(value);
  }

  @override
  Future<List<String>> listObjectKeys({required String prefix}) async {
    return objects.keys.where((key) => key.startsWith(prefix)).toList();
  }

  @override
  Future<void> putObject(
    String key,
    Uint8List bytes, {
    String contentType = 'application/octet-stream',
  }) async {
    objects[key] = Uint8List.fromList(bytes);
  }
}

void main() {
  test(
    'public ciphertext migration exposes the private policy error as LoggableError',
    () async {
      const userId = 'policy-user';
      const syncId = 'policy-attachment';
      const storagePath = '$userId/$syncId/v3/file.bin';
      final db = createTestDatabase();
      final encryption = await initTestEncryption();
      final server = FakeSyncServer.entitled();
      final client = server.newClient(userId: userId);
      final adapter = FakeSupabaseAdapter(
        client,
        userEmail: '$userId@test.com',
      );
      final auth = MockSyncAuthService();
      final blobStore = _MemoryBlobStore();
      addTearDown(() async {
        await (adapter.auth as dynamic).dispose();
        await db.close();
      });
      when(() => auth.userId).thenReturn(userId);

      await client.push(
        type: SyncEntityType.conversation,
        batch: [buildEncryptedRow(syncId: 'conversation-parent')],
      );
      await client.push(
        type: SyncEntityType.message,
        batch: [
          buildEncryptedRow(
            syncId: 'message-parent',
            parentSyncId: 'conversation-parent',
          ),
        ],
      );

      encryption.setArgon2idWritesEnabled(true);
      final v2Blob = await encryption.encryptAttachmentData(
        Uint8List.fromList(const [1, 2, 3, 4]),
      );
      encryption.setAadWritesEnabled(true);
      final metadata = await encryption.encryptAttachmentMetadata(
        fileName: 'private-file-name.bin',
        type: 'document',
        fileSize: 4,
        context: SyncCiphertextContext(
          ownerUserId: userId,
          recordType: 'sync_attachments.metadata',
          recordId: syncId,
          revision: 1,
        ),
      );
      final nonce = base64Decode(v2Blob.nonce);
      final content = v2Blob.encryptedContent.codeUnits;
      blobStore.objects[storagePath] = Uint8List(nonce.length + content.length)
        ..setRange(0, nonce.length, nonce)
        ..setRange(nonce.length, nonce.length + content.length, content);
      await adapter.from('sync_attachments').upsert({
        'user_id': userId,
        'sync_id': syncId,
        'message_sync_id': 'message-parent',
        'encrypted_metadata': metadata.encryptedContent,
        'nonce': metadata.nonce,
        'storage_path': storagePath,
        'file_size': 4,
        'is_deleted': false,
        'revision': 1,
      });

      final service = AttachmentSyncService(
        db: db,
        encryption: encryption,
        auth: auth,
        supabase: adapter,
        blobStore: blobStore,
        legacyBlobStore: blobStore,
      );

      Object? caught;
      try {
        await service.migrateRemoteCiphertextToAad();
      } catch (error) {
        caught = error;
      }

      expect(caught, isA<LoggableError>());
      final loggable = caught! as LoggableError;
      expect(
        loggable.errorCode,
        AppErrorCode.attachmentCiphertextPolicyUnclassified,
      );
      expect(loggable.fields, isEmpty);
    },
  );
}
