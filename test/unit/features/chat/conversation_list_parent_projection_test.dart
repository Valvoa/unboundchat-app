// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart' show Value;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart'
    show HermesConversationRouteKind;
import 'package:unboundchat/features/chat/data/conversation_list_projection.dart';
import 'package:unboundchat/features/chat/domain/conversation_families.dart';
import 'package:unboundchat/features/chat/domain/conversation_list_item.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_conversation_address.dart';
import 'package:unboundchat/features/hermes/hermes_conversation_repository.dart';

import '../../../helpers/test_database.dart';

const _root = 'root';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late AppDatabase db;
  late DriftHermesMessengerRepository repository;
  late int rootId;

  setUp(() async {
    db = createTestDatabase();
    repository = DriftHermesMessengerRepository(db);
    rootId = (await repository.bindChannel(
      gatewayId: 'gateway',
      localDeviceId: 'device',
      channelId: _root,
      displayName: 'Morning brief',
    )).conversationId;
    await db.customStatement(
      'UPDATE hermes_gateway_accounts SET device_generation=?',
      ['generation'],
    );
    repository.setConversationAdmission(
      'gateway',
      const HermesConversationGatewayAdmission(
        deviceGeneration: 'generation',
        capabilityRevision: 1,
        rootChannelIds: [_root],
      ),
    );
  });
  tearDown(() async {
    await repository.settleIconAssignments();
    await db.close();
  });

  Future<void> applyThread(
    String id, {
    String? parent = _root,
    HermesConversationOrigin origin = HermesConversationOrigin.cron,
    int revision = 1,
  }) async {
    final result = await repository.applyConversationSnapshot(
      HermesConversationSnapshot(
        gatewayId: 'gateway',
        deviceGeneration: 'generation',
        capabilityRevision: 1,
        topologyRevision: 1,
        conversations: [
          HermesConversationSnapshotEntry(
            address: HermesConversationAddress(
              gatewayId: 'gateway',
              rootChannelId: _root,
              remoteConversationId: id,
            ),
            threadId: id,
            legacyChannelId: null,
            parentConversationId: parent,
            title: 'Morning brief',
            origin: origin,
            jobId: null,
            deleted: false,
            createdAt: DateTime.utc(2026, 11, 17, 6),
            updatedAt: DateTime.utc(2026, 11, 17, 6, 5),
            revision: revision,
          ),
        ],
      ),
      complete: false,
    );
    expect(result.outcome, HermesConversationOutcome.accepted);
  }

  Future<ConversationListItem> item(String channelId) async {
    final binding = await (db.select(
      db.hermesChannelBindings,
    )..where((t) => t.channelId.equals(channelId))).getSingle();
    final rows = await ConversationListProjection(db).watch().first;
    return rows.singleWhere(
      (row) => row.localConversationId == binding.conversationId,
    );
  }

  Future<ConversationFamilyRole> roleInAllChats(String channelId) async {
    final id = (await item(channelId)).localConversationId;
    final rows = shapeConversationFamilies(
      await ConversationListProjection(db).watch().first,
    ).whereType<ConversationListRow>();
    return rows.singleWhere((row) => row.item.localConversationId == id).role;
  }

  const groupedUnderRoot = ConversationFamilyThread(
    parentTitle: 'Morning brief',
    dateTitle: true,
  );

  // The relay clears the parent when a scheduled job's first delivery takes
  // an agent thread over, so a device that slept sees only that version.
  test('a scheduled thread first seen without a parent groups under its '
      'root chat', () async {
    await applyThread('thread', parent: null, revision: 2);
    final binding = await (db.select(
      db.hermesChannelBindings,
    )..where((t) => t.channelId.equals('thread'))).getSingle();
    expect(binding.remoteParentKnown, isTrue);
    expect(binding.remoteParentChannelId, isNull);
    expect((await item('thread')).parentConversationId, rootId);
    expect(await roleInAllChats('thread'), groupedUnderRoot);
    expect(
      await roleInAllChats(_root),
      const ConversationFamilyParent(threadCount: 1),
    );
  });

  test('a scheduled thread saved before parents were stored groups under its '
      'root chat once a replay records the empty parent', () async {
    await applyThread('thread', parent: null, revision: 2);
    await db.customStatement(
      'UPDATE hermes_channel_bindings SET remote_parent_known=0, '
      "remote_parent_channel_id=NULL WHERE channel_id='thread'",
    );
    expect((await item('thread')).parentConversationId, isNull);
    await applyThread('thread', parent: null, revision: 2);
    final binding = await (db.select(
      db.hermesChannelBindings,
    )..where((t) => t.channelId.equals('thread'))).getSingle();
    expect(binding.remoteParentKnown, isTrue);
    expect(binding.remoteParentChannelId, isNull);
    expect((await item('thread')).parentConversationId, rootId);
    expect(await roleInAllChats('thread'), groupedUnderRoot);
  });

  test('a user-made relay chat without a parent stays flat', () async {
    await applyThread(
      'user-chat',
      parent: null,
      origin: HermesConversationOrigin.user,
    );
    final binding = await (db.select(
      db.hermesChannelBindings,
    )..where((t) => t.channelId.equals('user-chat'))).getSingle();
    expect(binding.routeKind, HermesConversationRouteKind.thread);
    expect((await item('user-chat')).parentConversationId, isNull);
    expect(await roleInAllChats('user-chat'), const ConversationFamilyNone());
    expect(await roleInAllChats(_root), const ConversationFamilyNone());
  });

  test('a scheduled thread without a parent shows on its own when its root '
      'chat is deleted or archived', () async {
    await applyThread('thread', parent: null, revision: 2);
    await (db.update(db.conversations)..where((t) => t.id.equals(rootId)))
        .write(const ConversationsCompanion(isDeleted: Value(true)));
    expect((await item('thread')).parentConversationId, isNull);
    expect(
      await roleInAllChats('thread'),
      const ConversationFamilyFlatThread(),
    );
    await (db.update(db.conversations)..where((t) => t.id.equals(rootId)))
        .write(const ConversationsCompanion(isDeleted: Value(false)));
    await db.customStatement(
      'UPDATE hermes_channel_bindings SET remote_deleted_at=1 '
      "WHERE channel_id='root'",
    );
    expect((await item('thread')).parentConversationId, isNull);
    expect(
      await roleInAllChats('thread'),
      const ConversationFamilyFlatThread(),
    );
    await db.customStatement(
      'UPDATE hermes_channel_bindings SET remote_deleted_at=NULL '
      "WHERE channel_id='root'",
    );
    await ConversationListProjection(db).setArchived(rootId, archived: true);
    expect(
      await roleInAllChats('thread'),
      const ConversationFamilyFlatThread(),
    );
  });

  test(
    'a descriptor thread projects its local parent and creation time',
    () async {
      await applyThread('thread');
      final thread = await item('thread');
      expect(thread.parentConversationId, rootId);
      expect(thread.createdAt.toUtc(), DateTime.utc(2026, 11, 17, 6));
      expect((await item(_root)).parentConversationId, isNull);
    },
  );

  test(
    'a parent known only on another gateway account is not resolved',
    () async {
      await repository.bindChannel(
        gatewayId: 'foreign',
        localDeviceId: 'device',
        channelId: 'shared-parent',
        displayName: 'Foreign',
      );
      await applyThread('thread', parent: 'shared-parent');
      expect((await item('thread')).parentConversationId, isNull);
    },
  );

  test('a deleted or remote-deleted parent is not resolved', () async {
    await applyThread('thread');
    await (db.update(db.conversations)..where((t) => t.id.equals(rootId)))
        .write(const ConversationsCompanion(isDeleted: Value(true)));
    expect((await item('thread')).parentConversationId, isNull);
    await (db.update(db.conversations)..where((t) => t.id.equals(rootId)))
        .write(const ConversationsCompanion(isDeleted: Value(false)));
    expect((await item('thread')).parentConversationId, rootId);
    await db.customStatement(
      'UPDATE hermes_channel_bindings SET remote_deleted_at=1 '
      "WHERE channel_id='root'",
    );
    expect((await item('thread')).parentConversationId, isNull);
  });

  test('a bad stored creation time keeps the chat and falls back', () async {
    await applyThread('thread');
    await db.customStatement(
      "UPDATE conversations SET created_at='not a time' "
      'WHERE id=(SELECT conversation_id FROM hermes_channel_bindings '
      "WHERE channel_id='thread')",
    );
    final thread = await item('thread');
    expect(thread.createdAt, thread.activityAt);
    expect(thread.parentConversationId, rootId);
  });

  test('an unknown remote parent is not resolved', () async {
    await applyThread('thread');
    await db.customStatement(
      'UPDATE hermes_channel_bindings SET remote_parent_known=0 '
      "WHERE channel_id='thread'",
    );
    expect((await item('thread')).parentConversationId, isNull);
  });
}
