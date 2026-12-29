// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/async/bounded.dart';
import '../../../../core/local_data/local_data_identity.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../services/models/capability_error_classifier.dart';
import '../../domain/model_capability.dart';

/// Clock for learned-rejection expiry; overridden in tests.
final modelCapabilityClockProvider = Provider<DateTime Function()>(
  (ref) => DateTime.now,
);

/// Persists per-model capability corrections for the current local-data
/// partition: explicit user overrides from model settings, and inputs a
/// provider rejected.
///
/// Both stay on this device. A learned rejection expires after
/// [learnedRejectionTtl] so a provider that later adds the input is retried.
class ModelCapabilityOverridesNotifier
    extends Notifier<ModelCapabilityOverrides> {
  static const _userKey = 'model_capability_user_overrides_v1';
  static const _learnedKey = 'model_capability_learned_rejections_v1';
  static const learnedRejectionTtl = Duration(days: 30);
  static const _maxLearnedModels = 200;

  late LocalDataIdentity _identity;
  Object? _buildToken;
  Completer<void>? _loadCompleter;
  bool _isResolved = false;
  Future<void> _writes = Future.value();

  @override
  ModelCapabilityOverrides build() {
    final identity = ref.watch(localDataIdentityProvider);
    final token = Object();
    final loadCompleter = Completer<void>();
    _identity = identity;
    _buildToken = token;
    _loadCompleter = loadCompleter;
    _isResolved = false;
    final subscription = ref
        .watch(capabilityRejectionReporterProvider)
        .rejections
        .listen(_onRejection);
    ref.onDispose(() {
      unawaited(subscription.cancel());
      if (identical(_buildToken, token)) _buildToken = null;
    });
    _load(identity, token, loadCompleter);
    return ModelCapabilityOverrides.none;
  }

  bool get isResolved => _isResolved;
  Object? get ownerToken => _buildToken;

  bool _isCurrent(LocalDataIdentity identity, Object token) =>
      _identity == identity && identical(_buildToken, token);

  Future<void> waitForResolution() async {
    if (_isResolved) return;
    await _loadCompleter?.future;
  }

  Future<void> _load(
    LocalDataIdentity identity,
    Object token,
    Completer<void> loadCompleter,
  ) async {
    try {
      final prefs = await ref.read(
        localDataSharedPreferencesProvider(identity),
      );
      final userJson = prefs.getString(
        localDataPreferenceKey(identity, _userKey),
      );
      final learnedJson = prefs.getString(
        localDataPreferenceKey(identity, _learnedKey),
      );
      if (!_isCurrent(identity, token)) return;
      final loaded = ModelCapabilityOverrides(
        user: _decodeUser(userJson),
        learnedRejections: _prune(_decodeLearned(learnedJson)),
      );
      // Merge anything recorded while the load was in flight.
      state = ModelCapabilityOverrides(
        user: {...loaded.user, ...state.user},
        learnedRejections: {
          ...loaded.learnedRejections,
          ...state.learnedRejections,
        },
      );
      _isResolved = true;
    } catch (error) {
      AppLogger.instance.event(
        LogEvents.modelCapabilityOverridesLoadDegraded,
        fields: {'errorRuntimeType': LogValue.errorType(error)},
        error: error,
      );
    } finally {
      if (!loadCompleter.isCompleted) loadCompleter.complete();
    }
  }

  /// Replaces the user's overrides for [modelKey]; an empty map means Auto
  /// for every capability. With [merge], only supplied capabilities change;
  /// null removes an override after pending preferences and writes resolve.
  Future<void> setUserOverrides(
    String modelKey,
    Map<ModelCapability, bool?> overrides, {
    bool merge = false,
  }) {
    final identity = _identity;
    final token = _buildToken;
    final edits = Map<ModelCapability, bool?>.of(overrides);
    return _serialize(() async {
      await waitForResolution();
      if (token == null || !_isCurrent(identity, token) || !_isResolved) {
        throw StateError('capability_overrides_owner_unavailable');
      }
      final requested = <ModelCapability, bool>{
        if (merge) ...state.userFor(modelKey),
      };
      for (final entry in edits.entries) {
        if (entry.value == null) {
          requested.remove(entry.key);
        } else {
          requested[entry.key] = entry.value!;
        }
      }
      final user = {...state.user};
      if (requested.isEmpty) {
        user.remove(modelKey);
      } else {
        user[modelKey] = Map.unmodifiable(requested);
      }
      final updated = ModelCapabilityOverrides(
        user: user,
        learnedRejections: state.learnedRejections,
      );
      await _save(identity, updated, user: true);
      if (!_isCurrent(identity, token)) {
        throw StateError('capability_overrides_owner_retired');
      }
      state = updated;
      AppLogger.instance.event(
        LogEvents.modelCapabilityOverrideObserved,
        fields: {
          'modelId': LogValue.token(modelKey),
          'overrideCount': LogValue.count(requested.length),
        },
      );
    });
  }

  /// Records that a provider rejected [capability] for [modelKey].
  Future<void> learnRejection(CapabilityRejection rejection) {
    final identity = _identity;
    final token = _buildToken;
    return _serialize(() async {
      await waitForResolution();
      if (token == null || !_isCurrent(identity, token) || !_isResolved) {
        throw StateError('capability_overrides_owner_unavailable');
      }
      final now = ref.read(modelCapabilityClockProvider)();
      final updated = ModelCapabilityOverrides(
        user: state.user,
        learnedRejections: _prune({
          ...state.learnedRejections,
          rejection.modelKey: {
            ...?state.learnedRejections[rejection.modelKey],
            rejection.capability: now,
          },
        }),
      );
      await _save(identity, updated, user: false);
      if (!_isCurrent(identity, token)) {
        throw StateError('capability_overrides_owner_retired');
      }
      state = updated;
    });
  }

  Future<void> _serialize(Future<void> Function() action) {
    final previous = _writes;
    final settled = Completer<void>();
    _writes = settled.future;
    return () async {
      await previous;
      final watch = Stopwatch()..start();
      AppLogger.instance.event(LogEvents.modelCapabilityOverridesSaveStarted);
      try {
        await action();
        AppLogger.instance.event(
          LogEvents.modelCapabilityOverridesSaveOk,
          fields: {'elapsedMs': LogValue.elapsed(watch.elapsed)},
        );
      } catch (error) {
        AppLogger.instance.event(
          LogEvents.modelCapabilityOverridesSaveDegraded,
          fields: {
            'errorRuntimeType': LogValue.errorType(error),
            'errorCode': LogValue.errorCode(
              stableDiagnosticErrorCode(error, 'storage'),
            ),
            'elapsedMs': LogValue.elapsed(watch.elapsed),
          },
        );
        rethrow;
      } finally {
        settled.complete();
      }
    }();
  }

  void _onRejection(CapabilityRejection rejection) {
    runDetachedAction(
      event: LogEvents.modelCapabilityOverridesSaveDegraded,
      fields: {'phase': LogValue.token('learn_rejection')},
      action: () => learnRejection(rejection),
    );
  }

  Map<String, Map<ModelCapability, DateTime>> _prune(
    Map<String, Map<ModelCapability, DateTime>> learned,
  ) {
    final cutoff = ref
        .read(modelCapabilityClockProvider)()
        .subtract(learnedRejectionTtl);
    final kept = <String, Map<ModelCapability, DateTime>>{};
    for (final entry in learned.entries) {
      final live = {
        for (final rejection in entry.value.entries)
          if (rejection.value.isAfter(cutoff)) rejection.key: rejection.value,
      };
      if (live.isNotEmpty) kept[entry.key] = Map.unmodifiable(live);
    }
    if (kept.length <= _maxLearnedModels) return kept;
    DateTime newest(Map<ModelCapability, DateTime> times) =>
        times.values.reduce((a, b) => a.isAfter(b) ? a : b);
    final ordered = kept.entries.toList()
      ..sort((a, b) => newest(b.value).compareTo(newest(a.value)));
    return Map.fromEntries(ordered.take(_maxLearnedModels));
  }

  Future<void> _save(
    LocalDataIdentity identity,
    ModelCapabilityOverrides snapshot, {
    required bool user,
  }) async {
    // Each operation writes only its own store, avoiding a partial two-key
    // commit and preserving concurrent learned corrections and user edits.
    final encoded = user
        ? jsonEncode({
            for (final entry in snapshot.user.entries)
              entry.key: {
                for (final value in entry.value.entries)
                  value.key.key: value.value,
              },
          })
        : jsonEncode({
            for (final entry in snapshot.learnedRejections.entries)
              entry.key: {
                for (final value in entry.value.entries)
                  value.key.key: value.value.toUtc().toIso8601String(),
              },
          });
    final prefs = await ref.read(localDataSharedPreferencesProvider(identity));
    if (!await prefs.setString(
      localDataPreferenceKey(identity, user ? _userKey : _learnedKey),
      encoded,
    )) {
      throw StateError('capability_overrides_write_rejected');
    }
  }

  static Map<String, Map<ModelCapability, bool>> _decodeUser(String? json) {
    final result = <String, Map<ModelCapability, bool>>{};
    for (final entry in _decodeObject(json).entries) {
      final values = entry.value;
      if (values is! Map) continue;
      final decoded = <ModelCapability, bool>{
        for (final value in values.entries)
          if (ModelCapability.fromKey('${value.key}') case final capability?)
            if (value.value is bool) capability: value.value as bool,
      };
      if (decoded.isNotEmpty) result[entry.key] = Map.unmodifiable(decoded);
    }
    return result;
  }

  static Map<String, Map<ModelCapability, DateTime>> _decodeLearned(
    String? json,
  ) {
    final result = <String, Map<ModelCapability, DateTime>>{};
    for (final entry in _decodeObject(json).entries) {
      final values = entry.value;
      if (values is! Map) continue;
      final decoded = <ModelCapability, DateTime>{
        for (final value in values.entries)
          ?ModelCapability.fromKey('${value.key}'): ?DateTime.tryParse(
            '${value.value}',
          ),
      };
      if (decoded.isNotEmpty) result[entry.key] = decoded;
    }
    return result;
  }

  static Map<String, Object?> _decodeObject(String? json) {
    if (json == null) return const {};
    try {
      final decoded = jsonDecode(json);
      if (decoded is Map<String, Object?>) return decoded;
    } on FormatException catch (error) {
      AppLogger.instance.event(
        LogEvents.modelCapabilityOverridesLoadDegraded,
        fields: {'state': LogValue.token('malformed')},
        error: error,
      );
    }
    return const {};
  }
}

final modelCapabilityOverridesProvider =
    NotifierProvider<
      ModelCapabilityOverridesNotifier,
      ModelCapabilityOverrides
    >(ModelCapabilityOverridesNotifier.new);
