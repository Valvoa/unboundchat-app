// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/features/chat/data/providers/conversation_unread_reader_provider.dart';
import 'dart:async';

import 'package:drift/drift.dart' hide isNull;
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/services/logging/platform_failure_diagnosis.dart';
import '../../../helpers/silent_error_log_capture.dart';

import 'package:unboundchat/core/database/conversation_preferences_store.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/services/sync/bounded_postgrest.dart';
import 'package:unboundchat/services/sync/conversation_preference_sync.dart';
import 'package:unboundchat/services/sync/sync_identity_guard.dart';
import '../../../helpers/service_failure_logs.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/features/chat/data/repositories/conversation_repository_impl.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/services/analytics/analytics_service.dart';
import 'package:unboundchat/services/analytics/sentry_service.dart';
import 'package:unboundchat/services/sync/sync_encryption_service.dart';
import 'package:unboundchat/services/sync/sync_pipeline/cursor_manager.dart';
import 'package:unboundchat/services/sync/sync_pipeline/pull_pipeline.dart';
import 'package:unboundchat/services/sync/sync_pipeline/push_pipeline.dart';
import 'package:unboundchat/services/sync/sync_pipeline/sync_state_machine.dart';
import 'package:unboundchat/services/sync/sync_queue_manager.dart';

import '../../../helpers/fake_supabase_adapter.dart';
import '../../../helpers/fake_sync_server.dart';
import '../../../helpers/mock_services.dart';
import '../../../helpers/sync_fixtures.dart';
import '../../../helpers/test_database.dart';

const _userId = 'bookmark-sync-user';

/// Two independent databases sharing only the encrypted server and sync key.
final class _Device {
  _Device(FakeSyncServer server, this.encryption) {
    client = server.newClient(userId: _userId);
    adapter = FakeSupabaseAdapter(client, userEmail: 'bookmarks@test.com');
    when(() => auth.userId).thenReturn(_userId);
    queue = SyncQueueManager(db);
    repository = ConversationRepositoryImpl(db, queue);
  }

  final AppDatabase db = createTestDatabase();
  final MockSyncAuthService auth = MockSyncAuthService();
  final SyncEncryptionService encryption;
  final SyncStateMachine state = SyncStateMachine(
    SentryService(analytics: AnalyticsService()),
  );
  late final FakeSyncServerClient client;
  late final FakeSupabaseAdapter adapter;
  late final SyncQueueManager queue;
  late final ConversationRepositoryImpl repository;

  Future<void> push() async {
    final result = await PushPipeline(
      db: db,
      encryption: encryption,
      auth: auth,
      queueManager: queue,
      supabase: adapter,
      state: state,
    ).drain();
    expect(result.success, isTrue, reason: result.error);
  }

  Future<void> pull() async {
    final result = await PullPipeline(
      db: db,
      encryption: encryption,
      auth: auth,
      queueManager: queue,
      supabase: adapter,
      cursors: CursorManager(db),
      state: state,
    ).apply();
    expect(result.success, isTrue, reason: result.error);
  }

  Future<Conversation> get row => db.select(db.conversations).getSingle();

  Future<void> close() async {
    state.dispose();
    await (adapter.auth as dynamic).dispose();
    await db.close();
  }
}

void main() {
  late _Device desktop;
  late _Device phone;

  setUp(() async {
    final server = FakeSyncServer.entitled();
    final encryption = await initTestEncryption();
    desktop = _Device(server, encryption);
    phone = _Device(server, encryption);
  });

  tearDown(() async {
    await desktop.close();
    await phone.close();
  });

  Future<void> seed() async {
    final conversation = await desktop.repository.createConversation(
      title: 'Bookmark fixture',
    );
    await desktop.repository.updateTitle(conversation.id, conversation.title);
    await desktop.push();
    await phone.pull();
  }

  for (final deviceLocal in [false, true]) {
    final scope = deviceLocal ? 'device_local' : 'synced';
    test(
      'exact same-second read identities use encrypted preferences across devices',
      () async {
        await seed();
        final a = await desktop.row;
        final b = await phone.row;
        final at = DateTime.utc(2026, 11, 7, 12);
        Future<int> insert(
          _Device device,
          int conversationId,
          String identity,
        ) => device.db
            .into(device.db.messages)
            .insert(
              MessagesCompanion.insert(
                conversationId: conversationId,
                content: 'private sentinel',
                role: MessageRole.assistant,
                status: MessageStatus.sent,
                syncId: Value(identity),
                createdAt: Value(at),
              ),
            );
        final first = await insert(desktop, a.id, 'first');
        await insert(desktop, a.id, 'followup');
        await insert(phone, b.id, 'followup');
        final remoteFirst = await insert(phone, b.id, 'first');
        await desktop.repository.markReadExact(a.id, (
          messageId: first,
          pendingMessageId: null,
        ), at);
        await desktop.push();
        await phone.pull();
        final cursor = await phone.db
            .select(phone.db.conversationReadCursors)
            .getSingle();
        expect(cursor.messageId, remoteFirst);
        expect(cursor.seenIdentitiesJson, contains('first'));
        expect(cursor.seenIdentitiesJson, isNot(contains('followup')));
        final container = ProviderContainer(
          overrides: [databaseProvider.overrideWithValue(phone.db)],
        );
        addTearDown(container.dispose);
        final reader = container.read(conversationUnreadReaderProvider);
        expect(await reader.watchUnseenLocalConversationIds().first, {b.id});
        expect((await phone.row).isBookmarked, false);
      },
    );

    test('each $scope preference edit logs one terminal success', () async {
      final conversation = await desktop.repository.createConversation(
        title: 'Bookmark logging fixture',
      );
      await (desktop.db.update(
        desktop.db.conversations,
      )..where((row) => row.id.equals(conversation.id))).write(
        ConversationsCompanion(
          kind: Value(
            deviceLocal ? ConversationKind.hermesRelay : ConversationKind.local,
          ),
          syncId: Value(deviceLocal ? null : 'bookmark-log-conversation'),
        ),
      );
      final logs = captureServiceFailureLogs();
      final store = ConversationPreferencesStore(desktop.db);

      for (final bookmarked in [true, false]) {
        logs.clear();
        await store.setBookmarked(conversation.id, bookmarked);

        final successes = logs.where(
          (line) => line.contains('event=sync.preference_edit.ok '),
        );
        expect(successes, hasLength(1), reason: logs.join('\n'));
        expect(successes.single, contains('scope=$scope'));
        expect(successes.single, contains('count=1'));
        expect(successes.single, matches(RegExp(r'\bduration=\d+\b')));
        expect((await desktop.row).isBookmarked, bookmarked);
        expect(
          await desktop.db.select(desktop.db.conversationPreferences).get(),
          hasLength(deviceLocal ? 0 : 1),
        );
      }
    });
  }

  for (final fromDesktop in [true, false]) {
    test(
      'bookmark and unbookmark sync from ${fromDesktop ? 'desktop' : 'phone'} '
      'in the encrypted payload',
      () async {
        await seed();
        final source = fromDesktop ? desktop : phone;
        final target = fromDesktop ? phone : desktop;
        final before = await source.row;

        for (final bookmarked in [true, false]) {
          await source.repository.toggleBookmark(before.id);
          final dirty = await source.row;
          expect(dirty.isBookmarked, bookmarked);
          expect(dirty.pendingSync, isTrue);
          // Favoriting must not manufacture message activity or unread state.
          expect(dirty.updatedAt, before.updatedAt);
          expect(
            await source.db.select(source.db.syncQueue).get(),
            hasLength(2),
          );
          await source.push();
          final remote = (await source.client.pull(
            type: SyncEntityType.conversation,
          )).rows.single;
          final payload = await source.encryption.decryptConversation(
            EncryptedSyncData(
              encryptedContent: remote.encryptedContent,
              nonce: remote.nonce,
            ),
            context: SyncCiphertextContext(
              ownerUserId: _userId,
              recordType: 'sync_conversations',
              recordId: remote.syncId,
              revision: remote.revision,
            ),
          );
          expect(payload['is_bookmarked'], bookmarked);
          await target.pull();
          expect((await target.row).isBookmarked, bookmarked);
          expect((await target.row).pendingSync, isFalse);
          expect(
            await target.repository.watchBookmarkedConversations().first,
            hasLength(bookmarked ? 1 : 0),
          );
        }
      },
    );
  }

  test(
    'the unchanged server base cannot overwrite a pending bookmark',
    () async {
      await seed();
      final conversation = await phone.row;
      await phone.repository.toggleBookmark(conversation.id);
      await phone.pull();
      final preserved = await phone.row;
      expect(preserved.isBookmarked, isTrue);
      expect(preserved.pendingSync, isTrue);
      expect(await phone.db.select(phone.db.syncQueue).get(), hasLength(2));
      await phone.push();
      await desktop.pull();
      expect((await desktop.row).isBookmarked, isTrue);
    },
  );

  test('the latest offline toggle wins on the original row', () async {
    await seed();
    final desktopRow = await desktop.row;
    final phoneRow = await phone.row;
    await desktop.repository.toggleBookmark(desktopRow.id);
    await desktop.push();
    // The phone is still offline at revision 1. Its final toggle is newer
    // than the already-uploaded desktop toggle, but it has not pulled it.
    await phone.repository.toggleBookmark(phoneRow.id);
    await phone.repository.toggleBookmark(phoneRow.id);
    expect((await phone.row).isBookmarked, isFalse);
    await phone.pull();
    expect(
      (await phone.repository.getConversation(phoneRow.id))!.isBookmarked,
      isFalse,
      reason: 'The most recent toggle removed the bookmark',
    );
  });

  test('a Hermes bookmark reaches the other device', () async {
    final desktopHermes = DriftHermesMessengerRepository(desktop.db);
    final phoneHermes = DriftHermesMessengerRepository(phone.db);
    final source = await desktopHermes.bindChannel(
      gatewayId: 'bookmark-gateway',
      localDeviceId: 'desktop-device',
      channelId: 'bookmark-channel',
      displayName: 'Hermes fixture',
    );
    await phone.repository.createConversation(
      title: 'Unrelated device-only row',
    );
    final target = await phoneHermes.bindChannel(
      gatewayId: 'bookmark-gateway',
      localDeviceId: 'phone-device',
      channelId: 'bookmark-channel',
      displayName: 'Hermes fixture',
    );
    expect(source.conversationId, isNot(target.conversationId));
    await desktopHermes.setBookmarkedLocally(
      source.conversationId,
      bookmarked: true,
    );
    await desktop.push();
    await phone.pull();
    expect(
      (await phone.repository.getConversation(
        target.conversationId,
      ))!.isBookmarked,
      isTrue,
      reason: 'The favorite must be visible on the other device',
    );
  });

  for (final newerFirst in [true, false]) {
    test(
      'ordinary latest toggle converges in both orders: newerFirst=$newerFirst',
      () async {
        await seed();
        await desktop.repository.toggleBookmark((await desktop.row).id);
        await phone.repository.toggleBookmark((await phone.row).id);
        await phone.repository.toggleBookmark((await phone.row).id);
        await desktop.db.customStatement(
          'UPDATE conversation_preferences SET edited_at_micros = 1000001',
        );
        await phone.db.customStatement(
          'UPDATE conversation_preferences SET edited_at_micros = 1000002',
        );
        final first = newerFirst ? phone : desktop;
        final second = newerFirst ? desktop : phone;
        await first.push();
        await second.pull();
        await second.push();
        await first.pull();
        await first.push();
        await second.pull();
        expect((await desktop.row).isBookmarked, false);
        expect((await phone.row).isBookmarked, false);
        expect(
          (await desktop.db
                  .select(desktop.db.conversationPreferences)
                  .getSingle())
              .pendingSync,
          false,
        );
        expect(
          (await phone.db.select(phone.db.conversationPreferences).getSingle())
              .pendingSync,
          false,
        );
      },
    );
  }

  Future<int> bind(
    _Device device, {
    String gateway = 'shared-gateway',
    String channel = 'shared-session',
  }) async {
    final binding = await DriftHermesMessengerRepository(device.db).bindChannel(
      gatewayId: gateway,
      localDeviceId: device == desktop ? 'desktop' : 'phone',
      channelId: channel,
      displayName: 'Agent',
    );
    return binding.conversationId;
  }

  for (final newerFirst in [true, false]) {
    test(
      'Hermes latest offline toggle wins with newerFirst=$newerFirst',
      () async {
        final sourceId = await bind(desktop);
        final targetId = await bind(phone);
        await ConversationPreferencesStore(
          desktop.db,
        ).setBookmarked(sourceId, true);
        await ConversationPreferencesStore(
          phone.db,
        ).setBookmarked(targetId, true);
        await ConversationPreferencesStore(
          phone.db,
        ).setBookmarked(targetId, false);
        // Explicit times make this independent of scheduler/SQLite precision.
        await desktop.db.customStatement(
          'UPDATE conversation_preferences SET edited_at_micros = 1000001',
        );
        await phone.db.customStatement(
          'UPDATE conversation_preferences SET edited_at_micros = 1000002',
        );
        final first = newerFirst ? phone : desktop;
        final second = newerFirst ? desktop : phone;
        await first.push();
        await second.pull();
        await second.push();
        await first.pull();
        expect(
          (await desktop.repository.getConversation(sourceId))!.isBookmarked,
          false,
        );
        expect(
          (await phone.repository.getConversation(targetId))!.isBookmarked,
          false,
        );
        expect(
          (await desktop.db
                  .select(desktop.db.conversationPreferences)
                  .getSingle())
              .pendingSync,
          false,
        );
        expect(
          (await phone.db.select(phone.db.conversationPreferences).getSingle())
              .pendingSync,
          false,
        );
        expect(
          await desktop.client
              .pull(type: SyncEntityType.conversation)
              .then((p) => p.rows),
          isEmpty,
        );
      },
    );
  }

  test(
    'offline Hermes edit survives repository reconstruction and queued upload',
    () async {
      final id = await bind(desktop);
      await DriftHermesMessengerRepository(
        desktop.db,
      ).setBookmarkedLocally(id, bookmarked: true);
      expect(
        (await desktop.db
                .select(desktop.db.conversationPreferences)
                .getSingle())
            .pendingSync,
        true,
      );
      expect(
        (await desktop.db.select(desktop.db.syncQueue).getSingle()).entityType,
        'conversation_preference',
      );
      expect((await desktop.row).pendingSync, false);
      await desktop.push();
      await phone.pull();
      final targetId = await bind(phone);
      expect(
        (await phone.repository.getConversation(targetId))!.isBookmarked,
        true,
      );
    },
  );

  test(
    'preference arriving before an ordinary conversation applies when it arrives',
    () async {
      final conversation = await desktop.repository.createConversation(
        title: 'Later',
      );
      await desktop.repository.toggleBookmark(conversation.id);
      final preference = await desktop.db
          .select(desktop.db.conversationPreferences)
          .getSingle();
      await ConversationPreferenceSync(
        db: desktop.db,
        encryption: desktop.encryption,
        supabase: desktop.adapter,
        guard: SyncIdentityGuard.fromCurrentSession(
          currentSupabaseUserId: () => _userId,
        ),
      ).push(preference.id);
      await phone.pull();
      expect(await phone.db.select(phone.db.conversations).get(), isEmpty);
      expect(
        await phone.db.select(phone.db.conversationPreferences).get(),
        hasLength(1),
      );
      await desktop.push();
      await phone.pull();
      expect((await phone.row).isBookmarked, true);
    },
  );

  test(
    'old-client conversation round trip cannot erase the new preference',
    () async {
      await seed();
      await desktop.repository.toggleBookmark((await desktop.row).id);
      await desktop.push();
      final row = (await desktop.client.pull(
        type: SyncEntityType.conversation,
      )).rows.single;
      final data = await desktop.encryption.decryptConversation(
        EncryptedSyncData(
          encryptedContent: row.encryptedContent,
          nonce: row.nonce,
        ),
        context: SyncCiphertextContext(
          ownerUserId: _userId,
          recordType: 'sync_conversations',
          recordId: row.syncId,
          revision: row.revision,
        ),
      );
      data['is_bookmarked'] = false;
      final encrypted = await desktop.encryption.encryptJson(
        data,
        context: SyncCiphertextContext(
          ownerUserId: _userId,
          recordType: 'sync_conversations',
          recordId: row.syncId,
          revision: row.revision + 1,
        ),
      );
      await desktop.adapter.from('sync_conversations').upsert({
        'user_id': _userId,
        'sync_id': row.syncId,
        'encrypted_data': encrypted.encryptedContent,
        'nonce': encrypted.nonce,
        'revision': row.revision + 1,
        'base_revision': row.revision,
        'is_deleted': false,
      }, onConflict: 'user_id,sync_id');
      await phone.pull();
      expect((await phone.row).isBookmarked, true);
      expect(
        (await phone.db.select(phone.db.conversationPreferences).getSingle())
            .isBookmarked,
        true,
      );
      // The pull queues a corrected legacy mirror without another user edit.
      await phone.push();
      final mirrored = (await phone.client.pull(
        type: SyncEntityType.conversation,
      )).rows.single;
      final legacyPayload = await phone.encryption.decryptConversation(
        EncryptedSyncData(
          encryptedContent: mirrored.encryptedContent,
          nonce: mirrored.nonce,
        ),
        context: SyncCiphertextContext(
          ownerUserId: _userId,
          recordType: 'sync_conversations',
          recordId: mirrored.syncId,
          revision: mirrored.revision,
        ),
      );
      expect(legacyPayload['is_bookmarked'], true);
      await desktop.pull();
      expect((await desktop.row).isBookmarked, true);
    },
  );

  test('same channel on another gateway never inherits a favorite', () async {
    final id = await bind(desktop, gateway: 'one');
    await ConversationPreferencesStore(desktop.db).setBookmarked(id, true);
    await desktop.push();
    await phone.pull();
    final other = await bind(phone, gateway: 'two');
    expect(
      (await phone.repository.getConversation(other))!.isBookmarked,
      false,
    );
  });

  test(
    'first preference push uses -1, then its acknowledged revision',
    () async {
      final bases = <int?>[];
      desktop.adapter.onUpsertPayload = (table, rows) {
        if (table == ConversationPreferenceSync.table) {
          bases.add(rows.single['base_revision'] as int?);
        }
      };
      final id = await bind(desktop);
      final store = ConversationPreferencesStore(desktop.db);
      await store.setBookmarked(id, true);
      expect(
        (await desktop.db
                .select(desktop.db.conversationPreferences)
                .getSingle())
            .serverRevision,
        0,
      );
      await desktop.push();
      await store.setBookmarked(id, false);
      await desktop.push();
      expect(bases, [-1, 1]);
      final ack = await desktop.db
          .select(desktop.db.conversationPreferences)
          .getSingle();
      expect(ack.serverRevision, 2);
      expect(ack.pendingSync, false);
    },
  );

  for (final manual in [false, true]) {
    for (final attempt in [1, SyncQueueManager.maxRetries]) {
      test('legacy preference conflict recovers on '
          '${manual ? 'Retry' : 'next cycle'} at attempt $attempt', () async {
        final id = await bind(desktop, channel: 'private-repair-content');
        await ConversationPreferencesStore(desktop.db).setBookmarked(id, true);
        // Reproduce persisted state from 1.5.197, including its old base.
        await desktop.db.customStatement(
          'UPDATE sync_queue SET base_revision = 0, retry_count = ?, '
          'has_attempted_write = 1, last_attempt = ?, error_message = ?',
          [
            SyncQueueManager.maxRetries,
            DateTime.now().millisecondsSinceEpoch ~/ 1000,
            'SYNC_REVISION_CONFLICT_RETRY attempt=$attempt local_base=0',
          ],
        );
        expect(await desktop.queue.getPendingOperations(), isEmpty);
        final logs = captureServiceFailureLogs();
        // Reconstruction also exercises the startup path without process state.
        final restarted = SyncQueueManager(desktop.db);
        if (manual) {
          await restarted.resetFailedOperations();
        } else {
          await restarted.rederiveBaseRevisionsAfterConflict();
        }
        final eligible = (await restarted.getPendingOperations()).single;
        expect(eligible.baseRevision, isNull);
        expect(eligible.retryCount, 0);
        expect(eligible.hasAttemptedWrite, false);
        expect(eligible.lastAttempt, isNull);
        expect(eligible.errorMessage, isNull);
        // Repeated maintenance cannot keep resetting future conflicts.
        await restarted.rederiveBaseRevisionsAfterConflict();
        final repairs = logs.where(
          (line) => line.contains('action=repair_unacknowledged_preferences'),
        );
        expect(repairs, hasLength(1));
        expect(
          repairs.single,
          contains('event=sync.queue_maintenance.observed'),
        );
        expect(repairs.single, contains('count=1'));
        expect(repairs.single, isNot(contains('private-repair-content')));
        await desktop.push();
        expect(await desktop.db.select(desktop.db.syncQueue).get(), isEmpty);
        await phone.pull();
        final target = await bind(phone, channel: 'private-repair-content');
        expect(
          (await phone.repository.getConversation(target))!.isBookmarked,
          true,
        );
      });
    }

    test('acknowledged preference conflict stays held on '
        '${manual ? 'Retry' : 'next cycle'} until a newer revision', () async {
      final id = await bind(desktop);
      await ConversationPreferencesStore(desktop.db).setBookmarked(id, true);
      await desktop.push();
      await ConversationPreferencesStore(desktop.db).setBookmarked(id, false);
      final queue = await desktop.db.select(desktop.db.syncQueue).getSingle();
      await desktop.queue.markRevisionConflictFailed(queue.id);
      final before = await desktop.db.select(desktop.db.syncQueue).getSingle();
      final logs = captureServiceFailureLogs();
      if (manual) {
        await desktop.queue.resetFailedOperations();
      } else {
        await desktop.queue.rederiveBaseRevisionsAfterConflict();
      }
      expect(await desktop.db.select(desktop.db.syncQueue).getSingle(), before);
      expect(await desktop.queue.getPendingOperations(), isEmpty);
      expect(
        logs.join('\n'),
        isNot(contains('repair_unacknowledged_preferences')),
      );
      await desktop.db
          .update(desktop.db.conversationPreferences)
          .write(
            const ConversationPreferencesCompanion(serverRevision: Value(2)),
          );
      if (manual) {
        await desktop.queue.resetFailedOperations();
      } else {
        await desktop.queue.rederiveBaseRevisionsAfterConflict();
      }
      expect(
        (await desktop.queue.getPendingOperations()).single.baseRevision,
        2,
      );
    });
  }

  test('push cycle repairs a legacy hold without manual maintenance', () async {
    final id = await bind(desktop);
    await ConversationPreferencesStore(desktop.db).setBookmarked(id, true);
    await desktop.db.customStatement(
      'UPDATE sync_queue SET base_revision = 0, retry_count = 5, '
      "error_message = 'SYNC_REVISION_CONFLICT_RETRY attempt=1 local_base=0'",
    );
    final logs = captureServiceFailureLogs();
    await desktop.push();
    expect(await desktop.db.select(desktop.db.syncQueue).get(), isEmpty);
    expect(
      (await desktop.db.select(desktop.db.conversationPreferences).getSingle())
          .serverRevision,
      1,
    );
    expect(
      logs.join('\n'),
      contains('action=repair_unacknowledged_preferences'),
    );
  });

  for (final manual in [false, true]) {
    test(
      'repair preserves other holds on ${manual ? 'Retry' : 'next cycle'}',
      () async {
        // Only the precise legacy create bug is repairable. In particular, a
        // failed corrected create must not gain an unlimited retry budget.
        final cases = [
          (
            entity: 'conversation_preference',
            base: null,
            revision: 0,
            marker: 0,
          ),
          (entity: 'conversation_preference', base: 0, revision: 1, marker: 1),
          (entity: 'conversation_preference', base: 0, revision: 0, marker: 1),
          (entity: 'message', base: 0, revision: 0, marker: 0),
        ];
        for (var i = 0; i < cases.length; i++) {
          final item = cases[i];
          final preferenceId = await desktop.db
              .into(desktop.db.conversationPreferences)
              .insert(
                ConversationPreferencesCompanion.insert(
                  identity: '["hermes","private-hold-content","$i"]',
                  syncId: 'held-$i',
                  isBookmarked: true,
                  editedAtMicros: 1,
                  serverRevision: Value(item.revision),
                ),
              );
          await desktop.db
              .into(desktop.db.syncQueue)
              .insert(
                SyncQueueCompanion.insert(
                  entityType: item.entity,
                  entityId: preferenceId,
                  syncId: Value('held-$i'),
                  operation: SyncOperation.update,
                  baseRevision: Value(item.base),
                  retryCount: const Value(SyncQueueManager.maxRetries),
                  hasAttemptedWrite: const Value(true),
                  errorMessage: Value(
                    'SYNC_REVISION_CONFLICT_RETRY attempt=5 '
                    'local_base=${item.marker}',
                  ),
                ),
              );
        }
        final before = await desktop.db.select(desktop.db.syncQueue).get();
        final logs = captureServiceFailureLogs();
        if (manual) {
          await desktop.queue.resetFailedOperations();
        } else {
          await desktop.queue.rederiveBaseRevisionsAfterConflict();
        }
        expect(await desktop.db.select(desktop.db.syncQueue).get(), before);
        expect(
          logs.join('\n'),
          isNot(contains('repair_unacknowledged_preferences')),
        );
      },
    );
  }

  test('preference push exports SQLSTATE without server content', () async {
    installPlatformFailureClassifier();
    final capture = SilentErrorLogCapture()..install();
    addTearDown(capture.clear);
    final id = await bind(desktop);
    await ConversationPreferencesStore(desktop.db).setBookmarked(id, true);
    desktop.adapter.beforeUpsert = (table) {
      if (table == 'sync_conversation_preferences') {
        throw const PostgrestException(
          code: 'P0001',
          message: 'private-canary',
          details: 'private-canary',
          hint: 'private-canary',
        );
      }
    };
    final preference = await desktop.db
        .select(desktop.db.conversationPreferences)
        .getSingle();
    final sync = ConversationPreferenceSync(
      db: desktop.db,
      encryption: desktop.encryption,
      supabase: desktop.adapter,
      guard: SyncIdentityGuard.fromCurrentSession(
        currentSupabaseUserId: () => _userId,
      ),
    );
    await expectLater(
      sync.push(preference.id),
      throwsA(isA<PostgrestException>()),
    );
    for (final event in [
      'performance.bounded_operation.failed',
      'sync.preference_push.failed',
    ]) {
      final receipt = capture.lines.singleWhere(
        (line) =>
            line.contains('event=$event') &&
            (event != 'performance.bounded_operation.failed' ||
                line.contains('entityType=conversation_preference')),
      );
      expect(receipt, contains('serverCode=P0001'));
    }
    expect(
      (await desktop.db.select(desktop.db.conversationPreferences).getSingle())
          .pendingSync,
      isTrue,
    );
    expect(capture.lines.join(), isNot(contains('private-canary')));
  });

  test('preference pull failures have a content-free typed event', () async {
    final logs = captureServiceFailureLogs();
    phone.adapter.beforeSelect = (table) {
      if (table == 'sync_conversation_preferences') {
        throw StateError('private-failure-content');
      }
    };
    final sync = ConversationPreferenceSync(
      db: phone.db,
      encryption: phone.encryption,
      supabase: phone.adapter,
      guard: SyncIdentityGuard.fromCurrentSession(
        currentSupabaseUserId: () => _userId,
      ),
    );
    await expectLater(sync.pull(BigInt.zero), throwsStateError);
    expect(logs.join('\n'), contains('event=sync.preference_pull.failed'));
    expect(logs.join('\n'), contains('errorCode=sync_preference_failed'));
    expect(logs.join('\n'), isNot(contains('private-failure-content')));
  });

  test(
    'late upload after timeout is reconciled without a second write',
    () async {
      final logs = captureServiceFailureLogs();
      final id = await bind(desktop);
      await ConversationPreferencesStore(desktop.db).setBookmarked(id, true);
      final preference = await desktop.db
          .select(desktop.db.conversationPreferences)
          .getSingle();
      final release = Completer<void>();
      final landed = Completer<void>();
      var writes = 0;
      desktop.adapter.beforeUpsert = (table) async {
        if (table == 'sync_conversation_preferences') {
          writes++;
          await release.future;
        }
      };
      desktop.adapter.afterUpsert = (table) {
        if (table == 'sync_conversation_preferences') landed.complete();
      };
      final sync = ConversationPreferenceSync(
        db: desktop.db,
        encryption: desktop.encryption,
        supabase: desktop.adapter,
        guard: SyncIdentityGuard.fromCurrentSession(
          currentSupabaseUserId: () => _userId,
        ),
        timeouts: const SyncTimeouts(write: Duration(milliseconds: 50)),
      );
      await expectLater(
        sync.push(preference.id),
        throwsA(isA<BoundedRemoteTimeout>()),
      );
      expect(
        (await desktop.db
                .select(desktop.db.conversationPreferences)
                .getSingle())
            .pendingSync,
        true,
      );
      expect(logs.join('\n'), contains('event=sync.push.timed_out'));
      expect(
        logs.join('\n'),
        isNot(contains('event=sync.preference_push.failed')),
      );
      release.complete();
      await landed.future;
      await sync.push(preference.id);
      expect(writes, 1);
      expect(
        (await desktop.db
                .select(desktop.db.conversationPreferences)
                .getSingle())
            .pendingSync,
        false,
      );
      await phone.pull();
      final target = await bind(phone);
      expect(
        (await phone.repository.getConversation(target))!.isBookmarked,
        true,
      );
    },
  );

  test(
    'preference push failures retain the offline edit and log a code',
    () async {
      final logs = captureServiceFailureLogs();
      final id = await bind(desktop);
      await ConversationPreferencesStore(desktop.db).setBookmarked(id, true);
      desktop.adapter.beforeUpsert = (table) {
        if (table == 'sync_conversation_preferences') {
          throw StateError('private-failure-content');
        }
      };
      final preference = await desktop.db
          .select(desktop.db.conversationPreferences)
          .getSingle();
      final sync = ConversationPreferenceSync(
        db: desktop.db,
        encryption: desktop.encryption,
        supabase: desktop.adapter,
        guard: SyncIdentityGuard.fromCurrentSession(
          currentSupabaseUserId: () => _userId,
        ),
      );
      await expectLater(sync.push(preference.id), throwsStateError);
      expect(
        (await desktop.db
                .select(desktop.db.conversationPreferences)
                .getSingle())
            .pendingSync,
        true,
      );
      expect(logs.join('\n'), contains('event=sync.preference_push.failed'));
      expect(logs.join('\n'), contains('errorCode=sync_preference_failed'));
      expect(logs.join('\n'), isNot(contains('private-failure-content')));
    },
  );
  test('preference edit failures log a stable code without content', () async {
    final logs = captureServiceFailureLogs();
    await expectLater(
      ConversationPreferencesStore(desktop.db).setBookmarked(999, true),
      throwsStateError,
    );
    expect(logs.join('\n'), contains('event=sync.preference_edit.failed'));
    expect(logs.join('\n'), contains('errorCode=sync_preference_failed'));
    expect(
      await desktop.db.select(desktop.db.conversationPreferences).get(),
      isEmpty,
    );
  });
}
