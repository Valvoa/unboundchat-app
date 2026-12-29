// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

/// Device-local debt survives removal of every conversation/message parent.
/// Relative locators grant authority only within the captured account root.
class LocalFileCleanupIntents extends Table {
  TextColumn get ownerNamespace => text()();
  TextColumn get rootKind => text().customConstraint(
    "NOT NULL CHECK (root_kind IN ('attachments','workspace','agentWorkspace'))",
  )();
  TextColumn get relativePath => text()();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  IntColumn get attemptCount => integer().withDefault(const Constant(0))();
  DateTimeColumn get nextAttemptAt =>
      dateTime().withDefault(currentDateAndTime)();
  TextColumn get lastErrorCode => text().nullable()();

  @override
  Set<Column> get primaryKey => {ownerNamespace, rootKind, relativePath};
}
