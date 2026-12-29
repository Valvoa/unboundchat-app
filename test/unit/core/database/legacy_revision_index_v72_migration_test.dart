// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart' as sqlite;
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/migrations/migration_v72.dart';

import '../../../helpers/test_database.dart';

const _projectIndex = 'idx_workspace_file_revisions_legacy_project';
const _artifactIndex = 'idx_workspace_file_revisions_legacy_artifact';

/// A full table scan of the revision table inside a legacy lookup.
final _revisionScan = RegExp(r'^SCAN (w|workspace_file_revisions)\b');

/// Records the plan of every legacy revision lookup at the moment the
/// open-time migration ladder issues it, so the proof covers the indexes that
/// exist then rather than the converged schema afterwards. Drift runs
/// migrations below any executor interceptor, hence the database override.
class _PlanRecordingDatabase extends AppDatabase {
  _PlanRecordingDatabase(super.executor) : super.forTesting();

  final projectPlans = <List<String>>[];
  final artifactPlans = <List<String>>[];

  @override
  Selectable<QueryRow> customSelect(
    String query, {
    List<Variable> variables = const [],
    Set<ResultSetImplementation> readsFrom = const {},
  }) {
    final select = super.customSelect(
      query,
      variables: variables,
      readsFrom: readsFrom,
    );
    final plans = query.contains('w.legacy_project_file_revision_id = p.id')
        ? projectPlans
        : query.contains(
            'FROM workspace_file_revisions WHERE legacy_artifact_revision_id = ?',
          )
        ? artifactPlans
        : null;
    if (plans == null) return select;
    return _PlannedSelect(select, () async {
      final rows = await super
          .customSelect('EXPLAIN QUERY PLAN $query', variables: variables)
          .get();
      plans.add([for (final row in rows) row.read<String>('detail')]);
    });
  }
}

final class _PlannedSelect extends Selectable<QueryRow> {
  _PlannedSelect(this._select, this._recordPlan);

  final Selectable<QueryRow> _select;
  final Future<void> Function() _recordPlan;

  @override
  Future<List<QueryRow>> get() async {
    await _recordPlan();
    return _select.get();
  }

  @override
  Stream<List<QueryRow>> watch() => _select.watch();
}

Future<int> _count(AppDatabase db, String sql) async =>
    (await db.customSelect(sql).getSingle()).read<int>('n');

Future<Set<String>> _indexes(AppDatabase db) async =>
    (await db
            .customSelect(
              "SELECT name FROM sqlite_master WHERE type = 'index' "
              "AND tbl_name = 'workspace_file_revisions'",
            )
            .get())
        .map((row) => row.read<String>('name'))
        .toSet();

Future<void> _dropLegacyIndexes(AppDatabase db) async {
  for (final name in [_projectIndex, _artifactIndex]) {
    await db.customStatement('DROP INDEX IF EXISTS $name');
  }
}

Future<List<String>> _plan(AppDatabase db, String sql) async =>
    (await db.customSelect('EXPLAIN QUERY PLAN $sql').get())
        .map((row) => row.read<String>('detail'))
        .toList();

Matcher _usesIndex(String name) => allOf(
  contains(contains('INDEX $name')),
  isNot(contains(matches(_revisionScan))),
);

void main() {
  test('v57 upgrade: v58 legacy revision lookups use the mapping indexes', () async {
    final root = await Directory(
      'build/rtv2-r8-fixtures',
    ).create(recursive: true);
    final fixture = await root.createTemp('v57-index-');
    addTearDown(() => fixture.delete(recursive: true));
    final file = File('${fixture.path}/app.sqlite');
    final old = AppDatabase.forTesting(NativeDatabase(file));
    for (final sql in [
      "INSERT INTO projects (name) VALUES ('p')",
      "INSERT INTO project_files (project_id,file_path,file_name,kind,file_size) VALUES (1,'blob/p','a.txt','document',4)",
      for (var n = 1; n <= 3; n++)
        "INSERT INTO project_file_revisions (project_file_id,revision_number,file_path,file_size) VALUES (1,$n,'blob/p-v$n',4)",
      "INSERT INTO conversations (title) VALUES ('chat')",
      "INSERT INTO agent_runs (conversation_id,title,query,status,sync_id) VALUES (1,'r','q','completed','12345678-aaaa')",
      "INSERT INTO agent_workspace_files (run_id,file_path,file_name,kind,file_size) VALUES (1,'blob/a','a.txt','document',2)",
      for (var n = 1; n <= 2; n++)
        "INSERT INTO agent_artifact_revisions (workspace_file_id,run_id,revision_number,file_path,file_size) VALUES (1,1,$n,'blob/a-v$n',2)",
    ]) {
      await old.customStatement(sql);
    }
    // A real v57 database predates both indexes.
    await _dropLegacyIndexes(old);
    await old.close();
    final raw = sqlite.sqlite3.open(file.path);
    raw.execute('PRAGMA user_version=57');
    raw.close();

    final db = _PlanRecordingDatabase(NativeDatabase(file));
    addTearDown(db.close);
    expect(
      (await db.customSelect('PRAGMA user_version').getSingle()).read<int>(
        'user_version',
      ),
      AppDatabase.currentSchemaVersion,
    );

    expect(db.projectPlans, isNotEmpty);
    expect(db.artifactPlans, hasLength(2));
    for (final plan in db.projectPlans) {
      expect(plan, _usesIndex(_projectIndex));
    }
    for (final plan in db.artifactPlans) {
      expect(plan, _usesIndex(_artifactIndex));
    }
    expect(await _indexes(db), containsAll([_projectIndex, _artifactIndex]));
    // Mapping results are unchanged by the indexes.
    expect(
      await _count(
        db,
        'SELECT count(DISTINCT legacy_project_file_revision_id) AS n '
        'FROM workspace_file_revisions',
      ),
      3,
    );
    expect(
      await _count(
        db,
        'SELECT count(DISTINCT legacy_artifact_revision_id) AS n '
        'FROM workspace_file_revisions',
      ),
      2,
    );
  });

  test('v71 upgrade adds both mapping indexes', () async {
    final root = await Directory(
      'build/rtv2-r8-fixtures',
    ).create(recursive: true);
    final fixture = await root.createTemp('v71-index-');
    addTearDown(() => fixture.delete(recursive: true));
    final file = File('${fixture.path}/app.sqlite');
    final old = AppDatabase.forTesting(NativeDatabase(file));
    await old.customSelect('SELECT 1').get();
    await _dropLegacyIndexes(old);
    await old.close();
    final raw = sqlite.sqlite3.open(file.path);
    raw.execute('PRAGMA user_version=71');
    raw.close();

    final db = AppDatabase.forTesting(NativeDatabase(file));
    addTearDown(db.close);
    expect(
      (await db.customSelect('PRAGMA user_version').getSingle()).read<int>(
        'user_version',
      ),
      AppDatabase.currentSchemaVersion,
    );
    expect(await _indexes(db), containsAll([_projectIndex, _artifactIndex]));
    // The runtime v2 data migrator repeats this count after every sync.
    expect(
      await _plan(
        db,
        'SELECT count(*) AS n FROM project_file_revisions p WHERE NOT EXISTS '
        '(SELECT 1 FROM workspace_file_revisions w WHERE '
        'w.legacy_project_file_revision_id = p.id)',
      ),
      _usesIndex(_projectIndex),
    );
  });

  test('fresh install creates both mapping indexes', () async {
    final db = createTestDatabase();
    addTearDown(db.close);
    expect(await _indexes(db), containsAll([_projectIndex, _artifactIndex]));
    expect(
      await _plan(
        db,
        'SELECT 1 FROM workspace_file_revisions '
        'WHERE legacy_artifact_revision_id = 7 LIMIT 1',
      ),
      _usesIndex(_artifactIndex),
    );
  });

  test(
    'migrateToV72 is idempotent and accepts shared legacy mappings',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      await _dropLegacyIndexes(db);
      await db.customStatement("INSERT INTO projects (name) VALUES ('p')");
      await db.customStatement(
        'INSERT INTO workspace_files (file_uuid,scope,project_id,path,name,'
        'kind,size_bytes,storage_path,origin) VALUES '
        "('00000000-0000-4000-8000-000000000001','project',1,'a.txt','a.txt',"
        "'document',1,'blob/a','migration')",
      );
      // Existing rows may share a legacy id; a unique index would refuse the
      // whole upgrade, so these must stay plain lookup indexes.
      for (var n = 1; n <= 2; n++) {
        await db.customStatement(
          'INSERT INTO workspace_file_revisions (file_id,revision_number,'
          'storage_path,size_bytes,actor,legacy_project_file_revision_id,'
          'legacy_artifact_revision_id) '
          "VALUES (1,$n,'blob/a-v$n',1,'migration',9,9)",
        );
      }
      await migrateToV72(db.createMigrator(), db);
      await migrateToV72(db.createMigrator(), db);
      expect(await _indexes(db), containsAll([_projectIndex, _artifactIndex]));
      expect(
        await _count(
          db,
          'SELECT count(*) AS n FROM workspace_file_revisions '
          'WHERE legacy_project_file_revision_id = 9',
        ),
        2,
      );
    },
  );
}
