// SPDX-License-Identifier: MIT
// ignore_for_file: use_build_context_synchronously

import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/utils/native_dialog_scope.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/page_transitions.dart';
import '../../../../core/config/platform_ui.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/errors/exceptions.dart';
import '../../../../core/local_data/local_data_identity.dart';
import '../../../../core/widgets/interactive.dart';
import '../../../../core/widgets/section_header.dart';
import '../../../../services/backup/backup_models.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../services/storage/secure_storage_service.dart';
import '../../../../shared/utils/guarded_action.dart';
import '../../../../shared/utils/app_overlays.dart';
import '../../../../shared/widgets/app_feedback.dart';
import '../../../../shared/widgets/google_sign_in_button.dart';
import '../../../../shared/providers/google_auth_capabilities_provider.dart';
import '../../../../shared/widgets/async_value_view.dart';
import '../../../../shared/widgets/open_rail/kit/cta_button.dart';
import '../../../../shared/widgets/open_rail/kit/pill_segmented.dart';
import '../../../../shared/widgets/open_rail/kit/state_card.dart';
import '../../data/providers/settings_backup_controller.dart';
import '../providers/backup_path_provider.dart';
import '../providers/backup_provider.dart';
import '../widgets/backup_progress_dialog.dart';
import '../widgets/security_key_dialog.dart';
import '../widgets/settings_card.dart';
import '../widgets/settings_row.dart';
import '../widgets/settings_scaffold.dart';
import '../widgets/settings_toggle_row.dart';
import 'backup_remote_config_dialogs.dart';
import 'restore_screen.dart';
import 'package:unboundchat/core/config/app_chroma.dart';

part 'backup_remote_destination_widgets.dart';
part 'backup_settings_controls.dart';

/// Where the user wants to restore from. Drives [RestoreScreen]'s view.
enum RestoreSource { all, googleDrive, file }

enum _RemoteDestinationDeleteChoice { removeOnly, purgeBackups }

class BackupSettingsScreen extends ConsumerStatefulWidget {
  const BackupSettingsScreen({super.key});

  @override
  ConsumerState<BackupSettingsScreen> createState() =>
      _BackupSettingsScreenState();
}

class _BackupSettingsScreenState extends ConsumerState<BackupSettingsScreen> {
  bool _isCreatingBackup = false;
  bool _encryptionTransitionInFlight = false;

  @override
  void initState() {
    super.initState();
    ref.listenManual(backupEncryptionStateProvider, (_, state) {
      AppLogger.instance.event(
        LogEvents.settingsScheduledBackupSettingsObserved,
        fields: {
          'action': LogValue.token('encryption_availability'),
          'allowed': LogValue.flag(state.canScheduleBackups),
          'resolved': LogValue.flag(state.isResolved),
          'enabled': LogValue.flag(state.isEncryptionEnabled),
        },
      );
    }, fireImmediately: true);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final nativeGoogleAvailable = ref.watch(nativeGoogleAuthAvailableProvider);
    final googleDriveState = nativeGoogleAvailable
        ? ref.watch(googleDriveStateProvider)
        : const GoogleDriveState();
    final s3Snapshot = ref.watch(s3BackupSnapshotProvider);
    final networkShareSnapshot = ref.watch(networkShareBackupSnapshotProvider);
    final scheduledSettings = ref.watch(effectiveBackupSettingsProvider);
    final encryptionState = ref.watch(backupEncryptionStateProvider);
    final comprehensiveBackup = ref.watch(comprehensiveBackupInfoProvider);
    final estimatedSize = ref.watch(estimatedBackupSizeProvider);
    // One snapshot supplies both labels, so one error produces one diagnostic.
    final s3Labels = s3Snapshot.when(
      data: (snapshot) => (
        title: snapshot.config?.effectiveDisplayName ?? l10n.s3Storage,
        subtitle:
            snapshot.config?.bucket ?? l10n.backupDestinationNotConfigured,
      ),
      loading: () => (title: l10n.s3Storage, subtitle: l10n.loading),
      error: (error, stack) {
        AppLogger.instance.event(
          LogEvents.backupS3SnapshotLoadFailed,
          fields: asyncReadFailureFields(error),
          error: error,
          stackTrace: stack,
        );
        return (title: l10n.s3Storage, subtitle: l10n.couldNotLoadThisSection);
      },
    );
    final networkShareLabels = networkShareSnapshot.when(
      data: (snapshot) => (
        title: snapshot.config?.effectiveDisplayName ?? l10n.networkShare,
        subtitle: snapshot.config == null
            ? l10n.backupDestinationNotConfigured
            : snapshot.userInfo?.displayName ?? l10n.notConnected,
      ),
      loading: () => (title: l10n.networkShare, subtitle: l10n.loading),
      error: (error, stack) {
        AppLogger.instance.event(
          LogEvents.backupNetworkShareSnapshotLoadFailed,
          fields: asyncReadFailureFields(error),
          error: error,
          stackTrace: stack,
        );
        return (
          title: l10n.networkShare,
          subtitle: l10n.couldNotLoadThisSection,
        );
      },
    );

    return SettingsScaffold(
      title: l10n.backupAndRestore,
      child: ListView(
        padding: EdgeInsets.only(
          top: AppSpacing.s,
          bottom: 24 + MediaQuery.of(context).padding.bottom,
        ),
        children: [
          _BackupStatusCard(
            backupInfo: comprehensiveBackup,
            estimatedSize: estimatedSize,
            l10n: l10n,
            formatDateTime: _formatDateTime,
            onRetry: () => ref.invalidate(comprehensiveBackupInfoProvider),
            getTargetsDescription: (targets) =>
                _getTargetsDescription(context, targets),
          ),
          const SizedBox(height: AppSpacing.l),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: AppSpacing.l),
            child: _BackupNowControls(
              isBusy: _isCreatingBackup,
              onBackupNow: () => _createBackup(context, scheduledSettings),
              onRestore: () => _navigateToRestore(context, RestoreSource.all),
              l10n: l10n,
            ),
          ),
          SectionHeader(label: l10n.security),
          _BackupEncryptionControls(
            state: encryptionState,
            transitionInFlight: _encryptionTransitionInFlight,
            onToggle: (value) =>
                _toggleEncryption(context, value, encryptionState),
            onChangePassword: () => _changeEncryptionPassword(context),
            onRetry: () =>
                ref.read(backupEncryptionStateProvider.notifier).refresh(),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(
              AppSpacing.l,
              AppSpacing.s,
              AppSpacing.l,
              0,
            ),
            child: Text(
              l10n.encryptionDescription,
              style: TextStyle(
                fontFamily: AppTypography.fontFamily,
                fontSize: 12,
                color: context.chroma.textTertiary,
                height: 1.5,
              ),
            ),
          ),
          SectionHeader(label: l10n.backupTargets),
          _BackupDestinations(
            settings: scheduledSettings,
            googleDriveState: googleDriveState,
            nativeGoogleAvailable: nativeGoogleAvailable,
            s3Connected: s3Snapshot.asData?.value.isConnected ?? false,
            networkShareConnected:
                networkShareSnapshot.asData?.value.isConnected ?? false,
            onTargetToggle: (target, selected) => ref
                .read(scheduledBackupSettingsProvider.notifier)
                .toggleTarget(target, selected),
            onConfigureS3: () =>
                _showS3ConfigDialog(context, selectTargetAfterSave: true),
            onConfigureNetworkShare: () => _showNetworkShareConfigDialog(
              context,
              selectTargetAfterSave: true,
            ),
            l10n: l10n,
          ),
          const SizedBox(height: AppSpacing.s),
          SettingsCard(
            children: [
              SettingsRow(
                icon: PlatformUI.isDesktop ? AppIcons.saveAlt : AppIcons.share,
                title: PlatformUI.isDesktop
                    ? l10n.saveBackupCopy
                    : l10n.shareBackupFile,
                subtitle: PlatformUI.isDesktop
                    ? l10n.saveBackupCopyDesc
                    : l10n.shareLastBackup,
                onTap: () => PlatformUI.isDesktop
                    ? _saveBackupCopy(context)
                    : _shareLastBackup(context),
              ),
            ],
          ),
          if (PlatformUI.isMobile) ...[
            SectionHeader(label: l10n.googleDrive),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: AppSpacing.l),
              child: !nativeGoogleAvailable
                  ? Text(l10n.googleConnectorAuthUnavailable)
                  : _GoogleDriveCard(
                      driveState: googleDriveState,
                      onSignIn: () =>
                          ref.read(googleDriveStateProvider.notifier).signIn(),
                      onSignOut: () =>
                          ref.read(googleDriveStateProvider.notifier).signOut(),
                    ),
            ),
          ],
          SectionHeader(label: l10n.s3Storage),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: AppSpacing.l),
            child: _RemoteDestinationCard(
              providerName: l10n.s3Storage,
              title: s3Labels.title,
              subtitle: s3Labels.subtitle,
              isConnected: s3Snapshot.asData?.value.isConnected ?? false,
              onConfigure: () => _showS3ConfigDialog(context),
              onTest: s3Snapshot.asData?.value.config == null
                  ? null
                  : () => _testRemoteDestination(context, CloudProviderType.s3),
              onDelete: s3Snapshot.asData?.value.config == null
                  ? null
                  : () => _confirmDeleteRemoteDestination(
                      context,
                      CloudProviderType.s3,
                    ),
            ),
          ),
          SectionHeader(label: l10n.networkShare),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: AppSpacing.l),
            child: _RemoteDestinationCard(
              providerName: l10n.networkShare,
              title: networkShareLabels.title,
              subtitle: networkShareLabels.subtitle,
              isConnected:
                  networkShareSnapshot.asData?.value.isConnected ?? false,
              onConfigure: () => _showNetworkShareConfigDialog(context),
              onTest: networkShareSnapshot.asData?.value.config == null
                  ? null
                  : () => _testRemoteDestination(
                      context,
                      CloudProviderType.networkShare,
                    ),
              onDelete: networkShareSnapshot.asData?.value.config == null
                  ? null
                  : () => _confirmDeleteRemoteDestination(
                      context,
                      CloudProviderType.networkShare,
                    ),
            ),
          ),
          if (PlatformUI.isDesktop) ...[
            SectionHeader(label: l10n.backupLocation),
            _BackupPathSection(
              onSelect: () => _selectBackupPath(context),
              onReset: () async {
                await ref.read(backupPathProvider.notifier).clearCustomPath();
                if (mounted) {
                  AppFeedback.success(context, l10n.backupPathReset);
                }
              },
            ),
          ],
          SectionHeader(label: l10n.automaticBackups),
          _ScheduledBackupsSection(
            settings: scheduledSettings,
            googleDriveState: googleDriveState,
            encryptionState: encryptionState,
            onToggle: (value) async {
              await ref
                  .read(scheduledBackupSettingsProvider.notifier)
                  .setEnabled(value);
            },
            onFrequencyChanged: (value) {
              ref
                  .read(scheduledBackupSettingsProvider.notifier)
                  .setFrequency(value);
            },
            onTimeTap: () => _selectTime(context),
            onTargetsTap: () =>
                _showTargetSelectionDialog(context, scheduledSettings),
            onWifiOnlyChanged: (value) {
              ref
                  .read(scheduledBackupSettingsProvider.notifier)
                  .setWifiOnly(value);
            },
            onKeepCountChanged: (value) {
              ref
                  .read(scheduledBackupSettingsProvider.notifier)
                  .setKeepBackupCount(value);
            },
            getFrequencyText: (f) => _getFrequencyText(l10n, f),
            getTargetsDescription: (targets) =>
                _getTargetsDescription(context, targets),
          ),
        ],
      ),
    );
  }

  String _getTargetsDescription(
    BuildContext context,
    Set<BackupTarget> targets,
  ) {
    final l10n = AppLocalizations.of(context)!;
    final parts = <String>[];
    if (targets.contains(BackupTarget.local)) parts.add(l10n.backupTargetLocal);
    if (targets.contains(BackupTarget.googleDrive)) {
      parts.add(l10n.googleDrive);
    }
    if (targets.contains(BackupTarget.s3)) parts.add(l10n.backupTargetS3);
    if (targets.contains(BackupTarget.networkShare)) {
      parts.add(l10n.backupTargetNetworkShare);
    }
    return parts.join(' + ');
  }

  String _formatDateTime(DateTime date) {
    return '${date.year}-${date.month.toString().padLeft(2, '0')}-${date.day.toString().padLeft(2, '0')} '
        '${date.hour.toString().padLeft(2, '0')}:${date.minute.toString().padLeft(2, '0')}';
  }

  String _getFrequencyText(AppLocalizations l10n, BackupFrequency frequency) {
    switch (frequency) {
      case BackupFrequency.daily:
        return l10n.daily;
      case BackupFrequency.weekly:
        return l10n.weekly;
      case BackupFrequency.monthly:
        return l10n.monthly;
    }
  }

  Future<void> _toggleEncryption(
    BuildContext context,
    bool enable,
    BackupEncryptionState currentState,
  ) async {
    if (_encryptionTransitionInFlight) return;
    setState(() => _encryptionTransitionInFlight = true);

    try {
      final l10n = AppLocalizations.of(context)!;

      if (enable) {
        if (!currentState.hasEncryptionKey) {
          final password = await _showSetupEncryptionDialog(context);
          if (password != null && mounted) {
            final outcome = await ref
                .read(backupEncryptionStateProvider.notifier)
                .enableEncryption(password);
            if (outcome == BackupEncryptionUpdateOutcome.succeeded && mounted) {
              AppFeedback.success(context, l10n.encryptionEnabled);
            }
            if (outcome == BackupEncryptionUpdateOutcome.failed && mounted) {
              AppFeedback.error(context, l10n.failedToSave(l10n.unknownError));
            }
          }
        } else {
          final outcome = await ref
              .read(backupEncryptionStateProvider.notifier)
              .enableStoredEncryption();
          if (outcome == BackupEncryptionUpdateOutcome.failed && mounted) {
            AppFeedback.error(context, l10n.failedToSave(l10n.unknownError));
          }
        }
      } else {
        final outcome = await ref
            .read(backupEncryptionStateProvider.notifier)
            .disableEncryption();
        if (outcome == BackupEncryptionUpdateOutcome.failed && mounted) {
          AppFeedback.error(context, l10n.failedToSave(l10n.unknownError));
        }
      }
    } finally {
      if (mounted) {
        setState(() => _encryptionTransitionInFlight = false);
      }
    }
  }

  Future<String?> _showSetupEncryptionDialog(BuildContext context) async {
    final l10n = AppLocalizations.of(context)!;
    return showAppDialog<String>(
      context: context,
      barrierDismissible: false,
      builder: (context) => SecurityKeyDialog(
        title: l10n.setupEncryptionPassword,
        confirmMode: true,
      ),
    );
  }

  Future<void> _changeEncryptionPassword(BuildContext context) async {
    if (_encryptionTransitionInFlight) return;
    setState(() => _encryptionTransitionInFlight = true);

    try {
      final l10n = AppLocalizations.of(context)!;

      final currentPassword = await showAppDialog<String>(
        context: context,
        builder: (context) => SecurityKeyDialog(
          title: l10n.enterCurrentPassword,
          confirmMode: false,
        ),
      );

      if (currentPassword == null || !mounted) return;

      final isValid = await runGuardedAction<bool>(
        context,
        event: LogEvents.backupEncryptionProbeDegraded,
        action: () => ref
            .read(backupEncryptionStateProvider.notifier)
            .verifyPassword(currentPassword),
        failureMessage: (l10n) => l10n.error(l10n.unknownError),
      );
      if (isValid == null) return;

      if (!isValid) {
        if (mounted) {
          AppFeedback.warning(context, l10n.invalidSecurityKey);
        }
        return;
      }

      final newPassword = await showAppDialog<String>(
        context: context,
        barrierDismissible: false,
        builder: (context) =>
            SecurityKeyDialog(title: l10n.enterNewPassword, confirmMode: true),
      );

      if (newPassword != null && mounted) {
        final outcome = await ref
            .read(backupEncryptionStateProvider.notifier)
            .changePassword(newPassword);
        if (outcome == BackupEncryptionUpdateOutcome.succeeded && mounted) {
          AppFeedback.success(context, l10n.passwordChanged);
        }
        if (outcome == BackupEncryptionUpdateOutcome.failed && mounted) {
          AppFeedback.error(context, l10n.failedToSave(l10n.unknownError));
        }
      }
    } finally {
      if (mounted) {
        setState(() => _encryptionTransitionInFlight = false);
      }
    }
  }

  Future<void> _selectTime(BuildContext context) async {
    final settings = ref.read(scheduledBackupSettingsProvider);
    final time = await showTimePicker(
      context: context,
      initialTime: TimeOfDay(
        hour: settings.preferredHour,
        minute: settings.preferredMinute,
      ),
    );
    if (time != null) {
      await ref
          .read(scheduledBackupSettingsProvider.notifier)
          .setPreferredTime(time.hour, time.minute);
    }
  }

  Future<void> _showTargetSelectionDialog(
    BuildContext context,
    ScheduledBackupSettings settings,
  ) async {
    final l10n = AppLocalizations.of(context)!;
    final parentContext = context;
    final nativeGoogleAvailable = ref.read(nativeGoogleAuthAvailableProvider);
    final googleDriveState = nativeGoogleAvailable
        ? ref.read(googleDriveStateProvider)
        : const GoogleDriveState();
    final s3Connected =
        ref.read(s3BackupSnapshotProvider).asData?.value.isConnected ?? false;
    final networkShareConnected =
        ref
            .read(networkShareBackupSnapshotProvider)
            .asData
            ?.value
            .isConnected ??
        false;

    await showAppSheet<void>(
      context: context,
      builder: (context) => Consumer(
        builder: (context, ref, _) {
          final current = ref.watch(effectiveBackupSettingsProvider);
          return SafeArea(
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
                      l10n.backupTargets,
                      style: TextStyle(
                        fontFamily: AppTypography.fontFamily,
                        fontSize: 15,
                        fontWeight: FontWeight.w600,
                        color: context.chroma.textPrimary,
                      ),
                    ),
                  ),
                ),
                SettingsToggleRow(
                  icon: AppIcons.phoneAndroid,
                  title: l10n.backupTargetLocal,
                  subtitle: l10n.backupTargetLocalDesc,
                  value: current.backupToLocal,
                  onChanged: (v) => ref
                      .read(scheduledBackupSettingsProvider.notifier)
                      .toggleTarget(BackupTarget.local, v),
                ),
                if (nativeGoogleAvailable)
                  SettingsToggleRow(
                    icon: AppIcons.cloud,
                    title: l10n.googleDrive,
                    subtitle: l10n.backupTargetCloudDesc,
                    value: current.backupToGoogleDrive,
                    onChanged: googleDriveState.isConnected
                        ? (v) => ref
                              .read(scheduledBackupSettingsProvider.notifier)
                              .toggleTarget(BackupTarget.googleDrive, v)
                        : null,
                  ),
                SettingsToggleRow(
                  icon: AppIcons.cloud,
                  title: l10n.backupTargetS3,
                  subtitle: s3Connected
                      ? l10n.backupTargetS3Desc
                      : l10n.tapToSetUpBackupTarget,
                  value: current.backupToS3,
                  onChanged: (v) {
                    if (s3Connected) {
                      ref
                          .read(scheduledBackupSettingsProvider.notifier)
                          .toggleTarget(BackupTarget.s3, v);
                    } else {
                      Navigator.pop(context);
                      _showS3ConfigDialog(
                        parentContext,
                        selectTargetAfterSave: true,
                      );
                    }
                  },
                ),
                SettingsToggleRow(
                  icon: AppIcons.folder,
                  title: l10n.backupTargetNetworkShare,
                  subtitle: networkShareConnected
                      ? l10n.backupTargetNetworkShareDesc
                      : l10n.tapToSetUpBackupTarget,
                  value: current.backupToNetworkShare,
                  onChanged: (v) {
                    if (networkShareConnected) {
                      ref
                          .read(scheduledBackupSettingsProvider.notifier)
                          .toggleTarget(BackupTarget.networkShare, v);
                    } else {
                      Navigator.pop(context);
                      _showNetworkShareConfigDialog(
                        parentContext,
                        selectTargetAfterSave: true,
                      );
                    }
                  },
                ),
                const SizedBox(height: AppSpacing.l),
              ],
            ),
          );
        },
      ),
    );
    return Future.value();
  }

  Future<void> _createBackup(
    BuildContext context,
    ScheduledBackupSettings settings,
  ) async {
    final l10n = AppLocalizations.of(context)!;
    final encryptionNotifier = ref.read(backupEncryptionStateProvider.notifier);
    try {
      await encryptionNotifier.waitForResolution();
    } on SecureStorageException {
      // BackupEncryptionStateNotifier._load owns resolution diagnostics.
      if (mounted) {
        AppFeedback.error(context, l10n.backupFailed(l10n.unknownError));
      }
      return;
    }
    final encryptionState = ref.read(backupEncryptionStateProvider);

    final BackupEncryptionKeyMaterial? keyMaterial;
    if (encryptionState.isEncryptionEnabled) {
      if (!encryptionState.hasEncryptionKey) {
        if (mounted) await _toggleEncryption(context, true, encryptionState);
        return;
      }
      keyMaterial = await encryptionNotifier.getEncryptionKey();

      if (keyMaterial == null) {
        if (mounted) {
          AppFeedback.warning(context, l10n.encryptionNotConfigured);
        }
        return;
      }
    } else {
      keyMaterial = null;
    }

    if (!mounted) return;

    setState(() => _isCreatingBackup = true);

    settings = ref.read(effectiveBackupSettingsProvider);
    final backupToCloud = settings.backupToGoogleDrive;
    final backupToS3 = settings.backupToS3;
    final backupToNetworkShare = settings.backupToNetworkShare;
    final backupToLocal = settings.backupToLocal;
    final resolutionWatch = Stopwatch()..start();
    AppLogger.instance.event(
      LogEvents.backupProviderApiStarted,
      fields: {
        'operation': LogValue.token('manual_destination_preflight'),
        'targetCount': LogValue.count(settings.targets.length),
      },
    );
    var destination = BackupTarget.googleDrive;
    try {
      if (backupToCloud &&
          (!ref.read(nativeGoogleAuthAvailableProvider) ||
              !ref.read(googleDriveStateProvider).isConnected)) {
        throw const BackupException(
          'Selected destination is unavailable',
          BackupErrorType.cloudAuthFailed,
        );
      }
      destination = BackupTarget.s3;
      if (backupToS3 &&
          !(await ref.read(s3BackupSnapshotProvider.future)).isConnected) {
        throw const BackupException(
          'Selected destination is unavailable',
          BackupErrorType.cloudAuthFailed,
        );
      }
      if (!mounted) return;
      destination = BackupTarget.networkShare;
      if (backupToNetworkShare &&
          !(await ref.read(
            networkShareBackupSnapshotProvider.future,
          )).isConnected) {
        throw const BackupException(
          'Selected destination is unavailable',
          BackupErrorType.cloudAuthFailed,
        );
      }
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.backupCreateFailed,
        fields: {
          ...asyncReadFailureFields(error),
          'stage': LogValue.token('destination_preflight'),
          'destination': LogValue.name(destination),
          'errorRuntimeType': LogValue.errorType(error),
          'elapsedMs': LogValue.elapsed(resolutionWatch.elapsed),
        },
        error: error,
        stackTrace: stackTrace,
      );
      if (mounted) {
        setState(() => _isCreatingBackup = false);
        AppFeedback.error(
          context,
          l10n.backupFailed(_getTargetsDescription(context, {destination})),
        );
      }
      return;
    }
    if (!mounted) return;

    AppLogger.instance.event(
      LogEvents.backupProviderApiOk,
      fields: {
        'operation': LogValue.token('manual_destination_preflight'),
        'targetCount': LogValue.count(settings.targets.length),
        'elapsedMs': LogValue.elapsed(resolutionWatch.elapsed),
      },
    );

    final hasRemoteTarget = backupToCloud || backupToS3 || backupToNetworkShare;

    if (!hasRemoteTarget && !backupToLocal) {
      setState(() => _isCreatingBackup = false);
      AppFeedback.warning(context, l10n.selectBackupTarget);
      return;
    }

    if (hasRemoteTarget && keyMaterial == null) {
      setState(() => _isCreatingBackup = false);
      AppFeedback.warning(context, l10n.remoteBackupRequiresEncryption);
      return;
    }

    if (backupToCloud) {
      final authResult = await ref
          .read(settingsBackupControllerProvider)
          .ensureGoogleDriveReady(allowUserInteraction: true);
      if (!mounted) return;
      if (!authResult.success) {
        setState(() => _isCreatingBackup = false);
        final message = authResult.cancelled
            ? l10n.connectGoogleDrive
            : l10n.googleDriveConnectionFailed;
        if (!authResult.cancelled) {
          AppLogger.instance.event(
            LogEvents.backupGoogleDriveConnectionFailed,
            fields: {
              'errorCode': LogValue.errorCode(
                AppErrorCode.backupCloudAuthenticationFailed,
              ),
            },
          );
        }
        if (authResult.cancelled) {
          AppFeedback.warning(context, message);
        } else {
          AppFeedback.error(context, message);
        }
        return;
      }
      await ref.read(googleDriveStateProvider.notifier).refresh();
    }

    final backupPathState = ref.read(backupPathProvider);
    final customPath = backupPathState.customPath;
    final cancellationToken = BackupCancellationToken();

    final result = await showAppDialog<BackupResult>(
      context: context,
      barrierDismissible: false,
      builder: (context) => BackupProgressDialog(
        title: l10n.creatingBackup,
        failureEvent: LogEvents.backupCreateFailed,
        onCancel: hasRemoteTarget ? cancellationToken.cancel : null,
        operation: (onProgress) async {
          final backupController = ref.read(settingsBackupControllerProvider);

          if (hasRemoteTarget) {
            return await backupController.createBackup(
              backupToLocal: backupToLocal,
              backupToCloud: backupToCloud,
              backupToS3: backupToS3,
              backupToNetworkShare: backupToNetworkShare,
              keyMaterial: keyMaterial,
              onProgress: onProgress,
              customPath: customPath,
              cancellationToken: cancellationToken,
            );
          }
          return await backupController.createBackup(
            backupToLocal: true,
            backupToCloud: false,
            keyMaterial: keyMaterial,
            onProgress: onProgress,
            customPath: customPath,
          );
        },
      ),
    );

    setState(() => _isCreatingBackup = false);

    if (!mounted) return;

    if (result != null && result.success) {
      int? fileSize;
      if (result.filePath != null) {
        fileSize = await ref
            .read(settingsBackupControllerProvider)
            .fileSize(result.filePath!);
      }

      final requestedTargets = <BackupTarget>{};
      if (backupToLocal) requestedTargets.add(BackupTarget.local);
      if (backupToCloud) requestedTargets.add(BackupTarget.googleDrive);
      if (backupToS3) requestedTargets.add(BackupTarget.s3);
      if (backupToNetworkShare) {
        requestedTargets.add(BackupTarget.networkShare);
      }
      final confirmedTargets = result.confirmedTargets;
      final targets = confirmedTargets.isEmpty
          ? requestedTargets
          : confirmedTargets;

      await updateLastBackupInfo(
        ref.read(localDataIdentityProvider),
        LastBackupInfo(
          lastBackupTime: result.backupContentCreatedAt ?? DateTime.now(),
          lastBackupSizeBytes: fileSize,
          lastBackupFileName:
              result.filePath?.split('/').last ??
              result.filePath?.split('\\').last,
          wasSuccessful: true,
          lastTargets: targets,
        ),
      );

      final keepCount = settings.keepBackupCount;
      try {
        await ref
            .read(settingsBackupControllerProvider)
            .cleanupOldBackups(
              local: backupToLocal,
              cloud: backupToCloud,
              keepCount: keepCount,
            );
        if (backupToS3) {
          await ref
              .read(settingsBackupControllerProvider)
              .cleanupOldRemoteBackups(
                providerType: CloudProviderType.s3,
                keepCount: keepCount,
              );
        }
        if (backupToNetworkShare) {
          await ref
              .read(settingsBackupControllerProvider)
              .cleanupOldRemoteBackups(
                providerType: CloudProviderType.networkShare,
                keepCount: keepCount,
              );
        }
      } catch (error, stackTrace) {
        AppLogger.instance.event(
          LogEvents.backupRetentionDegraded,
          fields: {
            'operation': LogValue.token('manual_cleanup'),
            'entityKind': LogValue.token('backup'),
          },
          error: error,
          stackTrace: stackTrace,
        );
      }

      ref.invalidate(lastBackupInfoProvider);
      ref.invalidate(comprehensiveBackupInfoProvider);
      ref.invalidate(localBackupsProvider);
      if (backupToCloud) {
        ref.invalidate(cloudBackupsProvider(CloudProviderType.googleDrive));
      }
      if (backupToS3) {
        ref.invalidate(cloudBackupsProvider(CloudProviderType.s3));
      }
      if (backupToNetworkShare) {
        ref.invalidate(cloudBackupsProvider(CloudProviderType.networkShare));
      }

      if (mounted) {
        if (result.skippedAttachmentIntegrity.isEmpty) {
          AppFeedback.success(context, l10n.backupComplete);
        } else {
          AppFeedback.warning(context, l10n.backupAttachmentsSkippedIntegrity);
        }
      }
    } else if (result?.errorType == BackupErrorType.cancelled) {
      AppFeedback.info(context, l10n.agentProgressCancelled);
    } else if (result != null && !result.success) {
      AppLogger.instance.event(
        LogEvents.backupCreateFailed,
        fields: {
          'stage': LogValue.token('manual_result'),
          'errorCode': LogValue.errorCode(
            (result.errorType ?? BackupErrorType.unknown).errorCode,
          ),
        },
      );
      if (result.hasUnknownUploadOutcome) {
        if (mounted) {
          AppFeedback.warning(context, l10n.unknownError);
        }
      } else {
        await updateLastBackupFailureInfo(
          ref.read(localDataIdentityProvider),
          result,
        );
        ref.invalidate(comprehensiveBackupInfoProvider);
        if (mounted) {
          AppFeedback.error(
            context,
            l10n.backupFailed(
              lastBackupFailureReason(l10n, result.errorType?.errorCode),
            ),
          );
        }
      }
    }
  }

  Future<void> _shareLastBackup(BuildContext context) async {
    final l10n = AppLocalizations.of(context)!;
    final backupController = ref.read(settingsBackupControllerProvider);
    final backups = await backupController.listLocalBackups();

    if (backups.isEmpty) {
      if (mounted) {
        AppFeedback.info(context, l10n.noBackupsYet);
      }
      return;
    }

    try {
      await backupController.shareLatestLocalBackup();
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.backupShareFailed,
        error: error,
        stackTrace: stackTrace,
      );
      if (mounted) {
        AppFeedback.error(context, l10n.failedToShare(l10n.unknownError));
      }
    }
  }

  Future<void> _saveBackupCopy(BuildContext context) async {
    final l10n = AppLocalizations.of(context)!;
    final backupController = ref.read(settingsBackupControllerProvider);
    final backups = await backupController.listLocalBackups();

    if (backups.isEmpty) {
      if (mounted) {
        AppFeedback.info(context, l10n.noBackupsYet);
      }
      return;
    }

    try {
      final result = await backupController.saveLatestLocalBackupCopy();
      if (result != null && mounted) {
        AppFeedback.success(context, l10n.backupSaved);
      }
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.backupSaveCopyFailed,
        error: error,
        stackTrace: stackTrace,
      );
      if (mounted) {
        AppFeedback.error(context, l10n.failedToSave(l10n.unknownError));
      }
    }
  }

  Future<void> _selectBackupPath(BuildContext context) async {
    final l10n = AppLocalizations.of(context)!;
    final currentPath = ref.read(backupPathProvider).effectivePath;

    final result = await NativeDialogScope.run(
      () => FilePicker.getDirectoryPath(
        dialogTitle: l10n.selectBackupFolder,
        initialDirectory: currentPath,
      ),
    );

    if (result != null && mounted) {
      await ref.read(backupPathProvider.notifier).setCustomPath(result);
      AppFeedback.success(context, l10n.backupPathChanged);
    }
  }

  Future<void> _showS3ConfigDialog(
    BuildContext context, {
    bool selectTargetAfterSave = false,
  }) async {
    final l10n = AppLocalizations.of(context)!;
    final current = ref.read(s3BackupSnapshotProvider).asData?.value.config;
    final result = await showAppDialog<S3ConfigResult>(
      context: context,
      builder: (context) => S3ConfigDialog(initial: current),
    );
    if (result == null || !mounted) return;

    final AuthResult authResult;
    try {
      authResult = await ref
          .read(settingsBackupControllerProvider)
          .saveS3Config(
            config: result.config,
            credentials: result.credentials,
            preserveExistingCredentials: result.preserveExistingCredentials,
          );
    } catch (error, stackTrace) {
      // Reconcile durable state even when persistence throws before AuthResult.
      ref.invalidate(s3BackupSnapshotProvider);
      ref.invalidate(cloudBackupsProvider(CloudProviderType.s3));
      AppLogger.instance.event(
        LogEvents.backupS3ConfigFailed,
        fields: asyncReadFailureFields(error),
        error: error,
        stackTrace: stackTrace,
      );
      if (mounted) {
        AppFeedback.error(
          context,
          l10n.remoteBackupConfigFailed(l10n.unknownError),
        );
      }
      return;
    }
    ref.invalidate(s3BackupSnapshotProvider);
    ref.invalidate(cloudBackupsProvider(CloudProviderType.s3));
    if (authResult.success && selectTargetAfterSave) {
      await ref
          .read(scheduledBackupSettingsProvider.notifier)
          .toggleTarget(BackupTarget.s3, true);
    }
    if (!authResult.success) {
      AppLogger.instance.event(
        LogEvents.backupS3ConfigFailed,
        fields: {
          'errorCode': LogValue.errorCode(
            AppErrorCode.backupFailureUnclassified,
          ),
        },
      );
    }
    if (!mounted) return;
    if (authResult.success) {
      AppFeedback.success(context, l10n.remoteBackupConfigSaved);
    } else {
      AppFeedback.error(
        context,
        l10n.remoteBackupConfigFailed(l10n.unknownError),
      );
    }
  }

  Future<void> _showNetworkShareConfigDialog(
    BuildContext context, {
    bool selectTargetAfterSave = false,
  }) async {
    final l10n = AppLocalizations.of(context)!;
    final current = ref
        .read(networkShareBackupSnapshotProvider)
        .asData
        ?.value
        .config;
    final result = await showAppDialog<NetworkShareConfigResult>(
      context: context,
      builder: (context) => NetworkShareConfigDialog(initial: current),
    );
    if (result == null || !mounted) return;

    final AuthResult authResult;
    try {
      authResult = await ref
          .read(settingsBackupControllerProvider)
          .saveNetworkShareConfig(
            config: result.config,
            credentials: result.credentials,
            preserveExistingCredentials: result.preserveExistingCredentials,
          );
    } catch (error, stackTrace) {
      // Reconcile durable state even when persistence throws before AuthResult.
      ref.invalidate(networkShareBackupSnapshotProvider);
      ref.invalidate(cloudBackupsProvider(CloudProviderType.networkShare));
      AppLogger.instance.event(
        LogEvents.backupNetworkShareConfigFailed,
        fields: asyncReadFailureFields(error),
        error: error,
        stackTrace: stackTrace,
      );
      if (mounted) {
        AppFeedback.error(
          context,
          l10n.remoteBackupConfigFailed(l10n.unknownError),
        );
      }
      return;
    }
    ref.invalidate(networkShareBackupSnapshotProvider);
    ref.invalidate(cloudBackupsProvider(CloudProviderType.networkShare));
    if (authResult.success && selectTargetAfterSave) {
      await ref
          .read(scheduledBackupSettingsProvider.notifier)
          .toggleTarget(BackupTarget.networkShare, true);
    }
    if (!authResult.success) {
      AppLogger.instance.event(
        LogEvents.backupNetworkShareConfigFailed,
        fields: {
          'errorCode': LogValue.errorCode(
            AppErrorCode.backupFailureUnclassified,
          ),
        },
      );
    }
    if (!mounted) return;
    if (authResult.success) {
      AppFeedback.success(context, l10n.remoteBackupConfigSaved);
    } else {
      AppFeedback.error(
        context,
        l10n.remoteBackupConfigFailed(l10n.unknownError),
      );
    }
  }

  Future<void> _testRemoteDestination(
    BuildContext context,
    CloudProviderType providerType,
  ) async {
    final l10n = AppLocalizations.of(context)!;
    final controller = ref.read(settingsBackupControllerProvider);
    final AuthResult result;
    switch (providerType) {
      case CloudProviderType.s3:
        final config = ref.read(s3BackupSnapshotProvider).asData?.value.config;
        if (config == null) return;
        result = await controller.testS3Config(
          config: config,
          credentials: const S3BackupCredentials(
            accessKeyId: '',
            secretAccessKey: '',
          ),
          preserveExistingCredentials: true,
        );
        ref.invalidate(s3BackupSnapshotProvider);
        break;
      case CloudProviderType.networkShare:
        final config = ref
            .read(networkShareBackupSnapshotProvider)
            .asData
            ?.value
            .config;
        if (config == null) return;
        result = await controller.testNetworkShareConfig(
          config: config,
          credentials: const NetworkShareCredentials(),
          preserveExistingCredentials: true,
        );
        ref.invalidate(networkShareBackupSnapshotProvider);
        break;
      default:
        return;
    }
    if (!result.success) {
      AppLogger.instance.event(
        providerType == CloudProviderType.s3
            ? LogEvents.backupS3ConnectionTestFailed
            : LogEvents.backupNetworkShareConnectionTestFailed,
        fields: {
          'errorCode': LogValue.errorCode(
            AppErrorCode.backupFailureUnclassified,
          ),
        },
      );
    }
    if (!mounted) return;
    if (result.success) {
      AppFeedback.success(context, l10n.connectionTestSucceeded);
    } else {
      AppFeedback.error(context, l10n.connectionTestFailed(l10n.unknownError));
    }
  }

  Future<void> _confirmDeleteRemoteDestination(
    BuildContext context,
    CloudProviderType providerType,
  ) async {
    final l10n = AppLocalizations.of(context)!;
    final controller = ref.read(settingsBackupControllerProvider);
    int? backupCount;
    try {
      backupCount = await controller.countRemoteBackups(providerType);
    } catch (_) {
      backupCount = null;
    }
    if (!mounted) return;

    final providerName = providerType == CloudProviderType.s3
        ? l10n.s3Storage
        : l10n.networkShare;
    final choice = await showAppDialog<_RemoteDestinationDeleteChoice>(
      context: context,
      builder: (context) => AlertDialog(
        scrollable: true,
        title: Text(l10n.removeBackupDestination(providerName)),
        content: Text(
          backupCount == null
              ? l10n.removeBackupDestinationMessage
              : l10n.removeBackupDestinationWithCount(backupCount),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: Text(l10n.cancel),
          ),
          TextButton(
            onPressed: () => Navigator.of(
              context,
            ).pop(_RemoteDestinationDeleteChoice.removeOnly),
            child: Text(l10n.removeDestinationOnly),
          ),
          if (backupCount != null && backupCount > 0)
            TextButton(
              onPressed: () => Navigator.of(
                context,
              ).pop(_RemoteDestinationDeleteChoice.purgeBackups),
              style: TextButton.styleFrom(
                foregroundColor: context.chroma.danger,
              ),
              child: Text(l10n.removeDestinationAndDeleteBackups),
            ),
        ],
      ),
    );
    if (choice == null || !mounted) return;

    try {
      await controller.deleteRemoteDestination(
        providerType: providerType,
        purgeBackups: choice == _RemoteDestinationDeleteChoice.purgeBackups,
      );
      final notifier = ref.read(scheduledBackupSettingsProvider.notifier);
      if (providerType == CloudProviderType.s3) {
        await notifier.removeTargetWithLocalFallback(BackupTarget.s3);
        ref.invalidate(s3BackupSnapshotProvider);
      } else {
        await notifier.removeTargetWithLocalFallback(BackupTarget.networkShare);
        ref.invalidate(networkShareBackupSnapshotProvider);
      }
      ref.invalidate(cloudBackupsProvider(providerType));
      ref.invalidate(comprehensiveBackupInfoProvider);
      if (mounted) {
        AppFeedback.success(context, l10n.backupDestinationRemoved);
      }
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.backupRemoteDestinationRemovalFailed,
        fields: {'provider': LogValue.name(providerType)},
        error: error,
        stackTrace: stackTrace,
      );
      if (mounted) {
        AppFeedback.error(context, l10n.backupDestinationRemovalFailed);
      }
    }
  }

  void _navigateToRestore(BuildContext context, RestoreSource source) {
    Navigator.of(
      context,
    ).push(platformPageRoute(builder: (_) => RestoreScreen(source: source)));
  }
}

class _BackupStatusCard extends StatelessWidget {
  final AsyncValue<LastBackupInfo> backupInfo;
  final AsyncValue<BackupStatistics> estimatedSize;
  final AppLocalizations l10n;
  final String Function(DateTime) formatDateTime;
  final String Function(Set<BackupTarget>) getTargetsDescription;
  final VoidCallback onRetry;

  const _BackupStatusCard({
    required this.backupInfo,
    required this.estimatedSize,
    required this.l10n,
    required this.formatDateTime,
    required this.getTargetsDescription,
    required this.onRetry,
  });

  @override
  Widget build(BuildContext context) {
    final estimate = estimatedSize.asData?.value;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        backupInfo.view(
          data: (info) {
            final details = <String>[
              if (info.lastBackupSizeBytes != null)
                info.lastBackupSizeFormatted,
              if (info.lastTargets.isNotEmpty)
                getTargetsDescription(info.lastTargets),
            ];
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                StateCard(
                  icon: AppIcons.backup,
                  tone: !info.hasBackup
                      ? StateCardTone.acc
                      : info.wasSuccessful
                      ? StateCardTone.ok
                      : StateCardTone.warn,
                  title: !info.hasBackup
                      ? l10n.noBackupsYet
                      : l10n.lastBackup(formatDateTime(info.lastBackupTime!)),
                  subtitle: !info.hasBackup
                      ? estimate == null
                            ? null
                            : l10n.estimatedSize(estimate.totalSizeFormatted)
                      : details.isEmpty
                      ? null
                      : details.join(' · '),
                ),
                if (info.hasBackup && !info.wasSuccessful)
                  Padding(
                    padding: const EdgeInsetsDirectional.fromSTEB(20, 8, 20, 0),
                    child: _LoggedLastBackupFailure(
                      errorCode: info.lastErrorCode,
                      message: l10n.backupFailed(
                        lastBackupFailureReason(l10n, info.lastErrorCode),
                      ),
                    ),
                  ),
              ],
            );
          },
          loading: () => Padding(
            padding: const EdgeInsets.all(AppSpacing.l),
            child: Center(
              child: CircularProgressIndicator(
                color: context.chroma.accent,
                strokeWidth: 2,
              ),
            ),
          ),
          event: LogEvents.backupStatusLoadFailed,
          onRetry: onRetry,
        ),
        estimatedSize.view(
          data: (_) => const SizedBox.shrink(),
          loading: () => const SizedBox.shrink(),
          event: LogEvents.uiSectionUnavailable,
          fields: {'section': LogValue.token('backup_estimated_size')},
          invisibleBecause:
              'supplementary_estimate_no_user_action_depends_on_it',
        ),
      ],
    );
  }
}

class _StatusRow extends StatelessWidget {
  final IconData icon;
  final String text;
  final Color? tone;

  const _StatusRow({required this.icon, required this.text, this.tone});

  @override
  Widget build(BuildContext context) {
    final color = tone ?? context.chroma.textSecondary;
    return Row(
      children: [
        Icon(icon, size: 16, color: color),
        const SizedBox(width: AppSpacing.s),
        Expanded(
          child: Text(
            text,
            style: TextStyle(
              fontFamily: AppTypography.fontFamily,
              fontSize: 13,
              color: color,
              height: 1.4,
            ),
          ),
        ),
      ],
    );
  }
}

/// Localized reason for a persisted last-backup failure code.
///
/// Unrecognized codes, and records from older builds that stored raw
/// exception text instead of a code, fall back to the generic message.
@visibleForTesting
String lastBackupFailureReason(AppLocalizations l10n, String? errorCode) =>
    switch (errorCode) {
      AppErrorCode.backupCloudAuthenticationFailed =>
        l10n.backupFailureReasonCloudAuth,
      AppErrorCode.backupCloudAuthenticationOutcomeUnknown =>
        l10n.backupFailureReasonCloudAuthUnknown,
      AppErrorCode.backupCloudUploadFailed =>
        l10n.backupFailureReasonCloudUpload,
      AppErrorCode.backupInsufficientStorage => l10n.backupFailureReasonStorage,
      AppErrorCode.backupStorageQuotaOutcomeUnknown =>
        l10n.backupFailureReasonQuotaUnknown,
      AppErrorCode.backupFileAccessDenied => l10n.backupFailureReasonFileAccess,
      AppErrorCode.backupInvalidSecurityKey => l10n.invalidSecurityKey,
      AppErrorCode.backupCorrupted => l10n.corruptedBackup,
      AppErrorCode.backupIncompatibleVersion => l10n.requiredUpdate,
      AppErrorCode.backupSizeLimitExceeded => l10n.backupFailureReasonSizeLimit,
      _ => l10n.unknownError,
    };

class _LoggedLastBackupFailure extends StatefulWidget {
  const _LoggedLastBackupFailure({
    required this.errorCode,
    required this.message,
  });

  final String? errorCode;
  final String message;

  @override
  State<_LoggedLastBackupFailure> createState() =>
      _LoggedLastBackupFailureState();
}

class _LoggedLastBackupFailureState extends State<_LoggedLastBackupFailure> {
  @override
  void initState() {
    super.initState();
    _logFailure();
  }

  @override
  void didUpdateWidget(_LoggedLastBackupFailure oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.errorCode != oldWidget.errorCode) {
      _logFailure();
    }
  }

  void _logFailure() {
    AppLogger.instance.event(
      LogEvents.backupLastBackupFailed,
      fields: {
        'errorCode': LogValue.errorCode(
          widget.errorCode ?? AppErrorCode.backupFailureUnclassified,
        ),
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    return _StatusRow(
      icon: AppIcons.warning,
      tone: context.chroma.danger,
      text: widget.message,
    );
  }
}
