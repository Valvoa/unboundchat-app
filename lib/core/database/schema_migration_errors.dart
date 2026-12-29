// SPDX-License-Identifier: MIT
import '../errors/exceptions.dart';
import '../../services/logging/log_fields.dart';

/// Raised when the app opens a database written by a NEWER build.
///
/// Drift routes downgrades through `onUpgrade`: its `hadUpgrade` predicate is
/// `!wasCreated && versionBefore != versionNow`, which is true in both
/// directions. The ladder itself is a no-op on the way down — every step
/// returns early once `from >= targetVersion` — so without this guard drift
/// would go on to write the *lower* `user_version` and silently relabel a
/// newer schema as an older one.
///
/// That is worse than refusing. The tables and columns the newer build added
/// are still physically present, so the older build reads a schema it does not
/// understand while the version number claims everything is fine, and the next
/// genuine upgrade replays steps over a database that already has their
/// effects.
///
/// Failing closed here keeps the database intact and makes the situation
/// legible: the user is on an older build than the data.
final class SchemaDowngradeException with LoggableError implements Exception {
  const SchemaDowngradeException({
    required this.fromVersion,
    required this.toVersion,
  });

  /// The schema version recorded in the database file.
  final int fromVersion;

  /// The schema version this build knows how to run.
  final int toVersion;

  @override
  String get errorCode => AppErrorCode.schemaDowngradeBlocked;

  @override
  Map<String, LogValue> get fields => {
    LogFields.fromVersion: LogValue.number(fromVersion),
    LogFields.toVersion: LogValue.number(toVersion),
  };

  @override
  String toString() =>
      'SchemaDowngradeException(from: $fromVersion, to: $toVersion)';
}

/// Raised when the migration ladder finishes without producing the schema the
/// current build declares.
///
/// A table that exists but lacks a declared column is not repaired
/// automatically because doing so could invent values for existing rows. The
/// open must fail before Drift advances `user_version`, leaving the old version
/// marker available for a safe retry or recovery flow.
final class SchemaMigrationIncompleteException
    with LoggableError
    implements Exception {
  SchemaMigrationIncompleteException({
    required this.fromVersion,
    required this.toVersion,
    required this.tableName,
    required List<String> missingColumns,
  }) : missingColumns = List.unmodifiable(missingColumns);

  /// The schema version recorded before the attempted migration.
  final int fromVersion;

  /// The schema version this build attempted to reach.
  final int toVersion;

  /// The first declared table found with missing columns.
  final String tableName;

  /// Declared columns absent from [tableName].
  final List<String> missingColumns;

  @override
  String get errorCode => AppErrorCode.schemaMigrationIncomplete;

  @override
  Map<String, LogValue> get fields => {
    'fromVersion': LogValue.number(fromVersion),
    'toVersion': LogValue.number(toVersion),
    'tableName': LogValue.token(tableName),
    'missingColumnCount': LogValue.count(missingColumns.length),
  };

  @override
  String toString() =>
      'SchemaMigrationIncompleteException('
      'from: $fromVersion, to: $toVersion, table: $tableName, '
      'missingColumnCount: ${missingColumns.length})';
}
