// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/config/app_chroma.dart';
import '../../../core/config/spacing.dart';
import '../../../core/config/typography.dart';
import '../../../l10n/app_localizations.dart';
import '../../../shared/widgets/open_rail/kit/cta_button.dart';
import '../data/hermes_migration_store.dart';
import '../../hermes/hermes_management_controller.dart';
import '../../hermes/hermes_management_models.dart';
import '../../hermes/presentation/widgets/hermes_management_dialogs.dart';
import '../../hermes/presentation/widgets/hermes_management_notice.dart';
import '../../settings/presentation/widgets/dialog_primitives.dart';
import '../../settings/presentation/widgets/settings_card.dart';

/// The routed migration's explicit source is the only removal target. Local
/// provenance is advisory and never grants authority to a plaintext transport.
class LegacyConnectionRemovalOffer extends ConsumerStatefulWidget {
  const LegacyConnectionRemovalOffer({required this.gatewayId, super.key});
  final String gatewayId;

  @override
  ConsumerState<LegacyConnectionRemovalOffer> createState() =>
      _LegacyConnectionRemovalOfferState();
}

class _LegacyConnectionRemovalOfferState
    extends ConsumerState<LegacyConnectionRemovalOffer> {
  bool _dismissed = false;
  bool _removing = false;
  HermesManagementResult? _result;

  @override
  void initState() {
    super.initState();
    recordHermesMigrationRemoval('shown', source: 'pairing');
  }

  Future<void> _remove() async {
    if (_removing) return;
    final controller = ref.read(hermesManagementControllerProvider.notifier);
    final scope = controller.captureConfirmationScope();
    if (scope == null) return;
    final gatewayId = widget.gatewayId;
    setState(() => _removing = true);
    try {
      final confirmed = await showHermesRevokeGatewayConfirmation(context);
      if (!mounted ||
          !identical(
            ref.read(hermesManagementControllerProvider.notifier),
            controller,
          ) ||
          !controller.isConfirmationScopeCurrent(scope) ||
          widget.gatewayId != gatewayId) {
        return;
      }
      if (!confirmed) {
        recordHermesMigrationRemoval('cancelled', source: 'pairing');
        return;
      }
      // The existing controller owns mutation deadlines, reconciliation, and
      // failure diagnostics, including the unknown outcome after a timeout.
      final result = await controller.revokeGateway(gatewayId);
      if (!mounted || !controller.isConfirmationScopeCurrent(scope)) return;
      final removed = switch (result.outcome) {
        HermesManagementOutcome.applied ||
        HermesManagementOutcome.appliedRefreshPending ||
        HermesManagementOutcome.alreadyAbsent => true,
        _ => false,
      };
      recordHermesMigrationRemoval(
        removed ? 'removed' : result.outcome.name,
        source: 'pairing',
      );
      setState(() {
        _result = result;
        _dismissed = removed;
      });
    } finally {
      if (mounted) setState(() => _removing = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context)!;
    final state = ref.watch(hermesManagementControllerProvider);
    final enabled =
        state.access == HermesManagementAccess.ready &&
        state.activeOperation == null &&
        !_removing;
    final notice = hermesManagementResultNotice(l, _result);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SizedBox(height: AppSpacing.l),
        if (!_dismissed)
          SettingsCard(
            children: [
              Padding(
                padding: const EdgeInsets.all(AppSpacing.l),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Semantics(
                      header: true,
                      child: Text(
                        l.hermesMigrationRemoveTitle,
                        style: AppTypography.sectionTitle.copyWith(
                          color: context.chroma.textPrimary,
                        ),
                      ),
                    ),
                    const SizedBox(height: AppSpacing.s),
                    Text(
                      l.hermesMigrationRemoveBody,
                      style: AppTypography.controlValue.copyWith(
                        color: context.chroma.textSecondary,
                      ),
                    ),
                    const SizedBox(height: AppSpacing.l),
                    CtaButton(
                      label: l.hermesMigrationRemoveOld,
                      onPressedAsync: enabled ? _remove : null,
                    ),
                    const SizedBox(height: AppSpacing.s),
                    CtaButton(
                      label: l.hermesMigrationKeep,
                      variant: CtaVariant.secondary,
                      onPressed: _removing
                          ? null
                          : () {
                              recordHermesMigrationRemoval(
                                'kept',
                                source: 'pairing',
                              );
                              setState(() => _dismissed = true);
                            },
                    ),
                  ],
                ),
              ),
            ],
          ),
        if (notice != null)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: AppSpacing.l),
            child: Semantics(
              liveRegion: true,
              child: AppCallout(
                tone: notice.tone,
                icon: notice.icon,
                message: notice.message,
              ),
            ),
          ),
        Padding(
          padding: const EdgeInsets.all(AppSpacing.l),
          child: Text(
            l.hermesMigrationDeviceNote,
            style: AppTypography.supporting.copyWith(
              color: context.chroma.textSecondary,
            ),
          ),
        ),
      ],
    );
  }
}
