// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_icons.dart';
import '../../../../core/local_data/local_data_identity.dart';
import '../../../../core/navigation/update_flow_admission.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../services/subscription/subscription_providers.dart'
    show syncAccessProvider;
import '../../../../services/sync/sync_providers.dart'
    show isAnonymousSyncAccountProvider;
import '../../data/providers/settings_service_providers.dart';
import '../screens/sync_settings_screen.dart'
    show enableConfirmedGuestSync, guestSyncWouldEnableAccount;
import '../../../../shared/providers/connectivity_provider.dart';
import '../../../../shared/providers/pending_identity_action.dart';
import '../../../../shared/utils/app_overlays.dart';
import '../../../../shared/widgets/app_feedback.dart';
import '../../../../shared/widgets/staged_progress_list.dart';
import 'sync_unlock_prompt_host.dart';

final legacyGuestWorkspaceLogExporterProvider =
    Provider<Future<void> Function()>((ref) => AppLogger.instance.exportLogs);

// A 12-word account can gain sync access after the local import finishes.
final _offerAutomaticImportSyncProvider = Provider.autoDispose<bool>(
  (ref) =>
      ref.watch(isAnonymousSyncAccountProvider) &&
      ref.watch(syncAccessProvider),
);

/// Hosts the post-sign-in Guest-workspace offer and the independent sync gate.
///
/// Imported data is never uploaded by the import action. The second prompt is
/// driven by the persisted sync-confirmation gate, so it survives a restart or
/// the database-provider rebuild performed by the import.
class LegacyGuestWorkspaceOffer extends ConsumerStatefulWidget {
  const LegacyGuestWorkspaceOffer({
    super.key,
    required this.child,
    this.onUnlockPromptClosed,
  });

  final Widget child;
  final VoidCallback? onUnlockPromptClosed;

  @override
  ConsumerState<LegacyGuestWorkspaceOffer> createState() =>
      _LegacyGuestWorkspaceOfferState();
}

class _LegacyGuestWorkspaceOfferState
    extends ConsumerState<LegacyGuestWorkspaceOffer> {
  bool _dialogOpen = false;
  bool _automaticImportRunning = false;
  String? _automaticImportAttemptedNamespace;
  String? _automaticImportFailedNamespace;
  String? _ownedMirrorResumeAttemptedNamespace;
  String? _deferredSyncNamespace;
  String? _failedSyncNamespace;
  int _reconnects = 0;
  String? _deferredImportNamespace;
  String? _deferredBackupConflictNamespace;
  int _automaticImportProgressPhase = 0;
  double _automaticImportProgressFraction = 0;
  bool _unlockPromptAllowed = false;
  bool _ownedMirrorPending = false;
  String? _settledNamespace;
  String? _keptSeparateNamespace;

  AsyncValue<LegacyGuestWorkspaceDetection>? _watchGuestWorkspace(
    LocalDataIdentity identity,
    LocalDataSyncConfirmationState syncConfirmation,
  ) {
    if (ref.watch(localDataPartitionAccessProvider) !=
        LocalDataPartitionAccess.ready) {
      return null;
    }
    final completedChoice = ref.watch(
      legacyGuestWorkspaceCompletedChoiceProvider(identity),
    );
    final detection = completedChoice == null
        ? _orKeptSeparate(ref.watch(legacyGuestWorkspaceDetectionProvider))
        : AsyncData(LegacyGuestWorkspaceDetection.completed(completedChoice));
    if (syncConfirmation.identity == identity && !syncConfirmation.isRequired) {
      _deferredSyncNamespace = null;
      _failedSyncNamespace = null;
    } else if (syncConfirmation.identity == identity) {
      ref.listen(isOnlineProvider, (wasOnline, online) {
        if (wasOnline != false || !online) return;
        _reconnects++;
        if (_matchesNamespace(_failedSyncNamespace, identity)) {
          setState(() => _failedSyncNamespace = null);
        }
      });
      if (detection.asData?.value.choice ==
          LegacyGuestWorkspaceChoice.automaticImportCompleted) {
        ref.watch(_offerAutomaticImportSyncProvider);
      }
    }
    _scheduleNextAction();
    return detection;
  }

  @override
  Widget build(BuildContext context) {
    final identity = ref.watch(localDataIdentityProvider);
    if (!identity.isAuthenticated) return widget.child;

    final syncConfirmation = ref.watch(localDataSyncConfirmationProvider);
    final detection = _watchGuestWorkspace(identity, syncConfirmation);
    GuestChoiceScope.report(context, _guestChoiceOutcome(identity, detection));

    final resolved = detection?.hasValue == true
        ? detection!.requireValue
        : null;
    final waitingForAutomaticImport =
        resolved?.automaticImportEligible == true &&
        !_matchesNamespace(_automaticImportAttemptedNamespace, identity);
    final l10n = AppLocalizations.of(context);
    if (_automaticImportRunning) {
      return LegacyGuestImportProgressOverlay(
        phase: _automaticImportProgressPhase,
        value: _automaticImportProgressFraction,
      );
    }
    if (detection?.isLoading == true || waitingForAutomaticImport) {
      return Material(
        color: Theme.of(context).scaffoldBackgroundColor,
        child: SafeArea(
          child: MediaQuery.withClampedTextScaling(
            maxScaleFactor: 1.5,
            child: Semantics(
              label: l10n?.legacyGuestWorkspaceUpdatingData,
              liveRegion: true,
              child: Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const CircularProgressIndicator(),
                    const SizedBox(height: 20),
                    Text(
                      l10n?.legacyGuestWorkspaceUpdatingData ??
                          'Updating data...',
                      style: Theme.of(context).textTheme.bodyLarge,
                      textAlign: TextAlign.center,
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
    }

    final currentSessionImportFailed = _matchesNamespace(
      _automaticImportFailedNamespace,
      identity,
    );
    final olderVersionImportFailed =
        !currentSessionImportFailed &&
        resolved?.automaticImportAttemptsExhaustedOnOlderOrUnknownVersion ==
            true;
    if (currentSessionImportFailed || _importExhausted(resolved)) {
      final message = olderVersionImportFailed
          ? l10n?.legacyGuestWorkspaceEarlierVersionFailed ??
                'A previous update attempt did not finish on an earlier '
                    'version of the app. The app has been updated since — '
                    'you can try again.'
          : l10n?.legacyGuestWorkspaceImportFailed ??
                'Application data could not be updated. '
                    'Your original data is unchanged.';
      return Material(
        color: Theme.of(context).scaffoldBackgroundColor,
        child: SafeArea(
          child: MediaQuery.withClampedTextScaling(
            maxScaleFactor: 1.5,
            child: Center(
              child: SingleChildScrollView(
                padding: const EdgeInsets.all(24),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 480),
                  child: Card(
                    child: Padding(
                      padding: const EdgeInsets.all(24),
                      child: Semantics(
                        label: message,
                        liveRegion: true,
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              olderVersionImportFailed
                                  ? AppIcons.infoOutline
                                  : AppIcons.errorOutline,
                              size: 40,
                              color: olderVersionImportFailed
                                  ? Theme.of(context).colorScheme.primary
                                  : Theme.of(context).colorScheme.error,
                            ),
                            const SizedBox(height: 20),
                            Text(
                              message,
                              style: Theme.of(context).textTheme.bodyLarge,
                              textAlign: TextAlign.center,
                            ),
                            const SizedBox(height: 24),
                            Wrap(
                              alignment: WrapAlignment.center,
                              spacing: 12,
                              runSpacing: 12,
                              children: [
                                TextButton.icon(
                                  key: const ValueKey(
                                    'legacy-guest-import-keep-separate',
                                  ),
                                  onPressed: _keepGuestWorkspaceSeparate,
                                  icon: const Icon(AppIcons.storage),
                                  label: Text(
                                    l10n?.legacyGuestWorkspaceKeepSeparate ??
                                        'Keep separate',
                                  ),
                                ),
                                FilledButton.icon(
                                  key: const ValueKey(
                                    'legacy-guest-import-retry',
                                  ),
                                  onPressed: _retryAutomaticImport,
                                  icon: const Icon(AppIcons.refresh),
                                  label: Text(l10n?.retry ?? 'Retry'),
                                ),
                                OutlinedButton.icon(
                                  key: const ValueKey(
                                    'legacy-guest-import-export-logs',
                                  ),
                                  onPressed: _exportRecoveryLogs,
                                  icon: const Icon(AppIcons.share),
                                  label: Text(
                                    l10n?.exportLogs ?? 'Export Logs',
                                  ),
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    }

    // A waiting recovery installs the key itself; do not ask for it first.
    final recoveryWaiting = ref.watch(
      pendingIdentityActionProvider.select(
        (action) => action?.waitsForGuestChoice(identity) ?? false,
      ),
    );
    return SyncUnlockPromptHost(
      enabled:
          _unlockPromptAllowed &&
          !recoveryWaiting &&
          !_dialogOpen &&
          !(syncConfirmation.identity == identity &&
              syncConfirmation.isRequired),
      onPromptClosed: widget.onUnlockPromptClosed,
      child: widget.child,
    );
  }

  /// Null while anything about the Guest workspace is still undecided. A
  /// declined mirror is decided, although it keeps sync blocked.
  GuestChoiceOutcome? _guestChoiceOutcome(
    LocalDataIdentity identity,
    AsyncValue<LegacyGuestWorkspaceDetection>? detection,
  ) {
    if (detection == null ||
        detection.isLoading ||
        _dialogOpen ||
        _ownedMirrorPending ||
        _automaticImportRunning ||
        _matchesNamespace(_automaticImportFailedNamespace, identity)) {
      return null;
    }
    if (detection.hasError) return (identity: identity, failed: true);
    final settled =
        _unlockPromptAllowed &&
        _matchesNamespace(_settledNamespace, identity) &&
        !detection.requireValue.automaticImportEligible &&
        !_importExhausted(detection.requireValue);
    return settled ? (identity: identity, failed: false) : null;
  }

  /// A saved "Keep separate" stands in for a [read] that ended in an error.
  /// The next successful read decides again.
  AsyncValue<LegacyGuestWorkspaceDetection> _orKeptSeparate(
    AsyncValue<LegacyGuestWorkspaceDetection> read,
  ) {
    final identity = ref.read(localDataIdentityProvider);
    if (read.isLoading ||
        !_matchesNamespace(_keptSeparateNamespace, identity)) {
      return read;
    }
    if (!read.hasError) {
      _keptSeparateNamespace = null;
      return read;
    }
    return const AsyncData(
      LegacyGuestWorkspaceDetection(
        hasLegacyData: true,
        rowCount: 0,
        targetIsEmpty: false,
        choice: LegacyGuestWorkspaceChoice.keepGuestOnly,
      ),
    );
  }

  /// Spent attempts no longer matter once Guest stays separate.
  bool _importExhausted(LegacyGuestWorkspaceDetection? detection) =>
      detection?.automaticImportAttemptsExhausted == true &&
      detection?.choice != LegacyGuestWorkspaceChoice.keepGuestOnly;

  void _scheduleNextAction() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        unawaited(
          _showNextPrompt().catchError((Object error, StackTrace stackTrace) {
            AppLogger.instance.event(
              LogEvents.settingsLegacyGuestWorkspacePromptDegraded,
              error: error,
              stackTrace: stackTrace,
            );
          }),
        );
      }
    });
  }

  Future<void> _showNextPrompt() async {
    if (_dialogOpen || _automaticImportRunning || _ownedMirrorPending) return;
    final identity = ref.read(localDataIdentityProvider);
    if (!identity.isAuthenticated ||
        ref.read(localDataPartitionAccessProvider) !=
            LocalDataPartitionAccess.ready) {
      return;
    }
    if (_matchesNamespace(_automaticImportFailedNamespace, identity)) return;
    final completedChoice = ref.read(
      legacyGuestWorkspaceCompletedChoiceProvider(identity),
    );
    final LegacyGuestWorkspaceDetection? detection;
    if (completedChoice != null) {
      detection = LegacyGuestWorkspaceDetection.completed(completedChoice);
    } else {
      final detectionValue = _orKeptSeparate(
        ref.read(legacyGuestWorkspaceDetectionProvider),
      );
      detection = detectionValue.hasValue ? detectionValue.requireValue : null;
    }
    if (detection == null) return;
    if (_importExhausted(detection)) return;
    if (detection.automaticImportEligible &&
        !_matchesNamespace(_automaticImportAttemptedNamespace, identity)) {
      await _runAutomaticImport(identity);
      return;
    }
    if (detection.automaticImportEligible &&
        _matchesNamespace(_automaticImportAttemptedNamespace, identity)) {
      return;
    }

    final automaticCompletion =
        detection.choice == LegacyGuestWorkspaceChoice.automaticImportCompleted;
    final syncConfirmation = ref.read(localDataSyncConfirmationProvider);
    final completedImport =
        detection.choice == LegacyGuestWorkspaceChoice.importCompleted ||
        automaticCompletion;
    if (completedImport &&
        syncConfirmation.identity == identity &&
        syncConfirmation.isRequired &&
        !_matchesNamespace(_ownedMirrorResumeAttemptedNamespace, identity)) {
      _ownedMirrorResumeAttemptedNamespace = identity.namespace;
      _ownedMirrorPending = true;
      try {
        final resumed = await ref
            .read(legacyGuestWorkspaceOwnedMirrorResumerProvider)
            .call();
        if (!mounted) return;
        if (resumed.confirmed) {
          ref.invalidate(legacyGuestWorkspaceDetectionProvider);
          _scheduleNextAction();
          return;
        }
      } catch (_) {
        // The explicit confirmation remains available. The service emits the
        // privacy-safe failed stage used for support diagnostics.
      } finally {
        // Rebuild to recheck the account and consent before offering upload.
        if (mounted) setState(() => _ownedMirrorPending = false);
      }
      return;
    }
    if (syncConfirmation.identity == identity &&
        syncConfirmation.isRequired &&
        (!automaticCompletion || ref.read(_offerAutomaticImportSyncProvider)) &&
        !_matchesNamespace(_failedSyncNamespace, identity) &&
        !_matchesNamespace(_deferredSyncNamespace, identity)) {
      if (mounted) {
        setState(() {
          _dialogOpen = true;
          _unlockPromptAllowed = false;
        });
      }
      final bool? confirmed;
      var startedAt = _reconnects;
      try {
        confirmed = await showLegacyGuestSyncConfirmation(
          context: context,
          ref: ref,
          onConfirming: () => startedAt = _reconnects,
        );
        if (confirmed == null && startedAt == _reconnects) {
          _failedSyncNamespace = identity.namespace;
        }
        if (confirmed == false) _deferredSyncNamespace = identity.namespace;
      } finally {
        if (mounted) setState(() => _dialogOpen = false);
      }
      if (confirmed == true) _scheduleNextAction();
      return;
    }

    final terminalChoice =
        detection.choice == LegacyGuestWorkspaceChoice.keepGuestOnly ||
        detection.choice == LegacyGuestWorkspaceChoice.importCompleted ||
        automaticCompletion;
    if (detection.choice != LegacyGuestWorkspaceChoice.importRequested &&
        detection.choice !=
            LegacyGuestWorkspaceChoice.automaticImportRequested) {
      _deferredImportNamespace = null;
    }
    if (!detection.hasTargetBackupConflict) {
      _deferredBackupConflictNamespace = null;
    }
    if (!detection.hasLegacyData ||
        !detection.targetIsEmpty ||
        terminalChoice ||
        (detection.hasTargetBackupConflict &&
            _matchesNamespace(_deferredBackupConflictNamespace, identity)) ||
        _matchesNamespace(_deferredImportNamespace, identity)) {
      _allowUnlockPrompt(identity);
      return;
    }

    if (mounted) {
      setState(() {
        _dialogOpen = true;
        _unlockPromptAllowed = false;
      });
    }
    try {
      await showLegacyGuestWorkspaceDetails(
        context: context,
        ref: ref,
        detection: detection,
      );
      if (!mounted) return;
      if (detection.hasTargetBackupConflict) {
        _deferredBackupConflictNamespace = identity.namespace;
      }
      await _rememberDialogChoice(identity);
    } finally {
      if (mounted) setState(() => _dialogOpen = false);
    }
    _scheduleNextAction();
  }

  Future<void> _rememberDialogChoice(LocalDataIdentity identity) async {
    final choice = await ref
        .read(legacyGuestWorkspaceServiceProvider)
        .getChoice();
    if (choice == LegacyGuestWorkspaceChoice.importRequested) {
      _deferredImportNamespace = identity.namespace;
    }
    // Before detection is read again: that read may fail.
    if (choice == LegacyGuestWorkspaceChoice.keepGuestOnly) {
      _keptSeparateNamespace = identity.namespace;
    }
  }

  void _allowUnlockPrompt(LocalDataIdentity identity) {
    final known = _matchesNamespace(_settledNamespace, identity);
    if (!mounted || (_unlockPromptAllowed && known)) return;
    setState(() {
      _unlockPromptAllowed = true;
      _settledNamespace = identity.namespace;
    });
  }

  bool _matchesNamespace(String? tracked, LocalDataIdentity identity) {
    final namespace = identity.namespace;
    return identity.isAuthenticated &&
        namespace != null &&
        tracked == namespace;
  }

  Future<void> _runAutomaticImport(
    LocalDataIdentity identity, {
    bool manualRetry = false,
  }) async {
    _automaticImportAttemptedNamespace = identity.namespace;
    _automaticImportFailedNamespace = null;
    final importPresentation = ref
        .read(legacyGuestWorkspaceServiceProvider)
        .importPresentation;
    void updateProgress() {
      final presentation = importPresentation.value;
      final progress = presentation.progress;
      if (!mounted || progress == null) return;
      setState(() {
        _automaticImportProgressPhase = progress.selectPhase(
          checkingYourData: 0,
          preparing: 1,
          copyingYourFiles: 2,
          finishing: 3,
        );
        _automaticImportProgressFraction = presentation.fraction;
      });
    }

    importPresentation.addListener(updateProgress);
    if (mounted) {
      setState(() {
        _automaticImportRunning = true;
        _automaticImportProgressPhase = 0;
        _automaticImportProgressFraction = 0;
      });
    }
    try {
      final result = await ref
          .read(legacyGuestWorkspaceAutomaticImporterProvider)
          .call(manualRetry: manualRetry);
      if (!result.succeeded && mounted) {
        _automaticImportFailedNamespace = identity.namespace;
      }
    } catch (_) {
      _automaticImportFailedNamespace = identity.namespace;
    } finally {
      importPresentation.removeListener(updateProgress);
      if (mounted) {
        ref.invalidate(legacyGuestWorkspaceCompletedChoiceProvider(identity));
        ref.invalidate(legacyGuestWorkspaceDetectionProvider);
      }
      if (mounted) setState(() => _automaticImportRunning = false);
    }
    _scheduleNextAction();
  }

  void _retryAutomaticImport() {
    if (!mounted) return;
    final identity = ref.read(localDataIdentityProvider);
    if (!identity.isAuthenticated) return;
    setState(() {
      _automaticImportAttemptedNamespace = identity.namespace;
      _automaticImportFailedNamespace = null;
      _keptSeparateNamespace = null;
    });
    unawaited(
      _runAutomaticImport(identity, manualRetry: true).catchError((
        Object error,
        StackTrace stackTrace,
      ) {
        AppLogger.instance.event(
          LogEvents.settingsLegacyGuestWorkspacePromptDegraded,
          fields: {'phase': LogValue.token('manual_retry_completion')},
          error: error,
          stackTrace: stackTrace,
        );
      }),
    );
  }

  Future<void> _keepGuestWorkspaceSeparate() async {
    final identity = ref.read(localDataIdentityProvider);
    if (!identity.isAuthenticated) return;
    try {
      await ref
          .read(legacyGuestWorkspaceServiceProvider)
          .recordChoice(LegacyGuestWorkspaceChoice.keepGuestOnly);
      if (!mounted) return;
      setState(() {
        _automaticImportFailedNamespace = null;
        _automaticImportAttemptedNamespace = identity.namespace;
        _keptSeparateNamespace = identity.namespace;
      });
      ref.invalidate(legacyGuestWorkspaceCompletedChoiceProvider(identity));
      ref.invalidate(legacyGuestWorkspaceDetectionProvider);
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.settingsLegacyGuestWorkspacePromptDegraded,
        error: error,
        stackTrace: stackTrace,
      );
      if (mounted) {
        final l10n = AppLocalizations.of(context)!;
        AppFeedback.error(context, l10n.legacyGuestWorkspaceImportFailed);
      }
    }
  }

  Future<void> _exportRecoveryLogs() async {
    final logger = ref.read(appLoggerProvider);
    try {
      await ref.read(legacyGuestWorkspaceLogExporterProvider).call();
    } catch (error, stackTrace) {
      logger.event(
        LogEvents.settingsLegacyGuestDiagnosticLogsExportFailed,
        error: error,
        stackTrace: stackTrace,
      );
      if (!mounted) return;
      final l10n = AppLocalizations.of(context)!;
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(content: Text(l10n.failedToExportLogs(l10n.unknownError))),
      );
    }
  }
}

/// Full-screen progress for a Guest import: the four user-facing phases as a
/// checklist above a determinate bar driven by the service's stage events.
class LegacyGuestImportProgressOverlay extends StatelessWidget {
  const LegacyGuestImportProgressOverlay({
    super.key,
    required this.phase,
    required this.value,
  });

  /// Zero-based index into the phase order: checking your data, preparing,
  /// copying your files, finishing.
  final int phase;
  final double value;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final labels = [
      l10n?.legacyGuestWorkspacePhaseCheckingData ?? 'Checking your data',
      l10n?.legacyGuestWorkspacePhasePreparing ?? 'Preparing',
      l10n?.legacyGuestWorkspacePhaseCopyingFiles ?? 'Copying your files',
      l10n?.legacyGuestWorkspacePhaseFinishing ?? 'Finishing',
    ];
    final current = phase.clamp(0, labels.length - 1);
    final phaseLabel = labels[current];
    final title = l10n?.legacyGuestWorkspaceUpdatingData ?? 'Updating data...';
    return Material(
      color: Theme.of(context).scaffoldBackgroundColor,
      child: SafeArea(
        child: MediaQuery.withClampedTextScaling(
          maxScaleFactor: 1.5,
          child: Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(24),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 480),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text(
                      title,
                      style: Theme.of(context).textTheme.bodyLarge,
                      textAlign: TextAlign.center,
                    ),
                    const SizedBox(height: 20),
                    StagedProgressList(
                      steps: [
                        for (var index = 0; index < labels.length; index++)
                          StagedProgressStep(
                            label: labels[index],
                            status: index < current
                                ? StagedProgressStatus.complete
                                : index == current
                                ? StagedProgressStatus.active
                                : StagedProgressStatus.pending,
                          ),
                      ],
                    ),
                    const SizedBox(height: 20),
                    Semantics(
                      label: '$title $phaseLabel',
                      liveRegion: true,
                      child: LinearProgressIndicator(
                        key: const ValueKey('legacy-guest-import-progress'),
                        value: value,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

enum _LegacyGuestWorkspaceAction { keepSeparate, import }

Future<void> showLegacyGuestWorkspaceDetails({
  required BuildContext context,
  required WidgetRef ref,
  LegacyGuestWorkspaceDetection? detection,
  Future<LegacyGuestImportResult> Function()? importGuestWorkspace,
}) async {
  final l10n = AppLocalizations.of(context)!;
  LegacyGuestWorkspaceDetection resolved;
  try {
    resolved =
        detection ??
        await ref.read(legacyGuestWorkspaceDetectionProvider.future);
  } catch (_) {
    if (context.mounted) _showImportFailure(context, l10n);
    return;
  }
  if (!context.mounted) return;

  if (!resolved.hasLegacyData) {
    await _showInformationDialog(
      context: context,
      title: l10n.legacyGuestWorkspaceTitle,
      body: l10n.legacyGuestWorkspaceNone,
      closeLabel: l10n.close,
    );
    return;
  }

  final syncConfirmation = ref.read(localDataSyncConfirmationProvider);
  if (resolved.choice == LegacyGuestWorkspaceChoice.importCompleted ||
      resolved.choice == LegacyGuestWorkspaceChoice.automaticImportCompleted) {
    if (syncConfirmation.isRequired) {
      await showLegacyGuestSyncConfirmation(context: context, ref: ref);
    } else {
      await _showInformationDialog(
        context: context,
        title: l10n.legacyGuestWorkspaceTitle,
        body: l10n.legacyGuestWorkspaceImported,
        closeLabel: l10n.close,
      );
    }
    return;
  }

  if (!resolved.targetIsEmpty) {
    await _showInformationDialog(
      context: context,
      title: l10n.legacyGuestWorkspaceTitle,
      body: l10n.legacyGuestWorkspaceConflict,
      closeLabel: l10n.close,
    );
    return;
  }
  if (resolved.hasTargetBackupConflict) {
    await _showInformationDialog(
      context: context,
      title: l10n.legacyGuestWorkspaceTitle,
      body: l10n.legacyGuestWorkspaceBackupConflict,
      closeLabel: l10n.close,
    );
    return;
  }

  final action = await _showLegacyGuestDialog<_LegacyGuestWorkspaceAction>(
    context: context,
    barrierDismissible: false,
    builder: (complete) => AlertDialog(
      scrollable: true,
      icon: const Icon(AppIcons.storage),
      title: Text(l10n.legacyGuestWorkspaceTitle),
      content: Text(l10n.legacyGuestWorkspaceConsent(resolved.rowCount)),
      actions: [
        TextButton(
          onPressed: () => complete(_LegacyGuestWorkspaceAction.keepSeparate),
          child: Text(l10n.legacyGuestWorkspaceKeepSeparate),
        ),
        FilledButton(
          onPressed: () => complete(_LegacyGuestWorkspaceAction.import),
          child: Text(l10n.legacyGuestWorkspaceImport),
        ),
      ],
    ),
  );
  if (action == null || !context.mounted) return;

  final service = ref.read(legacyGuestWorkspaceServiceProvider);
  final identity = ref.read(localDataIdentityProvider);
  try {
    if (action == _LegacyGuestWorkspaceAction.keepSeparate) {
      await service.recordChoice(LegacyGuestWorkspaceChoice.keepGuestOnly);
    } else {
      await service.recordChoice(LegacyGuestWorkspaceChoice.importRequested);
      if (!context.mounted) return;
      final importPresentation = service.importPresentation;
      final progressOverlay = OverlayEntry(
        builder: (overlayContext) => ValueListenableBuilder(
          valueListenable: importPresentation,
          builder: (context, presentation, _) =>
              LegacyGuestImportProgressOverlay(
                phase:
                    presentation.progress?.selectPhase(
                      checkingYourData: 0,
                      preparing: 1,
                      copyingYourFiles: 2,
                      finishing: 3,
                    ) ??
                    0,
                value: presentation.fraction,
              ),
        ),
      );
      final overlay = Overlay.of(context, rootOverlay: true);
      final retireCover = ref
          .read(updateFlowAdmissionProvider)
          .registerGuestImportOverlay(progressOverlay);
      final LegacyGuestImportResult result;
      var inserted = false;
      try {
        overlay.insert(progressOverlay);
        inserted = true;
        result = await (importGuestWorkspace ?? service.importGuestWorkspace)();
      } finally {
        if (inserted) progressOverlay.remove();
        retireCover();
        progressOverlay.dispose();
      }
      if (!result.succeeded) {
        if (context.mounted) _showImportFailure(context, l10n);
      }
    }
  } catch (_) {
    if (context.mounted) _showImportFailure(context, l10n);
  } finally {
    if (context.mounted) {
      ref.invalidate(legacyGuestWorkspaceCompletedChoiceProvider(identity));
      ref.invalidate(legacyGuestWorkspaceDetectionProvider);
    }
  }
}

/// Returns null when confirmation failed, so a reconnect can offer it again.
Future<bool?> showLegacyGuestSyncConfirmation({
  required BuildContext context,
  required WidgetRef ref,
  VoidCallback? onConfirming,
}) async {
  final l10n = AppLocalizations.of(context)!;
  final identity = ref.read(localDataIdentityProvider);
  final explain = await guestSyncWouldEnableAccount(ref);
  if (!context.mounted || ref.read(localDataIdentityProvider) != identity) {
    return false;
  }
  final confirm = await _showLegacyGuestDialog<bool>(
    context: context,
    barrierDismissible: false,
    builder: (complete) => AlertDialog(
      scrollable: true,
      icon: const Icon(AppIcons.cloudUpload),
      title: Text(l10n.legacyGuestWorkspaceSyncTitle),
      content: Text(
        explain
            ? '${l10n.legacyGuestWorkspaceSyncBody}\n\n${l10n.legacyGuestWorkspaceSyncAccountScope}'
            : l10n.legacyGuestWorkspaceSyncBody,
      ),
      actions: [
        TextButton(
          onPressed: () => complete(false),
          child: Text(l10n.keepLocal),
        ),
        FilledButton(
          onPressed: () => complete(true),
          child: Text(l10n.syncNow),
        ),
      ],
    ),
  );
  if (confirm != true ||
      !context.mounted ||
      ref.read(localDataIdentityProvider) != identity ||
      ref.read(localDataPartitionAccessProvider) !=
          LocalDataPartitionAccess.ready) {
    return false;
  }

  var phase = 'confirm_sync';
  try {
    onConfirming?.call();
    final result = await ref
        .read(legacyGuestWorkspaceSyncConfirmerProvider)
        .call();
    if (result.outcome ==
            LegacyGuestSyncConfirmationOutcome.remoteTargetConflict &&
        context.mounted) {
      AppFeedback.warning(context, l10n.legacyGuestWorkspaceConflict);
    }
    if (result.confirmed && context.mounted) {
      phase = 'enable_sync';
      await enableConfirmedGuestSync(ref, identity);
    }
    return result.confirmed ? true : null;
  } catch (error, stackTrace) {
    AppLogger.instance.event(
      LogEvents.settingsLegacyGuestWorkspacePromptDegraded,
      fields: {'phase': LogValue.token(phase)},
      error: error,
      stackTrace: stackTrace,
    );
    if (context.mounted) {
      AppFeedback.error(context, l10n.syncError);
    }
    return null;
  }
}

Future<void> _showInformationDialog({
  required BuildContext context,
  required String title,
  required String body,
  required String closeLabel,
}) {
  return _showLegacyGuestDialog<void>(
    context: context,
    builder: (complete) => AlertDialog(
      icon: const Icon(AppIcons.storage),
      title: Text(title),
      content: Text(body),
      actions: [
        FilledButton(onPressed: () => complete(null), child: Text(closeLabel)),
      ],
    ),
  );
}

// Keep completion local to these dialogs: other showAppDialog callers may
// deliberately manage their own navigation and results.
Future<T?> _showLegacyGuestDialog<T>({
  required BuildContext context,
  required Widget Function(ValueChanged<T?> complete) builder,
  bool barrierDismissible = true,
}) {
  var completed = false;
  return showAppDialog<T>(
    context: context,
    barrierDismissible: barrierDismissible,
    builder: (dialogContext) => builder((result) {
      if (completed ||
          !dialogContext.mounted ||
          ModalRoute.of(dialogContext)?.isCurrent != true) {
        return;
      }
      // Fence queued taps before popping, including taps during route exit.
      completed = true;
      Navigator.of(dialogContext).pop<T>(result);
    }),
  );
}

void _showImportFailure(BuildContext context, AppLocalizations l10n) {
  AppFeedback.error(context, l10n.legacyGuestWorkspaceImportFailed);
}
