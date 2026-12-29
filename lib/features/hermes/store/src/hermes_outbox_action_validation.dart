// SPDX-License-Identifier: MIT
import '../../../../core/database/database.dart';
import '../../../../core/database/tables.dart';
import '../../hermes_messenger.dart';

typedef HermesOutboxActionRecord = ({
  HermesOutboxItem item,
  HermesMessageBinding binding,
  HermesMessageRichState? richState,
  Message message,
  HermesChannelBinding channel,
  HermesGatewayAccount gateway,
  Conversation conversation,
});

void requireValidHermesOutboxAction(
  HermesOutboxActionRecord record, {
  bool requiresClientMessageId = true,
}) {
  if (record.conversation.kind != ConversationKind.hermesRelay) {
    throw const HermesMessengerException(
      HermesMessengerFailure.conversationNotHermes,
    );
  }
  if (record.conversation.isDeleted) {
    throw const HermesMessengerException(
      HermesMessengerFailure.conversationDeleted,
    );
  }
  if (record.message.isDeleted ||
      record.message.conversationId != record.conversation.id ||
      record.channel.conversationId != record.conversation.id ||
      record.binding.localMessageId != record.message.id ||
      record.binding.channelBindingId != record.channel.id ||
      record.binding.author != HermesMessageAuthor.user ||
      record.binding.direction != HermesMessageDirection.outbound ||
      (requiresClientMessageId && record.binding.clientMessageId == null) ||
      record.message.role != MessageRole.user ||
      record.channel.gatewayAccountId != record.gateway.id) {
    throw const HermesMessengerException(
      HermesMessengerFailure.invalidOutboxAction,
    );
  }
}
