// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:uuid/uuid.dart';
import '../../../../core/local_data/local_data_identity.dart';
import '../../../../core/errors/exceptions.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';

import '../models/model_preset.dart';

/// Provider for managing model presets
class ModelPresetsNotifier extends Notifier<List<ModelPreset>> {
  static const _presetsKey = 'model_presets';
  static const _uuid = Uuid();
  late LocalDataIdentity _identity;
  Object? _buildToken;
  late Future<void> _loaded;
  Future<void> _writes = Future.value();

  @override
  List<ModelPreset> build() {
    final identity = ref.watch(localDataIdentityProvider);
    final token = Object();
    _identity = identity;
    _buildToken = token;
    ref.onDispose(() {
      if (identical(_buildToken, token)) _buildToken = null;
    });
    _loaded = _loadPresets(identity, token);
    return [];
  }

  bool _isCurrent(LocalDataIdentity identity, Object token) =>
      _identity == identity && identical(_buildToken, token);

  Future<void> _loadPresets(LocalDataIdentity identity, Object token) async {
    final prefs = await ref.read(localDataSharedPreferencesProvider(identity));
    final jsonStr = prefs.getString(
      localDataPreferenceKey(identity, _presetsKey),
    );
    if (!_isCurrent(identity, token)) return;
    if (jsonStr != null && jsonStr.isNotEmpty) {
      try {
        state = ModelPreset.decodeList(jsonStr);
      } catch (error, stackTrace) {
        AppLogger.instance.event(
          LogEvents.modelPresetsLoadDegraded,
          error: error,
          stackTrace: stackTrace,
        );
        // Malformed prefs JSON — reset to empty list.
        state = [];
      }
    }
  }

  Future<void> _savePresets(
    List<ModelPreset> Function(List<ModelPreset>) change,
  ) {
    final identity = _identity;
    final token = _buildToken!;
    final loaded = _loaded;
    final done = Completer<void>();
    // Compute from the last acknowledged state, after earlier writes settle.
    _writes = _writes.then((_) async {
      final timer = Stopwatch()..start();
      AppLogger.instance.event(
        LogEvents.syncPreferenceEditStarted,
        fields: {'entityKind': LogValue.token('model_presets')},
      );
      try {
        await loaded;
        if (!_isCurrent(identity, token)) {
          throw StateError(AppErrorCode.syncPreferenceFailed);
        }
        final next = change(state);
        final prefs = await ref.read(
          localDataSharedPreferencesProvider(identity),
        );
        try {
          if (!await prefs.setString(
            localDataPreferenceKey(identity, _presetsKey),
            ModelPreset.encodeList(next),
          )) {
            throw StateError(AppErrorCode.syncPreferenceFailed);
          }
        } catch (error) {
          // Reload the cache even when the backend throws instead of refusing.
          // The outer handler reports the failure and preserves the caller error.
          await prefs.reload();
          rethrow;
        }
        if (_isCurrent(identity, token)) state = next;
        AppLogger.instance.event(
          LogEvents.syncPreferenceEditOk,
          fields: {
            'entityKind': LogValue.token('model_presets'),
            'duration': LogValue.elapsed(timer.elapsed),
          },
        );
        done.complete();
      } catch (error, stack) {
        AppLogger.instance.event(
          LogEvents.syncPreferenceEditFailed,
          fields: {
            'entityKind': LogValue.token('model_presets'),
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

  /// Add a new preset
  Future<ModelPreset> addPreset({
    required String name,
    String? modelId,
    double? temperature,
    int? maxTokens,
    String? systemPrompt,
    String? reasoningEffort,
  }) async {
    final preset = ModelPreset(
      id: _uuid.v4(),
      name: name,
      modelId: modelId,
      temperature: temperature,
      maxTokens: maxTokens,
      systemPrompt: systemPrompt,
      reasoningEffort: reasoningEffort,
      createdAt: DateTime.now(),
    );

    await _savePresets((current) => [...current, preset]);
    return preset;
  }

  /// Update an existing preset
  Future<void> updatePreset(ModelPreset preset) async {
    await _savePresets(
      (current) => current.map((p) => p.id == preset.id ? preset : p).toList(),
    );
  }

  /// Delete a preset
  Future<void> deletePreset(String id) async {
    await _savePresets((current) => current.where((p) => p.id != id).toList());
  }

  /// Get a preset by ID
  ModelPreset? getPreset(String id) {
    for (final preset in state) {
      if (preset.id == id) return preset;
    }
    return null;
  }
}

/// Global provider for model presets
final modelPresetsProvider =
    NotifierProvider<ModelPresetsNotifier, List<ModelPreset>>(
      ModelPresetsNotifier.new,
    );
