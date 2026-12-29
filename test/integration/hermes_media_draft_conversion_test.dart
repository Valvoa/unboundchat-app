// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart' as sqlite;
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';

// Exact controlled draft, captured before the approved role amendment.
const _draft =
    r'''CREATE TABLE "hermes_message_media" ("id" INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT, "message_binding_id" INTEGER NULL UNIQUE REFERENCES hermes_message_bindings (id) ON DELETE CASCADE, "asset_id" TEXT NOT NULL REFERENCES hermes_media_assets (asset_id), "asset_generation" INTEGER NOT NULL, "channel_binding_id" INTEGER NOT NULL REFERENCES hermes_channel_bindings (id) ON DELETE CASCADE, "direction" TEXT NOT NULL, "media_action_id" TEXT NULL UNIQUE, "relay_media_id" TEXT NULL, "event_id" TEXT NULL, "event_sequence" INTEGER NULL, "relay_account_generation" TEXT NULL, "relay_gateway_generation" TEXT NULL, "app_device_id" TEXT NULL, "app_device_generation" TEXT NULL, "capability_revision_at_event" INTEGER NULL, "responsibility" TEXT NULL, "remote_action_started_at" INTEGER NULL, "transfer_state" TEXT NOT NULL, "transfer_reason_code" TEXT NULL, "transfer_fence" INTEGER NOT NULL DEFAULT 0, "inbound_attempt_count" INTEGER NULL, "inbound_first_attempt_at" INTEGER NULL, "inbound_last_attempt_at" INTEGER NULL, "inbound_next_attempt_at" INTEGER NULL, "cancel_state" TEXT NOT NULL, "local_disposition" TEXT NULL, "local_disposition_reason" TEXT NULL, "relay_disposition" TEXT NULL, "restore_quarantined" INTEGER NOT NULL DEFAULT 0 CHECK ("restore_quarantined" IN (0, 1)), "created_at" INTEGER NOT NULL, "updated_at" INTEGER NOT NULL, CHECK (transfer_reason_code IN ('missing','integrity','cancelled','interrupted','timedOut','networkUnavailable','unavailable','permissionDenied','expired','restoredDeliveryUnknown','staleIdentity','staleCapability','quota','remoteRejected','malformedResponse')), CHECK (asset_generation BETWEEN 1 AND 9007199254740991), CHECK (transfer_fence BETWEEN 0 AND 9007199254740991), CHECK (direction IN ('inbound','outbound')), CHECK (transfer_state IN ('pending','attempting','outcomeUnknown','backoff','ready','failed','expired')), CHECK (cancel_state IN ('none','requested','attempting','outcomeUnknown','cancelled','rejectedCommitted')), CHECK (local_disposition IN ('saved','failed')), CHECK (relay_disposition IN ('saved','failed','expired','revoked')), CHECK (responsibility IN ('fallbackOnly','mediaRequired')), CHECK ((event_id IS NULL)=(event_sequence IS NULL)), CHECK (event_sequence IS NULL OR event_sequence BETWEEN 1 AND 9007199254740991), CHECK (capability_revision_at_event IS NULL OR capability_revision_at_event BETWEEN 1 AND 9007199254740991), CHECK (inbound_attempt_count IS NULL OR inbound_attempt_count BETWEEN 0 AND 9007199254740991), CHECK (relay_account_generation IS NULL OR (length(relay_account_generation)=36 AND substr(relay_account_generation,9,1)='-' AND substr(relay_account_generation,14,1)='-' AND substr(relay_account_generation,19,1)='-' AND substr(relay_account_generation,24,1)='-' AND (substr(relay_account_generation,1,8) || substr(relay_account_generation,10,4) || substr(relay_account_generation,15,4) || substr(relay_account_generation,20,4) || substr(relay_account_generation,25,12)) NOT GLOB '*[^0-9a-f]*' AND substr(relay_account_generation,15,1) GLOB '[1-5]' AND substr(relay_account_generation,20,1) GLOB '[89ab]')), CHECK (relay_gateway_generation IS NULL OR (length(relay_gateway_generation)=36 AND substr(relay_gateway_generation,9,1)='-' AND substr(relay_gateway_generation,14,1)='-' AND substr(relay_gateway_generation,19,1)='-' AND substr(relay_gateway_generation,24,1)='-' AND (substr(relay_gateway_generation,1,8) || substr(relay_gateway_generation,10,4) || substr(relay_gateway_generation,15,4) || substr(relay_gateway_generation,20,4) || substr(relay_gateway_generation,25,12)) NOT GLOB '*[^0-9a-f]*' AND substr(relay_gateway_generation,15,1) GLOB '[1-5]' AND substr(relay_gateway_generation,20,1) GLOB '[89ab]')), CHECK (app_device_id IS NULL OR (length(app_device_id)=36 AND substr(app_device_id,9,1)='-' AND substr(app_device_id,14,1)='-' AND substr(app_device_id,19,1)='-' AND substr(app_device_id,24,1)='-' AND (substr(app_device_id,1,8) || substr(app_device_id,10,4) || substr(app_device_id,15,4) || substr(app_device_id,20,4) || substr(app_device_id,25,12)) NOT GLOB '*[^0-9a-f]*' AND substr(app_device_id,15,1) GLOB '[1-5]' AND substr(app_device_id,20,1) GLOB '[89ab]')), CHECK (app_device_generation IS NULL OR (length(app_device_generation)=36 AND substr(app_device_generation,9,1)='-' AND substr(app_device_generation,14,1)='-' AND substr(app_device_generation,19,1)='-' AND substr(app_device_generation,24,1)='-' AND (substr(app_device_generation,1,8) || substr(app_device_generation,10,4) || substr(app_device_generation,15,4) || substr(app_device_generation,20,4) || substr(app_device_generation,25,12)) NOT GLOB '*[^0-9a-f]*' AND substr(app_device_generation,15,1) GLOB '[1-5]' AND substr(app_device_generation,20,1) GLOB '[89ab]')), CHECK (media_action_id IS NULL OR (length(media_action_id)=36 AND substr(media_action_id,9,1)='-' AND substr(media_action_id,14,1)='-' AND substr(media_action_id,19,1)='-' AND substr(media_action_id,24,1)='-' AND (substr(media_action_id,1,8) || substr(media_action_id,10,4) || substr(media_action_id,15,4) || substr(media_action_id,20,4) || substr(media_action_id,25,12)) NOT GLOB '*[^0-9a-f]*' AND substr(media_action_id,15,1) GLOB '[1-5]' AND substr(media_action_id,20,1) GLOB '[89ab]')), CHECK (relay_media_id IS NULL OR (length(relay_media_id)=36 AND substr(relay_media_id,9,1)='-' AND substr(relay_media_id,14,1)='-' AND substr(relay_media_id,19,1)='-' AND substr(relay_media_id,24,1)='-' AND (substr(relay_media_id,1,8) || substr(relay_media_id,10,4) || substr(relay_media_id,15,4) || substr(relay_media_id,20,4) || substr(relay_media_id,25,12)) NOT GLOB '*[^0-9a-f]*' AND substr(relay_media_id,15,1) GLOB '[1-5]' AND substr(relay_media_id,20,1) GLOB '[89ab]')), CHECK ((relay_account_generation IS NULL)=(relay_gateway_generation IS NULL) AND (relay_account_generation IS NULL)=(app_device_id IS NULL) AND (relay_account_generation IS NULL)=(app_device_generation IS NULL)), CHECK (remote_action_started_at IS NULL OR relay_account_generation IS NOT NULL), CHECK ((direction='outbound' AND message_binding_id IS NOT NULL AND media_action_id IS NOT NULL AND event_id IS NULL AND capability_revision_at_event IS NULL AND responsibility IS NULL AND inbound_attempt_count IS NULL AND inbound_first_attempt_at IS NULL AND inbound_last_attempt_at IS NULL AND inbound_next_attempt_at IS NULL) OR (direction='inbound' AND media_action_id IS NULL AND event_id IS NOT NULL AND relay_account_generation IS NOT NULL AND capability_revision_at_event IS NOT NULL AND responsibility IS NOT NULL AND inbound_attempt_count IS NOT NULL)), CHECK (COALESCE((local_disposition IS NULL AND local_disposition_reason IS NULL) OR (local_disposition='saved' AND local_disposition_reason IS NULL) OR (local_disposition='failed' AND local_disposition_reason='user_declined'),0)), UNIQUE(channel_binding_id,event_id))''';

void main() {
  for (final inbound in [false, true]) {
    for (final prebound in [false, if (inbound) true]) {
      for (final unknown in [false, true]) {
        test(
          'retained draft conversion preserves rows, inbound=$inbound prebound=$prebound unknown=$unknown',
          () async {
            final root = await Directory.systemTemp.createTemp(
              'hermes-media-draft-',
            );
            addTearDown(() => root.delete(recursive: true));
            final file = File('${root.path}/db.sqlite');
            var db = AppDatabase.forTesting(NativeDatabase(file));
            final repo = DriftHermesMessengerRepository(db);
            final channel = await repo.bindChannel(
              gatewayId: 'gateway',
              localDeviceId: 'device',
              channelId: 'channel',
              displayName: 'Synthetic',
            );
            await repo.queueText(
              conversationId: channel.conversationId,
              text: 'Synthetic',
            );
            final binding =
                (await db
                        .customSelect(
                          'SELECT id,channel_binding_id FROM hermes_message_bindings',
                        )
                        .getSingle())
                    .data;
            await db.customStatement(
              '''INSERT INTO hermes_media_assets(asset_id,generation,direction,kind,mime_type,display_name,local_name,state,created_at,updated_at)
        VALUES ('11111111-1111-4111-8111-111111111111',1,'outbound','document','text/plain','Synthetic','11111111-1111-4111-8111-111111111111.uhm','staging',1,1)''',
            );
            await db.customStatement('DROP TABLE hermes_message_media');
            await db.customStatement(
              unknown
                  ? _draft.replaceFirst(
                      '"created_at" INTEGER',
                      '"created_at" INT',
                    )
                  : _draft,
            );
            await db.customStatement(
              '''INSERT INTO hermes_message_media(id,message_binding_id,asset_id,asset_generation,channel_binding_id,direction,media_action_id,transfer_state,cancel_state,created_at,updated_at)
        VALUES (17,?,'11111111-1111-4111-8111-111111111111',1,?,'outbound','22222222-2222-4222-8222-222222222222','pending','none',1,1)''',
              [binding['id'], binding['channel_binding_id']],
            );
            if (inbound) {
              await db.customStatement('DELETE FROM hermes_outbox_items');
              await db.customStatement(
                "UPDATE hermes_message_bindings SET direction='inbound',client_message_id=NULL,relay_message_id='received-message'",
              );
              await db.customStatement(
                "UPDATE hermes_media_assets SET direction='inbound'",
              );
              await db.customStatement(
                '''UPDATE hermes_message_media SET direction='inbound',media_action_id=NULL,
          event_id='received-event',event_sequence=1,relay_media_id='22222222-2222-4222-8222-222222222222',
          relay_account_generation='11111111-1111-4111-8111-111111111111',
          relay_gateway_generation='11111111-1111-4111-8111-111111111111',
          app_device_id='11111111-1111-4111-8111-111111111111',
          app_device_generation='11111111-1111-4111-8111-111111111111',
          capability_revision_at_event=1,responsibility='mediaRequired',inbound_attempt_count=0''',
              );
            }
            if (prebound) {
              await db.customStatement(
                'UPDATE hermes_message_media SET message_binding_id=NULL',
              );
            }
            final before =
                (await db
                        .customSelect('SELECT * FROM hermes_message_media')
                        .getSingle())
                    .data;
            await db.close();
            db = AppDatabase.forTesting(NativeDatabase(file));
            if (unknown) {
              await expectLater(
                db.customSelect('SELECT * FROM hermes_message_media').get(),
                throwsStateError,
              );
              await db.close();
              final raw = sqlite.sqlite3.open(file.path);
              expect(
                raw.select('SELECT * FROM hermes_message_media').single,
                before,
              );
              expect(
                raw
                    .select('PRAGMA table_info(hermes_message_media)')
                    .any((row) => row['name'] == 'role'),
                isFalse,
              );
              raw.close();
            } else {
              final converted =
                  (await db
                          .customSelect('SELECT * FROM hermes_message_media')
                          .getSingle())
                      .data;
              expect(
                before.containsKey('original_transfer_authority'),
                isFalse,
              );
              expect(
                converted.containsKey('original_transfer_authority'),
                isFalse,
              );
              expect(converted, {
                ...before,
                'role': inbound ? 'receipt' : 'upload',
                'receipt_message_id': inbound && !prebound
                    ? 'received-message'
                    : null,
                // v51 adds the played stamp; this fixture is a document, so
                // the backfill leaves it unset for the inbound row too.
                'first_played_at': null,
              });
              expect(
                await db
                    .customSelect(
                      "SELECT name FROM sqlite_master WHERE name='hermes_message_media_draft'",
                    )
                    .get(),
                isEmpty,
              );
              expect(
                await db.customSelect('PRAGMA foreign_key_check').get(),
                isEmpty,
              );
              await db.close();
              db = AppDatabase.forTesting(NativeDatabase(file));
              expect(
                (await db
                        .customSelect('SELECT * FROM hermes_message_media')
                        .getSingle())
                    .data,
                converted,
              );
              await db.close();
            }
          },
        );
      }
    }
  }
}
