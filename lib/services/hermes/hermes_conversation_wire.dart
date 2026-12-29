// SPDX-License-Identifier: MIT
import '../../features/hermes/hermes_conversation_address.dart';
import '../../features/hermes/hermes_conversation_repository.dart';
import 'hermes_relay_protocol_v3.dart';

/// Converts only a descriptor already checked against the frozen wire schema.
HermesConversationSnapshotEntry hermesConversationSnapshotEntry(
  HermesRelayV3ConversationDescriptor descriptor,
) => HermesConversationSnapshotEntry(
  address: HermesConversationAddress(
    gatewayId: descriptor.gatewayId,
    rootChannelId: descriptor.channelId,
    remoteConversationId: descriptor.conversationId,
  ),
  threadId: descriptor.threadId,
  legacyChannelId: descriptor.legacyChannelId,
  parentConversationId: descriptor.parentConversationId,
  title: descriptor.title,
  origin: switch (descriptor.origin) {
    'legacy' => HermesConversationOrigin.legacy,
    'user' => HermesConversationOrigin.user,
    'agent_thread' => HermesConversationOrigin.agentThread,
    'cron' => HermesConversationOrigin.cron,
    _ => throw ArgumentError('invalid_conversation_origin'),
  },
  jobId: descriptor.jobId,
  deleted: descriptor.lifecycle == 'deleted',
  createdAt: DateTime.fromMillisecondsSinceEpoch(
    descriptor.createdAt,
    isUtc: true,
  ),
  updatedAt: DateTime.fromMillisecondsSinceEpoch(
    descriptor.updatedAt,
    isUtc: true,
  ),
  revision: descriptor.revision,
);
