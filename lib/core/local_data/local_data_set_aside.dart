// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../../services/logging/app_logger.dart';
import '../../services/logging/log_events.dart';
import '../../services/logging/log_fields.dart';
import '../database/database_encryption.dart';
import '../errors/exceptions.dart';
import 'local_data_identity.dart';
import 'set_aside_file_io.dart';

/// Only these source-defined failures permit explicit-consent recovery.
bool isLostDatabaseKeyReason(String? reason) =>
    const {'missing_key', 'malformed_key', 'decrypt_failed'}.contains(reason);

/// Preserves one unreadable database generation. The caller must hold the
/// partition controller's closed-admission ownership with its database closed.
/// Startup resolves an interrupted move before any database read.
final class LocalDataSetAside {
  LocalDataSetAside({
    DatabaseEncryptionManager? encryption,
    DateTime Function()? clock,
    this.afterStep,
  }) : _encryption = encryption ?? DatabaseEncryptionManager.instance,
       _clock = clock ?? DateTime.now;

  final DatabaseEncryptionManager _encryption;
  final DateTime Function() _clock;

  /// Fault injection at each persisted transition, including key escrow steps.
  final Future<void> Function(String step)? afterStep;

  /// Recheck after closing the failed account. A refused read propagates
  /// and a returned key lets the normal open recover without moving anything.
  Future<bool> keyStillMissing(
    File database,
    LocalDataIdentity identity,
  ) async => await _encryption.readKey(identity, file: database) == null;

  static File _planFile(File database) =>
      File('${database.path}.set-aside.json');

  /// No provider or database open is needed to check for interrupted consent.
  static Future<bool> hasPending(File database) => _planFile(database).exists();

  /// Creates a plan after consent, or completes the already consented plan.
  Future<void> run({
    required File database,
    required LocalDataIdentity identity,
    required String appVersion,
    String? reason,
    void Function()? checkAuthority,
    Future<void> Function(Future<void> Function() preserve)?
    withClosedPartition,
  }) async {
    final watch = Stopwatch()..start();
    var filesMoved = 0;
    var totalBytes = 0;
    var keySetAside = false;
    var operationReason = reason;
    Map<String, LogValue> fields() => {
      'partitionKind': LogValue.token(identity.isGuest ? 'guest' : 'account'),
      'reason': LogValue.token(operationReason ?? 'unknown'),
      'filesMoved': LogValue.count(filesMoved),
      'totalBytes': LogValue.count(totalBytes),
      'keySetAside': LogValue.flag(keySetAside),
      'elapsedMs': LogValue.elapsed(watch.elapsed),
    };
    AppLogger.instance.event(
      LogEvents.storageLocalDataSetAsideStarted,
      fields: fields(),
    );
    try {
      Future<void> preserve() async {
        if (await DatabaseEncryptionManager.hasPlaintextHeader(database)) {
          throw StateError('Refusing to set aside a plaintext database');
        }
        final planFile = _planFile(database);
        late Map<String, dynamic> plan;
        final resuming = await planFile.exists();
        if (resuming) {
          plan = (jsonDecode(await planFile.readAsString()) as Map)
              .cast<String, dynamic>();
        } else {
          if (!isLostDatabaseKeyReason(reason)) {
            throw StateError('Set-aside requires a lost-key reason');
          }
          final timestamp = _clock()
              .toUtc()
              .toIso8601String()
              .replaceAll(':', '-')
              .replaceAll('.', '-');
          final directory = Directory(
            p.join(database.parent.path, 'set-aside', timestamp),
          );
          await directory.create(recursive: true);
          syncSetAsideDirectory(directory.parent.parent);
          syncSetAsideDirectory(directory.parent);
          await afterStep?.call('directory_created');
          final files = <Map<String, dynamic>>[];
          for (final suffix in const [
            '',
            '.encryption-staging',
            '.encryption-rollback',
          ]) {
            for (final sidecar in const ['', '-wal', '-shm', '-journal']) {
              final file = File('${database.path}$suffix$sidecar');
              if (await file.exists()) {
                files.add({
                  'name': p.basename(file.path),
                  'bytes': await file.length(),
                });
              }
            }
          }
          plan = {
            'version': 1,
            'reason': reason,
            'timestamp': timestamp,
            'database': p.basename(database.path),
            'appVersion': appVersion,
            'files': files,
          };
          // A torn temporary plan cannot authorize any move. Keep it as evidence.
          final temporary = File('${planFile.path}.$timestamp');
          await temporary.writeAsString(jsonEncode(plan), flush: true);
          await afterStep?.call('plan_written');
          await renameSetAsideFile(
            temporary,
            planFile,
            checkAuthority: checkAuthority,
          );
          await afterStep?.call('plan_published');
          syncSetAsideDirectory(database.parent);
          await afterStep?.call('plan_synced');
        }
        operationReason = plan['reason'] as String;
        final timestamp = plan['timestamp'] as String;
        if (plan['version'] != 1 ||
            plan['database'] != p.basename(database.path) ||
            !isLostDatabaseKeyReason(operationReason) ||
            !RegExp(r'^[0-9TZ-]+$').hasMatch(timestamp)) {
          throw const FormatException('Invalid set-aside plan');
        }
        final directory = Directory(
          p.join(database.parent.path, 'set-aside', timestamp),
        );
        final files = (plan['files'] as List).cast<Map<String, dynamic>>();
        // Moves are strictly ordered. Only a published first destination
        // authorizes finishing an interrupted account generation.
        if (resuming && identity.isAuthenticated) {
          final first = files.firstOrNull?['name'] as String?;
          if (first != null &&
              !artifactNames(p.basename(database.path)).contains(first)) {
            throw const FormatException('Invalid set-aside file');
          }
          if (first == null ||
              !await File(p.join(directory.path, first)).exists()) {
            if (!await database.exists()) {
              throw StateError('Set-aside source and destination unavailable');
            }
            await planFile.delete();
            syncSetAsideDirectory(database.parent);
            return;
          }
        }
        for (final entry in files) {
          final name = entry['name'] as String;
          final bytes = entry['bytes'] as int;
          // Plans contain only fixed, partition-owned names, never arbitrary paths.
          if (!artifactNames(p.basename(database.path)).contains(name) ||
              bytes < 0) {
            throw const FormatException('Invalid set-aside file');
          }
          final source = File(p.join(database.parent.path, name));
          final destination = File(p.join(directory.path, name));
          if (await destination.exists()) {
            if (await source.exists() || await destination.length() != bytes) {
              throw StateError('Conflicting set-aside file');
            }
            filesMoved++;
            totalBytes += bytes;
          } else {
            if (!await source.exists() || await source.length() != bytes) {
              throw StateError('Set-aside source changed');
            }
            // Flush old bytes before publishing their new directory entry.
            final handle = await source.open(mode: FileMode.append);
            try {
              await handle.flush();
            } finally {
              await handle.close();
            }
            await renameSetAsideFile(
              source,
              destination,
              checkAuthority: filesMoved == 0 ? checkAuthority : null,
            );
            filesMoved++;
            totalBytes += bytes;
            await afterStep?.call('file_moved_$name');
          }
          syncSetAsideDirectory(directory);
          syncSetAsideDirectory(database.parent);
          await afterStep?.call('file_synced_$name');
        }
        if (operationReason == 'malformed_key') {
          await _encryption.setAsideMalformedKey(
            identity,
            timestamp,
            afterStep: afterStep,
          );
          keySetAside = true;
        }
        // The immutable plan becomes the receipt. No plan or file is deleted.
        await renameSetAsideFile(
          planFile,
          File(p.join(directory.path, 'receipt.json')),
        );
        await afterStep?.call('receipt_published');
        syncSetAsideDirectory(directory);
        syncSetAsideDirectory(database.parent);
        await afterStep?.call('receipt_synced');
      }

      if (withClosedPartition == null) {
        await preserve();
      } else {
        await withClosedPartition(preserve);
      }
      AppLogger.instance.event(
        LogEvents.storageLocalDataSetAsideOk,
        fields: fields(),
      );
    } catch (error, stack) {
      AppLogger.instance.event(
        LogEvents.storageLocalDataSetAsideFailed,
        fields: {
          ...fields(),
          'errorCode': LogValue.errorCode(AppErrorCode.localDataSetAsideFailed),
          'errorRuntimeType': LogValue.errorType(error),
        },
        error: error,
        stackTrace: stack,
      );
      rethrow;
    }
  }

  /// Exact basenames allowed in a partition's set-aside plan.
  static Set<String> artifactNames(String database) => {
    for (final suffix in const [
      '',
      '.encryption-staging',
      '.encryption-rollback',
    ])
      for (final sidecar in const ['', '-wal', '-shm', '-journal'])
        '$database$suffix$sidecar',
  };
}
