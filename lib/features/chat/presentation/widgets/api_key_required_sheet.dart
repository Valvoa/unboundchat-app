// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_icons.dart';
import '../../../../core/config/page_transitions.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/widgets/interactive.dart';
import '../../../../features/models/data/repositories/model_repository.dart';
import '../../../../services/storage/secure_storage_service.dart';
import '../../../settings/presentation/screens/api_key_setup_screen.dart';
import '../../../self_hosted/presentation/screens/self_hosted_endpoints_screen.dart';
import '../../../settings/presentation/widgets/settings_card.dart';
import '../../../../shared/widgets/provider_chip.dart';

/// Shown when the user taps "New chat" without any way to send a message —
/// no API key configured and (on Apple platforms) no server-proxied free
/// tier, or the
/// free tier is exhausted elsewhere. Pops with `true` after the user
/// successfully adds an API key, `null` otherwise.
class ApiKeyRequiredSheet extends StatelessWidget {
  const ApiKeyRequiredSheet({super.key});

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final chroma = context.chroma;
    return SafeArea(
      top: false,
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(
          AppSpacing.l,
          AppSpacing.m,
          AppSpacing.l,
          AppSpacing.l,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Icon(AppIcons.key, size: 36, color: chroma.accent),
            const SizedBox(height: AppSpacing.m),
            Text(
              l10n.apiKeyRequired,
              textAlign: TextAlign.center,
              style: AppTypography.screenTitle.copyWith(
                color: chroma.textPrimary,
              ),
            ),
            const SizedBox(height: AppSpacing.s),
            Text(
              l10n.apiKeyRequiredDescription,
              textAlign: TextAlign.center,
              style: AppTypography.chatBody.copyWith(
                color: chroma.textTertiary,
              ),
            ),
            const SizedBox(height: AppSpacing.l),
            Interactive(
              style: InteractiveStyle.cta,
              onTap: () => _openSetup(context, ApiProvider.openRouter),
              semanticLabel: l10n.setUpApiKey,
              child: Text(
                l10n.setUpApiKey,
                style: AppTypography.controlLabel.copyWith(
                  color: chroma.onAccent,
                ),
              ),
            ),
            const SizedBox(height: AppSpacing.m),
            SettingsCard(
              children: [
                _ProviderRow(
                  label: ApiProvider.openAi.displayName,
                  provider: ApiProviderType.openAi,
                  onTap: () => _openSetup(context, ApiProvider.openAi),
                ),
                _ProviderRow(
                  label: ApiProvider.google.displayName,
                  provider: ApiProviderType.google,
                  onTap: () => _openSetup(context, ApiProvider.google),
                ),
                _ProviderRow(
                  label: l10n.selfHostedModels,
                  provider: ApiProviderType.selfHosted,
                  onTap: () => Navigator.of(context).push(
                    platformPageRoute(
                      builder: (_) => const SelfHostedEndpointsScreen(),
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: AppSpacing.s),
            Center(
              child: Interactive(
                style: InteractiveStyle.action,
                onTap: () => Navigator.of(context).pop(),
                semanticLabel: l10n.maybeLater,
                child: Text(
                  l10n.maybeLater,
                  style: AppTypography.controlLabel.copyWith(
                    color: chroma.textTertiary,
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _openSetup(BuildContext context, ApiProvider provider) async {
    final navigator = Navigator.of(context);
    final result = await navigator.push<bool>(
      platformPageRoute(builder: (_) => ApiKeySetupScreen(provider: provider)),
    );
    if (result == true) {
      navigator.pop(true);
    }
  }
}

class _ProviderRow extends StatelessWidget {
  const _ProviderRow({
    required this.label,
    required this.provider,
    required this.onTap,
  });

  final String label;
  final ApiProviderType provider;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Interactive(
    style: InteractiveStyle.settingsRow,
    onTap: onTap,
    semanticLabel: label,
    child: Row(
      children: [
        ProviderChip(
          model: UnifiedModel(
            id: provider.name,
            name: label,
            provider: provider,
          ),
          mode: ProviderChipMode.tint,
        ),
        const SizedBox(width: AppSpacing.m),
        Expanded(
          child: Text(
            label,
            style: AppTypography.settingsTitle.copyWith(
              color: context.chroma.textPrimary,
            ),
          ),
        ),
        Icon(
          Directionality.of(context) == TextDirection.rtl
              ? AppIcons.chevronLeft
              : AppIcons.chevronRight,
          color: context.chroma.textTertiary,
        ),
      ],
    ),
  );
}
