// SPDX-License-Identifier: MIT
import '../../../../features/agent/data/repositories/agent_run_repository.dart'
    show sanitizeAgentSourceUrl;
import '../../../../features/chat/domain/repositories/message_repository.dart';
import '../../../api/model_server_tools.dart';

/// Saves only public source URLs, using the same URL rule as legacy sources.
Future<void> persistRuntimeCitations(
  MessageRepository messages,
  int messageId,
  List<ModelCitation> citations,
) async {
  // Keep each citation's original number: answer text refers to sources by
  // position, so a dropped URL must not shift the ones after it.
  for (var i = 0; i < citations.length; i++) {
    final citation = citations[i];
    final safeUrl = sanitizeAgentSourceUrl(citation.url);
    if (safeUrl == null) continue;
    await messages.addCitation(
      messageId: messageId,
      url: safeUrl,
      title: citation.title,
      startIndex: citation.startIndex,
      endIndex: citation.endIndex,
      citationIndex: i + 1,
    );
  }
}
