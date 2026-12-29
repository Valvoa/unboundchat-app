// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:unboundchat/features/chat/presentation/providers/conversation_list_ports.dart';

void main() {
  test(
    'whole-list failures keep a content-free reason a release log can read',
    () {
      final db = sqlite3.openInMemory();
      addTearDown(db.close);
      Object? sqlError;
      try {
        db.select('SELECT origin FROM missing_table');
      } on SqliteException catch (error) {
        sqlError = error;
      }
      expect(conversationListFailureReason(sqlError!), 'sqlite_1');
      expect(
        conversationListFailureReason(StateError('conversation_owner_changed')),
        'conversation_owner_changed',
      );
      // Free-form messages could carry content, so they never pass through.
      expect(
        conversationListFailureReason(StateError('Private chat title broke')),
        'other',
      );
      expect(
        conversationListFailureReason(const FormatException('x')),
        'format',
      );
    },
  );
}
