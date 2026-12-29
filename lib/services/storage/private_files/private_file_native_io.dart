// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import '../../../core/errors/exceptions.dart';
import '../../../core/storage/private_file_store.dart';
import '../../../core/storage/owned_file_lock.dart';
import 'private_file_operations.dart';
import 'private_file_envelope.dart';
import 'private_file_manifest.dart';

/// A native close failed without proving descriptor retirement. Never retry the
/// underlying close: a reused numeric descriptor could belong to another owner.
final class PrivateFileNativeSettlementUnknown implements Exception {
  const PrivateFileNativeSettlementUnknown();

  @override
  String toString() => 'Private file native settlement is unknown';
}

/// Actual native call boundary. An injected implementation must forward the
/// real operation and keep ownership until that operation settles. In particular
/// an opener must either return its opened handle or positively close it before
/// failing. This is also the seam used to qualify held native completions.
class PrivateFileNativeCalls {
  PrivateFileNativeCalls(this.handle, {this.appendCiphertext});
  final RandomAccessFile handle;
  final Future<void> Function(RandomAccessFile, Uint8List)? appendCiphertext;

  Future<Uint8List> read(int count) => handle.read(count);
  Future<void> seek(int offset) async {
    await handle.setPosition(offset);
  }

  Future<void> write(Uint8List bytes) async {
    if (appendCiphertext case final append?) {
      await append(handle, bytes);
    } else {
      await handle.writeFrom(bytes);
    }
  }

  Future<void> flush() async {
    await handle.flush();
  }

  Future<void> close() async {
    await handle.close();
  }
}

/// Internal descriptor ownership adapter in the inactive private-file module.
/// File/root containment remains a caller precondition; this Dart adapter does
/// not claim native no-follow protection against hostile path replacement.
final class PrivateFileNativeIo {
  PrivateFileNativeIo({
    Future<PrivateFileNativeCalls> Function(File file, FileMode mode)? open,
  }) : _open = open;
  final Future<PrivateFileNativeCalls> Function(File, FileMode)? _open;

  /// Bounded permanent consumer-slot inode. Recovery must obtain this exact
  /// native lock before removing a candidate potentially owned by another
  /// process. Lock age and the namespace owner's death are not that proof.
  Future<PrivateFileNativeLeaseLock> acquireLeaseLock(
    File file,
    PrivateFileOperationOwner owner,
  ) async {
    owner.requireAdmitted();
    final OwnedFileLock? handle;
    try {
      handle = await OwnedFileLock.tryAcquire(file);
    } on OwnedFileLockSettlementUnknown catch (error, stackTrace) {
      owner.retainSettlementFailure(error, stackTrace);
      Error.throwWithStackTrace(
        const PrivateFileNativeSettlementUnknown(),
        stackTrace,
      );
    }
    if (handle == null) {
      throw const PrivateFileException(
        AppErrorCode.privateFileOwnerUnavailable,
      );
    }
    final native = PrivateFileNativeLeaseLock._(handle, owner);
    try {
      native._removeRegistration = owner.registerNativeHandle(native.close);
      return native;
    } catch (error, stackTrace) {
      await native.close();
      Error.throwWithStackTrace(error, stackTrace);
    }
  }

  /// Mints an opaque single-use operation after full descriptor authentication
  /// and close, or an absent-target observation under the original guard.
  /// Absence grants no SQL authority: only the exact retirement transaction can
  /// settle its durable deletion intent. The cleanup lock stays owned through
  /// dispatch; dispatch verifies again so a replaced path is never trusted from
  /// an earlier verification. The manifest must still prove its exact SQL CAS.
  Future<PrivateFileOwnedUnlink> prepareUnlink({
    required File target,
    required PrivateFileBinding binding,
    required PrivateFileProof proof,
    required PrivateFileOperationOwner owner,
    required String operationId,
    required PrivateFileEnvelope envelope,
  }) async {
    owner.requireRetirementTarget(target, binding);
    if (!RegExp(r'^[A-Za-z0-9_-]{1,128}$').hasMatch(operationId)) {
      throw const PrivateFileException(AppErrorCode.privateFileBindingInvalid);
    }
    final guard = await acquireLeaseLock(
      File(
        '${target.parent.path}/.private-${binding.ownerNamespace}-retirement.lock',
      ),
      owner,
    );
    try {
      owner.requireRetirementTarget(target, binding);
      final capability = PrivateFileOwnedUnlink._(
        this,
        target,
        binding,
        proof,
        owner,
        operationId,
        envelope,
        guard,
      );
      await capability._verify();
      owner.requireRetirementTarget(target, binding);
      return capability;
    } catch (error, stackTrace) {
      await guard.close();
      Error.throwWithStackTrace(error, stackTrace);
    }
  }

  Future<PrivateFileNativeHandle> open(
    File file,
    FileMode mode,
    PrivateFileOperationOwner owner, {
    Future<void> Function(RandomAccessFile, Uint8List)? appendCiphertext,
  }) async {
    owner.requireAdmitted();
    final calls = _open == null
        ? PrivateFileNativeCalls(
            await file.open(mode: mode),
            appendCiphertext: appendCiphertext,
          )
        : await _open(file, mode);
    final native = PrivateFileNativeHandle._(calls, owner);
    try {
      native._removeRegistration = owner.registerNativeHandle(native.close);
      return native;
    } catch (error, stackTrace) {
      await native.close();
      Error.throwWithStackTrace(error, stackTrace);
    }
  }
}

/// Owns all submitted native work, including a cancelled stream's last read.
/// Close joins the queue, executes once, and keeps an uncertain outcome as debt
/// on the operation owner rather than permitting unlink or export release.
final class PrivateFileNativeHandle {
  PrivateFileNativeHandle._(this._calls, this._owner);
  static const chunkBytes = 256 * 1024;
  final PrivateFileNativeCalls _calls;
  final PrivateFileOperationOwner _owner;
  Future<void> _tail = Future.value();
  Future<void>? _closing;
  bool _closed = false;
  void Function()? _removeRegistration;

  Future<T> _run<T>(Future<T> Function() action) {
    _owner.requireAdmitted();
    return _owner.runOperation(() => _runNative(action));
  }

  Future<T> _runNative<T>(Future<T> Function() action) async {
    _owner.requireAdmitted();
    if (_closing != null || _closed) {
      throw const PrivateFileException(
        AppErrorCode.privateFileOwnerUnavailable,
      );
    }
    final previous = _tail;
    final done = Completer<void>();
    _tail = done.future;
    await previous;
    try {
      _owner.requireCurrent();
      return await action();
    } finally {
      done.complete();
    }
  }

  Future<void> write(Uint8List bytes) => _run(() => _calls.write(bytes));
  Future<void> flush() => _run(_calls.flush);
  Future<void> rewind() => _run(() => _calls.seek(0));

  /// Pulls one bounded event only after the prior event is consumed. The source
  /// owns no whole-object buffer; close waits any in-flight read to settle.
  Stream<List<int>> read() async* {
    while (true) {
      final bytes = await _run(() => _calls.read(chunkBytes));
      if (bytes.isEmpty) {
        return;
      }
      if (bytes.length > chunkBytes) {
        throw const PrivateFileException(AppErrorCode.privateFileReadTooLarge);
      }
      yield bytes;
    }
  }

  Future<void> close() => _closing ??= _close();

  Future<void> _close() async {
    await _tail;
    try {
      await _calls.close();
      _closed = true;
      _removeRegistration?.call();
      _removeRegistration = null;
    } catch (error, stackTrace) {
      final failure = error is PrivateFileNativeSettlementUnknown
          ? error
          : const PrivateFileNativeSettlementUnknown();
      _owner.retainSettlementFailure(failure, stackTrace);
      Error.throwWithStackTrace(failure, stackTrace);
    }
  }
}

/// One retained native slot lock. Its permanent inode is never unlinked or
/// replaced. Eight reusable slots keep physical ownership metadata bounded.
final class PrivateFileNativeLeaseLock {
  PrivateFileNativeLeaseLock._(this._handle, this._owner);
  final OwnedFileLock _handle;
  final PrivateFileOperationOwner _owner;
  void Function()? _removeRegistration;
  Future<void>? _closing;

  Future<void> close() => _closing ??= _close();
  Future<void> _close() async {
    try {
      await _handle.close();
      _removeRegistration?.call();
      _removeRegistration = null;
    } catch (error, stackTrace) {
      final failure = error is PrivateFileNativeSettlementUnknown
          ? error
          : const PrivateFileNativeSettlementUnknown();
      _owner.retainSettlementFailure(failure, stackTrace);
      Error.throwWithStackTrace(failure, stackTrace);
    }
  }
}

/// A capability minted by actual authenticated native work, never a path token.
/// The fixed operation is coalesced and single-use. Failures retain its original
/// owner/guard and actual future; no receipt, timer or caller boolean settles it.
final class PrivateFileOwnedUnlink {
  PrivateFileOwnedUnlink._(
    this._io,
    this._target,
    this._binding,
    this._proof,
    this._owner,
    this._operationId,
    this._envelope,
    this._guard,
  );
  final PrivateFileNativeIo _io;
  final File _target;
  final PrivateFileBinding _binding;
  final PrivateFileProof _proof;
  final PrivateFileOperationOwner _owner;
  final String _operationId;
  final PrivateFileEnvelope _envelope;
  final PrivateFileNativeLeaseLock _guard;
  Future<void>? _unlinking;

  /// Deny-only comparison. An authentic native capability cannot grant SQL
  /// authority: the manifest checks the same original tuple inside its TX.
  void requireBinding(
    PrivateFileOperationOwner owner,
    String operationId,
    PrivateFileBinding binding,
    PrivateFileProof proof,
  ) {
    _owner.requireRetirementTarget(_target, _binding);
    if (_guard._closing != null ||
        !identical(owner, _owner) ||
        operationId != _operationId ||
        binding.owner != _binding.owner ||
        binding.objectId != _binding.objectId ||
        binding.revision != _binding.revision ||
        binding.logicalLength != _binding.logicalLength ||
        proof.logicalSha256 != _proof.logicalSha256 ||
        proof.ciphertextSha256 != _proof.ciphertextSha256 ||
        proof.ciphertextLength != _proof.ciphertextLength) {
      throw const PrivateFileException(AppErrorCode.privateFileBindingInvalid);
    }
  }

  Future<bool> _verify() async {
    if (_guard._closing != null) {
      throw const PrivateFileException(
        AppErrorCode.privateFileOwnerUnavailable,
      );
    }
    _owner.requireRetirementTarget(_target, _binding);
    final type = await FileSystemEntity.type(_target.path, followLinks: false);
    _owner.requireRetirementTarget(_target, _binding);
    if (type == FileSystemEntityType.notFound) return false;
    if (type != FileSystemEntityType.file) {
      throw const PrivateFileException(AppErrorCode.privateFileManifestInvalid);
    }
    final handle = await _io.open(_target, FileMode.read, _owner);
    try {
      final actual = await _envelope.verify(
        binding: _binding,
        source: handle.read(),
      );
      _owner.requireRetirementTarget(_target, _binding);
      if (actual.logicalSha256 != _proof.logicalSha256 ||
          actual.ciphertextSha256 != _proof.ciphertextSha256 ||
          actual.ciphertextLength != _proof.ciphertextLength) {
        throw const PrivateFileException(
          AppErrorCode.privateFileAuthenticationFailed,
        );
      }
    } finally {
      await handle.close();
    }
    _owner.requireRetirementTarget(_target, _binding);
    return true;
  }

  /// Only the manifest dispatches this after its complete reference/lease CAS.
  /// This does not claim hostile-process no-follow protection; the canonical
  /// private root and cooperative descriptor ownership remain prerequisites.
  Future<void> unlink(PrivateFileUnlinkAdmission admission) {
    admission.requireCurrent(this);
    return _unlinking ??= _unlink(admission);
  }

  Future<void> _unlink(PrivateFileUnlinkAdmission admission) async {
    admission.requireCurrent(this);
    final exists = await _verify();
    admission.requireCurrent(this);
    _owner.requireRetirementTarget(_target, _binding);
    // A prior admitted unlink may have completed before its SQL transaction
    // committed. The same guard plus the manifest's exact reference/lease CAS
    // permits settlement of absence; any existing file still authenticates.
    if (exists) await _target.delete();
    admission.requireCurrent(this);
    _owner.requireRetirementTarget(_target, _binding);
    await _guard.close();
    admission.requireCurrent(this);
    _owner.requireRetirementTarget(_target, _binding);
  }

  /// Abandons an unused capability only by joining the real guard close. It
  /// cannot turn a failed/unknown unlink into a successful retirement.
  Future<void> close() async {
    if (_unlinking case final pending?) {
      await pending;
    } else {
      await _guard.close();
    }
  }
}
