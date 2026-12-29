// SPDX-License-Identifier: MIT
import '../../chat/domain/engine_ref.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../data/add_code_provider.dart';
import '../data/e2e_pairing_provider.dart';
import '../data/manual_pairing_provider.dart';
import 'pairing_screen.dart';
import 'paired_history_offer.dart';
import '../application/manual_pairing_controller.dart';
import 'legacy_connection_removal_offer.dart';

/// Routed owner for console pairing, including installations with no account.
class E2ePairingPage extends ConsumerWidget {
  const E2ePairingPage({
    this.legacyGatewayId,
    this.onPaired,
    this.onAgentPaired,
    super.key,
  });
  final VoidCallback? onPaired;
  final ValueChanged<HermesEngine>? onAgentPaired;
  final String? legacyGatewayId;
  @override
  Widget build(BuildContext context, WidgetRef ref) => PairingScreen(
    key: ObjectKey(ref.watch(manualPairingControllerProvider(legacyGatewayId))),
    onPaired: onPaired,
    onAgentPaired: onAgentPaired,
    historyOffer: Builder(
      builder: (context) {
        final manual = ref.read(
          manualPairingControllerProvider(legacyGatewayId),
        );
        final binding = manual.state is ManualPairingPaired
            ? (manual.state as ManualPairingPaired).binding
            : ref
                  .read(e2ePairingControllerProvider(legacyGatewayId))
                  .comparison
                  ?.binding;
        return binding == null
            ? const SizedBox.shrink()
            : PairedHistoryOffer(key: ValueKey(binding), gatewayId: binding);
      },
    ),
    migrationOffer: legacyGatewayId == null
        ? null
        : LegacyConnectionRemovalOffer(gatewayId: legacyGatewayId!),
    manualController: ref.watch(
      manualPairingControllerProvider(legacyGatewayId),
    ),
    controllerProvider: e2ePairingControllerProvider(legacyGatewayId),
    // One native flag serves every add-device route; separate instances
    // would release each other's lease.
    keepScreenAwake: ref.watch(addCodeScreenAwakeProvider).setEnabled,
  );
}
