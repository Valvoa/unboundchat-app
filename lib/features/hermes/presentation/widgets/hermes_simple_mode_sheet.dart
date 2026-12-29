// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../l10n/app_localizations.dart';
import '../../../../shared/utils/app_overlays.dart';
import '../../../../shared/widgets/open_rail/kit/cta_button.dart';
import '../../../../shared/widgets/open_rail/kit/sheet_header.dart';
import '../../../e2e/data/e2e_gateway_providers.dart';
import '../../../e2e/presentation/migration_screen.dart';
import '../../hermes_management_controller.dart';
import '../../agent_display_name_provider.dart';
import '../screens/hermes_management_screen.dart';

/// Opens the approved disclosure with the same gateway labels as Settings.
Future<void> showHermesSimpleModeSheet(
  BuildContext context,
  WidgetRef ref, {
  required String gatewayId,
  required ValueChanged<String> onAction,
}) {
  final pins = ref.read(hermesE2eGatewaysProvider).asData?.value;
  final gateways = ref.read(hermesManagementControllerProvider).gateways;
  final label =
      ref.read(agentDisplayNamesProvider)[gatewayId] ??
      buildHermesGatewayLabels(
        AppLocalizations.of(context)!,
        {
          ...?pins?.keys,
          ...gateways.map((gateway) => gateway.gatewayId),
          gatewayId,
        }.toList(),
      )[gatewayId]!;
  final navigator = Navigator.of(context);
  final sheet = showAppSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    builder: (_) => HermesSimpleModeSheet(
      onAction: onAction,
      onTurnOn: () => navigator.push<void>(
        MaterialPageRoute(
          builder: (_) => HermesE2eMigrationScreen(
            legacyGatewayId: gatewayId,
            label: label,
          ),
        ),
      ),
    ),
  );
  onAction('shown');
  return sheet;
}

/// Shared Simple mode disclosure for the header and the first saved chat.
class HermesSimpleModeSheet extends StatelessWidget {
  const HermesSimpleModeSheet({
    required this.onAction,
    required this.onTurnOn,
    super.key,
  });

  final ValueChanged<String> onAction;
  final VoidCallback onTurnOn;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return SingleChildScrollView(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          OpenRailSheetHeader(
            title: l10n.hermesSimpleModeSheetTitle,
            titleMaxLines: 4,
            closeLabel: l10n.close,
            onClose: () => Navigator.of(context).pop(),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(
              AppSpacing.l,
              AppSpacing.s,
              AppSpacing.l,
              AppSpacing.l,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  l10n.hermesSimpleModeSheetBody,
                  style: AppTypography.controlValue,
                ),
                const SizedBox(height: AppSpacing.l),
                CtaButton(
                  label: l10n.hermesE2eTurnOn,
                  onPressed: () {
                    onAction('turn_on');
                    Navigator.of(context).pop();
                    onTurnOn();
                  },
                ),
                const SizedBox(height: AppSpacing.s),
                CtaButton(
                  label: l10n.hermesSimpleModeKeep,
                  variant: CtaVariant.secondary,
                  onPressed: () {
                    onAction('kept');
                    Navigator.of(context).pop();
                  },
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
