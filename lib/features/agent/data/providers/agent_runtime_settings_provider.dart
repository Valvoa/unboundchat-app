// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/local_data/local_data_identity.dart';
import '../../../../core/errors/exceptions.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../domain/runtime/runtime_settings.dart';

final agentRuntimeSettingsProvider =
    NotifierProvider<AgentRuntimeSettingsNotifier, AgentRuntimeSettings>(
      AgentRuntimeSettingsNotifier.new,
    );

/// Settings follow the same local identity partition as the database.
class AgentRuntimeSettingsNotifier extends Notifier<AgentRuntimeSettings> {
  static const storageKey = 'agent_runtime_settings_v1';
  // Unknown persisted choices cannot authorize memory transfer or learning.
  static const _unresolved = AgentRuntimeSettings(
    memoryEnabled: false,
    userProfileEnabled: false,
    backgroundLearningEnabled: false,
  );
  late LocalDataIdentity _identity;
  Object? _token;
  Completer<void>? _loaded;
  int _writeGeneration = 0;

  @override
  AgentRuntimeSettings build() {
    final identity = ref.watch(localDataIdentityProvider);
    final token = Object();
    _identity = identity;
    _token = token;
    _loaded = Completer<void>();
    ref.onDispose(() {
      if (identical(_token, token)) _token = null;
    });
    unawaited(_load(identity, token, _loaded!));
    return _unresolved;
  }

  Future<void> waitForLoad() => _loaded!.future;

  Future<void> _load(
    LocalDataIdentity identity,
    Object token,
    Completer<void> loaded,
  ) async {
    final generation = _writeGeneration;
    try {
      final prefs = await ref.read(
        localDataSharedPreferencesProvider(identity),
      );
      final raw = prefs.getString(localDataPreferenceKey(identity, storageKey));
      if (identical(_token, token) && generation == _writeGeneration) {
        if (raw == null) {
          // Fresh installs retain the established enabled defaults.
          state = const AgentRuntimeSettings();
        } else {
          final decoded = jsonDecode(raw);
          if (decoded is! Map) {
            throw const FormatException('Invalid runtime settings');
          }
          state = AgentRuntimeSettings.fromJson(
            decoded.cast<String, Object?>(),
          );
        }
        _logSettings('loaded');
      }
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.agentRuntimeMemorySettingsLoadDegraded,
        fields: {
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
        },
        error: error,
        stackTrace: stackTrace,
      );
      if (identical(_token, token) && generation == _writeGeneration) {
        state = _unresolved;
        _logSettings('load_failed');
      }
    } finally {
      loaded.complete();
    }
  }

  Future<void> update(AgentRuntimeSettings settings) async {
    final generation = ++_writeGeneration;
    final identity = _identity;
    final token = _token;
    final prefs = await ref.read(localDataSharedPreferencesProvider(identity));
    await prefs.setString(
      localDataPreferenceKey(identity, storageKey),
      jsonEncode(settings.toJson()),
    );
    if (identical(_token, token) && generation == _writeGeneration) {
      state = settings;
      _logSettings('updated');
    }
  }

  void _logSettings(String phase) {
    AppLogger.instance.event(
      LogEvents.settingsSnapshotObserved,
      fields: {
        'entityKind': LogValue.token('agent_runtime'),
        'phase': LogValue.token(phase),
        'memoryEnabled': LogValue.flag(state.memoryEnabled),
        'userProfileEnabled': LogValue.flag(state.userProfileEnabled),
        'backgroundLearningEnabled': LogValue.flag(
          state.backgroundLearningEnabled,
        ),
        'curatorLlmPassEnabled': LogValue.flag(state.curatorLlmPassEnabled),
      },
    );
  }
}
