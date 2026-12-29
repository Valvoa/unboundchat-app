// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/services/sync/sync_auth_service.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';

import '../../../helpers/s7_retention_fixture.dart';

Future<void> _seedChat(AppDatabase db, String title, String message) async {
  final id = await db
      .into(db.conversations)
      .insert(ConversationsCompanion.insert(title: title));
  await db
      .into(db.messages)
      .insert(
        MessagesCompanion.insert(
          conversationId: id,
          content: message,
          role: MessageRole.user,
          status: MessageStatus.sent,
        ),
      );
}

Future<void> _expectChat(AppDatabase db, String title, String message) async {
  final conversation = await db.select(db.conversations).getSingle();
  expect(conversation.title, title);
  final stored = await db.select(db.messages).getSingle();
  expect(stored.conversationId, conversation.id);
  expect(stored.content, message);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('build-434 wipe -> S7 and the local chats are kept', () async {
    final fixture = await S7Fixture.start();
    final container = fixture.container;
    final guest = AppDatabase.unencryptedForTesting();
    try {
      await _seedChat(guest, 'Guest chat', 'Guest message');
    } finally {
      await guest.close();
    }
    final departedDb = container.read(databaseProvider);
    final departedFile = await AppDatabase.getDatabaseFile(identity: s7Account);
    await _seedChat(departedDb, 'Account chat', 'Account message');

    final auth = container.read(syncAuthProvider);
    expect(auth.isAuthenticated, isTrue);
    await fixture.applyBuild434Tombstone();
    expect(
      await auth.getCloudAccountState(),
      SyncCloudAccountState.accountWiped,
    );
    expect(await auth.ensureCurrentResetGeneration(), isFalse);

    final partition = container.read(localDataPartitionControllerProvider);
    expect(partition.isReady, isTrue);
    expect(partition.activeIdentity, s7Guest);
    expect(fixture.client.auth.currentUser, isNull);
    expect(container.read(syncAuthProvider).isAuthenticated, isFalse);
    expect(
      container.read(syncStoppedAccountFlagProvider),
      SyncStoppedAccountFlag.oldBuildWipe,
      reason: 'The wiped-account handler marks the signed-out session for S7',
    );

    final currentDb = container.read(databaseProvider);
    expect(currentDb, isNot(same(departedDb)));
    expect(currentDb.localDataIdentity, s7Guest);
    await _expectChat(currentDb, 'Guest chat', 'Guest message');
    expect(
      await departedFile.exists(),
      isTrue,
      reason: 'Account database kept',
    );
    final reopened = AppDatabase.unencryptedForTesting(identity: s7Account);
    try {
      await _expectChat(reopened, 'Account chat', 'Account message');
    } finally {
      await reopened.close();
    }
  });
}
