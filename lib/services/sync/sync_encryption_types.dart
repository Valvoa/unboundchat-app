// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show immutable;

import '../../core/errors/exceptions.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import 'crypto_isolate.dart' as crypto_isolate;

/// Encrypted data structure for sync operations
class EncryptedSyncData {
  /// Base64 encoded encrypted content
  final String encryptedContent;

  /// Base64 encoded nonce (12 bytes)
  final String nonce;

  EncryptedSyncData({required this.encryptedContent, required this.nonce});

  Map<String, dynamic> toJson() => {
    'encrypted_data': encryptedContent,
    'nonce': nonce,
  };

  factory EncryptedSyncData.fromJson(Map<String, dynamic> json) {
    return EncryptedSyncData(
      encryptedContent: json['encrypted_data'] as String,
      nonce: json['nonce'] as String,
    );
  }
}

/// Authenticated identity of one encrypted sync value.
///
/// The encoding is part of the v3 wire contract. Keep the keys, order, and
/// format version stable: changing any field must invalidate the GCM tag.
@immutable
class SyncCiphertextContext {
  SyncCiphertextContext({
    required this.ownerUserId,
    required this.recordType,
    required this.recordId,
    required this.revision,
  }) {
    if (ownerUserId.trim().isEmpty) {
      throw ArgumentError.value(
        ownerUserId,
        'ownerUserId',
        'must not be empty',
      );
    }
    if (recordType.trim().isEmpty) {
      throw ArgumentError.value(recordType, 'recordType', 'must not be empty');
    }
    if (recordId.trim().isEmpty) {
      throw ArgumentError.value(recordId, 'recordId', 'must not be empty');
    }
    if (revision < 0) {
      throw ArgumentError.value(revision, 'revision', 'must be nonnegative');
    }
  }

  final String ownerUserId;
  final String recordType;
  final String recordId;
  final int revision;

  Uint8List get canonicalBytes => Uint8List.fromList(
    utf8.encode(
      jsonEncode({
        'format': 'unboundchat.sync-ciphertext-context',
        'version': 1,
        'owner_user_id': ownerUserId,
        'record_type': recordType,
        'record_id': recordId,
        'revision': revision,
      }),
    ),
  );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is SyncCiphertextContext &&
          ownerUserId == other.ownerUserId &&
          recordType == other.recordType &&
          recordId == other.recordId &&
          revision == other.revision;

  @override
  int get hashCode => Object.hash(ownerUserId, recordType, recordId, revision);
}

/// Exception thrown when sync encryption/decryption fails
class SyncEncryptionException with LoggableError implements Exception {
  final String message;
  final Object? cause;

  const SyncEncryptionException(this.message, [this.cause]);

  @override
  String get errorCode => AppErrorCode.syncEncryptionFailureUnclassified;

  @override
  String toString() => 'SyncEncryptionException: $message';
}

/// Typed result of attempting to restore locally persisted sync key material.
enum SyncKeyRestoreOutcome {
  alreadyLoaded,
  restored,
  materialAbsent,
  materialUnusable,
  disposed,
  failed;

  /// Whether callers can immediately use the in-memory encryption key.
  bool get hasUsableKey =>
      this == SyncKeyRestoreOutcome.alreadyLoaded ||
      this == SyncKeyRestoreOutcome.restored;
}

/// Local secure-storage key record validation, shared with its writer.
abstract final class SyncKeyMaterialCodec {
  static const dualKeyVersion = 2;
  static const currentOnlyVersion = 3;
  static const prehashIterations = 100000;
  static const saltLength = 32;
  static const legacySaltLength = 16;
  static const keyLength = 32;

  static ({Uint8List current, Uint8List? legacy, Uint8List salt})? decode(
    String encoded, {
    required Map<int, crypto_isolate.Argon2idParameters> supportedProfiles,
  }) {
    try {
      final map = jsonDecode(encoded) as Map<String, dynamic>;
      final current = Uint8List.fromList(
        base64Decode(map['current_key'] as String),
      );
      final salt = Uint8List.fromList(base64Decode(map['salt'] as String));
      final profile = supportedProfiles[(map['kdf_version'] as int?) ?? 1];
      final commonFieldsValid =
          map['kdf'] == 'ARGON2ID' &&
          profile != null &&
          map['memory_kib'] == profile.memoryKiB &&
          map['iterations'] == profile.iterations &&
          map['parallelism'] == profile.parallelism &&
          map['key_length'] == profile.keyLengthBytes &&
          current.length == keyLength &&
          (salt.length == legacySaltLength || salt.length == saltLength);
      if (!commonFieldsValid) return null;

      if (map['version'] == currentOnlyVersion) {
        return (current: current, legacy: null, salt: salt);
      }
      if (map['version'] != dualKeyVersion ||
          map['prehash'] != 'PBKDF2-SHA256' ||
          map['prehash_iterations'] != prehashIterations) {
        return null;
      }
      final legacy = Uint8List.fromList(
        base64Decode(map['legacy_key'] as String),
      );
      if (legacy.length != keyLength) return null;
      return (current: current, legacy: legacy, salt: salt);
    } catch (error) {
      AppLogger.instance.event(
        LogEvents.syncEncryptionKeyDegraded,
        fields: {
          'step': LogValue.token('restore_decode'),
          ...failureReasonFields(
            error,
            fallbackCode: AppErrorCode.syncEncryptionFailureUnclassified,
          ),
        },
      );
      return null;
    }
  }
}
