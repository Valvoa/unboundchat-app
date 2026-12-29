// SPDX-License-Identifier: MIT
part of 'runtime_v2_sync_service.dart';

/// Moves workspace blobs and metadata into the active sync cipher epoch.
extension RuntimeV2WorkspaceCiphertextMigration on RuntimeV2SyncService {
  /// Rewraps remote workspace metadata and blobs before an epoch is completed.
  ///
  /// The new object is written first. The revision-checked RPC then moves the
  /// row and ciphertext together; only after that may the old object go away.
  Future<void> migrateWorkspaceCiphertext() async {
    final owner = _owner();
    final format = _encryption.authorizedWriteFormat;
    final pathPattern = RegExp(
      '^${RegExp.escape(owner)}/(?:\\.sync-generation/(?:0|[1-9][0-9]*)/[0-9a-f-]{36}/)?workspace/([^/]+)/([^/]+)/v[123]/file\\.bin\$',
    );
    await for (final rows in SyncRemotePager.pages(
      buildQuery: () => _supabase
          .from('sync_workspace_files')
          .select(
            'sync_id,encrypted_data,nonce,blob_path,revision,updated_at,is_deleted',
          )
          .eq('user_id', owner),
    )) {
      for (final row in rows) {
        _owner();
        final syncId = row['sync_id'] as String;
        final revision = row['revision'] as int;
        final oldPath = row['blob_path'] as String?;
        final isDeleted = row['is_deleted'] == true;
        final oldMetadata = EncryptedSyncData(
          encryptedContent: row['encrypted_data'] as String,
          nonce: row['nonce'] as String,
        );
        final metadataContext = SyncCiphertextContext(
          ownerUserId: owner,
          recordType: 'sync_workspace_files',
          recordId: syncId,
          revision: revision,
        );
        final metadataNeedsMigration = !_encryption.isCurrentCiphertext(
          oldMetadata,
        );
        final blobNeedsMigration =
            oldPath != null && !oldPath.endsWith('/v$format/file.bin');
        // The path is only a claim; a prior client could have put legacy
        // ciphertext there. Do not finish an epoch based on that claim alone.
        if (oldPath != null && !isDeleted && !blobNeedsMigration) {
          final currentWire = await _blobStore.getObject(oldPath);
          if (currentWire.length < 13) {
            throw const FormatException('Invalid workspace blob');
          }
          final currentBlob = EncryptedSyncData(
            encryptedContent: String.fromCharCodes(currentWire.sublist(12)),
            nonce: base64Encode(currentWire.sublist(0, 12)),
          );
          if (!_encryption.isCurrentCiphertext(currentBlob)) {
            throw StateError('Workspace blob format does not match path');
          }
          await _encryption.decryptAttachmentData(
            currentBlob,
            context: SyncCiphertextContext(
              ownerUserId: owner,
              recordType: 'sync_workspace_files',
              recordId: syncId,
              revision: 1,
            ),
          );
        }
        if (!metadataNeedsMigration && !blobNeedsMigration) continue;

        final metadata = metadataNeedsMigration
            ? await _encryption.encryptJson(
                await _encryption.decryptJson(
                  oldMetadata,
                  context: metadataContext,
                ),
                context: metadataContext,
              )
            : oldMetadata;
        String? newPath = oldPath;
        if (blobNeedsMigration && isDeleted) {
          newPath = null;
        } else if (blobNeedsMigration) {
          final match = pathPattern.firstMatch(oldPath);
          if (match == null || match.group(1) != syncId) {
            throw const FormatException('Invalid workspace blob path');
          }
          final wire = await _blobStore.getObject(oldPath);
          if (wire.length < 13) {
            throw const FormatException('Invalid workspace blob');
          }
          final blobContext = SyncCiphertextContext(
            ownerUserId: owner,
            recordType: 'sync_workspace_files',
            recordId: syncId,
            revision: 1,
          );
          final plaintext = await _encryption.decryptAttachmentData(
            EncryptedSyncData(
              encryptedContent: String.fromCharCodes(wire.sublist(12)),
              nonce: base64Encode(wire.sublist(0, 12)),
            ),
            context: blobContext,
          );
          final encrypted = await _encryption.encryptAttachmentData(
            plaintext,
            context: blobContext,
          );
          final nonce = base64Decode(encrypted.nonce);
          final content = encrypted.encryptedContent.codeUnits;
          final encoded = Uint8List(nonce.length + content.length)
            ..setRange(0, nonce.length, nonce)
            ..setRange(nonce.length, nonce.length + content.length, content);
          newPath =
              '$owner/workspace/$syncId/${match.group(2)}/v$format/file.bin';
          _owner();
          newPath = await _putGenerationBlob(newPath, encoded);
        }

        _owner();
        final updated = await _remoteWrite(
          _supabase.rpc<bool>(
            format == 3
                ? 'rewrite_sync_ciphertext_v3'
                : 'rewrite_sync_ciphertext',
            params: {
              'p_table_name': 'sync_workspace_files',
              'p_sync_id': syncId,
              'p_expected_revision': revision,
              'p_ciphertext': metadata.encryptedContent,
              'p_nonce': metadata.nonce,
              'p_storage_path': newPath,
            },
          ),
          'workspace_file',
        );
        if (!updated) {
          if (blobNeedsMigration && newPath != null) {
            _owner();
            await _blobStore.deleteObjects([newPath]);
          }
          throw StateError(
            'Workspace file changed during ciphertext migration',
          );
        }
        if (blobNeedsMigration) {
          _owner();
          await _blobStore.deleteObjects([oldPath]);
        }
      }
    }

    // A retry after a committed row update may never see the old path again.
    // Drain such orphan objects before the old cipher key is retired.
    final legacyPaths = (await _blobStore.listObjectKeys(
      prefix: '$owner/workspace/',
    )).where((path) => !path.endsWith('/v$format/file.bin')).toList();
    if (legacyPaths.isNotEmpty) {
      _owner();
      await _blobStore.deleteObjects(legacyPaths);
    }
    final remaining = (await _blobStore.listObjectKeys(
      prefix: '$owner/workspace/',
    )).where((path) => !path.endsWith('/v$format/file.bin'));
    if (remaining.isNotEmpty) {
      throw StateError('Legacy workspace blob cleanup is incomplete');
    }
  }
}
