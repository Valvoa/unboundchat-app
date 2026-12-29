// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/navigation/update_flow_admission.dart';
import '../../core/network/http_client_factory.dart';
import '../../core/errors/exceptions.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import 'app_update_service.dart';
import 'update_info.dart';
import 'play_update_port.dart';

export 'update_info.dart' show PlayUpdateAction;

enum UpdatePageLaunchResult { opened, failed }

enum _UpdateStore { microsoft, googlePlay }

/// Provider for the update service
final appUpdateServiceProvider = Provider<AppUpdateService>((ref) {
  return AppUpdateService(
    httpClientFactory: ref.watch(httpClientFactoryProvider),
  );
});

/// State for update checking
class UpdateState {
  /// A flexible download is ready; installation still needs consent.
  final bool playUpdateReady;
  final bool playActionBlocked;
  final bool isChecking;
  final bool isDownloading;
  final double downloadProgress;
  final UpdateCheckResult? lastResult;
  final String? error;

  const UpdateState({
    this.playUpdateReady = false,
    this.playActionBlocked = false,
    this.isChecking = false,
    this.isDownloading = false,
    this.downloadProgress = 0,
    this.lastResult,
    this.error,
  });

  UpdateState copyWith({
    bool? playUpdateReady,
    bool? playActionBlocked,
    bool? isChecking,
    bool? isDownloading,
    double? downloadProgress,
    UpdateCheckResult? lastResult,
    String? error,
    bool clearError = false,
  }) {
    return UpdateState(
      playUpdateReady: playUpdateReady ?? this.playUpdateReady,
      playActionBlocked: playActionBlocked ?? this.playActionBlocked,
      isChecking: isChecking ?? this.isChecking,
      isDownloading: isDownloading ?? this.isDownloading,
      downloadProgress: downloadProgress ?? this.downloadProgress,
      lastResult: lastResult ?? this.lastResult,
      error: clearError ? null : (error ?? this.error),
    );
  }

  /// Completion takes precedence over the original download offer.
  PlayUpdateAction? get playAction =>
      playUpdateReady ? PlayUpdateAction.restart : lastResult?.playAction;

  /// Whether the existing dialog can present an enabled primary action.
  bool get canStartUpdate => !isDownloading && !playActionBlocked;

  /// An unsettled Play operation leaves the old dialog dismissible.
  bool get canDismissForcedPlayDialog => playActionBlocked && !isDownloading;

  bool get hasUpdate => lastResult?.updateAvailable ?? false;
  bool get isForced => lastResult?.isForced ?? false;
  UpdateInfo? get updateInfo => lastResult?.updateInfo;
  String get currentVersion => lastResult?.currentVersion ?? '';
  int get currentBuildNumber => lastResult?.currentBuildNumber ?? 0;
  int? get behindCount => lastResult?.behindCount;
}

/// Captures the offer published by a single automatic return check.
final class UpdateReturnObservation {
  UpdateReturnObservation(UpdateNotifier notifier) : _target = notifier;

  static final _zoneKey = Object();

  UpdateNotifier? _target;
  UpdateCheckResult? _offer;
  bool _started = false;
  bool _discarded = false;

  /// Runs the target notifier's check, which must enter synchronously.
  Future<void> run(Future<void> Function() check) {
    if (_started || _discarded) {
      throw StateError('Update return observation already used');
    }
    _started = true;
    try {
      return runZoned(check, zoneValues: {_zoneKey: this});
    } finally {
      _target = null;
    }
  }

  static UpdateReturnObservation? _claim(UpdateNotifier notifier) {
    final observation = Zone.current[_zoneKey] as UpdateReturnObservation?;
    if (observation == null || !identical(observation._target, notifier)) {
      return null;
    }
    observation._target = null;
    return observation;
  }

  void _recordPublication(
    UpdateCheckResult result,
    UpdateCheckResult? current,
  ) {
    if (_discarded ||
        !result.updateAvailable ||
        current == null ||
        !current.updateAvailable) {
      return;
    }
    final operation = result.playOperation;
    if (identical(current, result) ||
        (operation != null && identical(current.playOperation, operation))) {
      _offer = current;
    }
  }

  /// Consumes the offer, if any, after the check has settled.
  UpdateCheckResult? take() {
    final offer = _offer;
    discard();
    return offer;
  }

  /// Releases the observation on any caller exit.
  void discard() {
    _discarded = true;
    _target = null;
    _offer = null;
  }
}

/// Notifier for managing update state
class UpdateNotifier extends Notifier<UpdateState> {
  late AppUpdateService _service;
  bool _playOfferConsumed = false;
  bool _leasedAction = false;
  bool _consentUnresolved = false;
  bool _continuing = false;
  bool _pendingForegroundReturn = false;
  bool _playStatusUnknown = false;
  String? _unsettledRestart;
  String? _observing;
  StoreUpdateOperation? _playWork;
  DateTime? _lastLaterTap;
  (String?, int?)? _deferredDirectRelease;

  /// Whether this is the APK distributed outside Google Play.
  bool get isDirectAndroidBuild => _service.isDirectAndroidBuild;

  @override
  UpdateState build() {
    _service = ref.watch(appUpdateServiceProvider);
    return const UpdateState();
  }

  /// Check for updates
  Future<void> checkForUpdates({bool force = false}) async {
    await _checkForUpdates(force: force);
  }

  /// Checks for updates from Home's startup hook.
  Future<void> checkOnStartup() => _checkForUpdates(startup: true);

  Future<void> _checkForUpdates({
    bool force = false,
    bool startup = false,
  }) async {
    // Skip on unsupported platforms (only Windows and Android)
    if (!_service.supportsUpdates) return;

    // Don't check if already checking or downloading
    if (state.isChecking || state.isDownloading || state.playUpdateReady) {
      return;
    }

    // A second startup caller must not replace a known Play offer with the
    // service's rate-limited no-result. Explicit checks still refresh it.
    if (!force && state.playAction != null) return;

    final observation = force ? null : UpdateReturnObservation._claim(this);
    final laterTap = _lastLaterTap;
    final playEntry =
        (startup || observation != null) &&
        (laterTap == null ||
            DateTime.now().difference(laterTap) >= const Duration(hours: 1));
    var retired = false;
    final release = force ? null : ref.onDispose(() => retired = true);
    state = state.copyWith(isChecking: true, clearError: true);

    try {
      final automaticService = force ? null : _service;
      final result = await _service.checkForUpdates(
        force: force,
        playEntry: playEntry,
      );
      if (retired || !ref.mounted) return;
      final automaticPlay =
          automaticService?.isAutomaticPlayReply(result) == true;
      if (automaticPlay &&
          ref.read(updateFlowAdmissionProvider).hasLiveUpdateRoute) {
        state = state.copyWith(isChecking: false);
        return;
      }
      final automaticDirect = automaticService?.isDirectAndroidBuild == true;
      // A Later tap can dismiss this release while the manifest is in flight.
      if (automaticDirect &&
          result.updateAvailable &&
          !result.isForced &&
          !identical(laterTap, _lastLaterTap) &&
          _deferredDirectRelease == _androidRelease(result)) {
        state = state.copyWith(isChecking: false);
        return;
      }
      _playOfferConsumed = false;
      _playStatusUnknown = result.playStatusUnknown;
      state = state.copyWith(
        playUpdateReady: result.playAction == PlayUpdateAction.restart,
        isChecking: false,
        lastResult: result,
        error: result.error,
      );
      if (_service.hasLeasedPlayUpdates) {
        if (result.playOperation == null &&
            result.playAction != null &&
            _playWork?.phase == StoreUpdatePhase.installed &&
            _playWork?.versionCode != result.latestBuildCode) {
          _playWork = null;
        }
        if (result.playStatusUnknown &&
            result.playOperation?.phase == StoreUpdatePhase.downloaded) {
          _unsettledRestart = result.playOperation?.id;
        }
        _publishPlayWork(result.playOperation);
      }
      if (observation != null &&
          !retired &&
          ref.mounted &&
          (automaticPlay || automaticDirect)) {
        observation._recordPublication(result, state.lastResult);
      }
    } catch (e, st) {
      AppLogger.instance.event(
        LogEvents.settingsUpdateCheckDegraded,
        fields: {'forced': LogValue.flag(force)},
        error: e,
        stackTrace: st,
      );
      if (retired) return;
      state = state.copyWith(isChecking: false, error: e.toString());
    } finally {
      release?.call();
    }
  }

  /// Runs the selected Play flow without holding startup open for a download.
  Future<void> startPlayUpdate() async {
    if (_service.hasLeasedPlayUpdates) {
      await _startLeasedPlayUpdate();
      return;
    }
    var action = state.playAction;
    if (action == null || state.isDownloading) return;
    // Play consumes its offer when consent starts. A retry needs fresh metadata.
    if (action != PlayUpdateAction.restart && _playOfferConsumed) {
      await checkForUpdates(force: true);
      if (!ref.mounted) return;
      action = state.playAction;
      if (action == null) return;
    }
    state = state.copyWith(isDownloading: true, clearError: true);
    if (action == PlayUpdateAction.restart) {
      final completed = await _service.completePlayUpdate();
      if (!ref.mounted) return;
      state = state.copyWith(
        isDownloading: false,
        error: completed
            ? null
            : AppErrorCode.remoteOperationOutcomeUnknownUnclassified,
      );
      return;
    }
    _playOfferConsumed = true;
    final result = await _service.runPlayUpdate(action);
    if (!ref.mounted) return;
    state = state.copyWith(
      isDownloading: false,
      playUpdateReady:
          action == PlayUpdateAction.flexible &&
          result == PlayUpdateResult.success,
      error: result == null
          ? AppErrorCode.remoteOperationOutcomeUnknownUnclassified
          : result == PlayUpdateResult.inAppUpdateFailed
          ? AppErrorCode.apiUnclassified
          : null,
    );
    if (action == PlayUpdateAction.immediate &&
        result == PlayUpdateResult.success) {
      dismiss();
    }
  }

  Future<void> _startLeasedPlayUpdate() async {
    final action = state.playAction;
    final offer = state.lastResult;
    if (_leasedAction ||
        action == null ||
        offer == null ||
        state.playActionBlocked) {
      return;
    }
    _leasedAction = true;
    state = state.copyWith(isDownloading: true, clearError: true);
    try {
      if (action == PlayUpdateAction.restart) {
        await _restartLeasedPlayUpdate();
        return;
      }
      final selection = await _service.selectPlayUpdate();
      if (!ref.mounted || !identical(state.lastResult, offer)) return;
      _publishPlayWork(selection?.operation);
      if (selection == null) return;
      final sameBuild = selection.versionCode == offer.latestBuildCode;
      final fresh = _service.playActionFor(
        selection,
        forced: sameBuild && offer.isForced,
      );
      final lease = selection.lease;
      if (!sameBuild || fresh != action) {
        if (selection.availabilityKnown || fresh != null) {
          _replacePlayOffer(offer, selection, fresh);
        }
        return;
      }
      if (lease == null || state.playActionBlocked) return;

      _consentUnresolved = true;
      final result = await _service.launchPlayUpdate(
        lease,
        immediate: action == PlayUpdateAction.immediate,
      );
      if (!ref.mounted) return;
      if (result.status == PlatformStatus.unavailable ||
          result.status == PlatformStatus.unsupported) {
        _consentUnresolved = false;
      }
      _publishPlayWork(result.value);
      if (result.status != PlatformStatus.ok) {
        await reconcilePlayDialog();
        if (!ref.mounted) return;
      }
      await _observePlayDownload();
    } finally {
      _leasedAction = false;
      if (ref.mounted) {
        state = state.copyWith(
          isDownloading: false,
          playActionBlocked: _playActionFenced,
        );
        if (_unsettledRestart != null) unawaited(reconcilePlayDialog());
      }
    }
  }

  void _replacePlayOffer(
    UpdateCheckResult previous,
    StoreUpdate selection,
    PlayUpdateAction? action,
  ) {
    final sameBuild = selection.versionCode == previous.latestBuildCode;
    final code = selection.versionCode;
    state = state.copyWith(
      playUpdateReady: action == PlayUpdateAction.restart,
      lastResult: action == null
          ? UpdateCheckResult.noUpdate(
              currentVersion: previous.currentVersion,
              currentBuildNumber: previous.currentBuildNumber,
            )
          : UpdateCheckResult.available(
              updateInfo: sameBuild
                  ? previous.updateInfo!
                  : UpdateInfo.playCompatibility(
                      previous.currentVersion,
                      previous.currentBuildNumber,
                    ),
              currentVersion: previous.currentVersion,
              currentBuildNumber: previous.currentBuildNumber,
              isForced: sameBuild && previous.isForced,
              playAction: action,
              playOperation: selection.operation,
              latestBuildCode: code,
              skipIdentity: code == null ? null : 'play_$code',
            ),
    );
  }

  Future<void> _restartLeasedPlayUpdate() async {
    final requested = _playWork;
    final status = await _service.reconcilePlayUpdate();
    if (!ref.mounted) return;
    _applyPlayStatus(status);
    final sample = status.operation;
    final work = _playWork;
    if (status.status != PlatformStatus.ok ||
        sample?.phase != StoreUpdatePhase.downloaded ||
        work?.phase != StoreUpdatePhase.downloaded ||
        sample?.id != work?.id ||
        sample?.id != requested?.id) {
      return;
    }
    final result = await _service.restartPlayUpdate(work!.id);
    if (!ref.mounted) return;
    if (result.status == PlatformStatus.timedOut &&
        _playWork?.id == work.id &&
        _playWork?.phase == StoreUpdatePhase.downloaded) {
      _unsettledRestart = work.id;
    }
    _publishPlayWork(result.value);
    if (result.status == PlatformStatus.unavailable) {
      unawaited(reconcilePlayDialog());
    }
  }

  /// The retained dialog requests status only while it owns or observes work.
  Future<void> reconcilePlayDialog({bool foregroundReturn = false}) async {
    if (!_needsPlayReconciliation) return;
    if (_continuing) {
      _pendingForegroundReturn |= foregroundReturn;
      return;
    }
    _continuing = true;
    try {
      var returned = foregroundReturn;
      do {
        _pendingForegroundReturn = false;
        final status = await _service.reconcilePlayUpdate();
        if (!ref.mounted) return;
        _applyPlayStatus(status);
        final work = _playWork;
        if (returned &&
            status.status == PlatformStatus.ok &&
            status.operation?.id == work?.id &&
            work != null &&
            work.immediate &&
            (work.phase == StoreUpdatePhase.consentPending ||
                work.phase == StoreUpdatePhase.immediate)) {
          final continued = await _service.reconcilePlayUpdate(
            continuation: work.id,
          );
          if (!ref.mounted) return;
          _applyPlayStatus(continued);
        }
        returned = _pendingForegroundReturn;
      } while (returned && _needsPlayReconciliation);
    } finally {
      _continuing = false;
      _pendingForegroundReturn = false;
    }
    if (!_leasedAction) await _observePlayDownload();
  }

  void _applyPlayStatus(StoreUpdateReconciliation status) {
    final fresh = status.status == PlatformStatus.ok;
    final work = status.operation;
    if (fresh) {
      _playStatusUnknown = false;
      if (work != null) _unsettledRestart = null;
    }
    if (work?.phase == StoreUpdatePhase.downloaded && !fresh) {
      // Cached progress cannot authorize a Restart after an unknown check.
      if (_playWork == null ||
          (_playWork?.phase == StoreUpdatePhase.downloaded &&
              work?.id == _playWork?.id)) {
        _unsettledRestart = work?.id;
      }
    }
    _publishPlayWork(work);
  }

  bool get _needsPlayReconciliation {
    if (_consentUnresolved || _playStatusUnknown || _unsettledRestart != null) {
      return true;
    }
    final work = _playWork;
    return switch (work?.phase) {
      null || StoreUpdatePhase.declined || StoreUpdatePhase.installed => false,
      StoreUpdatePhase.failed => work!.completionAttempt > 0,
      _ => true,
    };
  }

  Future<void> _observePlayDownload() async {
    final work = _playWork;
    if (work == null ||
        work.phase != StoreUpdatePhase.downloading ||
        _observing == work.id) {
      return;
    }
    _observing = work.id;
    state = state.copyWith(isDownloading: true);
    try {
      final change = await _service.observePlayUpdate(work.id);
      if (!ref.mounted || _playWork?.id != work.id) return;
      if (change != null) {
        _publishPlayWork(change);
      } else {
        final status = await _service.reconcilePlayUpdate();
        if (ref.mounted && _playWork?.id == work.id) _applyPlayStatus(status);
      }
    } finally {
      if (_observing == work.id) {
        _observing = null;
        if (ref.mounted) state = state.copyWith(isDownloading: _leasedAction);
      }
    }
  }

  bool get _playActionFenced =>
      _consentUnresolved ||
      _unsettledRestart != null ||
      switch (_playWork?.phase) {
        StoreUpdatePhase.consentPending ||
        StoreUpdatePhase.downloading ||
        StoreUpdatePhase.immediate ||
        StoreUpdatePhase.completing ||
        StoreUpdatePhase.installing ||
        StoreUpdatePhase.installed => true,
        StoreUpdatePhase.failed => _playWork!.completionAttempt > 0,
        _ => false,
      };

  void _publishPlayWork(StoreUpdateOperation? next) {
    final previous = _playWork;
    if (next != null) {
      if (previous != null && previous.id == next.id) {
        if (next.completionAttempt < previous.completionAttempt ||
            previous.phase == StoreUpdatePhase.installed) {
          return;
        }
        if ((previous.phase == StoreUpdatePhase.completing ||
                previous.phase == StoreUpdatePhase.installing) &&
            (next.phase == StoreUpdatePhase.downloaded ||
                next.phase == StoreUpdatePhase.downloading) &&
            !next.completionFailed) {
          return;
        }
      }
      _playWork = next;
      _consentUnresolved = false;
    }
    if (next?.phase == StoreUpdatePhase.installed) {
      state = state.copyWith(
        isDownloading: false,
        playUpdateReady: false,
        playActionBlocked: true,
        lastResult: UpdateCheckResult.noUpdate(
          currentVersion: state.currentVersion,
          currentBuildNumber: state.currentBuildNumber,
        ),
      );
      return;
    }
    final ready = next?.phase == StoreUpdatePhase.downloaded;
    final previousOffer = state.lastResult;
    final replacement =
        next != null &&
        previousOffer != null &&
        (next.id != previous?.id || state.playAction == null) &&
        (state.playAction == null ||
            next.versionCode != previousOffer.latestBuildCode);
    final action = replacement ? _service.playActionForWork(next) : null;
    state = state.copyWith(
      playActionBlocked: _playActionFenced,
      playUpdateReady:
          ready ||
          (state.playUpdateReady && (next == null || next.id == previous?.id)),
      lastResult: action == null
          ? null
          : _service.playWorkOffer(
              next!,
              action,
              currentVersion: previousOffer!.currentVersion,
              currentBuildNumber: previousOffer.currentBuildNumber,
            ),
      error: next?.phase == StoreUpdatePhase.failed
          ? AppErrorCode.apiUnclassified
          : null,
      clearError: next != null && next.phase != StoreUpdatePhase.failed,
    );
  }

  /// Download and install update
  Future<void> downloadAndInstall() async {
    final updateInfo = state.updateInfo;
    if (updateInfo == null) return;

    state = state.copyWith(
      isDownloading: true,
      downloadProgress: 0,
      clearError: true,
    );

    try {
      final installer = await _service.downloadUpdate(
        updateInfo,
        onProgress: (received, total) {
          if (total > 0) {
            state = state.copyWith(downloadProgress: received / total);
          }
        },
      );

      // Download complete, launch installer
      state = state.copyWith(downloadProgress: 1.0);

      // Brief delay to show 100% progress
      await Future.delayed(const Duration(milliseconds: 500));

      // Launch installer (this will exit the app)
      await _service.launchInstaller(installer);
    } catch (e, st) {
      AppLogger.instance.event(
        LogEvents.settingsUpdateInstallFailed,
        error: e,
        stackTrace: st,
      );
      state = state.copyWith(
        isDownloading: false,
        downloadProgress: 0,
        error: e.toString(),
      );
    }
  }

  /// Open the Microsoft Store page for updates (Store builds only)
  Future<UpdatePageLaunchResult> openStorePage() async {
    final watch = Stopwatch()..start();
    final fields = {
      'store': LogValue.name(_UpdateStore.microsoft),
      'operationId': LogValue.count(identityHashCode(watch)),
    };
    AppLogger.instance.event(
      LogEvents.settingsUpdateStoreOpenStarted,
      fields: fields,
    );
    state = state.copyWith(clearError: true);
    try {
      await _service.openStorePage();
      AppLogger.instance.event(
        LogEvents.settingsUpdateStoreOpenOk,
        fields: {...fields, 'elapsedMs': LogValue.elapsed(watch.elapsed)},
      );
      return UpdatePageLaunchResult.opened;
    } catch (e, st) {
      AppLogger.instance.event(
        LogEvents.settingsUpdateStoreOpenFailed,
        fields: {...fields, 'elapsedMs': LogValue.elapsed(watch.elapsed)},
        error: e,
        stackTrace: st,
      );
      if (ref.mounted) state = state.copyWith(error: e.toString());
      return UpdatePageLaunchResult.failed;
    }
  }

  /// Open the Google Play Store page for updates (Android only)
  Future<UpdatePageLaunchResult> openPlayStore() async {
    state = state.copyWith(clearError: true);
    try {
      await _service.openPlayStore();
      return UpdatePageLaunchResult.opened;
    } catch (e, st) {
      AppLogger.instance.event(
        LogEvents.settingsUpdateStoreOpenFailed,
        fields: {'store': LogValue.name(_UpdateStore.googlePlay)},
        error: e,
        stackTrace: st,
      );
      if (ref.mounted) state = state.copyWith(error: e.toString());
      return UpdatePageLaunchResult.failed;
    }
  }

  /// Open the website download page for direct packages.
  Future<UpdatePageLaunchResult> openDirectDownloadPage() async {
    state = state.copyWith(clearError: true);
    try {
      await _service.openDirectDownloadPage();
      return UpdatePageLaunchResult.opened;
    } catch (e, st) {
      AppLogger.instance.event(
        LogEvents.settingsUpdateStoreOpenFailed,
        fields: {'store': LogValue.token('website')},
        error: e,
        stackTrace: st,
      );
      if (ref.mounted) state = state.copyWith(error: e.toString());
      return UpdatePageLaunchResult.failed;
    }
  }

  /// Skip this version
  Future<void> skipVersion({UpdateState? presented}) async {
    if (!_matchesReturnOffer(presented)) return;
    if (state.playAction != null &&
        (state.isDownloading ||
            state.playAction == PlayUpdateAction.restart ||
            state.playAction == PlayUpdateAction.immediate)) {
      return;
    }
    final version = state.lastResult?.skipIdentity ?? state.updateInfo?.version;
    if (version == null) return;

    await _service.skipVersion(version);
    if (!ref.mounted || !_matchesReturnOffer(presented)) return;

    // Clear the update notification
    state = state.copyWith(
      lastResult: UpdateCheckResult.noUpdate(
        currentVersion: state.lastResult?.currentVersion ?? '',
        currentBuildNumber: state.lastResult?.currentBuildNumber ?? 0,
      ),
    );
  }

  /// Clear any errors
  void clearError() {
    state = state.copyWith(clearError: true);
  }

  /// Records the Later tap and dismisses the current offer.
  void dismissForLater({UpdateState? presented}) {
    if (!_matchesReturnOffer(presented)) return;
    _lastLaterTap = DateTime.now();
    _deferredDirectRelease = state.hasUpdate && !state.isForced
        ? _androidRelease(state.lastResult)
        : null;
    dismiss();
  }

  bool _matchesReturnOffer(UpdateState? presented) =>
      presented == null ||
      (state.hasUpdate &&
          !state.isForced &&
          _androidRelease(state.lastResult) ==
              _androidRelease(presented.lastResult));

  static (String?, int?) _androidRelease(UpdateCheckResult? result) =>
      (result?.updateInfo?.androidVersion, result?.latestBuildCode);

  /// Dismiss update notification without skipping
  void dismiss() {
    if (state.playAction != null &&
        (state.isDownloading || state.playAction == PlayUpdateAction.restart)) {
      return;
    }
    state = state.copyWith(
      lastResult: state.lastResult != null
          ? UpdateCheckResult.noUpdate(
              currentVersion: state.lastResult!.currentVersion,
              currentBuildNumber: state.lastResult!.currentBuildNumber,
            )
          : null,
    );
  }
}

/// Provider for update state
final updateNotifierProvider = NotifierProvider<UpdateNotifier, UpdateState>(
  UpdateNotifier.new,
);

/// Provider that automatically checks for updates on app start (once per session)
final autoUpdateCheckProvider = FutureProvider<void>((ref) async {
  // Only on Windows and Android
  if (!Platform.isWindows && !Platform.isAndroid) return;

  // Wait a bit after app start to not slow down startup
  await Future.delayed(const Duration(seconds: 5));

  // Trigger an update check
  await ref.read(updateNotifierProvider.notifier).checkForUpdates();
});
