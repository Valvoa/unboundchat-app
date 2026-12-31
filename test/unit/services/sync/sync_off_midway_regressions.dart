// SPDX-License-Identifier: MIT
part of 'new_chat_behind_skills_sync_test.dart';

final class _TempPaths extends Fake
    with MockPlatformInterfaceMixin
    implements PathProviderPlatform {
  _TempPaths(this.root);
  final String root;

  @override
  Future<String?> getApplicationSupportPath() async => root;
  @override
  Future<String?> getApplicationDocumentsPath() async => root;
  @override
  Future<String?> getApplicationCachePath() async => root;
  @override
  Future<String?> getTemporaryPath() async => root;
}

final _pushModes = [
  ('full sync', (_Device d) => d.service.sync()),
  ('quick push', (_Device d) => d.service.pushOnly()),
];

/// One chat already on the server and deleted here, two new ones behind it.
Future<({_Device d, String deleted, List<SyncQueueData> before})>
_threeWaiting() async {
  final d = await _Device.create();
  addTearDown(d.close);
  await d.server.newClient(userId: _owner).writeProfile({
    'encryption_salt': 'fixture-salt',
  });
  final old = await d.writeChat('Deleted here');
  expect((await d.service.sync()).success, isTrue);
  await d.writeChat('First');
  await d.writeChat('Second');
  final deleted = await d.deleteChat(old);
  d
    ..chatWrites.clear()
    ..announcements.clear()
    ..profileMarks = 0;
  return (d: d, deleted: deleted!, before: await d.queued());
}

/// Whatever is still queued looks exactly as it did before the cycle.
Future<void> _expectOnlyFirstLeft(
  _Device d,
  List<SyncQueueData> before,
  String deleted,
) async {
  expect(d.chatWrites, hasLength(1));
  final after = await d.queued();
  expect(after, hasLength(before.length - 1));
  expect(before, containsAll(after));
  expect(after.map((row) => row.operation), contains(SyncOperation.delete));
  expect(d.stored(SyncEntityType.conversation, deleted)!.isDeleted, isFalse);
}

void _registerSyncOffMidwayRegressions() {
  for (final (mode, run) in _pushModes) {
    test('$mode: off during one row leaves the rest untouched', () async {
      final (:d, :deleted, :before) = await _threeWaiting();
      final marked = d.service.currentStatus.lastSyncTime;
      final progress = <SyncStatus>[];
      final listening = d.service.statusStream.listen(progress.add);
      addTearDown(listening.cancel);
      d.onChatWrite = () => d.syncOn = false;

      final result = await run(d);
      await pumpEventQueue();

      await _expectOnlyFirstLeft(d, before, deleted);
      expect(result.success, isFalse);
      expect(d.service.currentStatus.state, SyncState.disabled);
      expect(progress.last.state, SyncState.disabled);
      expect(d.service.isSyncing, isFalse);
      expect(d.profileMarks, 0);
      expect(d.service.currentStatus.lastSyncTime, anyOf(isNull, marked));
      expect(d.announcements, isEmpty);

      d
        ..syncOn = true
        ..onChatWrite = null;
      expect((await d.service.sync()).success, isTrue);
      expect(await d.queued(), isEmpty);
      expect(d.stored(SyncEntityType.conversation, deleted)!.isDeleted, isTrue);
      expect(d.service.currentStatus.state, SyncState.idle);
      expect(d.profileMarks, 1);
    });

    test('$mode: one failed read stops it, the next cycle goes on', () async {
      final (:d, :deleted, :before) = await _threeWaiting();
      d.onChatWrite = () => d.onConsentRead = () {
        d.onConsentRead = null;
        throw StateError('fixture keyring');
      };

      final result = await run(d);

      await _expectOnlyFirstLeft(d, before, deleted);
      expect(result.success, isFalse);
      expect(d.service.currentStatus.state, SyncState.error);
      expect(d.service.currentStatus.reason, SyncStatusReason.fullSyncFailed);
      expect(d.service.isSyncing, isFalse);
      expect(d.profileMarks, 0);

      d.onChatWrite = null;
      expect((await run(d)).success, isTrue);
      expect(await d.queued(), isEmpty);
      expect(d.stored(SyncEntityType.conversation, deleted)!.isDeleted, isTrue);
    });

    test('$mode: an account without a stored choice sends all', () async {
      final (:d, :deleted, before: _) = await _threeWaiting();
      d.syncOn = null;

      expect((await run(d)).success, isTrue);

      expect(await d.queued(), isEmpty);
      expect(d.stored(SyncEntityType.conversation, deleted)!.isDeleted, isTrue);
    });

    test('$mode: off and on again leaves nothing hanging', () async {
      final (:d, :deleted, before: _) = await _threeWaiting();
      d.onChatWrite = () => d.syncOn = false;
      final stopped = run(d);
      while (d.syncOn ?? true) {
        await pumpEventQueue(times: 1);
      }
      d
        ..syncOn = true
        ..onChatWrite = null;

      await stopped;
      expect(d.service.isSyncing, isFalse);
      expect((await run(d)).success, isTrue);

      expect(await d.queued(), isEmpty);
      expect(d.stored(SyncEntityType.conversation, deleted)!.isDeleted, isTrue);
    });
  }

  // Quick push never touches files.
  for (final (mode, run) in [
    ('full sync', (_Device d) => d.service.sync()),
    (
      'notice',
      (_Device d) async {
        await d.subscribe();
        final other = await _Device.create(server: d.server);
        addTearDown(other.close);
        await other.writeChat('From elsewhere');
        await other.service.pushOnly();
        await d.settle();
      },
    ),
  ]) {
    test('$mode: off while the file list is read starts no file', () async {
      final d = await _Device.withTwoFiles();
      d.adapter.onSelectQuery = (table, columns, _, _) {
        if (table == 'sync_attachments' && columns == 'sync_id, updated_at') {
          d.syncOn = false;
        }
      };

      await run(d);

      expect(d.syncOn, isFalse);
      expect(d.uploads, 0);
      await d.expectStoppedThenFinish(filesUp: 0);
    });

    test('$mode: off during the first file starts no second', () async {
      final d = await _Device.withTwoFiles();
      d.onRequest = (_, name) {
        if (name == 'sign-upload') d.syncOn = false;
      };

      await run(d);

      expect(d.uploads, 1);
      await d.expectStoppedThenFinish(filesUp: 1);
    });

    test('$mode: files of an account without a stored choice go', () async {
      final d = await _Device.withTwoFiles();
      d.syncOn = null;

      await run(d);

      expect(d.uploads, 2);
      expect(await d.filesUploaded(), 2);
    });
  }

  for (final inTime in [true, false]) {
    test('deleting the files waits for the one being sent '
        'inTime=$inTime', () async {
      final d = await _Device.withTwoFiles();
      final saved = <bool>[];
      when(() => d.auth.setAttachmentSyncEnabled(any())).thenAnswer(
        (call) async => saved.add(call.positionalArguments.single as bool),
      );
      when(
        d.auth.captureAccountOperationAuthority,
      ).thenAnswer((_) => TestAccountAuthority());
      final container = ProviderContainer(
        overrides: [
          localDataIdentityProvider.overrideWithBuild(
            (_, _) => d.db.localDataIdentity,
          ),
          syncAuthProvider.overrideWithValue(d.auth),
          syncServiceProvider.overrideWithValue(d.service),
          attachmentSyncServiceProvider.overrideWithValue(d.files),
        ],
      );
      addTearDown(container.dispose);
      final sending = Completer<void>();
      final slow = Completer<void>();
      d.onRequest = (_, name) async {
        if (name != 'sign-upload' || sending.isCompleted) return;
        sending.complete();
        await slow.future;
      };
      final cycle = d.service.sync();
      await sending.future;

      final deleting = container
          .read(settingsPrivacyControllerProvider.notifier)
          .setAttachmentSyncEnabled(false);
      if (inTime) {
        await pumpEventQueue();
        slow.complete();
      }
      final result = await deleting;
      if (!inTime) slow.complete();
      await cycle;
      await d.settle();

      expect(result.success, inTime);
      expect(saved, inTime ? [false] : isEmpty);
      expect(d.service.attachmentSyncEnabled, !inTime);
      expect(d.service.isSyncing, isFalse);
      if (!inTime) {
        // Still on, so the rest goes up as before.
        expect((await d.service.sync()).success, isTrue);
        expect(d.uploads, 2);
        return;
      }
      expect(d.uploads, 1);
      expect(result.deletedCount, 1);
      final file = await (d.db.select(
        d.db.attachments,
      )..where((row) => row.fileName.equals('one.bin'))).getSingle();
      expect(
        d.stored(SyncEntityType.attachment, file.syncId!)!.isDeleted,
        isTrue,
      );
      expect(await d.blobs.listObjectKeys(prefix: '$_owner/'), isEmpty);
    });
  }

  test('off during one read marker keeps the next one here', () async {
    final d = await _Device.create();
    addTearDown(d.close);
    final chats = [await d.writeChat('One'), await d.writeChat('Two')];
    expect((await d.service.sync()).success, isTrue);
    final sent = await d.revisions();
    d.syncOn = false;
    for (final chat in chats) {
      await d.service.syncLastReadAt(chat, readAt: DateTime.utc(2030));
    }
    expect(await d.revisions(), sent);
    d
      ..syncOn = true
      ..onChatWrite = (() => d.syncOn = false)
      ..adapter.beforeUpdate = (table) {
        if (table == 'sync_conversations') d.syncOn = false;
      };

    final result = await d.service.sync();

    expect(result.success, isFalse);
    final midway = await d.revisions();
    expect([
      for (var i = 0; i < 2; i++) midway[i] - sent[i],
    ], unorderedEquals([0, 1]));
    expect(d.service.currentStatus.state, SyncState.disabled);

    d
      ..syncOn = true
      ..onChatWrite = null
      ..adapter.beforeUpdate = null;
    await d.service.sync();
    expect(await d.revisions(), [for (final before in sent) before + 1]);
  });

  test('one failed read between read markers is no success', () async {
    final d = await _Device.create();
    addTearDown(d.close);
    final chats = [await d.writeChat('One'), await d.writeChat('Two')];
    expect((await d.service.sync()).success, isTrue);
    d.syncOn = false;
    for (final chat in chats) {
      await d.service.syncLastReadAt(chat, readAt: DateTime.utc(2030));
    }
    d
      ..syncOn = true
      ..onChatWrite = () => d.onConsentRead = () {
        d.onConsentRead = null;
        throw StateError('fixture keyring');
      };

    expect((await d.service.sync()).success, isFalse);
    expect(d.service.currentStatus.state, SyncState.error);

    d.onChatWrite = null;
    expect((await d.service.sync()).success, isTrue);
  });

  for (final bumped in [false, true]) {
    test('quick push: off ${bumped ? 'during' : 'just before'} the version '
        'bump does not end as complete', () async {
      final d = await _Device.create();
      addTearDown(d.close);
      await d.writeChat('Only one');
      if (bumped) {
        d.onRequest = (_, name) {
          if (name == 'increment_sync_version') d.syncOn = false;
        };
      } else {
        d.repairCount.onRead = () => d.syncOn = false;
      }

      final result = await d.service.pushOnly();

      expect(await d.queued(), isEmpty);
      expect(result.success, isFalse);
      expect(d.announcements, hasLength(bumped ? 1 : 0));
      expect(d.service.currentStatus.state, SyncState.disabled);
      expect(d.service.currentStatus.lastSyncTime, isNull);
      expect(d.service.isSyncing, isFalse);
    });
  }

  test('off while a workspace file is prepared does not send it', () async {
    final root = Directory.systemTemp.createTempSync('sync_off_workspace_');
    addTearDown(() => root.deleteSync(recursive: true));
    final d = await _Device.create();
    addTearDown(d.close);
    final paths = d.workspace = WorkspaceStoragePaths(root);
    final store = DriftWorkspaceFileStore(
      d.db,
      paths,
      legacyProjects: LegacyProjectMountBackend(
        ProjectRepository(d.db, workspaceStorage: () async => paths),
      ),
    );
    await store.writeText(
      const WorkspaceScopeBinding(),
      WorkspacePath.parse('/home/notes.md'),
      'fixture',
      actor: WorkspaceActor.user,
    );
    final before = await d.db.select(d.db.workspaceFiles).getSingle();
    d.onRequest = (operation, table) {
      if (table == 'sync_workspace_files') d.syncOn = false;
    };

    expect((await d.service.pushOnly()).success, isFalse);

    expect(d.syncOn, isFalse);
    expect(d.uploads, 0);
    expect(await d.db.select(d.db.workspaceFiles).getSingle(), before);
    expect(d.service.currentStatus.state, SyncState.disabled);
    expect(d.service.isSyncing, isFalse);

    d
      ..syncOn = true
      ..onRequest = null;
    expect((await d.service.pushOnly()).success, isTrue);
    expect(d.uploads, 1);
    expect(
      (await d.db.select(d.db.workspaceFiles).getSingle()).pendingSync,
      isFalse,
    );
  });
}

extension on _Device {
  Future<List<SyncQueueData>> queued() => db.select(db.syncQueue).get();

  /// Server revisions of the chats, in the order they were written.
  Future<List<int>> revisions() async => [
    for (final chat in await db.select(db.conversations).get())
      stored(SyncEntityType.conversation, chat.syncId!)!.revision,
  ];

  Future<int> filesUploaded() async {
    final files = await db.select(db.attachments).get();
    return files.where((file) {
      final id = file.syncId;
      return id != null && stored(SyncEntityType.attachment, id) != null;
    }).length;
  }

  Future<void> expectStoppedThenFinish({required int filesUp}) async {
    expect(await filesUploaded(), filesUp);
    expect(service.currentStatus.state, SyncState.disabled);
    expect(service.isSyncing, isFalse);

    syncOn = true;
    onRequest = null;
    adapter.onSelectQuery = null;
    expect((await service.sync()).success, isTrue);
    expect(await filesUploaded(), 2);
    expect(uploads, 2);
    expect(service.currentStatus.state, SyncState.idle);
  }
}
