// SPDX-License-Identifier: MIT
import '../../core/network/http_client_factory.dart';
import '../../core/config/backend_build_profile.dart';

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:uuid/uuid.dart';

import '../../core/async/bounded.dart';
import '../../core/errors/exceptions.dart';
import '../../core/config/app_config.dart';
import '../../core/config/play_store_config.dart';
import '../../core/config/store_config.dart';
import '../../core/utils/log_ref.dart';
import '../analytics/sentry_service.dart';
import '../api/api_logging_interceptor.dart';
import '../logging/app_logger.dart';
import '../logging/failure_diagnosis.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import 'installer_authenticity_verifier.dart';
import 'update_info.dart';
import 'play_update_port.dart';

part 'play_update_result.dart';

/// Checks store metadata or the signed direct-release manifest.
class AppUpdateService {
  static const String _lastCheckKey = 'last_update_check';
  static const String _skippedVersionKey = 'skipped_update_version';
  static final _automaticPlayStamps = Expando<_AutomaticPlayStamps>();

  /// Pinned update manifest endpoint. Redirects are rejected.
  static Uri get _manifestUri =>
      Uri.parse(BackendBuildProfile.selected.updateManifestUrl);
  static const String _manifestPublicKey = String.fromEnvironment(
    'UNBOUNDCHAT_UPDATE_MANIFEST_PUBLIC_KEY',
  );

  /// Minimum interval between automatic checks (1 hour)
  static const Duration _minCheckInterval = Duration(hours: 1);
  static final _checkTimeoutFallback = UpdateCheckResult.error(
    error: AppErrorCode.remoteOperationOutcomeUnknownUnclassified,
    currentVersion: '',
    currentBuildNumber: 0,
  );

  final PlayUpdatePort _playUpdates;
  final _automaticPlayReplies = Expando<bool>();
  Future<UpdateCheckResult>? _pendingCheck;
  bool _coldPlayStatusRead = false;
  final Dio _dio;
  final Duration _downloadDeadline;
  final UpdateManifestVerifier? _manifestVerifier;
  final bool Function() _isWindows;
  final bool Function() _isAndroid;
  final bool Function() _isStoreWindows;
  final bool Function() _isDirectAndroid;
  final InstallerAuthenticityVerifier _installerVerifier;
  final Future<Directory> Function() _temporaryDirectory;
  final Future<void> Function(String, List<String>) _processLauncher;
  final Future<void> Function(Duration) _delay;
  final Future<void> Function() _exitApp;
  final Future<bool> Function(Uri) _directDownloadLauncher;

  AppUpdateService({
    PlayUpdatePort? playUpdates,
    Dio? dio,
    HttpClientFactory httpClientFactory = createHttpClient,
    Duration downloadDeadline = const Duration(minutes: 10),
    UpdateManifestVerifier? manifestVerifier,
    bool Function()? isWindows,
    bool Function()? isAndroid,
    bool Function()? isStoreWindows,
    bool Function()? isDirectAndroid,
    InstallerAuthenticityVerifier? installerVerifier,
    Future<Directory> Function()? temporaryDirectory,
    Future<void> Function(String, List<String>)? processLauncher,
    Future<void> Function(Duration)? delay,
    Future<void> Function()? exitApp,
    Future<bool> Function(Uri)? directDownloadLauncher,
  }) : _playUpdates = playUpdates ?? const NativePlayUpdatePort(),
       _dio = dio ?? httpClientFactory(),
       _downloadDeadline = downloadDeadline,
       _manifestVerifier =
           manifestVerifier ?? _defaultManifestVerifier(_manifestPublicKey),
       _isWindows = isWindows ?? _platformIsWindows,
       _isAndroid = isAndroid ?? _platformIsAndroid,
       _isStoreWindows = isStoreWindows ?? (() => StoreConfig.isStoreVersion),
       _isDirectAndroid = isDirectAndroid ?? _directAndroidBuild,
       _installerVerifier =
           installerVerifier ?? WindowsInstallerAuthenticityVerifier(),
       _temporaryDirectory = temporaryDirectory ?? getTemporaryDirectory,
       _processLauncher = processLauncher ?? _startDetachedProcess,
       _delay = delay ?? Future<void>.delayed,
       _exitApp = exitApp ?? SentryService.flushAndExit,
       _directDownloadLauncher =
           directDownloadLauncher ?? _launchDirectDownloadPage {
    ApiLoggingInterceptor.attachTo(_dio);
  }

  /// Whether this APK was built for direct website distribution.
  bool get isDirectAndroidBuild => _isAndroid() && _isDirectAndroid();

  /// Whether this platform supports the existing update UI.
  bool get supportsUpdates =>
      !AppConfig.kIsFoss && (_isWindows() || _isAndroid());

  /// Primes eligibility for Home's Android return check.
  /// A null future means this build cannot enter the return path.
  Future<bool>? readReturnEligibility() {
    if (!_isAndroid() ||
        AppConfig.kIsFoss ||
        BackendBuildProfile.selected.updateManifestUrl.isEmpty) {
      return null;
    }
    return _isDirectAndroid() ? Future.value(true) : _readPlayInstaller();
  }

  Future<bool> _readPlayInstaller() async {
    try {
      return (await PackageInfo.fromPlatform()).installerStore ==
          'com.android.vending';
    } catch (error) {
      AppLogger.instance.event(
        LogEvents.settingsUpdateCheckDegraded,
        fields: {
          'operation': LogValue.token('play_return_installer'),
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
        },
      );
      return false;
    }
  }

  /// One shared, bounded check also prevents two startup callers racing.
  Future<UpdateCheckResult> checkForUpdates({
    bool force = false,
    bool playEntry = false,
  }) {
    if (!_isAndroid() || _isDirectAndroid()) {
      return _checkForUpdates(force: force, playEntry: playEntry);
    }
    final pending = _pendingCheck;
    if (pending != null) return pending;
    var expired = false;
    var identifiedPlay = false;
    final lookupClock = Stopwatch()..start();
    final lookup =
        boundedOr<UpdateCheckResult>(
          _checkForUpdates(
            force: force,
            playEntry: playEntry,
            isExpired: () => expired,
            lookupClock: lookupClock,
            onPlayIdentified: force
                ? null
                : () {
                    if (!expired) identifiedPlay = true;
                  },
          ),
          fallback: _checkTimeoutFallback,
          within: const Duration(seconds: 25),
          onFailure: LogEvents.settingsUpdateCheckDegraded,
          fields: {'operation': LogValue.token('bounded_update_check')},
        ).whenComplete(() {
          // The source can still be running when the outer bound has timed out.
          expired = true;
          lookupClock.stop();
          _pendingCheck = null;
        });
    final check = force
        ? lookup
        : lookup.then(
            (result) =>
                identifiedPlay ? _markAutomaticPlayReply(result) : result,
          );
    _pendingCheck = check;
    return check;
  }

  /// Each waiter can read the proof for the exact reply it received.
  bool isAutomaticPlayReply(UpdateCheckResult result) =>
      _automaticPlayReplies[result] == true;

  UpdateCheckResult _markAutomaticPlayReply(UpdateCheckResult result) {
    // The shared fallback can also be returned by unclassified checks.
    final reply = identical(result, _checkTimeoutFallback)
        ? UpdateCheckResult.error(
            error: result.error!,
            currentVersion: result.currentVersion,
            currentBuildNumber: result.currentBuildNumber,
          )
        : result;
    _automaticPlayReplies[reply] = true;
    return reply;
  }

  /// Check for updates
  /// Returns [UpdateCheckResult] with update info if available
  Future<UpdateCheckResult> _checkForUpdates({
    bool force = false,
    bool playEntry = false,
    bool Function()? isExpired,
    Stopwatch? lookupClock,
    void Function()? onPlayIdentified,
  }) async {
    if (AppConfig.kIsFoss ||
        BackendBuildProfile.selected.updateManifestUrl.isEmpty) {
      return UpdateCheckResult.noUpdate(
        currentVersion: '0.0.0',
        currentBuildNumber: 0,
      );
    }
    final isWindows = _isWindows();
    final isAndroid = _isAndroid();
    final directAndroid = isAndroid && _isDirectAndroid();

    // Only check on Windows and Android
    if (!isWindows && !isAndroid) {
      return UpdateCheckResult.noUpdate(
        currentVersion: '0.0.0',
        currentBuildNumber: 0,
      );
    }

    Future<StoreUpdate?>? playRead;
    PackageInfo? package;
    try {
      // Get current app version
      final packageInfo = package = await PackageInfo.fromPlatform();
      final currentVersion = packageInfo.version;
      final currentBuildNumber = int.tryParse(packageInfo.buildNumber) ?? 0;

      if ((isWindows || directAndroid) && _manifestVerifier == null) {
        AppLogger.instance.event(
          LogEvents.uiUpdateCheckTrace,
          fields: {'reason': LogValue.token('manifest_verifier_absent')},
        );
        return UpdateCheckResult.noUpdate(
          currentVersion: currentVersion,
          currentBuildNumber: currentBuildNumber,
        );
      }

      final canReadPlay =
          isAndroid &&
          !directAndroid &&
          packageInfo.installerStore == 'com.android.vending';
      if (canReadPlay) onPlayIdentified?.call();
      // Check if we should skip this check (rate limiting)
      if (!force && !await _shouldCheck()) {
        if (canReadPlay &&
            hasLeasedPlayUpdates &&
            !_coldPlayStatusRead &&
            !(isExpired?.call() ?? false)) {
          _coldPlayStatusRead = true;
          final status = await reconcilePlayUpdate();
          final work = status.operation;
          final action = playActionForWork(work);
          if (action != null && !(isExpired?.call() ?? false)) {
            return playWorkOffer(
              work!,
              action,
              currentVersion: currentVersion,
              currentBuildNumber: currentBuildNumber,
              statusUnknown: status.status != PlatformStatus.ok,
            );
          }
        }
        // A start-up or return check of a Play or direct APK build is not
        // held back; the direct stamp is written only after the manifest read.
        if (!playEntry || !(canReadPlay || directAndroid)) {
          return _rateLimited(currentVersion, currentBuildNumber);
        }
      }

      if (!force && canReadPlay) return _autoPlay(packageInfo, lookupClock);
      if (isAndroid && !directAndroid) await _saveLastCheckTime();

      if (isExpired?.call() ?? false) return _checkTimeoutFallback;
      if (canReadPlay) {
        _coldPlayStatusRead = true;
        playRead = selectPlayUpdate();
      }

      final cancelManifest = canReadPlay ? CancelToken() : null;
      final manifest = _readUpdateManifest(
        currentVersion,
        signedRequired: isWindows || directAndroid,
        cancelToken: cancelManifest,
      );
      final manifestBudget =
          const Duration(seconds: 20) - (lookupClock?.elapsed ?? Duration.zero);
      final updateInfo = cancelManifest == null
          ? await manifest
          : await manifest.timeout(
              manifestBudget.isNegative ? Duration.zero : manifestBudget,
              onTimeout: () {
                cancelManifest.cancel();
                throw TimeoutException('Play release metadata deadline');
              },
            );

      if (directAndroid && !updateInfo.hasVerifiedAndroidArtifact) {
        throw const UpdateManifestException('update_manifest_payload_invalid');
      }
      if (!isAndroid || directAndroid) await _saveLastCheckTime();
      if (isWindows && !updateInfo.windowsUpdateEnabled) {
        AppLogger.instance.event(
          LogEvents.uiUpdateCheckObserved,
          fields: {'result': LogValue.token('windows_direct_disabled')},
        );
        return UpdateCheckResult.noUpdate(
          currentVersion: currentVersion,
          currentBuildNumber: currentBuildNumber,
        );
      }

      final (latestVersion, latestBuild, isNewer, manifestForced) = _versions(
        updateInfo,
        isAndroid,
        currentVersion,
        currentBuildNumber,
      );
      if (isExpired?.call() ?? false) return _checkTimeoutFallback;
      final play = await playRead;
      if (isExpired?.call() ?? false) return _checkTimeoutFallback;
      final playAction = playActionFor(play, forced: manifestForced);
      final playStatusUnknown =
          canReadPlay &&
          hasLeasedPlayUpdates &&
          (play?.availabilityKnown != true ||
              play?.operationStatusKnown != true);
      // Play rollout codes can differ from the manifest's latest build.
      final latestBuildCode = _code(play, playAction, latestBuild);
      final behindCount = latestBuildCode == null
          ? null
          : latestBuildCode - currentBuildNumber;
      if (play != null &&
          play.availabilityKnown &&
          !play.available &&
          !play.inProgress &&
          playAction == null) {
        _logNoPlayUpdate();
        return UpdateCheckResult.noUpdate(
          currentVersion: currentVersion,
          currentBuildNumber: currentBuildNumber,
        );
      }
      if (!isNewer && playAction == null) {
        AppLogger.instance.event(
          LogEvents.uiUpdateCheckObserved,
          fields: {
            'result': LogValue.token('current'),
            if (playRead == null) ...{
              'currentVersion': LogValue.token(currentVersion),
              'currentBuild': LogValue.count(currentBuildNumber),
              'latestVersion': LogValue.token(latestVersion),
              'latestBuild': LogValue.count(latestBuild),
            },
            if (behindCount != null) 'behindCount': LogValue.count(behindCount),
          },
        );
        return UpdateCheckResult.noUpdate(
          currentVersion: currentVersion,
          currentBuildNumber: currentBuildNumber,
        );
      }

      final playSkipIdentity = _skipIdentity(playAction, play);

      // Store minimums and a downloaded package must not be hidden by Skip.
      final mustOfferPlayUpdate =
          isAndroid &&
          !directAndroid &&
          (manifestForced ||
              playAction == PlayUpdateAction.immediate ||
              playAction == PlayUpdateAction.restart);
      if (!force &&
          !manifestForced &&
          !mustOfferPlayUpdate &&
          await _isVersionSkipped(playSkipIdentity ?? latestVersion)) {
        _logSkipped(playRead, latestVersion);
        return UpdateCheckResult.noUpdate(
          currentVersion: currentVersion,
          currentBuildNumber: currentBuildNumber,
        );
      }

      // Check if this is a forced update (using platform-specific minVersion)
      final isForced = manifestForced;

      AppLogger.instance.event(
        LogEvents.uiUpdateCheckObserved,
        fields: {
          'result': LogValue.token('available'),
          if (playRead == null) 'latestVersion': LogValue.token(latestVersion),
          if (playRead == null && latestBuildCode != null)
            'latestBuild': LogValue.count(latestBuildCode),
          if (behindCount != null) 'behindCount': LogValue.count(behindCount),
          'forced': LogValue.flag(isForced),
          if (playAction != null) 'mode': LogValue.name(playAction),
        },
      );

      return UpdateCheckResult.available(
        updateInfo: playAction != null && latestBuildCode != latestBuild
            ? UpdateInfo.playCompatibility(currentVersion, currentBuildNumber)
            : updateInfo,
        currentVersion: currentVersion,
        currentBuildNumber: currentBuildNumber,
        isForced: isForced,
        playAction: playAction,
        playOperation: play?.operation,
        playStatusUnknown: playStatusUnknown,
        skipIdentity: playSkipIdentity,
        latestBuildCode: latestBuildCode,
      );
    } catch (e, stackTrace) {
      if (isExpired?.call() ?? false) return _checkTimeoutFallback;
      final timedOut = _manifestTimedOut(e);
      AppLogger.instance.event(
        timedOut
            ? LogEvents.settingsUpdateCheckDegraded
            : LogEvents.uiUpdateCheckFailed,
        fields: {
          'operation': LogValue.token('manifest_check'),
          'timedOut': LogValue.flag(timedOut),
        },
        error: playRead == null ? e : null,
        stackTrace: playRead == null ? stackTrace : null,
        localErrorDetail: playRead == null,
      );

      final play = await playRead;
      if (isExpired?.call() ?? false) return _checkTimeoutFallback;
      final packageInfo = package ?? await PackageInfo.fromPlatform();
      final build = int.tryParse(packageInfo.buildNumber) ?? 0;
      final action = playActionFor(play, forced: false);
      if (action != null) {
        final code = play?.operation?.versionCode ?? play?.versionCode;
        final identity = code == null ? null : 'play_$code';
        if (!force &&
            action == PlayUpdateAction.flexible &&
            identity != null &&
            await _isVersionSkipped(identity)) {
          return UpdateCheckResult.noUpdate(
            currentVersion: packageInfo.version,
            currentBuildNumber: build,
          );
        }
        return UpdateCheckResult.available(
          updateInfo: UpdateInfo.playCompatibility(packageInfo.version, build),
          currentVersion: packageInfo.version,
          currentBuildNumber: build,
          playAction: action,
          playOperation: play?.operation,
          playStatusUnknown:
              hasLeasedPlayUpdates && play?.operationStatusKnown != true,
          latestBuildCode: code,
          skipIdentity: identity,
        );
      }
      return UpdateCheckResult.error(
        error: playRead == null
            ? e.toString()
            : AppErrorCode.updateManifestFailureUnclassified,
        currentVersion: packageInfo.version,
        currentBuildNumber: build,
      );
    }
  }

  (String, int, bool, bool) _versions(
    UpdateInfo updateInfo,
    bool isAndroid,
    String currentVersion,
    int currentBuildNumber,
  ) {
    // Compare versions (using platform-specific fields)
    final latestVersion = isAndroid
        ? (updateInfo.androidVersion ?? updateInfo.version)
        : updateInfo.version;
    final latestBuild = isAndroid
        ? (updateInfo.androidBuildNumber ?? updateInfo.buildNumber)
        : updateInfo.buildNumber;
    final minVersion = isAndroid
        ? updateInfo.androidMinVersion
        : updateInfo.minVersion;
    final isNewer = _isNewerVersion(
      current: currentVersion,
      latest: latestVersion,
      currentBuild: currentBuildNumber,
      latestBuild: latestBuild,
    );

    final manifestForced =
        minVersion != null && _isVersionBelow(currentVersion, minVersion);
    return (latestVersion, latestBuild, isNewer, manifestForced);
  }

  UpdateCheckResult _rateLimited(
    String currentVersion,
    int currentBuildNumber,
  ) {
    AppLogger.instance.event(
      LogEvents.uiUpdateCheckTrace,
      fields: {'reason': LogValue.token('rate_limited')},
    );
    return UpdateCheckResult.noUpdate(
      currentVersion: currentVersion,
      currentBuildNumber: currentBuildNumber,
    );
  }

  void _logSkipped(Future<StoreUpdate?>? playRead, String latestVersion) {
    AppLogger.instance.event(
      LogEvents.uiUpdateCheckObserved,
      fields: {
        'result': LogValue.token('user_skipped'),
        if (playRead == null) 'latestVersion': LogValue.token(latestVersion),
      },
    );
  }

  void _logNoPlayUpdate() {
    AppLogger.instance.event(
      LogEvents.uiUpdateCheckObserved,
      fields: {'result': LogValue.token('play_no_update')},
    );
  }

  bool _manifestTimedOut(Object e) =>
      e is TimeoutException ||
      (e is DioException &&
          {
            DioExceptionType.connectionTimeout,
            DioExceptionType.sendTimeout,
            DioExceptionType.receiveTimeout,
          }.contains(e.type));

  // Automatic Play checks own their stamp after result classification.
  Future<UpdateCheckResult> _autoPlay(
    PackageInfo package,
    Stopwatch? lookupClock,
  ) async {
    if (lookupClock?.isRunning == false) return _checkTimeoutFallback;
    _coldPlayStatusRead = true;
    final playRead = selectPlayUpdate();
    final currentVersion = package.version;
    final currentBuild = int.tryParse(package.buildNumber) ?? 0;
    final cancelManifest = CancelToken();
    try {
      final manifest = _readUpdateManifest(
        currentVersion,
        signedRequired: false,
        cancelToken: cancelManifest,
      );
      final manifestBudget =
          const Duration(seconds: 20) - (lookupClock?.elapsed ?? Duration.zero);
      final updateInfo = await manifest.timeout(
        manifestBudget.isNegative ? Duration.zero : manifestBudget,
        onTimeout: () {
          cancelManifest.cancel();
          throw TimeoutException('Play release metadata deadline');
        },
      );
      if (lookupClock?.isRunning == false) return _checkTimeoutFallback;
      final play = await playRead;
      if (lookupClock?.isRunning == false) return _checkTimeoutFallback;
      return await _settleAutomaticPlay(
        updateInfo,
        play,
        currentVersion,
        currentBuild,
        lookupClock,
      );
    } catch (error) {
      if (lookupClock?.isRunning == false) return _checkTimeoutFallback;
      final timedOut =
          error is TimeoutException ||
          (error is DioException &&
              {
                DioExceptionType.connectionTimeout,
                DioExceptionType.sendTimeout,
                DioExceptionType.receiveTimeout,
              }.contains(error.type));
      AppLogger.instance.event(
        timedOut
            ? LogEvents.settingsUpdateCheckDegraded
            : LogEvents.uiUpdateCheckFailed,
        fields: {
          'operation': LogValue.token('manifest_check'),
          'timedOut': LogValue.flag(timedOut),
        },
        localErrorDetail: false,
      );

      final play = await playRead;
      if (lookupClock?.isRunning == false) return _checkTimeoutFallback;
      final action = playActionFor(play, forced: false);
      if (action == null) {
        return UpdateCheckResult.error(
          error: AppErrorCode.updateManifestFailureUnclassified,
          currentVersion: currentVersion,
          currentBuildNumber: currentBuild,
        );
      }
      final code = play?.operation?.versionCode ?? play?.versionCode;
      final identity = code == null ? null : 'play_$code';
      final skipped =
          action == PlayUpdateAction.flexible &&
          identity != null &&
          await _isVersionSkipped(identity);
      if (!await _finishAutomaticPlay(lookupClock, _hasKnownPlayOffer(play!))) {
        return _checkTimeoutFallback;
      }
      if (skipped) {
        return UpdateCheckResult.noUpdate(
          currentVersion: currentVersion,
          currentBuildNumber: currentBuild,
        );
      }
      return UpdateCheckResult.available(
        updateInfo: UpdateInfo.playCompatibility(currentVersion, currentBuild),
        currentVersion: currentVersion,
        currentBuildNumber: currentBuild,
        playAction: action,
        playOperation: play.operation,
        playStatusUnknown: hasLeasedPlayUpdates && !play.operationStatusKnown,
        latestBuildCode: code,
        skipIdentity: identity,
      );
    }
  }

  Future<UpdateCheckResult> _settleAutomaticPlay(
    UpdateInfo updateInfo,
    StoreUpdate? play,
    String currentVersion,
    int currentBuild,
    Stopwatch? lookupClock,
  ) async {
    final latestVersion = updateInfo.androidVersion ?? updateInfo.version;
    final latestBuild = updateInfo.androidBuildNumber ?? updateInfo.buildNumber;
    final minVersion = updateInfo.androidMinVersion;
    final isNewer = _isNewerVersion(
      current: currentVersion,
      latest: latestVersion,
      currentBuild: currentBuild,
      latestBuild: latestBuild,
    );

    final manifestForced =
        minVersion != null && _isVersionBelow(currentVersion, minVersion);
    final action = playActionFor(play, forced: manifestForced);
    final playStatusUnknown =
        hasLeasedPlayUpdates &&
        (play?.availabilityKnown != true || play?.operationStatusKnown != true);
    final latestBuildCode =
        play != null && (play.available || play.inProgress || action != null)
        ? (action == PlayUpdateAction.restart
              ? play.operation?.versionCode ?? play.versionCode
              : play.versionCode)
        : latestBuild;
    final behindCount = latestBuildCode == null
        ? null
        : latestBuildCode - currentBuild;

    final playNoUpdate =
        play != null &&
        play.availabilityKnown &&
        !play.available &&
        !play.inProgress &&
        action == null;
    final current = !isNewer && action == null;
    final skipIdentity = action != null && play?.versionCode != null
        ? 'play_${play!.versionCode}'
        : null;
    final skipped =
        !playNoUpdate &&
        !current &&
        !manifestForced &&
        action != PlayUpdateAction.immediate &&
        action != PlayUpdateAction.restart &&
        await _isVersionSkipped(skipIdentity ?? latestVersion);
    final known = playNoUpdate || (play != null && _hasKnownPlayOffer(play));
    if (!await _finishAutomaticPlay(lookupClock, known)) {
      return _checkTimeoutFallback;
    }

    if (playNoUpdate || current || skipped) {
      if (playNoUpdate) {
        AppLogger.instance.event(
          LogEvents.uiUpdateCheckObserved,
          fields: {'result': LogValue.token('play_no_update')},
        );
      } else if (skipped) {
        AppLogger.instance.event(
          LogEvents.uiUpdateCheckObserved,
          fields: {
            'result': LogValue.token('user_skipped'),
            if (current && behindCount != null)
              'behindCount': LogValue.count(behindCount),
          },
        );
      } else {
        AppLogger.instance.event(
          LogEvents.uiUpdateCheckObserved,
          fields: {
            'result': LogValue.token('current'),
            if (behindCount != null) 'behindCount': LogValue.count(behindCount),
          },
        );
      }
      return UpdateCheckResult.noUpdate(
        currentVersion: currentVersion,
        currentBuildNumber: currentBuild,
      );
    }

    AppLogger.instance.event(
      LogEvents.uiUpdateCheckObserved,
      fields: {
        'result': LogValue.token('available'),
        if (behindCount != null) 'behindCount': LogValue.count(behindCount),
        'forced': LogValue.flag(manifestForced),
        if (action != null) 'mode': LogValue.name(action),
      },
    );
    return UpdateCheckResult.available(
      updateInfo: action != null && latestBuildCode != latestBuild
          ? UpdateInfo.playCompatibility(currentVersion, currentBuild)
          : updateInfo,
      currentVersion: currentVersion,
      currentBuildNumber: currentBuild,
      isForced: manifestForced,
      playAction: action,
      playOperation: play?.operation,
      playStatusUnknown: playStatusUnknown,
      skipIdentity: skipIdentity,
      latestBuildCode: latestBuildCode,
    );
  }

  // An actionable result can come from fresh availability or confirmed work.
  bool _hasKnownPlayOffer(StoreUpdate play) =>
      (play.availabilityKnown && (play.available || play.inProgress)) ||
      (play.operationStatusKnown &&
          (play.downloaded || playActionForWork(play.operation) != null));

  Future<bool> _finishAutomaticPlay(Stopwatch? lookupClock, bool known) async {
    // The pending-check owner stops this clock at the outer deadline.
    if (lookupClock?.isRunning == false) return false;
    if (!known) return true;

    bool saved;
    try {
      saved = await _saveLastCheckTime(automaticPlay: true);
      // log-hygiene: ignore settingsUpdateCheckDegraded (automatic_play_stamp) reports inside the deadline.
      // After the deadline, the check's bounded timeout error is the report.
    } on Object {
      saved = false;
    }
    if (lookupClock?.isRunning == false) return false;
    if (!saved) {
      AppLogger.instance.event(
        LogEvents.settingsUpdateCheckDegraded,
        fields: {'operation': LogValue.token('automatic_play_stamp')},
      );
    }
    return true;
  }

  Future<UpdateInfo> _readUpdateManifest(
    String currentVersion, {
    required bool signedRequired,
    CancelToken? cancelToken,
  }) async {
    AppLogger.instance.event(
      LogEvents.uiUpdateCheckStarted,
      fields: {'source': LogValue.token('pinned_manifest')},
    );
    final response = await _dio.getUri(
      _manifestUri,
      cancelToken: cancelToken,
      options: Options(
        headers: {
          'Accept': 'application/json',
          'User-Agent': 'UnboundChat/$currentVersion',
        },
        receiveTimeout: const Duration(seconds: 10),
        sendTimeout: const Duration(seconds: 10),
        responseType: ResponseType.plain,
        followRedirects: false,
        validateStatus: (_) => true,
      ),
    );

    final statusCode = response.statusCode ?? 0;
    // Reject redirects before classifying failures from the pinned endpoint.
    if ((statusCode >= 300 && statusCode < 400) ||
        response.realUri != _manifestUri) {
      throw const UpdateManifestException('update_manifest_origin_invalid');
    }
    if (statusCode != 200) {
      throw UpdateManifestException(switch (statusCode) {
        429 => AppErrorCode.providerRateLimited,
        >= 500 && < 600 => AppErrorCode.providerServiceUnavailable,
        >= 400 && < 500 => AppErrorCode.providerInvalidRequest,
        _ => AppErrorCode.providerApiError,
      });
    }

    final data = _decodeManifest(response.data);
    if (signedRequired) {
      final verifier = _manifestVerifier;
      if (verifier == null) {
        throw const UpdateManifestException('update_manifest_key_missing');
      }
      return verifier.verifyAndParse(data);
    }
    return UpdateInfo.fromLegacyAndroidJson(data);
  }

  /// Reads a fresh Play selection with its own deadline.
  Future<StoreUpdate?> selectPlayUpdate() => boundedOr<StoreUpdate?>(
    Future.sync(_playUpdates.checkForUpdate),
    fallback: null,
    within: const Duration(seconds: 6),
    onFailure: LogEvents.settingsUpdateCheckDegraded,
    fields: {'operation': LogValue.token('play_check')},
  );

  /// Chooses a Play action from bounded store evidence.
  PlayUpdateAction? playActionFor(StoreUpdate? info, {required bool forced}) {
    if (info == null) return null;
    if (info.downloaded) return PlayUpdateAction.restart;
    final workAction = playActionForWork(info.operation);
    if (workAction != null) return workAction;
    final resumed = info.inProgress;
    if (!info.available && !resumed) return null;
    if (forced || info.priority >= 4 || resumed) {
      return info.immediateAllowed ? PlayUpdateAction.immediate : null;
    }
    return info.flexibleAllowed ? PlayUpdateAction.flexible : null;
  }

  /// Projects retained work through the existing Play dialog.
  PlayUpdateAction? playActionForWork(StoreUpdateOperation? work) =>
      switch (work?.phase) {
        StoreUpdatePhase.downloaded => PlayUpdateAction.restart,
        StoreUpdatePhase.consentPending ||
        StoreUpdatePhase.downloading ||
        StoreUpdatePhase.immediate ||
        StoreUpdatePhase.completing ||
        StoreUpdatePhase.installing =>
          work!.immediate
              ? PlayUpdateAction.immediate
              : PlayUpdateAction.flexible,
        StoreUpdatePhase.failed when work!.completionAttempt > 0 =>
          PlayUpdateAction.restart,
        _ => null,
      };

  /// Adopts device work independently of the manifest and the offer throttle.
  UpdateCheckResult playWorkOffer(
    StoreUpdateOperation work,
    PlayUpdateAction action, {
    required String currentVersion,
    required int currentBuildNumber,
    bool statusUnknown = false,
  }) => UpdateCheckResult.available(
    updateInfo: UpdateInfo.playCompatibility(
      currentVersion,
      currentBuildNumber,
    ),
    currentVersion: currentVersion,
    currentBuildNumber: currentBuildNumber,
    playAction: action,
    playOperation: work,
    playStatusUnknown: statusUnknown,
    latestBuildCode: work.versionCode,
    skipIdentity: work.versionCode == null ? null : 'play_${work.versionCode}',
  );

  LeasedUpdatePort? get _leased =>
      _playUpdates is NativePlayUpdatePort ? _playUpdates.leased : null;

  /// Whether the legacy dialog can use the native operation transport.
  bool get hasLeasedPlayUpdates => _leased != null;

  /// Starts consent with the selection from the current tap.
  Future<PlatformResult<StoreUpdateOperation>> launchPlayUpdate(
    String lease, {
    required bool immediate,
  }) => _playCommand(
    'play_consent',
    const Duration(seconds: 60),
    () => _leased!.launch(lease, immediate: immediate),
    workOf: (work) => work,
  );

  /// Downloads are observed independently of consent.
  Future<StoreUpdateOperation?> observePlayUpdate(String id) async =>
      (await _playCommand(
        'play_observe',
        const Duration(minutes: 15),
        () => _leased!.observe(id),
        workOf: (work) => work,
        id: id,
      )).value;

  /// Requests status or continuation for an existing Play operation.
  Future<StoreUpdateReconciliation> reconcilePlayUpdate({
    String? continuation,
  }) async {
    final result = await _playCommand(
      'play_status',
      const Duration(seconds: 6),
      () => _leased!.reconcile(continuation: continuation),
      workOf: (status) => status?.operation,
      statusOf: (status) => status.status,
      id: continuation,
    );
    return result.value ?? StoreUpdateReconciliation(status: result.status);
  }

  /// Completes a specific downloaded Play operation.
  Future<PlatformResult<StoreUpdateOperation>> restartPlayUpdate(String id) =>
      _playCommand(
        'play_restart',
        const Duration(seconds: 15),
        () => _leased!.restart(id),
        workOf: (work) => work,
        id: id,
      );

  Future<PlatformResult<T>> _playCommand<T>(
    String command,
    Duration within,
    Future<PlatformResult<T>> Function() invoke, {
    required StoreUpdateOperation? Function(T?) workOf,
    PlatformStatus Function(T)? statusOf,
    String? id,
  }) async {
    final elapsed = Stopwatch()..start();
    final fields = {
      'operation': LogValue.token(command),
      if (id != null) 'operationId': LogValue.ref(LogRef.uuid(id)),
      'commandId': LogValue.ref(LogRef.uuid(const Uuid().v4())),
    };
    AppLogger.instance.event(LogEvents.uiUpdateDownloadStarted, fields: fields);
    final result = await boundedOr<PlatformResult<T>?>(
      Future.sync(invoke),
      fallback: null,
      within: within,
      onFailure: LogEvents.settingsUpdateCheckDegraded,
      fields: fields,
    );
    if (result == null) {
      return PlatformResult<T>.withStatus(PlatformStatus.timedOut);
    }
    final value = result.value;
    final status = value == null
        ? result.status
        : statusOf?.call(value) ?? result.status;
    final work = workOf(value);
    final event = switch ((status, work?.phase)) {
      (PlatformStatus.ok, StoreUpdatePhase.declined) =>
        LogEvents.uiUpdateCheckObserved,
      (PlatformStatus.ok, StoreUpdatePhase.failed) =>
        LogEvents.uiUpdateDownloadFailed,
      (PlatformStatus.ok, _) => LogEvents.uiUpdateDownloadOk,
      (PlatformStatus.timedOut, _) =>
        LogEvents.performanceBoundedOperationTimedOut,
      _ => LogEvents.settingsUpdateCheckDegraded,
    };
    AppLogger.instance.event(
      event,
      fields: {
        ...fields,
        'result': LogValue.name(
          status == PlatformStatus.ok ? work?.phase ?? status : status,
        ),
        'elapsedMs': LogValue.elapsed(elapsed.elapsed),
      },
    );
    return result;
  }

  /// Starts Play's consent flow; flexible success means the download is ready.
  Future<PlayUpdateResult?> runPlayUpdate(PlayUpdateAction action) async {
    if (AppConfig.kIsFoss || action == PlayUpdateAction.restart) return null;
    AppLogger.instance.event(
      LogEvents.uiUpdateDownloadStarted,
      fields: {'mode': LogValue.name(action)},
    );
    final result = await boundedOr<PlayUpdateResult?>(
      Future.sync(
        action == PlayUpdateAction.immediate
            ? _playUpdates.performImmediateUpdate
            : _playUpdates.startFlexibleUpdate,
      ),
      fallback: null,
      within: const Duration(minutes: 15),
      onFailure: LogEvents.settingsUpdateCheckDegraded,
      fields: {
        'operation': LogValue.token('play_update'),
        'mode': LogValue.name(action),
      },
    );
    if (result != null) {
      AppLogger.instance.event(
        result == PlayUpdateResult.success
            ? LogEvents.uiUpdateDownloadOk
            : result == PlayUpdateResult.userDeniedUpdate
            ? LogEvents.uiUpdateCheckObserved
            : LogEvents.uiUpdateDownloadFailed,
        fields: {
          'mode': LogValue.name(action),
          'result': LogValue.name(result),
        },
      );
    }
    return result;
  }

  /// Installs only after the user chooses Restart.
  Future<bool> completePlayUpdate() => boundedOr<bool>(
    Future.sync(() async {
      if (AppConfig.kIsFoss) return false;
      await _playUpdates.completeFlexibleUpdate();
      return true;
    }),
    fallback: false,
    within: const Duration(seconds: 15),
    onFailure: LogEvents.settingsUpdateCheckDegraded,
    fields: {'operation': LogValue.token('play_restart')},
  );

  /// Download the update installer
  /// Returns an installer bound to its verified manifest.
  Future<VerifiedUpdateInstaller> downloadUpdate(
    UpdateInfo updateInfo, {
    void Function(int received, int total)? onProgress,
  }) async {
    if (AppConfig.kIsFoss) {
      throw StateError('Distributor owns FOSS updates');
    }
    if (_isWindows() && _isStoreWindows()) {
      throw const UpdateInstallerVerificationException(
        'installer_updates_disabled',
      );
    }
    if (!updateInfo.hasVerifiedWindowsArtifact) {
      throw const UpdateInstallerVerificationException(
        'installer_manifest_unverified',
      );
    }
    if (!updateInfo.canInstallWindowsUpdate) {
      throw const UpdateInstallerVerificationException(
        'installer_updates_disabled',
      );
    }

    Directory? updateDirectory;
    final cancellation = CancelToken();
    try {
      final temporaryDirectory = await _temporaryDirectory();
      updateDirectory = await temporaryDirectory.createTemp(
        'unboundchat-update-',
      );
      final filePath =
          '${updateDirectory.path}${Platform.pathSeparator}'
          'UnboundChat-${updateInfo.version}-Setup.exe';
      final downloadUri = Uri.parse(updateInfo.downloadUrl);

      AppLogger.instance.event(
        LogEvents.uiUpdateDownloadStarted,
        fields: {
          'version': LogValue.token(updateInfo.version),
          'build': LogValue.count(updateInfo.buildNumber),
        },
      );
      final clock = Stopwatch()..start();
      Future<T> withinDeadline<T>(Future<T> Function() action) {
        final remaining = _downloadDeadline - clock.elapsed;
        return bounded<T>(
          Future<T>.sync(() {
            if (remaining <= Duration.zero) {
              throw TimeoutException('Installer transfer deadline exceeded');
            }
            return action();
          }),
          within: remaining > Duration.zero ? remaining : Duration.zero,
          onTimeout: LogEvents.uiUpdateDownloadFailed,
        );
      }

      final response = await withinDeadline(
        () => _dio.getUri<ResponseBody>(
          downloadUri,
          cancelToken: cancellation,
          options: Options(
            responseType: ResponseType.stream,
            receiveTimeout: _downloadDeadline,
            headers: {'User-Agent': 'UnboundChat'},
            followRedirects: false,
            validateStatus: (_) => true,
          ),
        ),
      );
      final body = response.data!;
      final chunks = StreamIterator(body.stream);
      var transferComplete = false;
      try {
        if (response.statusCode != 200 || response.realUri != downloadUri) {
          throw const UpdateInstallerVerificationException(
            'installer_download_origin_invalid',
          );
        }
        final file = await File(filePath).open(mode: FileMode.write);
        try {
          var received = 0;
          while (await withinDeadline(chunks.moveNext)) {
            final chunk = chunks.current;
            // Reject the whole chunk before it can exceed the signed size.
            if (chunk.length > updateInfo.fileSize! - received) {
              throw const UpdateInstallerVerificationException(
                'installer_size_mismatch',
              );
            }
            // Wait for disk writes to settle before closing/removing the file.
            // The next network read uses the remaining total transfer budget.
            await file.writeFrom(chunk);
            received += chunk.length;
            onProgress?.call(received, updateInfo.fileSize!);
          }
          transferComplete = true;
        } finally {
          await file.close();
        }
      } finally {
        if (!transferComplete) cancellation.cancel();
        await chunks.cancel();
      }

      final installer = VerifiedUpdateInstaller(
        path: filePath,
        updateInfo: updateInfo,
      );
      await _installerVerifier.verify(installer);
      AppLogger.instance.event(
        LogEvents.uiUpdateDownloadOk,
        fields: {'verified': LogValue.flag(true)},
      );
      return installer;
    } catch (e, stackTrace) {
      cancellation.cancel();
      if (updateDirectory != null) {
        try {
          await updateDirectory.delete(recursive: true);
        } catch (cleanupError) {
          AppLogger.instance.event(
            LogEvents.uiUpdateCleanupDegraded,
            error: cleanupError,
            localErrorDetail: true,
          );
        }
      }
      AppLogger.instance.event(
        failureIsTimedOut(e)
            ? LogEvents.performanceBoundedOperationTimedOut
            : LogEvents.uiUpdateDownloadFailed,
        fields: failureReasonFields(
          e,
          fallbackCode: AppErrorCode.updateInstallerVerificationUnclassified,
        ),
        error: e,
        stackTrace: stackTrace,
        localErrorDetail: true,
      );
      rethrow;
    }
  }

  /// Launch the downloaded installer and exit the app
  Future<void> launchInstaller(VerifiedUpdateInstaller installer) async {
    if (AppConfig.kIsFoss) return;
    try {
      // Recheck immediately before execution so a changed temp file is rejected.
      await _installerVerifier.verify(installer);
      AppLogger.instance.event(
        LogEvents.uiUpdateInstallerStarted,
        fields: {
          'version': LogValue.token(installer.updateInfo.version),
          'build': LogValue.count(installer.updateInfo.buildNumber),
        },
      );
      await _processLauncher(installer.path, const ['/CLOSEAPPLICATIONS']);
      await _delay(const Duration(seconds: 1));
      await _exitApp();
    } catch (e, stackTrace) {
      AppLogger.instance.event(
        LogEvents.uiUpdateInstallerFailed,
        error: e,
        stackTrace: stackTrace,
        localErrorDetail: true,
      );
      rethrow;
    }
  }

  /// Opens the Microsoft Store listing. UpdateNotifier owns the diagnostics.
  Future<void> openStorePage() async {
    final opened = await launchUrl(StoreConfig.storeUri);
    if (!opened) throw const _StoreLaunchRefused();
  }

  /// Open the Google Play Store page for updates (Android only)
  Future<void> openPlayStore() async {
    if (AppConfig.kIsFoss) return;
    try {
      AppLogger.instance.event(
        LogEvents.uiStoreLaunchStarted,
        fields: {'store': LogValue.token('play')},
      );
      // Try market:// URI first, fall back to web URL
      final launched = await launchUrl(
        PlayStoreConfig.storeUri,
        mode: LaunchMode.externalApplication,
      );
      if (!launched) {
        await launchUrl(
          PlayStoreConfig.storeWebUri,
          mode: LaunchMode.externalApplication,
        );
      }
    } catch (e, stackTrace) {
      AppLogger.instance.event(
        LogEvents.uiStoreLaunchFailed,
        fields: {'store': LogValue.token('play')},
        error: e,
        stackTrace: stackTrace,
        localErrorDetail: true,
      );
      rethrow;
    }
  }

  /// Opens the site's download section for direct Android and Windows builds.
  Future<void> openDirectDownloadPage() async {
    if (AppConfig.kIsFoss) return;
    final launched = await _directDownloadLauncher(
      Uri.parse(BackendBuildProfile.selected.downloadPageUrl),
    );
    if (!launched) {
      throw StateError('download_page_unavailable');
    }
  }

  /// Skip a specific version (user chose to skip this update)
  Future<void> skipVersion(String version) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_skippedVersionKey, version);
    AppLogger.instance.event(
      LogEvents.uiUpdateVersionSkippedObserved,
      fields: {'version': LogValue.token(version)},
    );
  }

  /// Clear skipped version
  Future<void> clearSkippedVersion() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_skippedVersionKey);
  }

  static UpdateManifestVerifier? _defaultManifestVerifier(String encodedKey) {
    if (encodedKey.isEmpty) return null;
    return UpdateManifestVerifier.fromBase64Url(encodedKey);
  }

  static bool _platformIsWindows() => Platform.isWindows;

  static bool _platformIsAndroid() => Platform.isAndroid;

  static bool _directAndroidBuild() =>
      const String.fromEnvironment('UNBOUND_UPDATE_SOURCE') == 'direct';

  static Future<bool> _launchDirectDownloadPage(Uri uri) =>
      launchUrl(uri, mode: LaunchMode.externalApplication);

  static Map<String, dynamic> _decodeManifest(Object? value) {
    final Object? decoded;
    if (value is String) {
      if (value.length > 64 * 1024) {
        throw const UpdateManifestException('update_manifest_too_large');
      }
      try {
        decoded = jsonDecode(value);
      } on FormatException {
        throw const UpdateManifestException('update_manifest_invalid');
      }
    } else {
      decoded = value;
    }
    if (decoded is! Map) {
      throw const UpdateManifestException('update_manifest_invalid');
    }
    try {
      return Map<String, dynamic>.from(decoded);
    } on TypeError {
      throw const UpdateManifestException('update_manifest_invalid');
    }
  }

  static Future<void> _startDetachedProcess(
    String executable,
    List<String> arguments,
  ) async {
    await Process.start(executable, arguments, mode: ProcessStartMode.detached);
  }

  /// Check if enough time has passed since last check
  Future<bool> _shouldCheck() async {
    final prefs = await SharedPreferences.getInstance();
    final cachedStamp = prefs.getInt(_lastCheckKey);
    final stamps = _trackedAutomaticPlayStamps(prefs, cachedStamp);
    final lastCheck = stamps == null ? cachedStamp : stamps.confirmedValue;
    if (lastCheck == null) return true;

    final lastCheckTime = DateTime.fromMillisecondsSinceEpoch(lastCheck);
    return DateTime.now().difference(lastCheckTime) >= _minCheckInterval;
  }

  _AutomaticPlayStamps? _trackedAutomaticPlayStamps(
    SharedPreferences prefs,
    int? cachedStamp,
  ) {
    // Clearing the preference also clears its automatic stamp history.
    if (cachedStamp == null) _automaticPlayStamps[prefs] = null;
    return _automaticPlayStamps[prefs];
  }

  /// Save the current time as last check time
  Future<bool> _saveLastCheckTime({bool automaticPlay = false}) async {
    final prefs = await SharedPreferences.getInstance();
    return _persistLastCheckTime(
      prefs,
      () => prefs.setInt(_lastCheckKey, DateTime.now().millisecondsSinceEpoch),
      automaticPlay: automaticPlay,
    );
  }

  Future<bool> _persistLastCheckTime(
    SharedPreferences prefs,
    Future<bool> Function() setCheckTimestamp, {
    required bool automaticPlay,
  }) {
    if (!automaticPlay) {
      // The legacy writer still takes effect in the cache at dispatch.
      _automaticPlayStamps[prefs] = null;
      return setCheckTimestamp();
    }

    final cachedStamp = prefs.getInt(_lastCheckKey);
    final stamps =
        _trackedAutomaticPlayStamps(prefs, cachedStamp) ??
        (_automaticPlayStamps[prefs] = _AutomaticPlayStamps(cachedStamp));
    final reply = setCheckTimestamp();
    // setInt updates its cache synchronously, before the platform replies.
    final attempt = _AutomaticPlayStamp(
      ++stamps.lastDispatch,
      prefs.getInt(_lastCheckKey)!,
    );
    return reply.then((saved) {
      if (saved && attempt.dispatch > (stamps.confirmed?.dispatch ?? 0)) {
        stamps.confirmed = attempt;
      }
      return saved;
    });
  }

  /// Check if a version was skipped by the user
  Future<bool> _isVersionSkipped(String version) async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(_skippedVersionKey) == version;
  }

  /// Compare two semantic versions
  /// Returns true if [latest] is newer than [current]
  bool _isNewerVersion({
    required String current,
    required String latest,
    required int currentBuild,
    required int latestBuild,
  }) {
    try {
      final currentParts = current.split('.').map(int.parse).toList();
      final latestParts = latest.split('.').map(int.parse).toList();

      // Pad with zeros if needed
      while (currentParts.length < 3) {
        currentParts.add(0);
      }
      while (latestParts.length < 3) {
        latestParts.add(0);
      }

      // Compare major.minor.patch
      for (int i = 0; i < 3; i++) {
        if (latestParts[i] > currentParts[i]) return true;
        if (latestParts[i] < currentParts[i]) return false;
      }

      // If versions are equal, compare build numbers
      return latestBuild > currentBuild;
    } catch (e) {
      AppLogger.instance.event(
        LogEvents.uiUpdateVersionComparisonDegraded,
        fields: {'operation': LogValue.token('parse')},
        error: e,
        localErrorDetail: true,
      );
      return false;
    }
  }

  /// Check if current version is below minimum version
  bool _isVersionBelow(String current, String minimum) {
    try {
      final currentParts = current.split('.').map(int.parse).toList();
      final minimumParts = minimum.split('.').map(int.parse).toList();

      // Pad with zeros if needed
      while (currentParts.length < 3) {
        currentParts.add(0);
      }
      while (minimumParts.length < 3) {
        minimumParts.add(0);
      }

      for (int i = 0; i < 3; i++) {
        if (currentParts[i] < minimumParts[i]) return true;
        if (currentParts[i] > minimumParts[i]) return false;
      }

      return false; // Equal versions
    } catch (e) {
      AppLogger.instance.event(
        LogEvents.uiUpdateVersionComparisonDegraded,
        fields: {'operation': LogValue.token('compare')},
        error: e,
        localErrorDetail: true,
      );
      return false;
    }
  }
}

final class _StoreLaunchRefused with LoggableError implements Exception {
  const _StoreLaunchRefused();

  @override
  String get errorCode => AppErrorCode.storeLaunchRefused;

  @override
  String toString() => errorCode;
}

final class _AutomaticPlayStamps {
  _AutomaticPlayStamps(this._initialValue);

  final int? _initialValue;
  int lastDispatch = 0;
  _AutomaticPlayStamp? confirmed;

  int? get confirmedValue => confirmed?.value ?? _initialValue;
}

final class _AutomaticPlayStamp {
  _AutomaticPlayStamp(this.dispatch, this.value);

  final int dispatch;
  final int value;
}
