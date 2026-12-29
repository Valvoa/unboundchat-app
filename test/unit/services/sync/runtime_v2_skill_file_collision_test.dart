// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart'
    show
        Value,
        driftRuntimeOptions,
        QueryInterceptor,
        QueryExecutor,
        ApplyInterceptor;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/sync/runtime_v2_sync_service.dart';
import 'package:unboundchat/services/sync/sync_encryption_service.dart';
import 'package:unboundchat/services/sync/sync_identity_guard.dart';
import 'package:unboundchat/services/sync/sync_pipeline/cursor_manager.dart';

import '../../../helpers/fake_supabase_adapter.dart';
import '../../../helpers/fake_sync_server.dart';
import '../../../helpers/mock_services.dart';

class _Context extends Fake implements SyncCiphertextContext {}

class _HistoryQueries extends QueryInterceptor {
  int hydrated = 0;

  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    final rows = await executor.runSelect(statement, args);
    if (statement.contains('agent_skill_versions')) {
      hydrated += rows.where((row) => row.containsKey('snapshot_json')).length;
    }
    return rows;
  }
}

void main() {
  const user = 'skill-collision-user';
  const parentId = 'shared-skill';
  const firstId = '00000000-0000-4000-8000-000000000001';
  const secondId = '00000000-0000-4000-8000-000000000002';
  const filePath = 'references/example.md';
  final at = DateTime.utc(2030);
  late FakeSupabaseAdapter adapter;
  late MockSyncEncryptionService encryption;
  late List<({AppDatabase db, RuntimeV2SyncService sync})> devices;
  late Map<String, Map<String, dynamic>> payloads;
  late List<String> logs;
  var next = 0;

  setUpAll(() {
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    registerFallbackValue(_Context());
    registerFallbackValue(
      EncryptedSyncData(encryptedContent: 'v3:f', nonce: 'n'),
    );
    registerFallbackValue(<String, dynamic>{});
  });

  setUp(() {
    adapter = FakeSupabaseAdapter(
      FakeSyncServer.entitled().newClient(userId: user),
    );
    encryption = MockSyncEncryptionService();
    payloads = {};
    devices = [];
    logs = [];
    AppLogger.instance.installSessionSink(logs.add);
    when(() => encryption.authorizedWriteFormat).thenReturn(3);
    when(
      () => encryption.encryptJson(any(), context: any(named: 'context')),
    ).thenAnswer((call) async {
      final cipher = 'v3:skill-${next++}';
      payloads[cipher] = Map<String, dynamic>.from(
        call.positionalArguments.first as Map,
      );
      return EncryptedSyncData(encryptedContent: cipher, nonce: 'n');
    });
    when(
      () => encryption.decryptJson(any(), context: any(named: 'context')),
    ).thenAnswer(
      (call) async => Map<String, dynamic>.from(
        payloads[(call.positionalArguments.first as EncryptedSyncData)
            .encryptedContent]!,
      ),
    );
  });

  tearDown(() async {
    AppLogger.instance.clearSessionSink();
    for (final device in devices) {
      await device.db.close();
    }
    await (adapter.auth as dynamic).dispose();
  });

  Future<({AppDatabase db, RuntimeV2SyncService sync})> device({
    QueryInterceptor? queries,
  }) async {
    final native = NativeDatabase.memory();
    final db = AppDatabase.forTesting(
      queries == null ? native : native.interceptWith(queries),
      localDataIdentity: LocalDataIdentity.authenticated(user),
    );
    final sync = RuntimeV2SyncService(
      db: db,
      encryption: encryption,
      supabase: adapter,
      ownershipGuard: SyncIdentityGuard(
        identity: db.localDataIdentity,
        currentSupabaseUserId: () => user,
      ),
      cursors: CursorManager(db),
      storedResetGeneration: () async => 0,
    );
    final result = (db: db, sync: sync);
    devices.add(result);
    await db
        .into(db.agentSkills)
        .insert(
          AgentSkillsCompanion.insert(
            name: 'shared',
            description: 'Shared skill',
            frontmatterJson: '{"name":"shared"}',
            body: 'Body',
            provenance: 'user',
            contentHash: 'a' * 64,
            createdBy: 'user',
            updatedBy: 'user',
            syncId: const Value(parentId),
            pendingSync: const Value(true),
            localRevision: const Value(1),
            createdAt: Value(at),
            updatedAt: Value(at),
          ),
        );
    return result;
  }

  Future<void> addFile(
    AppDatabase db,
    String id,
    String content, {
    String path = filePath,
  }) async {
    final head = await db.select(db.agentSkills).getSingle();
    await db
        .into(db.agentSkillFiles)
        .insert(
          AgentSkillFilesCompanion.insert(
            skillId: head.id,
            path: path,
            kind: 'references',
            content: content,
            sizeBytes: utf8.encode(content).length,
            contentHash: sha256.convert(utf8.encode(content)).toString(),
            syncId: Value(id),
            localRevision: const Value(1),
            pendingSync: const Value(true),
            createdAt: Value(at),
            updatedAt: Value(at),
          ),
        );
  }

  for (final reverse in [false, true]) {
    test(
      'independent support file identities preserve both contents order=$reverse',
      () async {
        final a = await device();
        await a.sync.pushPending();
        final b = await device();
        await b.sync.pull();
        await addFile(a.db, firstId, 'first content');
        await addFile(b.db, secondId, 'second content');
        await (reverse ? b : a).sync.pushPending();
        await (reverse ? a : b).sync.pushPending();
        for (var round = 0; round < 4; round++) {
          for (final d in [a, b]) {
            final result = await d.sync.pullPhase(
              RuntimeV2SyncPhase.parents,
              await d.sync.capturePullHorizon(),
            );
            expect(result.quarantined, isEmpty);
            await d.sync.pushPending();
          }
        }
        final third = await device();
        final result = await third.sync.pullPhase(
          RuntimeV2SyncPhase.parents,
          await third.sync.capturePullHorizon(),
        );
        expect(result.quarantined, isEmpty);
        for (final d in [a, b, third]) {
          final files = await (d.db.select(
            d.db.agentSkillFiles,
          )..where((r) => r.isDeleted.equals(false))).get();
          expect(files, hasLength(2));
          expect(files.map((f) => f.content).toSet(), {
            'first content',
            'second content',
          });
          expect(files.singleWhere((f) => f.syncId == firstId).path, filePath);
          expect(
            files.singleWhere((f) => f.syncId == secondId).path,
            isNot(filePath),
          );
          expect(files.every((f) => !f.pendingSync), isTrue);
        }
        expect(
          logs,
          contains(
            allOf(
              contains('sync.runtime_v2_conflict.observed'),
              contains('entityType=agent_skill_file'),
            ),
          ),
        );
      },
    );
  }

  for (final path in [
    'references/${'d' * 480}/x.md',
    'references/x.${'e' * 490}',
  ]) {
    test(
      'support collision respects the path budget length=${path.length}',
      () async {
        final a = await device();
        await a.sync.pushPending();
        final b = await device();
        await b.sync.pull();
        await addFile(a.db, firstId, 'first', path: path);
        await addFile(b.db, secondId, 'second', path: path);
        await a.sync.pushPending();
        await b.sync.pushPending();
        final result = await b.sync.pullPhase(
          RuntimeV2SyncPhase.parents,
          await b.sync.capturePullHorizon(),
        );
        expect(result.quarantined, isEmpty);
        final files = await b.db.select(b.db.agentSkillFiles).get();
        expect(files.map((f) => f.content).toSet(), {'first', 'second'});
        expect(
          files.every(
            (f) => f.path.length <= 512 && f.path.startsWith('references/'),
          ),
          isTrue,
        );
      },
    );
  }

  for (final pruneBaseline in [false, true]) {
    test(
      'lineage probe sees later adoption and pruning prune=$pruneBaseline',
      () async {
        final queries = _HistoryQueries();
        final d = await device(queries: queries);
        final head = await d.db.select(d.db.agentSkills).getSingle();
        String snapshot(String provenance) => jsonEncode({
          'name': 'shared',
          'provenance': provenance,
          'skillMd': '---\nname: shared\ndescription: Shared skill\n---\nBody',
          'files': <String, String>{},
        });
        await d.db
            .into(d.db.agentSkillVersions)
            .insert(
              AgentSkillVersionsCompanion.insert(
                skillId: head.id,
                versionNumber: 1,
                snapshotJson: snapshot('bundled'),
                actor: 'user',
                reason: 'import',
              ),
            );
        await d.sync.pushPhase(RuntimeV2SyncPhase.parents);
        expect(
          (await d.db.select(d.db.agentSkills).getSingle()).syncId,
          parentId,
        );
        expect(
          queries.hydrated,
          0,
          reason: 'a name and baseline alone cannot prove adoption',
        );
        if (pruneBaseline) {
          await d.db.delete(d.db.agentSkillVersions).go();
        }
        await d.db
            .into(d.db.agentSkillVersions)
            .insert(
              AgentSkillVersionsCompanion.insert(
                skillId: head.id,
                versionNumber: 2,
                snapshotJson: snapshot('user'),
                actor: 'user',
                reason: 'adopt',
              ),
            );
        await d.db
            .update(d.db.agentSkills)
            .write(const AgentSkillsCompanion(currentVersion: Value(2)));
        await d.sync.pushPhase(RuntimeV2SyncPhase.parents);
        final after = await d.db.select(d.db.agentSkills).getSingle();
        expect(after.syncId, pruneBaseline ? parentId : isNot(parentId));
        expect(after.bundledKey, isNull);
        expect(queries.hydrated, greaterThan(0));
      },
    );
  }

  test('idle ordinary skill history does not hydrate full snapshots', () async {
    final queries = _HistoryQueries();
    final d = await device(queries: queries);
    final head = await d.db.select(d.db.agentSkills).getSingle();
    for (var n = 1; n <= 50; n++) {
      await d.db
          .into(d.db.agentSkillVersions)
          .insert(
            AgentSkillVersionsCompanion.insert(
              skillId: head.id,
              versionNumber: n,
              snapshotJson: jsonEncode({
                'name': 'shared',
                'provenance': 'user',
                'skillMd':
                    '---\nname: shared\ndescription: Shared skill\n---\nBody',
                'files': {'references/large.md': 'x' * (100 * 1024)},
              }),
              actor: 'user',
              reason: n == 1 ? 'import' : 'user_edit',
            ),
          );
    }
    await (d.db.update(d.db.agentSkills)..where((r) => r.id.equals(head.id)))
        .write(const AgentSkillsCompanion(currentVersion: Value(50)));
    await d.sync.pushPhase(RuntimeV2SyncPhase.parents);
    queries.hydrated = 0;
    await d.sync.pushPhase(RuntimeV2SyncPhase.parents);
    await d.sync.pullPhase(
      RuntimeV2SyncPhase.parents,
      await d.sync.capturePullHorizon(),
    );
    expect(queries.hydrated, 0);
    expect((await d.db.select(d.db.agentSkills).getSingle()).syncId, parentId);
  });
}
