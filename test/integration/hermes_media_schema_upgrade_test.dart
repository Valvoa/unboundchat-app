// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';

void main() {
  for (final upgrade in [false, true]) {
    test('media schema enforces durable fences, upgrade=$upgrade', () async {
      final root = await Directory.systemTemp.createTemp(
        'hermes-media-schema-',
      );
      addTearDown(() => root.delete(recursive: true));
      final file = File('${root.path}/database.sqlite');
      var db = AppDatabase.forTesting(NativeDatabase(file));
      final repository = DriftHermesMessengerRepository(db);
      final channel = await repository.bindChannel(
        gatewayId: 'synthetic-gateway',
        localDeviceId: '11111111-1111-4111-8111-111111111111',
        channelId: 'synthetic-channel',
        displayName: 'Synthetic files',
      );
      await repository.queueText(
        conversationId: channel.conversationId,
        text: 'Synthetic',
      );
      final previous =
          (await db
                  .customSelect('SELECT * FROM hermes_message_bindings')
                  .getSingle())
              .data;
      if (upgrade) {
        await db.customStatement('DROP TABLE hermes_message_media');
        await db.customStatement('DROP TABLE hermes_media_assets');
        await db.customStatement('PRAGMA user_version=49');
        await db.close();
        db = AppDatabase.forTesting(NativeDatabase(file));
      }
      addTearDown(() => db.close());
      expect(
        (await db.customSelect('PRAGMA user_version').getSingle())
            .data
            .values
            .single,
        AppDatabase.currentSchemaVersion,
      );
      expect(
        (await db
                .customSelect('SELECT * FROM hermes_message_bindings')
                .getSingle())
            .data,
        previous,
      );
      const asset = '22222222-2222-4222-8222-222222222222';
      await db.customStatement(
        '''
        INSERT INTO hermes_media_assets(asset_id,generation,direction,kind,
          mime_type,display_name,local_name,state,created_at,updated_at)
        VALUES (?,1,'outbound','document','text/plain','Synthetic',?,'staging',1,1)
      ''',
        [asset, '$asset.uhm'],
      );
      await expectLater(
        db.customStatement("UPDATE hermes_media_assets SET state='ready'"),
        throwsA(anything),
      );
      final hash = 'a' * 64;
      await db.customStatement(
        '''
        UPDATE hermes_media_assets SET plaintext_size=1,plaintext_sha256=?,
          local_ciphertext_size=100,local_ciphertext_sha256=?,envelope_version=1,key_version=1,
          state='ready'
      ''',
        [hash, hash],
      );
      await expectLater(
        db.customStatement('UPDATE hermes_media_assets SET key_version=NULL'),
        throwsA(anything),
      );
      final binding = previous['id'];
      await expectLater(
        db.customStatement(
          "INSERT INTO hermes_message_media(role,message_binding_id,asset_id,asset_generation,channel_binding_id,"
          "direction,media_action_id,transfer_state,cancel_state,created_at,updated_at) "
          "VALUES ('upload',?,?,2,?,'outbound','33333333-3333-4333-8333-333333333333','pending','none',1,1)",
          [binding, asset, previous['channel_binding_id']],
        ),
        throwsA(anything),
      );

      await db.customStatement(
        '''
        INSERT INTO hermes_message_media(role,message_binding_id,asset_id,asset_generation,
          channel_binding_id,direction,media_action_id,transfer_state,cancel_state,
          created_at,updated_at)
        VALUES ('upload',?,?,1,?,'outbound','33333333-3333-4333-8333-333333333333','pending','none',1,1)
      ''',
        [binding, asset, previous['channel_binding_id']],
      );
      await expectLater(
        db.customStatement(
          "UPDATE hermes_message_media SET relay_account_generation='44444444-4444-4444-8444-444444444444'",
        ),
        throwsA(anything),
      );
      await expectLater(
        db.customStatement(
          'UPDATE hermes_message_media SET remote_action_started_at=1',
        ),
        throwsA(anything),
      );
      await expectLater(
        db.customStatement(
          'UPDATE hermes_message_media SET inbound_attempt_count=0',
        ),
        throwsA(anything),
      );
      await expectLater(
        db.customStatement(
          "UPDATE hermes_message_media SET local_disposition='failed'",
        ),
        throwsA(anything),
      );
      await db.customStatement('''
        UPDATE hermes_message_media SET
          relay_account_generation='44444444-4444-4444-8444-444444444444',
          relay_gateway_generation='55555555-5555-4555-8555-555555555555',
          app_device_id='11111111-1111-4111-8111-111111111111',
          app_device_generation='66666666-6666-4666-8666-666666666666',
          remote_action_started_at=1
      ''');
      await expectLater(
        db.customStatement(
          "UPDATE hermes_message_media SET app_device_generation='77777777-7777-4777-8777-777777777777'",
        ),
        throwsA(anything),
      );
      await db.customStatement(
        'UPDATE hermes_message_media SET restore_quarantined=1,transfer_fence=1',
      );
      await expectLater(
        db.customStatement(
          'UPDATE hermes_message_media SET restore_quarantined=0',
        ),
        throwsA(anything),
      );
      await expectLater(
        db.customStatement('UPDATE hermes_message_media SET transfer_fence=0'),
        throwsA(anything),
      );
      // The upload owns no receipt. Its echo has a separate durable owner.
      await db.customStatement('''
        INSERT INTO hermes_message_media(role,message_binding_id,asset_id,asset_generation,
          channel_binding_id,direction,receipt_message_id,relay_media_id,event_id,event_sequence,
          relay_account_generation,relay_gateway_generation,app_device_id,app_device_generation,
          capability_revision_at_event,responsibility,inbound_attempt_count,
          transfer_state,cancel_state,restore_quarantined,transfer_fence,created_at,updated_at)
        SELECT 'receipt',message_binding_id,asset_id,asset_generation,channel_binding_id,
          direction,'synthetic-message','88888888-8888-4888-8888-888888888888','echo',1,
          relay_account_generation,relay_gateway_generation,app_device_id,app_device_generation,
          1,'mediaRequired',0,'pending','none',1,1,1,1
        FROM hermes_message_media WHERE role='upload'
      ''');
      await db.customStatement(
        "UPDATE hermes_media_assets SET state='unavailable'",
      );
      await expectLater(
        db.customStatement(
          "UPDATE hermes_message_media SET local_disposition='saved' WHERE role='receipt'",
        ),
        throwsA(anything),
      );
      await db.customStatement("UPDATE hermes_media_assets SET state='ready'");
      await db.customStatement(
        "UPDATE hermes_message_media SET local_disposition='saved' WHERE role='receipt'",
      );
      await db.close();
      db = AppDatabase.forTesting(NativeDatabase(file));
      final restored = await db
          .customSelect(
            "SELECT * FROM hermes_message_media WHERE role='receipt'",
          )
          .getSingle();
      expect(restored.read<int>('restore_quarantined'), 1);
      expect(restored.read<String>('local_disposition'), 'saved');
      expect(restored.read<int>('transfer_fence'), 1);
      await DriftHermesMessengerRepository(db).quarantineRestoredCandidate();
      await DriftHermesMessengerRepository(db).quarantineRestoredCandidate();
      final quarantined = await db
          .customSelect(
            "SELECT * FROM hermes_message_media WHERE role='receipt'",
          )
          .getSingle();
      expect(quarantined.read<int>('transfer_fence'), 3);
      expect(quarantined.read<int>('restore_quarantined'), 1);
      expect(
        quarantined.read<String>('app_device_generation'),
        '66666666-6666-4666-8666-666666666666',
      );
      expect(quarantined.read<String>('local_disposition'), 'saved');
    });
  }
}
