// SPDX-License-Identifier: MIT
part of 'backup_settings_screen.dart';

class _BackupEncryptionControls extends StatelessWidget {
  const _BackupEncryptionControls({
    required this.state,
    required this.transitionInFlight,
    required this.onToggle,
    required this.onChangePassword,
    required this.onRetry,
  });

  final BackupEncryptionState state;
  final bool transitionInFlight;
  final ValueChanged<bool> onToggle;
  final VoidCallback onChangePassword;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    if (!state.isResolved && state.error != null) {
      return AsyncValue<BackupEncryptionState>.error(
        state.error!,
        StackTrace.empty,
      ).view(
        data: (_) => const SizedBox.shrink(),
        // The notifier owns the read failure; this records its visible surface.
        event: LogEvents.uiSectionUnavailable,
        fields: {'section': LogValue.token('backup_encryption')},
        style: AsyncErrorStyle.panel,
        onRetry: onRetry,
      );
    }
    return SettingsCard(
      children: [
        SettingsToggleRow(
          icon: AppIcons.security,
          title: l10n.encryptBackup,
          subtitle: !state.isResolved
              ? l10n.loading
              : state.hasEncryptionKey
              ? l10n.encryptionConfigured
              : l10n.encryptionNotConfigured,
          value: state.isEncryptionEnabled,
          onChanged: state.isLoading || !state.isResolved || transitionInFlight
              ? null
              : onToggle,
        ),
        if (state.isEncryptionEnabled)
          SettingsRow(
            icon: AppIcons.key,
            title: state.hasEncryptionKey
                ? l10n.changeEncryptionPassword
                : l10n.setupEncryptionPassword,
            onTap: transitionInFlight || state.isLoading || !state.isResolved
                ? null
                : state.hasEncryptionKey
                ? onChangePassword
                : () => onToggle(true),
          ),
      ],
    );
  }
}

class _BackupNowControls extends StatelessWidget {
  final bool isBusy;
  final VoidCallback onBackupNow;
  final VoidCallback onRestore;
  final AppLocalizations l10n;

  const _BackupNowControls({
    required this.isBusy,
    required this.onBackupNow,
    required this.onRestore,
    required this.l10n,
  });

  @override
  Widget build(BuildContext context) => Row(
    children: [
      Expanded(
        child: CtaButton(
          label: l10n.backupNow,
          icon: AppIcons.backup,
          busy: isBusy,
          onPressed: isBusy ? null : onBackupNow,
        ),
      ),
      const SizedBox(width: AppSpacing.s),
      Expanded(
        child: CtaButton(
          label: l10n.restoreFromBackup,
          icon: AppIcons.restore,
          variant: CtaVariant.secondary,
          onPressed: onRestore,
        ),
      ),
    ],
  );
}

class _BackupDestinations extends StatelessWidget {
  final ScheduledBackupSettings settings;
  final GoogleDriveState googleDriveState;
  final bool nativeGoogleAvailable;
  final bool s3Connected;
  final bool networkShareConnected;
  final void Function(BackupTarget, bool) onTargetToggle;
  final VoidCallback onConfigureS3;
  final VoidCallback onConfigureNetworkShare;
  final AppLocalizations l10n;

  const _BackupDestinations({
    required this.settings,
    required this.googleDriveState,
    required this.nativeGoogleAvailable,
    required this.s3Connected,
    required this.networkShareConnected,
    required this.onTargetToggle,
    required this.onConfigureS3,
    required this.onConfigureNetworkShare,
    required this.l10n,
  });

  @override
  Widget build(BuildContext context) => SettingsCard(
    children: [
      SettingsToggleRow(
        icon: AppIcons.phoneAndroid,
        title: l10n.backupTargetLocal,
        subtitle: l10n.backupTargetLocalDesc,
        value: settings.backupToLocal,
        onChanged: (value) => onTargetToggle(BackupTarget.local, value),
      ),
      if (PlatformUI.isMobile && nativeGoogleAvailable)
        SettingsToggleRow(
          icon: AppIcons.cloud,
          title: l10n.googleDrive,
          subtitle: l10n.backupTargetCloudDesc,
          value: settings.backupToGoogleDrive,
          onChanged: googleDriveState.isConnected
              ? (value) => onTargetToggle(BackupTarget.googleDrive, value)
              : null,
        ),
      SettingsToggleRow(
        icon: AppIcons.cloud,
        title: l10n.backupTargetS3,
        subtitle: l10n.backupTargetS3Desc,
        value: settings.backupToS3,
        onChanged: (value) => s3Connected
            ? onTargetToggle(BackupTarget.s3, value)
            : onConfigureS3(),
      ),
      SettingsToggleRow(
        icon: AppIcons.storage,
        title: l10n.backupTargetNetworkShare,
        subtitle: l10n.backupTargetNetworkShareDesc,
        value: settings.backupToNetworkShare,
        onChanged: (value) => networkShareConnected
            ? onTargetToggle(BackupTarget.networkShare, value)
            : onConfigureNetworkShare(),
      ),
    ],
  );
}

class _RemoteDestinationCard extends StatelessWidget {
  final String providerName;
  final String title;
  final String subtitle;
  final bool isConnected;
  final VoidCallback onConfigure;
  final VoidCallback? onTest;
  final VoidCallback? onDelete;

  const _RemoteDestinationCard({
    required this.providerName,
    required this.title,
    required this.subtitle,
    required this.isConnected,
    required this.onConfigure,
    this.onTest,
    this.onDelete,
  });

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return Container(
      padding: const EdgeInsets.all(AppSpacing.m),
      decoration: BoxDecoration(
        color: context.chroma.surface,
        borderRadius: AppRadius.rM,
        border: Border.all(color: context.chroma.borderSubtle, width: 1),
      ),
      child: LayoutBuilder(
        builder: (context, constraints) {
          // Reserve readable text width before putting actions beside the title.
          final compact =
              constraints.maxWidth <
              MediaQuery.textScalerOf(context).scale(13.5) * 40;
          final header = Row(
            children: [
              Container(
                width: 36,
                height: 36,
                decoration: BoxDecoration(
                  color: isConnected
                      ? context.chroma.successContainer
                      : context.chroma.surfaceRaised,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(
                    color: context.chroma.borderSubtle,
                    width: 1,
                  ),
                ),
                alignment: Alignment.center,
                child: Icon(
                  isConnected ? AppIcons.cloudDone : AppIcons.cloudOff,
                  size: 18,
                  color: isConnected
                      ? context.chroma.success
                      : context.chroma.textTertiary,
                ),
              ),
              const SizedBox(width: AppSpacing.m),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      title,
                      style: TextStyle(
                        fontFamily: AppTypography.fontFamily,
                        fontSize: 13.5,
                        fontWeight: FontWeight.w600,
                        color: context.chroma.textPrimary,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      subtitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontFamily: AppTypography.fontFamily,
                        fontSize: 12,
                        color: context.chroma.textTertiary,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          );
          final actions = Wrap(
            spacing: AppSpacing.xs,
            runSpacing: AppSpacing.s,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              if (onTest != null) ...[
                Interactive(
                  style: InteractiveStyle.action,
                  onTap: onTest,
                  semanticLabel: l10n.testConnection,
                  child: const Icon(AppIcons.cloudSync, size: 16),
                ),
              ],
              if (onDelete != null) ...[
                Interactive(
                  style: InteractiveStyle.action,
                  onTap: onDelete,
                  semanticLabel: l10n.delete,
                  child: Icon(
                    AppIcons.deleteOutline,
                    size: 16,
                    color: context.chroma.danger,
                  ),
                ),
              ],
              Interactive(
                style: InteractiveStyle.action,
                onTap: onConfigure,
                semanticLabel: isConnected
                    ? l10n.edit
                    : l10n.addBackupDestination(providerName),
                child: Text(
                  isConnected
                      ? l10n.edit
                      : l10n.addBackupDestination(providerName),
                  style: const TextStyle(
                    fontFamily: AppTypography.fontFamily,
                    fontSize: 12.5,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ),
            ],
          );
          if (compact) {
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                header,
                const SizedBox(height: AppSpacing.m),
                actions,
              ],
            );
          }
          return Row(
            children: [
              Expanded(child: header),
              const SizedBox(width: AppSpacing.s),
              Expanded(
                child: Align(
                  alignment: AlignmentDirectional.centerEnd,
                  child: actions,
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}

class _BackupPathSection extends ConsumerWidget {
  final VoidCallback onSelect;
  final VoidCallback onReset;

  const _BackupPathSection({required this.onSelect, required this.onReset});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    final backupPath = ref.watch(backupPathProvider);

    return SettingsCard(
      children: [
        SettingsRow(
          icon: AppIcons.folder,
          title: l10n.backupLocation,
          subtitle: backupPath.effectivePath,
          onTap: onSelect,
        ),
        if (backupPath.isCustom)
          SettingsRow(
            icon: AppIcons.restore,
            title: l10n.resetToDefault,
            onTap: onReset,
          ),
      ],
    );
  }
}

class _ScheduledBackupsSection extends StatelessWidget {
  final ScheduledBackupSettings settings;
  final GoogleDriveState googleDriveState;
  final BackupEncryptionState encryptionState;
  final ValueChanged<bool> onToggle;
  final ValueChanged<BackupFrequency> onFrequencyChanged;
  final VoidCallback onTimeTap;
  final VoidCallback onTargetsTap;
  final ValueChanged<bool> onWifiOnlyChanged;
  final ValueChanged<int> onKeepCountChanged;
  final String Function(BackupFrequency) getFrequencyText;
  final String Function(Set<BackupTarget>) getTargetsDescription;

  const _ScheduledBackupsSection({
    required this.settings,
    required this.googleDriveState,
    required this.encryptionState,
    required this.onToggle,
    required this.onFrequencyChanged,
    required this.onTimeTap,
    required this.onTargetsTap,
    required this.onWifiOnlyChanged,
    required this.onKeepCountChanged,
    required this.getFrequencyText,
    required this.getTargetsDescription,
  });

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final canEnable = encryptionState.canScheduleBackups;

    return SettingsCard(
      children: [
        SettingsToggleRow(
          icon: AppIcons.schedule,
          title: l10n.automaticBackups,
          subtitle: canEnable
              ? l10n.scheduledBackupsOpenAppDescription
              : l10n.setupEncryptionForScheduled,
          value: settings.enabled && canEnable,
          onChanged: canEnable ? onToggle : null,
        ),
        if (settings.enabled) ...[
          Padding(
            padding: const EdgeInsetsDirectional.fromSTEB(16, 12, 16, 12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  l10n.backupFrequency,
                  style: AppTypography.rowTitle.copyWith(
                    color: context.chroma.textPrimary,
                  ),
                ),
                const SizedBox(height: AppSpacing.s),
                PillSegmented<BackupFrequency>(
                  value: settings.frequency,
                  onChanged: onFrequencyChanged,
                  segments: [
                    for (final frequency in BackupFrequency.values)
                      PillSegment(
                        value: frequency,
                        label: getFrequencyText(frequency),
                      ),
                  ],
                ),
              ],
            ),
          ),
          SettingsRow(
            icon: AppIcons.timerOutlined,
            title: l10n.preferredTime,
            rightText:
                '${settings.preferredHour.toString().padLeft(2, '0')}:${settings.preferredMinute.toString().padLeft(2, '0')}',
            onTap: onTimeTap,
          ),
          SettingsRow(
            icon: AppIcons.cloudDone,
            title: l10n.backupTargets,
            subtitle: getTargetsDescription(settings.targets),
            onTap: onTargetsTap,
          ),
          if (Platform.isAndroid || Platform.isIOS)
            SettingsToggleRow(
              icon: AppIcons.cloud,
              title: l10n.wifiOnly,
              value: settings.wifiOnly,
              onChanged: onWifiOnlyChanged,
            ),
          SettingsRow(
            icon: AppIcons.storage,
            title: l10n.keepLast,
            rightText: l10n.nBackups(settings.keepBackupCount),
            onTap: () => _showKeepCountPicker(context, l10n),
          ),
        ],
      ],
    );
  }

  void _showKeepCountPicker(BuildContext context, AppLocalizations l10n) {
    showAppSheet(
      context: context,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(
                AppSpacing.l,
                AppSpacing.l,
                AppSpacing.l,
                AppSpacing.s,
              ),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  l10n.keepLast,
                  style: TextStyle(
                    fontFamily: AppTypography.fontFamily,
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                    color: context.chroma.textPrimary,
                  ),
                ),
              ),
            ),
            for (final count in const [3, 5, 10, 20])
              SettingsRow(
                icon: AppIcons.storage,
                title: l10n.nBackups(count),
                showChevron: false,
                trailing: settings.keepBackupCount == count
                    ? Icon(
                        AppIcons.check,
                        size: 16,
                        color: context.chroma.accent,
                      )
                    : null,
                onTap: () {
                  onKeepCountChanged(count);
                  Navigator.pop(context);
                },
              ),
            const SizedBox(height: AppSpacing.l),
          ],
        ),
      ),
    );
  }
}
