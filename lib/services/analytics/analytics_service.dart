import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' show sha1;
import 'package:device_info_plus/device_info_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:uuid/uuid.dart';

import '../../core/async/bounded.dart';
import '../../core/config/app_config.dart';
import '../../core/config/interaction_budgets.dart';
import '../../core/config/theme_preference_format.dart';
import '../../core/errors/exceptions.dart';
import '../../core/utils/log_ref.dart';
import 'analytics_upload_failure.dart';
import 'analytics_log_fields.dart';
import 'attachment_download_fields.dart';
import '../agent/trace/agent_tool_fault.dart';
import '../logging/app_logger.dart';
import '../logging/failure_diagnosis.dart' show reviewedRemoteErrorCodes;
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import '../storage/secure_supabase_auth_storage.dart';
import 'sentry_config.dart';
import 'supabase_config.dart';
import 'telemetry_buffer_store.dart';
import 'telemetry_token_bucket.dart';

part 'analytics_consent.dart';
part 'analytics_device_context.dart';
part 'analytics_upload_receipts.dart';
part 'analytics_upload_retry.dart';
part 'agent_tool_fault_reporting.dart';

/// Log levels for analytics
enum LogLevel { debug, info, warning, error, fatal }

typedef AnalyticsRpc =
    Future<dynamic> Function(
      String functionName,
      Map<String, dynamic> parameters,
    );

typedef AnalyticsSecureAuthBootstrap =
    Future<SupabaseClient> Function({
      required SecureSupabaseAuthStorage storage,
      required SecureAuthReadyCallback onAuthReady,
    });

/// Forwards app logs to a remote Supabase `app_logs` table.
///
/// This is the *transport* layer for opt-in remote logging — the local
/// [AppLogger] writes to a file regardless; this service is a sink that
/// also forwards to the cloud when the user has analytics enabled.
/// Buffers events until [initialize] resolves and the device-context
/// fields ([_deviceId], [_appVersion], etc.) are populated.
///
/// Privacy: device ID is anonymous (random UUID, persisted in
/// SharedPreferences); no message content, API keys, or user-generated
/// text is ever sent. Honour [_enabled] in every public method.
class AnalyticsService {
  AnalyticsService({
    bool emitRemotely = kReleaseMode,
    @visibleForTesting bool defaultEnabled = false,
    AnalyticsRpc? rpc,
    DateTime Function()? clock,
    void Function(String message)? localDebugSink,
    TelemetryTokenBucket? tokenBucket,
    TelemetryBufferStore? bufferStore,
    Duration bufferPersistDebounce = _defaultPersistDebounce,
    Duration remoteReplayDeadline = InteractionBudgets.network,
    @visibleForTesting Future<void>? identityLoadBarrier,
    @visibleForTesting Directory? androidCrashCache,
    @visibleForTesting Future<SupabaseClient?> Function()? authBootstrap,
    @visibleForTesting SecureSupabaseAuthStorage Function()? authStorageFactory,
    @visibleForTesting AnalyticsSecureAuthBootstrap? secureAuthBootstrap,
    @visibleForTesting Future<SharedPreferences> Function()? preferencesLoader,
  }) : _localEnabled = defaultEnabled,
       _emitRemotely = emitRemotely,
       _rpcOverride = rpc,
       _clock = clock ?? DateTime.now,
       _localDebugSink = localDebugSink ?? _writeLocalDebug,
       _tokenBucket = tokenBucket,
       _bufferStore = bufferStore,
       _bufferPersistDebounce = bufferPersistDebounce,
       _remoteReplayDeadline = remoteReplayDeadline,
       _identityLoadBarrier = identityLoadBarrier,
       _androidCrashCache = androidCrashCache,
       _authBootstrap = authBootstrap,
       _authStorageFactory = authStorageFactory,
       _secureAuthBootstrap = secureAuthBootstrap,
       _preferencesLoader = preferencesLoader ?? SharedPreferences.getInstance;

  static void _writeLocalDebug(String message) {
    AppLogger.instance.event(LogEvents.analyticsLocalDebugTrace);
  }

  Future<void>? _bootstrap;
  Future<void>? _initialization;
  SharedPreferences? _preferences;
  final Future<SharedPreferences> Function() _preferencesLoader;
  final Directory? _androidCrashCache;
  Future<void> Function({required bool prepareForOptIn})? _crashQueueCleanup;
  bool _savedRefusal = false;
  int _consentRevision = 0;
  // Only a newly acknowledged yes can lift a device-wide refusal.
  static int _deviceConsentEpoch = 0;
  static bool _deviceConsentDenied = false;
  static final Set<void Function(bool, int)> _consentListeners = {};
  static Future<void> _consentWrites = Future<void>.value();
  int _observedConsentEpoch = _deviceConsentEpoch;
  final Future<SupabaseClient?> Function()? _authBootstrap;
  final SecureSupabaseAuthStorage Function()? _authStorageFactory;
  final AnalyticsSecureAuthBootstrap? _secureAuthBootstrap;

  bool _initialized = false;
  TelemetryChoiceState _choice = TelemetryChoiceState.pending;
  bool _localEnabled;
  bool get _enabled => !_uploadRetry.disposed && _hasConsent;
  bool get _hasConsent =>
      _localEnabled &&
      !_deviceConsentDenied &&
      _observedConsentEpoch == _deviceConsentEpoch;
  String? _deviceId;
  String? _deviceModel;
  String? _osVersion;
  String? _appVersion;

  SupabaseClient? _supabase;
  SecureSupabaseAuthStorage? _authStorage;

  /// The exact encrypted session/verifier store used by the restored SDK.
  /// Callback ownership must share this instance and its actual write queue.
  SecureSupabaseAuthStorage? get authStorage => _authStorage;
  final bool _emitRemotely;
  final AnalyticsRpc? _rpcOverride;
  final DateTime Function() _clock;
  final void Function(String message) _localDebugSink;
  TelemetryTokenBucket? _tokenBucket;
  String? _boundSessionId;
  TelemetryBufferStore? _bufferStore;
  final Duration _bufferPersistDebounce;
  final Duration _remoteReplayDeadline;
  final Future<void>? _identityLoadBarrier;

  // The buffer preserves the beginning of an error episode. Once either cap
  // binds, newer derivative rows are discarded instead of evicting the first
  // causal row.
  final List<Map<String, dynamic>> _logBuffer = [];
  static const int _maxBufferSize = 100;
  static const int bufferMaxBytes = 64 * 1024;
  static const Duration bufferMaxAge = Duration(days: 3);
  static const int _bufferDocumentVersion = 2;
  static const Duration _defaultPersistDebounce = Duration(milliseconds: 250);
  static const Set<String> _remoteRowKeys = {
    'level',
    'event',
    'error_code',
    'fields',
    'stack_digest',
    'session_id',
    'client_row_id',
    'device_id',
    'device_model',
    'os_version',
    'app_version',
  };
  static const Set<String> _bufferRowKeys = {..._remoteRowKeys, 'buffered_at'};
  bool _bufferReady = false;
  Timer? _bufferPersistTimer;
  final _toolFaultState = _ToolFaultState();
  final _uploadRetry = _UploadRetryState();
  static Future<void> _bufferPersistQueue = Future<void>.value();
  bool _bufferDrainActive = false;
  bool _persistEpisodeLogged = false;
  bool _drainObservedEmitted = false;
  int _droppedByAgeAtInitialization = 0;
  Future<void>? _startupReplayInProgress;
  Future<_BufferDrainResult>? _bufferDrainInProgress;
  bool _appStartedRecorded = false;

  // Suppress sends during the cooldown. Transport receipts stay local even
  // at warning level, so reporting an unavailable upload cannot queue itself.
  DateTime? _remoteSendBlockedUntil;
  bool _offlineEpisodeLogged = false;
  AnalyticsUploadFailure? _remoteUploadFailure;
  DateTime? _remoteUploadFailureStartedAt;
  LogRef? _remoteUploadEpisodeRef;
  bool _quotaEpisodeLogged = false;
  bool _capacityEpisodeLogged = false;
  bool _rejectionEpisodeLogged = false;
  int _rejectedPayloadCount = 0;
  int _uncodedErrorCount = 0;

  bool get _remoteSendBlocked =>
      _remoteSendBlockedUntil != null &&
      _clock().isBefore(_remoteSendBlockedUntil!);

  static const String enabledPreferenceKey = 'analytics_enabled';

  /// The old crash-only choice; its `false` still refuses all reports.
  static const String legacyCrashReportingPreferenceKey =
      'sentry_crash_reporting_enabled';
  static const String _deviceIdKey = 'analytics_device_id';

  /// Mandatory local consent/auth restoration, shared by all startup callers.
  /// Device information and telemetry storage are deliberately outside it.
  /// Failure is retained: it cannot be mistaken for a ready Guest session.
  Future<void> bootstrapAuth({
    SecureAuthReadyCallback? onAuthReady,
    Future<void> Function()? onAuthFailure,
  }) {
    final existing = _bootstrap;
    if (existing != null) {
      if (onAuthReady != null || onAuthFailure != null) {
        return Future<void>.error(
          SecureAuthBootstrapFailure(
            SecureAuthBootstrapFailureReason.lateObserver,
          ),
        );
      }
      return existing;
    }
    return _bootstrap = _bootstrapAuth(onAuthReady, onAuthFailure);
  }

  Future<void> _bootstrapAuth(
    SecureAuthReadyCallback? onAuthReady,
    Future<void> Function()? onAuthFailure,
  ) async {
    final revision = _consentRevision;
    final deviceEpoch = _deviceConsentEpoch;
    try {
      _preferences = await _preferencesLoader();
      _applyStoredConsent(_preferences!, revision, deviceEpoch);
    } catch (e) {
      // A stored opt-out must never become opt-in because local preferences
      // are temporarily unavailable, and no answer is inferred from them.
      _markChoiceUnreadable(revision, deviceEpoch);
      AppLogger.instance.event(
        LogEvents.analyticsInitializationDegraded,
        fields: {
          'phase': LogValue.token('load_preference'),
          'fallback': LogValue.token('disabled'),
        },
        error: e,
        localErrorDetail: true,
      );
    }

    try {
      final override = _authBootstrap;
      if (override != null) {
        _supabase = await override();
        if (onAuthReady != null) {
          // A fake client without its exact secure store cannot stand in for
          // the production ownership hook. Existing no-hook callers retain it.
          throw SecureAuthBootstrapFailure(
            SecureAuthBootstrapFailureReason.observerUnavailable,
          );
        }
      } else if (_secureAuthBootstrap != null ||
          _rpcOverride == null && SupabaseConfig.isConfigured) {
        final storage =
            _authStorageFactory?.call() ??
            SecureSupabaseAuthStorage(
              legacySessionKey:
                  'sb-${Uri.parse(SupabaseConfig.supabaseUrl).host.split('.').first}-auth-token',
              clock: _clock,
            );
        void ready(
          SupabaseClient client,
          SecureSupabaseAuthStorage actualStorage,
        ) {
          if (!identical(storage, actualStorage)) {
            throw SecureAuthBootstrapFailure(
              SecureAuthBootstrapFailureReason.observerUnavailable,
            );
          }
          _supabase = client;
          _authStorage = actualStorage;
          onAuthReady?.call(client, actualStorage);
        }

        final secureOverride = _secureAuthBootstrap;
        _supabase = secureOverride == null
            ? await initializeSecureSupabaseAuth(
                url: SupabaseConfig.supabaseUrl,
                publishableKey: SupabaseConfig.supabaseAnonKey,
                storage: storage,
                headers: AppConfig.kSupabaseClientHeaders,
                onAuthReady: ready,
              )
            : await secureOverride(storage: storage, onAuthReady: ready);
        if (!identical(_authStorage, storage)) {
          throw SecureAuthBootstrapFailure(
            SecureAuthBootstrapFailureReason.observerUnavailable,
          );
        }
      }
    } catch (error, stackTrace) {
      if (_deviceConsentEpoch == deviceEpoch) _publishConsent(false);
      Object reported = error;
      StackTrace reportedStack = stackTrace;
      try {
        await onAuthFailure?.call();
        // log-hygiene: ignore both causes are reported by the categorical AnalyticsInitializationFailed event below
      } catch (cleanupError, cleanupStack) {
        reported = SecureAuthBootstrapFailure(
          SecureAuthBootstrapFailureReason.cleanup,
          primary: error,
          primaryStack: stackTrace,
          secondary: cleanupError,
          secondaryStack: cleanupStack,
        );
        reportedStack = StackTrace.current;
      }
      AppLogger.instance.event(
        LogEvents.analyticsInitializationFailed,
        fields: {'failureType': LogValue.errorType(reported)},
      );
      Error.throwWithStackTrace(reported, reportedStack);
    }
  }

  /// Compatible full initialization; the root may detach this after auth.
  Future<void> initialize() => _initialization ??= _initialize();

  Future<void> _initialize() async {
    if (_initialized) return;
    _startUploadLifecycle();
    try {
      await bootstrapAuth();
    } catch (error) {
      AppLogger.instance.event(
        LogEvents.analyticsInitializationFailed,
        error: error,
      );
      _initialized = true;
      return;
    }
    // Local recovery may have restored a refusal since the startup read.
    await recheckStoredChoice();
    final prefs = _preferences;
    var droppedByAge = 0;
    if (prefs != null) {
      _bufferStore ??= SharedPreferencesTelemetryBufferStore(prefs);
    }

    if (!_enabled) {
      _logBuffer.clear();
      await _deletePersistedBuffer(phase: 'consent_disabled');
    } else if (_emitRemotely && _bufferStore != null) {
      final loadResult = await _loadPersistedBuffer();
      droppedByAge = loadResult.droppedByAge;
      _bufferReady = true;
      if (loadResult.needsRewrite) _scheduleBufferPersist();
    }

    if (prefs != null) {
      _tokenBucket ??= TelemetryTokenBucket(
        preferences: prefs,
        clock: _clock,
        localDebugSink: _localDebugSink,
      );
      await _tokenBucket!.initialize();
    }
    _droppedByAgeAtInitialization = droppedByAge;

    // Load consent first. It also governs Sentry when Supabase is unavailable.
    if (_rpcOverride == null && !SupabaseConfig.isConfigured) {
      AppLogger.instance.event(
        LogEvents.analyticsInitializationObserved,
        fields: {'result': LogValue.token('not_configured')},
      );
      _initialized = true;
      return;
    }

    try {
      final identityLoadBarrier = _identityLoadBarrier;
      if (identityLoadBarrier != null) await identityLoadBarrier;

      // Get or create device ID in raw, device-global preferences.
      if (prefs != null) {
        _deviceId = prefs.getString(_deviceIdKey);
        if (!_isValidDeviceId(_deviceId)) {
          _deviceId = const Uuid().v4();
          await prefs.setString(_deviceIdKey, _deviceId!);
        }
      }

      // Collect device info
      await _collectDeviceInfo();

      _initialized = true;
    } catch (e) {
      AppLogger.instance.event(
        LogEvents.analyticsInitializationFailed,
        error: e,
        localErrorDetail: true,
      );
      _initialized = true; // Mark as initialized to prevent repeated attempts
      _emitBufferDrainObserved(
        drained: 0,
        duplicated: 0,
        droppedByAge: droppedByAge,
      );
    }
  }

  /// Check if analytics is enabled
  bool get isEnabled => _enabled;

  /// Only [TelemetryChoiceState.unanswered] allows the prompt.
  TelemetryChoiceState get telemetryChoice => _choice;

  /// Recovery can disable reports but cannot enable them.
  Future<void> recheckStoredChoice() => _recheckStoredConsent();

  /// Get anonymous device ID (for use by EngagementAnalyticsService)
  String? get deviceId => _deviceId;

  /// Bind the emitting run's opaque per-launch id to every row this service
  /// writes.
  ///
  /// Stamping the session at the ONE place rows are built, rather than asking
  /// each caller to pass it, is deliberate. When it was a per-call parameter
  /// only [AppLogger]'s remote boundary supplied it, so every direct
  /// [logError] / [logFatal] / [logEvent] call — including the zone error
  /// handler, the single most important row in the table — wrote a row with a
  /// null session and could not be joined to its Sentry event. That gap was
  /// found by the end-to-end join proof, not by a test.
  void bindSessionId(String? sessionId) => _boundSessionId = sessionId;

  /// Get the platform name used by telemetry and support diagnostics.
  String get platform => Platform.operatingSystem;

  /// Get app version string
  String? get appVersion => _appVersion;

  /// Get OS version string
  String? get osVersion => _osVersion;

  /// Replay saved telemetry after the app has drawn its first usable frame.
  ///
  /// Local consent, auth restoration, and device context remain part of
  /// [initialize]. Remote work is kept here so a stalled analytics server can
  /// never own the startup barrier. Concurrent callers share one attempt.
  Future<void> replayAfterStartup() {
    final inProgress = _startupReplayInProgress;
    if (inProgress != null) return inProgress;

    late final Future<void> replay;
    replay = _replayAfterStartup().whenComplete(() {
      if (identical(_startupReplayInProgress, replay)) {
        _startupReplayInProgress = null;
      }
    });
    _startupReplayInProgress = replay;
    return replay;
  }

  Future<void> _replayAfterStartup() async {
    if (!_initialized) {
      throw StateError('Analytics must be initialized before remote replay');
    }

    final deadline = _RemoteReplayDeadline(_remoteReplayDeadline);
    final drain = await _flushBuffer(deadline: deadline);
    _emitBufferDrainObserved(
      drained: drain.drained,
      duplicated: drain.duplicated,
      droppedByAge: _droppedByAgeAtInitialization,
    );

    if (!_appStartedRecorded) {
      _appStartedRecorded = true;
      await _log(
        level: LogLevel.info,
        eventName: 'app_started',
        remoteDeadline: deadline,
        remotePhase: 'app_started',
        remoteBufferOnly: _logBuffer.isNotEmpty || deadline.expired,
      );
    }

    // A timeout is UNKNOWN: persist the same client row id before returning so
    // the next attempt can safely receive a server-side duplicate result.
    await _persistBufferNow();
  }

  /// Persists acknowledged shared telemetry consent. Withdrawal immediately
  /// stops every listener and send, even if storage or SDK cleanup later fails.
  Future<void> setEnabled(bool enabled) => _setConsent(enabled);

  /// Registers a content-free listener for the canonical runtime consent.
  /// Listeners stop their own transports synchronously on withdrawal.
  void Function() addConsentListener(void Function(bool, int) listener) {
    _consentListeners.add(listener);
    return () => _consentListeners.remove(listener);
  }

  /// Log a structured event. Legacy names and metadata are reduced to the
  /// central allowlist; source-declared v2 ids and encoded fields are checked
  /// against the server grammar before transport. For ordinary events a
  /// grammar-invalid [errorCode] rejects the row; an unreviewed one is sent as
  /// `unknown`. A tool-fault code outside [AgentFaultCode] becomes `unknown`.
  ///
  /// [sessionId] identifies the emitting run. Keep session-aware calls on this
  /// single entry point so subclasses cannot silently override the wrong sink.
  Future<void> logEvent(
    String eventName, {
    LogLevel level = LogLevel.info,
    Map<String, dynamic>? extraData,
    Map<String, LogValue>? fields,
    String? errorCode,
    String? stackDigest,
    String? sessionId,
  }) async {
    await _log(
      level: level,
      eventName: eventName,
      extraData: extraData,
      fields: fields,
      errorCode: errorCode,
      stackDigest: stackDigest,
      sessionId: sessionId,
    );
  }

  /// Log an error without transporting exception text or a raw stack trace.
  Future<void> logError(
    String eventName,
    Object error, [
    Map<String, dynamic>? extraData,
  ]) async {
    final resolvedErrorCode = _errorCodeOf(error);
    if (resolvedErrorCode == null) _uncodedErrorCount += 1;
    await _log(
      level: LogLevel.error,
      eventName: eventName,
      extraData: extraData,
      errorCode: resolvedErrorCode,
    );
  }

  /// Log a fatal error without transporting exception text or a raw stack.
  Future<void> logFatal(
    String eventName,
    Object error, [
    Map<String, dynamic>? extraData,
  ]) async {
    final resolvedErrorCode = _errorCodeOf(error);
    if (resolvedErrorCode == null) _uncodedErrorCount += 1;
    await _log(
      level: LogLevel.fatal,
      eventName: eventName,
      extraData: extraData,
      errorCode: resolvedErrorCode,
    );
  }

  /// Internal log method
  Future<void> _log({
    required LogLevel level,
    required String eventName,
    Map<String, dynamic>? extraData,
    Map<String, LogValue>? fields,
    String? errorCode,
    String? stackDigest,
    String? sessionId,
    _RemoteReplayDeadline? remoteDeadline,
    String remotePhase = 'direct',
    bool remoteBufferOnly = false,
  }) async {
    // This warning is emitted by the remote transport itself. AppLogger sends
    // warnings to analytics, so accepting it here would make the timeout report
    // enter the same buffer whose timeout it describes.
    if (eventName == LogEvents.analyticsLogBufferDrainTimedOut.id) return;
    if (!_emitRemotely || !_enabled || (!_initialized && !_bufferReady)) {
      return;
    }
    final resolved = _resolveEvent(eventName, extraData, fields);
    if (resolved?.event == LogEvents.agentToolFaultFailed.id) {
      errorCode = AgentFaultCode.wireValue(errorCode);
    }
    if (resolved == null ||
        !_isValidErrorCode(errorCode) ||
        !_isValidStackDigest(stackDigest)) {
      _noteRejectedPayload(_PayloadRejectionReason.clientValidation);
      return;
    }
    final logData = {
      'level': level.name,
      'event': resolved.event,
      'error_code': _diagnosticErrorCode(resolved.event, errorCode),
      'fields': resolved.fields,
      'stack_digest': stackDigest,
      'session_id': sessionId ?? _boundSessionId,
      'client_row_id': const Uuid().v4(),
      'device_id': _deviceId,
      'device_model': _deviceModel,
      'os_version': _osVersion,
      'app_version': _appVersion,
    };
    final hydratedLog = _hydrateEnvelope(logData);
    if (hydratedLog['device_id'] == null) {
      _addToBuffer(logData);
      return;
    }
    if (!_isValidRemoteRow(hydratedLog)) {
      _noteRejectedPayload(_PayloadRejectionReason.clientValidation);
      return;
    }
    Object? sendFailure;
    final consentRetired = _consentRetirement();
    // Try to send immediately (unless a recent failure put sends on
    // cooldown — then buffer straight away instead of burning a network
    // attempt per log line while offline).
    if (!remoteBufferOnly &&
        _initialized &&
        _hasRemoteTransport &&
        _uploadRetry.foreground &&
        !_remoteSendBlocked) {
      try {
        if (!await _admitRemoteEmission(
              isFailure: level == LogLevel.error || level == LogLevel.fatal,
            ) ||
            consentRetired()) {
          return;
        }
        final result = await _recordRemoteLogWithin(
          hydratedLog,
          deadline:
              remoteDeadline ?? _RemoteReplayDeadline(_remoteReplayDeadline),
          phase: remotePhase,
        );
        if (consentRetired()) return;
        _noteSendSuccess();
        _handleIngestResult(result);
        return;
      } catch (e) {
        if (consentRetired()) return;
        if (_isGrammarRejection(e)) {
          _noteSendSuccess();
          _noteRejectedPayload(_PayloadRejectionReason.serverGrammar);
          return;
        }
        sendFailure = e;
      }
    }
    // Buffer for later if failed
    _addToBuffer(hydratedLog);
    if (sendFailure != null) {
      _noteSendFailure(sendFailure, phase: remotePhase, row: hydratedLog);
    }
  }

  void _addToBuffer(Map<String, dynamic> logData) {
    if (!_enabled || !_emitRemotely) return;
    _pruneExpiredBuffer();
    if (_coalesceToolFault(logData)) return;
    if (_logBuffer.length >= _maxBufferSize) return;
    final buffered = {
      ...logData,
      'buffered_at': _clock().toUtc().toIso8601String(),
    };
    final candidate = [..._logBuffer, buffered];
    if (_encodedBufferByteLength(candidate) > bufferMaxBytes) return;
    _logBuffer.add(buffered);
    _armToolFaultFlush();
    _scheduleBufferPersist();
  }

  /// Flush buffered logs
  Future<_BufferDrainResult> _flushBuffer({
    required _RemoteReplayDeadline deadline,
  }) {
    final inProgress = _bufferDrainInProgress;
    if (inProgress != null) return inProgress;
    late final Future<_BufferDrainResult> drain;
    drain = _drainBuffer(deadline: deadline).whenComplete(() {
      if (identical(_bufferDrainInProgress, drain)) {
        _bufferDrainInProgress = null;
      }
    });
    _bufferDrainInProgress = drain;
    return drain;
  }

  Future<_BufferDrainResult> _drainBuffer({
    required _RemoteReplayDeadline deadline,
  }) async {
    if (_uploadRetry.disposed) return const _BufferDrainResult();
    if (!_emitRemotely || !_enabled) {
      _logBuffer.clear();
      if (!_enabled) {
        await _deletePersistedBuffer(phase: 'flush_disabled');
      }
      return const _BufferDrainResult();
    }
    if (_pruneExpiredBuffer() > 0) _scheduleBufferPersist();
    if (_logBuffer.isEmpty || !_hasRemoteTransport) {
      return const _BufferDrainResult();
    }
    if (!_uploadRetry.foreground) return const _BufferDrainResult();
    if (_remoteSendBlocked) return const _BufferDrainResult();
    final replayAttempt = ++_uploadRetry.attempt;
    AppLogger.instance.event(
      LogEvents.analyticsRemoteUploadObserved,
      fields: {
        'phase': LogValue.token('buffer_replay'),
        'retryState': LogValue.token('attempt'),
        'attempt': LogValue.count(replayAttempt),
        'pending': LogValue.count(_logBuffer.length),
      },
      releaseVisible: true,
    );
    final consentRetired = _consentRetirement();
    var drained = 0;
    var duplicated = 0;
    var attempted = 0;
    final startedAt = _clock();
    var remainingFromSnapshot = _logBuffer.length;
    var bufferChanged = false;
    _bufferDrainActive = true;
    try {
      while (remainingFromSnapshot > 0 &&
          _logBuffer.isNotEmpty &&
          _enabled &&
          _uploadRetry.foreground) {
        if (deadline.expired) break;
        final eligible = _logBuffer.where((row) => !_toolFaultWindowOpen(row));
        // Drain failures first so queued warnings cannot block the reserve.
        final bufferedLog =
            eligible
                .where((row) => const ['error', 'fatal'].contains(row['level']))
                .firstOrNull ??
            eligible.firstOrNull;
        if (bufferedLog == null) break;
        final hydratedLog = _hydrateEnvelope(bufferedLog);
        if (hydratedLog['device_id'] == null) {
          // Identity can legitimately lag buffer readiness during startup.
          // Leave this and later rows for the next bounded replay cadence.
          break;
        }
        if (!_isValidBufferedRow(hydratedLog)) {
          _noteRejectedPayload(_PayloadRejectionReason.bufferedValidation);
          _removeBufferedRow(bufferedLog);
          remainingFromSnapshot -= 1;
          bufferChanged = true;
          continue;
        }
        final log = Map<String, dynamic>.from(hydratedLog)
          ..remove('buffered_at');
        try {
          final admitted = await _admitRemoteEmission(
            isFailure: log['level'] == 'error' || log['level'] == 'fatal',
          );
          if (consentRetired()) return const _BufferDrainResult();
          if (!admitted) {
            // Retries consume admission too. Waiting for refill preserves saved
            // rows through an outage without bypassing the device send budget.
            final wait = _nextUploadRetryDelay();
            _remoteSendBlockedUntil = _clock().add(wait);
            AppLogger.instance.event(
              LogEvents.analyticsRemoteUploadObserved,
              fields: {
                'phase': LogValue.token('buffer_replay'),
                'retryState': LogValue.token('rate_limited'),
                'attempt': LogValue.count(replayAttempt),
                'attempted': LogValue.count(0),
                'pending': LogValue.count(_logBuffer.length),
                'retryAfterMs': LogValue.elapsed(wait),
              },
              releaseVisible: true,
            );
            break;
          }
          if (!_enabled || !_uploadRetry.foreground || deadline.expired) break;
          final expired = _pruneExpiredBuffer();
          remainingFromSnapshot -= expired;
          bufferChanged |= expired > 0;
          if (!_logBuffer.contains(bufferedLog)) continue;
          attempted++;
          final result = await _recordRemoteLogWithin(
            log,
            deadline: deadline,
            phase: 'buffer_replay',
          );
          if (consentRetired()) return const _BufferDrainResult();
          _noteSendSuccess();
          _handleIngestResult(result);
          if (result == 'quota_exceeded' || result == 'capacity_guard') {
            _noteToolFaultQuotaDrop(log);
          }
          if (result == 'duplicate') duplicated += 1;
          _removeBufferedRow(bufferedLog);
          remainingFromSnapshot -= 1;
          drained += 1;
          bufferChanged = true;
        } catch (e) {
          if (consentRetired()) return const _BufferDrainResult();
          if (_isGrammarRejection(e)) {
            _noteSendSuccess();
            _noteRejectedPayload(_PayloadRejectionReason.serverGrammar);
            _removeBufferedRow(bufferedLog);
            remainingFromSnapshot -= 1;
            bufferChanged = true;
            continue;
          }
          _noteSendFailure(e, phase: 'buffer_replay', row: bufferedLog);
          if (_retireBlockedRow(bufferedLog, e)) {
            remainingFromSnapshot -= 1;
            bufferChanged = true;
            continue;
          }
          break;
        }
      }
    } finally {
      _bufferDrainActive = false;
      // A retired reply returns early; rows of the current yes still need both.
      if (bufferChanged || consentRetired()) _scheduleBufferPersist();
      if (consentRetired()) _armUploadRetry();
    }
    if ((drained > 0 || bufferChanged) && _offlineEpisodeLogged) {
      if (_remoteSendBlockedUntil == null && _logBuffer.isEmpty) {
        _noteSendSuccess(drained: drained, duplicated: duplicated);
      } else {
        AppLogger.instance.event(
          LogEvents.analyticsRemoteUploadObserved,
          fields: {
            'rpc': LogValue.token('record_app_log_v2'),
            'sourceFailureRef': LogValue.ref(_remoteUploadEpisodeRef!),
            'retryState': LogValue.token(
              _remoteSendBlockedUntil == null
                  ? 'draining'
                  : 'partial_retry_queued',
            ),
            'drained': LogValue.count(drained),
            'duplicated': LogValue.count(duplicated),
            'pending': LogValue.count(_logBuffer.length),
          },
          releaseVisible: true,
        );
      }
    }
    AppLogger.instance.event(
      LogEvents.analyticsRemoteUploadObserved,
      fields: {
        'phase': LogValue.token('buffer_replay'),
        'retryState': LogValue.token('result'),
        'attempt': LogValue.count(replayAttempt),
        'attempted': LogValue.count(attempted),
        'drained': LogValue.count(drained),
        'duplicated': LogValue.count(duplicated),
        'pending': LogValue.count(_logBuffer.length),
        'elapsedMs': LogValue.elapsed(_clock().difference(startedAt)),
      },
      releaseVisible: true,
    );
    _armUploadRetry();
    return _BufferDrainResult(drained: drained, duplicated: duplicated);
  }

  int _pruneExpiredBuffer() {
    final now = _clock().toUtc();
    final expired = _logBuffer.where((row) {
      final bufferedAt = DateTime.parse(row['buffered_at'] as String);
      return now.difference(bufferedAt) > bufferMaxAge;
    }).toList();
    for (final row in expired) {
      _removeBufferedRow(row);
    }
    if (expired.isEmpty) return 0;
    AppLogger.instance.event(
      LogEvents.analyticsLogBufferDrainObserved,
      fields: {
        'droppedByAge': LogValue.count(expired.length),
        'stillPending': LogValue.count(_logBuffer.length),
      },
    );
    return expired.length;
  }

  void _removeBufferedRow(Map<String, dynamic> row) {
    if (_logBuffer.isEmpty) return;
    _logBuffer.remove(row);
    if (_uploadRetry.failingRow == row['client_row_id']) {
      _uploadRetry.failingRow = null;
      _uploadRetry.rowFailures = 0;
    }
  }

  Future<_BufferLoadResult> _loadPersistedBuffer() async {
    final store = _bufferStore;
    if (store == null) return const _BufferLoadResult();
    String? encoded;
    try {
      encoded = await store.read();
      // log-hygiene: ignore _emitBufferDrainDegraded reports this outcome
    } catch (e) {
      _emitBufferDrainDegraded('read', e);
      _logBuffer.clear();
      return const _BufferLoadResult();
    }
    if (encoded == null) return const _BufferLoadResult();
    try {
      final decoded = jsonDecode(encoded);
      if (decoded is! Map<String, dynamic> ||
          (decoded['version'] != 1 &&
              decoded['version'] != _bufferDocumentVersion) ||
          decoded['rows'] is! List<dynamic>) {
        throw const FormatException('Invalid telemetry buffer document');
      }
      final dropped = decoded['toolFaultDropped'];
      _toolFaultState.dropped = dropped is int && dropped >= 0 ? dropped : 0;
      final legacy = decoded['version'] == 1;
      final now = _clock().toUtc();
      final retained = <Map<String, dynamic>>[];
      var droppedByAge = 0;
      var needsRewrite = legacy;
      for (final value in decoded['rows']! as List<dynamic>) {
        if (value is! Map<String, dynamic> ||
            !_hasValidBufferedRowShape(value) ||
            !_restorableEventIds.contains(value['event']) ||
            !_isValidRemoteRow(value, allowMissingDeviceId: true)) {
          _noteRejectedPayload(_PayloadRejectionReason.bufferedValidation);
          needsRewrite = true;
          continue;
        }
        final row = Map<String, dynamic>.from(value);
        final bufferedAt = DateTime.parse(
          row['buffered_at']! as String,
        ).toUtc();
        if (now.difference(bufferedAt) > bufferMaxAge) {
          droppedByAge += 1;
          needsRewrite = true;
          continue;
        }
        final event = row['event'] as String;
        final originalFields = row['fields'] as Map<String, dynamic>?;
        final safeFields = _diagnosticFields(
          event,
          originalFields,
          legacy: legacy,
        );
        if (!mapEquals(originalFields, safeFields)) {
          needsRewrite = true;
          row['fields'] = safeFields;
        }
        final code = _diagnosticErrorCode(event, row['error_code'] as String?);
        if (code != row['error_code']) {
          needsRewrite = true;
          row['error_code'] = code;
        }
        if (retained.length >= _maxBufferSize ||
            _encodedBufferByteLength([...retained, row]) > bufferMaxBytes) {
          // Preserve the oldest evidence if a malformed or legacy writer left
          // an oversized document behind.
          needsRewrite = true;
          continue;
        }
        retained.add(row);
      }
      _logBuffer
        ..clear()
        ..addAll(retained);
      _armToolFaultFlush();
      return _BufferLoadResult(
        droppedByAge: droppedByAge,
        needsRewrite: needsRewrite,
      );
      // log-hygiene: ignore _emitBufferDrainDegraded reports this outcome
    } catch (e) {
      _emitBufferDrainDegraded('decode', e);
      _logBuffer.clear();
      await _deletePersistedBuffer(phase: 'corrupt_cleanup');
      return const _BufferLoadResult();
    }
  }

  bool _isValidBufferedRow(Map<String, dynamic> row) =>
      _hasValidBufferedRowShape(row) && _isValidRemoteRow(row, forSend: true);

  bool _hasValidBufferedRowShape(Map<String, dynamic> row) {
    if (row.length != _bufferRowKeys.length ||
        !row.keys.every(_bufferRowKeys.contains)) {
      return false;
    }
    final bufferedAt = row['buffered_at'];
    return bufferedAt is String && DateTime.tryParse(bufferedAt) != null;
  }

  bool _isValidRemoteRow(
    Map<String, dynamic> row, {
    bool allowMissingDeviceId = false,
    bool forSend = false,
  }) {
    if (row.length != _remoteRowKeys.length &&
        row.length != _bufferRowKeys.length) {
      return false;
    }
    if (!row.keys.every(_bufferRowKeys.contains) ||
        !_remoteRowKeys.every(row.containsKey)) {
      return false;
    }
    final level = row['level'];
    final event = row['event'];
    final errorCode = row['error_code'];
    final fields = row['fields'];
    final stackDigest = row['stack_digest'];
    final sessionId = row['session_id'];
    final clientRowId = row['client_row_id'];
    final deviceId = row['device_id'];
    final deviceModel = row['device_model'];
    final osVersion = row['os_version'];
    final appVersion = row['app_version'];
    if (level is! String ||
        !LogLevel.values.any((candidate) => candidate.name == level) ||
        event is! String ||
        !_eventPattern.hasMatch(event) ||
        errorCode is! String? ||
        !_isValidErrorCode(errorCode) ||
        stackDigest is! String? ||
        !_isValidStackDigest(stackDigest) ||
        sessionId is! String? ||
        !_isValidSessionId(sessionId) ||
        clientRowId is! String ||
        !Uuid.isValidUUID(fromString: clientRowId) ||
        !(allowMissingDeviceId && deviceId == null ||
            _isValidDeviceId(deviceId)) ||
        !_isValidOptionalText(deviceModel, maxLength: 200) ||
        !_isValidOptionalText(osVersion, maxLength: 200) ||
        !_isValidOptionalText(appVersion, maxLength: 64)) {
      return false;
    }
    if (fields != null) {
      if (fields is! Map<String, dynamic>) return false;
      final checkedFields = forSend && _isToolFault(row)
          ? _projectToolFaultIdentifiers(fields)
          : fields;
      return analyticsLogFieldsValid(checkedFields, event: event);
    }
    return true;
  }

  Map<String, dynamic> _hydrateEnvelope(Map<String, dynamic> log) => {
    ...log,
    'device_id': log['device_id'] ?? _deviceId,
    'device_model': log['device_model'] ?? _deviceModel,
    'os_version': log['os_version'] ?? _osVersion,
    'app_version': log['app_version'] ?? _appVersion,
    'session_id': log['session_id'] ?? _boundSessionId,
  };
  int _encodedBufferByteLength(List<Map<String, dynamic>> rows) => utf8
      .encode(
        jsonEncode({
          'version': _bufferDocumentVersion,
          'toolFaultDropped': _toolFaultState.dropped,
          'rows': rows,
        }),
      )
      .length;
  String _encodeBuffer() => jsonEncode({
    'version': _bufferDocumentVersion,
    'toolFaultDropped': _toolFaultState.dropped,
    'rows': _logBuffer,
  });
  void _scheduleBufferPersist() {
    if (!_enabled || !_emitRemotely || !_bufferReady) return;
    if (_bufferDrainActive) return;
    _bufferPersistTimer?.cancel();
    _bufferPersistTimer = Timer(_bufferPersistDebounce, () {
      _bufferPersistTimer = null;
      _enqueueBufferPersist();
    });
  }

  void _enqueueBufferPersist() {
    final epoch = _observedConsentEpoch;
    if (epoch != _deviceConsentEpoch) return;
    final store = _bufferStore;
    if (store == null) return;
    _bufferPersistQueue = _bufferPersistQueue.then((_) async {
      if (epoch != _deviceConsentEpoch) return;
      // Queue waits can outlive retention; encode only when the write starts.
      _pruneExpiredBuffer();
      final encoded = _encodeBuffer();
      final isEmpty = _logBuffer.isEmpty && _toolFaultState.dropped == 0;
      try {
        if (!_hasConsent || isEmpty) {
          await store.delete();
        } else {
          await store.write(encoded);
        }
        _persistEpisodeLogged = false;
        // log-hygiene: ignore _noteBufferPersistFailure reports this outcome
      } catch (e) {
        _noteBufferPersistFailure(isEmpty ? 'delete' : 'write', e);
      }
    });
  }

  Future<void> _deletePersistedBuffer({
    required String phase,
    bool requireSuccess = false,
  }) async {
    final epoch = _observedConsentEpoch;
    final store = _bufferStore;
    if (store == null) return;
    _bufferPersistTimer?.cancel();
    _bufferPersistTimer = null;
    _bufferPersistQueue = _bufferPersistQueue.then((_) async {
      if (epoch != _deviceConsentEpoch) {
        if (requireSuccess) {
          throw const TelemetryConsentPersistenceException();
        }
        return;
      }
      try {
        await store.delete();
        _persistEpisodeLogged = false;
      } catch (e) {
        _noteBufferPersistFailure(phase, e);
        if (requireSuccess) rethrow;
      }
    });
    final pending = _bufferPersistQueue;
    // Persistence already reports failure above; retaining a recovered queue
    // lets an explicit retry perform cleanup while this caller sees failure.
    _bufferPersistQueue = pending.then<void>(
      (_) {},
      onError: (Object error, StackTrace stack) {
        AppLogger.instance.event(
          error is TimeoutException
              ? LogEvents.analyticsAsyncOperationTimedOut
              : LogEvents.analyticsAsyncOperationDegraded,
          fields: asyncFailureFields(
            error,
            source: 'analytics_service',
            operation: 'delete_persisted_buffer',
            category: 'analytics',
          ),
        );
      },
    );
    await pending;
  }

  void _noteBufferPersistFailure(String phase, Object error) {
    if (_persistEpisodeLogged) return;
    _persistEpisodeLogged = true;
    AppLogger.instance.event(
      LogEvents.analyticsLogBufferPersistDegraded,
      fields: {'phase': LogValue.token(phase)},
      error: error,
    );
  }

  void _emitBufferDrainDegraded(String phase, Object error) {
    AppLogger.instance.event(
      LogEvents.analyticsLogBufferDrainDegraded,
      fields: {'phase': LogValue.token(phase)},
      error: error,
    );
  }

  void _emitBufferDrainObserved({
    required int drained,
    required int duplicated,
    required int droppedByAge,
  }) {
    if (_drainObservedEmitted) return;
    _drainObservedEmitted = true;
    AppLogger.instance.event(
      LogEvents.analyticsLogBufferDrainObserved,
      fields: {
        'drained': LogValue.count(drained),
        'duplicated': LogValue.count(duplicated),
        'droppedByAge': LogValue.count(droppedByAge),
        'droppedByQuota': LogValue.count(0),
        'stillPending': LogValue.count(_logBuffer.length),
      },
    );
  }

  /// Log API call. Endpoint paths are deliberately excluded because OAuth
  /// callbacks and user-derived URLs can carry credentials or private data.
  Future<void> logApiCall({int? statusCode, int? durationMs}) async {
    await logEvent(
      'api_call',
      extraData: {'status_code': statusCode, 'duration_ms': durationMs},
    );
  }

  /// Record model usage without transporting provider- or user-defined IDs.
  Future<void> logModelUsage() async {
    await logEvent('model_used');
  }

  static const Map<String, _LegacyEventPolicy> _legacyEventPolicies = {
    'analytics_enabled': _LegacyEventPolicy(
      event: 'analytics.analytics_enabled.emitted',
    ),
    'api_call': _LegacyEventPolicy(
      event: 'api.api_call.emitted',
      fields: {'duration_ms': 'durationMs', 'status_code': 'statusCode'},
    ),
    'app_log_error': _LegacyEventPolicy(
      event: 'applog.app_log_error.emitted',
      fields: {'category': 'category'},
    ),
    'app_log_warning': _LegacyEventPolicy(
      event: 'applog.app_log_warning.emitted',
      fields: {'category': 'category'},
    ),
    'app_started': _LegacyEventPolicy(event: 'app.app_started.emitted'),
    'flutter_error': _LegacyEventPolicy(event: 'app.flutter_error.emitted'),
    'model_used': _LegacyEventPolicy(event: 'model.model_used.emitted'),
    'platform_error': _LegacyEventPolicy(event: 'app.platform_error.emitted'),
    'streaming_completed': _LegacyEventPolicy(
      event: 'api.streaming_completed.emitted',
      fields: {'duration_ms': 'durationMs', 'total_tokens': 'totalTokens'},
    ),
    'zone_error': _LegacyEventPolicy(event: 'app.zone_error.emitted'),
  };

  static final _restorableEventIds = {
    ..._registeredLogEvents,
    for (final policy in _legacyEventPolicies.values) policy.event,
  };

  static final RegExp _eventPattern = RegExp(
    r'^(?:[a-z]{2,16}|add_auto)\.[a-z][a-z0-9_]{0,63}\.[a-z][a-z0-9_]{0,23}$',
  );
  static final RegExp _errorCodePattern = RegExp(r'^[a-z][a-z0-9_]{0,63}$');
  static final RegExp _stackDigestPattern = RegExp(r'^[a-f0-9]{16,64}$');
  static final RegExp _sessionIdPattern = RegExp(r'^[a-z0-9]{1,32}$');
  static const _allowedLogCategories = {
    'agent',
    'api',
    'auth',
    'backup',
    'chat',
    'general',
    'model',
    'performance',
    'storage',
    'sync',
    'tools',
    'ui',
  };

  static ({String event, Map<String, dynamic>? fields})? _resolveEvent(
    String eventName,
    Map<String, dynamic>? extraData,
    Map<String, LogValue>? structuredFields,
  ) {
    final legacyPolicy = _legacyEventPolicies[eventName];
    final resolvedEvent = legacyPolicy?.event ?? eventName;
    if (!_eventPattern.hasMatch(resolvedEvent)) return null;

    final safeFields = <String, dynamic>{};
    if (legacyPolicy != null) {
      safeFields['legacyEvent'] = eventName;
      for (final entry in legacyPolicy.fields.entries) {
        final value = extraData?[entry.key];
        if (entry.key == 'category') {
          if (value is String && _allowedLogCategories.contains(value)) {
            safeFields[entry.value] = value;
          }
        } else if (value is int && value >= 0) {
          safeFields[entry.value] = value;
        }
      }
    } else if (extraData != null && extraData.isNotEmpty) {
      return null;
    }

    if (structuredFields != null) {
      for (final entry in structuredFields.entries) {
        safeFields[entry.key] = entry.value.encodedForField(entry.key);
      }
    }
    // Apply the original field and byte limits before attachment projection
    // can shrink the submitted payload.
    if (isAttachmentDownloadDiagnostic(resolvedEvent) &&
        !analyticsLogFieldsValid(safeFields, event: resolvedEvent)) {
      return null;
    }
    final diagnosticFields = _diagnosticFields(resolvedEvent, safeFields);
    if (diagnosticFields != null &&
        !analyticsLogFieldsValid(diagnosticFields, event: resolvedEvent)) {
      return null;
    }
    return (
      event: resolvedEvent,
      fields: (diagnosticFields?.isEmpty ?? true) ? null : diagnosticFields,
    );
  }

  static bool _isValidErrorCode(String? value) =>
      value == null || _errorCodePattern.hasMatch(value);

  static bool _isValidStackDigest(String? value) =>
      value == null || _stackDigestPattern.hasMatch(value);

  static bool _isValidDeviceId(Object? value) =>
      value is String && _hasSqlTextLength(value, min: 1, max: 128);

  static bool _isValidOptionalText(Object? value, {required int maxLength}) =>
      value == null ||
      (value is String && _hasSqlTextLength(value, min: 1, max: maxLength));

  static bool _isValidSessionId(String? value) =>
      value == null || _sessionIdPattern.hasMatch(value);

  static bool _hasSqlTextLength(
    String value, {
    required int min,
    required int max,
  }) {
    final length = value.runes.length;
    return length >= min && length <= max;
  }

  static String? _errorCodeOf(Object error) =>
      error is LoggableError ? error.errorCode : null;

  bool get _hasRemoteTransport =>
      _rpcOverride != null ||
      (_supabase != null && SupabaseConfig.isConfigured);

  Future<bool> _admitRemoteEmission({required bool isFailure}) async {
    final bucket = _tokenBucket;
    return bucket != null &&
        await bucket.tryConsume(preserveFailureReserve: !isFailure);
  }

  void _handleIngestResult(String result) {
    switch (result) {
      case 'recorded':
      case 'duplicate':
        _quotaEpisodeLogged = false;
        _capacityEpisodeLogged = false;
        _rejectionEpisodeLogged = false;
        return;
      case 'quota_exceeded':
        _capacityEpisodeLogged = false;
        _rejectionEpisodeLogged = false;
        if (!_quotaEpisodeLogged) {
          _quotaEpisodeLogged = true;
          _localDebugSink(
            'AnalyticsService: server quota exceeded; dropping telemetry '
            '(logged once per quota episode)',
          );
        }
        return;
      case 'capacity_guard':
        _quotaEpisodeLogged = false;
        _rejectionEpisodeLogged = false;
        if (!_capacityEpisodeLogged) {
          _capacityEpisodeLogged = true;
          _localDebugSink(
            'AnalyticsService: server capacity guard active; dropping '
            'telemetry (logged once per capacity episode)',
          );
        }
        return;
      default:
        _noteRejectedPayload(_PayloadRejectionReason.unexpectedResult);
        return;
    }
  }

  void _noteRejectedPayload(_PayloadRejectionReason reason) {
    _rejectedPayloadCount += 1;
    _quotaEpisodeLogged = false;
    _capacityEpisodeLogged = false;
    if (_rejectionEpisodeLogged) return;
    _rejectionEpisodeLogged = true;
    AppLogger.instance.event(
      LogEvents.analyticsRejectObserved,
      fields: {
        'reason': LogValue.name(reason),
        'count': LogValue.count(_rejectedPayloadCount),
      },
    );
  }

  static bool _isGrammarRejection(Object error) =>
      error is PostgrestException && error.code == '22023';

  @visibleForTesting
  Future<void> flushForTesting() async {
    await _flushBuffer(deadline: _RemoteReplayDeadline(_remoteReplayDeadline));
  }

  @visibleForTesting
  Future<void> persistBufferForTesting() async {
    await _persistBufferNow();
  }

  Future<void> _persistBufferNow() async {
    _bufferPersistTimer?.cancel();
    _bufferPersistTimer = null;
    _enqueueBufferPersist();
    await _bufferPersistQueue;
  }

  int get rejectedPayloadCountForTesting => _rejectedPayloadCount;
  int get uncodedErrorCountForTesting => _uncodedErrorCount;
  bool get bufferReadyForTesting => _bufferReady;
  bool get initializedForTesting => _initialized;

  void clearRemoteCooldownForTesting() => _remoteSendBlockedUntil = null;

  /// Snapshot of the post-policy transport buffer for privacy regression tests.
  List<Map<String, dynamic>> get pendingLogsForTesting =>
      _logBuffer.map(Map<String, dynamic>.from).toList(growable: false);

  /// Retires lifecycle hooks and all scheduled telemetry work.
  void dispose() {
    if (_uploadRetry.disposed) return;
    // Disposal preserves evidence and quota receipts for the queued write;
    // the consent epoch still fences persistence after withdrawal.
    if (_bufferReady) _enqueueBufferPersist();
    _uploadRetry.disposed = true;
    _stopUploadRetry('disposed');
    _uploadRetry.lifecycle?.dispose();
    _uploadRetry.removeConsentListener?.call();
    _bufferPersistTimer?.cancel();
    _bufferPersistTimer = null;
    _toolFaultState.timer?.cancel();
  }
}

final class _LegacyEventPolicy {
  const _LegacyEventPolicy({required this.event, this.fields = const {}});

  final String event;
  final Map<String, String> fields;
}

enum _PayloadRejectionReason {
  clientValidation,
  bufferedValidation,
  serverGrammar,
  unexpectedResult,
}

final class _BufferLoadResult {
  const _BufferLoadResult({this.droppedByAge = 0, this.needsRewrite = false});

  final int droppedByAge;
  final bool needsRewrite;
}

final class _BufferDrainResult {
  const _BufferDrainResult({this.drained = 0, this.duplicated = 0});

  /// Rows the server acknowledged, whether recorded or already known.
  final int drained;
  final int duplicated;
}

final class _RemoteReplayDeadline {
  _RemoteReplayDeadline(this.within) : _stopwatch = Stopwatch()..start();

  final Duration within;
  final Stopwatch _stopwatch;

  Duration get remaining {
    final value = within - _stopwatch.elapsed;
    return value.isNegative ? Duration.zero : value;
  }

  bool get expired => _stopwatch.elapsed >= within;
}

final class _RemoteRpcOutcome {
  const _RemoteRpcOutcome.recorded(this.result)
    : error = null,
      stackTrace = null;

  const _RemoteRpcOutcome.failed(this.error, this.stackTrace) : result = null;

  final String? result;
  final Object? error;
  final StackTrace? stackTrace;
}
