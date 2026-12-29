// SPDX-License-Identifier: MIT
import '../privacy/ai_transfer_review.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../../core/config/interaction_budgets.dart';
import '../../../../../shared/utils/guarded_action.dart';
import '../../../../../services/logging/log_events.dart';
import '../../../../../core/config/app_chroma.dart';
import '../../../../../core/config/app_icons.dart';
import '../../../../../core/config/page_transitions.dart';
import '../../../../../core/widgets/section_header.dart';
import '../../../../../services/privacy/privacy_settings_provider.dart';
import '../../../../models/data/repositories/model_repository.dart';
import '../../../data/providers/settings_service_providers.dart';
import '../../screens/app_lock_settings_screen.dart';
import '../settings_card.dart';
import '../settings_row.dart';
import '../settings_toggle_row.dart';

/// Mobile-shell wrapper for the "Security & Privacy" section: app lock
/// mode plus the Zero Data Retention toggle.
class SecurityPrivacySection extends StatelessWidget {
  const SecurityPrivacySection({super.key});

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SectionHeader(label: l10n.securityAndPrivacy),
        SettingsCard(children: securityPrivacySectionTiles()),
      ],
    );
  }
}

/// Tile list for the Security & Privacy section. Shared by
/// [SecurityPrivacySection] (mobile) and `DesktopSettingsShell`'s
/// per-category page.
List<Widget> securityPrivacySectionTiles() {
  return const [
    _AppLockSettingsTile(),
    _PrivacySettingsTile(),
    AiTransferSettingsTile(),
  ];
}

class _AppLockSettingsTile extends ConsumerWidget {
  const _AppLockSettingsTile();

  String _modeName(BuildContext context, AppLockMode mode) {
    final l10n = AppLocalizations.of(context)!;
    switch (mode) {
      case AppLockMode.disabled:
        return l10n.appLockModeDisabled;
      case AppLockMode.pin:
        return l10n.appLockModePin;
      case AppLockMode.biometric:
        return l10n.appLockModeBiometric;
    }
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final settings = ref.watch(appLockSettingsProvider);
    final l10n = AppLocalizations.of(context)!;
    return SettingsRow(
      icon: settings.isEnabled ? AppIcons.lock : AppIcons.lockOpenOutlined,
      title: l10n.appLock,
      subtitle: _modeName(context, settings.mode),
      trailing: settings.isEnabled
          ? Icon(AppIcons.checkCircle, size: 18, color: context.chroma.success)
          : null,
      showChevron: !settings.isEnabled,
      onTap: () => Navigator.push(
        context,
        platformPageRoute(builder: (_) => const AppLockSettingsScreen()),
      ),
    );
  }
}

class _PrivacySettingsTile extends ConsumerWidget {
  const _PrivacySettingsTile();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final settings = ref.watch(privacySettingsProvider);
    final l10n = AppLocalizations.of(context)!;
    final retryChoice = settings.resolution == PrivacyPolicyResolution.failed
        ? settings.pendingZdrEnabled
        : null;

    Future<void> save(bool value) async {
      final notifier = ref.read(privacySettingsProvider.notifier);
      final cue = ref.read(audioCueServiceProvider);
      final saved = await runGuardedAction<bool>(
        context,
        event: LogEvents.uiPrivacySettingsObserved,
        within: InteractionBudgets.storage,
        failureMessage: (l10n) => l10n.failedToSave(l10n.unknownError),
        action: () async {
          await notifier.setZdrEnabled(value);
          return true;
        },
      );
      if (saved != true || !context.mounted) return;
      await cue.playToggle();
      if (!context.mounted) return;
      await runGuardedAction<void>(
        context,
        event: LogEvents.uiPrivacySettingsObserved,
        within: InteractionBudgets.storage,
        failureMessage: (l10n) => l10n.failedToSave(l10n.unknownError),
        action: () => ref
            .read(modelsNotifierProvider.notifier)
            .fetchModels(forceRefresh: true),
      );
    }

    final toggle = SettingsToggleRow(
      icon: AppIcons.shieldOutlined,
      title: l10n.zeroDataRetention,
      subtitle: retryChoice != null
          ? l10n.failedToSave(l10n.unknownError)
          : settings.zdrEnabled
          ? l10n.zeroDataRetentionActiveNote
          : l10n.zeroDataRetentionDescription,
      value: settings.zdrEnabled,
      onChanged: save,
    );
    if (retryChoice == null) return toggle;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        toggle,
        SettingsRow(
          icon: AppIcons.shieldOutlined,
          title: l10n.retry,
          semanticLabel: '${l10n.zeroDataRetention}, ${l10n.retry}',
          showChevron: false,
          onTap: () => save(retryChoice),
        ),
      ],
    );
  }
}
