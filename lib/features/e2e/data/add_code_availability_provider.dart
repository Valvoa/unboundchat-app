// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/network/http_client_factory.dart';
import '../../../core/async/bounded.dart';
import '../../../core/config/interaction_budgets.dart';
import '../../../core/local_data/local_data_identity.dart';
import '../../../services/e2e/add_code_diagnostics.dart';
import '../../../services/e2e/add_code_relay.dart';
import '../../../services/e2e/trusted_add_auto_relay.dart';
import '../../../services/hermes/hermes_relay_providers.dart'
    show hermesRelayBaseUriProvider;
import '../../../services/hermes/hermes_relay_protocol.dart';
import '../../../services/logging/log_events.dart';
import 'e2e_gateway_providers.dart';
import 'e2e_runtime_provider.dart';

/// Revision negotiation is distinct from a connector version or admin flag.
const addCodeCapability = 'trusted_add_code_v1_r6';

/// Tests substitute the HTTP seam without constructing a general API client.
final addCodeRelayProvider = Provider.family<AddCodeRelay, Uri>((ref, origin) {
  final relay = AddCodeRelay(
    httpClientFactory: ref.watch(httpClientFactoryProvider),
    origin: origin,
  );
  ref.onDispose(relay.close);
  return relay;
});

/// Keeps the selected automatic-add recovery transport alive independently
/// of creation.
final trustedAddAutoRelayProvider = Provider.family<TrustedAddAutoRelay, Uri>((
  ref,
  origin,
) {
  final relay = TrustedAddAutoRelay(
    httpClientFactory: ref.watch(httpClientFactoryProvider),
    origin: origin,
  );
  ref.onDispose(relay.close);
  return relay;
});

/// Shared partition-owned work survives navigation and disposable projections.
/// Membership affects signed authority, not public discovery or protocol support.
void refreshAddCodeAvailability(
  Ref ref,
  String binding, {
  bool authorityChanged = false,
}) {
  final evidence = ref.read(addCodeAvailabilityProvider(binding));
  if (!authorityChanged) {
    if (evidence.isLoading) return;
    if (evidence.asData?.value == true) {
      addCodeEvent(AddCodeOperation.availability, 'reused', enabled: true);
      return;
    }
  }
  addCodeEvent(AddCodeOperation.availability, 'refresh_requested');
  ref.invalidate(addCodeConnectorCapabilitiesProvider(binding));
  ref.invalidate(addCodeAvailabilityProvider(binding));
}

/// Watching the runtime's synchronous token also fences late protocol replies.
final addCodeGatewayGenerationProvider = Provider.family<Object?, String>((
  ref,
  binding,
) {
  final runtime = ref.watch(hermesE2eRuntimeProvider).asData?.value;
  if (runtime == null) return null;
  final changes = runtime.gatewayGenerationChanges(binding).listen((_) {
    ref.invalidateSelf();
  });
  ref.onDispose(() => unawaited(changes.cancel()));
  return runtime.gatewayGeneration(binding);
});

/// Null binding is relay-only. Installed bindings require authenticated support.
/// Keep pending work and positive evidence for the partition/gateway generation.
final addCodeAvailabilityProvider = FutureProvider.autoDispose
    .family<bool, String?>((ref, binding) async {
      final lease = ref.keepAlive();
      var retain = false;
      if (binding != null) {
        ref.listen(addCodeGatewayGenerationProvider(binding), (previous, next) {
          // The first actor completes this probe's startup. Retiring any known
          // actor instead discards both completed and still-pending evidence.
          if (previous != null && !identical(previous, next)) {
            ref.invalidateSelf();
          }
        });
      }
      ref.watch(localDataIdentityProvider);
      try {
        var origin = ref.watch(hermesRelayBaseUriProvider);
        if (binding != null) {
          final routes = await ref.watch(hermesE2eGatewaysProvider.future);
          final url = routes[binding]?['url'] as String?;
          if (url == null) {
            addCodeEvent(
              AddCodeOperation.availability,
              'binding_unconfigured',
              enabled: false,
            );
            return false;
          }
          origin = Uri.parse(Uri.parse(url).replace(scheme: 'https').origin);
        }
        if (origin == null) {
          addCodeEvent(
            AddCodeOperation.availability,
            'unconfigured',
            enabled: false,
          );
          return false;
        }
        final available = await ref
            .watch(addCodeRelayProvider(origin))
            .available();
        if (!available || binding == null) return available;
        // Include runtime opening and time queued behind another reader in
        // the budget, rather than starting it only after protocol is sent.
        final capabilities = await bounded(
          ref.watch(addCodeConnectorCapabilitiesProvider(binding).future),
          within: InteractionBudgets.hermesRead,
          onTimeout: LogEvents.apiAddCodeTimedOut,
          reportError: (error, elapsed) => addCodeEvent(
            AddCodeOperation.availability,
            'negotiation_unavailable',
            error: error,
            elapsed: elapsed,
            enabled: false,
          ),
        );
        final enabled = capabilities.contains(addCodeCapability);
        addCodeEvent(
          AddCodeOperation.availability,
          'negotiated',
          enabled: enabled,
        );
        retain = enabled;
        return enabled;
        // log-hygiene: ignore addCodeEvent owns this fail-closed
        // discovery diagnostic.
      } on Object catch (error) {
        addCodeEvent(
          AddCodeOperation.availability,
          'unavailable',
          error: error,
          enabled: false,
        );
        return false;
      } finally {
        if (!retain) lease.close();
      }
    }, retry: (_, _) => null);

/// Only the encrypted foreground actor can supply this capability set. Tests
/// replace this seam; public discovery and connector versions cannot populate it.
final addCodeConnectorCapabilitiesProvider = FutureProvider.autoDispose
    .family<Set<String>, String>((ref, binding) async {
      ref.watch(localDataIdentityProvider);
      final runtime = await ref.read(hermesE2eRuntimeProvider.future);
      final actor = await runtime.gateway(binding);
      if (!ref.mounted) return {};
      // Subscribe after opening: startup must not invalidate its own queued
      // negotiation as the first actor acquires its generation.
      ref.watch(addCodeGatewayGenerationProvider(binding));
      final generation = runtime.gatewayGeneration(binding);
      final descriptor = await actor.request('protocol', {
        'maxVersion': 3,
        'accept': [
          ...hermesRelaySupportedCapabilities.map((c) => c.wireName),
          'history_import_v1',
          'agent_credentials_v1',
          'agent_profile_v1',
          addCodeCapability,
        ],
      });

      if (generation == null ||
          !identical(generation, runtime.gatewayGeneration(binding))) {
        addCodeEvent(AddCodeOperation.availability, 'retired', enabled: false);
        return {};
      }
      final capabilities = Set<String>.from(descriptor['capabilities'] as List);
      return capabilities;
    }, retry: (_, _) => null);

/// A new owner action negotiates against the reconciled current membership.
/// Keeping an old provider alive must not reuse its predecessor capability set.
Future<Set<String>> freshAddCodeConnectorCapabilities(
  Ref ref,
  String binding,
) => ref.refresh(addCodeConnectorCapabilitiesProvider(binding).future);
