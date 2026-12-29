// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:drift/drift.dart';

import '../../core/database/database.dart';
import 'chat_retention_provider.dart';

/// Keeps the automatic cleanup away from chats that a backup just restored.
///
/// The record lives inside the restored database. It is written before that
/// database replaces the live one, so no crash can leave restored chats without
/// it, a rollback removes it together with them, and it follows them when Guest
/// chats move into an account.
///
/// The waiting time is added up from one automatic check to the next. One step
/// counts for at most half a period, so one jump of the clock does not end the
/// wait at once, but it can shorten it to about half a period. Only time later
/// than every earlier check counts, so a clock that was moved back never counts
/// the same time twice.
abstract final class RestoredChatsHold {
  static const _recordKey = 'chat_retention_restored_chats_v1';

  /// Starts the wait in the [restored] database, before anyone can open it.
  static Future<void> begin(AppDatabase restored, DateTime now) =>
      _write(restored, waited: Duration.zero, seenAt: now);

  /// Starts the wait unless one is there already.
  static Future<void> beginIfAbsent(AppDatabase restored, DateTime now) async {
    if (await _find(restored) == null) await begin(restored, now);
  }

  /// Counts the time since the last check and returns whether the restored
  /// chats have waited less than [period]. The end of the wait removes the
  /// record, unless [requireCurrent] refuses the rule that has the [period].
  /// An unreadable record throws.
  static Future<bool> isActive(
    AppDatabase database,
    Duration period,
    DateTime now, {
    required void Function() requireCurrent,
  }) => database.transaction(() async {
    final row = await _find(database);
    if (row == null) return false;
    final record = _decode(row.detailsJson);
    final step = now.difference(record.seenAt);
    if (step.isNegative) return true;
    final limit = period ~/ 2;
    final waited = record.waited + (step > limit ? limit : step);
    requireCurrent();
    if (waited < period) {
      await _write(database, waited: waited, seenAt: now);
      return true;
    }
    await remove(database);
    return false;
  });

  /// Removes the record, also from the copy of the database in a backup: when
  /// the app was last open on this device does not belong there.
  static Future<void> remove(AppDatabase database) => (database.delete(
    database.appDataMigrations,
  )..where((t) => t.migrationKey.equals(_recordKey))).go();

  static Future<AppDataMigration?> _find(AppDatabase database) =>
      (database.select(
        database.appDataMigrations,
      )..where((t) => t.migrationKey.equals(_recordKey))).getSingleOrNull();

  static Future<void> _write(
    AppDatabase database, {
    required Duration waited,
    required DateTime seenAt,
  }) => database
      .into(database.appDataMigrations)
      .insertOnConflictUpdate(
        AppDataMigrationsCompanion.insert(
          migrationKey: _recordKey,
          status: 'completed',
          detailsJson: Value(
            jsonEncode({
              'waitedMs': waited.inMilliseconds,
              'seenAtMs': seenAt.millisecondsSinceEpoch,
            }),
          ),
        ),
      );

  static ({Duration waited, DateTime seenAt}) _decode(String? details) {
    Object? value;
    try {
      value = jsonDecode(details ?? '');
    } on FormatException {
      throw const ChatRetentionPolicyUnavailable();
    }
    if (value case {
      'waitedMs': final int waitedMs,
      'seenAtMs': final int seenAtMs,
    } when waitedMs >= 0) {
      return (
        waited: Duration(milliseconds: waitedMs),
        seenAt: DateTime.fromMillisecondsSinceEpoch(seenAtMs),
      );
    }
    throw const ChatRetentionPolicyUnavailable();
  }
}
