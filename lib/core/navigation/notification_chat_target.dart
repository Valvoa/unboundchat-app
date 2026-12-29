// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../features/chat/domain/repositories/message_repository.dart';
import '../../features/chat/presentation/providers/chat_providers.dart';
import '../../services/logging/app_logger.dart';
import '../../services/logging/log_events.dart';
import '../../services/logging/log_fields.dart';
import '../errors/exceptions.dart';
import '../database/tables.dart';
import '../config/interaction_budgets.dart';
import '../local_data/local_data_identity.dart';
import '../local_data/local_data_partition_controller.dart';

/// Resolve under one partition owner, including pre-message-ID notifications.
final notificationChatTargetProvider =
    Provider<Future<SearchNavigationTarget?> Function(SearchNavigationTarget)>((
      ref,
    ) {
      return (target) async {
        final identity = ref.read(localDataIdentityProvider);
        final partition = ref.read(localDataPartitionControllerProvider);
        bool current() {
          final ready =
              ref.mounted &&
              partition.isReady &&
              ref.read(localDataIdentityProvider) == identity &&
              identical(
                ref.read(localDataPartitionControllerProvider),
                partition,
              ) &&
              ref.read(localDataPartitionAccessProvider) ==
                  LocalDataPartitionAccess.ready;
          if (!ready) {
            AppLogger.instance.event(
              LogEvents.uiNotificationOpenDegraded,
              fields: {
                'reason': LogValue.token('partition_changed'),
                'errorRuntimeType': LogValue.errorType(
                  StateError('partition_changed'),
                ),
                'errorCode': LogValue.errorCode(
                  AppErrorCode.agentNotificationTargetUnavailable,
                ),
              },
            );
          }
          return ready;
        }

        if (!current()) return null;
        final conversation = await ref
            .read(conversationRepositoryProvider)
            .getConversation(target.conversationId);
        if (!current()) return null;
        if (conversation == null || conversation.isDeleted) {
          AppLogger.instance.event(
            LogEvents.uiNotificationOpenDegraded,
            fields: {
              'reason': LogValue.token('conversation_deleted'),
              'conversationId': LogValue.count(target.conversationId),
              'errorRuntimeType': LogValue.errorType(
                StateError('conversation_deleted'),
              ),
              'errorCode': LogValue.errorCode(
                AppErrorCode.agentNotificationTargetUnavailable,
              ),
            },
          );
          return null;
        }
        final messages = ref.read(messageRepositoryProvider);
        var messageId = target.messageId;
        if (messageId != null) {
          final message = await messages.getMessage(messageId);
          if (!current()) return null;
          if (message == null ||
              message.isDeleted ||
              message.conversationId != target.conversationId) {
            messageId = null;
          }
        }
        if (messageId == null) {
          final latest = await messages.getMessagesPaginated(
            target.conversationId,
            limit: 1,
          );
          if (!current()) return null;
          messageId = latest.firstOrNull?.id;
          AppLogger.instance.event(
            LogEvents.uiNotificationOpenDegraded,
            fields: {
              'reason': LogValue.token('latest_message_fallback'),
              'conversationId': LogValue.count(target.conversationId),
              if (messageId != null) 'messageId': LogValue.count(messageId),
              'errorRuntimeType': LogValue.errorType(
                StateError('message_target_unavailable'),
              ),
              'errorCode': LogValue.errorCode(
                AppErrorCode.agentNotificationTargetUnavailable,
              ),
            },
          );
        }
        if (messageId == null &&
            conversation.kind == ConversationKind.hermesRelay) {
          return PendingAgentNotificationTarget(
            target.conversationId,
            () =>
                _waitForAgentMessage(messages, target.conversationId, current),
          );
        }
        return SearchNavigationTarget(
          conversationId: target.conversationId,
          messageId: messageId,
        );
      };
    });

/// A validated agent chat waiting for the notification's local message.
/// Keeps its original partition fence across the separate stream wait.
class PendingAgentNotificationTarget extends SearchNavigationTarget {
  const PendingAgentNotificationTarget(int conversationId, this.resolve)
    : super(conversationId: conversationId);

  final Future<SearchNavigationTarget?> Function() resolve;
}

/// A notification whose message did not reach local storage in time.
class UnavailableAgentNotificationTarget extends SearchNavigationTarget {
  const UnavailableAgentNotificationTarget(int conversationId)
    : super(conversationId: conversationId);
}

Future<SearchNavigationTarget?> _waitForAgentMessage(
  MessageRepository messages,
  int conversationId,
  bool Function() current,
) async {
  if (!current()) return null;
  try {
    final live = await messages
        .watchMessages(conversationId)
        .where((rows) => rows.isNotEmpty)
        .timeout(InteractionBudgets.network)
        .first;
    if (!current()) return null;
    return SearchNavigationTarget(
      conversationId: conversationId,
      messageId: live.last.id,
    );
  } catch (error) {
    if (!current()) return null;
    AppLogger.instance.event(
      LogEvents.uiNotificationOpenDegraded,
      fields: {
        'reason': LogValue.token(
          error is TimeoutException
              ? 'agent_message_wait_expired'
              : 'agent_message_stream_error',
        ),
        'errorRuntimeType': LogValue.errorType(error),
        'conversationId': LogValue.count(conversationId),
        'errorCode': LogValue.errorCode(
          AppErrorCode.agentNotificationTargetUnavailable,
        ),
      },
    );
    return UnavailableAgentNotificationTarget(conversationId);
  }
}
