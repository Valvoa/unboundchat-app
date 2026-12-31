// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:device_info_plus/device_info_plus.dart';
import 'package:flutter/foundation.dart' hide DiagnosticLevel;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:platform_api/diagnostic_projection.dart';
import 'package:unbound_platform/unbound_platform.dart';

import '../../core/async/bounded.dart';
import '../../core/config/crash_probe_config.dart';
import '../../core/config/interaction_budgets.dart';
import '../../core/errors/exceptions.dart';
import '../../core/utils/sensitive_data_redactor.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import 'analytics_providers.dart';
import 'analytics_service.dart';
import 'agent_tool_fault_event.dart';
import '../agent/trace/agent_tool_fault.dart';
import 'crash_report_classifier.dart';
import 'route_breadcrumbs.dart';
import 'sentry_config.dart';
import 'unclean_shutdown_marker.dart';

part 'sentry_consent_lifecycle.dart';

enum LegacyGuestMigrationOutcome { success, failed, degraded, fallback }

enum LegacyGuestMigrationAttempt { initial, retry }

/// Both the enable attempt and its joined denial failed. Values are retained
/// for classification by the caller and are never included in exception text.
final class TelemetryEnablementException implements Exception {
  const TelemetryEnablementException(this.enableFailure, this.denialFailure);
  final Object enableFailure;
  final Object denialFailure;
}

/// Owns crash-report consent and bounded early-error queues.
///
/// The selected platform port owns the SDK and its automatic hooks. Shared
/// classification and redaction rules keep private content out of reports.
class SentryService {
  SentryService({
    required AnalyticsService analytics,
    DiagnosticsSessionPort? diagnostics,
    @visibleForTesting bool crashProbeEnabled = CrashProbeConfig.isEnabled,
  }) : _diagnostics = diagnostics ?? platformDiagnostics,
       _analytics = analytics,
       _crashProbeEnabled = crashProbeEnabled {
    _removeConsentListener = _analytics.addConsentListener((enabled, _) {
      if (!enabled) _observeConsentCleanup(_withdrawConsent(shared: true));
    });
    if (_ownsCrashQueue) {
      _removeCrashQueueCleanup = _analytics.registerCrashQueueCleanup(
        _discardCrashQueue,
      );
    }
  }

  final AnalyticsService _analytics;
  final DiagnosticsSessionPort _diagnostics;

  /// Crash-probe builds deliberately crash to prove symbolication; their
  /// events must stay filterable apart from real production crashes.
  final bool _crashProbeEnabled;

  static Future<void>? _sdkOperations;
  static SentryService? _liveSdkOwner;
  late final void Function() _removeConsentListener;
  void Function()? _removeCrashQueueCleanup;
  int _consentRevision = 0;
  bool _disposed = false;
  Future<void>? _withdrawal;
  bool _initialized = false;
  bool _enabled = true;
  bool _initializationRejected = false;
  final List<_QueuedExceptionCapture> _pendingCaptures = [];
  int _droppedCaptureCount = 0;

  static const int _maxPendingCaptures = 32;
  static const String _legacyGuestMigrationEventName =
      'legacy_guest_migration_outcome';
  static final RegExp _errorCodePattern = RegExp(r'^[a-z][a-z0-9_]{0,79}$');
  static final RegExp _eventIdPattern = RegExp(r'^[a-z][a-z0-9_.]{0,95}$');
  static final RegExp _anonymousDeviceIdPattern = RegExp(
    r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$',
    caseSensitive: false,
  );
  static final RegExp _metadataValuePattern = RegExp(
    r'^[A-Za-z0-9][A-Za-z0-9_.+-]{0,79}$',
  );
  static const Set<String> _legacyGuestMigrationStages = {
    'validatingSource',
    'creatingRecoverySnapshot',
    'inspectingRecoverySnapshot',
    'verifyingEmptyTarget',
    'creatingPortableStage',
    'openingPortableStage',
    'preparingAttachmentFiles',
    'preparingAgentFiles',
    'preparingProjectFiles',
    'disablingImportedSync',
    'validatingPortableStage',
    'recheckingTarget',
    'preservingBuiltInPrompts',
    'validatingPreparedDatabase',
    'creatingTargetRollback',
    'copyingOwnedFiles',
    'markingSyncConfirmation',
    'replacingDatabaseFile',
    'persistingCompletion',
    'unknown',
  };

  /// Whether Sentry is configured and initialized
  bool get isActive =>
      !_disposed &&
      _initialized &&
      _enabled &&
      _analytics.isEnabled &&
      isSdkConfigured;

  /// Whether crash reporting is enabled by the user
  bool get isEnabled => !_disposed && _enabled && _analytics.isEnabled;

  @visibleForTesting
  int get pendingCaptureCountForTesting => _pendingCaptures.length;

  @visibleForTesting
  int get droppedCaptureCountForTesting => _droppedCaptureCount;

  @visibleForTesting
  bool get initializationRejectedForTesting => _initializationRejected;

  @protected
  bool get isSdkConfigured =>
      _diagnostics.supported && SentryConfig.isConfigured;

  /// Initialize Sentry. Must be called before runApp.
  ///
  /// Returns the [CrashReportingPort.initialize] app runner, which wraps runApp
  /// to capture Flutter framework errors automatically.
  ///
  /// Crash reporting is part of the same telemetry choice as anonymous usage
  /// analytics. [AnalyticsService.bootstrapAuth] resolves it, including the
  /// legacy crash-only refusal, before engagement, analytics or this SDK act.
  Future<void> initialize(PlatformAppRunner appRunner) async {
    final revision = _consentRevision;
    // Local recovery may have restored a refusal since that startup read.
    await _analytics.recheckStoredChoice();
    if (!_disposed && !_analytics.isEnabled && _ownsCrashQueue) {
      _observeConsentCleanup(_withdrawConsent(shared: true));
      final opening = appRunner();
      // A prior process may have stopped after saving no. Opening the app
      // never waits for disk cleanup. A fresh yes queues behind it.
      if (_analytics.hasSavedRefusal) {
        _observeConsentCleanup(_discardCrashQueue(prepareForOptIn: false));
      }
      await opening;
      return;
    }
    if (_consentRevision != revision || _disposed) {
      await appRunner();
      return;
    }
    _enabled = _analytics.isEnabled;
    await _initializeSdkPath(appRunner);
  }

  Future<void> _initializeSdkPath(PlatformAppRunner appRunner) {
    final revision = _consentRevision;
    return _serializeSdk(() => _initializeSdkPathOwned(appRunner, revision));
  }

  Future<void> _initializeSdkPathOwned(
    PlatformAppRunner appRunner,
    int revision,
  ) async {
    if (!_consentIsCurrent(revision) || _initialized) {
      await appRunner();
      return;
    }
    await _closeOtherSdkOwner();
    if (!_consentIsCurrent(revision)) {
      await appRunner();
      return;
    }
    if (!isSdkConfigured) {
      AppLogger.instance.event(
        LogEvents.analyticsSentryInitializationObserved,
        fields: {'result': LogValue.token('not_configured')},
      );
      _rejectPendingCaptures('not configured');
      appRunner();
      return;
    }

    if (!isEnabled) {
      AppLogger.instance.event(
        LogEvents.analyticsSentryInitializationObserved,
        fields: {'result': LogValue.token('disabled_by_preference')},
      );
      _rejectPendingCaptures('disabled by user');
      appRunner();
      return;
    }

    // Skip on emulators and test farms (e.g. Google Play pre-launch
    // testing) to avoid noise from non-real-user crashes. Verification
    // builds may re-enable emulator sessions via the compile-time
    // SENTRY_ALLOW_EMULATOR define; see SentryConfig.allowEmulatorSessions.
    if (Platform.isAndroid && !SentryConfig.allowEmulatorSessions) {
      try {
        final androidInfo = await DeviceInfoPlugin().androidInfo;
        if (!androidInfo.isPhysicalDevice) {
          AppLogger.instance.event(
            LogEvents.analyticsSentryInitializationObserved,
            fields: {'result': LogValue.token('non_physical_device')},
          );
          _rejectPendingCaptures('non-physical device');
          appRunner();
          return;
        }
      } catch (e) {
        // If check fails, proceed with Sentry init
      }
    }

    if (_analytics.androidCrashCache case final cache?) {
      try {
        await ensureAndroidAnrMarker(await cache);
      } catch (error) {
        AppLogger.instance.event(
          LogEvents.analyticsSentryInitializationDegraded,
          fields: {
            'phase': LogValue.token('anr_marker'),
            'errorRuntimeType': LogValue.errorType(error),
          },
        );
        _rejectPendingCaptures('ANR marker unavailable');
        await appRunner();
        return;
      }
    }

    if (!_consentIsCurrent(revision)) {
      await appRunner();
      return;
    }
    _liveSdkOwner = this;
    try {
      await initializeSdk(appRunner);
    } catch (error) {
      _initialized = false;
      _rejectPendingCaptures('initialization failed');
      rethrow;
    }

    if (!_consentIsCurrent(revision)) {
      await _closeOwnedSdk();
      return;
    }
    _initialized = true;
    _initializationRejected = false;

    await configureSdkContext(
      DiagnosticContext(deviceId: _anonymousDeviceId, replaceIdentity: true),
    );
    if (!_consentIsCurrent(revision)) {
      await _closeOwnedSdk();
      return;
    }
    final sessionId = AppLogger.instance.sessionId;
    if (sessionId != null) {
      setTag('session_id', sessionId);
    }
    if (_crashProbeEnabled) {
      setTag('crash_probe', 'true');
    }

    // Set app version tag
    try {
      final packageInfo = await PackageInfo.fromPlatform();
      if (!_consentIsCurrent(revision)) {
        await _closeOwnedSdk();
        return;
      }
      await configureSdkContext(
        DiagnosticContext(
          tags: {
            'app_version': packageInfo.version,
            'build_number': packageInfo.buildNumber,
            'platform': Platform.operatingSystem,
          },
        ),
      );
    } catch (e) {
      AppLogger.instance.event(
        LogEvents.analyticsSentryInitializationDegraded,
        fields: {'phase': LogValue.token('scope_tags')},
        error: e,
        localErrorDetail: true,
      );
    }

    if (!_consentIsCurrent(revision)) {
      await _closeOwnedSdk();
      return;
    }
    _drainPendingCaptures();
    AppLogger.instance.event(
      LogEvents.analyticsSentryInitializationObserved,
      fields: {'result': LogValue.token('initialized')},
    );
  }

  /// Shared privacy rules also govern errors captured by automatic SDK hooks.
  @visibleForTesting
  DiagnosticsPrivacyPolicy get privacyPolicy => DiagnosticsPrivacyPolicy(
    isEnabled: () => isEnabled,
    errorCode: (error) =>
        error is LoggableError ? _safeErrorCode(error.errorCode) : null,
    suppressionReason: CrashReportClassifier.suppressionReasonForTexts,
    redact: SensitiveDataRedactor.redact,
    routeToken: TelemetryBreadcrumbNormalizer.routeToken,
    sanitizeToolFault: AgentToolFaultEvent.scrub,
    sanitizeTag: _safeTagValue,
    breadcrumbCategory: _safeBreadcrumbCategory,
    breadcrumbType: _safeBreadcrumbType,
    scrubFailure: (payload, error) => AppLogger.instance.event(
      LogEvents.analyticsSentryScrubDegraded,
      fields: {'payload': LogValue.token(payload)},
      error: error,
      // Play marks failures from report preparation before SDK submission.
      localOnly: Zone.current[DiagnosticsPrivacyPolicy] == true,
    ),
  );

  /// Keeps verification crash sessions separate from production crashes.
  @visibleForTesting
  String get diagnosticsEnvironment => _crashProbeEnabled
      ? 'verification'
      : (kReleaseMode ? 'production' : 'debug');

  @protected
  Future<void> initializeSdk(PlatformAppRunner appRunner) =>
      _diagnostics.initialize(
        DiagnosticsConfiguration(
          endpoint: SentryConfig.dsn,
          consentGranted: isEnabled,
          environment: diagnosticsEnvironment,
          privacy: privacyPolicy,
          sampleRate: SentryConfig.sampleRate,
        ),
        appRunner,
      );

  @protected
  Future<void> closeSdk() => _diagnostics.close();

  @protected
  Future<String?> captureSdkException({
    required Object throwable,
    StackTrace? stackTrace,
    required DiagnosticContext context,
  }) => _diagnostics.captureException(
    throwable: throwable,
    stackTrace: stackTrace,
    context: context,
  );

  @protected
  Future<void> configureSdkContext(DiagnosticContext context) =>
      _diagnostics.updateContext(context);

  @protected
  Future<void> addSdkBreadcrumb(DiagnosticBreadcrumb breadcrumb) =>
      _diagnostics.recordBreadcrumb(breadcrumb);

  /// Applies shared consent to SDK lifetime, retaining native cleanup ownership.
  Future<void> setEnabled(bool enabled) => _setSdkConsent(enabled);

  /// Changes the one telemetry choice and completes with its full effect.
  Future<void> setTelemetryEnabled(bool enabled) =>
      saveTelemetryChoice(enabled).completion;

  /// Starts [setTelemetryEnabled]. Withdrawal starts every denial before
  /// either persistence or native cleanup can await and never rolls back on;
  /// it is acknowledged once saved and read back, while its tidy-up and
  /// native close may finish later.
  /// A yes is acknowledged once this device saved it, within the storage
  /// budget; its SDK start and enable report may finish later. A yes not
  /// acknowledged in time is retired: it rewrites no stored answer and
  /// nothing it saves later can enable reports.
  TelemetryOptIn saveTelemetryChoice(bool enabled) {
    if (!enabled) {
      final refusal = _analytics.optOut();
      final cleanup = setEnabled(false);
      return (
        acknowledged: refusal.acknowledged,
        completion: Future.wait<void>([refusal.completion, cleanup]),
      );
    }
    final attempt = _analytics.optIn(within: InteractionBudgets.storage);
    return (
      acknowledged: attempt.acknowledged,
      completion: _completeTelemetryOptIn(attempt),
    );
  }

  Future<void> _completeTelemetryOptIn(TelemetryOptInAttempt attempt) async {
    try {
      await attempt.acknowledged;
    } catch (error, stackTrace) {
      _logTelemetryEnableFailure(error);
      // The deadline already withdrew both transports synchronously.
      // Waiting for the blocked SDK queue here would defeat that deadline.
      if (error is TimeoutException) rethrow;
      await _refuseFailedTelemetryEnablement(error, stackTrace, saved: false);
    }
    try {
      await setEnabled(true);
    } catch (error, stackTrace) {
      _logTelemetryEnableFailure(error);
      // A later choice owns the stored answer and the SDK lifetime; the next
      // SDK start closes what this failed one left.
      if (!attempt.isCurrent()) rethrow;
      await _refuseFailedTelemetryEnablement(error, stackTrace, saved: true);
    }
    // A failed tidy-up is logged by the writer and is no refusal: its guard
    // stays, so without an earlier answer the next launch is off and asks.
    await attempt.completion;
  }

  void _logTelemetryEnableFailure(Object error) => AppLogger.instance.event(
    LogEvents.analyticsSentryInitializationDegraded,
    fields: {
      'phase': LogValue.token('telemetry_enable'),
      'errorRuntimeType': LogValue.errorType(error),
    },
  );

  /// A saved yes whose effect failed is withdrawn as a refusal. A yes never
  /// acknowledged is already retired and changed no stored answer.
  Future<Never> _refuseFailedTelemetryEnablement(
    Object error,
    StackTrace stackTrace, {
    required bool saved,
  }) async {
    // Start both denials before awaiting either actual persisted/native effect.
    final persistence = saved ? _analytics.setEnabled(false) : null;
    final cleanup = setEnabled(false);
    try {
      await Future.wait<void>([?persistence, cleanup]);
    } catch (denialError, denialStack) {
      AppLogger.instance.event(
        LogEvents.analyticsSentryInitializationDegraded,
        fields: {
          'phase': LogValue.token('telemetry_enable_denial'),
          'errorRuntimeType': LogValue.errorType(denialError),
        },
      );
      Error.throwWithStackTrace(
        TelemetryEnablementException(error, denialError),
        denialStack,
      );
    }
    Error.throwWithStackTrace(error, stackTrace);
  }

  /// Releases this facade while the process queue retains any live SDK debt.
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _removeConsentListener();
    _removeCrashQueueCleanup?.call();
    _observeConsentCleanup(_withdrawConsent());
  }

  /// Capture an exception as a fixed event name plus code-defined error type.
  ///
  /// The original exception text is never attached. A parsed stack remains
  /// useful for symbolication and is reduced to safe frame fields in
  /// [_scrubEvent] before transport.
  void captureException(
    Object error, [
    StackTrace? stackTrace,
    String? context,
  ]) {
    if (!isEnabled) {
      _rejectPendingCaptures('disabled by user');
      return;
    }
    final contextLabel =
        _safeTagValue('error_context', context ?? 'application_error') ??
        'application_error';
    if (!isActive) {
      if (!_initializationRejected) {
        _enqueueException(
          _QueuedExceptionCapture(
            contextLabel: contextLabel,
            error: error,
            stackTrace: stackTrace,
            timestamp: DateTime.now().toUtc(),
          ),
        );
      }
      return;
    }
    _captureExceptionNow(error, stackTrace, contextLabel: contextLabel);
  }

  /// Captures one content-free outcome for an automatic legacy Guest import.
  void captureLegacyGuestMigrationOutcome({
    required LegacyGuestMigrationOutcome outcome,
    required String stage,
    required String? sanitizedErrorType,
    required int schemaFrom,
    required int schemaTo,
    required int itemCount,
    required int elapsedMs,
    required LegacyGuestMigrationAttempt attempt,
  }) {
    if (!isActive) return;
    try {
      final errorType = sanitizedErrorType == null
          ? null
          : _safeMigrationErrorType(sanitizedErrorType);
      final safeStage = _safeMigrationStage(stage);
      final capture = captureReport(
        DiagnosticReport(
          message: _legacyGuestMigrationEventName,
          level: switch (outcome) {
            LegacyGuestMigrationOutcome.success => DiagnosticLevel.info,
            LegacyGuestMigrationOutcome.failed => DiagnosticLevel.error,
            LegacyGuestMigrationOutcome.degraded => DiagnosticLevel.warning,
            LegacyGuestMigrationOutcome.fallback => DiagnosticLevel.info,
          },
          fingerprint: [_legacyGuestMigrationEventName, outcome.name],
          tags: {
            'migration_outcome': outcome.name,
            'migration_stage': safeStage,
            'migration_error_type': ?errorType,
            'migration_schema_from': _nonNegative(schemaFrom).toString(),
            'migration_schema_to': _nonNegative(schemaTo).toString(),
            'migration_item_count': _nonNegative(itemCount).toString(),
            'migration_elapsed_ms': _nonNegative(elapsedMs).toString(),
            'migration_attempt': attempt.name,
          },
        ),
      );
      unawaited(
        capture.catchError((Object error, StackTrace stackTrace) {
          AppLogger.instance.event(
            LogEvents.analyticsSentryCaptureDegraded,
            fields: {'phase': LogValue.token('migration_outcome')},
            error: error,
            stackTrace: stackTrace,
          );
          return null;
        }),
      );
      // Telemetry must never change the migration result.
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.analyticsSentryCaptureDegraded,
        fields: {'phase': LogValue.token('migration_outcome')},
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  /// Sends the first device/day tool-fault sample chosen by the fault sink.
  Future<String?> captureAgentToolFault(AgentToolFault fault) async {
    if (!isActive) return null;
    return captureReport(AgentToolFaultEvent.fromFault(fault));
  }

  @protected
  Future<String?> captureReport(DiagnosticReport report) =>
      _diagnostics.captureReport(report);

  int _nonNegative(int value) => value < 0 ? 0 : value;

  void _captureExceptionNow(
    Object error,
    StackTrace? stackTrace, {
    required String contextLabel,
    int? captureDelayedMs,
  }) {
    final errorCode = error is LoggableError
        ? _safeErrorCode(error.errorCode)
        : null;
    unawaited(
      captureSdkException(
        throwable: error,
        stackTrace: stackTrace,
        context: DiagnosticContext(
          deviceId: _anonymousDeviceId,
          tags: {
            'error_context': contextLabel,
            'error_code': ?errorCode,
            if (captureDelayedMs != null)
              'capture_delayed_ms': captureDelayedMs.toString(),
          },
        ),
      ).catchError((Object error, StackTrace stackTrace) {
        AppLogger.instance.event(
          LogEvents.analyticsSentryCaptureDegraded,
          error: error,
        );
        return null;
      }),
    );
  }

  void _enqueueException(_QueuedExceptionCapture capture) {
    if (_pendingCaptures.length == _maxPendingCaptures) {
      _pendingCaptures.removeAt(0);
      _droppedCaptureCount++;
    }
    _pendingCaptures.add(capture);
  }

  void _drainPendingCaptures() {
    if (_pendingCaptures.isEmpty) return;
    final captures = List<_QueuedExceptionCapture>.of(_pendingCaptures);
    _pendingCaptures.clear();
    final now = DateTime.now().toUtc();
    for (final capture in captures) {
      final error = capture.error;
      if (error == null) continue;
      final elapsedMs = now.difference(capture.timestamp).inMilliseconds;
      final delayedMs = elapsedMs <= 0 ? 0 : (elapsedMs ~/ 1000) * 1000;
      _captureExceptionNow(
        error,
        capture.stackTrace,
        contextLabel: capture.contextLabel,
        captureDelayedMs: delayedMs,
      );
    }
  }

  void _rejectPendingCaptures(String reason) {
    final count = _pendingCaptures.length;
    _pendingCaptures.clear();
    _initializationRejected = true;
    AppLogger.instance.event(
      LogEvents.analyticsSentryCaptureQueueObserved,
      fields: {
        'reason': LogValue.token(reason),
        'pendingCount': LogValue.count(count),
      },
    );
  }

  String? _safeErrorCode(String? value) {
    if (value == null) return null;
    return _errorCodePattern.hasMatch(value) ? value : null;
  }

  String? get _anonymousDeviceId {
    if (!isEnabled) return null;
    final deviceId = _analytics.deviceId;
    if (deviceId == null || !_anonymousDeviceIdPattern.hasMatch(deviceId)) {
      return null;
    }
    return deviceId;
  }

  /// Set a persistent scope tag (attached to every future event).
  ///
  /// Useful for crash context like lifecycle state, sync state, etc.
  void setTag(String key, String value) {
    if (!isActive) return;
    final safeValue = _safeTagValue(key, value);
    if (safeValue == null) return;
    unawaited(configureSdkContext(DiagnosticContext(tags: {key: safeValue})));
  }

  static const _markerClearTimeout = Duration(seconds: 1);
  static const _localLogDrainTimeout = Duration(milliseconds: 500);
  static const _diagnosticsCloseTimeout = Duration(seconds: 2);

  /// Give the local file queue a bounded chance to finish before termination.
  ///
  /// A missed deadline is reported as [LogEvents.loggingExitDrainTimedOut].
  /// Callers drain before diagnostics close, so the report's remote send runs
  /// inside that close bound; nothing waits for it separately.
  static Future<void> drainLocalLogsForExit() {
    final logger = AppLogger.instance;
    return boundedOr<void>(
      waitForLogWritesBeforeExit(logger),
      fallback: null,
      within: _localLogDrainTimeout,
      onFailure: LogEvents.loggingExitDrainTimedOut,
      fields: {
        'budgetMs': LogValue.elapsed(_localLogDrainTimeout),
        'queuedBytes': LogValue.count(queuedLogBytes(logger)),
      },
    );
  }

  /// Flush buffered Sentry events and local log writes before process exit.
  ///
  /// Call this instead of `exit()` to ensure crash reports
  /// and breadcrumbs are delivered before process termination.
  static Future<void> flushAndExit([
    int exitCode = 0,
    @visibleForTesting void Function(int)? exitProcess,
  ]) async {
    await prepareDiagnosticsForExit();
    if (exitProcess != null) return exitProcess(exitCode);
    exit(exitCode);
  }

  /// Clear the shutdown marker and drain the local queue before closing
  /// diagnostics. Tray quit also runs this before native window teardown.
  static Future<void> prepareDiagnosticsForExit([
    CrashReportingPort? diagnostics,
  ]) async {
    try {
      await UncleanShutdownMarker(
        storage: SharedPreferencesUncleanShutdownMarkerStorage.load(),
      ).clearForCleanExit().timeout(_markerClearTimeout, onTimeout: () {});
      // ignore: empty_catches
    } catch (_) {
      // The marker is diagnostics: a failure to clear it costs one false
      // unclean-shutdown report on the next launch, which is strictly better
      // than delaying the user's exit. Logging here would race with
      // AppLogger teardown.
    }
    await drainLocalLogsForExit();
    try {
      await (diagnostics ?? platformDiagnostics).close().timeout(
        _diagnosticsCloseTimeout,
        onTimeout: () {},
      );
      // ignore: empty_catches
    } catch (_) {
      // Best-effort flush during exit — platformDiagnostics.close() can throw on
      // partial init, network failures, etc. Blocking exit on this would
      // strand the user; logging here would race with AppLogger teardown.
    }
  }

  void addBreadcrumb(
    String eventName, {
    String? category,
    String? type,
    Map<String, Object?>? data,
  }) {
    if (!isActive || !_eventIdPattern.hasMatch(eventName)) return;

    final projected = projectDiagnosticBreadcrumb(eventName, data ?? const {});
    unawaited(
      addSdkBreadcrumb(
        DiagnosticBreadcrumb(
          message: eventName,
          category: projected == null
              ? _safeBreadcrumbCategory(category)
              : projectDiagnosticCategory(category),
          type: projected == null
              ? _safeBreadcrumbType(type)
              : projectDiagnosticType(type),
          timestamp: DateTime.now().toUtc(),
          data:
              projected ??
              filterToolBreadcrumbFields(eventName, category, data),
        ),
      ).catchError((Object error, StackTrace stackTrace) {
        AppLogger.instance.event(
          LogEvents.analyticsSentryBreadcrumbDegraded,
          error: error,
          releaseVisible: true,
        );
      }),
    );
  }

  String _safeMigrationErrorType(String value) {
    return RegExp(r'^[A-Za-z_][A-Za-z0-9_.-]{0,79}$').hasMatch(value)
        ? value
        : 'ApplicationError';
  }

  String _safeMigrationStage(String value) {
    return _legacyGuestMigrationStages.contains(value) ? value : 'unknown';
  }

  String _safeBreadcrumbCategory(String? value) {
    const allowed = {
      'app',
      'app.lifecycle',
      'device.orientation',
      'http',
      'navigation',
      'ui.click',
      'ui.lifecycle',
    };
    return allowed.contains(value) ? value! : 'app';
  }

  String _safeBreadcrumbType(String? value) {
    const allowed = {'default', 'http', 'navigation', 'user'};
    return allowed.contains(value) ? value! : 'default';
  }

  String? _safeTagValue(String key, String value) {
    switch (key) {
      case 'tool':
        return AgentToolLabel.wireValue(value);
      case 'origin':
        return AgentToolFaultDiagnostics.origin(value);
      case 'fault_code':
        return AgentFaultCode.wireValue(value);
      case 'app_version':
        return RegExp(
              r'^[0-9]+\.[0-9]+\.[0-9]+(?:[-+][A-Za-z0-9.-]+)?$',
            ).hasMatch(value)
            ? value
            : 'unknown';
      case 'build_number':
        return RegExp(r'^[0-9]{1,12}$').hasMatch(value) ? value : 'unknown';
      case 'platform':
        const allowed = {
          'android',
          'fuchsia',
          'ios',
          'linux',
          'macos',
          'windows',
        };
        return allowed.contains(value) ? value : 'unknown';
      case 'error_context':
        const allowed = {
          'application_error',
          'flutter_error',
          'platform_error',
          'zone_error',
        };
        return allowed.contains(value) ? value : 'application_error';
      case 'error_code':
        return _safeErrorCode(value);
      case 'error_coded':
        return value == 'true' || value == 'false' ? value : null;
      case 'crash_probe':
        return value == 'true' ? value : null;
      case 'capture_delayed_ms':
        return RegExp(r'^(?:0|[1-9][0-9]{0,12})$').hasMatch(value)
            ? value
            : null;
      case 'plan':
        // A cohort label, never an entitlement record. planCohortValue already
        // collapses the product ids; this re-checks at the boundary so an
        // unexpected value becomes 'unknown' rather than reaching Sentry.
        const allowed = {'free', 'trial', 'pro', 'unknown'};
        return allowed.contains(value) ? value : 'unknown';
      case 'lifecycle_state':
        const allowed = {'detached', 'hidden', 'inactive', 'paused', 'resumed'};
        return allowed.contains(value) ? value : 'unknown';
      case 'sync_state':
        const allowed = {'disabled', 'error', 'idle', 'offline', 'syncing'};
        return allowed.contains(value) ? value : 'unknown';
      case 'window_visible':
        return value == 'true' || value == 'false' ? value : 'unknown';
      case 'migration_outcome':
        const allowed = {'success', 'failed', 'degraded', 'fallback'};
        return allowed.contains(value) ? value : null;
      case 'migration_stage':
        return _safeMigrationStage(value);
      case 'migration_error_type':
        return _safeMigrationErrorType(value);
      case 'migration_schema_from':
      case 'migration_schema_to':
      case 'migration_item_count':
      case 'migration_elapsed_ms':
        return RegExp(r'^(?:0|[1-9][0-9]{0,18})$').hasMatch(value)
            ? value
            : null;
      case 'migration_attempt':
        const allowed = {'initial', 'retry'};
        return allowed.contains(value) ? value : null;
      case 'session_id':
      case 'stage':
      case 'recovered':
      case 'unknown_effect':
      case 'platform_record':
        if (!_metadataValuePattern.hasMatch(value)) return null;
        return SensitiveDataRedactor.redact(value) == value ? value : null;
      default:
        return null;
    }
  }
}

final class _QueuedExceptionCapture {
  const _QueuedExceptionCapture({
    required this.contextLabel,
    required this.error,
    required this.stackTrace,
    required this.timestamp,
  });

  final String contextLabel;
  final Object? error;
  final StackTrace? stackTrace;
  final DateTime timestamp;
}

/// Provider for [SentryService]. Depends on [analyticsServiceProvider]
/// for the anonymous device ID attached to crash reports.
final sentryServiceProvider = Provider<SentryService>((ref) {
  final service = SentryService(analytics: ref.watch(analyticsServiceProvider));
  ref.onDispose(service.dispose);
  return service;
});
