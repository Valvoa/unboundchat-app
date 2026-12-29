// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/database/tables.dart'
    show MessageRole, MessageStatus;
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/chat/data/providers/conversation_unread_reader_provider.dart';
import 'package:unboundchat/features/chat/data/repositories/conversation_repository_impl.dart';
import 'package:unboundchat/features/chat/data/repositories/message_repository_impl.dart';
import 'package:unboundchat/services/analytics/analytics_service.dart';
import 'package:unboundchat/services/analytics/sentry_service.dart';
import 'package:unboundchat/services/battery/battery_service.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart'
    show EntitlementDecision;
import 'package:unboundchat/services/sync/sync_auth_service.dart';
import 'package:unboundchat/services/sync/sync_encryption_service.dart';
import 'package:unboundchat/services/sync/sync_health_monitor.dart';
import 'package:unboundchat/services/sync/sync_identity_guard.dart';
import 'package:unboundchat/services/sync/sync_queue_manager.dart';
import 'package:unboundchat/services/sync/sync_service.dart';

import '../../helpers/fake_supabase_adapter.dart';
import '../../helpers/fake_sync_server.dart';
import '../../helpers/mock_services.dart';
import '../../helpers/sync_fixtures.dart';

/// A chat read on one device must be read on the other: read state syncs.
///
/// Two devices of one account share a fake server. Each runs the production
/// repositories, sync service and unread projection over its own database.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late FakeSyncServer server;
  late _Device a;
  late _Device b;

  // Each device owns its own in-memory executor.
  setUpAll(() => driftRuntimeOptions.dontWarnAboutMultipleDatabases = true);

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    SharedPreferences.setMockInitialValues({});
    server = FakeSyncServer.entitled();
    a = await _Device.create(server);
    b = await _Device.create(server);
  });

  tearDown(() async {
    await a.dispose();
    await b.dispose();
  });

  /// A finished exchange written on A and pulled by B, where nobody has
  /// read it yet.
  Future<_Exchange> exchangeOnBoth() async {
    final chat = await a.conversations.createConversation(title: 'Agent run');
    final prompt = await a.messages.createMessage(
      conversationId: chat.id,
      content: 'Plan a trip',
      role: MessageRole.user,
    );
    final placeholder = await a.messages.createMessage(
      conversationId: chat.id,
      content: '',
      role: MessageRole.assistant,
      status: MessageStatus.streaming,
    );
    expect(
      await a.messages.completeStreamingMessage(placeholder!.id, 'Done'),
      isTrue,
    );
    await a.syncOk();
    await b.syncOk();
    final syncId = (await a.row(chat.id)).syncId!;
    final onB = await b.rowBySyncId(syncId);
    expect(await b.unseen(), contains(onB.id), reason: 'never read yet');
    return (
      onA: chat.id,
      onB: onB.id,
      syncId: syncId,
      prompt: prompt!,
      reply: (await a.messageRow(placeholder.id)),
    );
  }

  test('a chat read on one device reads as read on the other', () async {
    final chat = await exchangeOnBoth();

    await a.conversations.markReadLocalFirst(
      chat.onA,
      readThrough: chat.reply.createdAt,
    );
    await a.untilServerRead(chat.syncId, chat.reply.createdAt);
    await b.syncOk();

    expect((await b.row(chat.onB)).lastReadAt, chat.reply.createdAt);
    expect(await b.unseen(), isEmpty);
  });

  test('a mark made while the chat row waits to upload rides on it', () async {
    final chat = await exchangeOnBoth();
    await a.conversations.updateTitle(chat.onA, 'Renamed on A');

    await a.conversations.markReadLocalFirst(
      chat.onA,
      readThrough: chat.reply.createdAt,
    );
    await a.untilIdle();
    expect(
      await a.serverReadAt(chat.syncId),
      isNull,
      reason: 'the read merge defers to the queued row upload',
    );
    await a.syncOk();
    await b.syncOk();

    final onB = await b.row(chat.onB);
    expect(onB.title, 'Renamed on A');
    expect(onB.lastReadAt, chat.reply.createdAt);
    expect(await b.unseen(), isEmpty);
  });

  test(
    'a mark made while a sync cycle runs reaches the other device',
    () async {
      final chat = await exchangeOnBoth();
      // B renames, so A's cycle pulls a row that carries no read mark.
      await b.conversations.updateTitle(chat.onB, 'Renamed on B');
      await b.syncOk();
      final entered = Completer<void>();
      final release = Completer<void>();
      final counting = a.adapter.beforeSelect;
      a.adapter.beforeSelect = (table) async {
        await counting?.call(table);
        if (table != 'sync_conversations' || entered.isCompleted) return;
        entered.complete();
        await release.future;
      };
      final cycle = a.service.sync();
      await entered.future;
      expect(a.service.isSyncing, isTrue);

      await a.conversations.markReadLocalFirst(
        chat.onA,
        readThrough: chat.reply.createdAt,
      );
      release.complete();
      expect((await cycle).success, isTrue);
      a.adapter.beforeSelect = counting;
      await a.untilServerRead(chat.syncId, chat.reply.createdAt);
      final onA = await a.row(chat.onA);
      expect(onA.title, 'Renamed on B');
      expect(
        onA.lastReadAt,
        chat.reply.createdAt,
        reason: 'the pull applied mid-mark kept the newer local mark',
      );
      await b.syncOk();

      expect((await b.row(chat.onB)).lastReadAt, chat.reply.createdAt);
      expect(await b.unseen(), isEmpty);
    },
  );

  test('a rename carries a mark whose own upload failed', () async {
    final chat = await exchangeOnBoth();
    a.failConversationReads = true;
    await a.conversations.markAsRead(
      chat.onA,
      readThrough: chat.reply.createdAt,
    );
    a.failConversationReads = false;
    expect((await a.row(chat.onA)).lastReadAt, chat.reply.createdAt);
    expect(await a.serverReadAt(chat.syncId), isNull);

    await a.conversations.updateTitle(chat.onA, 'Renamed on A');
    await a.syncOk();
    await b.syncOk();

    expect((await b.row(chat.onB)).lastReadAt, chat.reply.createdAt);
    expect(await b.unseen(), isEmpty);
  });

  test('a remote read mark rebases a queued rename without a copy', () async {
    final chat = await exchangeOnBoth();
    await a.conversations.updateTitle(chat.onA, 'Renamed on A');
    await b.conversations.markAsRead(
      chat.onB,
      readThrough: chat.reply.createdAt,
    );
    expect(await a.serverReadAt(chat.syncId), chat.reply.createdAt);

    // A stale push may need another cycle after pull rebases its queue.
    final first = await a.service.sync();
    expect(
      (await a.row(chat.onA)).lastReadAt,
      chat.reply.createdAt,
      reason:
          'the rebase must keep the remote read mark: '
          '${first.error}, pulled=${first.pulledCount}, '
          'conflicts=${first.conflictCount}',
    );
    await a.syncOk();
    await b.syncOk();

    for (final device in [a, b]) {
      final rows = await device.db.select(device.db.conversations).get();
      expect(rows, hasLength(1), reason: 'a read mark is not an edit conflict');
      expect(rows.single.title, 'Renamed on A');
      expect(rows.single.lastReadAt, chat.reply.createdAt);
      expect(await device.unseen(), isEmpty);
    }
  });

  test('the queued edit keeps its base proof across a restart', () async {
    final chat = await exchangeOnBoth();
    await a.conversations.updateTitle(chat.onA, 'Renamed on A');
    await a.restart();
    await b.conversations.markAsRead(
      chat.onB,
      readThrough: chat.reply.createdAt,
    );

    final first = await a.service.sync();
    expect(first.conflictCount, 0);
    await a.syncOk();
    await b.syncOk();
    for (final device in [a, b]) {
      final rows = await device.conversations.getAllConversations();
      expect(rows, hasLength(1));
      expect(rows.single.title, 'Renamed on A');
      expect(rows.single.lastReadAt, chat.reply.createdAt);
    }
  });

  test('a missing base proof keeps the conservative conflict rule', () async {
    final chat = await exchangeOnBoth();
    await a.conversations.updateTitle(chat.onA, 'Renamed on A');
    // This also covers an edit queued by an older app, before base receipts
    // existed. Neither a revision number nor a newer mark proves no edit.
    await a.queue.clearSyncState();
    await b.conversations.markAsRead(
      chat.onB,
      readThrough: chat.reply.createdAt,
    );

    final first = await a.service.sync();
    expect(first.conflictCount, 1);
    await a.syncOk();
    await b.syncOk();
    for (final device in [a, b]) {
      final rows = await device.conversations.getAllConversations();
      expect(rows, hasLength(2));
      expect(
        (await device.rowBySyncId(chat.syncId)).lastReadAt,
        chat.reply.createdAt,
      );
    }
  });

  test(
    'read-only rebase keeps other local fields and the newest mark',
    () async {
      final chat = await exchangeOnBoth();
      // A's earlier read merge must advance its saved base proof too.
      final older = chat.prompt.createdAt.subtract(const Duration(minutes: 1));
      await a.conversations.markAsRead(chat.onA, readThrough: older);
      await b.syncOk();
      await a.conversations.updateLastModel(chat.onA, 'local-model', 'openai');
      final newer = chat.reply.createdAt.add(const Duration(minutes: 1));
      await a.conversations.markAsRead(chat.onA, readThrough: newer);
      await b.conversations.markAsRead(
        chat.onB,
        readThrough: chat.reply.createdAt,
      );

      final first = await a.service.sync();
      expect(first.conflictCount, 0);
      await a.syncOk();
      await b.syncOk();
      for (final device in [a, b]) {
        final rows = await device.conversations.getAllConversations();
        expect(rows, hasLength(1));
        expect(rows.single.modelId, 'local-model');
        expect(rows.single.providerId, 'openai');
        expect(rows.single.lastReadAt, newer);
      }
    },
  );

  test('concurrent renames still keep a conflict copy', () async {
    final chat = await exchangeOnBoth();
    await a.conversations.updateTitle(chat.onA, 'Renamed on A');
    await b.conversations.updateTitle(chat.onB, 'Renamed on B');
    await b.syncOk();
    await b.conversations.markAsRead(
      chat.onB,
      readThrough: chat.reply.createdAt,
    );

    final first = await a.service.sync();
    expect(first.conflictCount, 1);
    await a.syncOk();
    await b.syncOk();
    for (final device in [a, b]) {
      final rows = await device.conversations.getAllConversations();
      expect(rows, hasLength(2));
      expect(
        rows.map((row) => row.title),
        unorderedEquals(['Renamed on B', '[Sync Conflict] Renamed on A']),
      );
      expect(
        (await device.rowBySyncId(chat.syncId)).lastReadAt,
        chat.reply.createdAt,
      );
    }
  });

  test(
    'a remote content edit plus a mark still conflicts with a rename',
    () async {
      final chat = await exchangeOnBoth();
      await a.conversations.updateTitle(chat.onA, 'Renamed on A');
      await b.conversations.updateAgentSettings(
        chat.onB,
        '{"temperature":0.5}',
      );
      await b.syncOk();
      await b.conversations.markAsRead(
        chat.onB,
        readThrough: chat.reply.createdAt,
      );

      // Conversation content conflicts remain whole-row conflicts, even when
      // the devices changed different fields. Only read marks get a max merge.
      final first = await a.service.sync();
      expect(first.conflictCount, 1);
      await a.syncOk();
      await b.syncOk();
      for (final device in [a, b]) {
        final rows = await device.conversations.getAllConversations();
        expect(rows, hasLength(2));
        final original = await device.rowBySyncId(chat.syncId);
        expect(original.title, 'Agent run');
        expect(original.agentSettings, '{"temperature":0.5}');
        expect(original.lastReadAt, chat.reply.createdAt);
        final copy = rows.singleWhere((row) => row.syncId != chat.syncId);
        expect(copy.title, '[Sync Conflict] Renamed on A');
        expect(copy.lastReadAt, isNull);
      }
    },
  );

  test('an older mark from the other device never moves one back', () async {
    final chat = await exchangeOnBoth();
    // B read the reply, but its read merge never reached the server.
    b.failConversationReads = true;
    await b.conversations.markAsRead(
      chat.onB,
      readThrough: chat.reply.createdAt,
    );
    b.failConversationReads = false;
    expect(await b.unseen(), isEmpty);
    // A last looked before the prompt, and pushes that older mark: first as
    // a read merge, then inside a renamed row.
    final older = chat.prompt.createdAt.subtract(const Duration(minutes: 1));
    await a.conversations.markAsRead(chat.onA, readThrough: older);
    expect(await a.serverReadAt(chat.syncId), older);
    await a.conversations.updateTitle(chat.onA, 'Renamed on A');
    await a.syncOk();
    expect(await a.serverReadAt(chat.syncId), older);

    await b.syncOk();

    final onB = await b.row(chat.onB);
    expect(onB.title, 'Renamed on A');
    expect(onB.lastReadAt, chat.reply.createdAt);
    expect(await b.unseen(), isEmpty);
    expect(
      await a.serverReadAt(chat.syncId),
      chat.reply.createdAt,
      reason: "B's kept merge lifts the server copy to the newer mark",
    );
    await a.syncOk();
    expect((await a.row(chat.onA)).lastReadAt, chat.reply.createdAt);
  });

  test('a newer mark pulled later still advances the older one', () async {
    final chat = await exchangeOnBoth();
    final older = chat.prompt.createdAt.subtract(const Duration(minutes: 1));
    await b.conversations.markAsRead(chat.onB, readThrough: older);
    expect(await b.unseen(), {chat.onB});

    await a.conversations.markAsRead(
      chat.onA,
      readThrough: chat.reply.createdAt,
    );
    expect(await a.serverReadAt(chat.syncId), chat.reply.createdAt);
    await b.syncOk();

    expect((await b.row(chat.onB)).lastReadAt, chat.reply.createdAt);
    expect(await b.unseen(), isEmpty);
  });

  // The open chat's merge failed (offline), and the chat never changes
  // again, so no row upload carries the mark either.
  group('a mark whose own merge failed', () {
    Future<_Exchange> failedMark() async {
      final chat = await exchangeOnBoth();
      a.failConversationReads = true;
      await a.conversations.markAsRead(
        chat.onA,
        readThrough: chat.reply.createdAt,
      );
      a.failConversationReads = false;
      expect(await a.serverReadAt(chat.syncId), isNull);
      return chat;
    }

    Future<void> expectReadOnB(_Exchange chat) async {
      expect(await a.serverReadAt(chat.syncId), chat.reply.createdAt);
      await b.syncOk();
      expect((await b.row(chat.onB)).lastReadAt, chat.reply.createdAt);
      expect(await b.unseen(), isNot(contains(chat.onB)));
    }

    test('reaches the other device after the next successful cycle', () async {
      final chat = await failedMark();
      await a.syncOk();
      await expectReadOnB(chat);
    });

    test('reaches the other device after a restart', () async {
      final chat = await failedMark();
      await a.restart();
      await a.syncOk();
      await expectReadOnB(chat);
    });

    test('made before sync is ready waits for the first cycle', () async {
      final chat = await exchangeOnBoth();
      a.ready = false;
      await a.conversations.markReadLocalFirst(
        chat.onA,
        readThrough: chat.reply.createdAt,
      );
      await a.untilIdle();
      expect(await a.serverReadAt(chat.syncId), isNull);
      a.ready = true;
      await a.syncOk();
      await expectReadOnB(chat);
    });

    test('is not retried while the device stays offline', () async {
      final chat = await failedMark();
      a.offline = true;
      final offline = await a.service.sync();
      expect(offline.success, isFalse);
      final calls = a.remoteCalls;
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(a.remoteCalls, calls, reason: 'nothing retries in the background');

      a.offline = false;
      await a.syncOk();
      await expectReadOnB(chat);
    });

    test('a failing retry costs one attempt per successful cycle', () async {
      final chats = [for (var i = 0; i < 3; i++) await failedMark()];
      a
        ..failConversationWrites = true
        ..conversationWrites = 0;
      await a.syncOk();
      expect(a.conversationWrites, 1, reason: 'the first failure ends a pass');
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(a.conversationWrites, 1);
      await a.syncOk();
      expect(a.conversationWrites, 2);

      a.failConversationWrites = false;
      await a.syncOk();
      for (final chat in chats) {
        await expectReadOnB(chat);
      }
    });

    test('is dropped on sign-out', () async {
      final chat = await failedMark();
      // Sign-out clears the partition's sync bookkeeping.
      await a.queue.clearSyncState();
      await a.syncOk();
      expect(await a.serverReadAt(chat.syncId), isNull);
    });
  });
}

typedef _Exchange = ({
  int onA,
  int onB,
  String syncId,
  Message prompt,
  Message reply,
});

const _userId = 'read-state-user';

/// One signed-in device: its own database, queue, sync service and unread
/// projection, talking to the shared fake server.
final class _Device {
  _Device._(this.server, this.db, this.encryption, this.adapter);

  final FakeSyncServer server;
  final AppDatabase db;
  final SyncEncryptionService encryption;
  final FakeSupabaseAdapter adapter;
  late MockSyncAuthService auth;
  late SyncQueueManager queue;
  late SyncService service;
  late ConversationRepositoryImpl conversations;
  late MessageRepositoryImpl messages;
  late ProviderContainer container;

  var _readsFail = false;
  var _writesFail = false;
  var _offline = false;

  /// Every select, upsert and RPC this device sent.
  int remoteCalls = 0;

  /// Upserts of conversation rows, failed ones included.
  int conversationWrites = 0;

  /// Fails conversation reads, as when the device is offline while the open
  /// chat marks read.
  set failConversationReads(bool fail) => _readsFail = fail;

  /// Fails conversation upserts while reads still succeed.
  set failConversationWrites(bool fail) => _writesFail = fail;

  /// Fails every remote call.
  set offline(bool offline) => _offline = offline;

  /// Sync waits for a session, as before an unlock finishes.
  set ready(bool ready) => when(() => auth.isAuthenticated).thenReturn(ready);

  static Future<_Device> create(FakeSyncServer server) async {
    final device = _Device._(
      server,
      AppDatabase.forTesting(
        NativeDatabase.memory(),
        localDataIdentity: LocalDataIdentity.authenticated(_userId),
      ),
      await initTestEncryption(),
      FakeSupabaseAdapter(
        server.newClient(userId: _userId),
        userEmail: '$_userId@example.test',
      ),
    );
    device.adapter
      ..beforeSelect = (table) {
        device.remoteCalls++;
        if (device._offline ||
            (device._readsFail && table == 'sync_conversations')) {
          throw const SocketException('synthetic offline read');
        }
      }
      ..beforeUpsert = (table) {
        device.remoteCalls++;
        if (table == 'sync_conversations') device.conversationWrites++;
        if (device._offline ||
            (device._writesFail && table == 'sync_conversations')) {
          throw const SocketException('synthetic offline write');
        }
      }
      ..beforeRpc = (_) {
        device.remoteCalls++;
        if (device._offline) {
          throw const SocketException('synthetic offline call');
        }
      };
    device._start();
    return device;
  }

  void _start() {
    auth = _signedInAuth();
    queue = SyncQueueManager(db);
    service = SyncService(
      db: db,
      encryption: encryption,
      auth: auth,
      queueManager: queue,
      batteryService: BatteryService(),
      healthMonitor: SyncHealthMonitor(),
      sentry: SentryService(analytics: AnalyticsService()),
      supabase: adapter,
      ownershipGuard: SyncIdentityGuard(
        identity: db.localDataIdentity,
        currentSupabaseUserId: () => _userId,
      ),
      syncWriteAccess: () => EntitlementDecision.granted,
    );
    conversations = ConversationRepositoryImpl(db, queue, service);
    messages = MessageRepositoryImpl(db, queue);
    container = ProviderContainer(
      overrides: [databaseProvider.overrideWithValue(db)],
    );
  }

  Future<void> _stop() async {
    container.dispose();
    await service.unsubscribeFromRealtime();
    service.dispose();
  }

  /// A cold start: every in-memory sync object is rebuilt over the same
  /// database, as after the system killed the app.
  Future<void> restart() async {
    await _stop();
    _start();
  }

  Future<void> syncOk() async {
    final result = await service.sync();
    expect(result.success, isTrue, reason: result.error);
  }

  Future<Set<int>> unseen() => container
      .read(conversationUnreadReaderProvider)
      .watchUnseenLocalConversationIds()
      .first;

  Future<Conversation> row(int id) =>
      (db.select(db.conversations)..where((t) => t.id.equals(id))).getSingle();

  Future<Conversation> rowBySyncId(String syncId) => (db.select(
    db.conversations,
  )..where((t) => t.syncId.equals(syncId))).getSingle();

  Future<Message> messageRow(int id) =>
      (db.select(db.messages)..where((t) => t.id.equals(id))).getSingle();

  Future<DateTime?> serverReadAt(String syncId) async {
    final stored = server.findRow(
      userId: _userId,
      type: SyncEntityType.conversation,
      syncId: syncId,
    );
    if (stored == null) return null;
    final payload = await encryption.decryptConversation(
      EncryptedSyncData(
        encryptedContent: stored.encryptedContent,
        nonce: stored.nonce,
      ),
    );
    final raw = payload['last_read_at'] as String?;
    return raw == null ? null : DateTime.parse(raw).toLocal();
  }

  /// Waits for the detached read merge an open chat starts.
  Future<void> untilServerRead(String syncId, DateTime readAt) async {
    for (var attempt = 0; attempt < 200; attempt++) {
      if (await serverReadAt(syncId) == readAt && !service.isSyncing) return;
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    fail('the read mark never reached the server');
  }

  /// Lets a detached read merge run to its end.
  Future<void> untilIdle() async {
    for (var attempt = 0; attempt < 20; attempt++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(service.isSyncing, isFalse);
  }

  Future<void> dispose() async {
    await _stop();
    await (adapter.auth as dynamic).dispose();
    await db.close();
  }
}

MockSyncAuthService _signedInAuth() {
  final auth = MockSyncAuthService();
  when(() => auth.userId).thenReturn(_userId);
  when(() => auth.isAuthenticated).thenReturn(true);
  when(() => auth.userEmail).thenReturn('$_userId@example.test');
  when(
    () => auth.getCloudAccountState(),
  ).thenAnswer((_) async => SyncCloudAccountState.current);
  when(
    () => auth.handleCloudAccountWiped(authority: any(named: 'authority')),
  ).thenAnswer((_) async {});
  when(() => auth.resetFailedDecryptionAttempts()).thenAnswer((_) async {});
  when(() => auth.ensureValidToken()).thenAnswer((_) async => true);
  when(() => auth.ensureCurrentResetGeneration()).thenAnswer((_) async => true);
  when(
    () => auth.ensureCurrentResetGeneration(signOutOnMismatch: false),
  ).thenAnswer((_) async => true);
  when(() => auth.getStoredResetGeneration()).thenAnswer((_) async => 0);
  when(() => auth.bootstrapCiphertextSession()).thenAnswer((_) async => true);
  when(() => auth.isArgon2idSyncWriteEnabled()).thenAnswer((_) async => false);
  when(
    () => auth.beginArgon2idSyncCiphertextMigration(),
  ).thenAnswer((_) async => SyncCiphertextMigrationDisposition.disabled);
  when(
    () => auth.beginAadSyncCiphertextMigration(),
  ).thenAnswer((_) async => SyncCiphertextMigrationDisposition.disabled);
  when(() => auth.getVerifier()).thenAnswer((_) async => null);
  when(
    () => auth.storeVerifier(
      ciphertext: any(named: 'ciphertext'),
      nonce: any(named: 'nonce'),
    ),
  ).thenAnswer((_) async => null);
  when(() => auth.authStateStream).thenAnswer((_) => const Stream.empty());
  return auth;
}
