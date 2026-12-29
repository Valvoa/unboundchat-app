// SPDX-License-Identifier: MIT
part of '../app_logger.dart';

/// The lock library stays logger-free for release tooling, so the log
/// installs the reporter for its errno evidence on the starting isolate.
/// The lock reports on the isolate that called it, never on its worker.
/// Idempotent: a repeated or headless start keeps the installed reporter.
void _installOwnedFileLockErrnoReporter() {
  OwnedFileLock.errnoReadingsReporter ??= _logOwnedFileLockErrnoReadings;
}

/// Two differing errno readings after a failed file lock: numbers, platform
/// and runtime only, never a path.
void _logOwnedFileLockErrnoReadings(OwnedFileLockErrnoReadings readings) {
  AppLogger.instance.event(
    LogEvents.storageOwnedFileLockErrnoDegraded,
    fields: {
      'firstErrno': LogValue.number(readings.firstErrno),
      'secondErrno': LogValue.number(readings.secondErrno),
      'platform': LogValue.name(readings.platform),
      'runtime': LogValue.name(readings.runtime),
    },
  );
}

/// Restore preferences at the startup boundary, before storage admission ends.
void _restoreLoggerSettings(AppLogger logger, SharedPreferences preferences) {
  if (logger._settingsProvided) return;
  try {
    logger.updateSettings(LogSettings.fromPreferences(preferences));
  } catch (error, stackTrace) {
    // A failed read does not prove the user never opted out.
    logger.updateSettings(const LogSettings(troubleshootingEnabled: false));
    logger.event(
      LogEvents.settingsLogModeDegraded,
      fields: {
        'phase': LogValue.token('startup_load'),
        'errorCode': LogValue.errorCode(
          stableDiagnosticErrorCode(error, 'storage'),
        ),
      },
      error: error,
      stackTrace: stackTrace,
      releaseVisible: true,
    );
  }
}

/// Preferences could not be opened during storage admission. The log file is
/// usable, so admission continues with the same conservative settings as a
/// failed read. Settings stay unprovided so a later [AppLogger.restoreSettings]
/// still applies the user's stored choices.
void _degradeUnreadableLoggerSettings(
  AppLogger logger,
  Object error,
  StackTrace stackTrace,
) {
  logger._settings = const LogSettings(troubleshootingEnabled: false);
  logger.event(
    LogEvents.settingsLogModeDegraded,
    fields: {
      'phase': LogValue.token('startup_load'),
      'errorCode': LogValue.errorCode(
        stableDiagnosticErrorCode(error, 'storage'),
      ),
    },
    error: error,
    stackTrace: stackTrace,
    releaseVisible: true,
  );
}

enum _LoggerStoragePhase {
  directory,
  fileOpen,
  permissions,
  versionRoll,
  sizeRotation,
  settings,
}

/// The only owner of storage admission. No file writes can race this work:
/// _initialized is published only after permissions, rotation and settings.
Future<void> _initializeLoggerStorage(AppLogger logger) async {
  final total = Stopwatch()..start();
  final timings = <String, Duration>{};
  var phase = _LoggerStoragePhase.directory;
  Future<T> measure<T>(
    _LoggerStoragePhase name,
    Future<T> Function() operation,
  ) async {
    phase = name;
    final watch = Stopwatch()..start();
    try {
      return await operation();
    } finally {
      timings[name.name] = watch.elapsed;
    }
  }

  try {
    if (!logger._usesProvidedLogFile) {
      final dir = await measure(
        _LoggerStoragePhase.directory,
        AppDirectories.getLogsDirectory,
      );
      logger._logFile = File('${dir.path}/${AppLogger._logFileName}');
    }
    await _withLogHistoryLock(logger, logger._logFile!, () async {
      final File logFile = logger._logFile!;
      await measure(_LoggerStoragePhase.fileOpen, () async {
        if (!await logFile.exists()) {
          await logFile.create(recursive: true);
        }
        logger._currentLogSizeBytes = await logFile.length();
      });
      if (!logger._usesProvidedLogFile) {
        await measure(
          _LoggerStoragePhase.permissions,
          logger._restrictLogFilePermissions,
        );
        await measure(
          _LoggerStoragePhase.versionRoll,
          logger._rollLogsOnVersionChange,
        );
        await measure(
          _LoggerStoragePhase.sizeRotation,
          logger._rotateLogIfNeeded,
        );
      }
      if (logger._loadsSettings) {
        await measure(_LoggerStoragePhase.settings, logger._loadSettings);
      }
    });
    logger._completeInitialization(logStartup: !logger._usesProvidedLogFile);
    logger.event(
      LogEvents.performanceLoggerStorageObserved,
      fields: loggerStorageTimingFields(timings, total.elapsed),
    );
  } catch (error) {
    logger.event(
      LogEvents.performanceLoggerStorageDegraded,
      fields: {
        'phase': LogValue.name(phase),
        ...loggerStorageTimingFields(timings, total.elapsed),
      },
      error: error,
      releaseVisible: true,
    );
    // A settled failure may be retried by init; never replace live I/O.
    logger._storageInitialization = null;
  }
}

// Finite vocabulary bounds overflow RAM even if every field value differs.
final _preInitEvents = {for (final event in LogEvents.values) event.id: event};
final _preInitEventPattern = RegExp(r'\] event=([a-z0-9_.]+)(?: |$)');

// Preserve the owner of generic startup failures without using arbitrary field
// values as keys. Unknown steps coalesce with the event's unspecified owner.
enum _PreInitStartupStep {
  logger,
  preferences,
  serviceProviders,
  keyring,
  retiredHomePreference,
  authRestore,
  localData,
  authCallbacks,
  independentServices,
  desktopServices,
  appLock,
  sentry,
  firstLaunchMetric,
  uncleanShutdownMarker,
  localDataStartupInfo,
  databaseFileResolution,
  logCleanup,
  audioCueInitialization,
  engagementStartupEvents,
  windowStateInitialization,
  settingsSnapshot,
}

final _preInitStartupSteps = {
  for (final step in _PreInitStartupStep.values)
    LogValue.name(step).encoded: step,
};
final _preInitStepPattern = RegExp(r' step=([a-z0-9_]+)(?: |$)');

_PreInitStartupStep? _preInitStartupStep(String line) {
  final errorStart = line.indexOf('\n  Error type: ');
  final header = errorStart < 0 ? line : line.substring(0, errorStart);
  final step = _preInitStepPattern.firstMatch(header)?.group(1);
  return _preInitStartupSteps[step];
}

// These rows must remain structured so metadata-only exports retain counts.
// Render directly into the existing write batch, avoiding a second telemetry
// send (each original event already passed through its reporting boundary).
String _formatPreInitSummary(
  String eventId,
  _PreInitStartupStep? step,
  int count,
) {
  final original = _preInitEvents[eventId];
  final event = original ?? LogEvents.performanceLoggerStorageDegraded;
  final fields = <String, LogValue>{
    if (original == null) 'phase': LogValue.token('pre_init_buffer'),
    'count': LogValue.count(count),
    if (step != null) 'step': LogValue.name(step),
    'coalesced': LogValue.flag(true),
    if (original == null) 'source': LogValue.token('legacy'),
  };
  return _formatEntry(
    event.level,
    'event=${event.id} ${fields.entries.map((field) => '${field.key}=${field.value.encoded}').join(' ')}',
    category: event.category,
  );
}
