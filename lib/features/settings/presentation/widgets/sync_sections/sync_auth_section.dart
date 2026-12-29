// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../../core/config/app_chroma.dart';
import '../../../../../core/config/app_icons.dart';
import '../../../../../core/config/spacing.dart';
import '../../../../../core/config/typography.dart';
import '../settings_card.dart';
import '../settings_row.dart';

class SyncAuthSection extends StatelessWidget {
  final bool isEncryptionReady;
  final bool hasSalt;
  final bool ownedResetPending;
  final bool hasPendingEncryptionIdentity;
  final VoidCallback onUnlock;
  final VoidCallback onChangePassphrase;

  const SyncAuthSection({
    super.key,
    required this.isEncryptionReady,
    required this.hasSalt,
    this.ownedResetPending = false,
    required this.hasPendingEncryptionIdentity,
    required this.onUnlock,
    required this.onChangePassphrase,
  });

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;

    if (hasPendingEncryptionIdentity) {
      return SettingsCard(
        children: [
          SettingsRow(
            icon: AppIcons.keyOff,
            iconColor: context.chroma.warning,
            title: l10n.retry,
            subtitle: l10n.enterPassphraseDescription,
            onTap: onUnlock,
          ),
        ],
      );
    }

    if (!isEncryptionReady) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SettingsCard(
            children: [
              SettingsRow(
                icon: AppIcons.keyOff,
                iconColor: context.chroma.warning,
                title: hasSalt ? l10n.enterPassphrase : l10n.setupEncryption,
                semanticLabel: ownedResetPending
                    ? '${l10n.setupEncryption}. ${l10n.syncResetPendingDescription}'
                    : null,
                subtitle: ownedResetPending
                    ? l10n.syncResetPendingDescription
                    : hasSalt
                    ? l10n.enterPassphraseDescription
                    : l10n.setupEncryptionDescription,
                onTap: onUnlock,
              ),
            ],
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(
              AppSpacing.l,
              AppSpacing.s,
              AppSpacing.l,
              0,
            ),
            child: Container(
              padding: const EdgeInsets.all(AppSpacing.m),
              decoration: BoxDecoration(
                color: context.chroma.warningContainer,
                borderRadius: AppRadius.rM,
                border: Border.all(
                  color: context.chroma.warning.withValues(alpha: 0.45),
                  width: 1,
                ),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(
                    AppIcons.warningAmber,
                    color: context.chroma.warning,
                    size: 18,
                  ),
                  const SizedBox(width: AppSpacing.s),
                  Expanded(
                    child: Text(
                      l10n.passphraseWarning,
                      style: TextStyle(
                        fontFamily: AppTypography.fontFamily,
                        fontSize: 12.5,
                        color: context.chroma.textPrimary,
                        height: 1.4,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      );
    }

    return SettingsCard(
      children: [
        SettingsRow(
          icon: AppIcons.key,
          iconColor: context.chroma.success,
          title: l10n.encryptionConfigured,
          subtitle: l10n.encryptionConfiguredDescription,
          showChevron: false,
        ),
        SettingsRow(
          icon: AppIcons.password,
          title: l10n.changePassphrase,
          onTap: onChangePassphrase,
        ),
      ],
    );
  }
}
