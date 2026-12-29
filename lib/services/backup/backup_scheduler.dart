// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:shared_preferences/shared_preferences.dart';
import 'package:workmanager/workmanager.dart';

import '../../core/local_data/local_data_identity.dart';
import '../../core/utils/sensitive_data_redactor.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import '../storage/secure_storage_service.dart';
import 'backup_job_engine.dart';
import 'backup_models.dart';
import 'backup_run_ledger.dart';
import 'backup_service.dart';

part 'backup_scheduler_isolate.dart';

const _kBackupTaskUniqueName = 'unboundchat_scheduled_backup_task';

/// Single source of truth for last backup time
/// This key is shared with backup_provider.dart's updateLastBackupInfo()
const _kLastBackupTimestampKey = 'last_backup_timestamp';

/// Legacy key - kept for migration from older versions
const _kLegacyLastAutoBackupKey = 'last_auto_backup_time';

const _kScheduledBackupEnabledKey = 'scheduled_backup_enabled';
const _kScheduledBackupFrequencyKey = 'scheduled_backup_frequency';
const _kScheduledBackupTimeHourKey = 'scheduled_backup_time_hour';
const _kScheduledBackupTimeMinuteKey = 'scheduled_backup_time_minute';
const _kScheduledBackupWifiOnlyKey = 'scheduled_backup_wifi_only';
const _kScheduledBackupSettingsJsonKey = 'scheduled_backup_settings';

/// Callback type for when a scheduled backup should be executed
typedef ScheduledBackupCallback = Future<void> Function();

Future<void>? _backupIsolateErrorDrain;

Future<void> _drainBackupIsolateErrorJournal() {
  final activeDrain = _backupIsolateErrorDrain;
  if (activeDrain != null) return activeDrain;

  final drain = _performBackupIsolateErrorDrain();
  _backupIsolateErrorDrain = drain;
  return drain.whenComplete(() {
    if (identical(_backupIsolateErrorDrain, drain)) {
      _backupIsolateErrorDrain = null;
    }
  });
}

Future<void> _performBackupIsolateErrorDrain() async {
  try {
    final prefs = await SharedPreferences.getInstance();
    final records = await BackupIsolateErrorJournal(prefs).take();
    for (final record in records) {
      AppLogger.instance.event(
        record.errorCode == 'timeout'
            ? LogEvents.backupAsyncOperationTimedOut
            : LogEvents.backupIsolateTaskFailed,
        fields: backupIsolateErrorFields(
          taskName: record.taskName,
          phase: record.phase.storageValue,
          errorCode: record.errorCode,
          errorRuntimeType: record.errorRuntimeType,
          occurredAt: record.occurredAt,
        ),
      );
    }
  } catch (error, stackTrace) {
    final reason = error is BackupIsolateJournalFormatException
        ? error.reason
        : BackupIsolateJournalFailureReason.readFailed;
    AppLogger.instance.event(
      LogEvents.backupIsolateErrorJournalDegraded,
      fields: backupIsolateJournalFailureFields(reason: reason),
      error: error,
      stackTrace: stackTrace,
    );
  }
}

/// Rejects stale backup completions and lets partition cutovers wait until
/// account-bound backup work has released its database and storage graph.
final class BackupExecutionLease {
  BackupExecutionLease._({
    required this.identity,
    required this.generation,
    required Completer<void> completion,
  }) : _completion = completion;

  final LocalDataIdentity identity;
  final int generation;
  final Completer<void> _completion;
}

/// Coordinates scheduled backup work across local-data partition changes.
/// Leases reject stale commits and let cutovers await active work before resume.
final class BackupPartitionLifecycle {
  var _generation = 0;
  var _acceptingWork = true;
  final Set<BackupExecutionLease> _active = {};

  BackupExecutionLease? begin(LocalDataIdentity identity) {
    if (!_acceptingWork) return null;
    final lease = BackupExecutionLease._(
      identity: identity,
      generation: _generation,
      completion: Completer<void>(),
    );
    _active.add(lease);
    return lease;
  }

  bool isCurrent(
    BackupExecutionLease lease,
    LocalDataIdentity activeIdentity,
  ) =>
      _acceptingWork &&
      lease.generation == _generation &&
      lease.identity == activeIdentity &&
      _active.contains(lease);

  Future<bool> commitIfCurrent({
    required BackupExecutionLease lease,
    required LocalDataIdentity activeIdentity,
    required Future<void> Function(LocalDataIdentity identity) commit,
  }) async {
    if (!isCurrent(lease, activeIdentity)) return false;
    await commit(lease.identity);
    return true;
  }

  void complete(BackupExecutionLease lease) {
    if (!_active.remove(lease)) return;
    lease._completion.complete();
  }

  Future<void> quiesce() async {
    _acceptingWork = false;
    _generation++;
    final active = _active.toList(growable: false);
    await Future.wait(active.map((lease) => lease._completion.future));
  }

  void resume() {
    _acceptingWork = true;
  }
}

/// OS wakeup boundary. A future native adapter only receives a preference key,
/// never the encryption key or any account secret.
abstract interface class BackupOsScheduleAdapter {
  Future<void> initialize();

  Future<void> registerPeriodicTask({
    required String uniqueName,
    required Duration frequency,
    required Duration initialDelay,
    required String preferenceKey,
    required bool wifiOnly,
  });

  Future<void> cancelByUniqueName(String uniqueName);
}

/// Existing WorkManager seam retained for callers and tests.
abstract interface class MobileBackupWorkManager
    implements BackupOsScheduleAdapter {}

/// Production adapter from [MobileBackupWorkManager] to the platform
/// WorkManager plugin.
final class PlatformMobileBackupWorkManager implements MobileBackupWorkManager {
  @override
  Future<void> initialize() => Workmanager().initialize(callbackDispatcher);

  @override
  Future<void> registerPeriodicTask({
    required String uniqueName,
    required Duration frequency,
    required Duration initialDelay,
    required String preferenceKey,
    required bool wifiOnly,
  }) => Workmanager().registerPeriodicTask(
    uniqueName,
    _kBackupTaskName,
    frequency: frequency,
    initialDelay: initialDelay,
    inputData: {_kWorkManagerPreferenceKeyInput: preferenceKey},
    constraints: Constraints(
      networkType: wifiOnly ? NetworkType.unmetered : NetworkType.connected,
      requiresBatteryNotLow: true,
    ),
    existingWorkPolicy: ExistingPeriodicWorkPolicy.replace,
  );

  @override
  Future<void> cancelByUniqueName(String uniqueName) =>
      Workmanager().cancelByUniqueName(uniqueName);
}

ScheduledBackupSettings? _readScheduledBackupSettingsJson(
  SharedPreferences prefs,
  String settingsKey,
) {
  final raw = prefs.getString(settingsKey);
  if (raw == null || raw.isEmpty) return null;
  try {
    return ScheduledBackupSettings.fromJson(
      jsonDecode(raw) as Map<String, dynamic>,
    );
  } catch (e) {
    AppLogger.instance.event(
      LogEvents.backupScheduledSettingsDegraded,
      error: e,
      localErrorDetail: true,
    );
    return null;
  }
}

const _scheduledBackupPreferenceKeys = <String>[
  _kScheduledBackupEnabledKey,
  _kScheduledBackupFrequencyKey,
  _kScheduledBackupTimeHourKey,
  _kScheduledBackupTimeMinuteKey,
  _kScheduledBackupWifiOnlyKey,
  _kScheduledBackupSettingsJsonKey,
];

/// Reads one identity's complete scheduled-backup configuration.
///
/// The canonical JSON record wins. Legacy scalar fields remain supported so a
/// Guest configured on an older app version can still be carried over.
ScheduledBackupSettings readScheduledBackupSettingsForIdentity(
  SharedPreferences prefs,
  LocalDataIdentity identity,
) {
  String key(String logicalKey) => localDataPreferenceKey(identity, logicalKey);
  final jsonSettings = _readScheduledBackupSettingsJson(
    prefs,
    key(_kScheduledBackupSettingsJsonKey),
  );
  if (jsonSettings != null) return jsonSettings;

  final frequencyIndex = prefs.getInt(key(_kScheduledBackupFrequencyKey)) ?? 0;
  final frequency =
      frequencyIndex >= 0 && frequencyIndex < BackupFrequency.values.length
      ? BackupFrequency.values[frequencyIndex]
      : BackupFrequency.daily;
  return ScheduledBackupSettings(
    enabled: prefs.getBool(key(_kScheduledBackupEnabledKey)) ?? false,
    frequency: frequency,
    preferredHour: prefs.getInt(key(_kScheduledBackupTimeHourKey)) ?? 2,
    preferredMinute: prefs.getInt(key(_kScheduledBackupTimeMinuteKey)) ?? 0,
    wifiOnly: prefs.getBool(key(_kScheduledBackupWifiOnlyKey)) ?? true,
  );
}

/// Whether an identity has persisted any scheduled-backup choice.
bool hasScheduledBackupConfiguration(
  SharedPreferences prefs,
  LocalDataIdentity identity,
) => _scheduledBackupPreferenceKeys.any(
  (logicalKey) =>
      prefs.containsKey(localDataPreferenceKey(identity, logicalKey)),
);

/// Whether an identity has an active scheduled-backup configuration.
///
/// Disabled defaults can be persisted during partition setup and are not a
/// user configuration. Keep this distinct from the presence predicate above,
/// which is used when verifying that every persisted field was removed.
bool hasEnabledScheduledBackupConfiguration(
  SharedPreferences prefs,
  LocalDataIdentity identity,
) => readScheduledBackupSettingsForIdentity(prefs, identity).enabled;

/// Writes the canonical settings and legacy compatibility fields together.
Future<void> writeScheduledBackupSettingsForIdentity(
  SharedPreferences prefs,
  LocalDataIdentity identity,
  ScheduledBackupSettings settings,
) async {
  String key(String logicalKey) => localDataPreferenceKey(identity, logicalKey);
  final writes = <Future<bool>>[
    prefs.setBool(key(_kScheduledBackupEnabledKey), settings.enabled),
    prefs.setString(
      key(_kScheduledBackupSettingsJsonKey),
      jsonEncode(settings.toJson()),
    ),
    prefs.setInt(key(_kScheduledBackupFrequencyKey), settings.frequency.index),
    prefs.setInt(key(_kScheduledBackupTimeHourKey), settings.preferredHour),
    prefs.setInt(key(_kScheduledBackupTimeMinuteKey), settings.preferredMinute),
    prefs.setBool(key(_kScheduledBackupWifiOnlyKey), settings.wifiOnly),
  ];
  final results = await Future.wait(writes);
  if (results.any((saved) => !saved)) {
    throw StateError('Scheduled backup settings were not persisted');
  }
}

/// Removes every scheduled-backup preference for one identity.
Future<void> clearScheduledBackupSettingsForIdentity(
  SharedPreferences prefs,
  LocalDataIdentity identity,
) async {
  for (final logicalKey in _scheduledBackupPreferenceKeys) {
    final physicalKey = localDataPreferenceKey(identity, logicalKey);
    final removed = await prefs.remove(physicalKey);
    if (!removed && prefs.containsKey(physicalKey)) {
      throw StateError('Scheduled backup settings were not cleared');
    }
  }
}

/// when the app opens.
///
/// The platform factory [BackupScheduler.create] picks the right
/// implementation. The scheduled callback is provided by the caller
/// and is expected to invoke [BackupService] to do the actual work.
abstract class BackupScheduler {
  static BackupScheduler _createPlatformScheduler(LocalDataIdentity identity) {
    if (Platform.isAndroid || Platform.isIOS) {
      return MobileBackupScheduler(identity: identity);
    } else {
      return DesktopBackupScheduler(identity: identity);
    }
  }

  /// Initialize the scheduler
  Future<void> initialize();

  /// Get current scheduled backup settings
  Future<ScheduledBackupSettings> getSettings();

  /// Durable, typed outcomes for the active account, newest first.
  Future<List<BackupRunOutcome>> getRunOutcomes();

  /// Save scheduled backup settings and update schedule
  Future<void> saveSettings(ScheduledBackupSettings settings);

  /// Cancel all scheduled backups
  Future<void> cancelScheduledBackups();

  /// Removes only this identity's platform work without changing its saved
  /// enabled setting.
  Future<void> unbindActiveIdentity();

  /// Restores this identity's saved platform schedule. Desktop is a no-op.
  Future<void> rebindActiveIdentity();

  /// Check if a backup is due and execute if needed
  Future<bool> checkAndExecutePendingBackup({
    required BackupEncryptionKeyMaterial keyMaterial,
    required BackupService backupService,
    void Function(BackupProgress)? onProgress,
    bool Function()? completionIsCurrent,
    Future<void> Function(BackupResult result)? onConfirmedFailure,
  });

  /// Get the last automatic backup time
  Future<DateTime?> getLastAutoBackupTime();

  /// Check if backup should run based on settings and time
  Future<bool> shouldRunBackup();

  /// Read the pending mobile backup timestamp without clearing it.
  Future<String?> readPendingBackup();

  /// Clear [timestamp] only if it is still the current pending intent.
  Future<bool> completePendingBackup(String timestamp);

  /// Check if there's a pending backup and clear the flag if so
  /// Returns the timestamp of the pending backup, or null if none
  Future<String?> consumePendingBackup();

  /// Start the in-app scheduler with a callback for when backup is due
  /// This is primarily for desktop where there's no background service
  void startScheduler(ScheduledBackupCallback onBackupDue);

  /// Stop the in-app scheduler
  void stopScheduler();

  /// Factory constructor to get a platform-appropriate scheduler.
  ///
  /// Returns a fresh instance every call. Riverpod's
  /// `backupSchedulerProvider` calls this once per container lifetime
  /// to obtain the app-lifetime instance. Early-init paths that run
  /// before a ProviderContainer exists (and the WorkManager isolate's
  /// callbackDispatcher) can also call this directly.
  static BackupScheduler create({
    LocalDataIdentity identity = const LocalDataIdentity.guest(),
  }) => _createPlatformScheduler(identity);
}

/// Mobile implementation using WorkManager
class MobileBackupScheduler implements BackupScheduler {
  MobileBackupScheduler({
    LocalDataIdentity identity = const LocalDataIdentity.guest(),
    MobileBackupWorkManager? workManager,
    BackupOsScheduleAdapter? osScheduleAdapter,
    BackupRunLedger? runLedger,
  }) : assert(workManager == null || osScheduleAdapter == null),
       _identity = identity,
       _workManager =
           osScheduleAdapter ??
           workManager ??
           PlatformMobileBackupWorkManager(),
       _runLedger = runLedger ?? BackupRunLedger();

  final LocalDataIdentity _identity;
  final BackupOsScheduleAdapter _workManager;
  final BackupRunLedger _runLedger;

  @override
  Future<List<BackupRunOutcome>> getRunOutcomes() =>
      _runLedger.outcomes(_identity);

  String _key(String legacyKey) => localDataPreferenceKey(_identity, legacyKey);
  String get _workUniqueName => _identity.isGuest
      ? _kBackupTaskUniqueName
      : '${_kBackupTaskUniqueName}_${_identity.namespace}';
  bool _initialized = false;

  @override
  Future<void> initialize() async {
    if (_initialized) return;

    await _drainBackupIsolateErrorJournal();

    try {
      await _workManager.initialize();
      _initialized = true;
      AppLogger.instance.event(
        LogEvents.backupSchedulerLifecycleOk,
        fields: {
          'phase': LogValue.token('initialize'),
          'platform': LogValue.token('mobile'),
        },
      );
    } catch (e, stackTrace) {
      AppLogger.instance.event(
        LogEvents.backupSchedulerLifecycleFailed,
        fields: {
          'phase': LogValue.token('initialize'),
          'platform': LogValue.token('mobile'),
        },
        error: e,
        stackTrace: stackTrace,
        localErrorDetail: true,
      );
      rethrow;
    }
  }

  @override
  Future<ScheduledBackupSettings> getSettings() async {
    final prefs = await SharedPreferences.getInstance();
    final jsonSettings = _readScheduledBackupSettingsJson(
      prefs,
      _key(_kScheduledBackupSettingsJsonKey),
    );
    if (jsonSettings != null) return jsonSettings;

    return ScheduledBackupSettings(
      enabled: prefs.getBool(_key(_kScheduledBackupEnabledKey)) ?? false,
      frequency: BackupFrequency
          .values[prefs.getInt(_key(_kScheduledBackupFrequencyKey)) ?? 0],
      preferredHour: prefs.getInt(_key(_kScheduledBackupTimeHourKey)) ?? 2,
      preferredMinute: prefs.getInt(_key(_kScheduledBackupTimeMinuteKey)) ?? 0,
      wifiOnly: prefs.getBool(_key(_kScheduledBackupWifiOnlyKey)) ?? true,
    );
  }

  @override
  Future<void> saveSettings(ScheduledBackupSettings settings) async {
    final prefs = await SharedPreferences.getInstance();

    await prefs.setBool(_key(_kScheduledBackupEnabledKey), settings.enabled);
    await prefs.setString(
      _key(_kScheduledBackupSettingsJsonKey),
      jsonEncode(settings.toJson()),
    );
    await prefs.setInt(
      _key(_kScheduledBackupFrequencyKey),
      settings.frequency.index,
    );
    await prefs.setInt(
      _key(_kScheduledBackupTimeHourKey),
      settings.preferredHour,
    );
    await prefs.setInt(
      _key(_kScheduledBackupTimeMinuteKey),
      settings.preferredMinute,
    );
    await prefs.setBool(_key(_kScheduledBackupWifiOnlyKey), settings.wifiOnly);

    // Update WorkManager schedule
    if (settings.enabled) {
      await _scheduleBackup(settings);
    } else {
      await cancelScheduledBackups();
    }

    AppLogger.instance.event(
      LogEvents.backupSchedulerSettingsOk,
      fields: {
        'platform': LogValue.token('mobile'),
        'enabled': LogValue.flag(settings.enabled),
      },
    );
  }

  Future<void> _scheduleBackup(ScheduledBackupSettings settings) async {
    await initialize();
    await cancelScheduledBackups();

    // Calculate initial delay to target time
    final now = DateTime.now();
    var targetTime = DateTime(
      now.year,
      now.month,
      now.day,
      settings.preferredHour,
      settings.preferredMinute,
    );

    // If target time has passed today, schedule for tomorrow
    if (targetTime.isBefore(now)) {
      targetTime = targetTime.add(const Duration(days: 1));
    }

    final initialDelay = targetTime.difference(now);
    final frequency = _getWorkManagerFrequency(settings.frequency);

    AppLogger.instance.event(
      LogEvents.backupSchedulerRegistrationStarted,
      fields: {
        'platform': LogValue.token('mobile'),
        'frequency': LogValue.name(settings.frequency),
        'intervalMs': LogValue.elapsed(frequency),
        'initialDelayMs': LogValue.elapsed(initialDelay),
        'wifiOnly': LogValue.flag(settings.wifiOnly),
      },
    );

    await _workManager.registerPeriodicTask(
      uniqueName: _workUniqueName,
      frequency: frequency,
      initialDelay: initialDelay,
      preferenceKey: _key(_kPendingScheduledBackupKey),
      wifiOnly: settings.wifiOnly,
    );

    AppLogger.instance.event(
      LogEvents.backupSchedulerRegistrationOk,
      fields: {'platform': LogValue.token('mobile')},
    );
  }

  Duration _getWorkManagerFrequency(BackupFrequency frequency) {
    switch (frequency) {
      case BackupFrequency.daily:
        return const Duration(days: 1);
      case BackupFrequency.weekly:
        return const Duration(days: 7);
      case BackupFrequency.monthly:
        return const Duration(days: 30);
    }
  }

  @override
  Future<void> cancelScheduledBackups() => unbindActiveIdentity();

  @override
  Future<void> unbindActiveIdentity() async {
    await _workManager.cancelByUniqueName(_workUniqueName);
    AppLogger.instance.event(
      LogEvents.backupSchedulerIdentityUnbound,
      fields: {'platform': LogValue.token('mobile')},
    );
  }

  @override
  Future<void> rebindActiveIdentity() async {
    await initialize();
    final settings = await getSettings();
    if (settings.enabled) {
      await _scheduleBackup(settings);
    } else {
      await unbindActiveIdentity();
    }
  }

  @override
  Future<bool> checkAndExecutePendingBackup({
    required BackupEncryptionKeyMaterial keyMaterial,
    required BackupService backupService,
    void Function(BackupProgress)? onProgress,
    bool Function()? completionIsCurrent,
    Future<void> Function(BackupResult result)? onConfirmedFailure,
  }) => BackupJobEngine(runLedger: _runLedger).executeMobileCompatibility(
    identity: _identity,
    keyMaterial: keyMaterial,
    backupService: BackupFacadeJobOperations(backupService),
    onProgress: onProgress,
    completionIsCurrent: completionIsCurrent,
    onConfirmedFailure: onConfirmedFailure,
    shouldRunBackup: shouldRunBackup,
    getSettings: getSettings,
    completePendingBackup: completePendingBackup,
    updateLastBackupTime: _updateLastBackupTime,
  );

  Future<void> _updateLastBackupTime(DateTime backupTime) async {
    final prefs = await SharedPreferences.getInstance();
    // Write to single source of truth (shared with backup_provider)
    await prefs.setString(
      _key(_kLastBackupTimestampKey),
      backupTime.toIso8601String(),
    );
  }

  @override
  Future<DateTime?> getLastAutoBackupTime() async {
    final prefs = await SharedPreferences.getInstance();

    // Read from single source of truth (shared with backup_provider)
    var timeStr = prefs.getString(_key(_kLastBackupTimestampKey));

    // Migration: check legacy key if new key not found
    if (timeStr == null) {
      timeStr = prefs.getString(_key(_kLegacyLastAutoBackupKey));
      if (timeStr != null) {
        // Migrate to new key
        await prefs.setString(_key(_kLastBackupTimestampKey), timeStr);
        await prefs.remove(_key(_kLegacyLastAutoBackupKey));
        AppLogger.instance.event(
          LogEvents.backupLastTimeMigrationOk,
          fields: {'platform': LogValue.token('mobile')},
        );
      }
    }

    if (timeStr == null) return null;
    return DateTime.tryParse(timeStr);
  }

  @override
  Future<bool> shouldRunBackup() async {
    final settings = await getSettings();
    if (!settings.enabled) {
      AppLogger.instance.event(
        LogEvents.backupScheduleDecisionTrace,
        fields: {
          'platform': LogValue.token('mobile'),
          'shouldRun': LogValue.flag(false),
          'reason': LogValue.token('disabled'),
        },
      );
      return false;
    }

    final lastBackup = await getLastAutoBackupTime();
    if (lastBackup == null) {
      AppLogger.instance.event(
        LogEvents.backupScheduleDecisionTrace,
        fields: {
          'platform': LogValue.token('mobile'),
          'shouldRun': LogValue.flag(true),
          'reason': LogValue.token('never_completed'),
          'frequency': LogValue.name(settings.frequency),
        },
      );
      return true;
    }

    final now = DateTime.now();
    final timeSinceLastBackup = now.difference(lastBackup);

    bool shouldRun;
    String threshold;
    switch (settings.frequency) {
      case BackupFrequency.daily:
        shouldRun = timeSinceLastBackup.inHours >= 23;
        threshold = '23 hours';
        break;
      case BackupFrequency.weekly:
        shouldRun = timeSinceLastBackup.inDays >= 6;
        threshold = '6 days';
        break;
      case BackupFrequency.monthly:
        shouldRun = timeSinceLastBackup.inDays >= 29;
        threshold = '29 days';
        break;
    }

    AppLogger.instance.event(
      LogEvents.backupScheduleDecisionTrace,
      fields: {
        'platform': LogValue.token('mobile'),
        'shouldRun': LogValue.flag(shouldRun),
        'sinceLastMs': LogValue.elapsed(timeSinceLastBackup),
        'threshold': LogValue.token(threshold),
        'frequency': LogValue.name(settings.frequency),
      },
    );
    return shouldRun;
  }

  @override
  Future<String?> readPendingBackup() async {
    final prefs = await SharedPreferences.getInstance();
    final pending = prefs.getString(_key(_kPendingScheduledBackupKey));
    if (pending != null) {
      final settings = await getSettings();
      if (settings.enabled && settings.targets.isNotEmpty) {
        await _runLedger.record(
          identity: _identity,
          window: pending,
          targets: settings.targets,
          state: BackupRunState.scheduled,
        );
      }
    }
    return pending;
  }

  @override
  Future<bool> completePendingBackup(String timestamp) async {
    final prefs = await SharedPreferences.getInstance();
    final key = _key(_kPendingScheduledBackupKey);
    if (prefs.getString(key) != timestamp) return false;
    final removed = await prefs.remove(key);
    if (!removed && prefs.containsKey(key)) return false;
    AppLogger.instance.event(
      LogEvents.backupPendingFlagOk,
      fields: {
        'platform': LogValue.token('mobile'),
        'phase': LogValue.token('complete'),
      },
    );
    return true;
  }

  @override
  Future<String?> consumePendingBackup() async {
    final prefs = await SharedPreferences.getInstance();
    final pendingBackup = prefs.getString(_key(_kPendingScheduledBackupKey));

    if (pendingBackup == null) {
      return null;
    }

    // Clear the flag
    await prefs.remove(_key(_kPendingScheduledBackupKey));
    AppLogger.instance.event(
      LogEvents.backupPendingFlagOk,
      fields: {
        'platform': LogValue.token('mobile'),
        'phase': LogValue.token('consume'),
      },
    );
    return pendingBackup;
  }

  @override
  void startScheduler(ScheduledBackupCallback onBackupDue) {
    // Mobile uses WorkManager, no in-app scheduler needed
  }

  @override
  void stopScheduler() {
    // Mobile uses WorkManager, no in-app scheduler to stop
  }
}

/// Desktop implementation using in-app timer
class DesktopBackupScheduler implements BackupScheduler {
  DesktopBackupScheduler({
    LocalDataIdentity identity = const LocalDataIdentity.guest(),
    BackupRunLedger? runLedger,
  }) : _identity = identity,
       _runLedger = runLedger ?? BackupRunLedger();

  final LocalDataIdentity _identity;
  final BackupRunLedger _runLedger;

  @override
  Future<List<BackupRunOutcome>> getRunOutcomes() =>
      _runLedger.outcomes(_identity);

  String _key(String legacyKey) => localDataPreferenceKey(_identity, legacyKey);
  Timer? _schedulerTimer;
  ScheduledBackupCallback? _onBackupDue;
  bool _isBackupRunning = false;

  @override
  Future<void> initialize() async {
    // Desktop doesn't need WorkManager initialization
    AppLogger.instance.event(
      LogEvents.backupSchedulerLifecycleOk,
      fields: {
        'phase': LogValue.token('initialize'),
        'platform': LogValue.token('desktop'),
      },
    );
  }

  @override
  Future<ScheduledBackupSettings> getSettings() async {
    final prefs = await SharedPreferences.getInstance();
    final jsonSettings = _readScheduledBackupSettingsJson(
      prefs,
      _key(_kScheduledBackupSettingsJsonKey),
    );
    if (jsonSettings != null) return jsonSettings;

    return ScheduledBackupSettings(
      enabled: prefs.getBool(_key(_kScheduledBackupEnabledKey)) ?? false,
      frequency: BackupFrequency
          .values[prefs.getInt(_key(_kScheduledBackupFrequencyKey)) ?? 0],
      preferredHour: prefs.getInt(_key(_kScheduledBackupTimeHourKey)) ?? 2,
      preferredMinute: prefs.getInt(_key(_kScheduledBackupTimeMinuteKey)) ?? 0,
      wifiOnly: prefs.getBool(_key(_kScheduledBackupWifiOnlyKey)) ?? true,
    );
  }

  @override
  Future<void> saveSettings(ScheduledBackupSettings settings) async {
    final prefs = await SharedPreferences.getInstance();

    await prefs.setBool(_key(_kScheduledBackupEnabledKey), settings.enabled);
    await prefs.setString(
      _key(_kScheduledBackupSettingsJsonKey),
      jsonEncode(settings.toJson()),
    );
    await prefs.setInt(
      _key(_kScheduledBackupFrequencyKey),
      settings.frequency.index,
    );
    await prefs.setInt(
      _key(_kScheduledBackupTimeHourKey),
      settings.preferredHour,
    );
    await prefs.setInt(
      _key(_kScheduledBackupTimeMinuteKey),
      settings.preferredMinute,
    );
    await prefs.setBool(_key(_kScheduledBackupWifiOnlyKey), settings.wifiOnly);

    AppLogger.instance.event(
      LogEvents.backupSchedulerSettingsOk,
      fields: {
        'platform': LogValue.token('desktop'),
        'enabled': LogValue.flag(settings.enabled),
      },
    );

    // Restart timer with new settings if we have a callback registered
    if (_onBackupDue != null) {
      _restartTimer();
    }
  }

  @override
  Future<void> cancelScheduledBackups() async {
    stopScheduler();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_key(_kScheduledBackupEnabledKey), false);
    AppLogger.instance.event(
      LogEvents.backupSchedulerLifecycleOk,
      fields: {
        'phase': LogValue.token('disabled'),
        'platform': LogValue.token('desktop'),
      },
    );
  }

  @override
  Future<void> unbindActiveIdentity() async {
    stopScheduler();
  }

  @override
  Future<void> rebindActiveIdentity() async {
    // Desktop scheduling is in-process and is rebound by startScheduler.
  }

  @override
  void startScheduler(ScheduledBackupCallback onBackupDue) {
    _onBackupDue = onBackupDue;
    _restartTimer();
    AppLogger.instance.event(
      LogEvents.backupSchedulerLifecycleOk,
      fields: {
        'phase': LogValue.token('started'),
        'platform': LogValue.token('desktop'),
      },
    );
  }

  @override
  void stopScheduler() {
    _schedulerTimer?.cancel();
    _schedulerTimer = null;
    AppLogger.instance.event(
      LogEvents.backupSchedulerLifecycleOk,
      fields: {
        'phase': LogValue.token('stopped'),
        'platform': LogValue.token('desktop'),
      },
    );
  }

  void _restartTimer() {
    _schedulerTimer?.cancel();
    // Check every minute if backup is due
    _schedulerTimer = Timer.periodic(
      const Duration(minutes: 1),
      (_) => _checkAndTriggerBackup(),
    );
    // Also check immediately
    _checkAndTriggerBackup();
  }

  Future<void> _checkAndTriggerBackup() async {
    if (_isBackupRunning) return;
    _isBackupRunning = true;
    try {
      final shouldRun = await shouldRunBackup();
      if (shouldRun && _onBackupDue != null) {
        AppLogger.instance.event(
          LogEvents.backupScheduledRunStarted,
          fields: {
            'platform': LogValue.token('desktop'),
            'phase': LogValue.token('timer'),
          },
        );
        await _onBackupDue!();
      }
    } finally {
      _isBackupRunning = false;
    }
  }

  @override
  Future<bool> checkAndExecutePendingBackup({
    required BackupEncryptionKeyMaterial keyMaterial,
    required BackupService backupService,
    void Function(BackupProgress)? onProgress,
    bool Function()? completionIsCurrent,
    Future<void> Function(BackupResult result)? onConfirmedFailure,
  }) => BackupJobEngine(runLedger: _runLedger).executeDesktopCompatibility(
    identity: _identity,
    keyMaterial: keyMaterial,
    backupService: BackupFacadeJobOperations(backupService),
    onProgress: onProgress,
    completionIsCurrent: completionIsCurrent,
    onConfirmedFailure: onConfirmedFailure,
    shouldRunBackup: shouldRunBackup,
    getSettings: getSettings,
    completePendingBackup: completePendingBackup,
    updateLastBackupTime: _updateLastBackupTime,
  );

  Future<void> _updateLastBackupTime(DateTime backupTime) async {
    final prefs = await SharedPreferences.getInstance();
    // Write to single source of truth (shared with backup_provider)
    await prefs.setString(
      _key(_kLastBackupTimestampKey),
      backupTime.toIso8601String(),
    );
  }

  @override
  Future<DateTime?> getLastAutoBackupTime() async {
    final prefs = await SharedPreferences.getInstance();

    // Read from single source of truth (shared with backup_provider)
    var timeStr = prefs.getString(_key(_kLastBackupTimestampKey));

    // Migration: check legacy key if new key not found
    if (timeStr == null) {
      timeStr = prefs.getString(_key(_kLegacyLastAutoBackupKey));
      if (timeStr != null) {
        // Migrate to new key
        await prefs.setString(_key(_kLastBackupTimestampKey), timeStr);
        await prefs.remove(_key(_kLegacyLastAutoBackupKey));
        AppLogger.instance.event(
          LogEvents.backupLastTimeMigrationOk,
          fields: {'platform': LogValue.token('desktop')},
        );
      }
    }

    if (timeStr == null) return null;
    return DateTime.tryParse(timeStr);
  }

  @override
  Future<bool> shouldRunBackup() async {
    final settings = await getSettings();
    if (!settings.enabled) {
      AppLogger.instance.event(
        LogEvents.backupScheduleDecisionTrace,
        fields: {
          'platform': LogValue.token('desktop'),
          'shouldRun': LogValue.flag(false),
          'reason': LogValue.token('disabled'),
        },
      );
      return false;
    }

    final now = DateTime.now();
    final lastBackup = await getLastAutoBackupTime();

    // Calculate the next scheduled backup time
    final nextBackupTime = _calculateNextBackupTime(settings, lastBackup);

    // Check if current time is at or past the scheduled time
    if (now.isBefore(nextBackupTime)) {
      final timeUntilBackup = nextBackupTime.difference(now);
      AppLogger.instance.event(
        LogEvents.backupScheduleDecisionTrace,
        fields: {
          'platform': LogValue.token('desktop'),
          'shouldRun': LogValue.flag(false),
          'reason': LogValue.token('not_due'),
          'untilNextMs': LogValue.elapsed(timeUntilBackup),
          'hasLast': LogValue.flag(lastBackup != null),
          'frequency': LogValue.name(settings.frequency),
        },
      );
      return false;
    }

    AppLogger.instance.event(
      LogEvents.backupScheduleDecisionTrace,
      fields: {
        'platform': LogValue.token('desktop'),
        'shouldRun': LogValue.flag(true),
        'reason': LogValue.token('due'),
        'hasLast': LogValue.flag(lastBackup != null),
        'frequency': LogValue.name(settings.frequency),
      },
    );
    return true;
  }

  /// Calculate when the next backup should occur based on settings and last backup
  DateTime _calculateNextBackupTime(
    ScheduledBackupSettings settings,
    DateTime? lastBackup,
  ) {
    final now = DateTime.now();

    // If never backed up, backup is due now (at the scheduled time today, or immediately if past)
    if (lastBackup == null) {
      final todayScheduled = DateTime(
        now.year,
        now.month,
        now.day,
        settings.preferredHour,
        settings.preferredMinute,
      );
      // If scheduled time today has passed, backup is due now
      if (now.isAfter(todayScheduled)) {
        return todayScheduled;
      }
      return todayScheduled;
    }

    // Calculate the next backup time based on frequency
    late DateTime baseDate;
    switch (settings.frequency) {
      case BackupFrequency.daily:
        // Next day after last backup
        baseDate = lastBackup.add(const Duration(days: 1));
        break;
      case BackupFrequency.weekly:
        // 7 days after last backup
        baseDate = lastBackup.add(const Duration(days: 7));
        break;
      case BackupFrequency.monthly:
        // ~30 days after last backup
        baseDate = lastBackup.add(const Duration(days: 30));
        break;
    }

    // Return the scheduled time on that date
    return DateTime(
      baseDate.year,
      baseDate.month,
      baseDate.day,
      settings.preferredHour,
      settings.preferredMinute,
    );
  }

  @override
  Future<String?> readPendingBackup() async => null;

  @override
  Future<bool> completePendingBackup(String timestamp) async => false;

  @override
  Future<String?> consumePendingBackup() async {
    // Desktop doesn't use a pending flag - it checks shouldRunBackup() instead
    // This method is called for mobile; for desktop, return null
    return null;
  }
}
