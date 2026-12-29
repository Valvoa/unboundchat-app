// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:drift/drift.dart' show Value;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart'
    show ConversationKind, SyncOperation;
import 'package:unboundchat/features/chat/data/repositories/conversation_repository_impl.dart';
import 'package:unboundchat/features/chat/domain/conversation_commands.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_channel_rename.dart';
import 'package:unboundchat/features/hermes/hermes_management_repository.dart';
import 'package:unboundchat/features/hermes/hermes_messenger.dart';
import 'package:unboundchat/services/sync/sync_identity_guard.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/sync/sync_queue_manager.dart';
import 'package:unboundchat/services/sync/sync_service.dart';

import '../../../helpers/test_database.dart';

void main() {
  late AppDatabase db;
  late ConversationRepositoryImpl localRepository;
  late DriftHermesMessengerRepository hermesRepository;
  late _FakeRemoteOperation lease;
  late _FakeRemoteRepository remote;
  late ConversationCommands commands;

  setUp(() {
    db = createTestDatabase();
    localRepository = ConversationRepositoryImpl(db);
    hermesRepository = DriftHermesMessengerRepository(
      db,
      now: () => DateTime.utc(2026, 9, 2),
    );
    lease = _FakeRemoteOperation();
    remote = _FakeRemoteRepository(lease);
    commands = KindAwareConversationCommands(
      localRepository: () => localRepository,
      hermesRepository: () => hermesRepository,
      hermesRenamer: () => LeasedHermesChannelRenamer(remote),
    );
  });

  tearDown(() => db.close());

  Future<HermesConversationBinding> bindHermes() =>
      hermesRepository.bindChannel(
        gatewayId: 'command-gateway',
        localDeviceId: 'command-device',
        channelId: 'command-channel',
        displayName: 'Hermes',
      );

  Future<Conversation> conversationOf(int id) => (db.select(
    db.conversations,
  )..where((row) => row.id.equals(id))).getSingle();

  Future<String> boundName() async =>
      (await db.select(db.hermesChannelBindings).get()).single.displayName;

  test('local read watermark cannot consume a later unseen update', () async {
    final local = await localRepository.createConversation(title: 'Local');
    final seen = DateTime.utc(2026, 9, 2);
    final unseen = seen.add(const Duration(seconds: 1));
    await (db.update(db.conversations)..where((row) => row.id.equals(local.id)))
        .write(ConversationsCompanion(updatedAt: Value(unseen)));
    await commands.markRead(
      local.id,
      kind: ConversationKind.local,
      readThrough: seen,
    );
    final row = await conversationOf(local.id);
    expect(row.lastReadAt?.toUtc(), seen);
    expect(row.updatedAt.isAfter(row.lastReadAt!), isTrue);
  });

  test('read watermark does not consume a later Hermes update', () async {
    final binding = await bindHermes();
    final earlier = DateTime.utc(2026, 9, 2);
    final later = earlier.add(const Duration(seconds: 1));
    await (db.update(db.conversations)
          ..where((row) => row.id.equals(binding.conversationId)))
        .write(ConversationsCompanion(updatedAt: Value(later)));
    await commands.markRead(
      binding.conversationId,
      kind: ConversationKind.hermesRelay,
      readThrough: earlier,
    );
    var row = await conversationOf(binding.conversationId);
    expect(row.updatedAt.isAfter(row.lastReadAt!), isTrue);
    await commands.markRead(
      binding.conversationId,
      kind: ConversationKind.hermesRelay,
      readThrough: later,
    );
    row = await conversationOf(binding.conversationId);
    expect(row.updatedAt.isAfter(row.lastReadAt!), isFalse);
    expect(await db.select(db.syncQueue).get(), isEmpty);
  });

  test('dispatches local and Hermes commands to their safe owners', () async {
    final local = await localRepository.createConversation(title: 'Local');
    final hermes = await bindHermes();

    await commands.rename(
      local.id,
      'Local renamed',
      kind: ConversationKind.local,
    );
    await commands.rename(
      hermes.conversationId,
      'Hermes renamed',
      kind: ConversationKind.hermesRelay,
    );
    await commands.markRead(local.id, kind: ConversationKind.local);
    await commands.markRead(
      hermes.conversationId,
      kind: ConversationKind.hermesRelay,
      readThrough: DateTime.utc(2026, 9, 2),
    );

    expect(
      (await localRepository.getConversation(local.id))!.title,
      'Local renamed',
    );
    final renamedHermes = (await localRepository.getConversation(
      hermes.conversationId,
    ))!;
    expect(renamedHermes.title, 'Hermes renamed');
    expect(renamedHermes.lastReadAt?.toUtc(), DateTime.utc(2026, 9, 2));
    expect(renamedHermes.pendingSync, isFalse);
    expect(renamedHermes.localRevision, 0);

    await commands.delete(local.id, kind: ConversationKind.local);
    await expectLater(
      commands.delete(
        hermes.conversationId,
        kind: ConversationKind.hermesRelay,
      ),
      throwsStateError,
    );

    expect(await localRepository.getConversation(local.id), isNull);
    final deletedHermes = (await localRepository.getConversation(
      hermes.conversationId,
    ))!;
    expect(deletedHermes.isDeleted, isFalse);
    expect(await db.select(db.hermesChannelBindings).get(), hasLength(1));
  });

  test('Hermes bookmarks enqueue only the independent preference', () async {
    final queue = SyncQueueManager(db);
    final syncingLocal = ConversationRepositoryImpl(db, queue);
    final syncingCommands = KindAwareConversationCommands(
      localRepository: () => syncingLocal,
      hermesRepository: () => hermesRepository,
      hermesRenamer: () => LeasedHermesChannelRenamer(remote),
    );
    final hermes = await bindHermes();
    final local = await syncingLocal.createConversation(title: 'Local');
    final folderId = await db
        .into(db.folders)
        .insert(FoldersCompanion.insert(name: 'Shared folder'));

    await syncingCommands.setBookmarked(
      hermes.conversationId,
      bookmarked: true,
      kind: ConversationKind.hermesRelay,
    );
    await syncingCommands.moveToFolder(
      hermes.conversationId,
      folderId: folderId,
      kind: ConversationKind.hermesRelay,
    );

    final hermesRow = await conversationOf(hermes.conversationId);
    expect(hermesRow.isBookmarked, isTrue);
    expect(hermesRow.folderId, folderId);
    expect(hermesRow.pendingSync, isFalse);
    expect(hermesRow.localRevision, 0);
    expect(hermesRow.syncId, isNull);
    expect(
      (await db.select(db.syncQueue).getSingle()).entityType,
      'conversation_preference',
    );

    // The same two calls on a local row must still take the sync path, or the
    // gating change would have quietly disabled cloud sync for everyone.
    await syncingCommands.setBookmarked(
      local.id,
      bookmarked: true,
      kind: ConversationKind.local,
    );
    await syncingCommands.moveToFolder(
      local.id,
      folderId: folderId,
      kind: ConversationKind.local,
    );

    final localRow = await conversationOf(local.id);
    expect(localRow.isBookmarked, isTrue);
    expect(localRow.folderId, folderId);
    expect(localRow.pendingSync, isTrue);
    final queued = await db.select(db.syncQueue).get();
    expect(queued, isNotEmpty);
    expect(
      queued
          .where((entry) => entry.entityType == 'conversation')
          .every((entry) => entry.entityId != hermes.conversationId),
      isTrue,
    );
  });

  test(
    'set-semantics never invert an already-correct local bookmark',
    () async {
      final queue = SyncQueueManager(db);
      final syncingLocal = ConversationRepositoryImpl(db, queue);
      final syncingCommands = KindAwareConversationCommands(
        localRepository: () => syncingLocal,
        hermesRepository: () => hermesRepository,
        hermesRenamer: () => LeasedHermesChannelRenamer(remote),
      );
      final local = await syncingLocal.createConversation(title: 'Local');
      final before = await conversationOf(local.id);
      expect(before.isBookmarked, isFalse);

      await syncingCommands.setBookmarked(
        local.id,
        bookmarked: false,
        kind: ConversationKind.local,
      );

      final unchanged = await conversationOf(local.id);
      expect(unchanged.isBookmarked, isFalse);
      expect(unchanged.localRevision, before.localRevision);
      expect(await db.select(db.syncQueue).get(), isEmpty);

      await syncingCommands.setBookmarked(
        local.id,
        bookmarked: true,
        kind: ConversationKind.local,
      );

      final flipped = await conversationOf(local.id);
      expect(flipped.isBookmarked, isTrue);
      expect(flipped.localRevision, before.localRevision + 1);
      expect(
        (await db.select(db.syncQueue).get()).map((entry) => entry.entityType),
        unorderedEquals(['conversation', 'conversation_preference']),
      );
    },
  );

  for (final requested in [true, false]) {
    test(
      'overlapping bookmark setters preserve requested $requested',
      () async {
        final queue = SyncQueueManager(db);
        final repository = ConversationRepositoryImpl(db, queue);
        final setter = KindAwareConversationCommands(
          localRepository: () => repository,
          hermesRepository: () => hermesRepository,
          hermesRenamer: () => LeasedHermesChannelRenamer(remote),
        );
        final chat = await repository.createConversation(title: 'Bookmark');
        if (!requested) await repository.toggleBookmark(chat.id);
        final before = await conversationOf(chat.id);
        await Future.wait([
          for (var i = 0; i < 2; i++)
            setter.setBookmarked(
              chat.id,
              bookmarked: requested,
              kind: ConversationKind.local,
            ),
        ]);
        final after = await conversationOf(chat.id);
        expect(after.isBookmarked, requested);
        expect(after.updatedAt, before.updatedAt);
        expect(after.localRevision, before.localRevision + 1);
        expect(after.pendingSync, isTrue);
        final preference = await db
            .select(db.conversationPreferences)
            .getSingle();
        expect(preference.isBookmarked, requested);
        expect(preference.pendingSync, isTrue);
        expect(
          (await db.select(db.syncQueue).get()).map((r) => r.entityType),
          unorderedEquals(['conversation', 'conversation_preference']),
        );
      },
    );
  }

  test(
    'failed bookmark assignment rolls back and logs its stable code',
    () async {
      final chat = await localRepository.createConversation(
        title: 'private-canary',
      );
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      await db.customStatement(
        "CREATE TRIGGER refuse_bookmark BEFORE UPDATE OF is_bookmarked "
        "ON conversations BEGIN SELECT RAISE(ABORT, 'private-canary'); END",
      );
      await expectLater(
        commands.setBookmarked(
          chat.id,
          bookmarked: true,
          kind: ConversationKind.local,
        ),
        throwsA(isA<Exception>()),
      );
      final after = await conversationOf(chat.id);
      expect(after.isBookmarked, false);
      expect(after.localRevision, chat.localRevision);
      expect(await db.select(db.syncQueue).get(), isEmpty);
      expect(await db.select(db.conversationPreferences).get(), isEmpty);
      expect(
        logs,
        contains(
          allOf(
            contains('event=sync.preference_edit.failed'),
            contains('entityKind=conversation_bookmark'),
            contains('errorCode=sync_preference_failed'),
            contains('errorRuntimeType='),
          ),
        ),
      );
      expect(logs.join('\n'), isNot(contains('private-canary')));
    },
  );

  test('a bookmarked, foldered Hermes row is still rejected by the '
      'queue', () async {
    final queue = SyncQueueManager(db);
    final hermes = await bindHermes();
    final folderId = await db
        .into(db.folders)
        .insert(FoldersCompanion.insert(name: 'Shared folder'));
    await commands.setBookmarked(
      hermes.conversationId,
      bookmarked: true,
      kind: ConversationKind.hermesRelay,
    );
    await commands.moveToFolder(
      hermes.conversationId,
      folderId: folderId,
      kind: ConversationKind.hermesRelay,
    );
    await (db.update(db.conversations)
          ..where((row) => row.id.equals(hermes.conversationId)))
        .write(const ConversationsCompanion(pendingSync: Value(true)));

    // A Hermes row that now carries local-looking decoration must still fail
    // closed at the queue: the kind, not the decoration, decides.
    await queue.enqueue(
      entityType: 'conversation',
      entityId: hermes.conversationId,
      operation: SyncOperation.update,
    );

    expect(
      (await db.select(db.syncQueue).getSingle()).entityType,
      'conversation_preference',
    );
    expect((await conversationOf(hermes.conversationId)).pendingSync, isFalse);
  });

  test('a confirmed relay rename writes both local names once', () async {
    final hermes = await bindHermes();

    await commands.rename(
      hermes.conversationId,
      '  Renamed from the chat list  ',
      kind: ConversationKind.hermesRelay,
    );

    expect(lease.renameCalls, hasLength(1));
    expect(lease.renameCalls.single, (
      gatewayId: 'command-gateway',
      channelId: 'command-channel',
      displayName: 'Renamed from the chat list',
    ));
    final conversation = await conversationOf(hermes.conversationId);
    expect(conversation.title, 'Renamed from the chat list');
    expect(conversation.pendingSync, isFalse);
    expect(await boundName(), 'Renamed from the chat list');
    expect(remote.beginCount, 1);
    expect(lease.closeCount, 1);
    expect(await db.select(db.syncQueue).get(), isEmpty);
  });

  test('a rejected relay rename changes nothing and still closes', () async {
    final hermes = await bindHermes();
    lease.error = StateError('relay refused');

    await expectLater(
      commands.rename(
        hermes.conversationId,
        'Never applied',
        kind: ConversationKind.hermesRelay,
      ),
      throwsA(isA<StateError>()),
    );

    expect((await conversationOf(hermes.conversationId)).title, 'Hermes');
    expect(await boundName(), 'Hermes');
    expect(lease.closeCount, 1);
  });

  test('an unconfirmed relay answer is not mirrored locally', () async {
    final hermes = await bindHermes();
    lease.confirmedName = 'Something else entirely';

    await expectLater(
      commands.rename(
        hermes.conversationId,
        'Requested name',
        kind: ConversationKind.hermesRelay,
      ),
      throwsA(
        isA<HermesChannelRenameException>().having(
          (error) => error.failure,
          'failure',
          HermesChannelRenameFailure.unconfirmed,
        ),
      ),
    );

    expect((await conversationOf(hermes.conversationId)).title, 'Hermes');
    expect(await boundName(), 'Hermes');
    expect(lease.closeCount, 1);
  });

  test('an invalid name never reaches the relay', () async {
    final hermes = await bindHermes();

    for (final invalid in ['   ', 'x' * 121]) {
      await expectLater(
        commands.rename(
          hermes.conversationId,
          invalid,
          kind: ConversationKind.hermesRelay,
        ),
        throwsA(
          isA<HermesChannelRenameException>().having(
            (error) => error.failure,
            'failure',
            HermesChannelRenameFailure.invalidName,
          ),
        ),
      );
    }

    expect(remote.beginCount, 0);
    expect(lease.renameCalls, isEmpty);
    expect((await conversationOf(hermes.conversationId)).title, 'Hermes');
    expect(await boundName(), 'Hermes');
  });

  group('local read marks with cloud sync wired in', () {
    late _ReadStatusSync sync;
    late ConversationRepositoryImpl syncingLocal;
    late ConversationCommands syncingCommands;

    setUp(() {
      sync = _ReadStatusSync();
      syncingLocal = ConversationRepositoryImpl(db, null, sync);
      syncingCommands = KindAwareConversationCommands(
        localRepository: () => syncingLocal,
        hermesRepository: () => hermesRepository,
        hermesRenamer: () => LeasedHermesChannelRenamer(remote),
      );
    });

    tearDown(() {
      if (!sync.release.isCompleted) sync.release.complete();
    });

    // 1.5.156 phone check: `chat.mark_conversation_read.failed timedOut=true`
    // whenever a chat was open while a sync cycle ran, because the local
    // watermark was written only after the cycle and three network calls.
    test('opening a chat clears unread before the cloud merge runs', () async {
      final local = await syncingLocal.createConversation(title: 'Local');
      final seen = DateTime.utc(2026, 9, 2);
      final unseen = seen.add(const Duration(seconds: 1));
      await (db.update(db.conversations)
            ..where((row) => row.id.equals(local.id)))
          .write(ConversationsCompanion(updatedAt: Value(seen)));

      await syncingCommands
          .markRead(local.id, kind: ConversationKind.local, readThrough: seen)
          .timeout(const Duration(seconds: 2));

      var row = await conversationOf(local.id);
      expect(row.lastReadAt?.toUtc(), seen);
      expect(row.updatedAt.isAfter(row.lastReadAt!), isFalse);
      await pumpEventQueue();
      expect(sync.requests, [(local.id, seen)]);

      // A message that lands while the merge still waits stays unread.
      await (db.update(db.conversations)
            ..where((row) => row.id.equals(local.id)))
          .write(ConversationsCompanion(updatedAt: Value(unseen)));
      sync.release.complete();
      await pumpEventQueue();
      row = await conversationOf(local.id);
      expect(row.lastReadAt?.toUtc(), seen);
      expect(row.updatedAt.isAfter(row.lastReadAt!), isTrue);
    });

    test('a session that cannot sync still clears unread locally', () async {
      sync
        ..isReady = false
        ..error = const SyncOwnershipException(
          SyncOwnershipFailure.guestPartition,
        );
      sync.release.complete();
      final local = await syncingLocal.createConversation(title: 'Local');
      final seen = (await conversationOf(local.id)).updatedAt;

      await syncingCommands.markRead(
        local.id,
        kind: ConversationKind.local,
        readThrough: seen,
      );
      await syncingLocal.markAsRead(local.id);

      final row = await conversationOf(local.id);
      expect(row.lastReadAt, isNotNull);
      expect(row.updatedAt.isAfter(row.lastReadAt!), isFalse);
      expect(sync.requests, isEmpty);
    });

    test('a failed cloud merge never undoes or fails the read mark', () async {
      sync.error = StateError('relay unreachable');
      sync.release.complete();
      final local = await syncingLocal.createConversation(title: 'Local');
      final seen = (await conversationOf(local.id)).updatedAt;

      await syncingCommands.markRead(
        local.id,
        kind: ConversationKind.local,
        readThrough: seen,
      );
      await pumpEventQueue();

      expect((await conversationOf(local.id)).lastReadAt, seen);
      expect(sync.requests, [(local.id, seen)]);
    });

    test('markAsRead persists locally before it awaits the merge', () async {
      final local = await syncingLocal.createConversation(title: 'Local');
      final seen = (await conversationOf(local.id)).updatedAt;
      var finished = false;

      final marking = syncingLocal
          .markAsRead(local.id, readThrough: seen)
          .whenComplete(() => finished = true);
      await pumpEventQueue();

      expect((await conversationOf(local.id)).lastReadAt, seen);
      expect(sync.requests, [(local.id, seen)]);
      expect(finished, isFalse);
      sync.release.complete();
      await marking;
      expect(finished, isTrue);
    });
  });

  test('renaming a local conversation never opens a relay lease', () async {
    final local = await localRepository.createConversation(title: 'Local');

    await commands.rename(
      local.id,
      '   Local trimmed by nobody   ',
      kind: ConversationKind.local,
    );

    expect(
      (await localRepository.getConversation(local.id))!.title,
      '   Local trimmed by nobody   ',
    );
    expect(remote.beginCount, 0);
    expect(lease.renameCalls, isEmpty);
    expect(lease.closeCount, 0);
  });
}

/// Stands in for the cloud read-status merge, which serializes with full
/// sync cycles and may wait for one to finish.
final class _ReadStatusSync extends Fake implements SyncService {
  final requests = <(int, DateTime?)>[];
  final release = Completer<void>();
  Object? error;

  @override
  bool isReady = true;

  @override
  Future<void> syncLastReadAt(int conversationId, {DateTime? readAt}) async {
    requests.add((conversationId, readAt));
    await release.future;
    if (error case final Object error) throw error;
  }
}

final class _FakeRemoteRepository implements HermesManagementRemoteRepository {
  _FakeRemoteRepository(this.operation);

  final _FakeRemoteOperation operation;
  int beginCount = 0;

  @override
  HermesManagementRemoteOperation beginOperation() {
    beginCount++;
    return operation;
  }
}

final class _FakeRemoteOperation implements HermesManagementRemoteOperation {
  final List<({String gatewayId, String channelId, String displayName})>
  renameCalls = [];
  Object? error;
  String? confirmedName;
  int closeCount = 0;

  @override
  Future<HermesRemoteManagementChannel> renameChannel({
    required String gatewayId,
    required String channelId,
    required String displayName,
  }) async {
    renameCalls.add((
      gatewayId: gatewayId,
      channelId: channelId,
      displayName: displayName,
    ));
    final failure = error;
    if (failure != null) throw failure;
    return HermesRemoteManagementChannel(
      gatewayId: gatewayId,
      channelId: channelId,
      displayName: confirmedName ?? displayName,
      archived: false,
      home: false,
      createdAt: DateTime.utc(2026, 9, 2),
    );
  }

  @override
  void close() => closeCount++;

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError(invocation.memberName.toString());
}
