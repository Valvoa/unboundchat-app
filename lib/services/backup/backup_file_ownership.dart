// SPDX-License-Identifier: MIT
part of 'backup_file_service.dart';

String _accountOwnershipMarker(
  String installation,
  LocalDataIdentity identity,
) {
  final account = identity.namespace ?? 'guest';
  final digest = crypto.sha256.convert(
    utf8.encode(
      'unboundchat-backup-retention-v2\u0000$installation\u0000$account',
    ),
  );
  return 'v2_$digest';
}

bool _isOwnedBackupFileName(String fileName, String marker) {
  if (!RegExp(r'^v2_[0-9a-f]{64}$').hasMatch(marker)) return false;
  return RegExp(
    '^unboundchat_backup_${RegExp.escape(marker)}_'
    r'\d{8}_\d{6}(?:_[0-9a-f]{8})?\.unboundbackup$',
  ).hasMatch(fileName);
}

Future<List<CloudBackupInfo>> _ownedCloudBackups(
  Iterable<CloudBackupInfo> backups, {
  required LocalDataIdentity identity,
}) async {
  final marker = await BackupFileService.getOrCreateOwnershipMarker(
    identity: identity,
  );
  final owned = backups
      .where((backup) => _isOwnedBackupFileName(backup.fileName, marker))
      .toList(growable: false);
  AppLogger.instance.event(
    LogEvents.backupRetentionOk,
    fields: {
      'operation': LogValue.token('ownership_filter'),
      'mode': LogValue.token('installation_account_v2'),
      'count': LogValue.count(backups.length),
      'ownedCount': LogValue.count(owned.length),
      'protectedCount': LogValue.count(backups.length - owned.length),
    },
  );
  final retention = await BackupRetention.read(identity);
  if (retention == null) return [];
  return retention.rank(
    owned,
    (b) => b.fileName,
    (b) => b.creationTimeKnown ? b.createdAt : null,
  );
}
