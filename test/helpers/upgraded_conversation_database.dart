// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';

Future<AppDatabase> createUpgradedConversationDatabase() async {
  final root = await Directory('build').createTemp('agents-home-upgrade-');
  addTearDown(() => root.delete(recursive: true));
  final file = File('${root.path}/v66.sqlite');
  final before = AppDatabase.forTesting(NativeDatabase(file));
  // Remove every v67+ addition before seeding, just as the v67 migration test
  // does. Opening the file again must run the production migration ladder.
  await before.customSelect('SELECT 1 FROM conversations').get();
  for (final table in [
    'conversation_list_states',
    'hermes_conversation_mutations',
    'conversation_preferences',
  ]) {
    await before.customStatement('DROP TABLE $table');
  }
  for (final column in [
    'root_channel_id',
    'thread_id',
    'legacy_channel_id',
    'route_kind',
    'origin',
    'job_id',
    'remote_revision',
    'remote_deleted_at',
    'requested_model_id',
    'requested_provider_id',
    'requested_model_message_id',
  ]) {
    await before.customStatement(
      'ALTER TABLE hermes_channel_bindings DROP COLUMN $column',
    );
  }
  for (final column in ['display_label', 'conversation_topology_revision']) {
    await before.customStatement(
      'ALTER TABLE hermes_gateway_accounts DROP COLUMN $column',
    );
  }
  for (var id = 1; id <= 2; id++) {
    await before.customStatement(
      'INSERT INTO hermes_gateway_accounts (id,gateway_id,local_device_id,availability) '
      "VALUES ($id,'gateway-$id','device-$id','${id == 1 ? 'available' : 'unavailable'}')",
    );
  }
  for (var id = 1; id <= 35; id++) {
    final hermes = id > 30;
    await before.customStatement(
      'INSERT INTO conversations (id,title,kind,is_deleted,model_id,provider_id) '
      "VALUES ($id,'Saved chat $id','${hermes ? 'hermesRelay' : 'local'}',"
      "${id == 35 ? 1 : 0},${hermes ? 'NULL,NULL' : "'saved-model','openAi'"})",
    );
    await before.customStatement(
      'INSERT INTO messages (id,conversation_id,role,content,status) '
      "VALUES ($id,$id,'assistant','Saved answer $id','sent')",
    );
    if (hermes) {
      await before.customStatement(
        'INSERT INTO hermes_channel_bindings '
        '(id,gateway_account_id,conversation_id,channel_id,display_name,'
        'remote_parent_known,remote_parent_channel_id) '
        "VALUES ($id,${id.isEven ? 2 : 1},$id,'scope-$id','Saved agent $id',"
        "${id == 33 ? 0 : 1},${id == 32 ? "'scope-31'" : 'NULL'})",
      );
      await before.customStatement(
        'INSERT INTO hermes_message_bindings '
        '(channel_binding_id,local_message_id,author,direction,sequence) '
        "VALUES ($id,$id,'assistant','inbound',1)",
      );
    }
  }
  await before.customStatement('PRAGMA user_version = 66');
  await before.close();
  final after = AppDatabase.forTesting(
    NativeDatabase(file),
    localDataIdentity: LocalDataIdentity.authenticated('upgrade-owner'),
  );
  expect(
    (await after.customSelect('PRAGMA user_version').getSingle()).read<int>(
      'user_version',
    ),
    AppDatabase.currentSchemaVersion,
  );
  await after.customStatement(
    'INSERT INTO conversation_list_states (conversation_id,archived_at) VALUES (30,1700000000)',
  );
  await after.customStatement(
    'UPDATE hermes_channel_bindings SET remote_deleted_at=1700000000 WHERE id=34',
  );
  return after;
}
