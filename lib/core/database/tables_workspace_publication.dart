// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

/// Device-local ownership of bytes prepared before their metadata transaction.
/// A failed CAS or process interruption cannot erase this exact cleanup owner.
/// Portable archives exclude these records; whole-partition erasure consumes
/// them only after the corresponding native roots have been removed.
@DataClassName('WorkspacePublicationStage')
class WorkspacePublicationStages extends Table {
  TextColumn get stageUuid => text().withLength(min: 36, max: 36)();
  TextColumn get partitionKey => text().withLength(min: 5, max: 64)();
  IntColumn get capturedGeneration =>
      integer().customConstraint('NOT NULL CHECK (captured_generation >= 0)')();
  TextColumn get storageKind => text().customConstraint(
    "NOT NULL CHECK (storage_kind IN ('workspace','projectVault','agentWorkspace'))",
  )();
  TextColumn get rootId => text().withLength(min: 1, max: 128)();
  TextColumn get fileUuid => text().withLength(min: 36, max: 36)();
  TextColumn get locator => text().withLength(min: 1, max: 512)();
  TextColumn get temporaryLocator => text().withLength(min: 1, max: 512)();
  TextColumn get phase => text().customConstraint(
    "NOT NULL CHECK (phase IN ('planned','written','cleanupPending'))",
  )();
  TextColumn get sourceLocator => text().nullable()();
  IntColumn get expectedRevision => integer().nullable()();
  TextColumn get expectedHash => text().nullable()();
  IntColumn get runId => integer().nullable()();
  IntColumn get workspaceFileId => integer().nullable()();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();

  @override
  Set<Column> get primaryKey => {stageUuid};

  @override
  List<Set<Column>> get uniqueKeys => [
    {storageKind, rootId, locator},
    {storageKind, rootId, temporaryLocator},
  ];
}
