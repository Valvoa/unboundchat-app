// SPDX-License-Identifier: MIT
// Real URL-image executor; the caller explicitly owns any fixture transport.
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/services/agent/runtime/tools/media/vision_executor.dart';
import 'package:unboundchat/services/tools/public_url_fetch_transport.dart';
import 'research_evaluation_harness.dart';

List<AgentCapabilityExecutor> evaluationVisionUrlBindings(
  ResearchEvaluationDependencies dependencies, {
  required PublicUrlFetchTransport transport,
  Duration timeout = const Duration(seconds: 30),
}) => [
  RuntimeVisionUrlExecutor(
    dependencies.contexts,
    transport: transport,
    timeout: timeout,
  ),
];
