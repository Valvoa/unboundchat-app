// SPDX-License-Identifier: MIT
import 'dart:io';

import '../../../core/database/database.dart';
import '../../../core/database/database_encryption.dart';
import '../../../core/errors/exceptions.dart';
import '../../../core/local_data/local_data_identity.dart';
import '../../../core/local_data/local_data_partition_controller.dart';
import '../../../core/storage/private_file_store.dart';
import '../secure_storage_service.dart';
import 'private_file_envelope.dart';
import 'private_file_keys.dart';
import 'private_file_manifest.dart';
import 'private_file_operations.dart';
import 'private_file_store_impl.dart';

/// A closed preparation receipt, not permission to activate a feature reader.
/// Its exact graph and root are useful only to the owning bootstrap composition.
/// All private-file consumer classes remain deferred until separately qualified.
final class PrivateFilePartitionReadiness {
  PrivateFilePartitionReadiness._({
    required this.identity,
    required this.closedGeneration,
    required this.canonicalRoot,
  });
  final LocalDataIdentity identity;
  final int closedGeneration;
  final String canonicalRoot;
}

/// Recovers an existing inactive manifest while the real controller owns closed
/// maintenance. No storage root, root key, schema or application locator is
/// created here. The owner is physically joined before returning a receipt.
Future<PrivateFilePartitionReadiness> preparePrivateFilePartition({
  required AppDatabase database,
  required SecureStorageService storage,
  required LocalDataIdentity identity,
  required LocalDataWorkAdmissionBarrier admission,
  required LocalDataExportOperationBarrier exports,
  required Directory canonicalPrivateRoot,
  PrivateFileRootKeyReader? readRootKey,
}) async {
  final owner = await PrivateFileOperationOwner.acquireClosedMaintenance(
    identity: identity,
    database: database,
    storage: storage,
    admission: admission,
    exports: exports,
    lockDirectory: canonicalPrivateRoot,
  );
  try {
    return await owner.runOperation(() async {
      owner.requireClosedMaintenance();
      final manifest = PrivateFileManifest(
        database: database,
        bootstrap: storage,
        owner: owner,
      );
      await manifest.requireKnownObjectFormats();
      await manifest.validateRetiredReferences();
      owner.requireClosedMaintenance();
      final hasDebt = await manifest.hasPrivateDataOrDebt();
      owner.requireClosedMaintenance();
      final readKey = readRootKey ?? DatabaseEncryptionManager.instance.readKey;
      final String? key;
      try {
        key = await readKey(identity);
      } on DatabaseEncryptionException {
        throw const PrivateFileException(
          AppErrorCode.privateFileKeyUnavailable,
        );
      }
      owner.requireClosedMaintenance();
      if ((key != null && !RegExp(r'^[0-9a-f]{64}$').hasMatch(key)) ||
          (hasDebt && key == null)) {
        throw const PrivateFileException(
          AppErrorCode.privateFileKeyUnavailable,
        );
      }
      if (hasDebt) {
        final store = ManifestPrivateFileStore(
          root: canonicalPrivateRoot,
          manifest: manifest,
          envelope: PrivateFileEnvelope(
            keys: PrivateFileKeys(readRoot: readKey),
          ),
        );
        await store.recover(identity);
        owner.requireClosedMaintenance();
        // Unknown/incomplete operations must never become a readiness receipt.
        if (await manifest.hasUnsettledPrivateWork()) {
          throw const PrivateFileException(
            AppErrorCode.privateFileManifestInvalid,
          );
        }
        owner.requireClosedMaintenance();
      }
      final canonical = await canonicalPrivateRoot.resolveSymbolicLinks();
      owner.requireClosedMaintenance();
      return PrivateFilePartitionReadiness._(
        identity: identity,
        closedGeneration: owner.generation,
        canonicalRoot: canonical,
      );
    });
  } finally {
    await owner.close();
  }
}
