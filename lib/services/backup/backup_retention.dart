// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../../core/database/database.dart';
import '../../core/local_data/local_data_identity.dart';
import '../../core/local_data/local_data_set_aside.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';

/// Retention authority for one cleanup. The immutable set-aside receipts
/// survive both settings loss and restores. Only manual deletion removes old copies.
final class BackupRetention {
  BackupRetention._(this._identity, this._cutoff);

  final LocalDataIdentity _identity;
  final DateTime? _cutoff;
  final DateTime _now = DateTime.now();

  // The app writes local wall time without an offset. Compare its fields
  // on a UTC scale and allow a full day for timezone and clock differences.
  static final _datedName = RegExp(
    r'^unboundchat_backup_(?:v2_[0-9a-f]{64}_|[0-9a-f]{32}_)?'
    r'(\d{8})_(\d{6})(?:_[0-9a-f]{8})?\.unboundbackup$',
  );

  DateTime? _date(String name, DateTime? storage) {
    if (storage == null || storage.isAfter(_now)) return null;
    final match = _datedName.firstMatch(name);
    if (match == null) {
      return name.startsWith('unboundchat_backup_') ? null : storage;
    }
    final stamp = '${match[1]}T${match[2]}';
    final named = DateTime.tryParse('${stamp}Z');
    // DateTime.parse normalizes impossible dates such as February 31.
    if (named == null ||
        named.toIso8601String().replaceAll(RegExp('[-:]'), '') !=
            '$stamp.000Z') {
      return null;
    }
    return named.isBefore(storage) ? named : storage;
  }

  List<T> rank<T>(
    List<T> backups,
    String Function(T) name,
    DateTime? Function(T) stored,
  ) {
    final cutoff = _cutoff;
    if (cutoff == null) return backups;
    final limit = cutoff.add(const Duration(hours: 24));
    final dated = <({T backup, DateTime date})>[];
    for (final backup in backups) {
      final date = _date(name(backup), stored(backup));
      if (date != null && date.isAfter(limit)) {
        dated.add((backup: backup, date: date));
      }
    }
    dated.sort((a, b) => b.date.compareTo(a.date));
    return [for (final entry in dated) entry.backup];
  }

  // The job's provider adapters can also be called independently. Share one
  // decision across all targets in a job, without caching across jobs.
  static Future<void> run(
    LocalDataIdentity identity,
    Future<void> Function() cleanup,
  ) async {
    final policy = await read(identity);
    if (policy == null) return;
    await runZoned(cleanup, zoneValues: {BackupRetention: policy});
  }

  static Future<BackupRetention?> read(LocalDataIdentity identity) async {
    final current = Zone.current[BackupRetention] as BackupRetention?;
    if (current != null && current._identity == identity) return current;
    try {
      return BackupRetention._(identity, await _generations(identity));
    } catch (error) {
      AppLogger.instance.event(
        LogEvents.backupRetentionDegraded,
        fields: {
          'operation': LogValue.token('set_aside_cutoff'),
          'errorRuntimeType': LogValue.errorType(error),
        },
      );
      return null;
    }
  }

  static Future<DateTime?> _generations(LocalDataIdentity identity) async {
    final db = await AppDatabase.getDatabaseFile(identity: identity);
    final root = Directory(p.join(db.parent.path, 'set-aside'));
    DateTime? newest;
    // Listing distinguishes a missing folder from a failed lookup. Never
    // follow a replacement link when reading a generation.
    final present = await db.parent.list(followLinks: false).any((entry) {
      if (entry.path != root.path) return false;
      if (entry is! Directory) {
        throw const FormatException('Unexpected generation root');
      }
      return true;
    });
    if (!present) return null;
    final name = p.basename(db.path);
    final artifacts = LocalDataSetAside.artifactNames(name);
    final databaseSuffixes = LocalDataSetAside.artifactNames('.sqlite');
    await for (final entry in root.list(followLinks: false)) {
      if (entry is Link) {
        throw const FormatException('Unexpected generation link');
      }
      if (entry is! Directory) continue;
      // All partitions share the parent. A moved database identifies a
      // foreign generation even when its receipt has become unreadable.
      final files = await entry.list(followLinks: false).toList();
      final names = files.map((file) => p.basename(file.path)).toSet();
      final hasArtifact = names.any(artifacts.contains);
      if (!names.contains('receipt.json')) {
        // An interrupted plan or an erased account can leave an empty folder.
        if (!hasArtifact) continue;
        throw const FormatException('Missing generation receipt');
      }
      if (!hasArtifact &&
          files.whereType<File>().any(
            (file) => databaseSuffixes.any(file.path.endsWith),
          )) {
        continue;
      }
      if (files.any((file) => file is Link)) {
        throw const FormatException('Unexpected generation file link');
      }
      final receipt = File(p.join(entry.path, 'receipt.json'));
      final plan =
          jsonDecode(await receipt.readAsString()) as Map<String, dynamic>;
      final database = plan['database'] as String;
      if (database != name) {
        if (hasArtifact) {
          throw const FormatException('Conflicting generation owner');
        }
        continue;
      }
      final stamp = p.basename(entry.path);
      if (plan['version'] != 1 ||
          !isLostDatabaseKeyReason(plan['reason'] as String?) ||
          plan['timestamp'] != stamp) {
        throw const FormatException('Invalid generation receipt');
      }
      final time = DateTime.parse(
        stamp
            .replaceRange(19, 20, '.')
            .replaceRange(16, 17, ':')
            .replaceRange(13, 14, ':'),
      );
      final canonical = time
          .toUtc()
          .toIso8601String()
          .replaceAll(':', '-')
          .replaceAll('.', '-');
      if (stamp != canonical) {
        throw const FormatException('Invalid generation time');
      }
      var latest = time;
      // Renaming preserves the last write, which can predate a clock reset
      // but appear later than the receipt once the device clock is corrected.
      for (final file in files.whereType<File>()) {
        if (!artifacts.contains(p.basename(file.path))) continue;
        final modified = await file.lastModified();
        if (modified.isAfter(latest)) latest = modified;
      }
      if (newest == null || latest.isAfter(newest)) newest = latest;
    }
    return newest;
  }
}
