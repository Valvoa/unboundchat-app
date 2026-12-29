// SPDX-License-Identifier: MIT
import 'hermes_media_android_export.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate' show TransferableTypedData;
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:cryptography/cryptography.dart';
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import '../../core/database/database_encryption.dart';
import '../../core/local_data/local_data_identity.dart';
import '../../core/local_data/local_data_partition_controller.dart';
import '../../core/storage/owned_file_lock.dart';
import '../../core/utils/app_directories.dart';
import '../../features/hermes/hermes_media.dart';
import '../backup/backup_encryption_service.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import 'hermes_media_cipher_isolate.dart';

part 'hermes_media_backup_codec.dart';
part 'hermes_media_offthread_read.dart';

final _guestE2eMediaNamespace = crypto.sha256
    .convert(utf8.encode('unboundchat-guest-e2e-media-v1'))
    .toString();
String _mediaNamespace(LocalDataIdentity identity) =>
    identity.namespace ?? _guestE2eMediaNamespace;

/// Private repository callbacks; no mutation driver is exposed by a provider.
final class HermesMediaStorageDriver {
  const HermesMediaStorageDriver({
    required this.read,
    required this.list,
    required this.stage,
    required this.publish,
    required this.invalidate,
    required this.claimDelete,
    required this.finishDelete,
    required this.replaceReceipt,
  });
  final Future<HermesStoredMedia?> Function(HermesMediaAssetVersion) read;
  final Future<List<HermesStoredMedia>> Function() list;
  final Future<void> Function(HermesMediaStoreIntent) stage;
  final Future<bool> Function(HermesStoredMedia) publish;
  final Future<bool> Function(HermesMediaAssetVersion, HermesMediaReasonCode)
  invalidate;
  final Future<bool> Function(HermesMediaAssetVersion) claimDelete;
  final Future<bool> Function(HermesMediaAssetVersion) finishDelete;
  final Future<HermesMediaReceipt?> Function(HermesMediaReceipt) replaceReceipt;
}

/// Encrypted media and actual I/O lifetime, scoped to the existing SQLCipher key.
final class HermesMediaVault implements HermesMediaVaultPort {
  HermesMediaVault({
    required this.identity,
    bool allowGuestE2e = false,
    required LocalDataWorkAdmissionBarrier admission,
    required LocalDataExportOperationBarrier exports,
    required bool Function() isCurrent,
    required HermesMediaStorageDriver storage,
  }) : _admission = admission,
       _exports = exports,
       _isCurrent = isCurrent,
       _storage = storage {
    if (!identity.isAuthenticated && !allowGuestE2e) {
      throw StateError('Private media requires authentication or paired E2E');
    }
    _vaults.add(this);
  }

  final LocalDataIdentity identity;
  final LocalDataWorkAdmissionBarrier _admission;
  final LocalDataExportOperationBarrier _exports;
  final bool Function() _isCurrent;
  final HermesMediaStorageDriver _storage;
  final Set<_VaultWork> _work = {};
  bool _accepting = true;
  static bool _engineDetached = false;
  static final Set<HermesMediaVault> _vaults = {};
  static final Map<String, Future<_MediaProcessOwner>> _owners = {};
  static final Set<_MediaProcessOwner> _readyOwners = {};

  static void _closeDetachedIdleOwners(LocalDataIdentity identity) {
    for (final owner in _readyOwners.toList()) {
      if (owner.identity == identity) owner.lock.closeDetachedIfIdle();
      if (owner.lock.isClosed) _readyOwners.remove(owner);
    }
  }

  /// Stop admission before the shared engine lock registry attempts close.
  static void detachEngine() {
    _engineDetached = true;
    for (final vault in _vaults.toList()) {
      vault._cancelWork();
    }
  }

  /// Detach is a pause of this engine, not permanent provider disposal.
  /// Explicit requestStop and partition retirement stay sticky.
  static void reattachEngine() {
    _engineDetached = false;
    _readyOwners.removeWhere((owner) => owner.lock.isClosed);
  }

  void _cancelWork() {
    for (final work in _work.toList()) {
      try {
        work.requestCancel();
      } catch (error, stack) {
        // A widget callback may fail. Other work must still be cancelled, and
        // native settlement remains owned by each original future.
        AppLogger.instance.event(
          LogEvents.storageHermesMediaDegraded,
          fields: {'stage': LogValue.token('stop_callback')},
          error: error,
          stackTrace: stack,
        );
      }
    }
  }

  void _check([_VaultWork? work]) {
    if (_engineDetached ||
        OwnedFileLock.isEngineDetached ||
        !_accepting ||
        !_isCurrent() ||
        work?.cancelled == true) {
      throw StateError('Media operation is no longer current');
    }
  }

  Future<_VaultWork> _enter([HermesMediaAssetVersion? version]) async {
    _check();
    final admission = _admission.acquire(identity);
    late _VaultWork work;
    try {
      work = _VaultWork(this, version, _exports.begin());
      _work.add(work);
    } finally {
      admission.release();
    }
    try {
      final owner = await _owner(
        identity,
        isCurrent: () => _accepting && _isCurrent() && !work.cancelled,
      );
      // Pending admission itself keeps the owner busy. Retain the exact owner
      // before cancellation checks so release can close it once admission ends.
      work.owner = owner;
      _check(work);
      await owner.serialized(() async {
        _check(work);
        await _safeDirectory(owner.root.parent.path, [
          p.basename(owner.root.path),
        ]);
        _check(work);
        owner.holds.add(work);
        work.owner = owner;
      });
      return work;
    } on OwnedFileLockSettlementUnknown {
      // The lock attempt itself has uncertain settlement. Keep the export
      // lease and work owner; an exception must not authorize account erasure.
      work.ioSettled = false;
      rethrow;
    } catch (error) {
      await work.release();
      rethrow;
    }
  }

  static Future<_MediaProcessOwner> _owner(
    LocalDataIdentity identity, {
    bool createRoot = true,
    bool Function()? isCurrent,
  }) async {
    final engineCurrent = OwnedFileLock.engineAdmissionFence();
    void checkEngine() {
      if (_engineDetached || !engineCurrent()) {
        throw const OwnedFileLockCancelled();
      }
    }

    checkEngine();

    final app = await AppDirectories.getAppDataDirectory();
    final base = await app.resolveSymbolicLinks();
    checkEngine();
    final key = p.join(
      base,
      'hermes_media_locks',
      '${_mediaNamespace(identity)}.lock',
    );
    // Coalescing is an isolate-local optimization. Independent owners still
    // require the descriptor-owned lock before sweeping or publishing files.
    final pending = _owners.putIfAbsent(
      key,
      () => _MediaProcessOwner.acquire(
        base,
        identity,
        createRoot: createRoot,
        isCurrent: isCurrent,
      ),
    );
    try {
      final owner = await pending;
      if (owner.lock.isClosed) {
        _owners.removeWhere(
          (candidate, value) => candidate == key && identical(value, pending),
        );
        return _owner(identity, createRoot: createRoot, isCurrent: isCurrent);
      }
      return owner;
    } catch (error) {
      _owners.removeWhere(
        (candidate, value) => candidate == key && identical(value, pending),
      );
      rethrow;
    }
  }

  @override
  Future<T> withTemporaryFile<T>({
    HermesMediaAssetVersion? version,
    required String extension,
    required void Function() onCancel,
    required Future<T> Function(String path) action,
  }) async {
    if (!RegExp(r'^[a-z0-9]{1,8}$').hasMatch(extension)) {
      throw const FormatException('Invalid media temporary extension');
    }
    final work = await _enter(version);
    File? temporary;
    work.stop = onCancel;
    try {
      final directory = await _safeDirectory(work.owner!.root.parent.path, [
        '${_mediaNamespace(identity)}.temporary',
      ]);
      temporary = await _containedMediaFile(
        directory,
        '${const Uuid().v4()}.$extension',
        temporary: true,
      );
      if (version != null) {
        final read = await openVerifiedRead(version);
        try {
          final output = await temporary.open(mode: FileMode.writeOnly);
          try {
            await for (final chunk in read.plaintext) {
              _check(work);
              await output.writeFrom(chunk);
            }
            await output.flush();
          } finally {
            await output.close();
          }
          _check(work);
          final digest = await crypto.sha256.bind(temporary.openRead()).first;
          if (await temporary.length() != read.size ||
              digest.toString() != read.sha256) {
            throw const FormatException('Temporary media verification failed');
          }
        } finally {
          await read.close();
        }
      }
      _check(work);
      final result = await action(temporary.path);
      _check(work);
      return result;
    } finally {
      // The action's future is the native consumer's settlement boundary.
      if (temporary != null) {
        final type = await FileSystemEntity.type(
          temporary.path,
          followLinks: false,
        );
        if (type == FileSystemEntityType.file) {
          await temporary.delete();
        } else if (type != FileSystemEntityType.notFound) {
          throw StateError('Temporary media cleanup is not contained');
        }
      }
      await work.release();
    }
  }

  @override
  Future<HermesMediaReceipt?> replaceUnsavedReceiptAsset(
    HermesMediaReceipt receipt,
  ) async {
    final work = await _enter(receipt.asset.version);
    try {
      return await work.owner!.serialized(() async {
        _check(work);
        if (work.owner!.holds.any(
          (other) =>
              !identical(other, work) && other.version == receipt.asset.version,
        )) {
          return null;
        }
        return _storage.replaceReceipt(receipt);
      });
    } finally {
      await work.release();
    }
  }

  @override
  Future<HermesMediaWriteOperation> beginStore(
    HermesMediaStoreIntent intent,
  ) async {
    intent.validate();
    final work = await _enter(intent.version);
    try {
      await work.owner!.serialized(() async {
        if (work.owner!.holds.any(
          (other) => !identical(other, work) && other.version == intent.version,
        )) {
          throw StateError('Media asset still has a live owner');
        }
        final prior = await _storage.read(intent.version);
        await _storage.stage(intent);
        _check(work);
        if (prior != null) {
          // Only an exact inbound retry reaches this point. All old publishers
          // have settled; remove only its contained encrypted files.
          for (final suffix in ['part', 'uhm']) {
            final file = await work.owner!.file(
              '${intent.version.assetId}.$suffix',
            );
            if (await file.exists()) await file.delete();
            _check(work);
          }
        }
      });
      _check(work);
      return _MediaWrite(this, work, intent);
    } catch (error) {
      await work.release();
      rethrow;
    }
  }

  @override
  Future<HermesMediaReadLease> openVerifiedRead(
    HermesMediaAssetVersion version,
  ) async {
    version.validate();
    final work = await _enter(version);
    try {
      final asset = await _storage.read(version);
      _check(work);
      if (asset == null ||
          asset.state != HermesMediaAssetState.ready ||
          asset.size == null ||
          asset.sha256 == null) {
        throw const HermesMediaUnavailableException();
      }
      final file = await work.owner!.file('${version.assetId}.uhm');
      await _verify(file, asset, work);
      _check(work);
      return _MediaRead(this, work, asset, file);
    } catch (error) {
      await work.release();
      rethrow;
    }
  }

  @override
  Future<Uint8List> readVerifiedBytes(HermesMediaAssetVersion version) async {
    version.validate();
    final work = await _enter(version);
    try {
      final asset = await _storage.read(version);
      _check(work);
      if (asset == null ||
          asset.state != HermesMediaAssetState.ready ||
          asset.size == null ||
          asset.sha256 == null) {
        throw const HermesMediaUnavailableException();
      }
      final file = await work.owner!.file('${version.assetId}.uhm');
      final bytes = await _readVerifiedMediaBytes(file, asset, identity, work);
      try {
        // A vault swap or account change while the worker ran must not hand
        // back plaintext that belongs to the vault that was replaced.
        _check(work);
      } catch (error) {
        bytes.fillRange(0, bytes.length, 0);
        rethrow;
      }
      return bytes;
    } finally {
      await work.release();
    }
  }

  Future<_EnvelopeProof> _verify(
    File file,
    HermesStoredMedia asset,
    _VaultWork work,
  ) async {
    final proof = await _MediaEnvelope.verify(file, asset, identity, work);
    _check(work);
    if ((asset.sha256 != null && asset.sha256 != proof.sha256) ||
        (asset.ciphertextSize != null &&
            asset.ciphertextSize != proof.ciphertextSize) ||
        (asset.ciphertextSha256 != null &&
            asset.ciphertextSha256 != proof.ciphertextSha256)) {
      throw const FormatException('Media integrity verification failed');
    }
    return proof;
  }

  @override
  Future<void> recover() async {
    final work = await _enter();
    try {
      for (final asset in await _storage.list()) {
        _check(work);
        final owner = work.owner!;
        final maintenance = await _claimMaintenance(owner, asset.version);
        if (maintenance == null) continue;
        try {
          final finalFile = await owner.file('${asset.version.assetId}.uhm');
          final partial = await owner.file('${asset.version.assetId}.part');
          if (asset.state == HermesMediaAssetState.deletePending) continue;
          if (asset.state == HermesMediaAssetState.staging) {
            final hasFinal = await finalFile.exists();
            final hasPartial = await partial.exists();
            if (hasFinal && hasPartial) {
              throw StateError('Ambiguous media publication');
            }
            if (!hasFinal && !hasPartial) {
              await _storage.invalidate(
                asset.version,
                HermesMediaReasonCode.missing,
              );
              continue;
            }
            try {
              final candidate = hasFinal ? finalFile : partial;
              final proof = await _verify(candidate, asset, maintenance);
              if (!hasFinal) await partial.rename(finalFile.path);
              _check(work);
              if (!await _storage.publish(proof.apply(asset))) {
                throw StateError('Media publication identity changed');
              }
            } on FormatException {
              AppLogger.instance.event(
                LogEvents.storageHermesMediaDegraded,
                fields: {
                  'phase': LogValue.token('local_recovery'),
                  'reason': LogValue.token('integrity'),
                },
              );
              await _storage.invalidate(
                asset.version,
                HermesMediaReasonCode.integrity,
              );
            }
          } else if (asset.state == HermesMediaAssetState.ready) {
            if (!await finalFile.exists()) {
              await _storage.invalidate(
                asset.version,
                HermesMediaReasonCode.missing,
              );
            } else {
              try {
                await _verify(finalFile, asset, maintenance);
              } on FormatException {
                AppLogger.instance.event(
                  LogEvents.storageHermesMediaDegraded,
                  fields: {
                    'phase': LogValue.token('local_recovery'),
                    'reason': LogValue.token('integrity'),
                  },
                );
                await _storage.invalidate(
                  asset.version,
                  HermesMediaReasonCode.integrity,
                );
              }
            }
          }
        } finally {
          await maintenance.release();
        }
      }
    } finally {
      await work.release();
    }
    await collectUnused();
  }

  Future<_VaultWork?> _claimMaintenance(
    _MediaProcessOwner owner,
    HermesMediaAssetVersion version, {
    bool deleting = false,
  }) => owner.serialized(() async {
    _check();
    if (owner.holds.any((hold) => hold.version == version)) return null;
    if (deleting && !await _storage.claimDelete(version)) return null;
    final maintenance = _VaultWork(this, version, _exports.begin())
      ..owner = owner;
    _work.add(maintenance);
    owner.holds.add(maintenance);
    return maintenance;
  });

  @override
  Future<void> collectUnused() async {
    final work = await _enter();
    try {
      for (final asset in await _storage.list()) {
        _check(work);
        final owner = work.owner!;
        final maintenance = await _claimMaintenance(
          owner,
          asset.version,
          deleting: true,
        );
        if (maintenance == null) continue;
        try {
          for (final suffix in ['uhm', 'part']) {
            final file = await owner.file('${asset.version.assetId}.$suffix');
            if (await file.exists()) await file.delete();
            if (await FileSystemEntity.type(file.path, followLinks: false) !=
                FileSystemEntityType.notFound) {
              throw StateError('Media deletion could not be verified');
            }
          }
          if (!await _storage.finishDelete(asset.version)) {
            throw StateError('Media deletion identity changed');
          }
        } finally {
          await maintenance.release();
        }
      }
    } finally {
      await work.release();
    }
  }

  @override
  Future<HermesStoredMedia> stageRestoredFile({
    required String operationToken,
    required HermesStoredMedia asset,
    required Stream<List<int>> plaintext,
  }) async {
    _validateMediaOperationToken(operationToken);
    final work = await _enter(asset.version);
    try {
      final owner = work.owner!;
      final stage = await _safeDirectory(owner.root.parent.path, [
        '${_mediaNamespace(identity)}.stage.$operationToken',
      ]);
      final partial = await _containedMediaFile(
        stage,
        '${asset.version.assetId}.part',
      );
      final finalFile = await _containedMediaFile(
        stage,
        '${asset.version.assetId}.uhm',
      );
      if (await finalFile.exists()) {
        throw StateError('Restored media already exists');
      }
      final proof = await _MediaEnvelope.encode(
        partial,
        asset,
        identity,
        plaintext,
        work,
      );
      final ready = proof.apply(asset);
      await _verify(partial, ready, work);
      _check(work);
      await partial.rename(finalFile.path);
      _check(work);
      return ready;
    } finally {
      await work.release();
    }
  }

  @override
  void requestStop() {
    _accepting = false;
    _cancelWork();
  }

  @override
  Future<void> quiesce() async {
    requestStop();
    await Future.wait(_work.map((work) => work.released.future));
  }

  /// The existing partition hook calls this before draining export ownership.
  static Future<void> quiescePartition(LocalDataIdentity identity) async {
    await HermesMediaAndroidExport.quiescePartition(_mediaNamespace(identity));
    await Future.wait(
      _vaults.where((v) => v.identity == identity).map((v) => v.quiesce()),
    );
  }

  /// Erasure keeps the permanent lock while removing only this account's roots.
  static Future<void> erasePartition(LocalDataIdentity identity) async {
    await quiescePartition(identity);
    final owner = await _owner(identity);
    await owner.serialized(() async {
      if (owner.holds.isNotEmpty) throw StateError('Media I/O is still owned');
      final namespace = _mediaNamespace(identity);
      const uuid =
          r'[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}';
      final names = RegExp(
        '^${RegExp.escape(namespace)}(?:\\.(?:stage|rollback)\\.$uuid|\\.temporary)?'
        r'$',
      );
      await for (final entry in owner.root.parent.list(followLinks: false)) {
        final name = p.basename(entry.path);
        if (name != namespace && !name.startsWith('$namespace.')) continue;
        if (!names.hasMatch(name) ||
            await FileSystemEntity.type(entry.path, followLinks: false) !=
                FileSystemEntityType.directory ||
            await entry.resolveSymbolicLinks() != entry.path) {
          throw StateError('Media erasure root is not contained');
        }
        final directory = Directory(entry.path);
        await for (final file in directory.list(followLinks: false)) {
          if (await FileSystemEntity.type(file.path, followLinks: false) !=
                  FileSystemEntityType.file ||
              !RegExp(
                '^$uuid${name.endsWith('.temporary') ? r"\.[a-z0-9]{1,8}$" : r"\.(uhm|part)$"}',
              ).hasMatch(p.basename(file.path))) {
            throw StateError('Media erasure inventory is not contained');
          }
        }
        await directory.delete(recursive: true);
        if (await FileSystemEntity.type(directory.path, followLinks: false) !=
            FileSystemEntityType.notFound) {
          throw StateError('Media erasure could not be verified');
        }
      }
    });
  }

  /// Failed preflight owns only this opaque stage directory, never the old root.
  static Future<void> discardPreparedRestore(
    LocalDataIdentity identity,
    String token,
  ) async {
    _validateMediaOperationToken(token);
    final owner = await _owner(identity, createRoot: false);
    await owner.serialized(() async {
      if (owner.holds.isNotEmpty) throw StateError('Media I/O is still owned');
      final stage = Directory('${owner.root.path}.stage.$token');
      await _requireMediaInventory(
        Directory('${owner.root.path}.rollback.$token'),
        null,
      );
      if (await _mediaDirectoryInventory(stage) != null) {
        await stage.delete(recursive: true);
      }
      await _requireMediaInventory(stage, null);
    });
  }

  /// Captures the old root and an already verified candidate under one owner.
  static Future<HermesMediaRestoreSet> captureRestoreSet(
    LocalDataIdentity identity,
    String token,
    Map<String, int> generations,
  ) async {
    _validateMediaOperationToken(token);
    final owner = await _owner(identity, createRoot: false);
    return owner.serialized(() async {
      if (owner.holds.isNotEmpty) throw StateError('Media I/O is still owned');
      final stage = await _safeDirectory(owner.root.parent.path, [
        '${_mediaNamespace(identity)}.stage.$token',
      ]);
      final old = await _mediaDirectoryInventory(owner.root);
      final candidate = (await _mediaDirectoryInventory(stage))!;
      final set = HermesMediaRestoreSet(
        operationToken: token,
        oldRootExisted: old != null,
        oldFiles: old ?? const [],
        candidateFiles: candidate,
        generations: generations,
      );
      return HermesMediaRestoreSet.fromJson(set.toJson());
    });
  }

  /// Publication runs only after the partition barrier drained all live holds.
  static Future<void> activateRestoreSet(
    LocalDataIdentity identity,
    HermesMediaRestoreSet inventory,
    HermesMediaRestorePhase phase,
    Future<void> Function(HermesMediaRestorePhase) persist,
  ) async {
    final set = HermesMediaRestoreSet.fromJson(inventory.toJson());
    final owner = await _owner(identity, createRoot: false);
    await owner.serialized(() async {
      if (owner.holds.isNotEmpty) throw StateError('Media I/O is still owned');
      final stage = Directory('${owner.root.path}.stage.${set.operationToken}');
      final rollback = Directory(
        '${owner.root.path}.rollback.${set.operationToken}',
      );
      Future<void> record(HermesMediaRestorePhase next) async {
        await persist(next);
        phase = next;
      }

      if (phase == HermesMediaRestorePhase.prepared) {
        await _requireMediaInventory(
          owner.root,
          set.oldRootExisted ? set.oldFiles : null,
        );
        await _requireMediaInventory(stage, set.candidateFiles);
        await _requireMediaInventory(rollback, null);
        await record(HermesMediaRestorePhase.oldPreserving);
      }
      if (phase == HermesMediaRestorePhase.oldPreserving) {
        await _requireMediaInventory(stage, set.candidateFiles);
        final oldActive = await _mediaDirectoryInventory(owner.root);
        final oldRollback = await _mediaDirectoryInventory(rollback);
        if (set.oldRootExisted) {
          if (oldActive != null &&
              oldRollback == null &&
              _sameMediaFiles(oldActive, set.oldFiles)) {
            await owner.root.rename(rollback.path);
          } else if (oldActive != null ||
              !_sameMediaFiles(oldRollback, set.oldFiles)) {
            throw const FormatException('Old media preservation is ambiguous');
          }
        } else if (oldActive != null || oldRollback != null) {
          throw const FormatException('Unexpected old media root');
        }
        await record(HermesMediaRestorePhase.oldPreserved);
      }
      if (phase == HermesMediaRestorePhase.oldPreserved ||
          phase == HermesMediaRestorePhase.candidateActivating) {
        await _requireMediaInventory(
          rollback,
          set.oldRootExisted ? set.oldFiles : null,
        );
        final active = await _mediaDirectoryInventory(owner.root);
        final staged = await _mediaDirectoryInventory(stage);
        if (staged != null &&
            active == null &&
            _sameMediaFiles(staged, set.candidateFiles)) {
          await record(HermesMediaRestorePhase.candidateActivating);
          await stage.rename(owner.root.path);
        } else if (phase != HermesMediaRestorePhase.candidateActivating ||
            staged != null ||
            !_sameMediaFiles(active, set.candidateFiles)) {
          throw const FormatException(
            'Candidate media publication is ambiguous',
          );
        }
        await record(HermesMediaRestorePhase.candidateActive);
      }
      if (phase != HermesMediaRestorePhase.candidateActive &&
          phase != HermesMediaRestorePhase.committed) {
        throw const FormatException('Invalid media publication phase');
      }
      await _requireMediaInventory(owner.root, set.candidateFiles);
      await _requireMediaInventory(stage, null);
      if (phase != HermesMediaRestorePhase.committed) {
        await _requireMediaInventory(
          rollback,
          set.oldRootExisted ? set.oldFiles : null,
        );
      }
    });
  }

  /// Whether [rollbackRestoreSet] can still bring back every previous file of a
  /// committed restore. Asked before anything of that restore is undone.
  static Future<bool> canRollbackRestoreSet(
    LocalDataIdentity identity,
    HermesMediaRestoreSet set,
  ) async {
    final owner = await _owner(identity, createRoot: false);
    return owner.serialized(() async {
      final active = await _mediaDirectoryInventory(owner.root);
      final rollback = Directory(
        '${owner.root.path}.rollback.${set.operationToken}',
      );
      return _sameMediaFiles(
            await _mediaDirectoryInventory(rollback),
            set.oldRootExisted ? set.oldFiles : null,
          ) &&
          (active == null || _someMediaFiles(active, set.candidateFiles));
    });
  }

  /// Restores the exact old root; an unrecognized physical state stays blocked.
  static Future<void> rollbackRestoreSet(
    LocalDataIdentity identity,
    HermesMediaRestoreSet inventory,
    Future<void> Function(HermesMediaRestorePhase) persist,
  ) async {
    final set = HermesMediaRestoreSet.fromJson(inventory.toJson());
    final owner = await _owner(identity, createRoot: false);
    await owner.serialized(() async {
      if (owner.holds.isNotEmpty) throw StateError('Media I/O is still owned');
      await persist(HermesMediaRestorePhase.rollbackRequested);
      final stage = Directory('${owner.root.path}.stage.${set.operationToken}');
      final rollback = Directory(
        '${owner.root.path}.rollback.${set.operationToken}',
      );
      final active = await _mediaDirectoryInventory(owner.root);
      final retained = await _mediaDirectoryInventory(rollback);
      final staged = await _mediaDirectoryInventory(stage);
      if (staged != null && !_someMediaFiles(staged, set.candidateFiles)) {
        throw const FormatException('Media rollback stage is corrupt');
      }
      if (set.oldRootExisted) {
        if (retained != null) {
          if (!_sameMediaFiles(retained, set.oldFiles) ||
              active != null && !_someMediaFiles(active, set.candidateFiles)) {
            throw const FormatException('Media rollback inventory mismatch');
          }
          if (active != null) await owner.root.delete(recursive: true);
          await rollback.rename(owner.root.path);
        } else if (!_sameMediaFiles(active, set.oldFiles)) {
          throw const FormatException('Previous media root is unavailable');
        }
      } else {
        if (retained != null ||
            active != null && !_someMediaFiles(active, set.candidateFiles)) {
          throw const FormatException('Unexpected media rollback inventory');
        }
        if (active != null) await owner.root.delete(recursive: true);
      }
      if (staged != null) await stage.delete(recursive: true);
      await _requireMediaInventory(
        owner.root,
        set.oldRootExisted ? set.oldFiles : null,
      );
      await _requireMediaInventory(rollback, null);
      await _requireMediaInventory(stage, null);
      await persist(HermesMediaRestorePhase.rollbackComplete);
    });
  }

  /// Call only after the paired commit record and database commit are durable.
  static Future<void> finishRestoreSet(
    LocalDataIdentity identity,
    HermesMediaRestoreSet inventory,
  ) async {
    final set = HermesMediaRestoreSet.fromJson(inventory.toJson());
    final owner = await _owner(identity, createRoot: false);
    await owner.serialized(() async {
      if (owner.holds.isNotEmpty) throw StateError('Media I/O is still owned');
      await _requireMediaInventory(owner.root, set.candidateFiles);
      await _requireMediaInventory(
        Directory('${owner.root.path}.stage.${set.operationToken}'),
        null,
      );
      final rollback = Directory(
        '${owner.root.path}.rollback.${set.operationToken}',
      );
      final retained = await _mediaDirectoryInventory(rollback);
      if (retained != null) {
        if (!set.oldRootExisted || !_someMediaFiles(retained, set.oldFiles)) {
          throw const FormatException(
            'Committed media rollback inventory mismatch',
          );
        }
        await rollback.delete(recursive: true);
      }
      await _requireMediaInventory(rollback, null);
    });
  }

  /// Called only after the old database closed; same-identity restore retains it.
  static Future<void> releaseClosedPartition(LocalDataIdentity identity) async {
    await quiescePartition(identity);
    for (final entry in _owners.entries.toList()) {
      final owner = await entry.value;
      if (owner.identity != identity) continue;
      await owner.close();
      _owners.removeWhere((candidate, _) => candidate == entry.key);
      _readyOwners.remove(owner);
    }
    _vaults.removeWhere((v) => v.identity == identity);
  }
}

final class _VaultWork {
  _VaultWork(this.vault, this.version, this.lease);
  final HermesMediaVault vault;
  final HermesMediaAssetVersion? version;
  final LocalDataExportOperationLease lease;
  final Completer<void> released = Completer<void>();
  _MediaProcessOwner? owner;
  bool cancelled = false;
  bool ioSettled = true;
  Future<void> Function()? cancelStream;
  Object? cancelError;
  void cancelStreamNow() {
    cancelStream?.call().then<void>(
      (_) {},
      onError: (Object error, StackTrace stack) {
        AppLogger.instance.event(
          error is TimeoutException
              ? LogEvents.syncHermesSessionTimedOut
              : LogEvents.syncHermesSessionDegraded,
          fields: asyncFailureFields(
            error,
            source: 'hermes_media_vault',
            operation: 'cancel_stream_now',
            category: 'sync',
          ),
        );

        // The owner retains this failure; release cannot turn it into settlement.
        cancelError = error;
      },
    );
  }

  void Function()? stop;
  void requestCancel() {
    cancelled = true;
    cancelStreamNow();
    stop?.call();
  }

  Future<void> release() async {
    if (released.isCompleted) return;
    if (!ioSettled || cancelError != null) {
      throw StateError('Media I/O settlement is unknown');
    }
    owner?.holds.remove(this);
    vault._work.remove(this);
    lease.release();
    released.complete();
    // Pending admission may have stopped before it could capture an owner.
    // The resolved registry preserves that original descriptor for this check.
    HermesMediaVault._closeDetachedIdleOwners(vault.identity);
  }
}

final class _MediaProcessOwner {
  _MediaProcessOwner(this.identity, this.root, this.lock) {
    HermesMediaVault._readyOwners.add(this);
  }
  final LocalDataIdentity identity;
  final Directory root;
  final OwnedFileLock lock;
  final Set<_VaultWork> holds = {};
  Future<void> _tail = Future<void>.value();
  bool _closed = false;
  int _serializedWork = 0;

  static Future<_MediaProcessOwner> acquire(
    String base,
    LocalDataIdentity identity, {
    required bool createRoot,
    bool Function()? isCurrent,
  }) async {
    final engineCurrent = OwnedFileLock.engineAdmissionFence();
    void check() {
      if (HermesMediaVault._engineDetached ||
          !engineCurrent() ||
          isCurrent?.call() == false) {
        throw const OwnedFileLockCancelled();
      }
    }

    check();
    final locks = await _safeDirectory(base, ['hermes_media_locks']);
    check();
    final lockFile = File(
      p.join(locks.path, '${_mediaNamespace(identity)}.lock'),
    );
    final type = await FileSystemEntity.type(lockFile.path, followLinks: false);
    if (type != FileSystemEntityType.file &&
        type != FileSystemEntityType.notFound) {
      throw StateError('Invalid media lifetime lock');
    }
    _MediaProcessOwner? readyOwner;
    final handle = await OwnedFileLock.tryAcquire(
      lockFile,
      isCurrent: () {
        check();
        return true;
      },
      purpose: OwnedFileLockPurpose.hermesMedia,
      canCloseOnDetach: () =>
          readyOwner != null &&
          readyOwner.holds.isEmpty &&
          readyOwner._serializedWork == 0 &&
          !_vaultsHaveWork(identity),
    );
    if (handle == null) {
      throw OwnedFileLockBusy();
    }
    try {
      check();
      final parent = await _safeDirectory(base, ['hermes_media', 'accounts']);
      check();
      final root = createRoot
          ? await _safeDirectory(parent.path, [_mediaNamespace(identity)])
          : Directory(p.join(parent.path, _mediaNamespace(identity)));
      check();
      final temporary = Directory(
        p.join(parent.path, '${_mediaNamespace(identity)}.temporary'),
      );
      final temporaryType = await FileSystemEntity.type(
        temporary.path,
        followLinks: false,
      );
      check();
      if (temporaryType != FileSystemEntityType.notFound) {
        if (temporaryType != FileSystemEntityType.directory ||
            await temporary.resolveSymbolicLinks() != temporary.path) {
          throw StateError('Temporary media directory is not contained');
        }
        // The exclusive process lock is held before new consumers are admitted.
        await for (final entry in temporary.list(followLinks: false)) {
          check();
          if (await FileSystemEntity.type(entry.path, followLinks: false) !=
                  FileSystemEntityType.file ||
              !RegExp(
                '^$_mediaUuidPattern'
                r'\.[a-z0-9]{1,8}$',
              ).hasMatch(p.basename(entry.path))) {
            throw StateError('Temporary media inventory is not contained');
          }
          check();
          await entry.delete();
        }
        check();
        await temporary.delete();
      }
      check();
      return readyOwner = _MediaProcessOwner(identity, root, handle);
    } catch (error) {
      await handle.close();
      rethrow;
    }
  }

  Future<T> serialized<T>(
    Future<T> Function() action, {
    bool retiring = false,
  }) async {
    _serializedWork++;
    final previous = _tail;
    final done = Completer<void>();
    _tail = done.future;
    await previous;
    try {
      if (_closed || lock.isClosed) {
        throw const OwnedFileLockCancelled();
      }
      if (!retiring && lock.admissionClosed) {
        throw const OwnedFileLockCancelled();
      }
      return await action();
    } finally {
      _serializedWork--;
      done.complete();
      HermesMediaVault._closeDetachedIdleOwners(identity);
    }
  }

  Future<File> file(String name) async {
    if (!RegExp(
      r'^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\.(uhm|part)$',
    ).hasMatch(name)) {
      throw const FormatException('Invalid media filename');
    }
    if (await FileSystemEntity.type(root.path, followLinks: false) !=
            FileSystemEntityType.directory ||
        await root.resolveSymbolicLinks() != root.path) {
      throw StateError('Media root is not contained');
    }
    final file = File(p.join(root.path, name));
    final type = await FileSystemEntity.type(file.path, followLinks: false);
    if (type != FileSystemEntityType.file &&
        type != FileSystemEntityType.notFound) {
      throw StateError('Media file is not contained');
    }
    if (type == FileSystemEntityType.file &&
        await file.resolveSymbolicLinks() != file.path) {
      throw StateError('Media file is not contained');
    }
    return file;
  }

  Future<void> close() => lock.isClosed
      ? Future<void>.value()
      : serialized(() async {
          if (holds.isNotEmpty) throw StateError('Media I/O is still owned');
          _closed = true;
          await lock.close();
        }, retiring: true);
}

bool _vaultsHaveWork(LocalDataIdentity identity) => HermesMediaVault._vaults
    .any((vault) => vault.identity == identity && vault._work.isNotEmpty);

Future<Directory> _safeDirectory(String base, List<String> parts) async {
  var current = Directory(base);
  for (final part in parts) {
    current = Directory(p.join(current.path, part));
    var type = await FileSystemEntity.type(current.path, followLinks: false);
    if (type == FileSystemEntityType.notFound) {
      await current.create();
      type = FileSystemEntityType.directory;
    }
    if (type != FileSystemEntityType.directory ||
        await current.resolveSymbolicLinks() != current.path) {
      throw StateError('Media directory is not contained');
    }
  }
  return current;
}

const _mediaUuidPattern =
    r'[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}';

void _validateMediaOperationToken(String token) {
  if (!RegExp(
    '^$_mediaUuidPattern'
    r'$',
  ).hasMatch(token)) {
    throw const FormatException('Invalid media restore operation token');
  }
}

Future<File> _containedMediaFile(
  Directory root,
  String name, {
  bool temporary = false,
}) async {
  if (!RegExp(
        '^$_mediaUuidPattern${temporary ? r"\.[a-z0-9]{1,8}$" : r"\.(uhm|part)$"}',
      ).hasMatch(name) ||
      await FileSystemEntity.type(root.path, followLinks: false) !=
          FileSystemEntityType.directory ||
      await root.resolveSymbolicLinks() != root.path) {
    throw const FormatException('Invalid contained media file');
  }
  final file = File(p.join(root.path, name));
  final type = await FileSystemEntity.type(file.path, followLinks: false);
  if (type != FileSystemEntityType.file &&
      type != FileSystemEntityType.notFound) {
    throw const FormatException('Invalid contained media file');
  }
  if (type == FileSystemEntityType.file &&
      await file.resolveSymbolicLinks() != file.path) {
    throw const FormatException('Invalid contained media file');
  }
  return file;
}

/// Exact physical bytes retained by the existing backup restore journal.
final class HermesMediaRestoreFile {
  const HermesMediaRestoreFile({
    required this.name,
    required this.size,
    required this.sha256,
  });
  final String name;
  final int size;
  final String sha256;
  Map<String, Object> toJson() => {
    'name': name,
    'size': size,
    'sha256': sha256,
  };
  static HermesMediaRestoreFile fromJson(Object? raw) {
    if (raw is! Map<String, dynamic> ||
        raw.length != 3 ||
        raw['name'] is! String ||
        raw['size'] is! int ||
        raw['sha256'] is! String) {
      throw const FormatException('Invalid media restore file proof');
    }
    final file = HermesMediaRestoreFile(
      name: raw['name'] as String,
      size: raw['size'] as int,
      sha256: raw['sha256'] as String,
    );
    if (!RegExp(
          '^$_mediaUuidPattern'
          r'\.(uhm|part)$',
        ).hasMatch(file.name) ||
        file.size < 0 ||
        file.size > 26217728 ||
        !RegExp(r'^[0-9a-f]{64}$').hasMatch(file.sha256)) {
      throw const FormatException('Invalid media restore file proof');
    }
    return file;
  }
}

/// Target-local inventory; portable backup hashes never populate this record.
final class HermesMediaRestoreSet {
  const HermesMediaRestoreSet({
    required this.operationToken,
    required this.oldRootExisted,
    required this.oldFiles,
    required this.candidateFiles,
    required this.generations,
  });
  final String operationToken;
  final bool oldRootExisted;
  final List<HermesMediaRestoreFile> oldFiles;
  final List<HermesMediaRestoreFile> candidateFiles;
  final Map<String, int> generations;

  Map<String, Object> toJson() => {
    'operationToken': operationToken,
    'oldRootExisted': oldRootExisted,
    'oldFiles': oldFiles.map((f) => f.toJson()).toList(),
    'candidateFiles': candidateFiles.map((f) => f.toJson()).toList(),
    'generations': generations,
  };

  static HermesMediaRestoreSet fromJson(Object? raw) {
    if (raw is! Map<String, dynamic> ||
        raw.length != 5 ||
        raw['operationToken'] is! String ||
        raw['oldRootExisted'] is! bool ||
        raw['oldFiles'] is! List ||
        raw['candidateFiles'] is! List ||
        raw['generations'] is! Map<String, dynamic>) {
      throw const FormatException('Invalid media restore inventory');
    }
    final token = raw['operationToken'] as String;
    _validateMediaOperationToken(token);
    List<HermesMediaRestoreFile> files(String key) {
      final values = (raw[key] as List)
          .map(HermesMediaRestoreFile.fromJson)
          .toList();
      String? previous;
      for (final file in values) {
        if (previous != null && previous.compareTo(file.name) >= 0) {
          throw const FormatException('Unordered media restore inventory');
        }
        previous = file.name;
      }
      return List.unmodifiable(values);
    }

    final oldFiles = files('oldFiles');
    final candidateFiles = files('candidateFiles');
    final generations = <String, int>{};
    for (final entry in (raw['generations'] as Map<String, dynamic>).entries) {
      if (entry.value is! int) {
        throw const FormatException('Invalid media generation');
      }
      HermesMediaAssetVersion(entry.key, entry.value as int).validate();
      generations[entry.key] = entry.value as int;
    }
    if (!(raw['oldRootExisted'] as bool) && oldFiles.isNotEmpty ||
        generations.length != candidateFiles.length ||
        candidateFiles.any(
          (file) =>
              !file.name.endsWith('.uhm') ||
              !generations.containsKey(file.name.substring(0, 36)),
        )) {
      throw const FormatException('Media restore identity inventory mismatch');
    }
    return HermesMediaRestoreSet(
      operationToken: token,
      oldRootExisted: raw['oldRootExisted'] as bool,
      oldFiles: oldFiles,
      candidateFiles: candidateFiles,
      generations: Map.unmodifiable(generations),
    );
  }
}

/// Durable intents distinguish expected rename windows from ambiguous roots.
enum HermesMediaRestorePhase {
  prepared,
  oldPreserving,
  oldPreserved,
  candidateActivating,
  candidateActive,
  rollbackRequested,
  rollbackComplete,
  committed,
}

Future<List<HermesMediaRestoreFile>?> _mediaDirectoryInventory(
  Directory root,
) async {
  if (await root.parent.resolveSymbolicLinks() != root.parent.path) {
    throw const FormatException('Media restore parent is not contained');
  }
  final type = await FileSystemEntity.type(root.path, followLinks: false);
  if (type == FileSystemEntityType.notFound) return null;
  if (type != FileSystemEntityType.directory ||
      await root.resolveSymbolicLinks() != root.path) {
    throw const FormatException('Media restore directory is not contained');
  }
  final files = <HermesMediaRestoreFile>[];
  await for (final entry in root.list(followLinks: false)) {
    final file = await _containedMediaFile(root, p.basename(entry.path));
    final size = await file.length();
    if (size > 26217728) {
      throw const FormatException('Media restore file exceeds its bound');
    }
    final digest = await crypto.sha256.bind(file.openRead()).first;
    if (await file.length() != size) {
      throw const FormatException('Media restore file changed');
    }
    files.add(
      HermesMediaRestoreFile(
        name: p.basename(file.path),
        size: size,
        sha256: digest.toString(),
      ),
    );
  }
  files.sort((a, b) => a.name.compareTo(b.name));
  return files;
}

bool _sameMediaFiles(
  List<HermesMediaRestoreFile>? actual,
  List<HermesMediaRestoreFile>? expected,
) {
  if (actual == null || expected == null) {
    return actual == null && expected == null;
  }
  if (actual.length != expected.length) return false;
  for (var i = 0; i < actual.length; i++) {
    if (actual[i].name != expected[i].name ||
        actual[i].size != expected[i].size ||
        actual[i].sha256 != expected[i].sha256) {
      return false;
    }
  }
  return true;
}

/// What an interrupted removal of [expected] may have left: nothing foreign or
/// changed, but perhaps not every file.
bool _someMediaFiles(
  List<HermesMediaRestoreFile> actual,
  List<HermesMediaRestoreFile> expected,
) {
  final left = {for (final file in actual) file.name};
  return _sameMediaFiles(actual, [
    for (final file in expected)
      if (left.contains(file.name)) file,
  ]);
}

Future<void> _requireMediaInventory(
  Directory root,
  List<HermesMediaRestoreFile>? expected,
) async {
  if (!_sameMediaFiles(await _mediaDirectoryInventory(root), expected)) {
    throw const FormatException('Media restore inventory mismatch');
  }
}
