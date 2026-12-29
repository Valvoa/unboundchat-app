// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_encryption.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/services/backup/backup_models.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';

void main() {
  test('DatabaseRestoreException maps its recovery discriminator safely', () {
    const mappings = <DatabaseRestoreRecoveryState, String>{
      DatabaseRestoreRecoveryState.previousDatabaseAvailable:
          AppErrorCode.databaseRestorePreviousDatabaseAvailable,
      DatabaseRestoreRecoveryState.recoveryBlocked:
          AppErrorCode.databaseRestoreRecoveryUnavailable,
      DatabaseRestoreRecoveryState.recoveryOutcomeUnknown:
          AppErrorCode.databaseRestoreRecoveryOutcomeUnknown,
    };

    for (final entry in mappings.entries) {
      final error = DatabaseRestoreException(
        'private database path and recovery detail',
        recoveryState: entry.key,
      );

      expect(error, isA<LoggableError>());
      expect(error.errorCode, entry.value);
      expect(error.fields.keys, {'recoveryState', 'canResumePreviousDatabase'});
      expect(error.fields['recoveryState']!.encoded, _enumToken(entry.key));
      expect(
        error.fields['canResumePreviousDatabase']!.encoded,
        '${entry.key == DatabaseRestoreRecoveryState.previousDatabaseAvailable}',
      );
      expect(
        error.canResumePreviousDatabase,
        entry.key == DatabaseRestoreRecoveryState.previousDatabaseAvailable,
      );
      expect(
        error.fields.values.map((value) => value.encoded),
        isNot(contains('private database path and recovery detail')),
      );
    }
    expect(mappings.values.toSet(), hasLength(mappings.length));
  });

  test('database key reasons are stable, exhaustive, and safe to log', () {
    const reasons = {
      DatabaseEncryptionReason.missingKey: 'missing_key',
      DatabaseEncryptionReason.malformedKey: 'malformed_key',
      DatabaseEncryptionReason.keyStoreUnreadable: 'key_store_unreadable',
      DatabaseEncryptionReason.keyNotDurable: 'key_not_durable',
      DatabaseEncryptionReason.decryptFailed: 'decrypt_failed',
      DatabaseEncryptionReason.migrationIncomplete: 'migration_incomplete',
      DatabaseEncryptionReason.cipherUnavailable: 'cipher_unavailable',
      DatabaseEncryptionReason.keyWriteFailed: 'key_write_failed',
      DatabaseEncryptionReason.keyDeleteFailed: 'key_delete_failed',
      DatabaseEncryptionReason.validationFailed: 'validation_failed',
      DatabaseEncryptionReason.exportCleanupFailed: 'export_cleanup_failed',
      DatabaseEncryptionReason.plaintextRejected: 'plaintext_rejected',
      DatabaseEncryptionReason.operationFailed: 'operation_failed',
    };
    expect(reasons.keys, unorderedEquals(DatabaseEncryptionReason.values));
    for (final entry in reasons.entries) {
      final error = DatabaseEncryptionException(
        'private database key and filesystem detail',
        reason: entry.key,
      );
      expect(error.errorCode, 'database_encryption_failed');
      expect(error.fields.keys, {'reason'});
      expect(error.fields['reason']!.encoded, entry.value);
    }
    expect(
      const DatabaseEncryptionException('private').reason,
      DatabaseEncryptionReason.operationFailed,
    );
  });

  test('message-only data-safety exceptions stay stable and fieldless', () {
    final errors = <(LoggableError, String)>[
      (
        const LocalDataWorkAdmissionException(),
        AppErrorCode.localDataWorkAdmissionBlocked,
      ),
      (
        SecureStorageException(
          'private secret and storage detail',
          cause: Exception('private credential'),
        ),
        AppErrorCode.secureStorageFailureUnclassified,
      ),
      (
        BackupEncryptionConfigurationReadException(
          cause: Exception('private backup key'),
        ),
        AppErrorCode.backupEncryptionConfigurationReadFailed,
      ),
    ];

    for (final (error, expectedCode) in errors) {
      expect(error, isA<Exception>());
      expect(error.errorCode, expectedCode);
      expect(error.fields, isEmpty);
    }
    expect(errors.map((entry) => entry.$2).toSet(), hasLength(errors.length));
  });

  test('BackupException maps every enum value exhaustively', () {
    const mappings = <BackupErrorType, String>{
      BackupErrorType.encryptionFailed: AppErrorCode.backupEncryptionFailed,
      BackupErrorType.decryptionFailed: AppErrorCode.backupDecryptionFailed,
      BackupErrorType.invalidSecurityKey: AppErrorCode.backupInvalidSecurityKey,
      BackupErrorType.corruptedBackup: AppErrorCode.backupCorrupted,
      BackupErrorType.sizeLimitExceeded: AppErrorCode.backupSizeLimitExceeded,
      BackupErrorType.incompatibleVersion:
          AppErrorCode.backupIncompatibleVersion,
      BackupErrorType.checksumMismatch: AppErrorCode.backupChecksumMismatch,
      BackupErrorType.cloudAuthFailed:
          AppErrorCode.backupCloudAuthenticationFailed,
      BackupErrorType.cloudAuthOutcomeUnknown:
          AppErrorCode.backupCloudAuthenticationOutcomeUnknown,
      BackupErrorType.cloudUploadFailed: AppErrorCode.backupCloudUploadFailed,
      BackupErrorType.cloudUploadOutcomeUnknown:
          AppErrorCode.backupCloudUploadOutcomeUnknown,
      BackupErrorType.cloudDownloadFailed:
          AppErrorCode.backupCloudDownloadFailed,
      BackupErrorType.cloudDownloadOutcomeUnknown:
          AppErrorCode.backupCloudDownloadOutcomeUnknown,
      BackupErrorType.remoteDeleteFailed: AppErrorCode.backupRemoteDeleteFailed,
      BackupErrorType.remoteDeleteOutcomeUnknown:
          AppErrorCode.backupRemoteDeleteOutcomeUnknown,
      BackupErrorType.remoteListFailed: AppErrorCode.backupRemoteListFailed,
      BackupErrorType.remoteListOutcomeUnknown:
          AppErrorCode.backupRemoteListOutcomeUnknown,
      BackupErrorType.insufficientStorage:
          AppErrorCode.backupInsufficientStorage,
      BackupErrorType.storageQuotaOutcomeUnknown:
          AppErrorCode.backupStorageQuotaOutcomeUnknown,
      BackupErrorType.fileAccessDenied: AppErrorCode.backupFileAccessDenied,
      BackupErrorType.databaseError: AppErrorCode.backupDatabaseError,
      BackupErrorType.cancelled: AppErrorCode.backupCancelled,
      BackupErrorType.unknown: AppErrorCode.backupFailureUnclassified,
    };

    expect(mappings.keys.toSet(), BackupErrorType.values.toSet());
    expect(mappings.values.toSet(), hasLength(mappings.length));
    for (final entry in mappings.entries) {
      final error = BackupException(
        'private backup path, key, and user content',
        entry.key,
        Exception('private provider response'),
      );

      expect(error, isA<LoggableError>());
      expect(error.errorCode, entry.value, reason: entry.key.name);
      expect(error.fields.keys, {'backupErrorType'});
      expect(error.fields['backupErrorType']!.encoded, _enumToken(entry.key));
      expect(
        error.fields.values.map((value) => value.encoded),
        isNot(contains('private backup path, key, and user content')),
      );
      expect(
        error.fields.values.map((value) => value.encoded),
        isNot(contains('private provider response')),
      );
    }
  });
}

String _enumToken(Enum value) {
  return value.name
      .replaceAllMapped(
        RegExp(r'([a-z0-9])([A-Z])'),
        (match) => '${match.group(1)}_${match.group(2)}',
      )
      .toLowerCase();
}
