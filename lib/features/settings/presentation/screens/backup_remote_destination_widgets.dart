// SPDX-License-Identifier: MIT
part of 'backup_settings_screen.dart';

class _GoogleDriveCard extends StatelessWidget {
  final GoogleDriveState driveState;
  final VoidCallback onSignIn;
  final VoidCallback onSignOut;

  const _GoogleDriveCard({
    required this.driveState,
    required this.onSignIn,
    required this.onSignOut,
  });

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final uncertaintyText = driveState.remoteRevocationUnknown
        ? l10n.backupSignOutRevocationUnknown
        : switch (driveState.error) {
            BackupErrorType.cloudAuthOutcomeUnknown =>
              l10n.backupFailureReasonCloudAuthUnknown,
            BackupErrorType.storageQuotaOutcomeUnknown =>
              l10n.backupFailureReasonQuotaUnknown,
            _ => null,
          };

    if (driveState.isLoading) {
      return Container(
        padding: const EdgeInsets.all(AppSpacing.m),
        decoration: BoxDecoration(
          color: context.chroma.surface,
          borderRadius: AppRadius.rM,
          border: Border.all(color: context.chroma.borderSubtle, width: 1),
        ),
        child: Row(
          children: [
            Icon(AppIcons.cloud, size: 18, color: context.chroma.accent),
            const SizedBox(width: AppSpacing.m),
            Expanded(
              child: Text(
                l10n.googleDrive,
                style: TextStyle(
                  fontFamily: AppTypography.fontFamily,
                  fontSize: 13.5,
                  fontWeight: FontWeight.w500,
                  color: context.chroma.textPrimary,
                ),
              ),
            ),
            SizedBox(
              width: 18,
              height: 18,
              child: CircularProgressIndicator(
                strokeWidth: 2,
                color: context.chroma.accent,
              ),
            ),
          ],
        ),
      );
    }

    if (driveState.isConnected) {
      return Container(
        padding: const EdgeInsets.all(AppSpacing.m),
        decoration: BoxDecoration(
          color: context.chroma.surface,
          borderRadius: AppRadius.rM,
          border: Border.all(color: context.chroma.borderSubtle, width: 1),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                if (driveState.userInfo?.photoUrl != null)
                  CircleAvatar(
                    radius: 18,
                    backgroundImage: NetworkImage(
                      driveState.userInfo!.photoUrl!,
                    ),
                  )
                else
                  Container(
                    width: 36,
                    height: 36,
                    decoration: BoxDecoration(
                      color: context.chroma.successContainer,
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(
                        color: context.chroma.success.withValues(alpha: 0.45),
                        width: 1,
                      ),
                    ),
                    alignment: Alignment.center,
                    child: Icon(
                      AppIcons.cloudDone,
                      size: 18,
                      color: context.chroma.success,
                    ),
                  ),
                const SizedBox(width: AppSpacing.m),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        driveState.userInfo?.displayName ?? l10n.googleDrive,
                        style: TextStyle(
                          fontFamily: AppTypography.fontFamily,
                          fontSize: 13.5,
                          fontWeight: FontWeight.w600,
                          color: context.chroma.textPrimary,
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      const SizedBox(height: 2),
                      Text(
                        driveState.userInfo?.email ?? l10n.connected,
                        style: TextStyle(
                          fontFamily: AppTypography.fontFamily,
                          fontSize: 12,
                          color: context.chroma.textTertiary,
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      if (driveState.quota != null) ...[
                        const SizedBox(height: 2),
                        Text(
                          l10n.storageUsed(
                            driveState.quota!.usedFormatted,
                            driveState.quota!.totalFormatted,
                          ),
                          style: TextStyle(
                            fontFamily: 'JetBrainsMono',
                            fontSize: 11,
                            color: context.chroma.textTertiary,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                const SizedBox(width: AppSpacing.s),
                Interactive(
                  style: InteractiveStyle.action,
                  onTap: onSignOut,
                  semanticLabel: l10n.signOut,
                  child: Text(
                    l10n.signOut,
                    style: const TextStyle(
                      fontFamily: AppTypography.fontFamily,
                      fontSize: 12.5,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ),
              ],
            ),
            if (uncertaintyText != null) ...[
              const SizedBox(height: AppSpacing.s),
              _StatusRow(
                icon: AppIcons.warning,
                text: uncertaintyText,
                tone: context.chroma.danger,
              ),
            ],
            if (!driveState.isLive) ...[
              const SizedBox(height: AppSpacing.m),
              GoogleSignInButton(
                style: GoogleSignInStyle.elevated,
                label: l10n.continueWithGoogle,
                onPressed: onSignIn,
              ),
            ],
          ],
        ),
      );
    }

    return Container(
      padding: const EdgeInsets.all(AppSpacing.m),
      decoration: BoxDecoration(
        color: context.chroma.surface,
        borderRadius: AppRadius.rM,
        border: Border.all(color: context.chroma.borderSubtle, width: 1),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 36,
                height: 36,
                decoration: BoxDecoration(
                  color: context.chroma.surfaceRaised,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(
                    color: context.chroma.borderSubtle,
                    width: 1,
                  ),
                ),
                alignment: Alignment.center,
                child: Icon(
                  AppIcons.cloudOff,
                  size: 18,
                  color: context.chroma.textTertiary,
                ),
              ),
              const SizedBox(width: AppSpacing.m),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      l10n.googleDrive,
                      style: TextStyle(
                        fontFamily: AppTypography.fontFamily,
                        fontSize: 13.5,
                        fontWeight: FontWeight.w500,
                        color: context.chroma.textPrimary,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      uncertaintyText ??
                          (driveState.error == null
                              ? l10n.notConnected
                              : l10n.googleDriveConnectionFailed),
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
          ),
          const SizedBox(height: AppSpacing.m),
          GoogleSignInButton(
            style: GoogleSignInStyle.elevated,
            label: l10n.continueWithGoogle,
            onPressed: onSignIn,
          ),
        ],
      ),
    );
  }
}
