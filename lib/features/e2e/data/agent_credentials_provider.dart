// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show ProviderFamily;

import '../../../core/local_data/local_data_identity.dart';
import '../../../core/errors/exceptions.dart';
import '../../../services/logging/app_logger.dart';
import '../../../services/logging/log_events.dart';
import '../../../services/logging/log_fields.dart';
import '../../../services/hermes/hermes_agent_credentials_client.dart';
import '../../../services/storage/secure_storage_provider.dart';
import '../../../services/storage/secure_storage_service.dart';
import 'e2e_gateway_providers.dart';
import 'e2e_runtime_provider.dart';
import 'e2e_devices_provider.dart';

export '../../../services/hermes/hermes_agent_credentials_client.dart';

/// Local signed role changes are observable without sending an owner command.
final agentCredentialsAdministratorProvider = StreamProvider.autoDispose
    .family<bool, String>((ref, binding) {
      final owner = ref.watch(e2eDeviceReadOwnerProvider(binding));
      bool? lastRole;
      return Stream<void>.multi((sink) {
        final subscription = owner.authorityChanges.listen(sink.add);
        sink.add(null);
        sink.onCancel = subscription.cancel;
      }).asyncMap((_) async {
        final role = await owner.isAdministrator();
        if (role != lastRole) {
          lastRole = role;
          AppLogger.instance.event(
            LogEvents.apiAgentCredentialsOk,
            fields: {
              'operation': LogValue.token('model_access_membership'),
              'administrator': LogValue.flag(role),
            },
          );
        }
        return role;
      });
    });

/// Bound to the same account and secure storage as the existing E2E runtime.
final agentCredentialsClientProvider = Provider.autoDispose
    .family<HermesAgentCredentialsClient, String>((ref, binding) {
      final identity = ref.watch(localDataIdentityProvider);
      final storage = ref.watch(secureStorageProvider);
      final membership = ref.watch(e2eDeviceReadOwnerProvider(binding));
      void requireCurrent() {
        if (!ref.mounted ||
            ref.read(localDataIdentityProvider) != identity ||
            ref.read(localDataPartitionAccessProvider) !=
                LocalDataPartitionAccess.ready) {
          throw const AgentCredentialsException(
            AgentCredentialsFailure.forbidden,
          );
        }
      }

      Future<bool> isAdministrator() async {
        requireCurrent();
        final allowed = await membership.isAdministrator();
        requireCurrent();
        return allowed;
      }

      return HermesAgentCredentialsClient(
        requireCurrent: requireCurrent,
        isAdministrator: isAdministrator,
        onMutationApplied: ref.read(
          agentCredentialsStatusRefresherProvider(binding),
        ),
        encryptedConnectorAvailable: () =>
            ref
                .read(hermesE2eGatewaysProvider)
                .asData
                ?.value
                .containsKey(binding) ??
            false,
        readOpenRouterKey: () => storage.getApiKey(ApiProvider.openRouter),
        request: (body, {requestId}) async {
          final runtime = await ref.read(hermesE2eRuntimeProvider.future);
          requireCurrent();
          final actor = await runtime.gateway(binding);
          requireCurrent();
          // Runtime opening can span a membership rotation. Recheck the signed
          // role after that wait, before admitting any owner-only ciphertext.
          if (!await isAdministrator()) {
            throw const AgentCredentialsException(
              AgentCredentialsFailure.unauthorizedDevice,
            );
          }
          return actor.request(
            'agent_credentials_v1',
            body,
            requestId: requestId,
          );
        },
      );
    });

/// Fresh secret-free status; mutation callers invalidate this after settlement.
final agentCredentialsStatusProvider = FutureProvider.autoDispose
    .family<AgentCredentialsStatus, String>(
      (ref, binding) =>
          ref.watch(agentCredentialsClientProvider(binding)).status(),
    );

/// Discovered from the bound stock Hermes, with no platform restrictions here.
final agentCredentialsProvidersProvider = FutureProvider.autoDispose
    .family<List<AgentCredentialProvider>, String>(
      (ref, binding) =>
          ref.watch(agentCredentialsClientProvider(binding)).providers(),
    );

/// Presence only, from precisely the store used by useExistingOpenRouterKey.
final hasSavedAgentOpenRouterKeyProvider = FutureProvider.autoDispose<bool>((
  ref,
) async {
  AppLogger.instance.event(
    LogEvents.apiAgentCredentialsStarted,
    fields: {'operation': LogValue.token('saved_model_key_presence')},
  );
  try {
    final key = await ref
        .watch(secureStorageProvider)
        .getApiKey(ApiProvider.openRouter);
    AppLogger.instance.event(
      LogEvents.apiAgentCredentialsOk,
      fields: {
        'operation': LogValue.token('saved_model_key_presence'),
        'present': LogValue.flag(key != null && key.isNotEmpty),
      },
    );
    return key != null && key.isNotEmpty;
  } on Object catch (error) {
    AppLogger.instance.event(
      LogEvents.apiAgentCredentialsFailed,
      fields: {
        'operation': LogValue.token('saved_model_key_presence'),
        'errorRuntimeType': LogValue.errorType(error),
        'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
      },
    );
    rethrow;
  }
});

/// Injected diagnostics keep the Hermes UI kernel free of a concrete logger.
final agentCredentialsDiagnosticProvider = Provider<AgentCredentialsDiagnostic>(
  (_) =>
      (event, {required fields}) =>
          AppLogger.instance.event(event, fields: fields),
);

/// An account-bound settlement callback that survives a settings route exit.
/// Late commands refresh the observed status without retaining a WidgetRef.
final ProviderFamily<void Function(), String>
agentCredentialsStatusRefresherProvider =
    Provider.family<void Function(), String>((ref, binding) {
      final identity = ref.watch(localDataIdentityProvider);
      return () {
        if (ref.mounted && ref.read(localDataIdentityProvider) == identity) {
          final previous = ref
              .read(agentCredentialsStatusProvider(binding))
              .asData
              ?.value;
          final watch = Stopwatch()..start();
          void logRefresh(AgentCredentialsStatus? status) {
            AppLogger.instance.event(
              status == null
                  ? LogEvents.apiAgentCredentialsStarted
                  : LogEvents.apiAgentCredentialsOk,
              fields: {
                'operation': LogValue.token('model_status_refresh'),
                'providerCount': LogValue.count(
                  status?.providers.length ?? previous?.providers.length ?? 0,
                ),
                'hasDefaultProvider': LogValue.flag(
                  (status ?? previous)?.defaultProvider != null,
                ),
                'durationMs': LogValue.elapsed(watch.elapsed),
              },
            );
          }

          logRefresh(null);
          ref.invalidate(agentCredentialsStatusProvider(binding));
          unawaited(() async {
            try {
              final status = await ref.read(
                agentCredentialsStatusProvider(binding).future,
              );
              if (ref.mounted &&
                  ref.read(localDataIdentityProvider) == identity) {
                logRefresh(status);
              }
            } on Object catch (error) {
              AppLogger.instance.event(
                agentCredentialsFailureEvent(error),
                fields: {
                  'operation': LogValue.token('model_status_refresh'),
                  'providerCount': LogValue.count(
                    previous?.providers.length ?? 0,
                  ),
                  'hasDefaultProvider': LogValue.flag(
                    previous?.defaultProvider != null,
                  ),
                  'durationMs': LogValue.elapsed(watch.elapsed),
                  'errorRuntimeType': LogValue.errorType(error),
                  'errorCode': LogValue.errorCode(
                    error is LoggableError
                        ? error.errorCode
                        : AppErrorCode.asyncReadFailed,
                  ),
                  ...connectorRefusalFields(error),
                },
              );
            }
          }());
        }
      };
    });

/// These outcomes cannot prove whether a remote command took effect.
bool agentCredentialsOutcomeUnknown(Object? error) =>
    error is AgentCredentialsException &&
    const {
      AgentCredentialsFailure.unreachable,
      AgentCredentialsFailure.timedOut,
      AgentCredentialsFailure.outcomeUnknown,
    }.contains(error.failure);
