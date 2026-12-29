// SPDX-License-Identifier: MIT
part of 'budget_provider.dart';

enum BudgetSaveOutcome { saved, failed, ownerChanged, unknown }

BudgetSaveOutcome _rejectBudgetOwnerChanged() {
  AppLogger.instance.event(
    LogEvents.settingsBudgetTotalsDegraded,
    fields: {
      'phase': LogValue.token('settings_save_owner_changed'),
      'errorRuntimeType': LogValue.errorType(StateError('owner_changed')),
      'errorCode': LogValue.errorCode(AppErrorCode.operationInvalidState),
    },
  );
  return BudgetSaveOutcome.ownerChanged;
}

int _budgetSettingsSaveSequence = 0;

// Survives notifier rebuilds: old platform writes settle before replacement
// notifiers load or save this account's key. The tails themselves never fail.
final _budgetSettingsSaveTails = <LocalDataIdentity, Future<void>>{};

Future<BudgetSaveOutcome> _saveBudgetSettings({
  required BudgetSettings settings,
  required LocalDataIdentity identity,
  required Future<void> resolution,
  required void Function() requireCurrent,
  required Future<SharedPreferences> Function() preferences,
  required Future<bool> Function(SharedPreferences) write,
  required void Function(BudgetSettings) publish,
}) async {
  if (!settings.hasValidLimits) {
    final error = ArgumentError('Budget limits must be finite and nonnegative');
    AppLogger.instance.event(
      LogEvents.settingsBudgetTotalsDegraded,
      fields: {
        'phase': LogValue.token('settings_validation'),
        'errorRuntimeType': LogValue.errorType(error),
        'errorCode': LogValue.errorCode(AppErrorCode.operationInvalidArgument),
      },
      error: error,
    );
    throw error;
  }
  final previous = _budgetSettingsSaveTails[identity];
  final released = Completer<void>();
  _budgetSettingsSaveTails[identity] = released.future;
  try {
    await previous;
    return await _persistBudgetSettings(
      settings: settings,
      resolution: resolution,
      requireCurrent: requireCurrent,
      preferences: preferences,
      write: write,
      publish: publish,
    );
  } finally {
    released.complete();
    if (identical(_budgetSettingsSaveTails[identity], released.future)) {
      unawaited(_budgetSettingsSaveTails.remove(identity));
    }
  }
}

// The notifier owns admission and publication. This helper owns platform
// acknowledgement, cache reconciliation and the single diagnostic boundary.
Future<BudgetSaveOutcome> _persistBudgetSettings({
  required BudgetSettings settings,
  required Future<void> resolution,
  required void Function() requireCurrent,
  required Future<SharedPreferences> Function() preferences,
  required Future<bool> Function(SharedPreferences) write,
  required void Function(BudgetSettings) publish,
}) async {
  final operation = ++_budgetSettingsSaveSequence;
  final timer = Stopwatch()..start();
  AppLogger.instance.event(
    LogEvents.settingsBudgetSettingsSaveStarted,
    fields: {'operationId': LogValue.count(operation)},
  );
  try {
    await resolution;
    requireCurrent();
    final prefs = await preferences();
    requireCurrent();
    try {
      final accepted = await write(prefs);
      if (!accepted) throw StateError('Budget settings persistence refused');
    } catch (error) {
      // SharedPreferences changes its cache before the platform acknowledges
      // the write. Reload so a rebuild cannot adopt a rejected cap.
      try {
        await prefs.reload();
      } catch (reloadError) {
        AppLogger.instance.event(
          LogEvents.settingsBudgetSettingsLoadDegraded,
          fields: {
            'errorRuntimeType': LogValue.errorType(reloadError),
            'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
          },
          error: reloadError,
        );
      }
      rethrow;
    }
    requireCurrent();
    publish(settings.copyWith(isResolved: true));
    AppLogger.instance.event(
      LogEvents.settingsBudgetSettingsSaveOk,
      fields: {
        'operationId': LogValue.count(operation),
        'duration': LogValue.elapsed(timer.elapsed),
        'blockOnExceed': LogValue.flag(settings.blockOnExceed),
      },
    );
    return BudgetSaveOutcome.saved;
  } catch (error) {
    AppLogger.instance.event(
      error is LocalDataWorkAdmissionException
          ? LogEvents.settingsBudgetSettingsSaveCancelled
          : error is TimeoutException
          ? LogEvents.settingsBudgetSettingsSaveTimedOut
          : LogEvents.settingsBudgetSettingsSaveFailed,
      fields: {
        'operationId': LogValue.count(operation),
        'duration': LogValue.elapsed(timer.elapsed),
        'errorRuntimeType': LogValue.errorType(error),
        'errorCode': LogValue.errorCode(
          error is LocalDataWorkAdmissionException
              ? AppErrorCode.localDataWorkAdmissionBlocked
              : error is TimeoutException
              ? AppErrorCode.budgetSettingsPersistUnknown
              : AppErrorCode.budgetSettingsPersistFailed,
        ),
      },
      error: error,
    );
    return error is LocalDataWorkAdmissionException
        ? BudgetSaveOutcome.ownerChanged
        : error is TimeoutException
        ? BudgetSaveOutcome.unknown
        : BudgetSaveOutcome.failed;
  }
}

Future<void> _loadBudgetSettings({
  required LocalDataIdentity identity,
  required bool Function() isCurrent,
  required Future<SharedPreferences> Function() preferences,
  required String key,
  required void Function(BudgetSettings) publish,
}) async {
  // Snapshot before yielding: a save queued by this build waits for this load
  // and must not become its own dependency. Older platform writes settle first.
  final priorSaves = _budgetSettingsSaveTails[identity];
  try {
    await priorSaves;
    if (!isCurrent()) return;
    final prefs = await preferences();
    // A failed platform write may have left SharedPreferences' cache ahead
    // of disk. Only acknowledged storage can resolve a rebuilt budget.
    await prefs.reload();
    final jsonStr = prefs.getString(key);
    if (!isCurrent()) return;
    if (jsonStr != null && jsonStr.isNotEmpty) {
      try {
        publish(BudgetSettings.decode(jsonStr));
      } catch (error) {
        // Malformed prefs JSON — reset to defaults.
        AppLogger.instance.event(
          LogEvents.settingsBudgetSettingsLoadDegraded,
          fields: {'state': LogValue.token('malformed_reset')},
          error: error,
        );
        publish(BudgetSettings.defaults);
      }
    } else {
      publish(BudgetSettings.defaults);
    }
  } catch (error) {
    AppLogger.instance.event(
      LogEvents.settingsBudgetSettingsLoadDegraded,
      fields: {'state': LogValue.token('unresolved')},
      error: error,
    );
  }
}
