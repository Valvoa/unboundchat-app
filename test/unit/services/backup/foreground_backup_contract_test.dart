// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/backup/backup_models.dart';
import 'package:unboundchat/services/backup/backup_scheduler.dart';
import 'package:unboundchat/services/backup/backup_service.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';
import 'package:unboundchat/services/sync/crypto_isolate.dart' as crypto;

class _Service extends Mock implements BackupService {}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('mobile compatibility not-due removes its pending marker', () async {
    const identity = LocalDataIdentity.guest();
    SharedPreferences.setMockInitialValues({
      'pending_scheduled_backup': 'old-marker',
    });
    final scheduler = MobileBackupScheduler(identity: identity);
    expect(
      await scheduler.checkAndExecutePendingBackup(
        backupService: _Service(),
        keyMaterial: const BackupEncryptionKeyMaterial(
          passphraseKdfSalt: 'salt',
          passphraseWrappingKey: 'passphrase-key',
          deviceWrappingKey: 'device-key',
          passphraseKdf: BackupPassphraseKdf.argon2id,
          argon2idParameters: crypto.argon2idV1Parameters,
          argon2idProfileVersion: 1,
        ),
      ),
      isFalse,
    );
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString('pending_scheduled_backup'), isNull);
    expect(prefs.getString('last_backup_timestamp'), isNull);
  });

  test('unknown result never becomes a confirmed failure', () {
    final result = BackupResult.failure(
      'rejected and unknown',
      BackupErrorType.cloudUploadFailed,
      perProviderFailures: const [
        (
          provider: CloudProviderType.s3,
          errorType: BackupErrorType.cloudUploadOutcomeUnknown,
          message: 'S3: unknown',
        ),
      ],
    );
    expect(result.success, isFalse);
    expect(result.hasUnknownUploadOutcome, isTrue);
  });
}
