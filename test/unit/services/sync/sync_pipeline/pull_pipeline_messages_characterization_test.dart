// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart' hide isNotNull, isNull;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';

import 'pull_pipeline_characterization_fixture.dart';

void main() {
  setUpAll(PullCharacterizationFixture.registerFallbacks);
  group('message pull characterization', () {
    test(
      'mixed page updates, skips missing parent, and clamps below poison',
      () async {
        final f = PullCharacterizationFixture();
        await f.initialize('message');
        // Both parents exist remotely. The conversation cursor already passed
        // them, but only one exists locally, reproducing an unresolved parent.
        await f.seed('sync_conversations', 'present-parent', -3600, {
          'title': 'Parent',
        });
        await f.seed('sync_conversations', 'missing-parent', -3590, {
          'title': 'Missing',
        });
        await f.cursors.setLastSync(
          'conversation',
          PullCharacterizationFixture.epoch,
        );
        final parentId = await f.db
            .into(f.db.conversations)
            .insert(
              ConversationsCompanion.insert(
                title: 'Parent',
                syncId: const Value('present-parent'),
              ),
            );
        final localId = await f.db
            .into(f.db.messages)
            .insert(
              MessagesCompanion.insert(
                conversationId: parentId,
                content: 'Before',
                role: MessageRole.assistant,
                status: MessageStatus.sent,
                syncId: const Value('existing'),
                uiBlockState: const Value('local-draft'),
              ),
            );
        Map<String, dynamic> payload(String content) => {
          'content': content,
          'role': 'assistant',
          'status': 'sent',
          'model_id': 'remote-model',
          'token_count': 17,
          'prompt_tokens': 11,
          'completion_tokens': 6,
          'cost': 0.25,
          'request_metadata': '{"ordinary":true}',
          'ui_block_state': 'remote-draft',
          'created_at': PullCharacterizationFixture.epoch.toIso8601String(),
        };
        await f.seed(
          'sync_messages',
          'new',
          10,
          payload('private-canary-new'),
          parent: 'present-parent',
        );
        await f.seed('sync_messages', 'bad', 20, {
          ...payload('private-canary-bad'),
          'content': 42,
        }, parent: 'present-parent');
        await f.seed(
          'sync_messages',
          'existing',
          30,
          payload('private-canary-updated'),
          parent: 'present-parent',
        );
        await f.seed(
          'sync_messages',
          'orphan',
          40,
          payload('private-canary-orphan'),
          parent: 'missing-parent',
        );

        final result = await f.pipeline.apply();

        final rows = {
          for (final row in await f.db.select(f.db.messages).get())
            row.syncId: row,
        };
        expect(rows.keys, unorderedEquals(['existing', 'new']));
        expect(rows['existing']!.id, localId);
        for (final id in ['existing', 'new']) {
          final row = rows[id]!;
          expect(
            row.content,
            'private-canary-${id == 'existing' ? 'updated' : id}',
          );
          expect(row.conversationId, parentId);
          expect(row.role, MessageRole.assistant);
          expect(row.status, MessageStatus.sent);
          expect(row.modelId, 'remote-model');
          expect(row.tokenCount, 17);
          expect(row.promptTokens, 11);
          expect(row.completionTokens, 6);
          expect(row.cost, 0.25);
          expect(row.requestMetadata, '{"ordinary":true}');
          expect(row.uiBlockState, id == 'existing' ? 'local-draft' : null);
          expect(row.localRevision, 1);
          expect(row.pendingSync, isFalse);
          expect(row.isDeleted, isFalse);
        }
        expect(
          rows['existing']!.syncedAt!.toUtc(),
          PullCharacterizationFixture.epoch.add(const Duration(seconds: 30)),
        );
        await f.expectMixedWindow(
          result,
          entity: 'message',
          step: 'insert',
          total: 4,
        );
        f.expectEvent('sync.parent_resolution.degraded', {
          'entityType': 'message',
          'relation': 'conversation',
          'reason': 'unresolvable',
        });
        // Today's message applier has no per-message apply event.
        f.expectEvent('sync.entity_apply.trace', {
          'entityType': 'message',
        }, count: 0);
      },
    );
  });
}
