// SPDX-License-Identifier: MIT
/// The last-used and recent model preferences.
///
/// Per-identity persisted model choices, kept apart from the catalog
/// repository. `model_repository.dart` re-exports this library.
library;

import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/local_data/local_data_identity.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';

/// Provider for persisting and loading the last used model
class LastUsedModelNotifier extends Notifier<String?> {
  static const _lastUsedModelKey = 'last_used_model_key';
  bool _isLoaded = false;
  Completer<void>? _loadCompleter;
  late LocalDataIdentity _identity;
  Object? _buildToken;

  @override
  String? build() {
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
    _loadLastUsedModel(identity, token, completer);
    return null;
  }

  bool get isLoaded => _isLoaded;

  /// Wait for the initial load to complete
  Future<void> waitForLoad() async {
    if (_isLoaded) return;
    await _loadCompleter?.future;
  }

  Future<void> _loadLastUsedModel(
    LocalDataIdentity identity,
    Object token,
    Completer<void> completer,
  ) async {
    try {
      final prefs = await ref.read(
        localDataSharedPreferencesProvider(identity),
      );
      final loaded = prefs.getString(
        localDataPreferenceKey(identity, _lastUsedModelKey),
      );
      if (_identity == identity && identical(_buildToken, token)) {
        state = loaded;
      }
    } catch (e) {
      // SharedPreferences can throw on platform-channel failures or
      // permission issues. Surface it but never strand waitForLoad()
      // callers — the finally block below always completes this build's
      // Completer.
      AppLogger.instance.event(
        LogEvents.modelLastUsedLoadDegraded,
        fields: {'errorRuntimeType': LogValue.errorType(e)},
        error: e,
        localErrorDetail: true,
      );
    } finally {
      if (_identity == identity && identical(_buildToken, token)) {
        _isLoaded = true;
      }
      if (!completer.isCompleted) completer.complete();
    }
  }

  Future<void> setLastUsedModel(String modelKey) async {
    final identity = _identity;
    state = modelKey;
    final prefs = await ref.read(localDataSharedPreferencesProvider(identity));
    await prefs.setString(
      localDataPreferenceKey(identity, _lastUsedModelKey),
      modelKey,
    );
  }
}

final lastUsedModelProvider = NotifierProvider<LastUsedModelNotifier, String?>(
  LastUsedModelNotifier.new,
);

/// Provider for tracking recent model keys (last 5 used)
class RecentModelsNotifier extends Notifier<List<String>> {
  RecentModelsNotifier({
    String storageKey = 'recent_model_keys',
    this.kind = 'model',
  }) : _recentModelsKey = storageKey;
  final String _recentModelsKey;
  final String kind;
  static const _maxRecentModels = 5;
  bool _isLoaded = false;
  Completer<void>? _loadCompleter;
  late LocalDataIdentity _identity;
  Object? _buildToken;

  @override
  List<String> build() {
    final identity = ref.watch(localDataIdentityProvider);
    final token = Object();
    final loadCompleter = Completer<void>();
    _identity = identity;
    _buildToken = token;
    _isLoaded = false;
    _loadCompleter = loadCompleter;
    ref.onDispose(() {
      if (identical(_buildToken, token)) _buildToken = null;
    });
    _loadRecentModels(identity, token, loadCompleter);
    return [];
  }

  bool get isLoaded => _isLoaded;

  Future<void> waitForLoad() async {
    if (_isLoaded) return;
    await _loadCompleter?.future;
  }

  Future<void> _loadRecentModels(
    LocalDataIdentity identity,
    Object token,
    Completer<void> loadCompleter,
  ) async {
    final watch = Stopwatch()..start();
    AppLogger.instance.event(
      LogEvents.modelRecentLoadStarted,
      fields: {'kind': LogValue.token(kind)},
    );
    try {
      final prefs = await ref.read(
        localDataSharedPreferencesProvider(identity),
      );
      final recentKeys =
          prefs.getStringList(
            localDataPreferenceKey(identity, _recentModelsKey),
          ) ??
          [];
      if (_identity != identity || !identical(_buildToken, token)) return;
      state = recentKeys;
      _isLoaded = true;
      ref.invalidate(isRecentModelsResolvedProvider);
      AppLogger.instance.event(
        LogEvents.modelRecentLoadOk,
        fields: {
          'kind': LogValue.token(kind),
          'count': LogValue.count(recentKeys.length),
          'elapsedMs': LogValue.elapsed(watch.elapsed),
        },
      );
    } catch (error) {
      AppLogger.instance.event(
        LogEvents.modelRecentLoadDegraded,
        fields: {
          'errorRuntimeType': LogValue.errorType(error),
          'kind': LogValue.token(kind),
        },
        error: error,
      );
    } finally {
      if (!loadCompleter.isCompleted) loadCompleter.complete();
    }
  }

  Future<void> addRecentModel(String modelKey) async {
    final identity = _identity;
    final token = _buildToken!;
    await waitForLoad();
    if (_identity != identity || !identical(_buildToken, token) || !_isLoaded) {
      return;
    }
    // Remove if already exists (will be added to front)
    final updated = state.where((k) => k != modelKey).toList();
    // Add to front
    updated.insert(0, modelKey);
    // Keep only last N
    if (updated.length > _maxRecentModels) {
      updated.removeRange(_maxRecentModels, updated.length);
    }
    state = updated;
    final prefs = await ref.read(localDataSharedPreferencesProvider(identity));
    if (!await prefs.setStringList(
      localDataPreferenceKey(identity, _recentModelsKey),
      updated,
    )) {
      throw StateError('recent_preferences_write_rejected');
    }
  }
}

final recentModelsProvider =
    NotifierProvider<RecentModelsNotifier, List<String>>(
      RecentModelsNotifier.new,
    );

final isRecentModelsResolvedProvider = Provider<bool>((ref) {
  ref.watch(recentModelsProvider);
  return ref.read(recentModelsProvider.notifier).isLoaded;
});
