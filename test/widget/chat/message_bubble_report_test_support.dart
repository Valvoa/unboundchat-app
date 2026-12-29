// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/agent/data/providers/agent_run_state_provider.dart';
import 'package:unboundchat/features/chat/presentation/widgets/message_bubble.dart';

import '../../helpers/test_data_builders.dart';
import '../../unit/features/agent/presentation/runtime_v2/runtime_session_fixtures.dart';
import '../agent/runtime_activity_test_support.dart';

Message failedRuntimeMessage({MessageStatus status = MessageStatus.failed}) =>
    buildTestMessage(
      conversationId: 7,
      role: MessageRole.assistant,
      status: status,
      content: '',
      requestMetadata: '{"agentRuntimeVersion":2,"agentRunSyncId":"run-41"}',
    );

List<Override> failedRuntimeMessageOverrides() => [
  messageAttachmentsProvider(1).overrideWithValue(const AsyncData([])),
  ...runtimeActivityOverrides(rows: [userRow(1, 'Question')]),
  agentRunTimelineProvider('run-41').overrideWithValue(
    AsyncData(
      v2Timeline(
        AgentRunStatus.failed,
        reason: 'modelFailed',
        extraMetadata: {'failureCategory': 'network'},
      ),
    ),
  ),
];
