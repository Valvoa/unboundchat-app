// SPDX-License-Identifier: MIT
import 'package:unboundchat/services/storage/secure_storage_service.dart';
import 'dart:typed_data';

import 'package:unboundchat/services/sync/sync_encryption_service.dart';

class StagedSyncEncryption extends SyncEncryptionService {
  String? password;
  @override
  SyncEncryptionState build() => const SyncEncryptionState();
  @override
  Future<void> initializeWithPassphrase(
    String passphrase,
    Uint8List salt, {
    Future<void> Function(SecureStorageService)? checkWrite,
  }) async {
    password = passphrase;
  }

  @override
  Future<bool> tryDecryptVerifier(
    EncryptedSyncData data, {
    SyncCiphertextContext? context,
  }) async => password == 'fixture-password';
  @override
  Future<void> clearKey({
    Future<void> Function(SecureStorageService)? checkWrite,
  }) async {
    password = null;
  }

  @override
  Future<EncryptedSyncData> encryptVerifier({
    SyncCiphertextContext? context,
  }) async => EncryptedSyncData(
    encryptedContent: 'new-random-verifier',
    nonce: 'new-random-nonce',
  );
}
