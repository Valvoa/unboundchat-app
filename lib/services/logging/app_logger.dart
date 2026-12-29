// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate' show Isolate;
import 'dart:typed_data';
import 'dart:ui' show Rect;

import 'package:device_info_plus/device_info_plus.dart';
import 'package:dio/dio.dart' show DioException;
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show PlatformException;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:crypto/crypto.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider/path_provider.dart';
import 'package:platform_api/diagnostic_projection.dart';
import 'package:share_plus/share_plus.dart' show ShareParams, SharePlus, XFile;
import 'package:intl/intl.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../agent/trace/agent_tool_fault.dart';
import '../../core/utils/native_dialog_scope.dart';
import '../../core/storage/owned_file_lock.dart';
import '../../core/database/database.dart';
import '../../core/errors/exceptions.dart';
import '../../core/local_data/local_data_identity.dart';
import '../../core/utils/app_directories.dart';
import '../../core/utils/sensitive_data_redactor.dart';
import '../analytics/analytics_service.dart' as analytics;
import '../storage/secure_storage_service.dart';
import '../platform/render_mode_channel.dart';
import 'failure_diagnosis.dart' show reviewedRemoteErrorCodes;
import 'log_event.dart';
import 'log_events.dart';
import 'log_fields.dart';
import 'log_settings_provider.dart';
import 'log_source_inventory.dart';

part 'app_logger/log_contract.dart';
part 'app_logger/log_export.dart';
part 'app_logger/line_format.dart';
part 'app_logger/startup.dart';

typedef BreadcrumbSink =
    void Function(
      String eventName, {
      String? category,
      String? type,
      Map<String, Object?>? data,
    });

/// Bounded, content-free context attached to remotely forwarded failures.
final class AppEventTrail {
  AppEventTrail({int Function()? clock, int capacity = 20})
    : _clock = clock ?? (() => DateTime.now().millisecondsSinceEpoch),
      _capacity = capacity;

  static const int maxEncodedLength = 1024;
  static const int _maxDeltaMs = 24 * 60 * 60 * 1000;

  final int Function() _clock;
  final int _capacity;
  final List<({String eventId, int timestampMs})> _entries = [];

  void record(String eventId) {
    _entries.add((eventId: eventId, timestampMs: _clock()));
    while (_entries.length > _capacity) {
      _entries.removeAt(0);
    }
  }

  String? encode() {
    if (_entries.isEmpty) return null;
    var retained = List<({String eventId, int timestampMs})>.of(_entries);
    while (retained.isNotEmpty) {
      final oldestMs = retained.first.timestampMs;
      final encoded = retained
          .map((entry) {
            final delta = (entry.timestampMs - oldestMs).clamp(0, _maxDeltaMs);
            return '${entry.eventId}-$delta';
          })
          .join('+');
      if (encoded.length <= maxEncodedLength) return encoded;
      retained.removeAt(0);
    }
    return null;
  }

  @visibleForTesting
  void clear() => _entries.clear();
}

/// App-wide logging service that writes to a file for troubleshooting
/// Designed to be privacy-respecting: no user content, no API keys, no PII
class AppLogger {
  static AppLogger? _instance;
  static const int _defaultMaxLogSizeBytes = 5 * 1024 * 1024;
  static const String _logFileName = 'app_logs.txt';
  static const String _lastVersionKey = 'log_last_app_version';

  /// Number of archived generations kept beside the active log.
  ///
  /// Rotation rolls `app_logs.txt` -> `.1` -> `.2` instead of the previous
  /// truncate-in-place, which destroyed the oldest half of the history — the
  /// half that explains how a failure began.
  /// Four files of [_defaultMaxLogSizeBytes] each: a 20 MiB total budget,
  /// chosen by the app's owner over the 60 MiB a full retention week would
  /// need. Segments stay small rather than fewer-and-larger so each eviction
  /// drops 5 MiB, not 20 — the loss is finer-grained and the degraded event
  /// that reports it is correspondingly more precise.
  ///
  /// Age retention cannot guarantee a duration under arbitrary traffic.
  /// Rotation remains diagnosable: it
  /// emits storage.log_cleanup.degraded whenever it evicts data still inside
  /// the retention window.
  static const int _logGenerations = 3;

  /// Bounds on the log message and stack retained with each entry.
  static const int _maxMessageChars = 512;
  static const int _maxStackFrames = 32;
  static const int _maxPreInitEntries = 64;

  /// Absolute export backstop for a corrupted or externally modified history.
  ///
  /// Normal retained history is bounded near 20 MiB. This higher ceiling is
  /// deliberately separate from retention and is always disclosed if it
  /// binds, so an ordinary full export is never silently shortened.
  static const int _maxExportBytes = 128 * 1024 * 1024;
  static const String _exportSafetyLimitMarker =
      '[Log export limited by the 128 MiB safety ceiling; '
      'older retained entries omitted.]\n';
  static final _persistedTimestampPattern = RegExp(
    r'^\[(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}\.\d{3}'
    r'(?:[+-]\d{2}:\d{2})?)\]',
    multiLine: true,
  );
  static final _structuredEventFieldKeyPattern = RegExp(
    r'^[a-z][A-Za-z0-9]{0,31}$',
  );
  static final _structuredEventFieldValuePattern = RegExp(
    r'^[A-Za-z0-9_.+-]{1,80}$',
  );
  // Model catalog ids have their own alphabet and bound. Keep that exception
  // tied to model fields so paths cannot enter ordinary diagnostic tokens.
  static const _structuredEventFieldPattern =
      r'(?:firstTokenMs=(?:<1s|1-2s|2-4s|4-8s|>8s)|'
      r'promptTokens=(?:<1k|1-4k|4-16k|>16k)|'
      r'model(?:Id)?=[~A-Za-z0-9][A-Za-z0-9_./:+~-]{0,159}|'
      r'(?!(?:model|modelId)=)[a-z][A-Za-z0-9]{0,31}='
      r'[A-Za-z0-9_.+-]{1,80})';
  static const int _maxRemoteFieldCount = 16;
  static const String _carriedFieldsDroppedKey = 'carriedFieldsDropped';
  static const _agentSessionFields = {
    'trigger',
    'engine',
    'causeClass',
    'attemptCount',
    'ageBucket',
    'operationId',
    'elapsedMs',
    'operation',
    'entityKind',
    'jobId',
    'kind',
    'stopReason',
    'actions',
    'inputBudgetExhausted',
    'reason',
    'phase',
    'stage',
    'recordCount',
    'errorRuntimeType',
    'sqliteResultCode',
    'sqliteExtendedResultCode',
    'errorCode',
    'origin',
    'attempt',
    'name',
    'categories',
    'blockingCategory',
    'decision',
    'argKeys',
    'category',
    'resultKeys',
    'error',
    'errorType',
    'failureCategory',
    'httpStatus',
    'providerReason',
    'apiCode',
    'durationMs',
  };
  final int _maxLogSizeBytes;
  final int _maxExportSizeBytes;
  final bool _usesProvidedLogFile;
  final bool _loadsSettings;
  final AppEventTrail _eventTrail;

  File? _logFile;
  bool _initialized = false;
  Future<void>? _storageInitialization;
  bool _settingsProvided = false;
  String? _sessionId;
  int _currentLogSizeBytes = 0;

  /// Set when init detected an app upgrade, recorded once logging is live.
  String? _pendingVersionChange;

  // Write queue to prevent concurrent file writes from interleaving
  Future<void>? _writeQueue;

  // Coalesce within each serialized queue position. Bound pending bytes
  // independently from the maximum append and retained-history budgets.
  static const int _maxQueuedBytes = 1024 * 1024;
  static const int _maxAppendBytes = 64 * 1024;
  static final _terminalEventPattern = RegExp(
    r'event=[a-z]+\.[a-z0-9_]+\.(?:failed|timed_out|blocked)\b',
  );
  final Queue<_LogWriteBatch> _queuedBatches = Queue();
  _LogWriteBatch? _pendingBatch;
  int _queuedBytes = 0;
  String? _pendingAppendFailure;

  // Calls made before init completes are already formatted (and therefore
  // retain their original timestamps) but cannot reach disk yet. Keep a small
  // ring plus content-free overflow counts, bounded by the event registry.

  // Framework rows also carry the original renderer's queue accounting.
  final List<_PreInitLogEntry> _preInitEntries = [];
  final Map<
    ({
      String eventId,
      _PreInitStartupStep? step,
      LogLevel level,
      LogCategory? category,
      bool always,
    }),
    int
  >
  _preInitCoalesced = {};

  // Optional session sink (agent-test harness installs this so the per-
  // session app.log captures every formatted line). Plain callback to keep
  // AppLogger free of debug-control imports.
  void Function(String formattedLine)? _sessionSink;

  // Optional remote sink. AnalyticsService is provider-backed, but AppLogger
  // is permanently exempt from that conversion (it has no Ref, runs before
  // the ProviderContainer exists, and is called from the WorkManager
  // isolate). main.dart installs the sink immediately after creating the
  // container so error/warning paths can reach remote logging without
  // AppLogger needing to know the provider system exists.
  analytics.AnalyticsService? _remoteSink;

  // Optional Sentry breadcrumb sink. Like the analytics sink, this is
  // installed from main.dart so AppLogger has no Sentry dependency.
  BreadcrumbSink? _breadcrumbSink;

  // Log settings for filtering what gets logged
  LogSettings _settings = const LogSettings();

  // Stats tracking (anonymized)
  final int _apiRequestCount = 0;
  final int _apiErrorCount = 0;
  final Map<String, int> _modelUsageCount = {};
  final Map<String, int> _errorTypeCount = {};
  int _uncodedErrorCount = 0;

  AppLogger._()
    : _maxLogSizeBytes = _defaultMaxLogSizeBytes,
      _maxExportSizeBytes = _maxExportBytes,
      _usesProvidedLogFile = false,
      _loadsSettings = true,
      _eventTrail = AppEventTrail();

  @visibleForTesting
  AppLogger.forTesting({
    required File logFile,
    int maxLogSizeBytes = _defaultMaxLogSizeBytes,
    int maxExportSizeBytes = _maxExportBytes,
    bool initialized = true,
    int Function()? trailClock,
    bool loadsSettings = false,
  }) : _logFile = logFile,
       _initialized = initialized,
       _maxLogSizeBytes = maxLogSizeBytes,
       _maxExportSizeBytes = maxExportSizeBytes,
       _usesProvidedLogFile = true,
       _loadsSettings = loadsSettings,
       _eventTrail = AppEventTrail(clock: trailClock);

  static AppLogger get instance {
    _instance ??= AppLogger._();
    return _instance!;
  }

  @visibleForTesting
  static set instanceForTesting(AppLogger? logger) => _instance = logger;

  /// Opaque identifier generated once for the current app launch.
  String? get sessionId => _sessionId;

  /// Install a sink that receives every formatted log line.
  ///
  /// Used by the agent-test harness to mirror logs into the per-session
  /// `app.log` file. Only one sink at a time; calling again replaces it.
  void installSessionSink(void Function(String formattedLine) sink) {
    _sessionSink = sink;
  }

  /// Remove the session sink installed via [installSessionSink].
  void clearSessionSink() {
    _sessionSink = null;
  }

  /// Install the remote analytics sink. Called from main.dart once the
  /// ProviderContainer exists. Idempotent; a second call replaces the
  /// previous sink. Errors thrown by the sink are swallowed inside the
  /// dispatch helpers below — analytics failures must never affect
  /// logging itself.
  void installRemoteSink(analytics.AnalyticsService sink) {
    _remoteSink = sink;
    // The sink stamps this on every row it writes, so a direct logError or
    // logFatal cannot produce an unjoinable row.
    sink.bindSessionId(_sessionId);
  }

  /// Remove the remote sink installed via [installRemoteSink].
  void clearRemoteSink() {
    _remoteSink = null;
  }

  /// Install the content-free Sentry breadcrumb sink.
  void installBreadcrumbSink(BreadcrumbSink sink) {
    _breadcrumbSink = sink;
  }

  /// Remove the sink installed via [installBreadcrumbSink].
  void clearBreadcrumbSink() {
    _breadcrumbSink = null;
  }

  /// Forward one already-classified breadcrumb without blocking the caller.
  void addBreadcrumb(
    String eventName, {
    String? category,
    String? type,
    Map<String, Object?>? data,
  }) => _forwardBreadcrumb(
    _breadcrumbSink,
    eventName,
    category: category,
    type: type,
    data: data,
  );

  @visibleForTesting
  void clearEventTrailForTesting() => _eventTrail.clear();

  /// Forgets the event trail when optional reports become permitted, so no
  /// event or timing from a period without permission travels with them.
  void discardEventTrail() => _eventTrail.clear();

  /// Start foreground logging without waiting for private storage or plugins.
  ///
  /// The existing bounded, redacted pre-init queue owns entries until storage
  /// is ready. [init] remains the durable-readiness boundary for headless work.
  Future<void> start() async {
    _installOwnedFileLockErrnoReporter();
    if (_initialized || _storageInitialization != null) return;
    _sessionId ??= DateTime.now().millisecondsSinceEpoch.toRadixString(36);
    // An event-loop turn lets startup mount its surface before any plugin I/O.
    // This owned future catches/reports failures in _initializeLoggerStorage;
    // a timeout must never abandon storage work or start a second writer.
    _storageInitialization = Future<void>(() => _initializeLoggerStorage(this));
  }

  /// Wait for durable logging, joining an existing foreground initialization.
  Future<void> init() async {
    await start();
    await _storageInitialization;
  }

  void _completeInitialization({required bool logStartup}) {
    _initialized = true;

    _flushPreInitEntries();
    if (logStartup) _logStartup();
  }

  void _flushPreInitEntries() {
    if (_preInitEntries.isEmpty && _preInitCoalesced.isEmpty) return;

    final entries = _preInitEntries
        .where(
          (entry) =>
              entry.always || _settings.shouldLog(entry.category, entry.level),
        )
        .map((entry) => (entry.line, entry.accounting))
        .toList();
    for (final summary in _preInitCoalesced.entries) {
      final key = summary.key;
      if (!key.always && !_settings.shouldLog(key.category, key.level)) {
        continue;
      }
      final line = _formatPreInitSummary(key.eventId, key.step, summary.value);
      entries.add((line, null));
    }
    _preInitEntries.clear();
    _preInitCoalesced.clear();
    for (final (line, accounting) in entries) {
      _enqueueEntry(line, carried: accounting);
    }
  }

  /// Roll to a fresh generation when the app version changes.
  ///
  /// This previously wiped the log outright. An update is the single most
  /// likely moment for a regression to appear, and a user who updates and
  /// *then* reports a bug was sending an empty file — so the wipe destroyed
  /// evidence exactly when it mattered. Rolling keeps the pre-update history
  /// as a generation; retention and the size cap still bound growth.
  Future<void> _rollLogsOnVersionChange() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final packageInfo = await PackageInfo.fromPlatform();
      final currentVersion =
          '${packageInfo.version}+${packageInfo.buildNumber}';
      final lastVersion = prefs.getString(_lastVersionKey);

      if (lastVersion != null && lastVersion != currentVersion) {
        await _rollGenerations();
        // Recorded once the logger is initialized, so the new generation
        // opens by stating which upgrade produced it.
        _pendingVersionChange = '$lastVersion -> $currentVersion';
      }

      await prefs.setString(_lastVersionKey, currentVersion);
    } catch (e) {
      debugPrint(
        'Failed to check version for log rolling '
        '(errorType=${e.runtimeType})',
      );
    }
  }

  /// Restore the startup snapshot as soon as preferences are available.
  /// A later storage admission must not overwrite choices from the UI.
  void restoreSettings(SharedPreferences preferences) =>
      _restoreLoggerSettings(this, preferences);

  /// Load settings for headless callers that do not own a provider container.
  Future<void> _loadSettings() async {
    if (_settingsProvided) return;
    // An unreadable preferences store must not keep an opened log closed.
    final SharedPreferences prefs;
    try {
      prefs = await SharedPreferences.getInstance();
      // log-hygiene: ignore _degradeUnreadableLoggerSettings emits settings.logging_mode.degraded.
    } catch (error, stackTrace) {
      _degradeUnreadableLoggerSettings(this, error, stackTrace);
      return;
    }
    restoreSettings(prefs);
  }

  /// Update log settings (called when user changes settings)
  void updateSettings(LogSettings settings) {
    _settingsProvided = true;
    final previous = _settings;
    _settings = settings;
    if (_initialized &&
        (previous.loggingEnabled != settings.loggingEnabled ||
            previous.essentialEnabled != settings.essentialEnabled ||
            previous.troubleshootingEnabled !=
                settings.troubleshootingEnabled ||
            previous.analyticsEnabled != settings.analyticsEnabled ||
            previous.debugEnabled != settings.debugEnabled ||
            previous.retentionPeriod != settings.retentionPeriod)) {
      _logLoggingMode('changed');
    }
  }

  void _logLoggingMode(String phase) {
    event(
      LogEvents.settingsLogModeObserved,
      fields: {
        'phase': LogValue.token(phase),
        'loggingEnabled': LogValue.flag(_settings.loggingEnabled),
        'essentialEnabled': LogValue.flag(_settings.essentialEnabled),
        'troubleshootingEnabled': LogValue.flag(
          _settings.troubleshootingEnabled,
        ),
        'analyticsEnabled': LogValue.flag(_settings.analyticsEnabled),
        'debugEnabled': LogValue.flag(_settings.debugEnabled),
        'retention': LogValue.name(_settings.retentionPeriod),
      },
      // Disabling chatter must still leave a receipt explaining its absence.
      releaseVisible: true,
    );
  }

  /// Get current log settings
  LogSettings get settings => _settings;

  void _logStartup() {
    _logLoggingMode('startup');
    event(
      LogEvents.performanceAppSessionStarted,
      fields: {
        'platform': LogValue.token(Platform.operatingSystem),
        'debugMode': LogValue.flag(kDebugMode),
        'session': LogValue.token(_sessionId!),
      },
    );

    final versionChange = _pendingVersionChange;
    if (versionChange != null) {
      _pendingVersionChange = null;
      event(
        LogEvents.performanceAppUpdateObserved,
        fields: {
          ...appVersionFields(
            versionChange.split(' -> ').first,
            prefix: 'previous',
          ),
          ...appVersionFields(
            versionChange.split(' -> ').last,
            prefix: 'current',
          ),
          'historyRolled': LogValue.flag(true),
        },
      );
    }

    // Log detailed startup info asynchronously
    _logDetailedStartupInfo();
  }

  /// Log comprehensive startup information for debugging
  /// Runs asynchronously to not block app initialization
  Future<void> _logDetailedStartupInfo() async {
    try {
      await RenderModeChannel().observeActiveMode(this);
      await _logAppVersion();
      await _logDeviceInfo();
      // Sync state is logged later by SyncScheduler.initialize() once the
      // real settings have loaded from secure storage.
    } catch (e) {
      event(
        LogEvents.performanceStartupDetailTrace,
        error: e,
        localErrorDetail: true,
      );
    }
  }

  /// Log diagnostics that may only run after the local data identity has been
  /// selected from the restored Supabase session.
  Future<void> observeLocalDataStartupInfo(LocalDataIdentity identity) async {
    await _logStorageInfo(identity);
    await _logApiKeyStatus(identity);
  }

  /// Log app version and build number
  Future<void> _logAppVersion() async {
    try {
      final packageInfo = await PackageInfo.fromPlatform();
      event(
        LogEvents.performanceAppVersionObserved,
        fields: {
          'version': LogValue.token(packageInfo.version),
          ...appVersionFields(packageInfo.version),
          'build': LogValue.count(int.tryParse(packageInfo.buildNumber) ?? 0),
        },
      );
    } catch (e) {
      event(LogEvents.performanceAppVersionTrace, error: e);
    }
  }

  /// Log device model and OS version
  Future<void> _logDeviceInfo() async {
    try {
      final deviceInfo = DeviceInfoPlugin();
      String deviceDetails = '';

      if (Platform.isAndroid) {
        final info = await deviceInfo.androidInfo;
        deviceDetails =
            '${info.brand} ${info.model}, Android ${info.version.release} '
            '(SDK ${info.version.sdkInt})';
      } else if (Platform.isIOS) {
        final info = await deviceInfo.iosInfo;
        deviceDetails = '${info.model}, iOS ${info.systemVersion}';
      } else if (Platform.isWindows) {
        final info = await deviceInfo.windowsInfo;
        deviceDetails =
            '${info.productName}, Windows ${info.majorVersion}.'
            '${info.minorVersion} (Build ${info.buildNumber})';
      } else if (Platform.isMacOS) {
        final info = await deviceInfo.macOsInfo;
        deviceDetails = '${info.model}, macOS ${info.osRelease}';
      } else if (Platform.isLinux) {
        final info = await deviceInfo.linuxInfo;
        deviceDetails = info.prettyName;
      }

      if (deviceDetails.isNotEmpty) {
        event(
          LogEvents.performanceDeviceInfoObserved,
          fields: {
            'platform': LogValue.token(Platform.operatingSystem),
            'metadataAvailable': LogValue.flag(true),
          },
        );
      }
    } catch (e) {
      event(LogEvents.performanceDeviceInfoTrace, error: e);
    }
  }

  /// Log database size for diagnostics
  Future<void> _logStorageInfo(LocalDataIdentity identity) async {
    try {
      final dbFile = await AppDatabase.getDatabaseFile(identity: identity);
      if (await dbFile.exists()) {
        final stat = await dbFile.stat();
        event(
          LogEvents.storageDatabaseInfoObserved,
          fields: {
            'sizeBytes': LogValue.count(stat.size),
            'identityKind': LogValue.name(identity.kind),
          },
        );
      }
    } catch (e) {
      event(LogEvents.storageDatabaseInfoTrace, error: e);
    }
  }

  /// Log which API providers are configured (NOT the actual keys)
  Future<void> _logApiKeyStatus(LocalDataIdentity identity) async {
    try {
      final secureStorage = SecureStorageService(localDataIdentity: identity);
      final keys = await secureStorage.exportAllApiKeys();

      final configuredProviders = <String>[];
      for (final key in keys.keys) {
        if (keys[key] != null && keys[key]!.isNotEmpty) {
          // Only log the provider name, never the key itself
          configuredProviders.add(key.replaceAll('_api_key', ''));
        }
      }

      if (configuredProviders.isNotEmpty) {
        event(
          LogEvents.authApiProviderConfigurationObserved,
          fields: {
            'providerCount': LogValue.count(configuredProviders.length),
            'providers': LogValue.token(configuredProviders.join('_')),
          },
        );
      } else {
        event(
          LogEvents.authApiProviderConfigurationObserved,
          fields: {
            'providerCount': LogValue.count(0),
            'providers': LogValue.token('none'),
          },
        );
      }
    } catch (e) {
      event(LogEvents.authApiProviderConfigurationTrace, error: e);
    }
  }

  Future<void> _restrictLogFilePermissions() async {
    final path = _logFile?.path;
    if (path == null || (!Platform.isLinux && !Platform.isMacOS)) return;
    try {
      final result = await Process.run('chmod', ['600', path]);
      if (result.exitCode != 0) {
        debugPrint('Failed to restrict log permissions');
      }
    } catch (e) {
      debugPrint(
        'Failed to restrict log permissions (errorType=${e.runtimeType})',
      );
    }
  }

  Future<void> _rotateLogIfNeeded() async {
    if (_logFile == null) return;

    try {
      final stat = await _logFile!.stat();
      _currentLogSizeBytes = stat.size;
      if (_currentLogSizeBytes > _maxLogSizeBytes) {
        await _rollGenerations();
      }
    } catch (e) {
      debugPrint('Failed to rotate log (errorType=${e.runtimeType})');
    }
  }

  /// Roll the active log into `.1`, shifting older generations down.
  ///
  /// Replaces a truncate-in-place that discarded the oldest half of the file.
  /// That half is where a failure *starts* — by the time an error is visible,
  /// the request that caused it has usually already scrolled past — so the
  /// previous strategy reliably destroyed the most useful half of the history.
  /// Generations bound total size at `(_logGenerations + 1) * _maxLogSizeBytes`
  /// while keeping that context.
  Future<void> _rollGenerations() async {
    final logFile = _logFile;
    if (logFile == null) return;

    final basePath = logFile.path;
    Duration? droppedNewestAge;
    try {
      final oldest = File('$basePath.$_logGenerations');
      if (await oldest.exists()) {
        final newestTimestamp = await _newestTimestamp(oldest);
        final now = DateTime.now();
        final retention = _settings.retentionPeriod;
        final droppedInWindow =
            newestTimestamp != null &&
            (!retention.shouldCleanup ||
                newestTimestamp.isAfter(now.subtract(retention.duration)));
        await oldest.delete();
        if (droppedInWindow) {
          final age = now.difference(newestTimestamp);
          droppedNewestAge = age.isNegative ? Duration.zero : age;
        }
      }

      for (var index = _logGenerations - 1; index >= 1; index--) {
        final generation = File('$basePath.$index');
        if (await generation.exists()) {
          await generation.rename('$basePath.${index + 1}');
        }
      }

      if (await logFile.exists()) {
        await logFile.rename('$basePath.1');
      }
      await logFile.create();
      await _restrictLogFilePermissions();
      _currentLogSizeBytes = 0;
    } catch (e) {
      debugPrint('Failed to roll log generations (errorType=${e.runtimeType})');
    }

    final age = droppedNewestAge;
    if (age != null) {
      event(
        LogEvents.storageLogCleanupDegraded,
        fields: {'ageMs': LogValue.elapsed(age)},
      );
    }
  }

  /// The newest entry timestamp in [file], read from its tail only.
  ///
  /// Deliberately not `readAsString()`: a generation is now 20 MiB, this runs
  /// inside the write chain during rotation, and the newest entry is by
  /// definition at the end. Reading the whole file to find it would stall
  /// logging for a full-file read plus a regex scan over 20 MiB — on the very
  /// path that is supposed to be cheap.
  Future<DateTime?> _newestTimestamp(File file) async {
    const tailBytes = 64 * 1024;
    final length = await file.length();
    final start = length > tailBytes ? length - tailBytes : 0;
    final bytes = await file.openRead(start).expand((chunk) => chunk).toList();
    // A tail cut mid-character yields replacement chars, never an exception;
    // the timestamp pattern is anchored per line so a broken first line is
    // simply skipped.
    final content = utf8.decode(bytes, allowMalformed: true);
    DateTime? newest;
    for (final match in _persistedTimestampPattern.allMatches(content)) {
      final parsed = DateTime.tryParse(match.group(1)!.replaceFirst(' ', 'T'));
      if (parsed != null && (newest == null || parsed.isAfter(newest))) {
        newest = parsed;
      }
    }
    return newest;
  }

  /// Describe every file the history is assembled from.
  ///
  /// See [describeLogSourceInventory] for why every export states its
  /// sources and the logging state.
  Future<String> describeLogSources() {
    return runSerializedLogFileOperation(
      (file) => describeLogSourceInventory(
        loggingEnabled: _settings.loggingEnabled,
        logFile: file,
        generations: _logGenerations,
      ),
    );
  }

  /// Project local logs to the finite metadata schema permitted to leave the
  /// device in support submissions or manual exports.
  ///
  /// Free-form messages, stack frames, paths, identifiers, and malformed rows
  /// are intentionally omitted rather than redacted heuristically.
  static String projectSupportLogMetadata(String content) =>
      SupportLogProjection.project(content);

  /// Emits a source-declared event with typed, privacy-safe fields.
  ///
  /// [errorMetadata] supplies safe error metadata when [error] is absent.
  /// [localErrorDetail] opts into bounded, redacted local error detail for
  /// converted legacy sites that previously wrote it through
  /// [debug], [info], [warning], or [error]. It defaults to false to preserve
  /// the omission contract for sensitive surfaces.
  /// [localOnly] keeps internal logging/retention failures out of telemetry.
  void event(
    LogEvent event, {
    Map<String, LogValue> fields = const {},
    Object? error,
    ({LogValue type, String code, String bucket})? errorMetadata,
    StackTrace? stackTrace,
    bool releaseVisible = false,
    bool localErrorDetail = false,
    bool localOnly = false,
  }) {
    final parts = <String>['event=${event.id}'];
    final remoteFields = <String, LogValue>{};

    bool hasValidField(String key, LogValue value, {required bool asserted}) {
      final isReserved = key == 'event' || key == 'errorType';
      if (asserted) {
        assert(!isReserved, 'Structured event field "$key" is reserved.');
      }
      if (isReserved) return false;

      final hasValidKey = _structuredEventFieldKeyPattern.hasMatch(key);
      if (asserted) {
        assert(
          hasValidKey,
          'Structured event field "$key" has an invalid name.',
        );
      }
      if (!hasValidKey) return false;

      final hasValidValue = key == 'model' || key == 'modelId'
          ? LogValue.modelId(value.encoded).encoded == value.encoded
          : (event.id == 'chat.turn.first_token' &&
                    isFirstTokenField(key, value.encoded)) ||
                _structuredEventFieldValuePattern.hasMatch(value.encoded);
      if (asserted) {
        assert(
          hasValidValue,
          'Structured event field "$key" has an invalid encoded value.',
        );
      }
      return hasValidValue;
    }

    void addField(String key, LogValue value) {
      parts.add('$key=${value.encoded}');
      remoteFields[key] = value;
    }

    for (final entry in fields.entries) {
      if (!hasValidField(entry.key, entry.value, asserted: true)) continue;
      addField(entry.key, entry.value);
    }

    if (error is LoggableError) {
      final carriedFields = <MapEntry<String, LogValue>>[];
      try {
        for (final entry in error.fields.entries) {
          if (remoteFields.containsKey(entry.key) ||
              !hasValidField(entry.key, entry.value, asserted: false)) {
            continue;
          }
          carriedFields.add(entry);
        }
      } catch (fieldError) {
        debugPrint(
          'Failed to validate carried log fields '
          '(errorType=${fieldError.runtimeType})',
        );
      }

      // Reserve one slot for the trail. Keep all explicit fields and report
      // the omission when the full set of carried fields does not fit.
      const ordinaryFieldCapacity = _maxRemoteFieldCount - 1;
      if (remoteFields.length + carriedFields.length <= ordinaryFieldCapacity) {
        for (final entry in carriedFields) {
          addField(entry.key, entry.value);
        }
      } else if (carriedFields.isNotEmpty &&
          remoteFields.length < _maxRemoteFieldCount &&
          !remoteFields.containsKey(_carriedFieldsDroppedKey)) {
        addField(
          _carriedFieldsDroppedKey,
          LogValue.count(carriedFields.length),
        );
      }
    }
    // Preserve remote field limits and existing event fields. The stable code
    // already has its own telemetry envelope slot; local exports need it too.
    if (error is LoggableError && !remoteFields.containsKey('errorCode')) {
      parts.add('errorCode=${LogValue.errorCode(error.errorCode).encoded}');
    }
    final type = error == null
        ? errorMetadata?.type
        : LogValue.errorType(error);
    if (type != null) parts.add('errorType=${type.encoded}');

    final message = _boundedStructuredMessage(parts);
    final localStack = event.outcome == LogOutcome.failed ? stackTrace : null;
    final localError = localErrorDetail ? error : null;
    final remoteErrorCode = error is LoggableError
        ? error.errorCode
        : remoteFields[LogFields.errorCode]?.encoded ??
              (error == null
                  ? errorMetadata?.code
                  : stableDiagnosticErrorCode(error, event.category.name));
    final remoteBlocked = event.localOnly || localOnly;
    if (!remoteBlocked && (error != null || errorMetadata != null)) {
      _recordErrorStats(error, errorMetadata?.bucket);
    }
    if (!releaseVisible) {
      _write(
        event.level,
        message,
        category: event.category,
        error: _localError(event, error, localError, message, remoteErrorCode),
        stackTrace: localStack,
        remoteEvent: event.id,
        remoteOptIn: event.remote,
        remoteBlocked: remoteBlocked,
        remoteFields: remoteFields,
        remoteErrorCode: remoteErrorCode,
      );
      return;
    }

    if (!remoteBlocked &&
        (event.level == LogLevel.warning ||
            event.level == LogLevel.error ||
            (event.remote && event.level != LogLevel.debug))) {
      _recordEventTrail(event.id);
      // Same breadcrumb as an ordinary row, for exactly the rows on the trail.
      _forwardBreadcrumb(
        _breadcrumbSink,
        event.id,
        encoded: true,
        category: 'app',
        type: 'default',
        data: _EncodedLogFields(remoteFields),
      );
      _sendToRemote(
        event.level,
        category: event.category,
        error: error,
        stackTrace: localStack ?? StackTrace.current,
        event: event.id,
        fields: remoteFields,
        errorCode: remoteErrorCode,
        trail: _encodeEventTrail(),
      );
    }
    _emitStructured(
      _formatEntry(
        event.level,
        message,
        category: event.category,
        error: localError,
        stackTrace: localStack,
      ),
    );
  }

  void _emitStructured(String line) {
    debugPrint(line);
    _writeSessionMetadata(line);
    _enqueueEntry(line, always: true);
  }

  void _writeSessionMetadata(String metadata) {
    final sessionSink = _sessionSink;
    if (sessionSink == null) return;
    try {
      sessionSink(metadata);
      // ignore: empty_catches
    } catch (_) {
      // Sink failures (agent-test harness file write) must never break
      // app logging. Logging this through AppLogger would recurse.
    }
  }

  Future<void> _write(
    LogLevel level,
    String message, {
    LogCategory? category,
    Object? error,
    StackTrace? stackTrace,
    String? remoteEvent,
    bool remoteOptIn = false,
    bool remoteBlocked = false,
    Map<String, LogValue>? remoteFields,
    String? remoteErrorCode,
  }) async {
    final isRemoteLevel = level == LogLevel.warning || level == LogLevel.error;
    final shouldSendRemote =
        !remoteBlocked &&
        (isRemoteLevel || (remoteOptIn && level != LogLevel.debug));
    if (!remoteBlocked && remoteEvent != null && level != LogLevel.debug) {
      _recordEventTrail(remoteEvent);
      _forwardBreadcrumb(
        _breadcrumbSink,
        remoteEvent,
        encoded: true,
        category: 'app',
        type: 'default',
        data: remoteFields == null ? null : _EncodedLogFields(remoteFields),
      );
    }
    // A promoted info event is a remote row in every meaningful sense, so it
    // carries the same bounded antecedent context as warning and error rows.
    final trail = shouldSendRemote ? _encodeEventTrail() : null;
    final (entry, charge) = _formatWrite(
      level,
      message,
      category: category,
      error: error,
      stackTrace: stackTrace,
      sessionId: isRemoteLevel ? _sessionId : null,
    );
    final isAgentTestEvent = category == LogCategory.agent;
    if (isAgentTestEvent && _sessionSink != null) {
      _writeSessionMetadata(
        SupportLogProjection.formatAgentSessionMetadata(
          level.name,
          message,
          error: error,
          agentSessionFields: _agentSessionFields,
        ),
      );
    }
    if (!_settings.shouldLog(category, level)) {
      if (kDebugMode) debugPrint('[FILTERED] $entry');
      return;
    }

    if (kDebugMode) debugPrint(entry);

    if (!isAgentTestEvent) {
      _writeSessionMetadata(entry);
    }

    _enqueueEntry(entry, level: level, category: category, carried: charge);

    // Remote telemetry receives the same structured metadata boundary.
    if (shouldSendRemote) {
      _sendToRemote(
        level,
        category: category,
        error: error is _FrameworkError ? error.original : error,
        stackTrace: stackTrace ?? StackTrace.current,
        event: remoteEvent,
        fields: remoteFields,
        errorCode: remoteErrorCode,
        trail: trail,
      );
    }
  }

  void _recordEventTrail(String eventId) {
    try {
      _eventTrail.record(eventId);
    } catch (error) {
      debugPrint(
        'Failed to record event trail (errorType=${error.runtimeType})',
      );
    }
  }

  String? _encodeEventTrail() {
    try {
      return _eventTrail.encode();
    } catch (error) {
      debugPrint(
        'Failed to encode event trail (errorType=${error.runtimeType})',
      );
      return null;
    }
  }

  /// Queue one formatted entry for the next append.
  ///
  /// Every durable write goes through here — the general path and the
  /// structured recovery/sync checkpoints alike — so all entries share one
  /// serialized chain and cannot be reordered relative to each other.
  void _enqueueEntry(
    String entry, {
    LogLevel level = LogLevel.info,
    LogCategory? category,
    bool always = false,
    _EntryAccounting? carried,
  }) {
    if (!_initialized) {
      if (_preInitEntries.length == _maxPreInitEntries) {
        final oldest = _preInitEntries.removeAt(0);
        final charge = oldest.accounting;
        final eventId = charge?.eventId ?? _preInitEventId(oldest.line);
        // Only source-registered IDs enter the map. Never retain message,
        // exception, field values, IDs or stack content as aggregation keys.
        final key = (
          eventId: _preInitEvents.containsKey(eventId) ? eventId! : 'legacy',
          step: charge == null ? _preInitStartupStep(oldest.line) : charge.step,
          level: oldest.level,
          category: oldest.category,
          always: oldest.always,
        );
        _preInitCoalesced.update(key, (count) => count + 1, ifAbsent: () => 1);
      }
      _preInitEntries.add((
        line: entry,
        level: level,
        category: category,
        always: always,
        accounting: carried,
      ));
      return;
    }
    if (_logFile == null) return;
    final bytes = carried?.bytes ?? utf8.encode('$entry\n').length;
    final terminal = carried?.terminal ?? _terminalEventPattern.hasMatch(entry);
    var batch = _pendingBatch;
    if (batch == null) {
      batch = _LogWriteBatch();
      _pendingBatch = batch;
      _queuedBatches.add(batch);
      _writeQueue = _drainLogEntries(this, _writeQueue, batch);
    }
    if (bytes > _maxAppendBytes) {
      batch.dropped++;
      if (terminal) batch.terminalDropped++;
      return;
    }
    // Retain the newest failure under pressure. Every discarded entry is
    // counted on its original batch, preserving ordering around clear/read.
    while (_queuedBytes + bytes > _maxQueuedBytes && _queuedBytes > 0) {
      final ordinary = _queuedBatches
          .expand((b) => b.entries)
          .where((entry) => !entry.terminal)
          .firstOrNull;
      final oldest = _queuedBatches.firstWhere(
        (b) => ordinary == null
            ? b.entries.isNotEmpty
            : b.entries.contains(ordinary),
      );
      final removed = ordinary ?? oldest.entries.first;
      oldest.entries.remove(removed);
      _queuedBytes -= removed.bytes;
      oldest.dropped++;
      if (removed.terminal) oldest.terminalDropped++;
    }
    batch.entries.add((text: entry, bytes: bytes, terminal: terminal));
    _queuedBytes += bytes;
  }

  // An operation seals the coalescing window synchronously, before waiting
  // for earlier I/O. Later submissions must get a distinct queue position.
  void _sealPendingEntries() => _pendingBatch = null;

  /// Wait for storage admission and for the serialized file queue to settle.
  Future<void> waitForPendingWrites() async {
    await _storageInitialization;
    while (true) {
      final pending = _writeQueue;
      await pending;
      if (identical(pending, _writeQueue)) return;
    }
  }

  /// Serialize a log-file operation with all logger writes.
  ///
  /// Cleanup, clear, export, and support reads use this boundary so no service
  /// can truncate or rewrite the file concurrently with an append.
  Future<T> runSerializedLogFileOperation<T>(
    Future<T> Function(File logFile) operation,
  ) {
    return _runSerializedLogFileOperation(this, operation);
  }

  /// Serialize a whole-history operation with all logger writes.
  ///
  /// Archived generations are provided oldest-first. Callers decide which
  /// files exist so they can treat a missing active file independently from
  /// any durable history that remains.
  Future<T> runSerializedLogHistoryOperation<T>(
    Future<T> Function(File activeFile, List<File> generations) operation,
  ) {
    return _runSerializedLogHistoryOperation(this, operation);
  }

  /// Send log to remote analytics service (Supabase)
  void _sendToRemote(
    LogLevel level, {
    LogCategory? category,
    Object? error,
    StackTrace? stackTrace,
    String? event,
    Map<String, LogValue>? fields,
    String? errorCode,
    String? trail,
  }) {
    final analyticsService = _remoteSink;
    if (analyticsService == null) return;
    try {
      final legacyFields = <String, dynamic>{
        if (category != null) 'category': category.name,
      };
      final resolvedErrorCode =
          errorCode ??
          (error == null
              ? null
              : stableDiagnosticErrorCode(error, category?.name ?? 'general'));
      final forwardedFields = _fieldsWithTrail(fields, trail, event: event)
          ?.map(
            (key, value) => MapEntry(
              key,
              key.toLowerCase().contains('errortype') ||
                      key.toLowerCase().contains('errorruntimetype') ||
                      supportErrorTypes.contains(value.encoded) ||
                      value.encoded == 'ApplicationError'
                  ? LogValue.errorCode(
                      resolvedErrorCode ??
                          unknownDiagnosticErrorCode(
                            category?.name ?? 'general',
                          ),
                    )
                  : value,
            ),
          );
      // Generic error detail is local-only, even when its token is grammatical.
      forwardedFields?.remove(LogFields.errorDetail);
      analyticsService.logEvent(
        event ??
            (level == LogLevel.error ? 'app_log_error' : 'app_log_warning'),
        level: switch (level) {
          LogLevel.debug => analytics.LogLevel.debug,
          LogLevel.info => analytics.LogLevel.info,
          LogLevel.warning => analytics.LogLevel.warning,
          LogLevel.error => analytics.LogLevel.error,
        },
        extraData: event == null && legacyFields.isNotEmpty
            ? legacyFields
            : null,
        fields: forwardedFields,
        errorCode:
            resolvedErrorCode == null ||
                reviewedRemoteErrorCodes.contains(resolvedErrorCode)
            ? resolvedErrorCode
            : AgentFaultCode.unknown,
        stackDigest: _stackDigest(stackTrace),
        sessionId: _sessionId,
      );
    } catch (e) {
      // Don't let analytics errors affect app functionality. Avoid forwarding
      // exception text through debugPrint, which Sentry may intercept.
      debugPrint(
        'Failed to send remote analytics '
        '(errorType=${e.runtimeType})',
      );
    }
  }

  Map<String, LogValue>? _fieldsWithTrail(
    Map<String, LogValue>? fields,
    String? trail, {
    String? event,
  }) {
    final capacity = event == 'settings.snapshot.observed'
        ? settingsSnapshotKeys.length
        : _maxRemoteFieldCount;
    if (trail == null) return _eventFieldsOrNull(fields);
    final result = <String, LogValue>{};
    for (final entry
        in fields?.entries ?? const <MapEntry<String, LogValue>>[]) {
      if (result.length == capacity) break;
      result[entry.key] = entry.value;
    }
    // Explicit fields and the overflow counter outrank the contextual trail.
    // A full ordinary-field payload therefore remains intact at the ceiling.
    if (result.length == capacity) return result;
    result['trail'] = LogValue.eventTrail(trail);
    return result;
  }

  Map<String, LogValue>? _eventFieldsOrNull(Map<String, LogValue>? fields) {
    return fields == null || fields.isEmpty ? null : fields;
  }

  static String? _stackDigest(StackTrace? stackTrace) {
    if (stackTrace == null) return null;
    final frames = <String>[];
    final framePattern = RegExp(
      r'(package:unboundchat/[^\s):]+):(\d+)(?::\d+)?',
    );
    for (final line in stackTrace.toString().split('\n')) {
      final match = framePattern.firstMatch(line);
      if (match == null) continue;
      frames.add('${match.group(1)}:${match.group(2)}');
      if (frames.length == 8) break;
    }
    if (frames.isEmpty) return null;
    return sha256
        .convert(utf8.encode(frames.join('\n')))
        .toString()
        .substring(0, 32);
  }

  /// Log debug message
  void debug(String message, {LogCategory? category}) {
    _write(LogLevel.debug, message, category: category);
  }

  /// Log info message
  void info(String message, {LogCategory? category}) {
    _write(LogLevel.info, message, category: category);
  }

  /// Log warning message
  void warning(String message, {Object? error, LogCategory? category}) {
    _write(LogLevel.warning, message, category: category, error: error);
  }

  /// Log error message
  void error(
    String message, [
    Object? error,
    StackTrace? stackTrace,
    LogCategory? category,
  ]) {
    _write(
      LogLevel.error,
      message,
      category: category,
      error: error,
      stackTrace: stackTrace,
    );
    _recordErrorStats(error);
  }

  void _recordErrorStats(Object? error, [String? bucket]) {
    if (error != null ? error is! LoggableError : bucket != null) {
      _uncodedErrorCount += 1;
    }
    final errorType =
        (error == null ? bucket : null) ?? sessionStatsErrorBucket(error);
    _errorTypeCount[errorType] = (_errorTypeCount[errorType] ?? 0) + 1;
  }

  // ============ Session Stats ============

  /// Get session statistics (for debugging/export)
  Map<String, dynamic> getSessionStats() {
    return {
      'session_id': _sessionId,
      'api_requests': _apiRequestCount,
      'api_errors': _apiErrorCount,
      'error_rate': _apiRequestCount > 0
          ? (_apiErrorCount / _apiRequestCount * 100).toStringAsFixed(1)
          : '0',
      'models_used': _modelUsageCount,
      'error_types': _errorTypeCount,
      'uncoded_errors': _uncodedErrorCount,
    };
  }

  /// Log session summary (call before app closes or periodically)
  void logSessionSummary() {
    event(
      LogEvents.performanceSessionSummaryObserved,
      fields: {
        'apiRequests': LogValue.count(_apiRequestCount),
        'apiErrors': LogValue.count(_apiErrorCount),
        'modelsUsed': LogValue.count(_modelUsageCount.length),
        'modelSelections': LogValue.count(
          _modelUsageCount.values.fold(0, (total, count) => total + count),
        ),
        'errorTypes': LogValue.count(_errorTypeCount.length),
        'errorOccurrences': LogValue.count(
          _errorTypeCount.values.fold(0, (total, count) => total + count),
        ),
        'uncodedErrors': LogValue.count(_uncodedErrorCount),
      },
    );
  }

  /// Get the log file path
  Future<String?> getLogFilePath() async {
    return _logFile?.path;
  }

  /// Get log content for local, on-device inspection.
  ///
  /// Spans every retained generation. Redaction already ran at write time;
  /// running it again here is deliberate defence in depth — it also covers
  /// any line written before this version shipped.
  ///
  /// [tailChars] bounds the result to the newest N characters. The in-app
  /// viewer passes a bound because it renders the whole string into a single
  /// selectable widget: entries now carry messages and stack frames, so the
  /// history reaches megabytes where the old metadata-only file never did,
  /// and an unbounded read would jank or exhaust memory on mobile. Exports
  /// deliberately pass no bound.
  Future<String> getLogContent({int? tailChars}) {
    return _getLogContent(this, tailChars: tailChars);
  }

  /// Get the strict metadata-only projection permitted to leave the device.
  Future<String> getSupportLogContent() async {
    return _getSupportLogContent(this);
  }

  /// Clear all logs.
  Future<void> clearLogs() async {
    await runSerializedLogHistoryOperation((logFile, generations) async {
      for (final generation in generations) {
        if (await generation.exists()) await generation.delete();
      }
      if (await logFile.exists()) {
        await logFile.writeAsString('');
        _currentLogSizeBytes = 0;
      }
      _pendingAppendFailure = null;
    });
    event(LogEvents.storageDiagnosticLogsClearOk);
  }

  /// Export logs for sharing
  ///
  /// On desktop (Windows/macOS/Linux): Opens file picker to choose save location
  /// On mobile (Android/iOS): Opens system share dialog
  Future<void> exportLogs({
    LogExportMode mode = LogExportMode.fullDiagnostic,
    Rect? sharePositionOrigin,
  }) async {
    await _exportLogs(
      this,
      mode: mode,
      sharePositionOrigin: sharePositionOrigin,
    );
  }

  /// Distinguishes a saved file from a cancelled native save dialog.
  Future<bool> exportLogsWithOutcome({
    LogExportMode mode = LogExportMode.fullDiagnostic,
    Rect? sharePositionOrigin,
  }) => _exportLogs(this, mode: mode, sharePositionOrigin: sharePositionOrigin);

  @visibleForTesting
  static String buildExportHeaderForTesting({
    required LogExportMode mode,
    required DateTime exportedAt,
    String appVersion = '1.2.3',
    String buildNumber = '456',
    String platform = 'test-platform',
    String deviceModel = 'test-device',
    String osVersion = 'test-os',
    String sessionId = 'test-session',
  }) => _buildExportHeader(
    mode: mode,
    exportedAt: exportedAt,
    metadata: mode == LogExportMode.fullDiagnostic
        ? (
            appVersion: appVersion,
            buildNumber: buildNumber,
            platform: platform,
            deviceModel: deviceModel,
            osVersion: osVersion,
            sessionId: sessionId,
          )
        : null,
  );
}

/// Provider for the app logger
final appLoggerProvider = Provider<AppLogger>((ref) {
  return AppLogger.instance;
});
