// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

import 'tables.dart';

/// Relay identities of an agent message the user deleted on this device.
///
/// Ids only: no text, title or file name. A replay, edit or echo that matches
/// no binding but matches a tombstone is skipped, so the message stays gone.
/// Rows live as long as their channel; account wipe removes them by cascade.
class HermesMessageTombstones extends Table {
  IntColumn get id => integer().autoIncrement()();
  IntColumn get channelBindingId => integer().references(
    HermesChannelBindings,
    #id,
    onDelete: KeyAction.cascade,
  )();
  TextColumn get relayMessageId => text().withLength(max: 200).nullable()();
  TextColumn get clientMessageId => text().withLength(max: 200).nullable()();
  DateTimeColumn get deletedAt => dateTime().withDefault(currentDateAndTime)();

  @override
  List<String> get customConstraints => const [
    'CHECK (relay_message_id IS NOT NULL OR client_message_id IS NOT NULL)',
  ];
}
