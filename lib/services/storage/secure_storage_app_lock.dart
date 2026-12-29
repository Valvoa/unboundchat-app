// SPDX-License-Identifier: MIT
part of 'secure_storage_service.dart';

/// The app-lock PIN write may have crossed its durable commit point.
///
/// Callers must not call this a confirmed failure. Startup reconciliation uses
/// the secure journal to choose the old or new PIN before either is trusted.
final class AppLockPinSaveOutcomeUnknownException
    extends SecureStorageException {
  AppLockPinSaveOutcomeUnknownException({Object? cause})
    : super('App-lock PIN save outcome is unknown', cause: cause);
}

extension AppLockSecureStorageRecovery on SecureStorageService {
  Future<void> _reconcileAppLockPinVerifier() async {
    final encoded = await _readDeviceWide(
      SecureStorageService._appLockPinVerifierTransactionKey,
    );
    if (encoded == null) return;

    final encodedCommit = await _readDeviceWide(
      SecureStorageService._appLockPinVerifierCommitKey,
    );
    _AppLockPinVerifierCommit? commit;
    if (encodedCommit != null) {
      try {
        commit = _decodeAppLockPinVerifierCommit(encodedCommit);
      } catch (error, stackTrace) {
        // A partial commit marker proves nothing. Recovery therefore follows
        // the prepared journal and keeps the old PIN.
        AppLogger.instance.event(
          LogEvents.storageSecureStorageKeyCheckDegraded,
          fields: {'keyClass': LogValue.token('app_lock_pin')},
          error: error,
          stackTrace: stackTrace,
        );
      }
    }

    late final _AppLockPinVerifierTransaction transaction;
    try {
      transaction = _decodeAppLockPinVerifierTransaction(encoded);
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.storageSecureStorageKeyCheckDegraded,
        fields: {'keyClass': LogValue.token('app_lock_pin')},
        error: error,
        stackTrace: stackTrace,
      );
      if (commit == null) {
        // A partly written journal cannot prove a commit. Prefer the confirmed
        // rollback copy, or no PIN during first setup.
        await _restoreAppLockPinWithoutReadableTransaction();
      } else {
        await _installCommittedAppLockPin(commit.candidateDigest);
      }
      await _clearResolvedAppLockPinTransaction();
      return;
    }

    if (commit?.candidateDigest == transaction.candidateDigest) {
      await _installCommittedAppLockPin(transaction.candidateDigest);
    } else {
      await _restorePreparedAppLockPin(transaction.rollbackDigest);
    }

    await _clearResolvedAppLockPinTransaction();
  }

  Future<void> _installCommittedAppLockPin(String candidateDigest) async {
    final candidate =
        await _readMatchingAppLockPinVerifier(
          SecureStorageService._appLockPinVerifierCandidateKey,
          candidateDigest,
        ) ??
        await _readMatchingAppLockPinVerifier(
          SecureStorageService._appLockPinVerifierKey,
          candidateDigest,
        );
    if (candidate == null) {
      throw const FormatException('App-lock PIN candidate is invalid');
    }
    await _writeAndConfirmAppLockRecord(
      SecureStorageService._appLockPinVerifierKey,
      candidate,
    );
  }

  Future<void> _restorePreparedAppLockPin(String? rollbackDigest) async {
    if (rollbackDigest == null) {
      await _deleteAndConfirmAppLockRecord(
        SecureStorageService._appLockPinVerifierKey,
      );
      return;
    }
    final rollback =
        await _readMatchingAppLockPinVerifier(
          SecureStorageService._appLockPinVerifierRollbackKey,
          rollbackDigest,
        ) ??
        await _readMatchingAppLockPinVerifier(
          SecureStorageService._appLockPinVerifierKey,
          rollbackDigest,
        );
    if (rollback == null) {
      throw const FormatException('App-lock PIN rollback is invalid');
    }
    await _writeAndConfirmAppLockRecord(
      SecureStorageService._appLockPinVerifierKey,
      rollback,
    );
  }

  Future<String?> _readMatchingAppLockPinVerifier(
    String key,
    String digest,
  ) async {
    final encoded = await _readDeviceWide(key);
    if (encoded == null || _appLockRecordDigest(encoded) != digest) {
      return null;
    }
    _decodeAppLockPinVerifier(encoded);
    return encoded;
  }

  Future<void> _restoreAppLockPinWithoutReadableTransaction() async {
    final rollback = await _readDeviceWide(
      SecureStorageService._appLockPinVerifierRollbackKey,
    );
    if (rollback == null) {
      await _deleteAndConfirmAppLockRecord(
        SecureStorageService._appLockPinVerifierKey,
      );
      return;
    }
    _decodeAppLockPinVerifier(rollback);
    await _writeAndConfirmAppLockRecord(
      SecureStorageService._appLockPinVerifierKey,
      rollback,
    );
  }

  Future<void> _writeAndConfirmAppLockRecord(String key, String value) async {
    await _writeDeviceWide(key, value);
    if (await _readDeviceWide(key) != value) {
      throw StateError('App-lock secure record write was not durable');
    }
  }

  Future<void> _deleteAndConfirmAppLockRecord(String key) async {
    await _deleteDeviceWide(key);
    if (await _readDeviceWide(key) != null) {
      throw StateError('App-lock secure record deletion was not durable');
    }
  }

  String _encodeAppLockPinVerifierTransaction({
    required String candidate,
    required String? rollback,
  }) {
    return jsonEncode({
      'version': SecureStorageService._appLockPinVerifierTransactionVersion,
      'phase': 'prepared',
      'candidate_digest': _appLockRecordDigest(candidate),
      'rollback_digest': rollback == null
          ? null
          : _appLockRecordDigest(rollback),
    });
  }

  _AppLockPinVerifierTransaction _decodeAppLockPinVerifierTransaction(
    String encoded,
  ) {
    final map = jsonDecode(encoded) as Map<String, dynamic>;
    final candidateDigest = map['candidate_digest'] as String?;
    final rollbackDigest = map['rollback_digest'] as String?;
    final digestPattern = RegExp(r'^[a-f0-9]{64}$');
    if (map['version'] !=
            SecureStorageService._appLockPinVerifierTransactionVersion ||
        map['phase'] != 'prepared' ||
        candidateDigest == null ||
        !digestPattern.hasMatch(candidateDigest) ||
        (rollbackDigest != null && !digestPattern.hasMatch(rollbackDigest))) {
      throw const FormatException('App-lock PIN transaction is invalid');
    }
    return _AppLockPinVerifierTransaction(
      candidateDigest: candidateDigest,
      rollbackDigest: rollbackDigest,
    );
  }

  String _encodeAppLockPinVerifierCommit(String candidate) {
    return jsonEncode({
      'version': SecureStorageService._appLockPinVerifierTransactionVersion,
      'phase': 'committed',
      'candidate_digest': _appLockRecordDigest(candidate),
    });
  }

  _AppLockPinVerifierCommit _decodeAppLockPinVerifierCommit(String encoded) {
    final map = jsonDecode(encoded) as Map<String, dynamic>;
    final candidateDigest = map['candidate_digest'] as String?;
    if (map['version'] !=
            SecureStorageService._appLockPinVerifierTransactionVersion ||
        map['phase'] != 'committed' ||
        candidateDigest == null ||
        !RegExp(r'^[a-f0-9]{64}$').hasMatch(candidateDigest)) {
      throw const FormatException('App-lock PIN commit is invalid');
    }
    return _AppLockPinVerifierCommit(candidateDigest);
  }

  String _appLockRecordDigest(String value) {
    return crypto.sha256.convert(utf8.encode(value)).toString();
  }

  Future<void> _clearResolvedAppLockPinTransaction() async {
    // Remove the old verifier before removing the proof of commit. A crash in
    // cleanup can retry the same new-PIN decision, but can never revive old.
    await _deleteAndConfirmAppLockRecord(
      SecureStorageService._appLockPinVerifierRollbackKey,
    );
    await _deleteAndConfirmAppLockRecord(
      SecureStorageService._appLockPinVerifierTransactionKey,
    );
    await _deleteAndConfirmAppLockRecord(
      SecureStorageService._appLockPinVerifierCommitKey,
    );
    await _deleteAndConfirmAppLockRecord(
      SecureStorageService._appLockPinVerifierCandidateKey,
    );
  }

  Future<void> _tryClearResolvedAppLockPinTransaction() async {
    try {
      await _clearResolvedAppLockPinTransaction();
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.storageSecureStorageKeyCheckDegraded,
        fields: {'keyClass': LogValue.token('app_lock_pin')},
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  _AppLockPinVerifier _decodeAppLockPinVerifier(String encoded) {
    final map = jsonDecode(encoded) as Map<String, dynamic>;
    final profile =
        _supportedArgon2idProfiles[(map['kdf_version'] as int?) ?? 1];
    final pinLength = map['pin_length'] as int;
    final salt = base64Decode(map['salt'] as String);
    final hash = base64Decode(map['hash'] as String);
    if (map['version'] != SecureStorageService._appLockPinVerifierVersion ||
        map['kdf'] != 'ARGON2ID' ||
        profile == null ||
        map['memory_kib'] != profile.memoryKiB ||
        map['iterations'] != profile.iterations ||
        map['parallelism'] != profile.parallelism ||
        map['key_length'] != profile.keyLengthBytes ||
        pinLength < 4 ||
        pinLength > 6 ||
        salt.length != SecureStorageService._appLockPinSaltLength ||
        hash.length != SecureStorageService._appLockPinHashLength) {
      throw const FormatException('App-lock PIN verifier is invalid');
    }
    return _AppLockPinVerifier(
      salt: Uint8List.fromList(salt),
      hash: Uint8List.fromList(hash),
      argon2idParameters: profile,
      pinLength: pinLength,
    );
  }
}

final class _AppLockPinVerifier {
  const _AppLockPinVerifier({
    required this.salt,
    required this.hash,
    required this.argon2idParameters,
    required this.pinLength,
  });

  final Uint8List salt;
  final Uint8List hash;
  final crypto_isolate.Argon2idParameters argon2idParameters;
  final int pinLength;
}

final class _AppLockPinVerifierTransaction {
  const _AppLockPinVerifierTransaction({
    required this.candidateDigest,
    required this.rollbackDigest,
  });

  final String candidateDigest;
  final String? rollbackDigest;
}

final class _AppLockPinVerifierCommit {
  const _AppLockPinVerifierCommit(this.candidateDigest);

  final String candidateDigest;
}
