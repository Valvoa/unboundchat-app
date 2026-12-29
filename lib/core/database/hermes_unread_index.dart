// SPDX-License-Identifier: MIT
import 'database.dart';

/// All eligibility dependencies commit with their source rows, including prompt
/// removal and media changes. Text classification belongs to Hermes ingestion.
Future<void> createHermesUnreadIndexTriggers(AppDatabase db) async {
  const expression = '''
is_deleted=0 AND status='sent' AND EXISTS (
  SELECT 1 FROM hermes_message_bindings b WHERE b.local_message_id=messages.id
    AND b.direction='inbound' AND b.author='assistant'
    AND (messages.hermes_text_visible=1
      OR EXISTS (SELECT 1 FROM hermes_message_prompt_states p WHERE p.message_binding_id=b.id)
      OR EXISTS (SELECT 1 FROM hermes_message_media mm WHERE mm.message_binding_id=b.id)))
''';
  for (final action in [
    'INSERT',
    'UPDATE OF hermes_text_visible,status,is_deleted',
  ]) {
    final suffix = action.startsWith('UPDATE') ? 'update' : 'insert';
    await db.customStatement('''
CREATE TRIGGER IF NOT EXISTS hermes_unread_messages_$suffix AFTER $action ON messages BEGIN
  UPDATE messages SET hermes_unread_eligible=($expression) WHERE id=NEW.id;
END
''');
  }
  for (final table in [
    'hermes_message_bindings',
    'hermes_message_prompt_states',
    'hermes_message_media',
  ]) {
    for (final action in ['INSERT', 'UPDATE', 'DELETE']) {
      final tuple = action == 'DELETE' ? 'OLD' : 'NEW';
      var predicate = table == 'hermes_message_bindings'
          ? 'id=$tuple.local_message_id'
          : 'id IN (SELECT local_message_id FROM hermes_message_bindings WHERE id=$tuple.message_binding_id)';
      if (action == 'UPDATE') {
        predicate = '($predicate) OR (${predicate.replaceAll('NEW.', 'OLD.')})';
      }
      await db.customStatement('''
CREATE TRIGGER IF NOT EXISTS hermes_unread_${table}_${action.toLowerCase()} AFTER $action ON $table BEGIN
  UPDATE messages SET hermes_unread_eligible=($expression) WHERE $predicate;
END
''');
    }
  }
  await db.customStatement(
    'UPDATE messages SET hermes_unread_eligible=($expression)',
  );
}
