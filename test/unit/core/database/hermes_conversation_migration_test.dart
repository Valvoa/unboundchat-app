// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';

void main() {
  test(
    'v66 routes use only qualified evidence and preserve durable IDs',
    () async {
      final root = await Directory('build').createTemp('conversation-v67-');
      addTearDown(() => root.delete(recursive: true));
      final file = File('${root.path}/old.sqlite');
      final before = AppDatabase.forTesting(NativeDatabase(file));
      await before.customStatement(
        "INSERT INTO hermes_gateway_accounts "
        "(id,gateway_id,local_device_id,receive_cursor,acknowledged_cursor) "
        "VALUES (7,'gateway','device',91,90)",
      );
      for (var id = 1; id <= 3; id++) {
        await before.customStatement(
          "INSERT INTO conversations (id,title,kind) "
          "VALUES ($id,'keep $id','hermesRelay')",
        );
        await before.customStatement(
          'INSERT INTO hermes_channel_bindings '
          '(id,gateway_account_id,conversation_id,channel_id,display_name,'
          'remote_parent_known,remote_parent_channel_id) VALUES '
          "($id,7,$id,'scope$id','keep $id',${id == 3 ? 0 : 1},"
          "${id == 2 ? "'scope1'" : 'NULL'})",
        );
      }
      await before.customStatement(
        "INSERT INTO messages (id,conversation_id,role,content,status) "
        "VALUES (4,2,'user','saved','sending')",
      );
      await before.customStatement(
        "INSERT INTO hermes_message_bindings "
        "(id,channel_binding_id,local_message_id,author,direction,client_message_id) "
        "VALUES (5,2,4,'user','outbound','stable-client')",
      );
      await before.customStatement(
        'INSERT INTO hermes_outbox_items '
        '(id,message_binding_id,attempt_fence) VALUES (6,5,19)',
      );
      // Build a genuine v66 shape even after the app moves on to v67.
      for (final table in [
        'conversation_list_states',
        'hermes_conversation_mutations',
      ]) {
        await before.customStatement('DROP TABLE IF EXISTS $table');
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
        if (await before.columnExists('hermes_channel_bindings', column)) {
          await before.customStatement(
            'ALTER TABLE hermes_channel_bindings DROP COLUMN $column',
          );
        }
      }
      for (final column in [
        'display_label',
        'conversation_topology_revision',
      ]) {
        if (await before.columnExists('hermes_gateway_accounts', column)) {
          await before.customStatement(
            'ALTER TABLE hermes_gateway_accounts DROP COLUMN $column',
          );
        }
      }
      await before.customStatement('PRAGMA user_version = 66');
      await before.close();
      final after = AppDatabase.forTesting(NativeDatabase(file));
      addTearDown(after.close);
      expect(AppDatabase.currentSchemaVersion, 74);
      final rows = await after
          .customSelect('SELECT * FROM hermes_channel_bindings ORDER BY id')
          .get();
      expect(rows.map((r) => r.read<String>('route_kind')), [
        'legacyRoot',
        'legacyChild',
        'legacyUnresolved',
      ]);
      expect(rows.map((r) => r.readNullable<String>('root_channel_id')), [
        'scope1',
        'scope1',
        null,
      ]);
      expect(rows.map((r) => r.readNullable<String>('thread_id')), [
        null,
        'scope2',
        null,
      ]);
      expect(rows.map((r) => r.read<int>('id')), [1, 2, 3]);
      expect(rows.map((r) => r.read<String>('legacy_channel_id')), [
        'scope1',
        'scope2',
        'scope3',
      ]);
      expect(
        (await after
                .customSelect('SELECT * FROM hermes_outbox_items')
                .getSingle())
            .read<int>('attempt_fence'),
        19,
      );
      expect(
        (await after
                .customSelect('SELECT * FROM hermes_message_bindings')
                .getSingle())
            .read<String>('client_message_id'),
        'stable-client',
      );
      expect((await after.select(after.messages).getSingle()).content, 'saved');
      final gateway = await after
          .select(after.hermesGatewayAccounts)
          .getSingle();
      expect(gateway.receiveCursor, 91);
      expect(gateway.acknowledgedCursor, 90);
      expect(await after.tableExists('conversation_list_states'), isTrue);
      expect(await after.tableExists('hermes_conversation_mutations'), isTrue);
    },
  );
}
