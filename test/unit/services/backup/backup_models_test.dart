// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/backup/backup_models.dart';

void main() {
  group('ScheduledBackupSettings', () {
    test('factory Drive suggestion is selectable only while connected', () {
      const defaults = ScheduledBackupSettings();
      expect(defaults.effectiveFor({BackupTarget.local}).targets, {
        BackupTarget.local,
      });
      expect(
        defaults.effectiveFor({
          BackupTarget.local,
          BackupTarget.googleDrive,
        }).targets,
        {BackupTarget.local, BackupTarget.googleDrive},
      );
      final restored = ScheduledBackupSettings.fromJson(defaults.toJson());
      expect(restored.effectiveFor({BackupTarget.local}).targets, {
        BackupTarget.local,
      });
    });

    test(
      'legacy Drive requires selectability; explicit choices remain mandatory',
      () {
        final legacy = ScheduledBackupSettings.fromJson({
          'targets': ['local', 'googleDrive'],
        });
        expect(
          legacy.effectiveFor({
            BackupTarget.local,
            BackupTarget.googleDrive,
          }).backupToGoogleDrive,
          isTrue,
        );
        expect(legacy.targets, {BackupTarget.local, BackupTarget.googleDrive});
        const explicit = ScheduledBackupSettings(
          targets: {
            BackupTarget.local,
            BackupTarget.googleDrive,
            BackupTarget.s3,
          },
        );
        expect(
          legacy.effectiveFor({BackupTarget.local}).backupToGoogleDrive,
          isFalse,
        );
        expect(
          explicit.effectiveFor({BackupTarget.local}).targets,
          explicit.targets,
        );
        final restored = ScheduledBackupSettings.fromJson(explicit.toJson());
        expect(
          restored.effectiveFor({BackupTarget.local}).targets,
          explicit.targets,
        );
      },
    );

    test('maps legacy cloud target to Google Drive', () {
      final settings = ScheduledBackupSettings.fromJson({
        'enabled': true,
        'targets': ['local', 'cloud'],
      });

      expect(settings.backupToLocal, isTrue);
      expect(settings.backupToGoogleDrive, isTrue);
      expect(settings.backupToS3, isFalse);
      expect(settings.backupToNetworkShare, isFalse);
      expect(settings.targets, contains(BackupTarget.googleDrive));
    });

    test('round-trips S3 and network share targets', () {
      const settings = ScheduledBackupSettings(
        enabled: true,
        targets: {BackupTarget.s3, BackupTarget.networkShare},
      );

      final decoded = ScheduledBackupSettings.fromJson(settings.toJson());

      expect(decoded.backupToLocal, isFalse);
      expect(decoded.backupToGoogleDrive, isFalse);
      expect(decoded.backupToS3, isTrue);
      expect(decoded.backupToNetworkShare, isTrue);
      expect(decoded.backupToRemote, isTrue);
    });
  });

  test('CloudBackupInfo carries provider type', () {
    final backup = CloudBackupInfo(
      id: 'folder/backup.unboundbackup',
      fileName: 'backup.unboundbackup',
      createdAt: DateTime(2026, 5, 30),
      fileSize: 128,
      providerType: CloudProviderType.s3,
    );

    expect(backup.providerType, CloudProviderType.s3);
  });

  group('BackupResult confirmed bookkeeping', () {
    test('adopted remote target does not imply a local backup', () {
      final contentCreatedAt = DateTime.utc(2026, 7, 30, 18, 24);
      final result = BackupResult.success(
        remoteFileIds: const {CloudProviderType.s3: 'adopted-id'},
        backupContentCreatedAt: contentCreatedAt,
      );

      expect(result.backupContentCreatedAt, contentCreatedAt);
      expect(result.confirmedTargets, {BackupTarget.s3});
      expect(result.confirmedTargets, isNot(contains(BackupTarget.local)));
    });

    test('fresh backup derives every real target from result evidence', () {
      final result = BackupResult.success(
        filePath: '/backups/fresh.unboundbackup',
        remoteFileIds: const {
          CloudProviderType.googleDrive: 'uploaded-id',
          CloudProviderType.networkShare: 'share-id',
        },
      );

      expect(result.backupContentCreatedAt, isNull);
      expect(result.confirmedTargets, {
        BackupTarget.local,
        BackupTarget.googleDrive,
        BackupTarget.networkShare,
      });
    });
  });

  group('S3BackupConfig', () {
    test('builds Cloudflare R2 preset from account id', () {
      final config = S3BackupConfig.cloudflareR2(
        accountId: ' abc123 ',
        bucket: 'backups',
        displayName: 'My R2',
        prefix: 'UnboundChat\\Windows',
      );

      expect(config.providerPreset, S3BackupPreset.cloudflareR2);
      expect(config.endpoint, 'https://abc123.r2.cloudflarestorage.com');
      expect(config.region, 'auto');
      expect(config.bucket, 'backups');
      expect(config.pathStyle, isTrue);
      expect(config.effectiveDisplayName, 'My R2');

      final decoded = S3BackupConfig.fromJson(config.toJson());

      expect(decoded.providerPreset, S3BackupPreset.cloudflareR2);
      expect(decoded.endpoint, 'https://abc123.r2.cloudflarestorage.com');
      expect(decoded.region, 'auto');
      expect(decoded.normalizedPrefix, 'UnboundChat/Windows');
      expect(decoded.displayName, 'My R2');
    });

    test('builds Amazon S3 preset with virtual-host-compatible defaults', () {
      final config = S3BackupConfig.amazonS3(
        region: ' us-east-1 ',
        bucket: 'chat-backups',
      );

      expect(config.providerPreset, S3BackupPreset.amazonS3);
      expect(config.endpoint, 'https://s3.us-east-1.amazonaws.com');
      expect(config.region, 'us-east-1');
      expect(config.pathStyle, isFalse);
    });

    test('infers Backblaze B2 region from S3 endpoint', () {
      final config = S3BackupConfig.backblazeB2(
        endpoint: 'https://s3.us-west-004.backblazeb2.com',
        bucket: 'chat-backups',
      );

      expect(config.providerPreset, S3BackupPreset.backblazeB2);
      expect(config.region, 'us-west-004');
      expect(
        inferBackblazeB2Region('s3.eu-central-003.backblazeb2.com'),
        'eu-central-003',
      );
      expect(inferBackblazeB2Region('https://example.com'), isEmpty);
    });

    test('keeps legacy S3 config usable when new fields are missing', () {
      final config = S3BackupConfig.fromJson({
        'endpoint': 'https://s3.example.com',
        'region': 'auto',
        'bucket': 'backups',
      });

      expect(config.providerPreset, S3BackupPreset.other);
      expect(config.displayName, isNull);
      expect(config.effectiveDisplayName, 'backups');
      expect(config.prefix, 'UnboundChat Backups');
      expect(config.pathStyle, isTrue);
    });
  });

  group('NetworkShareBackupConfig', () {
    test('parses UNC network share addresses', () {
      final parts = parseNetworkShareAddress(r'\\server\share\folder\child');

      expect(parts, isNotNull);
      expect(parts!.host, 'server');
      expect(parts.share, 'share');
      expect(parts.normalizedRemotePath, 'folder/child');
    });

    test('parses smb URLs', () {
      final parts = parseNetworkShareAddress('smb://nas.local/backups/pc one');

      expect(parts, isNotNull);
      expect(parts!.host, 'nas.local');
      expect(parts.share, 'backups');
      expect(parts.normalizedRemotePath, 'pc one');
    });

    test('SMB URL segments are decoded exactly once', () {
      for (final (encoded, decoded) in [
        ('100%25', '100%'),
        ('literal%252Fname', 'literal%2Fname'),
        ('caf%C3%A9%20one', 'café one'),
      ]) {
        final parts = parseNetworkShareAddress('smb://nas/backups/$encoded');
        expect(parts, isNotNull);
        expect(parts!.share, 'backups');
        expect(parts.remotePath, decoded);
      }
    });

    test('malformed SMB encoding is a logged validation failure', () {
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      for (final path in ['%FF', '%C3%28', '%', '%2G']) {
        expect(parseNetworkShareAddress('smb://nas/backups/$path'), isNull);
      }
      expect(lines.join('\n'), contains('backup.network_share_config.failed'));
      expect(lines.join('\n'), contains('operation_invalid_format'));
      expect(lines.join('\n'), isNot(contains('smb://nas')));
    });

    test('round-trips display name while legacy configs keep defaults', () {
      const config = NetworkShareBackupConfig(
        displayName: 'NAS backups',
        host: 'nas.local',
        share: 'backups',
        remotePath: r'UnboundChat\Desktop',
      );

      final decoded = NetworkShareBackupConfig.fromJson(config.toJson());

      expect(decoded.displayName, 'NAS backups');
      expect(decoded.effectiveDisplayName, 'NAS backups');
      expect(decoded.normalizedRemotePath, 'UnboundChat/Desktop');

      final legacy = NetworkShareBackupConfig.fromJson({
        'host': 'nas.local',
        'share': 'backups',
      });

      expect(legacy.displayName, isNull);
      expect(legacy.effectiveDisplayName, r'\\nas.local\backups');
      expect(legacy.remotePath, 'UnboundChat Backups');
    });
  });
}
