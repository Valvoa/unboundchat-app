// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

import '../database.dart';

/// Migration from version 50 to 51: the Hermes "not played yet" marker.
///
/// Only received media can ever be unplayed, so the backfill touches inbound
/// links alone. Leaving them NULL would light the whole saved history up as
/// new on the first launch after the update; stamping the migration time
/// instead means only media that arrives afterwards can be unplayed.
///
/// Restricting the UPDATE to `direction='inbound'` is also what keeps it off
/// the `hermes_media_binding_update` trigger: that trigger re-checks the
/// outbox/binding preconditions of an `upload` row, which a long-settled
/// outbound send no longer satisfies.
Future<void> migrateToV51(
  Migrator m,
  AppDatabase db, {
  DateTime Function()? now,
}) async {
  if (!await db.columnExists('hermes_message_media', 'first_played_at')) {
    await m.addColumn(
      db.hermesMessageMedia,
      db.hermesMessageMedia.firstPlayedAt,
    );
  }
  final migrationNow = (now ?? DateTime.now)().toUtc();
  await db.customStatement(
    '''
    UPDATE hermes_message_media SET first_played_at = ?
    WHERE direction = 'inbound' AND first_played_at IS NULL AND EXISTS (
      SELECT 1 FROM hermes_media_assets a
      WHERE a.asset_id = hermes_message_media.asset_id
        AND a.generation = hermes_message_media.asset_generation
        AND a.kind IN ('audio', 'voice'))
    ''',
    [migrationNow.millisecondsSinceEpoch ~/ 1000],
  );
}
