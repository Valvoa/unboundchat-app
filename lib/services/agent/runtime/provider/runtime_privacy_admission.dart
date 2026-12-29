// SPDX-License-Identifier: MIT
import '../../../../features/models/data/repositories/model_repository.dart';
import '../../../../core/local_data/identity_pinned_reader.dart';
import '../../../../core/local_data/local_data_identity.dart';
import '../../../../core/local_data/local_data_partition_controller.dart';
import '../../../api/openrouter/openrouter_client.dart';
import '../../../privacy/ai_transfer_client_admission.dart';
import '../../../privacy/privacy_settings_provider.dart';
import '../../../subscription/subscription_providers.dart';
import '../../agent_run_lifecycle.dart';

/// The caller registers cancellation and completion before awaiting this read.
Future<PrivacyPolicyRequest> captureRuntimePrivacyPolicy(
  IdentityPinnedReader reader,
  LocalDataIdentity identity,
) async {
  if (!reader.isCurrent || reader.identity != identity) {
    throw const AiTransferAdmissionException(
      AiTransferAdmissionFailure.contextChanged,
    );
  }
  final barrier = reader.read(localDataWorkAdmissionBarrierProvider);
  final generation = barrier.captureGeneration(identity);
  final policy = await waitForPrivacyPolicy(
    settings: reader.read(privacySettingsProvider.notifier),
    readProDecision: () => reader.read(entitlementAccessProvider).pro,
    ownerIsCurrent: () =>
        reader.isCurrent && barrier.graphGeneration == generation,
  );
  if (policy.identity != identity) {
    throw const AiTransferAdmissionException(
      AiTransferAdmissionFailure.contextChanged,
    );
  }
  return policy;
}

bool isRuntimeRetentionQualified(
  UnifiedModel model,
  AgentModelService service,
) =>
    model.provider == ApiProviderType.openRouter &&
    model.supportsZdr &&
    service is OpenRouterService &&
    !service.isFreeTier;

/// Checks the selected recipient rather than a filtered picker or old metadata.
/// Provider wrappers still carry the same owner to final transport admission.
void requireRuntimePrivacyRecipient(
  AgentRunCancellationToken token,
  UnifiedModel model,
  AgentModelService service,
) {
  token.requirePrivacyCurrent();
  token.privacyPolicy?.requireRecipient(
    zeroRetentionQualified: isRuntimeRetentionQualified(model, service),
  );
}
