// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/sync/runtime_v2_sync_payload.dart';

void main() {
  test('project payload keeps the folder wire shape for old clients', () {
    final payload = RuntimeV2SyncPayload.project(
      name: 'Field notes',
      icon: 'folder',
      description: 'Private work',
      createdAt: DateTime.utc(2026),
      updatedAt: DateTime.utc(2026, 2),
    );
    expect(payload['kind'], 'project');
    expect(payload['name'], 'Field notes');
    expect(payload['icon'], 'folder');
    expect(payload['description'], 'Private work');
    expect(payload['created_at'], isA<String>());
    expect(payload['updated_at'], isA<String>());
  });

  test('task payload omits device notification identity', () {
    final payload = RuntimeV2SyncPayload.task(
      uuid: '00000000-0000-4000-8000-000000000001',
      title: 'Call home',
      notes: null,
      dueAt: null,
      allDay: false,
      priority: 'none',
      status: 'open',
      completedAt: null,
      remindAt: DateTime.utc(2026, 3),
      sourceConversationSyncId: null,
      sortOrder: 0,
      legacyMemoryUuid: null,
      createdBy: 'user',
      createdAt: DateTime.utc(2026),
      updatedAt: DateTime.utc(2026),
      deletedAt: null,
    );
    expect(payload.containsKey('reminder_notification_id'), isFalse);
    expect(payload['remind_at'], isA<String>());
  });

  test('workspace payload omits revisions and local storage paths', () {
    final payload = RuntimeV2SyncPayload.workspaceFile(
      uuid: '00000000-0000-4000-8000-000000000001',
      scope: 'home',
      scopeSyncId: null,
      path: 'notes.txt',
      name: 'notes.txt',
      mimeType: 'text/plain',
      kind: 'document',
      sizeBytes: 5,
      contentHash: 'a' * 64,
      extractedText: 'hello',
      origin: 'user',
      metadata: null,
      createdAt: DateTime.utc(2026),
      updatedAt: DateTime.utc(2026),
      deletedAt: null,
      deletedBy: null,
    );
    expect(payload.containsKey('storage_path'), isFalse);
    expect(payload.containsKey('current_revision'), isFalse);
    expect(payload['path'], 'notes.txt');
  });
}
