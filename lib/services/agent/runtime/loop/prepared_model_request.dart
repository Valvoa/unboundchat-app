// SPDX-License-Identifier: MIT
import '../../../api/model_server_tools.dart';
import '../../../api/openrouter/openrouter_client.dart';
import '../../../../features/models/data/repositories/model_repository.dart';
import '../contracts/prompt_types.dart';

/// A projection of frozen turn authority for the model actually dispatched.
class PreparedModelRequest {
  const PreparedModelRequest({
    required this.messages,
    required this.tools,
    required this.serverTools,
    required this.cache,
    required this.sentThroughSeq,
  });

  final List<ChatMessage> messages;
  final List<Map<String, Object?>> tools;
  final List<ModelServerTool> serverTools;
  final PromptCacheDirectives cache;
  final int? sentThroughSeq;
}

/// Runs after model selection, including the first fallback request.
typedef ModelRequestPreparer =
    Future<PreparedModelRequest> Function(UnifiedModel model);
