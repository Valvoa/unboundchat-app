// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/local_data/local_data_identity.dart';
import '../../../../services/chat/chat_message_history_builder.dart';
import '../../../../services/chat/chat_history_attachment_cache.dart';
import '../repositories/attachment_repository.dart';
import '../../../../services/analytics/engagement_analytics_service.dart'
    as engagement;
import '../../../../services/app_lifecycle_service.dart' as lifecycle;
import '../../../../services/audio/audio_cue_service.dart' as audio;
import '../../../../services/export/export_service.dart' as export_service;
import '../../../../services/voice/cloud_tts_service.dart' as cloud_tts;
import '../../../../services/privacy/privacy_settings_provider.dart';
import '../../../../services/subscription/subscription_providers.dart';

export '../../../../services/voice/cloud_tts_service.dart'
    show CloudTtsGeneration, CloudTtsService;
export '../../../../services/privacy/privacy_settings_provider.dart'
    show PrivacyPolicyRequest;
export '../../../../services/privacy/ai_transfer_client_admission.dart'
    show AiTransferAdmissionException, AiTransferAdmissionFailure;

export '../../../../services/app_lifecycle_service.dart'
    show AppLifecycleService;
export '../../../../services/export/export_service.dart'
    show ExportFormat, ExportFormatL10n;

export '../../../../services/chat/chat_message_history_builder.dart'
    show
        ChatHistoryAttachmentException,
        ChatHistoryAttachmentFailure,
        ChatMessageHistoryBuilder;

/// Feature-local access points for service-backed chat actions.
final audioCueServiceProvider = audio.audioCueServiceProvider;
final engagementAnalyticsServiceProvider =
    engagement.engagementAnalyticsServiceProvider;
final appLifecycleServiceProvider = lifecycle.appLifecycleServiceProvider;
final exportServiceProvider = export_service.exportServiceProvider;
final cloudTtsServiceProvider = cloud_tts.cloudTtsServiceProvider;

/// Captures durable speech routing before an optional transfer review.
Future<PrivacyPolicyRequest> captureChatSpeechPrivacyPolicy(
  ProviderContainer container, {
  required bool Function() ownerIsCurrent,
}) => waitForPrivacyPolicy(
  settings: container.read(privacySettingsProvider.notifier),
  readProDecision: () => container.read(entitlementAccessProvider).pro,
  ownerIsCurrent: ownerIsCurrent,
);

/// Retains attachment payloads only while this account partition stays active.
final chatHistoryAttachmentCacheProvider = Provider<ChatHistoryAttachmentCache>(
  (ref) {
    final cache = ChatHistoryAttachmentCache();
    ref.listen<LocalDataIdentity>(
      localDataIdentityProvider,
      (_, _) => cache.clear(),
    );
    ref.listen<LocalDataPartitionAccess>(
      localDataPartitionAccessProvider,
      (_, _) => cache.clear(),
    );
    ref.onDispose(cache.clear);
    return cache;
  },
);

/// Rebuilds provider context using this account's persisted attachments.
final chatMessageHistoryBuilderProvider = Provider<ChatMessageHistoryBuilder>((
  ref,
) {
  return ChatMessageHistoryBuilder(
    cache: ref.watch(chatHistoryAttachmentCacheProvider),
    loadAttachments: ref
        .watch(attachmentRepositoryProvider)
        .getAttachmentsForMessage,
    currentIdentity: () => ref.read(localDataIdentityProvider),
    isPartitionReady: () =>
        ref.read(localDataPartitionAccessProvider) ==
        LocalDataPartitionAccess.ready,
  );
});
