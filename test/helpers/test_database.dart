// SPDX-License-Identifier: MIT
import 'package:drift/native.dart';
import 'package:unboundchat/core/database/database.dart';

/// Creates an in-memory AppDatabase for testing.
///
/// Each call returns a fresh, isolated database with all migrations
/// applied automatically via Drift's MigrationStrategy.
AppDatabase createTestDatabase() {
  return AppDatabase.forTesting(NativeDatabase.memory());
}
