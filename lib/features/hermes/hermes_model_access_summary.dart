// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../e2e/data/agent_credentials_provider.dart';
import 'presentation/widgets/model_access_picker.dart';
import '../../core/errors/exceptions.dart';
import '../../services/logging/log_fields.dart';

/// What the settings row shows for an encrypted agent's model access.
sealed class HermesModelAccessSummary {
  const HermesModelAccessSummary();
}

/// The agent has a default provider, by display name.
final class HermesModelAccessReady extends HermesModelAccessSummary {
  const HermesModelAccessReady(this.provider);
  final String provider;
}

/// The connector reports no provider: the agent cannot answer.
final class HermesModelAccessMissing extends HermesModelAccessSummary {
  const HermesModelAccessMissing();
}

/// Null while unknown (not yet asked, or the agent is offline), so the row
/// never claims a state it has not observed.
final hermesModelAccessSummaryProvider =
    Provider.family<HermesModelAccessSummary?, String>((ref, gatewayId) {
      final role = ref.watch(agentCredentialsAdministratorProvider(gatewayId));
      if (role.hasError) {
        ref.read(agentCredentialsDiagnosticProvider)(
          agentCredentialsFailureEvent(role.error),
          fields: {
            'operation': LogValue.token('model_access_membership'),
            ...failureReasonFields(
              role.error!,
              fallbackCode: AppErrorCode.agentCredentialsRemoteFailed,
            ),
          },
        );
      }
      if (role.asData?.value != true) return null;
      final status = ref.watch(agentCredentialsStatusProvider(gatewayId));
      if (status.hasError) {
        ref.read(agentCredentialsDiagnosticProvider)(
          agentCredentialsFailureEvent(status.error),
          fields: {
            'operation': LogValue.token('model_access_status'),
            ...failureReasonFields(
              status.error!,
              fallbackCode: AppErrorCode.agentCredentialsRemoteFailed,
            ),
          },
        );
        return null;
      }
      if (status.isLoading) return null;
      final provider = status.asData?.value.defaultProvider;
      return provider == null
          ? const HermesModelAccessMissing()
          : HermesModelAccessReady(modelProviderNamed(provider).name);
    });
