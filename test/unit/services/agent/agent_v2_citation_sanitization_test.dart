// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/data/repositories/message_repository_impl.dart';
import 'package:unboundchat/services/agent/runtime/facade/citation_persistence.dart';
import 'package:unboundchat/services/api/model_server_tools.dart';

import '../../../helpers/test_data_builders.dart';
import '../../../helpers/test_database.dart';

void main() {
  test('v2 source URL is sanitized before citation persistence', () async {
    final db = createTestDatabase();
    addTearDown(db.close);
    final conversation = await insertTestConversation(db);
    final message = await insertTestMessage(
      db,
      conversationId: conversation.id,
      content: 'Research result',
    );
    final messages = MessageRepositoryImpl(db);

    await persistRuntimeCitations(messages, message.id, const [
      ModelCitation(
        url: 'https://example.com/report?token=secret#frag',
        title: 'Example Report',
      ),
      ModelCitation(url: 'https://localhost/private?token=secret'),
      ModelCitation(url: 'https://youtube.com/watch?v=123#playing'),
    ]);
    final citations = await messages.getCitations(message.id);

    expect(citations, hasLength(2));
    expect(citations.first.url, 'https://example.com/report');
    expect(citations.first.title, 'Example Report');
    expect(citations.last.url, 'https://youtube.com/watch');
    // Numbers stay aligned with the answer text's source markers.
    expect(citations.map((citation) => citation.citationIndex), [1, 3]);
  });
}
