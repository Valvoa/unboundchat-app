// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../core/local_data/local_data_identity.dart';

import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import 'helper_model_settings.dart';

/// Manages helper model settings persistence and sync.
///
/// Follows the same SharedPreferences + Completer pattern as other
/// settings notifiers in the codebase.
class HelperModelNotifier extends Notifier<HelperModelSettings> {
  // SharedPreferences keys
  // Encode the choice atomically with the key, including in local backups.
  static const _chosenDefault =
      'explicit:${HelperModelSettings.defaultNamingKey}';
  static const _chatNamingEnabledKey = 'helper_chat_naming_enabled';
  static const _chatNamingModelKeyKey = 'helper_chat_naming_model_key';
  static const _transcriptionEnabledKey = 'helper_transcription_enabled';
  static const _transcriptionModelKeyKey = 'helper_transcription_model_key';
  static const _playbackEnabledKey = 'helper_playback_enabled';
  static const _playbackModelKeyKey = 'helper_playback_model_key';
  static const _lastSyncedAtKey = 'helper_models_last_synced_at';

  // Legacy keys for migration
  static const _legacyEnabledKey = 'title_gen_enabled';
  static const _legacyModelKeyKey = 'title_gen_model_key';
  static const _legacyLastSyncedAtKey = 'title_gen_last_synced_at';

  bool _isLoaded = false;
  Completer<void>? _loadCompleter;
  late LocalDataIdentity _identity;
  Object? _buildToken;

  /// Callback invoked when settings change (for sync trigger).
  void Function()? onSettingsChanged;

  @override
  HelperModelSettings build() {
    final identity = ref.watch(localDataIdentityProvider);
    final token = Object();
    final completer = Completer<void>();
    _identity = identity;
    _buildToken = token;
    _isLoaded = false;
    _loadCompleter = completer;
    ref.onDispose(() {
      if (identical(_buildToken, token)) _buildToken = null;
    });
    _load(identity, token, completer);
    return const HelperModelSettings();
  }

  bool get isLoaded => _isLoaded;

  /// Wait for initial load from SharedPreferences.
  Future<void> waitForLoad() async {
    if (_isLoaded) return;
    await _loadCompleter?.future;
  }

  bool _isCurrent(LocalDataIdentity identity, Object token) =>
      _identity == identity && identical(_buildToken, token);

  Future<LocalDataPreferences> _preferences(LocalDataIdentity identity) =>
      ref.read(localDataPreferencesProvider(identity));

  Future<void> _load(
    LocalDataIdentity identity,
    Object token,
    Completer<void> completer,
  ) async {
    try {
      final prefs = await _preferences(identity);

      // Check for legacy keys and migrate if needed
      await _migrateFromLegacy(prefs);
      if (!_isCurrent(identity, token)) return;

      final defaults = prefs.settingsLost
          ? const HelperModelSettings(
              audioTranscriptionEnabled: false,
              audioPlaybackEnabled: false,
            )
          : const HelperModelSettings();
      final chosen = prefs.getString(_chatNamingModelKeyKey) == _chosenDefault;
      final loaded = HelperModelSettings(
        defaultNamingKeyChosen: chosen,
        chatNamingEnabled:
            prefs.getBool(_chatNamingEnabledKey) ?? defaults.chatNamingEnabled,
        chatNamingModelKey: chosen
            ? defaults.chatNamingModelKey
            : _readModel(
                prefs,
                _chatNamingModelKeyKey,
                defaults.chatNamingModelKey,
              ),
        audioTranscriptionEnabled:
            prefs.getBool(_transcriptionEnabledKey) ??
            defaults.audioTranscriptionEnabled,
        audioTranscriptionModelKey: _readModel(
          prefs,
          _transcriptionModelKeyKey,
          defaults.audioTranscriptionModelKey,
        ),
        audioPlaybackEnabled:
            prefs.getBool(_playbackEnabledKey) ?? defaults.audioPlaybackEnabled,
        audioPlaybackModelKey: _readModel(
          prefs,
          _playbackModelKeyKey,
          defaults.audioPlaybackModelKey,
        ),
      );
      if (!_isCurrent(identity, token)) return;
      state = loaded;

      _logSettings(loaded);
    } catch (e) {
      // Defaults remain in `state` if prefs/migration throws. The
      // finally block below always completes this build's Completer so
      // waitForLoad() callers don't strand.
      AppLogger.instance.event(
        LogEvents.uiHelperSettingsDegraded,
        fields: {'phase': LogValue.token('load')},
        error: e,
        localErrorDetail: true,
      );
    } finally {
      if (_isCurrent(identity, token)) _isLoaded = true;
      if (!completer.isCompleted) completer.complete();
    }
  }

  /// Migrate from old title_gen_* keys to new helper_* keys.
  Future<void> _migrateFromLegacy(LocalDataPreferences prefs) async {
    final hadLegacy =
        prefs.containsKey(_legacyEnabledKey) ||
        prefs.containsKey(_legacyModelKeyKey);

    if (!hadLegacy) return;

    // Only migrate if new keys haven't been set yet
    if (prefs.containsKey(_chatNamingEnabledKey)) return;

    final legacyEnabled = prefs.getBool(_legacyEnabledKey) ?? false;
    final legacyModelKey = prefs.getString(_legacyModelKeyKey);
    final legacySyncedAt = prefs.getString(_legacyLastSyncedAtKey);

    // Write to new keys
    await prefs.setBool(_chatNamingEnabledKey, legacyEnabled);
    if (legacyModelKey != null) {
      await prefs.setString(_chatNamingModelKeyKey, legacyModelKey);
    }
    if (legacySyncedAt != null) {
      await prefs.setString(_lastSyncedAtKey, legacySyncedAt);
    }

    // Remove old keys
    await prefs.remove(_legacyEnabledKey);
    await prefs.remove(_legacyModelKeyKey);
    await prefs.remove(_legacyLastSyncedAtKey);

    AppLogger.instance.event(
      LogEvents.uiHelperSettingsMigrationOk,
      fields: {
        'enabled': LogValue.flag(legacyEnabled),
        'hasModel': LogValue.flag(legacyModelKey != null),
      },
    );
  }

  void _logSettings(HelperModelSettings settings) {
    AppLogger.instance.event(
      LogEvents.uiHelperSettingsTrace,
      fields: {
        'chatNaming': LogValue.flag(settings.chatNamingEnabled),
        'transcription': LogValue.flag(settings.audioTranscriptionEnabled),
        'playback': LogValue.flag(settings.audioPlaybackEnabled),
        'chatNamingHasModel': LogValue.flag(
          settings.chatNamingModelKey != null,
        ),
        'transcriptionHasModel': LogValue.flag(
          settings.audioTranscriptionModelKey != null,
        ),
        'playbackHasModel': LogValue.flag(
          settings.audioPlaybackModelKey != null,
        ),
      },
    );
  }

  // Empty is an explicit unset value; an absent preference keeps first-install
  // defaults. This local representation never enters the sync JSON format.
  String? _readModel(LocalDataPreferences prefs, String key, String? fallback) {
    final saved = prefs.getString(key);
    return saved == null
        ? fallback
        : saved.isEmpty
        ? null
        : saved;
  }

  // ─── Setters ───────────────────────────────────

  Future<void> setChatNamingEnabled(bool enabled) async {
    if (state.chatNamingEnabled == enabled) return;
    final identity = _identity;
    final token = _buildToken!;
    state = state.copyWith(chatNamingEnabled: enabled);
    final prefs = await _preferences(identity);
    await prefs.setBool(_chatNamingEnabledKey, enabled);
    await _touchTimestamp(prefs);
    if (_isCurrent(identity, token)) onSettingsChanged?.call();
  }

  Future<void> setChatNamingModelKey(String? modelKey) async {
    final chosen = modelKey == HelperModelSettings.defaultNamingKey;
    if (state.chatNamingModelKey == modelKey &&
        state.defaultNamingKeyChosen == chosen) {
      return;
    }
    final identity = _identity;
    final token = _buildToken!;
    state = HelperModelSettings(
      chatNamingEnabled: state.chatNamingEnabled,
      chatNamingModelKey: modelKey,
      defaultNamingKeyChosen: chosen,
      audioTranscriptionEnabled: state.audioTranscriptionEnabled,
      audioTranscriptionModelKey: state.audioTranscriptionModelKey,
      audioPlaybackEnabled: state.audioPlaybackEnabled,
      audioPlaybackModelKey: state.audioPlaybackModelKey,
    );
    _logSettings(state);
    final prefs = await _preferences(identity);
    if (modelKey != null) {
      await prefs.setString(
        _chatNamingModelKeyKey,
        chosen ? _chosenDefault : modelKey,
      );
    } else {
      await prefs.setString(_chatNamingModelKeyKey, '');
    }
    await _touchTimestamp(prefs);
    if (_isCurrent(identity, token)) onSettingsChanged?.call();
  }

  Future<void> setAudioTranscriptionEnabled(bool enabled) async {
    if (state.audioTranscriptionEnabled == enabled) return;
    final identity = _identity;
    final token = _buildToken!;
    state = state.copyWith(audioTranscriptionEnabled: enabled);
    final prefs = await _preferences(identity);
    await prefs.setBool(_transcriptionEnabledKey, enabled);
    await _touchTimestamp(prefs);
    if (_isCurrent(identity, token)) onSettingsChanged?.call();
  }

  Future<void> setAudioTranscriptionModelKey(String? modelKey) async {
    if (state.audioTranscriptionModelKey == modelKey) return;
    final identity = _identity;
    final token = _buildToken!;
    state = HelperModelSettings(
      chatNamingEnabled: state.chatNamingEnabled,
      chatNamingModelKey: state.chatNamingModelKey,
      defaultNamingKeyChosen: state.defaultNamingKeyChosen,
      audioTranscriptionEnabled: state.audioTranscriptionEnabled,
      audioTranscriptionModelKey: modelKey,
      audioPlaybackEnabled: state.audioPlaybackEnabled,
      audioPlaybackModelKey: state.audioPlaybackModelKey,
    );
    _logSettings(state);
    final prefs = await _preferences(identity);
    if (modelKey != null) {
      await prefs.setString(_transcriptionModelKeyKey, modelKey);
    } else {
      await prefs.setString(_transcriptionModelKeyKey, '');
    }
    await _touchTimestamp(prefs);
    if (_isCurrent(identity, token)) onSettingsChanged?.call();
  }

  Future<void> setAudioPlaybackEnabled(bool enabled) async {
    if (state.audioPlaybackEnabled == enabled) return;
    final identity = _identity;
    final token = _buildToken!;
    state = state.copyWith(audioPlaybackEnabled: enabled);
    final prefs = await _preferences(identity);
    await prefs.setBool(_playbackEnabledKey, enabled);
    await _touchTimestamp(prefs);
    if (_isCurrent(identity, token)) onSettingsChanged?.call();
  }

  Future<void> setAudioPlaybackModelKey(String? modelKey) async {
    if (state.audioPlaybackModelKey == modelKey) return;
    final identity = _identity;
    final token = _buildToken!;
    state = HelperModelSettings(
      chatNamingEnabled: state.chatNamingEnabled,
      chatNamingModelKey: state.chatNamingModelKey,
      defaultNamingKeyChosen: state.defaultNamingKeyChosen,
      audioTranscriptionEnabled: state.audioTranscriptionEnabled,
      audioTranscriptionModelKey: state.audioTranscriptionModelKey,
      audioPlaybackEnabled: state.audioPlaybackEnabled,
      audioPlaybackModelKey: modelKey,
    );
    _logSettings(state);
    final prefs = await _preferences(identity);
    if (modelKey != null) {
      await prefs.setString(_playbackModelKeyKey, modelKey);
    } else {
      await prefs.setString(_playbackModelKeyKey, '');
    }
    await _touchTimestamp(prefs);
    if (_isCurrent(identity, token)) onSettingsChanged?.call();
  }

  // ─── Sync helpers ──────────────────────────────

  Future<DateTime?> getLastSyncedAt() async {
    final identity = _identity;
    final prefs = await _preferences(identity);
    final ts = prefs.getString(_lastSyncedAtKey);
    if (ts == null) return null;
    return DateTime.tryParse(ts);
  }

  Future<void> setLastSyncedAt(DateTime timestamp) async {
    final identity = _identity;
    final prefs = await _preferences(identity);
    await prefs.setString(
      _lastSyncedAtKey,
      timestamp.toUtc().toIso8601String(),
    );
  }

  Map<String, dynamic> toJson() => state.toJson();

  /// Import settings from sync. Handles both new and legacy
  /// JSON formats via [HelperModelSettings.fromJson].
  Future<void> fromJson(Map<String, dynamic> json) async {
    final identity = _identity;
    final imported = HelperModelSettings.fromJson(json);
    state = imported;
    _logSettings(imported);

    final prefs = await _preferences(identity);
    await prefs.setBool(_chatNamingEnabledKey, imported.chatNamingEnabled);
    if (imported.chatNamingModelKey != null) {
      await prefs.setString(
        _chatNamingModelKeyKey,
        imported.defaultNamingKeyChosen
            ? _chosenDefault
            : imported.chatNamingModelKey!,
      );
    } else {
      await prefs.setString(_chatNamingModelKeyKey, '');
    }
    await prefs.setBool(
      _transcriptionEnabledKey,
      imported.audioTranscriptionEnabled,
    );
    if (imported.audioTranscriptionModelKey != null) {
      await prefs.setString(
        _transcriptionModelKeyKey,
        imported.audioTranscriptionModelKey!,
      );
    } else {
      await prefs.setString(_transcriptionModelKeyKey, '');
    }
    await prefs.setBool(_playbackEnabledKey, imported.audioPlaybackEnabled);
    if (imported.audioPlaybackModelKey != null) {
      await prefs.setString(
        _playbackModelKeyKey,
        imported.audioPlaybackModelKey!,
      );
    } else {
      await prefs.setString(_playbackModelKeyKey, '');
    }
  }

  // ─── Private ───────────────────────────────────

  Future<void> _touchTimestamp(LocalDataPreferences prefs) async {
    await prefs.setString(
      _lastSyncedAtKey,
      DateTime.now().toUtc().toIso8601String(),
    );
  }
}

final helperModelSettingsProvider =
    NotifierProvider<HelperModelNotifier, HelperModelSettings>(
      HelperModelNotifier.new,
    );
