// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/sync/sync_encryption_service.dart';

import '../../helpers/fake_sync_server.dart';
import '../../helpers/sync_fixtures.dart';

/// Steps forward by one second on each call so server_updated_at values
/// are deterministic and ordered. Tests that don't care about ordering
/// can use the default `DateTime.now` clock by omitting the override.
DateTime Function() _tickingClock({DateTime? start}) {
  var current = start ?? DateTime.utc(2026, 1, 1, 12);
  return () {
    final next = current;
    current = current.add(const Duration(seconds: 1));
    return next;
  };
}

void main() {
  setUp(() {
    resetStubRowSequence();
  });

  test('default server rejects writes without sync entitlement', () async {
    final server = FakeSyncServer(now: _tickingClock());
    final client = server.newClient(userId: 'alice');

    await expectLater(
      client.push(type: SyncEntityType.folder, batch: [buildEncryptedRow()]),
      throwsA(
        isA<FakePostgrestException>()
            .having((error) => error.code, 'code', '42501')
            .having(
              (error) => error.message,
              'message',
              'new row violates row-level security policy',
            ),
      ),
    );
  });

  group('FakeSyncServer push/pull basics', () {
    late FakeSyncServer server;
    late FakeSyncServerClient client;

    setUp(() {
      server = FakeSyncServer.entitled(now: _tickingClock());
      client = server.newClient(userId: 'alice');
    });

    test('push then pull on same client returns the row', () async {
      final row = buildEncryptedRow(content: 'one');

      final pushed = await client.push(
        type: SyncEntityType.folder,
        batch: [row],
      );
      expect(pushed.acceptedSyncIds, [row.syncId]);
      expect(pushed.rejected, isEmpty);

      final pulled = await client.pull(type: SyncEntityType.folder);
      expect(pulled.rows, hasLength(1));
      expect(pulled.rows.first.syncId, row.syncId);
      expect(pulled.rows.first.encryptedContent, row.encryptedContent);
      expect(pulled.newCursor, pulled.rows.first.serverUpdatedAt);
      expect(pulled.reachedEnd, isTrue);
    });

    test('push on one client, pull on a sibling client sees the row', () async {
      final sibling = server.newClient(userId: 'alice');
      await client.push(
        type: SyncEntityType.folder,
        batch: [buildEncryptedRow()],
      );

      final pulled = await sibling.pull(type: SyncEntityType.folder);
      expect(pulled.rows, hasLength(1));
    });

    test('cursor advances strictly past returned rows', () async {
      final r1 = buildEncryptedRow();
      final r2 = buildEncryptedRow();
      await client.push(type: SyncEntityType.folder, batch: [r1]);
      await client.push(type: SyncEntityType.folder, batch: [r2]);

      final first = await client.pull(type: SyncEntityType.folder);
      expect(first.rows.map((r) => r.syncId), [r1.syncId, r2.syncId]);

      final second = await client.pull(
        type: SyncEntityType.folder,
        since: first.newCursor,
      );
      expect(second.rows, isEmpty);
      expect(second.newCursor, first.newCursor);
    });

    test(
      'pull with stale cursor below row timestamps returns the row',
      () async {
        await client.push(
          type: SyncEntityType.folder,
          batch: [buildEncryptedRow()],
        );
        final ancient = DateTime.utc(2020, 1, 1);
        final pulled = await client.pull(
          type: SyncEntityType.folder,
          since: ancient,
        );
        expect(pulled.rows, hasLength(1));
      },
    );

    test('empty pull does not move the cursor', () async {
      final since = DateTime.utc(2026, 1, 1, 12);
      final pulled = await client.pull(
        type: SyncEntityType.folder,
        since: since,
      );
      expect(pulled.rows, isEmpty);
      expect(pulled.newCursor, since);
    });

    test(
      'limit caps the batch and reachedEnd reflects remaining work',
      () async {
        final rows = [
          for (var i = 0; i < 5; i++) buildEncryptedRow(content: 'r$i'),
        ];
        for (final row in rows) {
          await client.push(type: SyncEntityType.folder, batch: [row]);
        }

        final firstPage = await client.pull(
          type: SyncEntityType.folder,
          limit: 2,
        );
        expect(firstPage.rows, hasLength(2));
        expect(firstPage.reachedEnd, isFalse);

        final secondPage = await client.pull(
          type: SyncEntityType.folder,
          since: firstPage.newCursor,
          limit: 10,
        );
        expect(secondPage.rows, hasLength(3));
        expect(secondPage.reachedEnd, isTrue);
      },
    );
  });

  group('FakeSyncServer entity table coverage', () {
    late FakeSyncServer server;
    late FakeSyncServerClient client;

    setUp(() {
      server = FakeSyncServer.entitled(now: _tickingClock());
      client = server.newClient(userId: 'alice');
    });

    Future<void> seedConversationParent(String syncId) async {
      await client.push(
        type: SyncEntityType.conversation,
        batch: [buildEncryptedRow(syncId: syncId)],
      );
    }

    Future<void> seedMessageParent(String syncId) async {
      await seedConversationParent('conv-for-$syncId');
      await client.push(
        type: SyncEntityType.message,
        batch: [
          buildEncryptedRow(syncId: syncId, parentSyncId: 'conv-for-$syncId'),
        ],
      );
    }

    for (final type in SyncEntityType.values) {
      test('push+pull happy path for ${type.wireName}', () async {
        String? parent;
        if (type == SyncEntityType.message || type == SyncEntityType.toolData) {
          parent = 'conv-${type.wireName}';
          await seedConversationParent(parent);
        } else if (type == SyncEntityType.attachment) {
          parent = 'msg-${type.wireName}';
          await seedMessageParent(parent);
        }

        final row = buildEncryptedRow(parentSyncId: parent, baseRevision: -1);
        final pushed = await client.push(type: type, batch: [row]);
        expect(pushed.acceptedSyncIds, [row.syncId]);

        final pulled = await client.pull(type: type);
        expect(pulled.rows.any((r) => r.syncId == row.syncId), isTrue);
      });
    }

    test('cost event duplicate upsert is append-only no-op', () async {
      final row = buildEncryptedRow(
        syncId: 'cost-1',
        content: 'first cost payload',
      );
      final first = await client.push(
        type: SyncEntityType.costEvent,
        batch: [row],
      );
      expect(first.acceptedSyncIds, [row.syncId]);
      expect(server.syncVersion('alice'), 1);
      expect(server.committedHead('alice'), 1);

      final duplicate = buildEncryptedRow(
        syncId: 'cost-1',
        content: 'different cost payload',
        revision: 9,
      );
      final second = await client.push(
        type: SyncEntityType.costEvent,
        batch: [duplicate],
      );
      expect(second.acceptedSyncIds, [row.syncId]);
      expect(server.syncVersion('alice'), 1);
      expect(server.committedHead('alice'), 1);

      final stored = server.findRow(
        userId: 'alice',
        type: SyncEntityType.costEvent,
        syncId: 'cost-1',
      );
      expect(stored!.encryptedContent, row.encryptedContent);
      expect(stored.revision, row.revision);
    });
  });

  group('FakeSyncServer cursor v2', () {
    late FakeSyncServer server;
    late FakeSyncServerClient client;

    setUp(() {
      server = FakeSyncServer.entitled(now: _tickingClock());
      client = server.newClient(userId: 'alice');
    });

    test('accepted tracked rows allocate in order; no-ops and attachments '
        'do not', () async {
      final folders = [
        buildEncryptedRow(syncId: 'folder-a'),
        buildEncryptedRow(syncId: 'folder-b'),
        buildEncryptedRow(syncId: 'folder-c'),
      ];
      await client.push(type: SyncEntityType.folder, batch: folders);

      expect(
        folders.map(
          (row) => server
              .findRow(
                userId: 'alice',
                type: SyncEntityType.folder,
                syncId: row.syncId,
              )!
              .changeSeq,
        ),
        [1, 2, 3],
      );
      expect(server.committedHead('alice'), 3);

      final rejected = await client.push(
        type: SyncEntityType.message,
        batch: [
          buildEncryptedRow(
            syncId: 'orphan-message',
            parentSyncId: 'missing-conversation',
          ),
        ],
      );
      expect(rejected.rejected.single.reason, RejectionReason.fkMissing);
      expect(server.committedHead('alice'), 3);

      await client.push(
        type: SyncEntityType.conversation,
        batch: [buildEncryptedRow(syncId: 'conversation-parent')],
      );
      await client.push(
        type: SyncEntityType.message,
        batch: [
          buildEncryptedRow(
            syncId: 'message-parent',
            parentSyncId: 'conversation-parent',
          ),
        ],
      );
      final headBeforeAttachment = server.committedHead('alice');
      await client.push(
        type: SyncEntityType.attachment,
        batch: [
          buildEncryptedRow(
            syncId: 'attachment-a',
            parentSyncId: 'message-parent',
          ),
        ],
      );
      expect(server.committedHead('alice'), headBeforeAttachment);
      expect(
        server
            .findRow(
              userId: 'alice',
              type: SyncEntityType.attachment,
              syncId: 'attachment-a',
            )!
            .changeSeq,
        0,
      );
    });

    test('one per-user sequence is shared across tracked tables', () async {
      await client.push(
        type: SyncEntityType.folder,
        batch: [buildEncryptedRow(syncId: 'folder')],
      );
      await client.push(
        type: SyncEntityType.conversation,
        batch: [buildEncryptedRow(syncId: 'conversation')],
      );

      final folder = server.findRow(
        userId: 'alice',
        type: SyncEntityType.folder,
        syncId: 'folder',
      );
      final conversation = server.findRow(
        userId: 'alice',
        type: SyncEntityType.conversation,
        syncId: 'conversation',
      );
      expect(folder!.changeSeq, 1);
      expect(conversation!.changeSeq, folder.changeSeq + 1);
      expect(server.committedHead('alice'), conversation.changeSeq);
    });

    test('cascade tombstones allocate for tracked children only', () async {
      await client.push(
        type: SyncEntityType.conversation,
        batch: [buildEncryptedRow(syncId: 'conversation')],
      );
      await client.push(
        type: SyncEntityType.message,
        batch: [
          buildEncryptedRow(syncId: 'message', parentSyncId: 'conversation'),
        ],
      );
      await client.push(
        type: SyncEntityType.toolData,
        batch: [
          buildEncryptedRow(syncId: 'tool', parentSyncId: 'conversation'),
        ],
      );
      await client.push(
        type: SyncEntityType.agentMemory,
        batch: [
          buildEncryptedRow(syncId: 'memory', parentSyncId: 'conversation'),
        ],
      );
      await client.push(
        type: SyncEntityType.attachment,
        batch: [
          buildEncryptedRow(syncId: 'attachment', parentSyncId: 'message'),
        ],
      );

      await client.push(
        type: SyncEntityType.conversation,
        batch: [
          EncryptedRow(
            syncId: 'conversation',
            encryptedContent: '',
            nonce: '',
            isDeleted: true,
            revision: 2,
            baseRevision: 1,
          ),
        ],
      );

      expect(server.committedHead('alice'), 8);
      expect(
        server
            .findRow(
              userId: 'alice',
              type: SyncEntityType.conversation,
              syncId: 'conversation',
            )!
            .changeSeq,
        5,
      );
      expect(
        server
            .findRow(
              userId: 'alice',
              type: SyncEntityType.message,
              syncId: 'message',
            )!
            .changeSeq,
        6,
      );
      expect(
        server
            .findRow(
              userId: 'alice',
              type: SyncEntityType.toolData,
              syncId: 'tool',
            )!
            .changeSeq,
        7,
      );
      expect(
        server
            .findRow(
              userId: 'alice',
              type: SyncEntityType.agentMemory,
              syncId: 'memory',
            )!
            .changeSeq,
        8,
      );
      expect(
        server
            .findRow(
              userId: 'alice',
              type: SyncEntityType.attachment,
              syncId: 'attachment',
            )!
            .changeSeq,
        0,
      );
    });

    test(
      'horizon returns v2 heads and uses the RPC auth error shape',
      () async {
        await client.push(
          type: SyncEntityType.folder,
          batch: [buildEncryptedRow(), buildEncryptedRow()],
        );

        expect(await client.getSyncChangeHorizon(), {
          'protocol_version': 2,
          'committed_head': 2,
          'backfill_head': 2,
        });

        client.expireSession();
        await expectLater(
          client.getSyncChangeHorizon(),
          throwsA(
            isA<FakePostgrestException>()
                .having((error) => error.code, 'code', '42501')
                .having(
                  (error) => error.message,
                  'message',
                  'AUTHENTICATION_REQUIRED',
                ),
          ),
        );
      },
    );

    test('pullV2 is bounded to the captured horizon', () async {
      await client.push(
        type: SyncEntityType.folder,
        batch: [
          buildEncryptedRow(syncId: 'first'),
          buildEncryptedRow(syncId: 'second'),
        ],
      );
      final horizon = await client.getSyncChangeHorizon();
      final capturedHead = horizon['committed_head']! as int;

      await client.push(
        type: SyncEntityType.folder,
        batch: [buildEncryptedRow(syncId: 'concurrent')],
      );

      final bounded = await client.pullV2(
        type: SyncEntityType.folder,
        lowerExclusive: 0,
        upperInclusive: capturedHead,
      );
      expect(bounded.rows.map((row) => row.syncId), ['first', 'second']);

      final strictLower = await client.pullV2(
        type: SyncEntityType.folder,
        lowerExclusive: 1,
        upperInclusive: capturedHead,
      );
      expect(strictLower.rows.map((row) => row.syncId), ['second']);
    });

    test(
      'bootstrap inventory is bounded, ordered, and metadata-only',
      () async {
        await client.push(
          type: SyncEntityType.folder,
          batch: [
            buildEncryptedRow(syncId: 'b'),
            buildEncryptedRow(syncId: 'a'),
          ],
        );
        server.forceRowChangeSeq(
          userId: 'alice',
          type: SyncEntityType.folder,
          syncId: 'a',
          changeSeq: 1,
        );
        await client.push(
          type: SyncEntityType.folder,
          batch: [buildEncryptedRow(syncId: 'after-horizon')],
        );

        final inventory = await client.bootstrapInventory(
          type: SyncEntityType.folder,
          upTo: 2,
        );

        expect(inventory.map((row) => row.syncId), ['a', 'b']);
        expect(inventory.map((row) => row.changeSeq), [1, 1]);
        expect(inventory.map((row) => row.toJson().keys.toSet()), [
          {'sync_id', 'revision', 'is_deleted', 'updated_at', 'change_seq'},
          {'sync_id', 'revision', 'is_deleted', 'updated_at', 'change_seq'},
        ]);
      },
    );
  });

  group('FakeSyncServer sync_version + realtime', () {
    test('push bumps sync_version by exactly one', () async {
      final server = FakeSyncServer.entitled(now: _tickingClock());
      final client = server.newClient(userId: 'alice');
      expect(await client.currentSyncVersion(), 0);
      await client.push(
        type: SyncEntityType.folder,
        batch: [buildEncryptedRow()],
      );
      expect(await client.currentSyncVersion(), 1);
    });

    test('rejected batch does not bump sync_version', () async {
      final server = FakeSyncServer.entitled(now: _tickingClock());
      final client = server.newClient(userId: 'alice');
      // Pushing a message without seeding the parent: rejected as fkMissing.
      final result = await client.push(
        type: SyncEntityType.message,
        batch: [buildEncryptedRow(parentSyncId: 'unknown-conv')],
      );
      expect(result.acceptedSyncIds, isEmpty);
      expect(result.rejected.single.reason, RejectionReason.fkMissing);
      expect(await client.currentSyncVersion(), 0);
    });

    test(
      'profileChanges fires on every push from any sibling client',
      () async {
        final server = FakeSyncServer.entitled(now: _tickingClock());
        final a = server.newClient(userId: 'alice');
        final b = server.newClient(userId: 'alice');

        final events = <ProfileChangeEvent>[];
        final sub = b.profileChanges().listen(events.add);

        await a.push(type: SyncEntityType.folder, batch: [buildEncryptedRow()]);
        await a.push(type: SyncEntityType.folder, batch: [buildEncryptedRow()]);

        // Wait for stream events to dispatch.
        await Future<void>.delayed(Duration.zero);
        await sub.cancel();

        expect(events.map((e) => e.newVersion), [1, 2]);
        expect(events.first.oldVersion, 0);
      },
    );

    test('distinct users do not see each other\'s realtime events', () async {
      final server = FakeSyncServer.entitled(now: _tickingClock());
      final alice = server.newClient(userId: 'alice');
      final bob = server.newClient(userId: 'bob');

      final aliceEvents = <ProfileChangeEvent>[];
      final bobEvents = <ProfileChangeEvent>[];
      final s1 = alice.profileChanges().listen(aliceEvents.add);
      final s2 = bob.profileChanges().listen(bobEvents.add);

      await alice.push(
        type: SyncEntityType.folder,
        batch: [buildEncryptedRow()],
      );
      await Future<void>.delayed(Duration.zero);

      expect(aliceEvents, hasLength(1));
      expect(bobEvents, isEmpty);
      expect(server.syncVersion('bob'), 0);

      await s1.cancel();
      await s2.cancel();
    });

    test('incrementSyncVersion advances version and uses RPC fallback '
        'when injected', () async {
      final server = FakeSyncServer.entitled(now: _tickingClock());
      final client = server.newClient(userId: 'alice');
      expect(await client.incrementSyncVersion(), 1);

      server.injectFailure(FakeFailure.rpcUnavailable);
      await expectLater(
        client.incrementSyncVersion(),
        throwsA(isA<FakeRpcUnavailableException>()),
      );
      // After the RPC failure clears, the next call works again.
      expect(await client.incrementSyncVersion(), 2);
    });
  });

  group('FakeSyncServer conflict + FK semantics', () {
    late FakeSyncServer server;
    late FakeSyncServerClient client;

    setUp(() {
      server = FakeSyncServer.entitled(now: _tickingClock());
      client = server.newClient(userId: 'alice');
    });

    Future<void> seedConversationAtRevision(EncryptedRow row) async {
      await client.push(type: SyncEntityType.conversation, batch: [row]);
      for (var baseRevision = 1; baseRevision < row.revision; baseRevision++) {
        await client.push(
          type: SyncEntityType.conversation,
          batch: [
            EncryptedRow(
              syncId: row.syncId,
              encryptedContent: row.encryptedContent,
              nonce: row.nonce,
              revision: baseRevision + 1,
              baseRevision: baseRevision,
            ),
          ],
        );
      }
    }

    test(
      'stale base is rejected even with a higher proposed revision',
      () async {
        final original = buildEncryptedRow(revision: 1);
        await client.push(type: SyncEntityType.conversation, batch: [original]);
        final acceptedUpdate = EncryptedRow(
          syncId: original.syncId,
          encryptedContent: 'device-b',
          nonce: 'device-b',
          revision: 2,
          baseRevision: 1,
        );
        await client.push(
          type: SyncEntityType.conversation,
          batch: [acceptedUpdate],
        );

        final stale = EncryptedRow(
          syncId: original.syncId,
          encryptedContent: 'stale-device-a',
          nonce: 'stale-device-a',
          revision: 99,
          baseRevision: 1,
        );
        // Production PostgREST surfaces the trigger conflict as a PT409 throw.
        await expectLater(
          client.push(type: SyncEntityType.conversation, batch: [stale]),
          throwsA(
            isA<FakePostgrestException>()
                .having((error) => error.code, 'code', 'PT409')
                .having(
                  (error) => error.message,
                  'message',
                  'SYNC_REVISION_CONFLICT',
                ),
          ),
        );

        final stored = server.findRow(
          userId: 'alice',
          type: SyncEntityType.conversation,
          syncId: original.syncId,
        );
        expect(stored?.encryptedContent, acceptedUpdate.encryptedContent);
        expect(stored?.revision, 2);
      },
    );

    test('matching base advances the server revision by one', () async {
      final original = buildEncryptedRow(revision: 5);
      await seedConversationAtRevision(original);
      final update = EncryptedRow(
        syncId: original.syncId,
        encryptedContent: 'updated',
        nonce: 'updated',
        revision: 50,
        baseRevision: 5,
      );

      final result = await client.push(
        type: SyncEntityType.conversation,
        batch: [update],
      );
      expect(result.acceptedSyncIds, [original.syncId]);
      final stored = server.findRow(
        userId: 'alice',
        type: SyncEntityType.conversation,
        syncId: original.syncId,
      );
      expect(stored?.encryptedContent, update.encryptedContent);
      expect(stored?.revision, 6);
    });

    test('delete tombstone requires the current server base', () async {
      final original = buildEncryptedRow(revision: 10);
      await seedConversationAtRevision(original);
      final tombstone = EncryptedRow(
        syncId: original.syncId,
        encryptedContent: '',
        nonce: '',
        isDeleted: true,
        revision: 11,
        baseRevision: 10,
      );
      final result = await client.push(
        type: SyncEntityType.conversation,
        batch: [tombstone],
      );
      expect(result.acceptedSyncIds, [original.syncId]);

      final stored = server.findRow(
        userId: 'alice',
        type: SyncEntityType.conversation,
        syncId: original.syncId,
      );
      expect(stored?.isDeleted, isTrue);
      expect(stored?.revision, 11);
    });

    test(
      'tombstone is sticky: later non-delete push does not resurrect',
      () async {
        final row = buildEncryptedRow(revision: 1);
        await client.push(type: SyncEntityType.conversation, batch: [row]);
        await client.push(
          type: SyncEntityType.conversation,
          batch: [
            EncryptedRow(
              syncId: row.syncId,
              encryptedContent: '',
              nonce: '',
              isDeleted: true,
              revision: 2,
              baseRevision: 1,
            ),
          ],
        );

        final resurrect = EncryptedRow(
          syncId: row.syncId,
          encryptedContent: 'resurrect',
          nonce: 'resurrect',
          revision: 99,
          baseRevision: 2,
        );
        // Production PostgREST surfaces resurrection conflicts as PT409 throws.
        await expectLater(
          client.push(type: SyncEntityType.conversation, batch: [resurrect]),
          throwsA(
            isA<FakePostgrestException>()
                .having((error) => error.code, 'code', 'PT409')
                .having(
                  (error) => error.message,
                  'message',
                  'SYNC_TOMBSTONE_CONFLICT',
                ),
          ),
        );

        final stored = server.findRow(
          userId: 'alice',
          type: SyncEntityType.conversation,
          syncId: row.syncId,
        );
        expect(stored?.isDeleted, isTrue);
      },
    );

    test('message push without parent rejected as fkMissing', () async {
      final orphan = buildEncryptedRow(parentSyncId: 'no-such-conv');
      final result = await client.push(
        type: SyncEntityType.message,
        batch: [orphan],
      );
      expect(result.acceptedSyncIds, isEmpty);
      expect(result.rejected.single.reason, RejectionReason.fkMissing);
    });

    test('attachment requires its parent message to be present', () async {
      // Seed conversation first, then a message, then push an attachment.
      const convSyncId = 'c1';
      const msgSyncId = 'm1';
      await client.push(
        type: SyncEntityType.conversation,
        batch: [buildEncryptedRow(syncId: convSyncId)],
      );
      // Attachment without message → fkMissing.
      final orphan = buildEncryptedRow(parentSyncId: 'no-such-msg');
      final orphanResult = await client.push(
        type: SyncEntityType.attachment,
        batch: [orphan],
      );
      expect(orphanResult.rejected.single.reason, RejectionReason.fkMissing);

      // Now seed the message and re-push: success.
      await client.push(
        type: SyncEntityType.message,
        batch: [buildEncryptedRow(syncId: msgSyncId, parentSyncId: convSyncId)],
      );
      final good = buildEncryptedRow(parentSyncId: msgSyncId);
      final goodResult = await client.push(
        type: SyncEntityType.attachment,
        batch: [good],
      );
      expect(goodResult.acceptedSyncIds, [good.syncId]);
    });
  });

  group('FakeSyncServer failure injection', () {
    late FakeSyncServer server;
    late FakeSyncServerClient client;

    setUp(() {
      server = FakeSyncServer.entitled(now: _tickingClock());
      client = server.newClient(userId: 'alice');
    });

    test(
      'networkDropMidBatch throws and rolls back uncommitted rows',
      () async {
        final batch = [
          for (var i = 0; i < 6; i++) buildEncryptedRow(content: 'b$i'),
        ];
        server.injectFailure(FakeFailure.networkDropMidBatch);
        await expectLater(
          client.push(type: SyncEntityType.folder, batch: batch),
          throwsA(isA<FakeNetworkException>()),
        );
        // Production PostgREST statements roll back every row and sequence.
        expect(
          server.rowCount(userId: 'alice', type: SyncEntityType.folder),
          0,
        );
        // sync_version is NOT bumped because the push threw before the
        // bookkeeping step ran.
        expect(server.syncVersion('alice'), 0);
        expect(server.committedHead('alice'), 0);
      },
    );

    test('authExpired throws once, leaves session expired, '
        'refreshSession recovers', () async {
      server.injectFailure(FakeFailure.authExpired);
      await expectLater(
        client.push(type: SyncEntityType.folder, batch: [buildEncryptedRow()]),
        throwsA(
          isA<FakeAuthException>().having(
            (e) => e.code,
            'code',
            'refresh_token_not_found',
          ),
        ),
      );
      expect(client.isAuthenticated, isFalse);

      // Still expired without refresh — subsequent call throws too.
      await expectLater(
        client.push(type: SyncEntityType.folder, batch: [buildEncryptedRow()]),
        throwsA(isA<FakeAuthException>()),
      );

      await client.refreshSession();
      expect(client.isAuthenticated, isTrue);
      final ok = await client.push(
        type: SyncEntityType.folder,
        batch: [buildEncryptedRow()],
      );
      expect(ok.acceptedSyncIds, hasLength(1));
    });

    test('schemaVersionMismatch surfaces a typed exception', () async {
      server.injectFailure(FakeFailure.schemaVersionMismatch);
      await expectLater(
        client.push(type: SyncEntityType.folder, batch: [buildEncryptedRow()]),
        throwsA(isA<FakeSchemaMismatchException>()),
      );

      // Failure auto-clears: next push succeeds.
      final ok = await client.push(
        type: SyncEntityType.folder,
        batch: [buildEncryptedRow()],
      );
      expect(ok.acceptedSyncIds, hasLength(1));
    });

    test('postgrestForbidden surfaces an RLS-style exception', () async {
      server.injectFailure(FakeFailure.postgrestForbidden);
      await expectLater(
        client.push(type: SyncEntityType.folder, batch: [buildEncryptedRow()]),
        throwsA(
          isA<FakePostgrestException>().having((e) => e.code, 'code', '42501'),
        ),
      );
    });

    test(
      'realtimeDropped closes the next profileChanges subscription',
      () async {
        server.injectFailure(FakeFailure.realtimeDropped);
        final stream = client.profileChanges();
        final completer = Completer<void>();
        final sub = stream.listen((_) {}, onDone: completer.complete);
        // Closing happens in a microtask, so let it flush.
        await Future<void>.delayed(Duration.zero);
        await sub.cancel();
        expect(completer.isCompleted, isTrue);
      },
    );
  });

  group('FakeSyncServer concurrent pushes', () {
    test('two clients pushing distinct rows both serialize', () async {
      final server = FakeSyncServer.entitled(now: _tickingClock());
      final a = server.newClient(userId: 'alice');
      final b = server.newClient(userId: 'alice');

      final rowA = buildEncryptedRow(content: 'A');
      final rowB = buildEncryptedRow(content: 'B');

      final results = await Future.wait([
        a.push(type: SyncEntityType.folder, batch: [rowA]),
        b.push(type: SyncEntityType.folder, batch: [rowB]),
      ]);

      expect(results[0].acceptedSyncIds, [rowA.syncId]);
      expect(results[1].acceptedSyncIds, [rowB.syncId]);
      expect(server.syncVersion('alice'), 2);
      expect(server.rowCount(userId: 'alice', type: SyncEntityType.folder), 2);
    });

    test(
      'two clients based on the same revision preserve the first write',
      () async {
        final server = FakeSyncServer.entitled(now: _tickingClock());
        final a = server.newClient(userId: 'alice');
        final b = server.newClient(userId: 'alice');
        final original = buildEncryptedRow(revision: 1);
        await a.push(type: SyncEntityType.conversation, batch: [original]);

        final aUpdate = EncryptedRow(
          syncId: original.syncId,
          encryptedContent: 'A',
          nonce: 'A',
          revision: 2,
          baseRevision: 1,
        );
        final bUpdate = EncryptedRow(
          syncId: original.syncId,
          encryptedContent: 'B',
          nonce: 'B',
          revision: 2,
          baseRevision: 1,
        );
        final aResult = await a.push(
          type: SyncEntityType.conversation,
          batch: [aUpdate],
        );
        expect(aResult.acceptedSyncIds, [original.syncId]);
        // Production PostgREST surfaces the equal-base conflict as a PT409 throw.
        await expectLater(
          b.push(type: SyncEntityType.conversation, batch: [bUpdate]),
          throwsA(
            isA<FakePostgrestException>()
                .having((error) => error.code, 'code', 'PT409')
                .having(
                  (error) => error.message,
                  'message',
                  'SYNC_REVISION_CONFLICT',
                ),
          ),
        );

        final stored = server.findRow(
          userId: 'alice',
          type: SyncEntityType.conversation,
          syncId: original.syncId,
        );
        expect(stored?.encryptedContent, 'A');
        expect(stored?.revision, 2);
      },
    );
  });

  group('FakeSyncServer storage', () {
    late FakeSyncServer server;
    late FakeSyncServerClient client;

    setUp(() {
      server = FakeSyncServer.entitled(now: _tickingClock());
      client = server.newClient(userId: 'alice');
    });

    test('upload then download round-trips bytes', () async {
      final bytes = Uint8List.fromList([1, 2, 3, 4, 5]);
      await client.uploadAttachment('alice/a1/file.bin', bytes);
      final pulled = await client.downloadAttachment('alice/a1/file.bin');
      expect(pulled, equals(bytes));
    });

    test('download for missing path throws a typed not-found', () async {
      await expectLater(
        client.downloadAttachment('alice/missing/file.bin'),
        throwsA(
          isA<FakePostgrestException>().having((e) => e.code, 'code', '404'),
        ),
      );
    });

    test('list returns only paths matching the prefix', () async {
      await client.uploadAttachment(
        'alice/a1/file.bin',
        Uint8List.fromList([1]),
      );
      await client.uploadAttachment(
        'alice/a2/file.bin',
        Uint8List.fromList([2]),
      );
      await client.uploadAttachment(
        'alice/other/file.bin',
        Uint8List.fromList([3]),
      );

      final aPaths = await client.listAttachments('alice/a');
      expect(aPaths, hasLength(2));
      expect(aPaths, contains('alice/a1/file.bin'));
      expect(aPaths, contains('alice/a2/file.bin'));
    });

    test('remove deletes every listed path and ignores missing ones', () async {
      await client.uploadAttachment(
        'alice/a1/file.bin',
        Uint8List.fromList([1]),
      );
      await client.uploadAttachment(
        'alice/a2/file.bin',
        Uint8List.fromList([2]),
      );

      await client.removeAttachments([
        'alice/a1/file.bin',
        'alice/a2/file.bin',
        'alice/never-existed.bin',
      ]);
      expect(server.storageObject('alice', 'alice/a1/file.bin'), isNull);
      expect(server.storageObject('alice', 'alice/a2/file.bin'), isNull);
    });
  });

  group('FakeSyncServer auth surface', () {
    late FakeSyncServer server;
    late FakeSyncServerClient client;

    setUp(() {
      server = FakeSyncServer.entitled(now: _tickingClock());
      client = server.newClient(userId: 'alice');
    });

    test('expireSession blocks reads and writes until refresh', () async {
      client.expireSession();
      expect(client.isAuthenticated, isFalse);
      await expectLater(
        client.push(type: SyncEntityType.folder, batch: [buildEncryptedRow()]),
        throwsA(isA<FakeAuthException>()),
      );

      await client.refreshSession();
      expect(client.isAuthenticated, isTrue);
      final ok = await client.push(
        type: SyncEntityType.folder,
        batch: [buildEncryptedRow()],
      );
      expect(ok.acceptedSyncIds, hasLength(1));
    });

    test('authStateChanges emits on expire and on refresh', () async {
      final events = <FakeAuthEvent>[];
      final sub = client.authStateChanges().listen(events.add);

      client.expireSession();
      await client.refreshSession();
      await Future<void>.delayed(Duration.zero);
      await sub.cancel();

      expect(events.map((e) => e.kind), [
        FakeAuthEventKind.sessionExpired,
        FakeAuthEventKind.tokenRefreshed,
      ]);
    });
  });

  group('sync_fixtures encryption round-trip', () {
    test(
      'real-encryption row decrypts back to original conversation',
      () async {
        final enc = await initTestEncryption();
        final row = await buildEncryptedConversationRow(
          enc,
          title: 'My round-trip title',
        );
        final decoded = await enc.decryptConversation(
          EncryptedSyncData(
            encryptedContent: row.encryptedContent,
            nonce: row.nonce,
          ),
          context: SyncCiphertextContext(
            ownerUserId: 'user-abc',
            recordType: 'sync_conversations',
            recordId: row.syncId,
            revision: row.revision,
          ),
        );
        expect(decoded['title'], 'My round-trip title');
      },
    );

    test(
      'real-encryption message references the parent conversation',
      () async {
        final enc = await initTestEncryption();
        final row = await buildEncryptedMessageRow(
          enc,
          conversationSyncId: 'conv-1',
          content: 'Hi from the test',
        );
        expect(row.parentSyncId, 'conv-1');
        final decoded = await enc.decryptMessage(
          EncryptedSyncData(
            encryptedContent: row.encryptedContent,
            nonce: row.nonce,
          ),
          context: SyncCiphertextContext(
            ownerUserId: 'user-abc',
            recordType: 'sync_messages',
            recordId: row.syncId,
            revision: row.revision,
          ),
        );
        expect(decoded['content'], 'Hi from the test');
      },
    );
  });
}
