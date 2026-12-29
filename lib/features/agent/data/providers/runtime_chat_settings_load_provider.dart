// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/async/bounded.dart';
import '../../../../core/config/interaction_budgets.dart';
import '../../../../core/errors/exceptions.dart';
import '../../../../core/utils/log_ref.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../chat/presentation/providers/chat_providers.dart';
import '../../domain/agent_chat_settings.dart';

/// Stored per-chat settings, shared by the settings body and autonomy sheet.
/// A failed or expired read never supplies editable defaults. Retrying this
/// family instance leaves the conversation and unrelated settings untouched.
final runtimeChatSettingsLoadProvider = FutureProvider.autoDispose
    .family<AgentChatSettingsOverride, int>((ref, conversationId) async {
      final repository = ref.watch(conversationRepositoryProvider);
      final timer = Stopwatch()..start();
      final operationId = DateTime.now().microsecondsSinceEpoch;
      AppLogger.instance.event(
        LogEvents.agentRuntimeSettingsChatLoadStarted,
        fields: {
          'conversationId': LogValue.ref(LogRef.rowId(conversationId)),
          'operationId': LogValue.count(operationId),
        },
      );
      final conversation = await bounded(
        Future.sync(() => repository.getConversation(conversationId)),
        within: InteractionBudgets.storage,
        onTimeout: LogEvents.agentRuntimeSettingsChatLoadTimedOut,
        onFailure: LogEvents.agentRuntimeSettingsChatLoadDegraded,
        failureCode: AppErrorCode.asyncReadFailed,
        fields: {
          'conversationId': LogValue.ref(LogRef.rowId(conversationId)),
          'operationId': LogValue.count(operationId),
        },
      );
      final settings = AgentChatSettingsOverride.decode(
        conversation?.agentSettings,
      );
      AppLogger.instance.event(
        LogEvents.agentRuntimeSettingsChatLoadOk,
        fields: {
          'conversationId': LogValue.ref(LogRef.rowId(conversationId)),
          'elapsedMs': LogValue.elapsed(timer.elapsed),
          'operationId': LogValue.count(operationId),
        },
      );
      return settings;
    }, retry: (retryCount, error) => null);
