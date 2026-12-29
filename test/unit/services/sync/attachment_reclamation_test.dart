// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:drift/drift.dart' hide isNotNull, isNull;
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/chat/data/repositories/conversation_repository_impl.dart';
import 'package:unboundchat/services/analytics/analytics_service.dart';
import 'package:unboundchat/services/analytics/sentry_service.dart';
import 'package:unboundchat/services/sync/sync_encryption_service.dart';
import 'package:unboundchat/services/sync/sync_pipeline/cursor_manager.dart';
import 'package:unboundchat/services/sync/sync_pipeline/pull_pipeline.dart';
import 'package:unboundchat/services/sync/sync_pipeline/sync_state_machine.dart';
import 'package:unboundchat/services/sync/sync_queue_manager.dart';

import '../../../helpers/fake_supabase_adapter.dart';
import '../../../helpers/fake_sync_server.dart';
import '../../../helpers/mock_services.dart';
import '../../../helpers/test_database.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;
  @override
  Future<String?> getApplicationSupportPath() async => root;
}

void main() {
  const owner = 'attachment-reclamation';
  late Directory app;
  late Directory attachments;
  late PathProviderPlatform previousPaths;
  late AppDatabase db;
  late FakeSyncServerClient client;
  late FakeSupabaseAdapter adapter;
  late MockSyncAuthService auth;
  late MockSyncEncryptionService encryption;
  late SyncStateMachine state;
  late int message;

  setUpAll(() async {
    registerFallbackValue(EncryptedSyncData(encryptedContent: '', nonce: ''));
    registerFallbackValue(
      SyncCiphertextContext(
        ownerUserId: owner,
        recordType: 'sync_messages',
        recordId: 'm',
        revision: 1,
      ),
    );
    app = await Directory('build').createTemp('attachment-reclamation-');
    previousPaths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _Paths(app.absolute.path);
    attachments = await AppDirectories.getAttachmentsDirectory(
      identity: const LocalDataIdentity.guest(),
    );
  });
  tearDownAll(() async {
    PathProviderPlatform.instance = previousPaths;
    await app.delete(recursive: true);
  });
  setUp(() async {
    db = createTestDatabase();
    client = FakeSyncServer.entitled().newClient(userId: owner);
    adapter = FakeSupabaseAdapter(
      client,
      userEmail: 'reclamation@test.invalid',
    );
    adapter.beforeSyncChangeHorizon = () async {
      throw FakeRpcUnavailableException('get_sync_change_horizon missing');
    };
    auth = MockSyncAuthService();
    when(() => auth.userId).thenReturn(owner);
    encryption = MockSyncEncryptionService();
    when(
      () =>
          encryption.decryptConversation(any(), context: any(named: 'context')),
    ).thenAnswer((_) async => {'title': 'chat'});
    when(
      () => encryption.decryptMessage(any(), context: any(named: 'context')),
    ).thenAnswer(
      (_) async => {
        'content': 'private-canary',
        'role': 'assistant',
        'status': 'sent',
        'created_at': DateTime.utc(2026).toIso8601String(),
      },
    );
    state = SyncStateMachine(SentryService(analytics: AnalyticsService()));
    await client.push(
      type: SyncEntityType.conversation,
      batch: [EncryptedRow(syncId: 'c', encryptedContent: 'c', nonce: 'c')],
    );
    await client.push(
      type: SyncEntityType.message,
      batch: [
        EncryptedRow(
          syncId: 'm',
          parentSyncId: 'c',
          encryptedContent: 'm',
          nonce: 'm',
        ),
      ],
    );
  });
  tearDown(() async {
    state.dispose();
    await (adapter.auth as dynamic).dispose();
    await db.close();
    await for (final entry in attachments.list()) {
      await entry.delete(recursive: true);
    }
  });

  Future<void> pull() async {
    final result = await PullPipeline(
      db: db,
      encryption: encryption,
      auth: auth,
      queueManager: SyncQueueManager(db),
      supabase: adapter,
      cursors: CursorManager(db),
      state: state,
    ).apply();
    expect(result.success, isTrue);
  }

  Future<List<File>> seed(int count) async {
    await pull();
    message = (await db.select(db.messages).getSingle()).id;
    final files = <File>[];
    for (var i = 0; i < count; i++) {
      final file = File(p.join(attachments.path, 'download-$i.bin'));
      // Sparse logical downloads exercise the 2 GiB inventory without disk churn.
      final handle = await file.open(mode: FileMode.write);
      await handle.truncate(20 * 1024 * 1024);
      await handle.close();
      final thumbnail = File('${file.path}.thumb');
      await thumbnail.writeAsBytes([1]);
      await db
          .into(db.attachments)
          .insert(
            AttachmentsCompanion.insert(
              messageId: message,
              filePath: file.path,
              fileName: 'download.bin',
              type: AttachmentType.document,
              fileSize: 20 * 1024 * 1024,
              thumbnailPath: Value(thumbnail.path),
            ),
          );
      files.addAll([file, thumbnail]);
    }
    return files;
  }

  Future<void> remoteDelete(SyncEntityType type) async {
    final result = await client.push(
      type: type,
      batch: [
        EncryptedRow(
          syncId: type == SyncEntityType.message ? 'm' : 'c',
          parentSyncId: type == SyncEntityType.message ? 'c' : null,
          encryptedContent: 'deleted',
          nonce: 'deleted',
          baseRevision: 1,
          isDeleted: true,
        ),
      ],
    );
    expect(result.rejected, isEmpty);
    await pull();
  }

  for (final type in [SyncEntityType.message, SyncEntityType.conversation]) {
    test(
      'remote ${type.name} deletion reclaims 100 completed downloads',
      () async {
        final files = await seed(100);
        await remoteDelete(type);
        expect(await db.select(db.attachments).get(), isEmpty);
        expect(
          await Future.wait(files.map((f) => f.exists())),
          everyElement(isFalse),
        );
      },
    );
  }
  for (final sync in [false, true]) {
    test('deleteAllConversations reclaims attachments (sync=$sync)', () async {
      final files = await seed(2);
      final repository = ConversationRepositoryImpl(
        db,
        sync ? SyncQueueManager(db) : null,
      );
      await repository.deleteAllConversations();
      await repository.fileCleanupSettled;
      expect(
        await Future.wait(files.map((f) => f.exists())),
        everyElement(isFalse),
      );
    });
  }

  test(
    'remote tombstone preserves the conflict copy sharing downloaded paths',
    () async {
      final files = await seed(1);
      await (db.update(db.messages)..where((r) => r.id.equals(message))).write(
        const MessagesCompanion(pendingSync: Value(true)),
      );
      await remoteDelete(SyncEntityType.message);
      expect(await db.select(db.attachments).get(), hasLength(1));
      expect(
        await Future.wait(files.map((f) => f.exists())),
        everyElement(isTrue),
      );
      final retained = await db.select(db.messages).get();
      final copy = retained.singleWhere((r) => !r.isDeleted);
      final repository = ConversationRepositoryImpl(db);
      await repository.deleteConversation(copy.conversationId);
      await repository.fileCleanupSettled;
      expect(
        await Future.wait(files.map((f) => f.exists())),
        everyElement(isFalse),
      );
    },
  );
}
