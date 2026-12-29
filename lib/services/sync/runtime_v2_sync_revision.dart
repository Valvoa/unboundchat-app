// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

/// The `local_revision` a local edit gives a runtime v2 synced row.
///
/// Projects, skills, skill files, tasks and workspace files share one rule:
/// a queued row sits exactly one revision above the server revision this
/// device last acknowledged, however many edits it collects before the next
/// push. The push compares the server's revision against that base to tell
/// another device's newer write from this device's own queued edits, so an
/// edit moves the revision only when the row is not queued yet.
///
/// Evaluated inside the UPDATE against the row's stored `pending_sync`, so an
/// acknowledgement committing between an editor's read and its write cannot
/// leave the queued row without its revision.
const Expression<int> runtimeV2EditRevision = CustomExpression<int>(
  'CASE WHEN pending_sync THEN local_revision ELSE local_revision + 1 END',
);

/// [change] written as a local edit of a runtime v2 synced row.
///
/// Adds [runtimeV2EditRevision]; [change] must not set `localRevision`
/// itself. Queueing stays the caller's decision: set `pendingSync` in
/// [change].
Insertable<T> runtimeV2Edit<T>(UpdateCompanion<T> change) {
  final columns = change.toColumns(true);
  assert(
    !columns.containsKey('local_revision'),
    'A runtime v2 edit derives its own local revision.',
  );
  return RawValuesInsertable<T>({
    ...columns,
    'local_revision': runtimeV2EditRevision,
  });
}
