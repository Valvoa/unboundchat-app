// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../../core/local_data/local_data_identity.dart';
import '../../../../core/utils/log_ref.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';

import '../../domain/model_settings.dart';
import '../../domain/agent_preferences.dart';

/// Manages persistent model settings across the app
class ModelSettingsNotifier extends Notifier<Map<String, ModelSettings>> {
  static const _storageKey = 'model_settings_v1';
  static const _lastSyncedAtKey = 'model_settings_last_synced_at';
  late LocalDataIdentity _identity;
  Object? _buildToken;
  AgentPreferences _agentPrefs = const AgentPreferences();
  Future<void> _writes = Future.value();

  AgentPreferences get agentPreferences => _agentPrefs;
  Completer<void>? _loadCompleter;
  bool _isResolved = false;

  /// Callback invoked when settings are changed by the user (not during sync).
  /// Set this to trigger immediate sync when settings change.
  void Function()? onSettingsChanged;

  @override
  Map<String, ModelSettings> build() {
    final identity = ref.watch(localDataIdentityProvider);
    final token = Object();
    final loadCompleter = Completer<void>();
    _identity = identity;
    _buildToken = token;
    _loadCompleter = loadCompleter;
    _isResolved = false;
    _agentPrefs = const AgentPreferences();
    ref.onDispose(() {
      if (identical(_buildToken, token)) _buildToken = null;
    });
    _loadSettings(identity, token, loadCompleter);
    return {};
  }

  bool get isResolved => _isResolved;
  Object? get ownerToken => _buildToken;

  bool _isCurrent(LocalDataIdentity identity, Object token) =>
      _identity == identity && identical(_buildToken, token);

  Future<void> waitForResolution() async {
    if (_isResolved) return;
    await _loadCompleter?.future;
  }

  Future<void> _loadSettings(
    LocalDataIdentity identity,
    Object token,
    Completer<void> loadCompleter,
  ) async {
    final watch = Stopwatch()..start();
    var malformed = false;
    AppLogger.instance.event(
      LogEvents.modelAgentPrefsStarted,
      fields: {'step': LogValue.token('load')},
    );
    try {
      final prefs = await ref.read(
        localDataSharedPreferencesProvider(identity),
      );
      final jsonString = prefs.getString(
        localDataPreferenceKey(identity, _storageKey),
      );
      if (!_isCurrent(identity, token)) return;
      var loaded = <String, ModelSettings>{};
      if (jsonString != null) {
        try {
          final Map<String, dynamic> jsonMap = jsonDecode(jsonString);
          _agentPrefs = AgentPreferences(
            Map<String, dynamic>.from(
              jsonMap.remove('agentPrefs') as Map? ?? {},
            ),
          );
          loaded = jsonMap.map((key, value) {
            // Extract modelId from key (format: "provider:modelId")
            final modelId = _extractModelId(key);
            return MapEntry(
              key,
              ModelSettings.fromJson(
                value as Map<String, dynamic>,
                modelId: modelId,
              ),
            );
          });
        } catch (error, stackTrace) {
          malformed = true;
          AppLogger.instance.event(
            LogEvents.modelSettingsLoadDegraded,
            fields: {'state': LogValue.token('malformed')},
            error: error,
            stackTrace: stackTrace,
          );
          // Malformed prefs JSON — reset to empty map.
        }
      }
      if (!_isCurrent(identity, token)) return;
      state = loaded;
      _isResolved = true;
      ref.invalidate(isModelSettingsResolvedProvider);
      if (!malformed) {
        AppLogger.instance.event(
          LogEvents.modelAgentPrefsOk,
          fields: {
            'step': LogValue.token('load'),
            'count': LogValue.count(_agentPrefs.entries.length),
            'elapsedMs': LogValue.elapsed(watch.elapsed),
          },
        );
      }
    } catch (error) {
      AppLogger.instance.event(
        LogEvents.modelSettingsLoadDegraded,
        fields: {'errorRuntimeType': LogValue.errorType(error)},
        error: error,
      );
    } finally {
      if (!loadCompleter.isCompleted) loadCompleter.complete();
    }
  }

  Future<bool> _waitForCurrent(LocalDataIdentity identity, Object token) async {
    await waitForResolution();
    return _isCurrent(identity, token) && _isResolved;
  }

  /// Extract model ID from model key (format: "provider:modelId")
  static String _extractModelId(String modelKey) {
    final colonIndex = modelKey.indexOf(':');
    if (colonIndex == -1) return modelKey;
    return modelKey.substring(colonIndex + 1);
  }

  Future<void> _saveSettingsFor(
    LocalDataIdentity identity,
    Map<String, ModelSettings> settings, {
    AgentPreferences? agentPrefs,
  }) async {
    final jsonMap = settings.map((key, value) => MapEntry(key, value.toJson()));
    final preferences = agentPrefs ?? _agentPrefs;
    if (preferences.json.isNotEmpty) jsonMap['agentPrefs'] = preferences.json;
    final encoded = jsonEncode(jsonMap);
    final prefs = await ref.read(localDataSharedPreferencesProvider(identity));
    if (!await prefs.setString(
      localDataPreferenceKey(identity, _storageKey),
      encoded,
    )) {
      throw StateError('model_settings_write_rejected');
    }
  }

  Future<void> _serialize(Future<void> Function() action) {
    final previous = _writes;
    final settled = Completer<void>();
    _writes = settled.future;
    return () async {
      await previous;
      try {
        await action();
      } finally {
        settled.complete();
      }
    }();
  }

  /// Uses the existing timestamp and debounced encrypted settings sync path.
  Future<void> updateAgentPreferences(
    String gatewayId, {
    String? name,
    bool toggleFavorite = false,
  }) {
    final identity = _identity;
    final token = _buildToken!;
    final operation = name == null ? 'favorite' : 'rename';
    return _serialize(() async {
      final watch = Stopwatch()..start();
      AppLogger.instance.event(
        LogEvents.modelAgentPrefsStarted,
        fields: {
          'step': LogValue.token(operation),
          'gatewayId': LogValue.ref(LogRef.gateway(gatewayId)),
        },
      );
      try {
        if (!await _waitForCurrent(identity, token)) {
          throw StateError('agent_preferences_owner_unavailable');
        }
        final updated = _agentPrefs.update(
          gatewayId,
          name: name,
          favorite: toggleFavorite
              ? !_agentPrefs.favorites.contains(gatewayId)
              : null,
        );
        await _saveSettingsFor(identity, state, agentPrefs: updated);
        await _updateLocalTimestamp(identity);
        if (!_isCurrent(identity, token)) {
          throw StateError('agent_preferences_owner_retired');
        }
        _agentPrefs = updated;
        state = {...state};
        onSettingsChanged?.call();
        AppLogger.instance.event(
          LogEvents.modelAgentPrefsOk,
          fields: {
            'step': LogValue.token(operation),
            'gatewayId': LogValue.ref(LogRef.gateway(gatewayId)),
            'elapsedMs': LogValue.elapsed(watch.elapsed),
          },
        );
      } catch (error) {
        AppLogger.instance.event(
          LogEvents.modelAgentPrefsFailed,
          fields: {
            'step': LogValue.token(operation),
            'gatewayId': LogValue.ref(LogRef.gateway(gatewayId)),
            'errorRuntimeType': LogValue.errorType(error),
            'errorCode': LogValue.errorCode(
              stableDiagnosticErrorCode(error, 'storage'),
            ),
            'elapsedMs': LogValue.elapsed(watch.elapsed),
          },
        );
        rethrow;
      }
    });
  }

  /// Get settings for a specific model
  ModelSettings getSettings(String modelKey) {
    if (state.containsKey(modelKey)) {
      return state[modelKey]!;
    }
    // Return model-specific defaults
    final modelId = _extractModelId(modelKey);
    return ModelSettings.defaultsForModel(modelId);
  }

  /// Update settings for a specific model
  Future<void> updateSettings(String modelKey, ModelSettings settings) async {
    final identity = _identity;
    final token = _buildToken!;
    return _serialize(() async {
      final watch = Stopwatch()..start();
      AppLogger.instance.event(
        LogEvents.modelAgentPrefsStarted,
        fields: {'step': LogValue.token('model_save')},
      );
      try {
        if (!await _waitForCurrent(identity, token)) {
          throw StateError('model_settings_owner_unavailable');
        }
        final updated = {...state, modelKey: settings};
        await _saveSettingsFor(identity, updated);
        await _updateLocalTimestamp(identity);
        if (!_isCurrent(identity, token)) {
          throw StateError('model_settings_owner_retired');
        }
        state = updated;
        onSettingsChanged?.call();
        AppLogger.instance.event(
          LogEvents.modelAgentPrefsOk,
          fields: {
            'step': LogValue.token('model_save'),
            'elapsedMs': LogValue.elapsed(watch.elapsed),
          },
        );
      } catch (error) {
        AppLogger.instance.event(
          LogEvents.modelAgentPrefsFailed,
          fields: {
            'step': LogValue.token('model_save'),
            'errorRuntimeType': LogValue.errorType(error),
            'errorCode': LogValue.errorCode(
              stableDiagnosticErrorCode(error, 'storage'),
            ),
            'elapsedMs': LogValue.elapsed(watch.elapsed),
          },
        );
        rethrow;
      }
    });
  }

  /// Reset a specific model to default settings
  Future<void> resetToDefaults(String modelKey) async {
    final identity = _identity;
    final token = _buildToken!;
    return _serialize(() async {
      final watch = Stopwatch()..start();
      AppLogger.instance.event(
        LogEvents.modelAgentPrefsStarted,
        fields: {'step': LogValue.token('model_reset')},
      );
      try {
        if (!await _waitForCurrent(identity, token)) {
          throw StateError('model_settings_owner_unavailable');
        }
        // Absence means "not edited here" when devices merge. A default
        // record carries the reset through the existing encrypted sync path.
        final newState = {
          ...state,
          modelKey: ModelSettings.defaultsForModel(_extractModelId(modelKey)),
        };
        await _saveSettingsFor(identity, newState);
        await _updateLocalTimestamp(identity);
        if (!_isCurrent(identity, token)) {
          throw StateError('model_settings_owner_retired');
        }
        state = newState;
        onSettingsChanged?.call();
        AppLogger.instance.event(
          LogEvents.modelAgentPrefsOk,
          fields: {
            'step': LogValue.token('model_reset'),
            'elapsedMs': LogValue.elapsed(watch.elapsed),
          },
        );
      } catch (error) {
        AppLogger.instance.event(
          LogEvents.modelAgentPrefsFailed,
          fields: {
            'step': LogValue.token('model_reset'),
            'errorRuntimeType': LogValue.errorType(error),
            'errorCode': LogValue.errorCode(
              stableDiagnosticErrorCode(error, 'storage'),
            ),
            'elapsedMs': LogValue.elapsed(watch.elapsed),
          },
        );
        rethrow;
      }
    });
  }

  /// Update the local timestamp when settings change
  Future<void> _updateLocalTimestamp(LocalDataIdentity identity) async {
    final prefs = await ref.read(localDataSharedPreferencesProvider(identity));
    if (!await prefs.setString(
      localDataPreferenceKey(identity, _lastSyncedAtKey),
      DateTime.now().toUtc().toIso8601String(),
    )) {
      throw StateError('model_settings_timestamp_write_rejected');
    }
  }

  /// Get the local last synced timestamp
  Future<DateTime?> getLastSyncedAt() async {
    final identity = _identity;
    final prefs = await ref.read(localDataSharedPreferencesProvider(identity));
    final timestamp = prefs.getString(
      localDataPreferenceKey(identity, _lastSyncedAtKey),
    );
    if (timestamp == null) return null;
    return DateTime.tryParse(timestamp);
  }

  /// Update the local last synced timestamp (call after successful sync)
  Future<void> setLastSyncedAt(DateTime timestamp) async {
    final identity = _identity;
    final prefs = await ref.read(localDataSharedPreferencesProvider(identity));
    await prefs.setString(
      localDataPreferenceKey(identity, _lastSyncedAtKey),
      timestamp.toUtc().toIso8601String(),
    );
  }

  /// Check if a model has custom settings
  bool hasCustomSettings(String modelKey) {
    final settings = state[modelKey];
    return settings != null &&
        settings != ModelSettings.defaultsForModel(_extractModelId(modelKey));
  }

  /// Export all model settings as JSON for sync
  Map<String, dynamic> exportAllSettings() {
    return {
      ...state.map((key, value) => MapEntry(key, value.toJson())),
      if (_agentPrefs.json.isNotEmpty) 'agentPrefs': _agentPrefs.json,
    };
  }

  /// Normalize only the supplied snapshot, without merging local edits into it.
  /// Sync acknowledgements must use the same model defaults as import/export.
  static Map<String, dynamic> normalizeSyncSettings(
    Map<String, dynamic> settings,
  ) => {
    for (final entry in settings.entries)
      if (entry.key != 'agentPrefs' && entry.value is Map<String, dynamic>)
        entry.key: ModelSettings.fromJson(
          entry.value as Map<String, dynamic>,
          modelId: _extractModelId(entry.key),
        ).toJson(),
    if ((settings['agentPrefs'] as Map?)?.isNotEmpty == true)
      'agentPrefs': Map<String, dynamic>.from(settings['agentPrefs'] as Map),
  };

  /// Import model settings from sync
  ///
  /// If [clearExisting] is true, replaces all settings.
  /// If false, merges with existing (cloud values override local for same keys).
  Future<void> importAllSettings(
    Map<String, dynamic> settings, {
    bool clearExisting = false,
  }) async {
    final identity = _identity;
    final token = _buildToken!;
    return _serialize(() async {
      if (!await _waitForCurrent(identity, token)) return;
      final Map<String, ModelSettings> imported = {};

      final rawPrefs = settings['agentPrefs'];
      final incoming = AgentPreferences(
        Map<String, dynamic>.from(rawPrefs as Map? ?? {}),
      );
      final mergedPrefs = clearExisting
          ? incoming
          : _agentPrefs.merge(incoming);
      for (final entry in settings.entries) {
        if (entry.key == 'agentPrefs') continue;
        if (entry.value is Map<String, dynamic>) {
          final modelId = _extractModelId(entry.key);
          imported[entry.key] = ModelSettings.fromJson(
            entry.value as Map<String, dynamic>,
            modelId: modelId,
          );
        }
      }

      final merged = clearExisting ? imported : {...state, ...imported};
      await _saveSettingsFor(identity, merged, agentPrefs: mergedPrefs);
      if (!_isCurrent(identity, token)) return;
      _agentPrefs = mergedPrefs;
      state = merged;
    });
  }
}

/// Provider for all model settings
final modelSettingsProvider =
    NotifierProvider<ModelSettingsNotifier, Map<String, ModelSettings>>(
      ModelSettingsNotifier.new,
    );

final isModelSettingsResolvedProvider = Provider<bool>((ref) {
  ref.watch(modelSettingsProvider);
  return ref.read(modelSettingsProvider.notifier).isResolved;
});

/// Get settings for a specific model (convenience provider)
final modelSettingsForProvider = Provider.family<ModelSettings, String>((
  ref,
  modelKey,
) {
  return ref.watch(modelSettingsProvider.notifier).getSettings(modelKey);
});
