// SPDX-License-Identifier: MIT
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/database/tables.dart' show HermesGatewayAvailability;
import '../../services/hermes/hermes_relay_client.dart'
    show HermesRelayManagementGateway;
import '../../services/hermes/hermes_relay_providers.dart';
import '../e2e/data/e2e_gateway_providers.dart' show hermesE2eGatewaysProvider;
import '../e2e/data/hermes_migration_store.dart' show hermesMigrationsProvider;
import 'hermes_removed_agents.dart';

/// Visible state of one plain Simple (legacy) agent on this device.
enum HermesDeviceAgentState { online, offline, unknown, hidden }

/// The one rule every agent list on this device applies to plain Simple
/// agents: the side menu, Settings → Agents, the model picker, new agent
/// chat, the app bar and the agent-chats filter.
///
/// Until this partition applied a full relay list, nothing is hidden. A
/// complete Settings list supersedes older session-only names. A later
/// session pass can name agents again. Ids the E2E store governs keep their
/// own path.
///
/// An agent the person removed from this device is hidden everywhere, before
/// any list too, until the relay reports it connected again.
@immutable
final class HermesDeviceAgents {
  HermesDeviceAgents({
    required List<HermesRelayManagementGateway> discovered,
    required Set<String> absent,
    required HermesRelayNamedAgents named,
    required Set<String>? governed,
    HermesRemovedAgentMarks? removed = HermesRemovedAgentMarks.none,
  }) : discovered = List.unmodifiable(discovered),
       _connected = {
         for (final gateway in discovered) gateway.gatewayId: gateway.connected,
       },
       _absent = Set.unmodifiable(absent),
       _named = named.management == null && named.topology == null
           ? null
           : Set.unmodifiable({...?named.management, ...?named.topology}),
       _hasManagementList = named.management != null,
       _sessionNamed = named.topology ?? const {},
       _governed = governed == null ? null : Set.unmodifiable(governed),
       _removed = removed;

  /// The relay's last management list in this partition.
  final List<HermesRelayManagementGateway> discovered;

  final Map<String, bool> _connected;
  final Set<String> _absent;

  /// The union of the applicable full lists, or null before any were applied.
  final Set<String>? _named;
  final bool _hasManagementList;

  /// The latest applied topology pass's names: the session stored their
  /// availability from that pass.
  final Set<String> _sessionNamed;

  /// Encrypted, replaced and legacy-source ids, or null while the E2E state
  /// is loading or failed.
  final Set<String>? _governed;

  /// The person's "Remove from this device" marks; null while they load.
  final HermesRemovedAgentMarks? _removed;

  /// Whether this partition applied a full agent list from the relay.
  bool get applied => _named != null;

  /// Whether the removal marks are loaded. Lists wait for them, so a removed
  /// agent never shows for a frame.
  bool get marksReady => _removed != null;

  /// Whether the E2E state is known, so governed ids can be told apart.
  bool get governanceKnown => _governed != null;

  /// The relay's last connection flag for [gatewayId], or null if unlisted.
  bool? connected(String gatewayId) => _connected[gatewayId];

  /// Whether this rule decides [gatewayId]. An id the E2E store governs keeps
  /// its master behaviour.
  bool rules(String gatewayId) => _governed?.contains(gatewayId) != true;

  /// Whether the person removed [gatewayId] from this device and it has not
  /// connected since. A connected agent always shows; a governed id ignores
  /// the mark. While the E2E state loads the mark still hides.
  bool removed(String gatewayId) =>
      _connected[gatewayId] != true &&
      rules(gatewayId) &&
      (_removed?.contains(gatewayId) ?? false);

  /// Whether [gatewayId] is a Simple agent an applied list no longer names:
  /// the "Not on the server" section. Never while E2E state or marks load.
  bool notOnServer(String gatewayId) {
    final named = _named;
    return _governed != null &&
        _removed != null &&
        rules(gatewayId) &&
        named != null &&
        !named.contains(gatewayId) &&
        !_connected.containsKey(gatewayId) &&
        !_absent.contains(gatewayId) &&
        !removed(gatewayId);
  }

  /// [stored] is the saved row's availability, or null without a saved row.
  HermesDeviceAgentState legacyState(
    String gatewayId,
    HermesGatewayAvailability? stored,
  ) {
    if (_absent.contains(gatewayId)) return HermesDeviceAgentState.hidden;
    final connected = _connected[gatewayId];
    if (connected == true) return HermesDeviceAgentState.online;
    if (removed(gatewayId)) return HermesDeviceAgentState.hidden;
    if (connected == false) return HermesDeviceAgentState.offline;
    final named = _named;
    // Before an applied list a saved row proves nothing either way.
    if (named == null) return HermesDeviceAgentState.unknown;
    if (named.contains(gatewayId)) {
      // The applied pass stored readable agents as available. A named agent
      // whose channel read failed was stored as available again when the
      // pass carried its last applied topology, and as not when none was
      // known. A Settings list that could not read it says nothing newer
      // than an older stored row.
      return _sessionNamed.contains(gatewayId) &&
              stored == HermesGatewayAvailability.available
          ? HermesDeviceAgentState.online
          : HermesDeviceAgentState.offline;
    }
    // Not named is not "offline": the relay no longer names it.
    return _governed == null && !_hasManagementList
        ? HermesDeviceAgentState.unknown
        : HermesDeviceAgentState.hidden;
  }
}

HermesDeviceAgents _deviceAgents(Ref ref, Set<String>? governed) {
  final removed = ref.watch(hermesRemovedAgentsProvider);
  final observation = ref.watch(hermesRelayObservationProvider);
  return HermesDeviceAgents(
    discovered: ref.watch(hermesDiscoveredGatewaysProvider),
    absent: ref.watch(hermesManagementAbsentGatewayIdsProvider),
    named: ref
        .read(hermesRelayObservationProvider.notifier)
        .deviceNames(observation),
    governed: governed,
    // A partition switch reloads: the old partition's marks never apply.
    removed: removed.isLoading ? null : removed.value,
  );
}

/// The shared "agents on this device" projection for the current partition.
///
/// The menu and pickers resolve E2E routes before this rule: an encrypted row
/// follows its binding, and a protected id fails the legacy check and is never
/// listed. So nothing here waits for the E2E state.
final hermesDeviceAgentsProvider = Provider<HermesDeviceAgents>(
  (ref) => _deviceAgents(ref, const {}),
);

/// The same rule for Settings → Agents, whose saved cards include agents the
/// E2E store governs. Before a complete Settings list, unsettled governance
/// keeps saved agents visible.
final hermesSettingsDeviceAgentsProvider = Provider<HermesDeviceAgents>((ref) {
  final pins = ref.watch(hermesE2eGatewaysProvider);
  final migrations = ref.watch(hermesMigrationsProvider);
  return _deviceAgents(ref, switch ((pins, migrations)) {
    (AsyncData(value: final pins), AsyncData(value: final migrations)) => {
      ...pins.keys,
      for (final route in pins.values)
        if (route case {'legacySource': final String source}) source,
      ...migrations.keys,
    },
    _ => null,
  });
});
