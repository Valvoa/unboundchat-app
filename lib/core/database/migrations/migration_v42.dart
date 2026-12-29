// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

import '../database.dart';

/// Migration from version 41 to 42.
///
/// `MessageStatus.interrupted` widens a name-persisted text enum and requires
/// no DDL or data migration. This explicit no-op exists solely to advance the
/// schema version marker so the downgrade guard refuses older builds that
/// cannot decode `interrupted` rows.
Future<void> migrateToV42(Migrator m, AppDatabase db) async {}
