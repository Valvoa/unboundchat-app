// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

import '../../../core/config/app_chroma.dart';
import '../../../core/config/spacing.dart';
import '../../../core/config/typography.dart';
import '../../../l10n/app_localizations.dart';
import '../../../shared/widgets/open_rail/kit/cta_button.dart';
import '../../settings/presentation/widgets/settings_card.dart';
import '../../settings/presentation/widgets/settings_scaffold.dart';
import 'pairing_page.dart';

/// A new connector binding preserves the old history's transport provenance.
class HermesE2eMigrationScreen extends StatelessWidget {
  const HermesE2eMigrationScreen({
    required this.legacyGatewayId,
    required this.label,
    super.key,
  });
  final String legacyGatewayId;

  /// The gateway's display label; the raw id is never shown.
  final String label;
  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context)!;
    return SettingsScaffold(
      title: l.hermesE2eTurnOn,
      child: ListView(
        padding: const EdgeInsets.all(AppSpacing.l),
        children: [
          SettingsCard(
            children: [
              Padding(
                padding: const EdgeInsets.all(AppSpacing.l),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text(
                      label,
                      style: AppTypography.sectionTitle.copyWith(
                        color: context.chroma.textPrimary,
                      ),
                    ),
                    const SizedBox(height: AppSpacing.l),
                    Text(l.hermesE2eMigrationSteps),
                    const SizedBox(height: AppSpacing.xl),
                    CtaButton(
                      label: l.e2ePairingTitle,
                      onPressedAsync: () async {
                        await Navigator.of(context).push<void>(
                          MaterialPageRoute(
                            builder: (_) => E2ePairingPage(
                              legacyGatewayId: legacyGatewayId,
                            ),
                          ),
                        );
                      },
                    ),
                  ],
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
