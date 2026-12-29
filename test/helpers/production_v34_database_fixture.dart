// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:unboundchat/core/database/database.dart';

/// The exact `system_prompts` columns present in production schema v34.
const productionV34SystemPromptColumns = {
  'id',
  'name',
  'content',
  'icon',
  'is_default',
  'is_built_in',
  'built_in_key',
  'created_at',
  'updated_at',
};

/// Skill-toggle columns removed by migration v35.
const productionV34DeprecatedSystemPromptColumns = {
  'tools_enabled',
  'web_search_tool_enabled',
  'task_manager_enabled',
  'calculator_enabled',
};

const _schemaAssetPath = 'test/assets/production_v34_schema.sql';
const _statementSeparator = '-- production-v34-statement';
const _backupPrefix = '__production_v34_backup_';

final _tableNamePattern = RegExp(r'(?:^|\n)CREATE TABLE "([a-z0-9_]+)"');

/// Rewinds a populated test database to the complete production schema v34.
///
/// Rows in tables that existed in v34 are copied through their common columns;
/// later columns and tables are removed. The next open then exercises the full
/// v34-to-current migration ladder against the checked-in release schema.
Future<void> rewindToProductionV34(
  AppDatabase database, {
  bool toolsEnabled = false,
  bool taskManagerEnabled = false,
}) async {
  final statements = (await File(_schemaAssetPath).readAsString())
      .split(_statementSeparator)
      .map((statement) => statement.trim())
      .where((statement) => statement.isNotEmpty)
      .toList(growable: false);
  final tableStatements = <String>[];
  final deferredStatements = <String>[];
  final productionTables = <String>[];

  for (final statement in statements) {
    final match = _tableNamePattern.firstMatch(statement);
    if (match != null) {
      tableStatements.add(statement);
      productionTables.add(match.group(1)!);
    } else {
      deferredStatements.add(statement);
    }
  }

  final foreignKeys = await database
      .customSelect('PRAGMA foreign_keys')
      .getSingle();
  final restoreForeignKeys = foreignKeys.read<int>('foreign_keys') == 1;
  await database.customStatement('PRAGMA foreign_keys = OFF');

  try {
    await database.transaction(() async {
      final existingTables = await database.customSelect('''
      SELECT name
      FROM sqlite_master
      WHERE type = 'table'
        AND name NOT LIKE 'sqlite_%'
        AND name NOT GLOB 'messages_fts_*'
    ''').get();
      final existingTableNames = {
        for (final row in existingTables) row.read<String>('name'),
      };

      for (final table in productionTables) {
        if (!existingTableNames.contains(table)) continue;
        await database.customStatement(
          'CREATE TEMP TABLE "$_backupPrefix$table" AS '
          'SELECT * FROM "$table"',
        );
      }

      final existingObjects = await database.customSelect('''
      SELECT type, name
      FROM sqlite_master
      WHERE name NOT LIKE 'sqlite_%'
        AND name NOT GLOB 'messages_fts_*'
      ORDER BY CASE type
        WHEN 'trigger' THEN 0
        WHEN 'index' THEN 1
        WHEN 'view' THEN 2
        WHEN 'table' THEN 3
        ELSE 4
      END
    ''').get();
      for (final row in existingObjects) {
        final type = row.read<String>('type').toUpperCase();
        final name = row.read<String>('name');
        await database.customStatement('DROP $type IF EXISTS "$name"');
      }

      for (final statement in tableStatements) {
        await database.customStatement(statement);
      }

      for (final table in productionTables) {
        if (!existingTableNames.contains(table)) continue;
        final currentColumns = await database
            .customSelect('PRAGMA table_info("$table")')
            .get();
        final backupColumns = await database
            .customSelect('PRAGMA temp.table_info("$_backupPrefix$table")')
            .get();
        final availableBackupColumns = {
          for (final row in backupColumns) row.read<String>('name'),
        };
        final commonColumns = [
          for (final row in currentColumns)
            if (availableBackupColumns.contains(row.read<String>('name')))
              row.read<String>('name'),
        ];
        final quotedColumns = commonColumns
            .map((column) => '"$column"')
            .join(', ');
        await database.customStatement(
          'INSERT INTO "$table" ($quotedColumns) '
          'SELECT $quotedColumns FROM temp."$_backupPrefix$table"',
        );
        await database.customStatement(
          'DROP TABLE temp."$_backupPrefix$table"',
        );
      }

      for (final statement in deferredStatements) {
        await database.customStatement(statement);
      }
      await database.customStatement(
        "INSERT INTO messages_fts(messages_fts) VALUES('rebuild')",
      );
      await database.customStatement(
        'UPDATE system_prompts '
        'SET tools_enabled = ?, task_manager_enabled = ? '
        'WHERE is_default = 1',
        [toolsEnabled ? 1 : 0, taskManagerEnabled ? 1 : 0],
      );
    });
  } finally {
    if (restoreForeignKeys) {
      await database.customStatement('PRAGMA foreign_keys = ON');
    }
  }
}
