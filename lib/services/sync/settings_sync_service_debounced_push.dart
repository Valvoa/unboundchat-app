// SPDX-License-Identifier: MIT
part of 'settings_sync_service.dart';

// ============================================================
// DEBOUNCED SETTINGS PUSH SERVICE
// ============================================================

/// Service that batches rapid settings changes and pushes them together.
///
/// When multiple settings change rapidly (e.g., dragging a slider), this
/// service debounces the pushes to avoid flooding the server. After the
/// debounce period, it pushes all pending settings types and increments
/// sync_version ONCE to trigger realtime on other devices.
class DebouncedSettingsPushService {
  final SettingsSyncService _syncService;
  final Ref _ref;

  Timer? _debounceTimer;
  late final _batchRecovery = SettingsBatchRecovery(
    ref: _ref,
    isDisposed: () => _disposed,
    hasPending: () => _pendingTypes.isNotEmpty,
    schedulePush: _schedulePush,
  );
  bool _disposed = false;
  final Set<String> _pendingTypes = {};
  static const _debounceDelay = Duration(milliseconds: 800);

  DebouncedSettingsPushService({
    required SettingsSyncService syncService,
    required Ref ref,
  }) : _syncService = syncService,
       _ref = ref;

  /// Queue a settings type for push after debounce
  void queuePush(String settingsType) {
    if (!_ref.read(syncAccessProvider)) {
      return;
    }

    _pendingTypes.add(settingsType);
    _schedulePush();
  }

  void _schedulePush() {
    if (_disposed) return;
    _debounceTimer?.cancel();
    _debounceTimer = Timer(_debounceDelay, () {
      runDetachedAction(
        event: LogEvents.settingsDebouncedPushFailed,
        action: _executePush,
      );
    });
  }

  Future<bool> _explicitlyDisabled() => _batchRecovery.explicitlyDisabled();

  /// Execute the batched push
  Future<void> _executePush() async {
    if (_disposed || _pendingTypes.isEmpty) return;
    if (await _explicitlyDisabled() || _disposed) return;
    if (!_ref.read(syncAccessProvider)) {
      _pendingTypes.clear();
      AppLogger.instance.event(
        LogEvents.syncPushTrace,
        fields: _logFields(
          null,
          reason: 'no_write_access',
          stage: 'debounced_drop',
        ),
      );
      return;
    }

    final typesToPush = Set<String>.from(_pendingTypes);
    _pendingTypes.clear();

    AppLogger.instance.event(
      LogEvents.syncPushBatchStarted,
      fields: _logFields(
        null,
        itemCount: typesToPush.length,
        mode: 'debounced',
      ),
    );

    bool anySuccess = false;
    final failedTypes = <String>{};
    var anyTimedOut = false;

    final remainingTypes = Set<String>.from(typesToPush);
    try {
      for (final type in typesToPush) {
        if (await _explicitlyDisabled() || _disposed) {
          break;
        }
        final outcome = await _pushSettingsType(type);
        remainingTypes.remove(type);
        switch (outcome) {
          case _DebouncedPushOutcome.pushed:
            anySuccess = true;
          case _DebouncedPushOutcome.skipped:
            break;
          case _DebouncedPushOutcome.failed:
          case _DebouncedPushOutcome.timedOut:
            failedTypes.add(type);
            anyTimedOut =
                anyTimedOut || outcome == _DebouncedPushOutcome.timedOut;
        }
      }
    } finally {
      // A device opt-out during a drain must not lose the remaining batch.
      _pendingTypes.addAll(remainingTypes);
      _pendingTypes.addAll(failedTypes);
    }

    if (failedTypes.isNotEmpty) {
      AppLogger.instance.event(
        anyTimedOut
            ? LogEvents.settingsDebouncedPushTimedOut
            : LogEvents.settingsDebouncedPushFailed,
        fields: {'requeuedCount': LogValue.count(failedTypes.length)},
      );
    }

    // Only increment sync_version once after all pushes complete
    if (anySuccess) {
      if (await _explicitlyDisabled() || _disposed) {
        // Retrying these types also publishes the deferred version update.
        _pendingTypes.addAll(typesToPush);
        return;
      }
      await _syncService.incrementSyncVersionForSettings();
      AppLogger.instance.event(
        LogEvents.syncVersionObserved,
        fields: {'phase': LogValue.token('debounced_push')},
      );
    }
  }

  /// Push a specific settings type
  Future<_DebouncedPushOutcome> _pushSettingsType(String type) async {
    try {
      switch (type) {
        case 'model_settings':
          final settings = _ref
              .read(modelSettingsProvider.notifier)
              .exportAllSettings();
          if (settings.isEmpty) return _DebouncedPushOutcome.skipped;
          return await _syncService.pushModelSettings(settings)
              ? _DebouncedPushOutcome.pushed
              : _DebouncedPushOutcome.failed;

        case 'web_search_settings':
          final settings = _ref
              .read(webSearchSettingsProvider.notifier)
              .exportToJson();
          return await _syncService.pushWebSearchSettings(settings)
              ? _DebouncedPushOutcome.pushed
              : _DebouncedPushOutcome.failed;

        case 'title_gen_settings':
          final settings = _ref
              .read(helperModelSettingsProvider.notifier)
              .toJson();
          final result = await _syncService.pushHelperModelSettings(settings);
          if (result) {
            await _ref
                .read(helperModelSettingsProvider.notifier)
                .setLastSyncedAt(DateTime.now().toUtc());
          }
          return result
              ? _DebouncedPushOutcome.pushed
              : _DebouncedPushOutcome.failed;

        case 'system_prompts':
          return await _ref
                  .read(settingsSyncOrchestratorProvider)
                  ._pushReconciledSystemPrompts()
              ? _DebouncedPushOutcome.pushed
              : _DebouncedPushOutcome.failed;

        case 'chat_retention_settings':
          final notifier = _ref.read(chatRetentionSettingsProvider.notifier);
          final policy = await notifier.waitForLoad();
          policy.requireCurrent();
          final settings = notifier.toJson();
          policy.requireCurrent();
          final result = await _syncService.pushChatRetentionSettings(settings);
          if (result) {
            await notifier.setLastSyncedAt(DateTime.now().toUtc());
          }
          return result
              ? _DebouncedPushOutcome.pushed
              : _DebouncedPushOutcome.failed;

        default:
          AppLogger.instance.event(
            LogEvents.syncPushBlocked,
            fields: _logFields(type, reason: 'unsupported_type'),
          );
          return _DebouncedPushOutcome.skipped;
      }
      // log-hygiene: ignore outcome is reported to the caller as timedOut and logged there
    } on BoundedRemoteTimeout {
      return _DebouncedPushOutcome.timedOut;
    } catch (e, stackTrace) {
      AppLogger.instance.event(
        LogEvents.syncPushFailed,
        fields: _logFields(type, mode: 'debounced'),
        error: e,
        stackTrace: stackTrace,
        localErrorDetail: true,
      );
      return _DebouncedPushOutcome.failed;
    }
  }

  /// Dispose the debounce timer
  void dispose() {
    _disposed = true;
    _batchRecovery.dispose();
    _debounceTimer?.cancel();
  }
}

/// Provider for debounced settings push service
final debouncedSettingsPushProvider = Provider<DebouncedSettingsPushService>((
  ref,
) {
  final syncService = ref.watch(settingsSyncServiceProvider);
  final service = DebouncedSettingsPushService(
    syncService: syncService,
    ref: ref,
  );
  ref.onDispose(() => service.dispose());
  return service;
});
