// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart';

import '../database.dart';

/// Converts only the recognized, controlled, unshipped draft-v50 link shape.
/// The transaction retains all old rows if any new invariant rejects them.
/// An unsaved old prebinding has no message identity to invent. It stays
/// prebound until an authenticated replay supplies that missing fact.
Future<void> convertDraftHermesMediaSchema(Migrator m, AppDatabase db) async {
  if (!await db.tableExists('hermes_message_media') ||
      await db.columnExists('hermes_message_media', 'role')) {
    return;
  }
  final schema = await db
      .customSelect(
        "SELECT sql FROM sqlite_master WHERE type='table' AND name='hermes_message_media'",
      )
      .getSingle();
  if (sha256.convert(utf8.encode(schema.read<String>('sql'))).toString() !=
      '22917a04e0b1531d1782a2523f41072b7127d208144f9a58923bc84098b2fe5a') {
    throw StateError('Unrecognized draft media schema');
  }
  await db.transaction(() async {
    final columns = await db
        .customSelect('PRAGMA table_info(hermes_message_media)')
        .get();
    final names = columns
        .map((row) => '"${row.read<String>('name')}"')
        .join(',');
    final triggers = await db
        .customSelect(
          "SELECT name FROM sqlite_master WHERE type='trigger' AND tbl_name='hermes_message_media'",
        )
        .get();
    for (final trigger in triggers) {
      if (!const {
        'hermes_media_immutable_identity',
        'hermes_media_binding_insert',
        'hermes_media_binding_update',
        'hermes_media_saved_insert',
        'hermes_media_saved_update',
      }.contains(trigger.read<String>('name'))) {
        throw StateError('Unrecognized draft media trigger');
      }
      final name = trigger.read<String>('name').replaceAll('"', '""');
      await db.customStatement('DROP TRIGGER "$name"');
    }
    await db.customStatement(
      'ALTER TABLE hermes_message_media RENAME TO hermes_message_media_draft',
    );
    await m.createTable(db.hermesMessageMedia);
    await createHermesMediaConstraints(db);
    await db.customStatement('''
      INSERT INTO hermes_message_media ($names,role,receipt_message_id)
      SELECT $names,CASE direction WHEN 'outbound' THEN 'upload'
        WHEN 'inbound' THEN 'receipt' END,
        CASE direction WHEN 'inbound' THEN (SELECT b.relay_message_id
          FROM hermes_message_bindings b WHERE b.id=message_binding_id) END
      FROM hermes_message_media_draft
    ''');
    if ((await db
            .customSelect('PRAGMA foreign_key_check(hermes_message_media)')
            .get())
        .isNotEmpty) {
      throw StateError('Invalid draft media ownership');
    }
    await db.customStatement('DROP TABLE hermes_message_media_draft');
  });
}

/// The single media migration includes the later transfer and receipt fences.
Future<void> migrateToV50(Migrator m, AppDatabase db) async {
  if (!await db.tableExists('hermes_media_assets')) {
    await m.createTable(db.hermesMediaAssets);
  }
  if (!await db.tableExists('hermes_message_media')) {
    await m.createTable(db.hermesMessageMedia);
  }
  await convertDraftHermesMediaSchema(m, db);
  await createHermesMediaConstraints(db);
}

/// Cross-row invariants shared by fresh installs and upgrades.
Future<void> createHermesMediaConstraints(AppDatabase db) async {
  await db.customStatement(
    "CREATE UNIQUE INDEX IF NOT EXISTS hermes_media_upload_binding ON hermes_message_media(message_binding_id) WHERE role='upload'",
  );
  await db.customStatement(
    "CREATE UNIQUE INDEX IF NOT EXISTS hermes_media_receipt_identity ON hermes_message_media(channel_binding_id,relay_account_generation,relay_gateway_generation,app_device_id,app_device_generation,event_id) WHERE role='receipt'",
  );
  for (final event in ['INSERT', 'UPDATE']) {
    await db.customStatement('''
      CREATE TRIGGER IF NOT EXISTS hermes_media_receipt_sequence_${event.toLowerCase()}
      BEFORE $event ON hermes_message_media
      WHEN NEW.role='receipt' AND EXISTS (
        SELECT 1 FROM hermes_message_media r
        JOIN hermes_channel_bindings old_channel ON old_channel.id=r.channel_binding_id
        JOIN hermes_channel_bindings new_channel ON new_channel.id=NEW.channel_binding_id
        WHERE r.role='receipt' AND r.id!=NEW.id
          AND old_channel.gateway_account_id=new_channel.gateway_account_id
          AND r.relay_account_generation=NEW.relay_account_generation
          AND r.relay_gateway_generation=NEW.relay_gateway_generation
          AND r.app_device_id=NEW.app_device_id
          AND r.app_device_generation=NEW.app_device_generation
          AND (r.event_id=NEW.event_id OR r.event_sequence=NEW.event_sequence)
          AND (r.event_id!=NEW.event_id OR r.event_sequence!=NEW.event_sequence
            OR r.channel_binding_id!=NEW.channel_binding_id))
      BEGIN SELECT RAISE(ABORT,'hermes_media_event_identity_conflict'); END
    ''');
  }
  await db.customStatement('''
    CREATE TRIGGER IF NOT EXISTS hermes_media_immutable_identity
    BEFORE UPDATE ON hermes_message_media
    WHEN NEW.role IS NOT OLD.role
      OR ((NEW.asset_id IS NOT OLD.asset_id OR NEW.asset_generation IS NOT OLD.asset_generation)
        AND NOT (OLD.role='receipt' AND OLD.local_disposition IS NULL
          AND OLD.relay_disposition IS NULL AND OLD.restore_quarantined=0
          AND NEW.transfer_fence=OLD.transfer_fence+1 AND EXISTS (
            SELECT 1 FROM hermes_media_assets old_asset,hermes_media_assets new_asset
            WHERE old_asset.asset_id=OLD.asset_id AND old_asset.generation=OLD.asset_generation
              AND new_asset.asset_id=NEW.asset_id AND new_asset.generation=NEW.asset_generation
              AND new_asset.kind=old_asset.kind AND new_asset.mime_type=old_asset.mime_type
              AND new_asset.display_name=old_asset.display_name
              AND new_asset.plaintext_size=old_asset.plaintext_size
              AND new_asset.plaintext_sha256=old_asset.plaintext_sha256)))
      OR NEW.channel_binding_id IS NOT OLD.channel_binding_id
      OR NEW.direction IS NOT OLD.direction
      OR NEW.media_action_id IS NOT OLD.media_action_id
      OR (OLD.receipt_message_id IS NOT NULL AND NEW.receipt_message_id IS NOT OLD.receipt_message_id)
      OR NEW.event_id IS NOT OLD.event_id
      OR NEW.event_sequence IS NOT OLD.event_sequence
      OR NEW.capability_revision_at_event IS NOT OLD.capability_revision_at_event
      OR NEW.responsibility IS NOT OLD.responsibility
      OR (OLD.message_binding_id IS NOT NULL
        AND NEW.message_binding_id IS NOT OLD.message_binding_id)
      OR (OLD.relay_media_id IS NOT NULL
        AND NEW.relay_media_id IS NOT OLD.relay_media_id)
      OR (OLD.relay_account_generation IS NOT NULL AND (
        NEW.relay_account_generation IS NOT OLD.relay_account_generation
        OR NEW.relay_gateway_generation IS NOT OLD.relay_gateway_generation
        OR NEW.app_device_id IS NOT OLD.app_device_id
        OR NEW.app_device_generation IS NOT OLD.app_device_generation))
      OR (OLD.remote_action_started_at IS NOT NULL
        AND NEW.remote_action_started_at IS NOT OLD.remote_action_started_at)
      OR NEW.transfer_fence < OLD.transfer_fence
      OR (OLD.restore_quarantined=1 AND NEW.restore_quarantined!=1)
    BEGIN SELECT RAISE(ABORT,'hermes_media_identity_conflict'); END
  ''');
  for (final event in ['INSERT', 'UPDATE']) {
    final suffix = event.toLowerCase();
    await db.customStatement('''
      CREATE TRIGGER IF NOT EXISTS hermes_media_binding_$suffix
      BEFORE $event ON hermes_message_media
      WHEN NOT EXISTS (SELECT 1 FROM hermes_media_assets a
        WHERE a.asset_id=NEW.asset_id AND a.generation=NEW.asset_generation
          AND a.state!='deletePending')
        OR (NEW.message_binding_id IS NOT NULL AND NOT EXISTS (
        SELECT 1 FROM hermes_message_bindings b
        WHERE b.id=NEW.message_binding_id
          AND b.channel_binding_id=NEW.channel_binding_id
          AND b.direction=NEW.direction))
        OR (NEW.role='upload' AND NOT EXISTS (
          SELECT 1 FROM hermes_outbox_items o
          WHERE o.message_binding_id=NEW.message_binding_id) AND NOT EXISTS (
          SELECT 1 FROM hermes_message_bindings b
          WHERE b.id=NEW.message_binding_id AND b.direction='outbound'
            AND b.client_message_id IS NOT NULL
            AND b.relay_message_id=b.client_message_id
            AND b.event_id IS NOT NULL AND b.sequence>0))
      BEGIN SELECT RAISE(ABORT,'hermes_media_binding_required'); END
    ''');
    // A saved receipt is historical after publication. Later eviction must not
    // erase that fact; only a new saved disposition needs a present READY file.
    final newReceipt = event == 'INSERT'
        ? "NEW.local_disposition='saved'"
        : "NEW.local_disposition='saved' AND OLD.local_disposition IS NOT 'saved'";
    await db.customStatement('''
      CREATE TRIGGER IF NOT EXISTS hermes_media_saved_$suffix
      BEFORE $event ON hermes_message_media
      WHEN ($newReceipt) AND NOT EXISTS (
        SELECT 1 FROM hermes_media_assets a
        WHERE a.asset_id=NEW.asset_id AND a.generation=NEW.asset_generation
          AND a.state='ready' AND a.plaintext_size IS NOT NULL
          AND a.plaintext_sha256 IS NOT NULL
          AND a.local_ciphertext_size IS NOT NULL
          AND a.local_ciphertext_sha256 IS NOT NULL
          AND a.envelope_version=1 AND a.key_version=1)
      BEGIN SELECT RAISE(ABORT,'hermes_media_saved_requires_ready'); END
    ''');
  }
}
