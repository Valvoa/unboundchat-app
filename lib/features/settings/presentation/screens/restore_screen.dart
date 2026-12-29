// SPDX-License-Identifier: MIT
// ignore_for_file: use_build_context_synchronously

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/async/bounded.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/interaction_budgets.dart';
import '../../../../core/config/platform_ui.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/local_data/local_data_identity.dart';
import '../../../../core/widgets/interactive.dart';
import '../../../../core/widgets/section_header.dart';
import '../../../../services/backup/backup_models.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_event.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../shared/utils/app_overlays.dart';
import '../../../../shared/widgets/app_feedback.dart';
import '../../../../shared/widgets/open_rail/kit/state_card.dart';
import '../../../../shared/widgets/open_rail/kit/cta_button.dart';
import '../../../../shared/widgets/open_rail/kit/pill_chip.dart';
import '../../../subscription/presentation/widgets/subscription_widgets.dart'
    show FeatureTint;
import '../../../../shared/widgets/async_value_view.dart';
import '../../../../shared/providers/pending_backup_restore.dart';
import '../../../../shared/providers/google_auth_capabilities_provider.dart';
import '../../data/providers/settings_backup_controller.dart';
import '../providers/backup_provider.dart';
import '../widgets/backup_progress_dialog.dart';
import '../widgets/backup_restore_omission_dialog.dart';
import '../widgets/security_key_dialog.dart';
import '../widgets/settings_card.dart';
import '../widgets/settings_row.dart';
import '../widgets/settings_scaffold.dart';
import 'backup_settings_screen.dart';
import 'package:unboundchat/core/config/app_chroma.dart';

class RestoreScreen extends ConsumerStatefulWidget {
  final RestoreSource source;

  const RestoreScreen({super.key, required this.source});

  @override
  ConsumerState<RestoreScreen> createState() => _RestoreScreenState();
}

class _BackupItem {
  final bool isLocal;
  final LocalBackupInfo? localBackup;
  final CloudBackupInfo? cloudBackup;
  final CloudProviderType? providerType;

  _BackupItem.local(this.localBackup)
    : isLocal = true,
      cloudBackup = null,
      providerType = null;
  _BackupItem.cloud(this.cloudBackup)
    : isLocal = false,
      localBackup = null,
      providerType = cloudBackup!.providerType;

  String get fileName =>
      isLocal ? localBackup!.fileName : cloudBackup!.fileName;
  DateTime get createdAt =>
      isLocal ? localBackup!.createdAt : cloudBackup!.createdAt;
  String get fileSizeFormatted =>
      isLocal ? localBackup!.fileSizeFormatted : cloudBackup!.fileSizeFormatted;
  String? get deviceName => isLocal ? null : cloudBackup!.deviceName;
  String get filePath => isLocal ? localBackup!.filePath : '';
  String get cloudId => isLocal ? '' : cloudBackup!.id;

  String get uniqueId =>
      isLocal ? filePath : '${providerType?.name ?? 'cloud'}:$cloudId';

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is _BackupItem &&
          runtimeType == other.runtimeType &&
          isLocal == other.isLocal &&
          uniqueId == other.uniqueId;

  @override
  int get hashCode => isLocal.hashCode ^ uniqueId.hashCode;
}

class _RestoreScreenState extends ConsumerState<RestoreScreen> {
  _BackupItem? _selectedBackup;
  SettingsImportedBackupFile? _selectedImport;
  String? get _selectedFilePath => _selectedImport?.filePath;
  bool _isLoading = false;
  VoidCallback? _dismissPartialRestore;

  @override
  void initState() {
    super.initState();
    if (widget.source == RestoreSource.file) {
      _pickFile();
    }
  }

  void _releaseImport(SettingsImportedBackupFile? file) {
    if (file == null) return;
    runDetachedAction(
      event: LogEvents.backupRestoreCleanupDegraded,
      action: file.release,
      within: InteractionBudgets.storage,
    );
  }

  void _replaceImport(SettingsImportedBackupFile? file) {
    final previous = _selectedImport;
    setState(() => _selectedImport = file);
    _releaseImport(previous);
  }

  @override
  void dispose() {
    _dismissPartialRestore?.call();
    _releaseImport(_selectedImport);
    super.dispose();
  }

  Future<void> _pickFile() async {
    setState(() => _isLoading = true);

    try {
      // The picker is user-driven and may legitimately remain open for a while.
      final file = await Future.sync(
        () => ref.read(settingsBackupControllerProvider).pickBackupFile(),
      );

      if (file != null && mounted) {
        _replaceImport(file);
      } else if (mounted) {
        if (widget.source == RestoreSource.file) {
          Navigator.of(context).pop();
        }
      }
      if (file != null && !mounted) _releaseImport(file);
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.backupPickFileFailed,
        error: error,
        stackTrace: stackTrace,
      );
      if (mounted) {
        final l10n = AppLocalizations.of(context)!;
        AppFeedback.error(context, switch (error) {
          BackupException(type: BackupErrorType.sizeLimitExceeded) =>
            l10n.restoreFailed(l10n.backupFailureReasonSizeLimit),
          _ => l10n.error(l10n.unknownError),
        });
        if (widget.source == RestoreSource.file) {
          Navigator.of(context).pop();
        }
      }
    } finally {
      if (mounted) {
        setState(() => _isLoading = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;

    return SettingsScaffold(
      title: l10n.restoreFromBackup,
      child: _isLoading
          ? Center(
              child: CircularProgressIndicator(color: context.chroma.accent),
            )
          : widget.source == RestoreSource.all
          ? _buildUnifiedRestoreView(context)
          : widget.source == RestoreSource.googleDrive
          ? _buildCloudBackupList(context)
          : _buildFileRestoreView(context),
    );
  }

  Widget _buildUnifiedRestoreView(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final localBackups = ref.watch(localBackupsProvider);
    final nativeGoogleAvailable = ref.watch(nativeGoogleAuthAvailableProvider);
    final cloudBackups = nativeGoogleAvailable
        ? ref.watch(cloudBackupsProvider(CloudProviderType.googleDrive))
        : const AsyncData(<CloudBackupInfo>[]);
    final s3Backups = ref.watch(cloudBackupsProvider(CloudProviderType.s3));
    final networkShareBackups = ref.watch(
      cloudBackupsProvider(CloudProviderType.networkShare),
    );
    final googleDriveState = nativeGoogleAvailable
        ? ref.watch(googleDriveStateProvider)
        : const GoogleDriveState();
    final s3State = ref.watch(s3BackupSnapshotProvider);
    final networkShareState = ref.watch(networkShareBackupSnapshotProvider);

    return Column(
      children: [
        Expanded(
          child: ListView(
            padding: const EdgeInsets.only(
              top: AppSpacing.s,
              bottom: AppSpacing.l,
            ),
            children: [
              StateCard(
                icon: AppIcons.warning,
                tone: StateCardTone.warn,
                title: l10n.restoreWarning,
                margin: const EdgeInsetsDirectional.fromSTEB(16, 8, 16, 8),
              ),
              SectionHeader(label: l10n.localBackups),
              localBackups.view(
                data: (backups) {
                  if (backups.isEmpty) {
                    return _EmptyText(text: l10n.noBackupsYet);
                  }
                  return SettingsCard(
                    children: [
                      for (final backup in backups)
                        _BackupTile(
                          backup: _BackupItem.local(backup),
                          isSelected:
                              _selectedBackup == _BackupItem.local(backup),
                          onSelect: () =>
                              _onSelectBackup(_BackupItem.local(backup)),
                          onRestore: () {
                            _onSelectBackup(_BackupItem.local(backup));
                            _performRestore(context);
                          },
                          onDelete: () => _confirmDeleteBackup(
                            context,
                            _BackupItem.local(backup),
                          ),
                          formatDate: _formatDate,
                        ),
                    ],
                  );
                },
                loading: _LoadingIndicator.new,
                event: LogEvents.backupLocalListLoadFailed,
                onRetry: () => ref.invalidate(localBackupsProvider),
              ),
              if (PlatformUI.isMobile) ...[
                SectionHeader(label: l10n.googleDrive),
                if (!nativeGoogleAvailable)
                  _EmptyText(text: l10n.googleConnectorAuthUnavailable)
                else if (!googleDriveState.isConnected)
                  _EmptyText(text: l10n.connectGoogleDrive)
                else
                  cloudBackups.view(
                    data: (backups) {
                      if (backups.isEmpty) {
                        return _EmptyText(text: l10n.noBackupsYet);
                      }
                      return SettingsCard(
                        children: [
                          for (final backup in backups)
                            _BackupTile(
                              backup: _BackupItem.cloud(backup),
                              isSelected:
                                  _selectedBackup == _BackupItem.cloud(backup),
                              onSelect: () =>
                                  _onSelectBackup(_BackupItem.cloud(backup)),
                              onRestore: () {
                                _onSelectBackup(_BackupItem.cloud(backup));
                                _performRestore(context);
                              },
                              onDelete: () => _confirmDeleteBackup(
                                context,
                                _BackupItem.cloud(backup),
                              ),
                              formatDate: _formatDate,
                            ),
                        ],
                      );
                    },
                    loading: _LoadingIndicator.new,
                    event: LogEvents.backupGoogleDriveListLoadFailed,
                    onRetry: () => ref.invalidate(
                      cloudBackupsProvider(CloudProviderType.googleDrive),
                    ),
                  ),
              ],
              SectionHeader(label: l10n.s3Storage),
              if (s3State.asData?.value.isConnected != true)
                _EmptyText(text: l10n.configureS3Storage)
              else
                _buildRemoteBackupSection(
                  s3Backups,
                  providerType: CloudProviderType.s3,
                  event: LogEvents.backupS3ListLoadFailed,
                ),
              SectionHeader(label: l10n.networkShare),
              if (networkShareState.asData?.value.isConnected != true)
                _EmptyText(text: l10n.configureNetworkShare)
              else
                _buildRemoteBackupSection(
                  networkShareBackups,
                  providerType: CloudProviderType.networkShare,
                  event: LogEvents.backupNetworkShareListLoadFailed,
                ),
              SectionHeader(label: l10n.restoreImportSection),
              SettingsCard(
                children: [
                  SettingsRow(
                    icon: AppIcons.fileUpload,
                    title: l10n.restoreFromFile,
                    subtitle: l10n.importBackupFile,
                    onTap: _pickFile,
                  ),
                ],
              ),
              if (_selectedFilePath != null) ...[
                SectionHeader(label: l10n.selectedFile),
                SettingsCard(
                  children: [
                    SettingsRow(
                      icon: AppIcons.radioButtonChecked,
                      iconColor: context.chroma.accent,
                      title: _selectedFilePath!
                          .split('/')
                          .last
                          .split('\\')
                          .last,
                      subtitle: l10n.importedFile,
                      showChevron: false,
                      trailing: Interactive(
                        style: InteractiveStyle.icon,
                        onTap: () => _replaceImport(null),
                        semanticLabel: l10n.clear,
                        child: const Icon(AppIcons.close, size: 16),
                      ),
                    ),
                  ],
                ),
              ],
              const SizedBox(height: AppSpacing.xxl),
            ],
          ),
        ),
        if (_selectedFilePath != null) _fileRestoreAction(context),
      ],
    );
  }

  Widget _buildRemoteBackupSection(
    AsyncValue<List<CloudBackupInfo>> backups, {
    required CloudProviderType providerType,
    required LogEvent event,
  }) {
    final l10n = AppLocalizations.of(context)!;
    return backups.view(
      data: (backupList) {
        if (backupList.isEmpty) {
          return _EmptyText(text: l10n.noBackupsYet);
        }
        return SettingsCard(
          children: [
            for (final backup in backupList)
              _BackupTile(
                backup: _BackupItem.cloud(backup),
                isSelected: _selectedBackup == _BackupItem.cloud(backup),
                onSelect: () => _onSelectBackup(_BackupItem.cloud(backup)),
                onRestore: () {
                  _onSelectBackup(_BackupItem.cloud(backup));
                  _performRestore(context);
                },
                onDelete: () =>
                    _confirmDeleteBackup(context, _BackupItem.cloud(backup)),
                formatDate: _formatDate,
              ),
          ],
        );
      },
      loading: _LoadingIndicator.new,
      event: event,
      onRetry: () => ref.invalidate(cloudBackupsProvider(providerType)),
    );
  }

  void _onSelectBackup(_BackupItem item) {
    _replaceImport(null);
    setState(() => _selectedBackup = item);
  }

  Widget _buildCloudBackupList(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    if (!ref.watch(nativeGoogleAuthAvailableProvider)) {
      return _EmptyText(text: l10n.googleConnectorAuthUnavailable);
    }
    final backups = ref.watch(
      cloudBackupsProvider(CloudProviderType.googleDrive),
    );

    return backups.view(
      data: (backupList) {
        if (backupList.isEmpty) {
          return Center(
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Container(
                  width: 64,
                  height: 64,
                  decoration: BoxDecoration(
                    color: context.chroma.surface,
                    borderRadius: BorderRadius.circular(18),
                    border: Border.all(
                      color: context.chroma.borderSubtle,
                      width: 1,
                    ),
                  ),
                  alignment: Alignment.center,
                  child: Icon(
                    AppIcons.cloudOff,
                    size: 28,
                    color: context.chroma.textTertiary,
                  ),
                ),
                const SizedBox(height: AppSpacing.l),
                Text(
                  l10n.noBackupsYet,
                  style: TextStyle(
                    fontFamily: AppTypography.fontFamily,
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                    color: context.chroma.textPrimary,
                  ),
                ),
              ],
            ),
          );
        }

        return Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(
                AppSpacing.l,
                AppSpacing.l,
                AppSpacing.l,
                AppSpacing.s,
              ),
              child: Text(
                l10n.selectBackupToRestore,
                style: TextStyle(
                  fontFamily: AppTypography.fontFamily,
                  fontSize: 14,
                  fontWeight: FontWeight.w600,
                  color: context.chroma.textPrimary,
                ),
              ),
            ),
            Expanded(
              child: ListView(
                padding: const EdgeInsets.only(bottom: AppSpacing.l),
                children: [
                  SettingsCard(
                    children: [
                      for (final backup in backupList)
                        _BackupTile(
                          backup: _BackupItem.cloud(backup),
                          isSelected:
                              _selectedBackup == _BackupItem.cloud(backup),
                          onSelect: () =>
                              _onSelectBackup(_BackupItem.cloud(backup)),
                          onRestore: () {
                            _onSelectBackup(_BackupItem.cloud(backup));
                            _performRestore(context);
                          },
                          onDelete: () => _confirmDeleteBackup(
                            context,
                            _BackupItem.cloud(backup),
                          ),
                          formatDate: _formatDate,
                        ),
                    ],
                  ),
                ],
              ),
            ),
          ],
        );
      },
      loading: () => Center(
        child: CircularProgressIndicator(color: context.chroma.accent),
      ),
      event: LogEvents.backupGoogleDriveListLoadFailed,
      style: AsyncErrorStyle.panel,
      onRetry: () =>
          ref.invalidate(cloudBackupsProvider(CloudProviderType.googleDrive)),
    );
  }

  Widget _buildFileRestoreView(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;

    if (_selectedFilePath == null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(AppSpacing.xl),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 64,
                height: 64,
                decoration: BoxDecoration(
                  color: context.chroma.surface,
                  borderRadius: BorderRadius.circular(18),
                  border: Border.all(
                    color: context.chroma.borderSubtle,
                    width: 1,
                  ),
                ),
                alignment: Alignment.center,
                child: Icon(
                  AppIcons.fileUpload,
                  size: 28,
                  color: context.chroma.textTertiary,
                ),
              ),
              const SizedBox(height: AppSpacing.l),
              Text(
                l10n.selectBackupToRestore,
                style: TextStyle(
                  fontFamily: AppTypography.fontFamily,
                  fontSize: 15,
                  fontWeight: FontWeight.w600,
                  color: context.chroma.textPrimary,
                ),
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: AppSpacing.xl),
              Interactive(
                style: InteractiveStyle.newChat,
                onTap: _pickFile,
                semanticLabel: l10n.selectFile,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(AppIcons.folderOpen, size: 16),
                    const SizedBox(width: AppSpacing.s),
                    Text(
                      l10n.selectFile,
                      style: const TextStyle(
                        fontFamily: AppTypography.fontFamily,
                        fontSize: 13.5,
                        fontWeight: FontWeight.w500,
                        letterSpacing: -0.135,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      );
    }

    return Column(
      children: [
        Expanded(
          child: Center(
            child: Padding(
              padding: const EdgeInsets.all(AppSpacing.xl),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    width: 64,
                    height: 64,
                    decoration: BoxDecoration(
                      color: context.chroma.accentContainer,
                      borderRadius: BorderRadius.circular(18),
                      border: Border.all(
                        color: context.chroma.accentBorder,
                        width: 1,
                      ),
                    ),
                    alignment: Alignment.center,
                    child: Icon(
                      AppIcons.description,
                      size: 28,
                      color: context.chroma.accent,
                    ),
                  ),
                  const SizedBox(height: AppSpacing.l),
                  Text(
                    _selectedFilePath!.split('/').last.split('\\').last,
                    style: TextStyle(
                      fontFamily: AppTypography.fontFamily,
                      fontSize: 16,
                      fontWeight: FontWeight.w600,
                      color: context.chroma.textPrimary,
                      height: 1.3,
                    ),
                    textAlign: TextAlign.center,
                  ),
                  const SizedBox(height: AppSpacing.s),
                  Text(
                    l10n.restoreWarning,
                    style: TextStyle(
                      fontFamily: AppTypography.fontFamily,
                      fontSize: 13,
                      color: context.chroma.danger,
                      height: 1.4,
                    ),
                    textAlign: TextAlign.center,
                  ),
                ],
              ),
            ),
          ),
        ),
        _fileRestoreAction(context),
      ],
    );
  }

  Widget _fileRestoreAction(BuildContext context) => SafeArea(
    child: Padding(
      padding: const EdgeInsets.all(AppSpacing.l),
      child: CtaButton(
        label: AppLocalizations.of(context)!.restore,
        icon: AppIcons.restore,
        onPressed: () => _performRestore(context),
      ),
    ),
  );

  Future<void> _confirmDeleteBackup(
    BuildContext context,
    _BackupItem backup,
  ) async {
    final l10n = AppLocalizations.of(context)!;
    final confirmed = await showAppDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(l10n.deleteBackup),
        content: Text(l10n.deleteBackupConfirm),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: Text(l10n.cancel),
          ),
          TextButton(
            onPressed: () => Navigator.of(context).pop(true),
            style: TextButton.styleFrom(foregroundColor: context.chroma.danger),
            child: Text(l10n.delete),
          ),
        ],
      ),
    );

    if (confirmed != true || !mounted) return;

    try {
      final backupController = ref.read(settingsBackupControllerProvider);
      if (backup.isLocal) {
        await bounded(
          Future.sync(
            () => backupController.deleteLocalBackup(backup.filePath),
          ),
          within: InteractionBudgets.storage,
          onTimeout: LogEvents.backupDeleteFailed,
        );
        ref.invalidate(localBackupsProvider);
      } else {
        final providerType =
            backup.providerType ?? CloudProviderType.googleDrive;
        await bounded(
          Future.sync(
            () => backupController.deleteRemoteBackup(
              providerType: providerType,
              fileId: backup.cloudId,
            ),
          ),
          within: InteractionBudgets.network,
          onTimeout: LogEvents.backupDeleteFailed,
        );
        ref.invalidate(cloudBackupsProvider(providerType));
      }
      if (_selectedBackup == backup) {
        setState(() => _selectedBackup = null);
      }
      if (mounted) {
        AppFeedback.success(context, l10n.backupDeleted);
      }
    } on Object {
      if (mounted) {
        AppFeedback.error(context, l10n.failedToDeleteBackup);
      }
    }
  }

  Future<void> _performRestore(BuildContext context) async {
    if (ref.read(pendingBackupRestoreProvider) != null) return;
    final identity = ref.read(localDataIdentityProvider);
    final imported = _selectedImport;
    final selectedBackup = _selectedBackup;
    final l10n = AppLocalizations.of(context)!;
    final backupController = ref.read(settingsBackupControllerProvider);

    final bool isFromCloud;
    final String? fileId;
    final String? filePath;
    final CloudProviderType? providerType;

    if (_selectedFilePath != null) {
      isFromCloud = false;
      fileId = null;
      filePath = _selectedFilePath;
      providerType = null;
    } else if (_selectedBackup != null) {
      if (_selectedBackup!.isLocal) {
        isFromCloud = false;
        fileId = null;
        filePath = _selectedBackup!.filePath;
        providerType = null;
      } else {
        isFromCloud = true;
        fileId = _selectedBackup!.cloudId;
        filePath = null;
        providerType = _selectedBackup!.providerType;
      }
    } else {
      return;
    }

    final isEncrypted = filePath == null
        ? true
        : await boundedOr(
            imported == null
                ? backupController.isBackupFileEncrypted(filePath)
                : imported.withLease(
                    () => backupController.isBackupFileEncrypted(filePath!),
                  ),
            fallback: true,
            within: InteractionBudgets.storage,
            onFailure: LogEvents.backupEncryptionProbeDegraded,
          );

    bool stillSelected() =>
        mounted &&
        identical(imported, _selectedImport) &&
        selectedBackup == _selectedBackup &&
        ref.read(localDataIdentityProvider) == identity &&
        ref.read(pendingBackupRestoreProvider) == null;

    if (!stillSelected()) return;
    String? securityKey;
    if (isEncrypted) {
      securityKey = await showAppDialog<String>(
        context: context,
        barrierDismissible: false,
        builder: (context) =>
            SecurityKeyDialog(title: l10n.enterSecurityKey, confirmMode: false),
      );
      if (securityKey == null || !mounted) return;
    }

    if (!stillSelected()) return;

    await _presentRestore(
      context,
      identity: identity,
      restore: (confirmPartialRestore, cancellationToken, onProgress) {
        Future<RestoreResult> dispatch() async {
          if (isFromCloud && fileId != null) {
            return backupController.restoreFromCloud(
              fileId: fileId,
              providerType: providerType ?? CloudProviderType.googleDrive,
              securityKey: securityKey,
              onProgress: onProgress,
              cancellationToken: cancellationToken,
              confirmPartialRestore: confirmPartialRestore,
            );
          }
          if (filePath != null) {
            return backupController.restoreFromFile(
              filePath: filePath,
              securityKey: securityKey,
              onProgress: onProgress,
              cancellationToken: cancellationToken,
              confirmPartialRestore: confirmPartialRestore,
            );
          }
          return RestoreResult.failure(
            'No backup selected',
            BackupErrorType.unknown,
          );
        }

        // The operation owns its lease independently of the Navigator.
        return imported == null ? dispatch() : imported.withLease(dispatch);
      },
    );
  }

  Future<void> _presentRestore(
    BuildContext context, {
    required LocalDataIdentity identity,
    required Future<RestoreResult> Function(
      RestorePartialConfirmation confirmPartialRestore,
      RestoreCancellationToken cancellationToken,
      BackupProgressCallback onProgress,
    )
    restore,
  }) async {
    final l10n = AppLocalizations.of(context)!;
    final completion = ref.read(pendingBackupRestoreProvider.notifier);
    final cancellationToken = RestoreCancellationToken();
    final progressReady = Completer<BuildContext?>();
    Route<dynamic>? omissionRoute;
    Future<bool?>? omissionDecision;

    void dismissPartialRestore() {
      if (!progressReady.isCompleted) progressReady.complete(null);
      cancellationToken.cancel();
      final route = omissionRoute;
      if (route == null) return;
      // The account or screen can retire during the Navigator's own build.
      scheduleMicrotask(() {
        if (route.isActive) route.navigator?.removeRoute(route);
      });
    }

    void retireConsentPresentation() {
      if (!progressReady.isCompleted) progressReady.complete(null);
      if (omissionRoute != null) dismissPartialRestore();
    }

    Future<bool?> confirmPartialRestore(RestorePartialPreview preview) async {
      final progressContext = await progressReady.future;
      if (!mounted ||
          progressContext == null ||
          !progressContext.mounted ||
          ModalRoute.of(progressContext)?.isCurrent != true ||
          cancellationToken.isCancellationRequested ||
          ref.read(localDataPartitionAccessProvider) !=
              LocalDataPartitionAccess.ready ||
          ref.read(localDataIdentityProvider) != identity ||
          omissionDecision != null) {
        return null;
      }

      try {
        final decision = Completer<bool?>();
        void resolve(bool? approved) {
          if (!decision.isCompleted) decision.complete(approved);
        }

        final presented = showAppDialog<bool>(
          context: progressContext,
          barrierDismissible: false,
          onRouteCreated: (route) => omissionRoute = route,
          onRouteRetired: (_) {
            // A disposed Navigator can retire a dialog without a pop result.
            // A regular pop completes the answer before the retirement fallback.
            scheduleMicrotask(() => resolve(null));
          },
          builder: (_) => BackupRestoreOmissionDialog(preview: preview),
        );
        unawaited(presented.then(resolve));
        omissionDecision = decision.future;
        final approved = await decision.future;
        return mounted &&
                !cancellationToken.isCancellationRequested &&
                ref.read(localDataIdentityProvider) == identity
            ? approved
            : null;
      } finally {
        omissionRoute = null;
      }
    }

    final identitySubscription = ref.listenManual(localDataIdentityProvider, (
      _,
      current,
    ) {
      if (current != identity) dismissPartialRestore();
    });

    _dismissPartialRestore = retireConsentPresentation;
    BackupProgressCallback? reportProgress;
    // Start from the user's action so the progress widget only observes work.
    final operation = completion.run(
      () => restore(
        confirmPartialRestore,
        cancellationToken,
        (progress) => reportProgress?.call(progress),
      ),
    );
    final pending = ref.read(pendingBackupRestoreProvider)!;
    try {
      final navigator = Navigator.of(context, rootNavigator: true);
      final progressRoute = DialogRoute<RestoreResult>(
        context: context,
        themes: InheritedTheme.capture(from: context, to: navigator.context),
        barrierColor:
            DialogTheme.of(context).barrierColor ??
            Theme.of(context).dialogTheme.barrierColor ??
            Colors.black54,
        barrierDismissible: false,
        traversalEdgeBehavior: TraversalEdgeBehavior.closedLoop,
        builder: (context) => BackupProgressDialog<RestoreResult>(
          title: l10n.restoringBackup,
          failureEvent: LogEvents.backupRestoreFailed,
          onCancel: dismissPartialRestore,
          operation: (onProgress) async {
            reportProgress = onProgress;
            if (!progressReady.isCompleted) progressReady.complete(context);
            final result = await operation;
            // The progress dialog pops the top route when it settles.
            // Retire the decision first if the core settles independently.
            if (omissionRoute != null) dismissPartialRestore();
            await omissionDecision;
            if (context.mounted) {
              final route = ModalRoute.of(context);
              if (route != null && !route.isCurrent) {
                if (route.isActive) route.navigator?.removeRoute(route, result);
                await route.completed;
              }
            }
            return result;
          },
        ),
      );
      unawaited(navigator.push(progressRoute));
      // Navigator teardown disposes the route even if its builder never ran.
      await progressRoute.completed;
    } finally {
      retireConsentPresentation();
      if (identical(_dismissPartialRestore, retireConsentPresentation)) {
        _dismissPartialRestore = null;
      }
      identitySubscription.close();
      completion.presentationClosed(pending);
    }
    // Database replacement may have disposed this route. The process-local
    // completion owner resumes the result from the rebuilt home shell.
  }

  String _formatDate(DateTime date) {
    return '${date.year}-${date.month.toString().padLeft(2, '0')}-${date.day.toString().padLeft(2, '0')} '
        '${date.hour.toString().padLeft(2, '0')}:${date.minute.toString().padLeft(2, '0')}';
  }
}

class _BackupTile extends StatelessWidget {
  final _BackupItem backup;
  final bool isSelected;
  final VoidCallback onSelect;
  final VoidCallback onRestore;
  final VoidCallback onDelete;
  final String Function(DateTime) formatDate;

  const _BackupTile({
    required this.backup,
    required this.isSelected,
    required this.onSelect,
    required this.onRestore,
    required this.onDelete,
    required this.formatDate,
  });

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return Interactive(
      style: InteractiveStyle.settingsRow,
      onTap: onSelect,
      semanticLabel: backup.fileName,
      builder: (context, state, _) => Row(
        children: [
          SettingsIconTile(
            icon: backup.isLocal ? AppIcons.phoneAndroid : AppIcons.cloud,
            tint: FeatureTint.neutral,
            hovered: state.hovered,
          ),
          const SizedBox(width: AppSpacing.m),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  formatDate(backup.createdAt),
                  style: AppTypography.settingsTitle.copyWith(
                    color: context.chroma.textPrimary,
                  ),
                ),
                Text(
                  backup.fileName,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: AppTypography.supporting.copyWith(
                    color: context.chroma.textTertiary,
                  ),
                ),
                Text(
                  [backup.fileSizeFormatted, ?backup.deviceName].join(' · '),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: AppTypography.metaMono.copyWith(
                    color: context.chroma.textDisabled,
                  ),
                ),
              ],
            ),
          ),
          Semantics(
            container: true,
            button: true,
            label: l10n.delete,
            child: ExcludeSemantics(
              child: IconButton(
                onPressed: onDelete,
                tooltip: l10n.delete,
                icon: Icon(
                  AppIcons.deleteOutline,
                  size: 16,
                  color: context.chroma.danger,
                ),
              ),
            ),
          ),
          PillChip(
            label: l10n.restore,
            icon: AppIcons.restore,
            on: isSelected,
            onTap: onRestore,
          ),
        ],
      ),
    );
  }
}

class _LoadingIndicator extends StatelessWidget {
  const _LoadingIndicator();

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.all(AppSpacing.l),
      child: Center(
        child: CircularProgressIndicator(
          color: context.chroma.accent,
          strokeWidth: 2,
        ),
      ),
    );
  }
}

class _EmptyText extends StatelessWidget {
  final String text;
  const _EmptyText({required this.text});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.l,
        vertical: AppSpacing.s,
      ),
      child: Text(
        text,
        style: TextStyle(
          fontFamily: AppTypography.fontFamily,
          fontSize: 13,
          color: context.chroma.textTertiary,
        ),
      ),
    );
  }
}
