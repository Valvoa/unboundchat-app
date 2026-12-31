// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../../../core/database/database_provider.dart';
import '../../../../core/errors/exceptions.dart';
import '../../../../core/local_data/local_data_identity.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../domain/agent_chat_settings.dart';
import '../../domain/agent_permission.dart';

/// Identity-scoped preference holding the global [AgentChatSettings] JSON.
///
/// The legacy data migrator reads it raw for the retired `persona` voice.
const agentChatSettingsStorageKey = AgentChatSettingsNotifier._storageKey;

/// Retired key that still carries the pre-v2 agent voice until the
/// `personas_to_identity_v1` migration has moved it into SOUL.
const _legacyPersonaKey = 'persona';

class AgentChatSettingsNotifier extends Notifier<AgentChatSettings> {
  late LocalDataIdentity _identity;
  Object? _buildToken;
  Completer<void>? _loadCompleter;
  bool _isResolved = false;

  String _key(LocalDataIdentity identity, String legacyKey) =>
      localDataPreferenceKey(identity, legacyKey);

  @override
  AgentChatSettings build() {
    final identity = ref.watch(localDataIdentityProvider);
    final token = Object();
    final completer = Completer<void>();
    _identity = identity;
    _buildToken = token;
    _loadCompleter = completer;
    _isResolved = false;
    ref.onDispose(() {
      if (identical(_buildToken, token)) _buildToken = null;
    });
    // Settings belong to the physical data partition. Reopening it replaces
    // the database, sometimes under the same identity, so reload with it.
    ref.watch(databaseProvider);
    _loadSettings(identity, token, completer);
    return AgentChatSettings.defaults();
  }

  static const _storageKey = 'agent_chat_settings_v1';
  static const _defaultsMigrationKey =
      'agent_chat_settings_defaults_v2_migrated';
  static const _autonomyV4MigrationKey =
      'agent_chat_settings_autonomy_v4_migrated';

  /// Completes once the active identity's load (and any one-time migration)
  /// has finished, so consumers cannot reuse a previous account's completion.
  Future<void> waitForLoad() => _loadCompleter!.future;

  bool get isResolved => _isResolved;

  bool _isCurrent(LocalDataIdentity identity, Object token) =>
      _identity == identity && identical(_buildToken, token);

  Future<void> _loadSettings(
    LocalDataIdentity identity,
    Object token,
    Completer<void> completer,
  ) async {
    try {
      final prefs = await ref.read(
        localDataSharedPreferencesProvider(identity),
      );
      final raw = prefs.getString(_key(identity, _storageKey));
      if (!_isCurrent(identity, token)) return;
      if (raw == null && prefs.settingsLost) {
        state = AgentChatSettings(autonomy: AgentAutonomyMode.askEveryTime);
      }
      Map<String, dynamic>? storedJson;
      if (raw != null && raw.isNotEmpty) {
        try {
          final decoded = jsonDecode(raw);
          if (decoded is Map<String, dynamic>) {
            storedJson = decoded;
          } else if (decoded is Map) {
            storedJson = decoded.map(
              (key, value) => MapEntry(key.toString(), value),
            );
          } else {
            throw const FormatException('Expected settings object');
          }
          if (_isCurrent(identity, token)) {
            state = AgentChatSettings.fromJson(storedJson);
          }
        } catch (error, stackTrace) {
          AppLogger.instance.event(
            LogEvents.agentChatSettingsLoadDegraded,
            fields: {'state': LogValue.token('malformed')},
            error: error,
            stackTrace: stackTrace,
          );
          if (_isCurrent(identity, token)) {
            state = AgentChatSettings.defaults();
          }
        }
      }
      if (!_isCurrent(identity, token)) return;
      await _migrateDefaultsV2(prefs, storedJson, identity);
      if (!_isCurrent(identity, token)) return;
      await _migrateAutonomyV4(prefs, storedJson, identity);
      if (!_isCurrent(identity, token)) return;
      _isResolved = true;
      // Readiness watches this notifier; invalidating it here forms a cycle.
      ref.notifyListeners();
    } catch (error) {
      AppLogger.instance.event(
        LogEvents.agentChatSettingsLoadDegraded,
        error: error,
      );
    } finally {
      if (!completer.isCompleted) completer.complete();
    }
  }

  /// Permission defaults as they were before the v2 broadening (all
  /// connector/browser/OCR/memory categories were ask-first). Used only by
  /// [_migrateDefaultsV2] to distinguish "still on the old default" from
  /// "user explicitly chose this mode".
  static const _v1AskFirstDefaults = <AgentPermissionCategory>{
    AgentPermissionCategory.connectorMetadataRead,
    AgentPermissionCategory.connectorContentRead,
    AgentPermissionCategory.connectorExternalWrite,
    AgentPermissionCategory.browserInspect,
    AgentPermissionCategory.browserInteract,
    AgentPermissionCategory.browserSubmit,
    AgentPermissionCategory.ocrImageExtraction,
    AgentPermissionCategory.memoryRead,
    AgentPermissionCategory.memoryWrite,
  };

  /// One-time re-default after the v2 defaults broadening. Stored settings
  /// persist all permission modes explicitly, so existing installs would
  /// otherwise keep the old ask-first defaults forever. Values equal to the
  /// old default move to the new default; anything else is treated as a
  /// deliberate user choice and preserved. `memoryWriteEnabled` follows the
  /// same rule for its old `false` default.
  Future<void> _migrateDefaultsV2(
    SharedPreferences prefs,
    Map<String, dynamic>? storedJson,
    LocalDataIdentity identity,
  ) async {
    try {
      if (prefs.getBool(_key(identity, _defaultsMigrationKey)) ?? false) return;
      if (storedJson == null) {
        // Nothing persisted (fresh install or unreadable blob already reset
        // to defaults) — the new defaults apply as-is.
        await prefs.setBool(_key(identity, _defaultsMigrationKey), true);
        return;
      }
      var next = state;
      for (final category in AgentPermissionCategory.values) {
        final oldDefault = _v1AskFirstDefaults.contains(category)
            ? AgentPermissionMode.askFirst
            : AgentPermissionMode.automatic;
        final newDefault = AgentChatSettings.defaultModeFor(category);
        if (newDefault == oldDefault) continue;
        if (next.modeFor(category) == oldDefault) {
          next = next.withPermissionMode(category, newDefault);
        }
      }
      if (!next.memoryWriteEnabled) {
        next = next.copyWith(memoryWriteEnabled: true);
      }
      if (next != state) {
        state = next;
        await _saveFor(identity, state);
      }
      await prefs.setBool(_key(identity, _defaultsMigrationKey), true);
      AppLogger.instance.event(
        LogEvents.agentChatSettingsMigrationOk,
        fields: {'phase': LogValue.token('defaults_v2')},
      );
    } catch (e) {
      AppLogger.instance.event(
        LogEvents.agentChatSettingsMigrationDegraded,
        fields: {'phase': LogValue.token('defaults_v2')},
        error: e,
      );
    }
  }

  Future<void> _migrateAutonomyV4(
    SharedPreferences prefs,
    Map<String, dynamic>? storedJson,
    LocalDataIdentity identity,
  ) async {
    try {
      if (prefs.getBool(_key(identity, _autonomyV4MigrationKey)) ?? false) {
        return;
      }
      if (storedJson != null && !storedJson.containsKey('autonomy')) {
        // fromJson chose the least permissive mode that covers old categories.
        await _saveFor(identity, state);
      }
      await prefs.setBool(_key(identity, _autonomyV4MigrationKey), true);
      AppLogger.instance.event(
        LogEvents.agentChatSettingsMigrationOk,
        fields: {'phase': LogValue.token('autonomy_v4')},
      );
    } catch (error) {
      AppLogger.instance.event(
        LogEvents.agentChatSettingsMigrationDegraded,
        fields: {'phase': LogValue.token('autonomy_v4')},
        error: error,
      );
    }
  }

  Future<bool> _waitForCurrent(
    LocalDataIdentity identity,
    Object token,
    Future<void> load,
  ) async {
    // The persisted settings load may fail. A mutation must fail closed: drop
    // it silently rather than persist a default over unread config, and do not
    // surface the load error here — resolve() is the API that reports
    // unavailability to callers that need it.
    var loaded = true;
    await load.catchError((Object error) {
      AppLogger.instance.event(
        LogEvents.uiAsyncDependencyDegraded,
        fields: {
          'entityKind': LogValue.token('agent_chat_settings_provider'),
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
        },
        error: error,
      );

      loaded = false;
    });
    if (!loaded) return false;
    return _isCurrent(identity, token) && _isResolved;
  }

  Future<void> _saveFor(
    LocalDataIdentity identity,
    AgentChatSettings settings,
  ) async {
    final prefs = await ref.read(localDataSharedPreferencesProvider(identity));
    final key = _key(identity, _storageKey);
    final json = settings.toJson();
    // The model no longer has a persona field, but the identity migration
    // still reads it from this preference. Carry it through every save so a
    // settings change made before that migration runs cannot erase it.
    final persona = _storedLegacyPersona(prefs.getString(key));
    if (persona != null) json[_legacyPersonaKey] = persona;
    await prefs.setString(key, jsonEncode(json));
  }

  String? _storedLegacyPersona(String? raw) {
    if (raw == null || raw.isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return null;
      final persona = decoded[_legacyPersonaKey];
      return persona is String && persona.trim().isNotEmpty ? persona : null;
    } on FormatException catch (error, stackTrace) {
      // Unreadable settings were already reported by the load; nothing in
      // them can be carried over.
      AppLogger.instance.event(
        LogEvents.agentChatSettingsLoadDegraded,
        fields: {'state': LogValue.token('persona_carry_malformed')},
        error: error,
        stackTrace: stackTrace,
      );
      return null;
    }
  }

  Future<void> _updateResolved(
    AgentChatSettings Function(AgentChatSettings current) update,
  ) async {
    final identity = _identity;
    final token = _buildToken!;
    final load = _loadCompleter!.future;
    if (!await _waitForCurrent(identity, token, load)) return;
    state = update(state);
    await _saveFor(identity, state);
  }

  Future<void> updateSettings(AgentChatSettings settings) {
    return _updateResolved((_) => settings);
  }

  Future<void> updatePermissionMode(
    AgentPermissionCategory category,
    AgentPermissionMode mode,
  ) {
    return _updateResolved(
      (current) => current.withPermissionMode(category, mode),
    );
  }

  Future<void> updateAutonomy(AgentAutonomyMode autonomy) {
    return _updateResolved((current) => current.copyWith(autonomy: autonomy));
  }

  /// Saves visual guidance preferences after the current account has loaded.
  Future<void> updateVisualsLevel(VisualsLevel level) {
    return _updateResolved((current) => current.copyWith(visualsLevel: level));
  }

  Future<void> updateMemoryWriteEnabled(bool enabled) {
    return _updateResolved(
      (current) => current.copyWith(memoryWriteEnabled: enabled),
    );
  }

  Future<void> updateAgentBrowserPersistentSignIn(bool enabled) {
    return _updateResolved(
      (current) => current.copyWith(agentBrowserPersistentSignIn: enabled),
    );
  }

  Future<void> resetToDefaults() {
    return _updateResolved((_) => AgentChatSettings.defaults());
  }
}

final agentChatSettingsProvider =
    NotifierProvider<AgentChatSettingsNotifier, AgentChatSettings>(
      AgentChatSettingsNotifier.new,
    );

final isAgentChatSettingsResolvedProvider = Provider<bool>((ref) {
  ref.watch(agentChatSettingsProvider);
  return ref.read(agentChatSettingsProvider.notifier).isResolved;
});

final class AgentChatSettingsUnavailableException
    with LoggableError
    implements Exception {
  const AgentChatSettingsUnavailableException();

  @override
  String get errorCode => AppErrorCode.agentChatSettingsUnavailable;

  @override
  String toString() => 'Agent chat settings are unavailable';
}

/// Resolves the effective [AgentChatSettings] for a conversation by applying
/// its `Conversations.agentSettings` override JSON onto the global defaults.
class AgentChatSettingsResolver {
  AgentChatSettingsResolver(this._ref);

  final Ref _ref;

  /// Waits for the notifier's initial load (and one-time migration) so a
  /// fast first send cannot observe pre-migration defaults.
  Future<AgentChatSettings> resolve(String? overrideJson) async {
    // A pending send may retain this resolver across a provider reset.
    if (!_ref.mounted) throw const AgentChatSettingsUnavailableException();
    final notifier = _ref.read(agentChatSettingsProvider.notifier);
    await notifier.waitForLoad();
    if (!_ref.mounted || !notifier.isResolved) {
      throw const AgentChatSettingsUnavailableException();
    }
    return AgentChatSettingsOverride.decode(
      overrideJson,
    ).resolve(_ref.read(agentChatSettingsProvider));
  }
}

final agentChatSettingsResolverProvider = Provider<AgentChatSettingsResolver>(
  AgentChatSettingsResolver.new,
);
