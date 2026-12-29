// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/conversation_preferences_store.dart';
import 'package:unboundchat/core/database/tables.dart';

void main() {
  test('v67 favorites backfill once without activity or Hermes sync changes', () async {
    final root = await Directory('build').createTemp('preferences-v68-');
    addTearDown(() => root.delete(recursive: true));
    final file = File('${root.path}/old.sqlite');
    final before = AppDatabase.forTesting(NativeDatabase(file));
    await before.customStatement(
      "INSERT INTO conversations (id,title,sync_id,is_bookmarked,updated_at) VALUES (1,'ordinary','shared',1,100),(2,'false','other',0,200)",
    );
    await before.customStatement(
      "INSERT INTO conversations (id,title,kind,is_bookmarked,updated_at) VALUES (3,'Hermes','hermesRelay',1,300)",
    );
    await before.customStatement(
      "INSERT INTO hermes_gateway_accounts(id,gateway_id,local_device_id) VALUES (1,'gateway','device')",
    );
    await before.customStatement(
      "INSERT INTO hermes_channel_bindings(gateway_account_id,conversation_id,channel_id,display_name) VALUES (1,3,'session','Agent')",
    );
    await before.customStatement('DROP TABLE conversation_preferences');
    await before.customStatement('PRAGMA user_version = 67');
    await before.close();
    final after = AppDatabase.forTesting(NativeDatabase(file));
    final preferences = await after.select(after.conversationPreferences).get();
    expect(preferences, hasLength(2));
    expect(
      preferences.every(
        (p) => p.isBookmarked && p.pendingSync && p.editedAtMicros == 0,
      ),
      true,
    );
    final rows = await after.select(after.conversations).get();
    expect(rows.map((r) => r.updatedAt.millisecondsSinceEpoch), [
      100000,
      200000,
      300000,
    ]);
    expect(
      rows
          .singleWhere((r) => r.kind == ConversationKind.hermesRelay)
          .pendingSync,
      false,
    );
    expect(await after.select(after.syncQueue).get(), hasLength(2));
    await ConversationPreferencesStore(after).setBookmarked(1, false);
    await after.close();
    final reopened = AppDatabase.forTesting(NativeDatabase(file));
    addTearDown(reopened.close);
    expect(
      (await reopened.select(reopened.conversationPreferences).get()).where(
        (p) => p.isBookmarked,
      ),
      hasLength(1),
    );
    expect(
      (await reopened.select(reopened.conversationPreferences).get())
          .where((p) => !p.isBookmarked)
          .single
          .editedAtMicros,
      greaterThan(0),
    );
  });
}
