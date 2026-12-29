// SPDX-License-Identifier: MIT
// ignore_for_file: avoid_print

part of 'backup_scheduler.dart';

const _kBackupTaskName = 'unboundchat_scheduled_backup';
const _kSyncTaskName = 'unboundchat_sync';
const _kPendingScheduledBackupKey = 'pending_scheduled_backup';
const _kPendingSyncKey = 'sync_pending';
const _kWorkManagerPreferenceKeyInput = 'preference_key';

enum BackupIsolateErrorPhase {
  taskFailed('task_failed'),
  dispatcherUncaught('dispatcher_uncaught'),
  unknownTask('unknown_task');

  const BackupIsolateErrorPhase(this.storageValue);

  final String storageValue;
}

enum BackupIsolateJournalFailureReason {
  invalidStorageType,
  invalidJson,
  invalidList,
  invalidEntry,
  readFailed,
}

/// Identifies persisted isolate-journal data that cannot be decoded safely,
/// carrying only a bounded diagnostic reason.
final class BackupIsolateJournalFormatException implements Exception {
  const BackupIsolateJournalFormatException(this.reason);

  final BackupIsolateJournalFailureReason reason;
}

/// Content-bounded failure record passed from the WorkManager isolate to the
/// main isolate for structured reporting.
final class BackupIsolateErrorRecord {
  const BackupIsolateErrorRecord({
    required this.occurredAt,
    required this.taskName,
    required this.errorCode,
    required this.errorRuntimeType,
    required this.phase,
  });

  final DateTime occurredAt;
  final String taskName;
  final String errorCode;
  final String errorRuntimeType;
  final BackupIsolateErrorPhase phase;

  Map<String, Object> toJson() => {
    'timestamp': occurredAt.toUtc().toIso8601String(),
    'task': taskName,
    'errorCode': errorCode,
    'errorRuntimeType': errorRuntimeType,
    'phase': phase.storageValue,
  };
}

/// Persists a bounded, content-free queue of background-isolate failures until the
/// main isolate can drain and report them.
final class BackupIsolateErrorJournal {
  BackupIsolateErrorJournal(this._preferences);

  static const preferenceKey = 'backup_isolate_errors_v1';
  static const maxEntries = 20;
  static const _maxTaskNameLength = 128;
  static const _maxErrorTypeLength = 64;

  final SharedPreferences _preferences;

  Future<void> append({
    required String taskName,
    required BackupIsolateErrorPhase phase,
    required Object error,
    DateTime? occurredAt,
  }) async {
    var records = <BackupIsolateErrorRecord>[];
    final raw = _preferences.get(preferenceKey);
    if (raw != null) {
      try {
        records = _decode(raw);
      } catch (journalError) {
        print(
          'WorkManager: Reset corrupt error journal '
          'errorType=${journalError.runtimeType}',
        );
      }
    }

    records.add(
      BackupIsolateErrorRecord(
        occurredAt: occurredAt ?? DateTime.now(),
        taskName: _sanitize(taskName, _maxTaskNameLength),
        errorCode: stableDiagnosticErrorCode(error, 'backup'),
        errorRuntimeType: LogValue.errorType(error).encoded,
        phase: phase,
      ),
    );
    if (records.length > maxEntries) {
      records = records.sublist(records.length - maxEntries);
    }

    final saved = await _preferences.setString(
      preferenceKey,
      jsonEncode(records.map((record) => record.toJson()).toList()),
    );
    if (!saved) {
      throw StateError('Backup isolate error journal was not persisted');
    }
  }

  Future<List<BackupIsolateErrorRecord>> take() async {
    final raw = _preferences.get(preferenceKey);
    if (raw == null) return const [];

    final removed = await _preferences.remove(preferenceKey);
    if (!removed && _preferences.containsKey(preferenceKey)) {
      throw StateError('Backup isolate error journal was not cleared');
    }
    return _decode(raw);
  }

  static List<BackupIsolateErrorRecord> _decode(Object raw) {
    if (raw is! String) {
      throw const BackupIsolateJournalFormatException(
        BackupIsolateJournalFailureReason.invalidStorageType,
      );
    }

    Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } catch (error) {
      throw const BackupIsolateJournalFormatException(
        BackupIsolateJournalFailureReason.invalidJson,
      );
    }
    if (decoded is! List<Object?>) {
      throw const BackupIsolateJournalFormatException(
        BackupIsolateJournalFailureReason.invalidList,
      );
    }

    final records = <BackupIsolateErrorRecord>[];
    for (final value in decoded) {
      final record = _decodeRecord(value);
      records.add(record);
    }
    if (records.length <= maxEntries) return records;
    return records.sublist(records.length - maxEntries);
  }

  static BackupIsolateErrorRecord _decodeRecord(Object? value) {
    if (value is! Map<String, dynamic>) {
      throw const BackupIsolateJournalFormatException(
        BackupIsolateJournalFailureReason.invalidEntry,
      );
    }

    final timestamp = value['timestamp'];
    final taskName = value['task'];
    // Older records used errorType for the code and retained exception prose
    // in message. Discard that prose even when re-saving an existing queue.
    final errorCode = value['errorCode'] ?? value['errorType'];
    final errorRuntimeType = value['errorRuntimeType'];
    final phaseValue = value['phase'];
    final occurredAt = timestamp is String
        ? DateTime.tryParse(timestamp)
        : null;
    final phase = phaseValue is String
        ? BackupIsolateErrorPhase.values
              .where((candidate) => candidate.storageValue == phaseValue)
              .firstOrNull
        : null;
    if (occurredAt == null ||
        taskName is! String ||
        errorCode is! String ||
        phase == null) {
      throw const BackupIsolateJournalFormatException(
        BackupIsolateJournalFailureReason.invalidEntry,
      );
    }

    return BackupIsolateErrorRecord(
      occurredAt: occurredAt,
      taskName: _sanitize(taskName, _maxTaskNameLength),
      errorCode: _sanitize(errorCode, _maxErrorTypeLength),
      errorRuntimeType: supportErrorTypes.contains(errorRuntimeType)
          ? errorRuntimeType as String
          : 'ApplicationError',
      phase: phase,
    );
  }

  static String _sanitize(String value, int maxLength) {
    final sanitized = SensitiveDataRedactor.redact(
      value,
    ).replaceAll(RegExp(r'[\u0000-\u001f\u007f]'), ' ');
    final compact = sanitized.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (compact.length <= maxLength) return compact;
    return compact.substring(0, maxLength);
  }
}

Future<void> _journalWrite = Future<void>.value();

Future<void> _persistBackupIsolateError({
  required String taskName,
  required BackupIsolateErrorPhase phase,
  required Object error,
}) {
  Future<void> writeRecord({Object? previousError}) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final journal = BackupIsolateErrorJournal(prefs);
      // This isolate has no initialized file logger. The main-isolate drain
      // owns exported diagnostics, including a recovered queue's prior error.
      if (previousError != null) {
        await journal.append(
          taskName: 'journal_queue',
          phase: BackupIsolateErrorPhase.dispatcherUncaught,
          error: previousError,
        );
      }
      await journal.append(taskName: taskName, phase: phase, error: error);
    } catch (journalError) {
      print(
        'WorkManager error journal write failed '
        'errorType=${journalError.runtimeType}',
      );
    }
  }

  _journalWrite = _journalWrite.then(
    (_) => writeRecord(),
    onError: (Object previousError, StackTrace _) {
      AppLogger.instance.event(
        previousError is TimeoutException
            ? LogEvents.backupAsyncOperationTimedOut
            : LogEvents.backupAsyncOperationDegraded,
        fields: asyncFailureFields(
          previousError,
          source: 'backup_scheduler_isolate',
          operation: 'persist_backup_isolate_error',
          category: 'backup',
        ),
      );

      print(
        'WorkManager error journal queue recovered '
        'errorType=${previousError.runtimeType}',
      );
      return writeRecord(previousError: previousError);
    },
  );
  return _journalWrite;
}

Object _uncaughtIsolateError(Object? payload) {
  if (payload is List<Object?> && payload.isNotEmpty) {
    return payload.first ?? StateError('Uncaught isolate error was null');
  }
  return payload ?? StateError('Uncaught isolate error payload was null');
}

/// Top-level callback for WorkManager background tasks
/// IMPORTANT: This runs in a SEPARATE ISOLATE - no access to Flutter engine,
/// app singletons, or most plugins. Only SharedPreferences works here.
@pragma('vm:entry-point')
void callbackDispatcher() {
  final errorPort = RawReceivePort();
  var activeTask = 'dispatcher';
  var listenerActive = true;

  void closeErrorListener() {
    if (!listenerActive) return;
    listenerActive = false;
    Isolate.current.removeErrorListener(errorPort.sendPort);
    errorPort.close();
  }

  errorPort.handler = (Object? payload) async {
    await _persistBackupIsolateError(
      taskName: activeTask,
      phase: BackupIsolateErrorPhase.dispatcherUncaught,
      error: _uncaughtIsolateError(payload),
    );
  };
  Isolate.current.addErrorListener(errorPort.sendPort);

  try {
    Workmanager().executeTask((task, inputData) async {
      activeTask = task;
      try {
        // NOTE: Cannot use AppLogger here - it's not available in background isolate
        // Using print() for debugging - visible in Android logcat
        print('WorkManager callback triggered! Task: $task');

        if (task == _kBackupTaskName) {
          try {
            // Mark that a backup is due - will be executed on next app launch
            // SharedPreferences has special support for background isolates
            final prefs = await SharedPreferences.getInstance();
            final timestamp = DateTime.now().toIso8601String();
            final preferenceKey =
                inputData?[_kWorkManagerPreferenceKeyInput] as String? ??
                _kPendingScheduledBackupKey;
            final saved = await prefs.setString(preferenceKey, timestamp);
            if (!saved) {
              throw StateError('Pending scheduled backup was not persisted');
            }
            print('WorkManager: Set pending_scheduled_backup to $timestamp');
            return true;
          } catch (e) {
            await _persistBackupIsolateError(
              taskName: task,
              phase: BackupIsolateErrorPhase.taskFailed,
              error: e,
            );
            print('WorkManager callback errorType=${e.runtimeType}');
            return false;
          }
        }

        if (task == _kSyncTaskName) {
          try {
            // Mark that a sync is due - will be executed on next app launch
            // Full sync requires Flutter engine, so we just set a flag here
            final prefs = await SharedPreferences.getInstance();
            final timestamp = DateTime.now().toIso8601String();
            final preferenceKey =
                inputData?[_kWorkManagerPreferenceKeyInput] as String? ??
                _kPendingSyncKey;
            await prefs.setString(preferenceKey, timestamp);
            print('WorkManager: Set sync_pending to $timestamp');
            return true;
          } catch (e) {
            await _persistBackupIsolateError(
              taskName: task,
              phase: BackupIsolateErrorPhase.taskFailed,
              error: e,
            );
            print('WorkManager sync callback errorType=${e.runtimeType}');
            return false;
          }
        }

        print('WorkManager: Unknown task name: $task');
        await _persistBackupIsolateError(
          taskName: task,
          phase: BackupIsolateErrorPhase.unknownTask,
          error: StateError('Unrecognized WorkManager task'),
        );
        return false;
      } catch (e) {
        await _persistBackupIsolateError(
          taskName: task,
          phase: BackupIsolateErrorPhase.dispatcherUncaught,
          error: e,
        );
        print('WorkManager dispatcher errorType=${e.runtimeType}');
        return false;
      } finally {
        closeErrorListener();
      }
    });
  } catch (e) {
    _persistBackupIsolateError(
      taskName: activeTask,
      phase: BackupIsolateErrorPhase.dispatcherUncaught,
      error: e,
    ).then(
      (_) => closeErrorListener(),
      onError: (Object error) {
        AppLogger.instance.event(
          error is TimeoutException
              ? LogEvents.backupAsyncOperationTimedOut
              : LogEvents.backupAsyncOperationDegraded,
          fields: asyncFailureFields(
            error,
            source: 'backup_scheduler_isolate',
            operation: 'callback_dispatcher',
            category: 'backup',
          ),
        );
        return _persistBackupIsolateError(
          taskName: 'dispatcher_observer',
          phase: BackupIsolateErrorPhase.dispatcherUncaught,
          error: error,
        ).whenComplete(closeErrorListener);
      },
    );
    print('WorkManager dispatcher registration errorType=${e.runtimeType}');
  }
}
