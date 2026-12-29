// SPDX-License-Identifier: MIT
part of 'runtime_v2_sync_service_test.dart';

void _registerStockIdentityFixtures({
  required AppDatabase Function() first,
  required AppDatabase Function() second,
  required RuntimeV2SyncService Function() firstSync,
  required RuntimeV2SyncService Function() secondSync,
  required FakeSupabaseAdapter Function() adapter,
  required SyncEncryptionService Function() encryption,
}) {
  SkillPackage stock() => SkillPackage(
    name: 'shared-stock',
    frontmatter: const {
      'name': 'shared-stock',
      'description': 'Bundled cross-device fixture',
    },
    body: 'Stock instructions',
    files: const {
      'references/guide.md': SkillFile(
        content: 'Stock reference',
        kind: SkillFileKind.references,
      ),
    },
    provenance: SkillProvenance.bundled,
  );

  test(
    'independent bundled installations converge without live-name conflict',
    () async {
      final a = DriftSkillRepository(first());
      final b = DriftSkillRepository(second());
      await a.syncBundled({'shared-stock': stock()});
      await b.syncBundled({'shared-stock': stock()});
      expect(await firstSync().pushPending(), 2);
      expect(await secondSync().pushPending(), 2);

      final headA = await first().select(first().agentSkills).getSingle();
      final headB = await second().select(second().agentSkills).getSingle();
      expect(headA.syncId, headB.syncId);
      final horizon = await firstSync().capturePullHorizon();
      final pullA = await firstSync().pullPhase(
        RuntimeV2SyncPhase.parents,
        horizon,
      );
      final pullB = await secondSync().pullPhase(
        RuntimeV2SyncPhase.parents,
        horizon,
      );
      expect(pullA.quarantined, isEmpty);
      expect(pullB.quarantined, isEmpty);
      expect(await first().select(first().agentSkills).get(), hasLength(1));
      expect(await second().select(second().agentSkills).get(), hasLength(1));
      final fileA = await first().select(first().agentSkillFiles).getSingle();
      final fileB = await second().select(second().agentSkillFiles).getSingle();
      expect(fileA.syncId, fileB.syncId);
      expect(fileA.content, fileB.content);
    },
  );

  test(
    'adopted bundled recipe rejects later historical stock aliases',
    () async {
      final repository = DriftSkillRepository(first());
      await repository.syncBundled({'shared-stock': stock()});
      await firstSync().pushPending();
      final stockHead = await first().select(first().agentSkills).getSingle();
      final support = await first().select(first().agentSkillFiles).getSingle();
      await repository.adopt('shared-stock');
      await firstSync().pushPending();
      final adopted = await first().select(first().agentSkills).getSingle();
      expect(adopted.bundledKey, isNull);
      const aliasId = 'cf833cbb-993b-4b43-9e45-9f2202c25ac8';
      final owner = first().localDataIdentity.userId!;
      final editTime = DateTime.utc(2040);
      final encrypted = await encryption().encryptJson(
        RuntimeV2SyncPayload.skill(
          name: stockHead.name,
          category: stockHead.category,
          description: stockHead.description,
          frontmatterJson: stockHead.frontmatterJson,
          body: 'Stale stock publisher instructions',
          provenance: stockHead.provenance,
          state: stockHead.state,
          pinned: stockHead.pinned,
          contentHash: sha256
              .convert(utf8.encode('Stale stock publisher instructions'))
              .toString(),
          bundledKey: stockHead.bundledKey,
          bundledVersion: stockHead.bundledVersion,
          bundledContentHash: stockHead.bundledContentHash,
          bundledUpdateAvailable: false,
          createdBy: stockHead.createdBy,
          updatedBy: stockHead.updatedBy,
          createdAt: stockHead.createdAt,
          updatedAt: editTime,
          archivedAt: null,
        ),
        context: SyncCiphertextContext(
          ownerUserId: owner,
          recordType: 'sync_agent_skills',
          recordId: aliasId,
          revision: 1,
        ),
      );
      await adapter().from('sync_agent_skills').upsert({
        'user_id': owner,
        'sync_id': aliasId,
        'encrypted_data': encrypted.encryptedContent,
        'nonce': encrypted.nonce,
        'revision': 1,
        'base_revision': -1,
        'is_deleted': false,
      });
      final pull = await firstSync().pullPhase(
        RuntimeV2SyncPhase.parents,
        await firstSync().capturePullHorizon(),
      );
      expect(pull.quarantined, isEmpty);
      final after = await first().select(first().agentSkills).getSingle();
      expect(after.syncId, adopted.syncId);
      expect(after.bundledKey, isNull);
      expect(after.body, adopted.body);
      expect(after.provenance, adopted.provenance);
      expect(
        (await first().select(first().agentSkillFiles).getSingle()).content,
        support.content,
      );
      expect(
        (await first().select(first().runtimeV2SyncAliases).getSingle())
            .remoteSyncId,
        aliasId,
      );
    },
  );

  for (final mismatchedHash in [false, true]) {
    test(
      'historical adopted random lineage dominates fresh stock after reload mismatchedHash=$mismatchedHash',
      () async {
        final repository = DriftSkillRepository(first());
        await repository.syncBundled({'shared-stock': stock()});
        await firstSync().pushPending();
        final adopted = await repository.adopt('shared-stock');
        await repository.commit(
          [
            SkillMutation(
              'shared-stock',
              adopted.copyWith(body: 'Historical adopted instructions'),
            ),
          ],
          actor: SkillActor.user,
          reason: 'user_edit',
        );
        const legacyHead = 'cf833cbb-993b-4b43-9e45-9f2202c25a90';
        const legacyFile = 'cf833cbb-993b-4b43-9e45-9f2202c25a91';
        for (final version
            in await first().select(first().agentSkillVersions).get()) {
          final snapshot = Map<String, dynamic>.from(
            jsonDecode(version.snapshotJson) as Map,
          );
          if (mismatchedHash && snapshot['provenance'] == 'bundled') {
            snapshot['contentHash'] = '0' * 64;
          } else {
            // Older archives predate these new explicit evidence fields.
            snapshot.remove('contentHash');
            snapshot.remove('bundledKey');
          }
          await (first().update(
            first().agentSkillVersions,
          )..where((row) => row.id.equals(version.id))).write(
            AgentSkillVersionsCompanion(
              snapshotJson: Value(jsonEncode(snapshot)),
            ),
          );
        }
        // Model a portable older already-adopted database, whose live stock
        // metadata was cleared before deterministic identities existed.
        await first().delete(first().runtimeV2SyncAliases).go();
        await first()
            .update(first().agentSkills)
            .write(
              const AgentSkillsCompanion(
                syncId: Value(legacyHead),
                localRevision: Value(1),
                pendingSync: Value(false),
              ),
            );
        await first()
            .update(first().agentSkillFiles)
            .write(
              const AgentSkillFilesCompanion(
                syncId: Value(legacyFile),
                localRevision: Value(1),
                pendingSync: Value(false),
              ),
            );
        final stockRepository = DriftSkillRepository(second());
        await stockRepository.syncBundled({'shared-stock': stock()});
        await second()
            .update(second().agentSkills)
            .write(AgentSkillsCompanion(updatedAt: Value(DateTime.utc(2040))));
        await secondSync().pushPending();
        final outcome = await firstSync().pullPhase(
          RuntimeV2SyncPhase.parents,
          await firstSync().capturePullHorizon(),
        );
        expect(outcome.quarantined, isEmpty);
        final heads = await first().select(first().agentSkills).get();
        if (mismatchedHash) {
          expect(heads, hasLength(2));
          final unverified = heads.singleWhere(
            (head) => head.syncId == legacyHead,
          );
          expect(unverified.body, 'Historical adopted instructions');
          expect(unverified.bundledKey, isNull);
          return;
        }
        expect(
          heads,
          hasLength(1),
          reason:
              'Positive adoption lineage must route to its one canonical head',
        );
        final head = heads.single;
        expect(head.bundledKey, isNull);
        expect(head.body, 'Historical adopted instructions');
        expect(head.syncId, isNot(legacyHead));
        await firstSync().pushPending();
        await secondSync().pull();
        expect(
          (await second().select(second().agentSkills).getSingle()).body,
          'Historical adopted instructions',
        );
        expect(
          (await second().select(second().agentSkills).getSingle()).bundledKey,
          isNull,
        );
        final reloaded = RuntimeV2SyncService(
          db: first(),
          encryption: encryption(),
          supabase: adapter(),
          ownershipGuard: SyncIdentityGuard(
            identity: first().localDataIdentity,
            currentSupabaseUserId: () => first().localDataIdentity.userId,
          ),
          cursors: CursorManager(first()),
          storedResetGeneration: () async => 0,
          blobStore: adapter().createPresignedS3BlobStore(),
        );
        expect(
          (await reloaded.pullPhase(
            RuntimeV2SyncPhase.parents,
            await reloaded.capturePullHorizon(),
          )).quarantined,
          isEmpty,
        );
        final aliases = await first()
            .select(first().runtimeV2SyncAliases)
            .get();
        expect(
          aliases.any((alias) => alias.remoteSyncId == legacyHead),
          isTrue,
        );
        expect(
          aliases.any((alias) => alias.remoteSyncId == legacyFile),
          isTrue,
        );
      },
    );
  }

  for (final reverse in [false, true]) {
    test('name-only stock match remains independent order=$reverse', () async {
      final local = DriftSkillRepository(first());
      await local.importPackage(
        stock().copyWith(body: 'Unrelated user instructions'),
        provenance: SkillProvenance.user,
      );
      await DriftSkillRepository(
        second(),
      ).syncBundled({'shared-stock': stock()});
      if (reverse) {
        await secondSync().pushPending();
        await firstSync().pushPending();
      } else {
        await firstSync().pushPending();
        await secondSync().pushPending();
      }
      for (var round = 0; round < 3; round++) {
        await firstSync().pull();
        await firstSync().pushPending();
        await secondSync().pull();
        await secondSync().pushPending();
      }
      for (final db in [first(), second()]) {
        final rows = await db.select(db.agentSkills).get();
        expect(rows, hasLength(2));
        expect(rows.map((row) => row.body).toSet(), {
          'Stock instructions',
          'Unrelated user instructions',
        });
        expect(rows.map((row) => row.syncId).toSet(), hasLength(2));
        expect(rows.map((row) => row.name).toSet(), hasLength(2));
      }
    });
  }

  test('view and use counters never create synced content intent', () async {
    final repository = DriftSkillRepository(first());
    await repository.syncBundled({'shared-stock': stock()});
    await firstSync().pushPending();
    final before = await first().select(first().agentSkills).getSingle();

    await repository.recordView('shared-stock');
    await repository.recordUse('shared-stock');

    final after = await first().select(first().agentSkills).getSingle();
    expect(after.viewCount, before.viewCount + 1);
    expect(after.useCount, before.useCount + 1);
    expect(after.localRevision, before.localRevision);
    expect(after.updatedAt, before.updatedAt);
    expect(after.pendingSync, isFalse);
    expect(await firstSync().pushPending(), 0);
  });

  test(
    'historical random bundled parent alias survives reload before child pull',
    () async {
      final repository = DriftSkillRepository(second());
      await repository.syncBundled({'shared-stock': stock()});
      await secondSync().pushPending();
      final head = await second().select(second().agentSkills).getSingle();
      final support = await second()
          .select(second().agentSkillFiles)
          .getSingle();
      const legacyHead = 'cf833cbb-993b-4b43-9e45-9f2202c25ac1';
      const legacyFile = 'cf833cbb-993b-4b43-9e45-9f2202c25ac2';
      final owner = second().localDataIdentity.userId!;
      final editTime = DateTime.utc(2030);

      Future<void> seed(
        String table,
        String id,
        Map<String, Object?> payload, {
        String? parent,
      }) async {
        final encrypted = await encryption().encryptJson(
          payload,
          context: SyncCiphertextContext(
            ownerUserId: owner,
            recordType: table,
            recordId: id,
            revision: 1,
          ),
        );
        await adapter().from(table).upsert({
          'user_id': owner,
          'sync_id': id,
          'encrypted_data': encrypted.encryptedContent,
          'nonce': encrypted.nonce,
          'revision': 1,
          'base_revision': -1,
          'is_deleted': false,
          'skill_sync_id': ?parent,
        });
      }

      await seed(
        'sync_agent_skills',
        legacyHead,
        RuntimeV2SyncPayload.skill(
          name: head.name,
          category: head.category,
          description: head.description,
          frontmatterJson: head.frontmatterJson,
          body: head.body,
          provenance: head.provenance,
          state: head.state,
          pinned: head.pinned,
          contentHash: head.contentHash,
          bundledKey: head.bundledKey,
          bundledVersion: head.bundledVersion,
          bundledContentHash: head.bundledContentHash,
          bundledUpdateAvailable: head.bundledUpdateAvailable,
          createdBy: head.createdBy,
          updatedBy: head.updatedBy,
          createdAt: head.createdAt,
          updatedAt: editTime,
          archivedAt: null,
        ),
      );
      final heads = await secondSync().pullPhase(
        RuntimeV2SyncPhase.parents,
        await secondSync().capturePullHorizon(),
      );
      expect(heads.quarantined, isEmpty);
      expect(
        (await second().select(second().runtimeV2SyncAliases).get()).any(
          (row) =>
              row.remoteSyncId == legacyHead && row.localEntityId == head.id,
        ),
        isTrue,
      );

      // Reconstruct the service before the old identity's child arrives. Routing
      // is a persisted fact, not a mutable repository or service cache.
      final reloaded = RuntimeV2SyncService(
        db: second(),
        encryption: encryption(),
        supabase: adapter(),
        cursors: CursorManager(second()),
        storedResetGeneration: () async => 0,
        ownershipGuard: SyncIdentityGuard(
          identity: second().localDataIdentity,
          currentSupabaseUserId: () => owner,
        ),
      );
      await seed(
        'sync_agent_skill_files',
        legacyFile,
        RuntimeV2SyncPayload.skillFile(
          skillSyncId: legacyHead,
          path: support.path,
          kind: support.kind,
          content: support.content,
          isBinary: support.isBinary,
          sizeBytes: support.sizeBytes,
          contentHash: support.contentHash,
          createdAt: support.createdAt,
          updatedAt: editTime,
        ),
        parent: legacyHead,
      );
      final files = await reloaded.pullPhase(
        RuntimeV2SyncPhase.parents,
        await reloaded.capturePullHorizon(),
      );
      expect(files.quarantined, isEmpty);
      final received = await second()
          .select(second().agentSkillFiles)
          .getSingle();
      expect(received.skillId, head.id);
      expect(received.syncId, support.syncId);
      expect(await second().select(second().agentSkills).get(), hasLength(1));
      expect(
        (await second().select(second().runtimeV2SyncAliases).get()).any(
          (row) =>
              row.remoteSyncId == legacyFile && row.localEntityId == support.id,
        ),
        isTrue,
      );
      await reloaded.pushPending();

      final third = AppDatabase.forTesting(
        NativeDatabase.memory(),
        localDataIdentity: second().localDataIdentity,
      );
      addTearDown(third.close);
      final thirdSync = RuntimeV2SyncService(
        db: third,
        encryption: encryption(),
        supabase: adapter(),
        cursors: CursorManager(third),
        storedResetGeneration: () async => 0,
        ownershipGuard: SyncIdentityGuard(
          identity: third.localDataIdentity,
          currentSupabaseUserId: () => owner,
        ),
      );
      final reconstructed = await thirdSync.pullPhase(
        RuntimeV2SyncPhase.parents,
        await thirdSync.capturePullHorizon(),
      );
      expect(reconstructed.quarantined, isEmpty);
      expect(await third.select(third.agentSkills).get(), hasLength(1));
      expect(await third.select(third.agentSkillFiles).get(), hasLength(1));
    },
  );
}
