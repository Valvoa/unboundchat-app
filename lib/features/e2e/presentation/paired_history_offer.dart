// SPDX-License-Identifier: MIT
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../hermes/presentation/widgets/hermes_history_offer.dart';
import '../data/agent_profile_provider.dart';
import '../data/history_offer_diagnostics.dart';

/// Mounted only on success; an authenticated capability enables discovery.
class PairedHistoryOffer extends ConsumerStatefulWidget {
  const PairedHistoryOffer({required this.gatewayId, super.key});
  final String gatewayId;

  @override
  ConsumerState<PairedHistoryOffer> createState() => _PairedHistoryOfferState();
}

class _PairedHistoryOfferState extends ConsumerState<PairedHistoryOffer> {
  String? _recordedOmission;
  @override
  Widget build(BuildContext context) {
    final profiles = ref.watch(agentProfilesProvider);
    if (profiles.hasError) {
      if (_recordedOmission != 'list_failed') {
        _recordedOmission = 'list_failed';
        recordHistoryOfferOmitted(ref, 'list_failed', error: profiles.error);
      }
      return const SizedBox.shrink();
    }
    final profile = profiles.value?[widget.gatewayId];
    if (profile == null || !profile.capabilities.historyImport) {
      if (profiles.hasValue && _recordedOmission != 'no_capability') {
        _recordedOmission = 'no_capability';
        recordHistoryOfferOmitted(ref, 'no_capability');
      }
      return const SizedBox.shrink();
    }
    _recordedOmission = null;
    return HermesHistoryOffer(gatewayId: widget.gatewayId);
  }
}
