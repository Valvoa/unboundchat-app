// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../../core/local_data/local_data_identity.dart';
import '../../../../core/errors/exceptions.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';

import '../../domain/web_search_settings.dart';

/// Manages persistent web search settings across the app
class WebSearchSettingsNotifier extends Notifier<WebSearchSettings> {
  static const _storageKey = 'web_search_settings_v1';
  static const _lastSyncedAtKey = 'web_search_settings_last_synced_at';
  late LocalDataIdentity _identity;
  Object? _buildToken;
  late Future<void> _loaded;
  Future<void> _writes = Future.value();

  /// Callback invoked when settings are changed by the user (not during sync).
  /// Set this to trigger immediate sync when settings change.
  void Function()? onSettingsChanged;

  @override
  WebSearchSettings build() {
    final identity = ref.watch(localDataIdentityProvider);
    final token = Object();
    _identity = identity;
    _buildToken = token;
    ref.onDispose(() {
      if (identical(_buildToken, token)) _buildToken = null;
    });
    _loaded = _loadSettings(identity, token);
    return const WebSearchSettings();
  }

  bool _isCurrent(LocalDataIdentity identity, Object token) =>
      _identity == identity && identical(_buildToken, token);

  Future<void> _loadSettings(LocalDataIdentity identity, Object token) async {
    final prefs = await ref.read(localDataSharedPreferencesProvider(identity));
    final jsonString = prefs.getString(
      localDataPreferenceKey(identity, _storageKey),
    );
    if (!_isCurrent(identity, token)) return;
    if (jsonString != null) {
      try {
        final Map<String, dynamic> jsonMap = jsonDecode(jsonString);
        final loaded = WebSearchSettings.fromJson(jsonMap);
        if (_isCurrent(identity, token)) state = loaded;
      } catch (error, stackTrace) {
        AppLogger.instance.event(
          LogEvents.settingsWebSearchSettingsLoadDegraded,
          error: error,
          stackTrace: stackTrace,
        );
        if (_isCurrent(identity, token)) {
          // Malformed prefs JSON — reset to defaults.
          state = const WebSearchSettings();
        }
      }
    }
  }

  Future<void> _writeAcknowledged(
    LocalDataIdentity identity,
    String key,
    String value,
  ) async {
    final prefs = await ref.read(localDataSharedPreferencesProvider(identity));
    try {
      if (!await prefs.setString(
        localDataPreferenceKey(identity, key),
        value,
      )) {
        throw StateError(AppErrorCode.syncPreferenceFailed);
      }
    } catch (error) {
      // Both refusal and exceptions can leave the plugin's cache ahead of disk.
      // The queued operation owns the structured failure event and propagation.
      await prefs.reload();
      rethrow;
    }
  }

  Future<void> _enqueue(
    Future<void> Function(LocalDataIdentity, Object) action,
  ) {
    final identity = _identity;
    final token = _buildToken!;
    final loaded = _loaded;
    final done = Completer<void>();
    _writes = _writes.then((_) async {
      final timer = Stopwatch()..start();
      AppLogger.instance.event(
        LogEvents.syncPreferenceEditStarted,
        fields: {'entityKind': LogValue.token('web_search_settings')},
      );
      try {
        await loaded;
        if (!_isCurrent(identity, token)) {
          throw StateError(AppErrorCode.syncPreferenceFailed);
        }
        await action(identity, token);
        AppLogger.instance.event(
          LogEvents.syncPreferenceEditOk,
          fields: {
            'entityKind': LogValue.token('web_search_settings'),
            'duration': LogValue.elapsed(timer.elapsed),
          },
        );
        done.complete();
      } catch (error, stack) {
        AppLogger.instance.event(
          LogEvents.syncPreferenceEditFailed,
          fields: {
            'entityKind': LogValue.token('web_search_settings'),
            'errorCode': LogValue.errorCode(AppErrorCode.syncPreferenceFailed),
            'errorRuntimeType': LogValue.errorType(error),
            'duration': LogValue.elapsed(timer.elapsed),
          },
        );
        done.completeError(error, stack);
      }
    });
    return done.future;
  }

  Future<void> _saveSettings(
    WebSearchSettings Function(WebSearchSettings) change, {
    bool fromSync = false,
  }) => _enqueue((identity, token) async {
    final next = change(state);
    await _writeAcknowledged(identity, _storageKey, jsonEncode(next.toJson()));
    if (_isCurrent(identity, token)) state = next;
    if (fromSync) return;
    // Settings are already durable if this second write fails. Keep their
    // acknowledged value, report the failure, and withhold the sync callback.
    await _writeAcknowledged(
      identity,
      _lastSyncedAtKey,
      DateTime.now().toUtc().toIso8601String(),
    );
    if (_isCurrent(identity, token)) onSettingsChanged?.call();
  });

  /// Get current settings
  WebSearchSettings get settings => state;

  /// Update settings
  Future<void> updateSettings(WebSearchSettings settings) =>
      _saveSettings((_) => settings);

  /// Update a single setting
  Future<void> updateMaxResults(int value) => _saveSettings(
    (current) => current.copyWith(maxResults: value.clamp(1, 10)),
  );

  Future<void> updateSearchContextSize(String value) async {
    if (['low', 'medium', 'high'].contains(value)) {
      await _saveSettings(
        (current) => current.copyWith(searchContextSize: value),
      );
    }
  }

  Future<void> updateShowSearchImages(bool value) =>
      _saveSettings((current) => current.copyWith(showSearchImages: value));

  Future<void> updateShowCitations(bool value) =>
      _saveSettings((current) => current.copyWith(showCitations: value));

  Future<void> updateEngineOverride(String? value) async {
    if (value == null || ['native', 'exa'].contains(value)) {
      await _saveSettings(
        (current) => current.copyWith(
          engineOverride: value,
          clearEngineOverride: value == null,
        ),
      );
    }
  }

  /// Reset to default settings
  Future<void> resetToDefaults() =>
      _saveSettings((_) => const WebSearchSettings());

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
  Future<void> setLastSyncedAt(DateTime timestamp) => _enqueue(
    (identity, token) => _writeAcknowledged(
      identity,
      _lastSyncedAtKey,
      timestamp.toUtc().toIso8601String(),
    ),
  );

  /// Check if settings differ from defaults
  bool get hasCustomSettings => !state.isDefault;

  /// Export settings as JSON for sync
  Map<String, dynamic> exportToJson() {
    return state.toJson();
  }

  /// Import settings from sync
  Future<void> importFromJson(Map<String, dynamic> json) =>
      _saveSettings((_) => WebSearchSettings.fromJson(json), fromSync: true);
}

/// Provider for web search settings
final webSearchSettingsProvider =
    NotifierProvider<WebSearchSettingsNotifier, WebSearchSettings>(
      WebSearchSettingsNotifier.new,
    );
