// SPDX-License-Identifier: MIT
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/logging/log_fields.dart';
import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:crypto/crypto.dart' as crypto;

import '../../../core/errors/exceptions.dart';
import '../../../core/local_data/local_data_identity.dart';
import '../../../core/storage/private_file_store.dart';
import 'private_file_envelope.dart';
import 'private_file_manifest.dart';
import 'private_file_operations.dart';
import 'private_file_native_io.dart';

part 'private_file_reads.dart';
part 'private_file_retirement_store.dart';
part 'private_file_publication.dart';
part 'private_file_workspace_store.dart';
part 'private_file_workspace_snapshot_store.dart';

/// Test seam for a process stopping at a durable write boundary.
enum PrivateFileWriteStep {
  beforeTempWrite,
  afterTempWrite,
  afterRename,
  afterManifestCommit,
}

/// A simulated process death leaves the journal for a newly acquired owner.
final class PrivateFileSimulatedCrash implements Exception {
  const PrivateFileSimulatedCrash();
}

/// Inactive file engine. The caller owns the root, SQLCipher manifest, and OS
/// owner for the whole session; no live provider constructs this class.
final class ManifestPrivateFileStore
    implements PrivateFileStore, PrivateWorkspaceBackendFactory {
  ManifestPrivateFileStore({
    required Directory root,
    required PrivateFileManifest manifest,
    required PrivateFileEnvelope envelope,
    void Function(PrivateFileWriteStep step)? onWriteStep,
    Future<void> Function(RandomAccessFile, Uint8List)? appendCiphertext,
    PrivateFileNativeIo? nativeIo,
  }) : _root = root,
       _manifest = manifest,
       _envelope = envelope,
       _onWriteStep = onWriteStep,
       _appendCiphertext = appendCiphertext,
       _native = nativeIo ?? PrivateFileNativeIo();

  PrivateFileOwnedUnlink? _retirementNativeDebt;
  final PrivateFileNativeIo _native;
  final Directory _root;
  final PrivateFileManifest _manifest;
  final PrivateFileEnvelope _envelope;
  final void Function(PrivateFileWriteStep step)? _onWriteStep;
  final Future<void> Function(RandomAccessFile, Uint8List)? _appendCiphertext;
  PrivateFileOperationOwner get _owner => _manifest.owner;

  Future<String> _rootPath() async {
    _owner.requireCurrent();
    final path = p.normalize(p.absolute(_root.path));
    final type = await FileSystemEntity.type(path, followLinks: false);
    _owner.requireCurrent();
    final canonical = await _root.resolveSymbolicLinks();
    _owner.requireCurrent();
    if (type != FileSystemEntityType.directory || canonical != path) {
      throw const PrivateFileException(
        AppErrorCode.privateFileOwnerUnavailable,
      );
    }
    return path;
  }

  File _target(String root, PrivateFileBinding binding) => File(
    p.join(
      root,
      '${binding.ownerNamespace}.${binding.objectId}.${binding.revision}.ucpf',
    ),
  );
  File _temp(String root, String operationId) =>
      File(p.join(root, '.private-$operationId.tmp'));

  Future<bool> _existsRegular(File file) async {
    _owner.requireCurrent();
    final type = await FileSystemEntity.type(file.path, followLinks: false);
    _owner.requireCurrent();
    if (type == FileSystemEntityType.notFound) return false;
    if (type != FileSystemEntityType.file) {
      throw const PrivateFileException(AppErrorCode.privateFileManifestInvalid);
    }
    return true;
  }

  void _checkBinding(PrivateFileBinding binding) {
    _owner.requireCurrent();
    if (binding.owner != _owner.identity) {
      throw const PrivateFileException(AppErrorCode.privateFileBindingInvalid);
    }
  }

  @override
  Future<PrivateFileProof> put(
    PrivateFileBinding binding,
    Stream<List<int>> source,
  ) => _owner.runOperation(() => _put(binding, source));

  Future<PrivateFileProof> _put(
    PrivateFileBinding binding,
    Stream<List<int>> source, {
    String? migrationGroupId,
  }) async {
    _checkBinding(binding);
    final root = await _rootPath();
    final target = _target(root, binding);
    if (await _existsRegular(target)) {
      throw const PrivateFileException(AppErrorCode.privateFileManifestInvalid);
    }
    final random = Random.secure();
    final operationId =
        migrationGroupId ??
        List.generate(
          16,
          (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
        ).join();
    final temp = _temp(root, operationId);
    if (migrationGroupId == null) {
      await _manifest.plan(
        operationId: operationId,
        objectId: binding.objectId,
        revision: binding.revision,
        logicalLength: binding.logicalLength,
      );
    }
    var committed = false;
    var producerStarted = false;
    try {
      _onWriteStep?.call(PrivateFileWriteStep.beforeTempWrite);
      await _manifest.beginProducer(operationId);
      producerStarted = true;
      if (await _existsRegular(temp)) {
        throw const PrivateFileException(
          AppErrorCode.privateFileManifestInvalid,
        );
      }
      final handle = await _native.open(
        temp,
        FileMode.writeOnly,
        _owner,
        appendCiphertext: _appendCiphertext,
      );
      late final PrivateFileProof proof;
      try {
        await _manifest.activateProducer(operationId);
        proof = await _envelope.write(
          binding: binding,
          source: source,
          append: handle.write,
        );
        await handle.flush();
      } finally {
        await handle.close();
        await _manifest.closeProducer(operationId);
      }
      _onWriteStep?.call(PrivateFileWriteStep.afterTempWrite);
      _owner.requireCurrent();
      await temp.rename(target.path);
      _owner.requireCurrent();
      _onWriteStep?.call(PrivateFileWriteStep.afterRename);
      await _manifest.markWritten(operationId);
      await _manifest.markVerified(
        operationId,
        logicalSha256: proof.logicalSha256,
        ciphertextSha256: proof.ciphertextSha256,
        ciphertextLength: proof.ciphertextLength,
      );
      if (migrationGroupId != null) {
        await _verifyFile(target, binding, proof);
        _owner.requireClosedMaintenance();
        if (proof.logicalSha256 !=
            await _manifest.legacyGroupFingerprint(operationId)) {
          throw const PrivateFileException(
            AppErrorCode.privateFileAuthenticationFailed,
          );
        }
        _owner.requireClosedMaintenance();
        return proof;
      }
      await _manifest.commitReferences(operationId);
      committed = true;
      _onWriteStep?.call(PrivateFileWriteStep.afterManifestCommit);
      await _manifest.markDeletePending(operationId);
      await _manifest.finish(operationId);
      return proof;
    } on PrivateFileNativeSettlementUnknown {
      // Neither unlink nor abort may advertise settlement after uncertain close.
      rethrow;
    } on PrivateFileSimulatedCrash {
      rethrow;
    } catch (error, stackTrace) {
      final failureCode = error is PrivateFileException
          ? error.errorCode
          : AppErrorCode.privateFileManifestInvalid;
      if (migrationGroupId != null) {
        await _manifest.recordMigrationFailure(operationId, failureCode);
        Error.throwWithStackTrace(error, stackTrace);
      }
      if (!committed) {
        _owner.requireCurrent();
        if (producerStarted) await _manifest.closeProducer(operationId);
        await _manifest.markAbortPending(operationId, failureCode);
        if (await _existsRegular(temp)) await temp.delete();
        if (await _existsRegular(target)) await target.delete();
        await _manifest.finishAbort(operationId);
      } else {
        await _manifest.recordCommittedFailure(operationId, failureCode);
      }
      // The error remains visible; recovery owns cleanup after a process loss.
      Error.throwWithStackTrace(error, stackTrace);
    }
  }

  /// Copies one exact closed-maintenance source into a sealed group candidate.
  /// Absolute canonical locators inside the already owned private root only:
  /// legacy external/relative roots require a qualified A2-A5
  /// feature adapter. The native source closes before this call can publish.
  Future<PrivateFileProof> prepareVerifiedGroupObject(
    String groupId,
    File source,
  ) => _owner.runOperation(() async {
    _owner.requireClosedMaintenance();
    if (!await _manifest.isGroupCaptureSealed(groupId)) {
      throw const PrivateFileException(AppErrorCode.privateFileManifestInvalid);
    }
    _owner.requireClosedMaintenance();
    await _requireExactLegacySource(groupId, source);
    final target = await _manifest.pendingTarget(groupId);
    _owner.requireClosedMaintenance();
    final handle = await _native.open(source, FileMode.read, _owner);
    try {
      return await _put(
        target.binding,
        handle.read(),
        migrationGroupId: groupId,
      );
    } finally {
      await handle.close();
    }
  });

  Future<void> _requireExactLegacySource(String groupId, File source) async {
    _owner.requireClosedMaintenance();
    final locator = await _manifest.legacyGroupSource(groupId);
    _owner.requireClosedMaintenance();
    final absolute = p.normalize(p.absolute(source.path));
    final root = await _rootPath();
    _owner.requireClosedMaintenance();
    if (!p.isAbsolute(locator) ||
        p.normalize(locator) != absolute ||
        !p.isWithin(root, absolute) ||
        absolute == p.join(root, '${_owner.namespace}.lock') ||
        p.basename(absolute).startsWith('.private-') ||
        absolute.endsWith('.ucpf')) {
      throw const PrivateFileException(AppErrorCode.privateFileBindingInvalid);
    }
    if (!await _existsRegular(source)) {
      throw const PrivateFileException(
        AppErrorCode.privateFileAuthenticationFailed,
      );
    }
    _owner.requireClosedMaintenance();
    final canonical = await source.resolveSymbolicLinks();
    _owner.requireClosedMaintenance();
    if (canonical != absolute) {
      throw const PrivateFileException(AppErrorCode.privateFileBindingInvalid);
    }
  }

  /// Publication and source retirement remain distinct durable obligations.
  /// Any source/lease/feature debt leaves deletePending + bootstrap intact.
  Future<void> publishAndRetireLegacyGroup(String groupId) =>
      _owner.runOperation(() async {
        _owner.requireClosedMaintenance();
        final target = await _manifest.pendingTarget(groupId);
        _owner.requireClosedMaintenance();
        final root = await _rootPath();
        await _verifyFile(
          _target(root, target.binding),
          target.binding,
          target.proof,
        );
        _owner.requireClosedMaintenance();
        await _manifest.commitExactFeatureAliases(groupId);
        _owner.requireClosedMaintenance();
        _onWriteStep?.call(PrivateFileWriteStep.afterManifestCommit);
        await _retireLegacyGroupSource(groupId, target);
      });

  Future<void> _retireLegacyGroupSource(
    String groupId,
    PrivateFileTarget target,
  ) async {
    await _manifest.markGroupDeletePending(groupId);
    _owner.requireClosedMaintenance();
    if (!await _manifest.canRetireLegacyGroupSource(groupId)) {
      throw const PrivateFileException(
        AppErrorCode.privateFileOwnerUnavailable,
      );
    }
    _owner.requireClosedMaintenance();
    final locator = await _manifest.legacyGroupSource(groupId);
    _owner.requireClosedMaintenance();
    final source = File(locator);
    if (await _existsRegular(source)) {
      await _requireExactLegacySource(groupId, source);
      final handle = await _native.open(source, FileMode.read, _owner);
      try {
        // Compare original bytes again after commit. A changed path must not be
        // unlinked, even if the new immutable object remains authoritative.
        final digest = await crypto.sha256.bind(handle.read()).first;
        _owner.requireClosedMaintenance();
        if (digest.toString() != target.proof!.logicalSha256) {
          throw const PrivateFileException(
            AppErrorCode.privateFileAuthenticationFailed,
          );
        }
      } finally {
        await handle.close();
      }
      _owner.requireClosedMaintenance();
      await source.delete();
      _owner.requireClosedMaintenance();
    } else if (!p.isAbsolute(locator) || p.normalize(locator) != locator) {
      throw const PrivateFileException(AppErrorCode.privateFileBindingInvalid);
    }
    await _manifest.finishLegacyGroup(groupId);
    _owner.requireClosedMaintenance();
  }

  Future<void> _recoverLegacyGroup(
    PrivateFilePendingOperation pending,
    String root,
  ) async {
    _owner.requireClosedMaintenance();
    if (!await _manifest.isGroupCaptureSealed(pending.operationId)) {
      // Capture resumes only through its bounded typed API. No promotion of an
      // incomplete member set, even if a candidate file happens to authenticate.
      throw const PrivateFileException(AppErrorCode.privateFileManifestInvalid);
    }
    final target = await _manifest.pendingTarget(pending.operationId);
    _owner.requireClosedMaintenance();
    if (target.formatVersion != 1 || target.keyId != 1) {
      throw const PrivateFileException(
        AppErrorCode.privateFileFormatUnsupported,
      );
    }
    final file = _target(root, target.binding);
    if (const ['committed', 'deletePending', 'done'].contains(pending.phase)) {
      await _verifyFile(file, target.binding, target.proof);
      if (pending.phase == 'done') {
        await _manifest.finishLegacyGroup(pending.operationId);
      } else {
        await _retireLegacyGroupSource(pending.operationId, target);
      }
      return;
    }
    final temp = _temp(root, pending.operationId);
    final candidate = await _existsRegular(file) ? file : temp;
    final proof = await _verifyFile(candidate, target.binding, target.proof);
    _owner.requireClosedMaintenance();
    if (proof.logicalSha256 !=
        await _manifest.legacyGroupFingerprint(pending.operationId)) {
      throw const PrivateFileException(
        AppErrorCode.privateFileAuthenticationFailed,
      );
    }
    if (candidate.path != file.path) await candidate.rename(file.path);
    _owner.requireClosedMaintenance();
    if (pending.phase == 'planned') {
      await _manifest.markWritten(pending.operationId);
    }
    if (const ['planned', 'written'].contains(pending.phase)) {
      await _manifest.markVerified(
        pending.operationId,
        logicalSha256: proof.logicalSha256,
        ciphertextSha256: proof.ciphertextSha256,
        ciphertextLength: proof.ciphertextLength,
      );
    }
    await publishAndRetireLegacyGroup(pending.operationId);
  }

  @override
  Future<PrivateFileVerifiedRead> readVerified(PrivateFileBinding binding) =>
      _owner.runOperation(() => _readVerified(binding));

  Future<PrivateFileVerifiedRead> _readVerified(PrivateFileBinding binding) =>
      _prepareStreamRead(binding);

  @override
  Future<PrivateFileVerifiedPath> readPathVerified(
    PrivateFileBinding binding, {
    required int maximumPlaintextBytes,
  }) => _owner.runOperation(
    () => _preparePathRead(binding, maximumPlaintextBytes),
  );

  @override
  Future<PrivateFileVerifiedRead> readLocatorVerified(String locator) async {
    PrivateFileVerifiedRead? prepared;
    try {
      return await _manifest.withResolvedPrivateLocator(locator, (
        target,
      ) async {
        final read = await _prepareStreamRead(target.binding);
        prepared = read;
        _owner.requirePublicationAdmission();
        return read;
      });
    } catch (error, stackTrace) {
      await prepared?.close();
      Error.throwWithStackTrace(error, stackTrace);
    }
  }

  @override
  Future<PrivateFileVerifiedPath> readLocatorPathVerified(
    String locator, {
    required int maximumPlaintextBytes,
  }) async {
    PrivateFileVerifiedPath? prepared;
    try {
      return await _manifest.withResolvedPrivateLocator(locator, (
        target,
      ) async {
        final read = await _preparePathRead(
          target.binding,
          maximumPlaintextBytes,
        );
        prepared = read;
        _owner.requirePublicationAdmission();
        return read;
      });
    } catch (error, stackTrace) {
      await prepared?.close();
      Error.throwWithStackTrace(error, stackTrace);
    }
  }

  @override
  Future<PrivateFilePublicationExpectation> capturePublication({
    required String referenceId,
    required PrivateFileLegacyFeature feature,
    required int entityId,
  }) => _manifest.capturePreparedPublication(
    referenceId: referenceId,
    feature: feature,
    entityId: entityId,
  );

  @override
  Future<PrivateFilePreparedPublication> preparePublication(
    PrivateFileBinding binding,
    Stream<List<int>> source, {
    required PrivateFilePublicationExpectation expectation,
  }) => _preparePublication(binding, source, expectation);

  @override
  Future<PrivateWorkspacePublicationExpectation> captureWorkspacePublication(
    PrivateWorkspaceWrite request,
  ) => _manifest.captureWorkspaceWrite(request, _workspaceId(), _workspaceId());

  @override
  Future<PrivateWorkspacePreparedPublication> prepareWorkspacePublication(
    PrivateFileBinding binding,
    Stream<List<int>> source, {
    required PrivateWorkspacePublicationExpectation expectation,
    String? authoredText,
    void Function()? checkCurrent,
  }) => _prepareWorkspace(
    binding,
    source,
    expectation,
    authoredText,
    checkCurrent,
  );

  @override
  PrivateWorkspaceSnapshotReader bindWorkspaceReader({
    required Object database,
    required Object secureStorage,
  }) {
    _manifest.requireWorkspaceReaderBinding(
      database,
      secureStorage,
      _owner.generation,
    );
    return _BoundWorkspaceSnapshotReader._(
      this,
      database,
      secureStorage,
      _owner.generation,
    );
  }

  @override
  PrivateWorkspaceBackend bindWorkspaceBackend({
    required Object database,
    required Object secureStorage,
  }) {
    _manifest.requireWorkspaceReaderBinding(
      database,
      secureStorage,
      _owner.generation,
    );
    return _BoundWorkspaceBackend._(
      this,
      database,
      secureStorage,
      _owner.generation,
    );
  }

  @override
  Future<PrivateWorkspaceByteSnapshot> readWorkspaceSnapshot(
    PrivateWorkspaceReadSelection selection, {
    int maximumBytes = 25 * 1024 * 1024,
    void Function()? checkCurrent,
  }) => _owner.runOperation(
    () => _readWorkspaceSnapshot(selection, maximumBytes, checkCurrent),
  );

  @override
  Future<void> remove(PrivateFileBinding binding) =>
      _owner.runOperation(() => _remove(binding));

  Future<void> _remove(PrivateFileBinding binding) async {
    _checkBinding(binding);
    final root = await _rootPath();
    await _manifest.markRemoved(binding);
    final file = _target(root, binding);
    if (await _existsRegular(file)) await file.delete();
  }

  @override
  Future<void> recover(LocalDataIdentity owner) =>
      _owner.runOperation(() => _recover(owner));

  Future<void> _recover(LocalDataIdentity owner) async {
    if (owner != _owner.identity) {
      throw const PrivateFileException(AppErrorCode.privateFileBindingInvalid);
    }
    final root = await _rootPath();
    if (_owner.hasActiveConsumers) {
      throw const PrivateFileException(
        AppErrorCode.privateFileOwnerUnavailable,
      );
    }
    await _recoverReadLeases(root);
    final pending = await _manifest.recoverPending();
    if (pending?.kind == 'objectRetirement') {
      await _cleanupRetiredObjects(root);
      return;
    }
    if (pending != null &&
        await _manifest.isMigrationGroup(pending.operationId)) {
      await _recoverLegacyGroup(pending, root);
      return;
    }
    if (pending != null &&
        pending.phase != null &&
        await _manifest.isPreparedPublication(pending.operationId)) {
      await _recoverPrepared(pending, root);
      return;
    }
    if (pending != null &&
        pending.phase != null &&
        await _manifest.isWorkspacePublication(pending.operationId)) {
      await _retireWorkspace(pending.operationId, root);
      return;
    }
    // Validate/adopt all journals before any unrelated deleted-byte cleanup.
    await _cleanRemoved(root);
    if (pending == null) {
      await _cleanupRetiredObjects(root);
      return;
    }
    final temp = _temp(root, pending.operationId);
    if (pending.phase == null) {
      if (await _existsRegular(temp)) await temp.delete();
      await _manifest.clearBootstrap();
      return;
    }
    final target = await _manifest.pendingTarget(pending.operationId);
    final file = _target(root, target.binding);
    if (pending.phase == 'abortPending' || pending.phase == 'aborted') {
      if (await _existsRegular(temp)) await temp.delete();
      if (await _existsRegular(file)) await file.delete();
      await _manifest.finishAbort(pending.operationId);
      return;
    }
    if (target.formatVersion != 1) {
      throw const PrivateFileException(
        AppErrorCode.privateFileFormatUnsupported,
      );
    }
    if (target.keyId != 1) {
      throw const PrivateFileException(AppErrorCode.privateFileKeyUnavailable);
    }
    if (pending.phase == 'done') {
      await _manifest.finish(pending.operationId);
      return;
    }
    if (pending.phase == 'committed' || pending.phase == 'deletePending') {
      await _verifyFile(file, target.binding, target.proof);
      if (pending.phase == 'committed') {
        await _manifest.markDeletePending(pending.operationId);
      }
      await _manifest.finish(pending.operationId);
      if (await _existsRegular(temp)) await temp.delete();
      return;
    }
    PrivateFileProof? proof;
    if (await _existsRegular(file)) {
      proof = await _recoverableProof(file, target.binding, target.proof);
    } else if (await _existsRegular(temp)) {
      proof = await _recoverableProof(temp, target.binding, target.proof);
      if (proof != null) {
        _owner.requireCurrent();
        await temp.rename(file.path);
      }
    }
    if (proof == null) {
      await _manifest.markAbortPending(
        pending.operationId,
        AppErrorCode.privateFileAuthenticationFailed,
      );
      if (await _existsRegular(temp)) await temp.delete();
      if (await _existsRegular(file)) await file.delete();
      await _manifest.finishAbort(pending.operationId);
      return;
    }
    if (pending.phase == 'planned') {
      await _manifest.markWritten(pending.operationId);
    }
    if (pending.phase == 'planned' || pending.phase == 'written') {
      await _manifest.markVerified(
        pending.operationId,
        logicalSha256: proof.logicalSha256,
        ciphertextSha256: proof.ciphertextSha256,
        ciphertextLength: proof.ciphertextLength,
      );
    }
    await _manifest.commitReferences(pending.operationId);
    await _manifest.markDeletePending(pending.operationId);
    await _manifest.finish(pending.operationId);
    if (await _existsRegular(temp)) await temp.delete();
  }

  Future<PrivateFileProof> _verifyFile(
    File file,
    PrivateFileBinding binding,
    PrivateFileProof? expected,
  ) async {
    if (!await _existsRegular(file)) {
      throw const PrivateFileException(
        AppErrorCode.privateFileAuthenticationFailed,
      );
    }
    final handle = await _native.open(file, FileMode.read, _owner);
    late final PrivateFileProof proof;
    try {
      proof = await _envelope.verify(binding: binding, source: handle.read());
    } finally {
      await handle.close();
    }
    if (expected != null && !_sameProof(proof, expected)) {
      throw const PrivateFileException(
        AppErrorCode.privateFileAuthenticationFailed,
      );
    }
    return proof;
  }

  Future<PrivateFileProof?> _recoverableProof(
    File file,
    PrivateFileBinding binding,
    PrivateFileProof? expected,
  ) => _verifyFile(file, binding, expected).then<PrivateFileProof?>(
    (proof) => proof,
    onError: (Object error, StackTrace stackTrace) {
      AppLogger.instance.event(
        error is TimeoutException
            ? LogEvents.storagePrivateReadTimedOut
            : LogEvents.storagePrivateReadDegraded,
        fields: asyncFailureFields(
          error,
          source: 'private_file_store_impl',
          operation: 'recoverable_proof',
          category: 'storage',
        ),
      );

      // Authentication failure is the expected rollback verdict. All other
      // I/O and ownership failures remain visible to the caller.
      if (error is PrivateFileException &&
          error.errorCode == AppErrorCode.privateFileAuthenticationFailed) {
        return null;
      }
      Error.throwWithStackTrace(error, stackTrace);
    },
  );

  Future<void> _cleanRemoved(String root) async {
    for (final binding in await _manifest.deletedTargets()) {
      _owner.requireCurrent();
      final file = _target(root, binding);
      if (await _existsRegular(file)) await file.delete();
    }
  }

  bool _sameProof(PrivateFileProof actual, PrivateFileProof expected) =>
      actual.logicalSha256 == expected.logicalSha256 &&
      actual.ciphertextSha256 == expected.ciphertextSha256 &&
      actual.ciphertextLength == expected.ciphertextLength;
}
