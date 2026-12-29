// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../../core/errors/exceptions.dart';
import '../../../../../services/logging/app_logger.dart';
import '../../../../../services/logging/log_events.dart';
import '../../../../../services/logging/log_fields.dart';
import '../../../../../core/config/app_chroma.dart';
import '../../../../../core/config/app_icons.dart';
import '../../../../../core/config/page_transitions.dart';
import '../../../../../core/widgets/section_header.dart';
import '../../../../../services/storage/secure_storage_service.dart';
import '../../../../hermes/presentation/screens/hermes_management_screen.dart';
import '../../../../models/data/repositories/model_repository.dart';
import '../../../../self_hosted/data/providers/self_hosted_providers.dart';
import '../../../../self_hosted/presentation/screens/self_hosted_endpoints_screen.dart';
import '../../providers/api_key_provider.dart';
import '../../screens/api_key_setup_screen.dart';
import '../../screens/chatgpt_subscription_screen.dart';
import '../../../data/providers/chatgpt_subscription_provider.dart';
import '../settings_card.dart';
import '../settings_row.dart';

/// Mobile-shell wrapper for the "AI · API keys" section: shows per-provider
/// configured/not-configured rows for OpenRouter, OpenAI, Google, plus a
/// row that opens the self-hosted-endpoints management screen.
class ApiKeysSection extends StatelessWidget {
  const ApiKeysSection({super.key});

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SectionHeader(label: l10n.aiApiKeys),
        SettingsCard(children: apiKeysSectionTiles()),
      ],
    );
  }
}

/// Tile list for the API keys section. Shared by [ApiKeysSection] (mobile)
/// and `DesktopSettingsShell`'s per-category page.
List<Widget> apiKeysSectionTiles() {
  return const [
    _ApiKeyTile(provider: ApiProvider.openRouter),
    _ApiKeyTile(provider: ApiProvider.openAi),
    _ApiKeyTile(provider: ApiProvider.google),
    _ChatGptSubscriptionTile(),
    _SelfHostedEndpointsTile(),
    _HermesTile(),
  ];
}

class _ChatGptSubscriptionTile extends ConsumerWidget {
  const _ChatGptSubscriptionTile();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final signedIn = ref.watch(chatGptConnectionProvider);
    final l10n = AppLocalizations.of(context)!;
    return SettingsRow(
      icon: AppIcons.autoAwesome,
      title: l10n.chatGptSubscriptionTitle,
      subtitle: signedIn.value == true ? l10n.connected : l10n.notConfigured,
      onTap: () => Navigator.push(
        context,
        platformPageRoute(builder: (_) => const ChatGptSubscriptionScreen()),
      ),
    );
  }
}

class _ApiKeyTile extends ConsumerWidget {
  final ApiProvider provider;
  const _ApiKeyTile({required this.provider});

  IconData get _icon => switch (provider) {
    ApiProvider.openRouter => AppIcons.router,
    ApiProvider.openAi => AppIcons.autoAwesome,
    ApiProvider.google => AppIcons.gMobiledata,
  };

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final hasKeyAsync = ref.watch(hasApiKeyProvider(provider));
    final unverified = ref.watch(apiKeyUnverifiedProvider(provider));
    final l10n = AppLocalizations.of(context)!;

    return hasKeyAsync.when(
      data: (hasKey) => SettingsRow(
        icon: _icon,
        title: provider.displayName,
        subtitle: !hasKey
            ? l10n.notConfigured
            : unverified.when(
                skipLoadingOnRefresh: false,
                skipLoadingOnReload: false,
                data: (value) =>
                    value ? l10n.apiKeySavedUnverified : l10n.configured,
                loading: () => l10n.checkingStatus,
                error: (error, _) {
                  AppLogger.instance.event(
                    LogEvents.uiSectionUnavailable,
                    fields: {
                      'entityKind': LogValue.token('api_keys_section'),
                      'errorRuntimeType': LogValue.errorType(error),
                      'errorCode': LogValue.errorCode(
                        AppErrorCode.asyncReadFailed,
                      ),
                    },
                    error: error,
                  );
                  return l10n.errorCheckingStatus;
                },
              ),
        trailing: hasKey && unverified.asData?.value == false
            ? Icon(
                AppIcons.checkCircle,
                size: 18,
                color: context.chroma.success,
              )
            : null,
        showChevron: !hasKey,
        onTap: () => _openSetup(context, ref),
      ),
      loading: () => SettingsRow(
        icon: _icon,
        title: provider.displayName,
        subtitle: l10n.checkingStatus,
        trailing: const SizedBox(
          width: 16,
          height: 16,
          child: CircularProgressIndicator(strokeWidth: 2),
        ),
        showChevron: false,
      ),
      error: (error, _) {
        AppLogger.instance.event(
          LogEvents.uiSectionUnavailable,
          fields: {
            'entityKind': LogValue.token('api_keys_section'),
            'errorRuntimeType': LogValue.errorType(error),
            'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
          },
          error: error,
        );
        return SettingsRow(
          icon: _icon,
          title: provider.displayName,
          subtitle: l10n.errorCheckingStatus,
          onTap: () => _openSetup(context, ref),
        );
      },
    );
  }

  Future<void> _openSetup(BuildContext context, WidgetRef ref) async {
    final result = await Navigator.push<bool>(
      context,
      platformPageRoute(
        builder: (context) => ApiKeySetupScreen(provider: provider),
      ),
    );

    if (result != null) {
      ref.invalidate(hasApiKeyProvider(provider));
      ref.invalidate(configuredApiKeysProvider);
      await ref
          .read(modelsNotifierProvider.notifier)
          .fetchModels(forceRefresh: true);
    }
  }
}

class _SelfHostedEndpointsTile extends ConsumerWidget {
  const _SelfHostedEndpointsTile();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final endpoints = ref.watch(enabledSelfHostedEndpointsProvider);
    final l10n = AppLocalizations.of(context)!;

    return SettingsRow(
      icon: AppIcons.dns,
      title: l10n.selfHostedModels,
      subtitle: endpoints.isEmpty
          ? l10n.selfHostedNoEndpoints
          : l10n.selfHostedEndpointCount(endpoints.length),
      onTap: () => Navigator.push(
        context,
        platformPageRoute(
          builder: (context) => const SelfHostedEndpointsScreen(),
        ),
      ),
    );
  }
}

/// Hermes lives in the AI section, right after Self-Hosted Models: both
/// rows point at an externally-reachable model/agent endpoint. Icon is
/// [AppIcons.bot] (not [AppIcons.dns], used above by Self-Hosted Models)
/// so the two adjacent rows stay visually distinct.
class _HermesTile extends StatelessWidget {
  const _HermesTile();

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return SettingsRow(
      icon: AppIcons.bot,
      title: l10n.hermesAgents,
      subtitle: l10n.hermesSettingsSubtitle,
      onTap: () => Navigator.push(
        context,
        platformPageRoute(builder: (_) => const HermesManagementScreen()),
      ),
    );
  }
}
