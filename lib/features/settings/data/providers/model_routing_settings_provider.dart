// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/local_data/local_data_identity.dart';
import '../../../../core/local_data/local_data_partition_controller.dart';
import '../../domain/model_routing_settings.dart';

/// Account-owned, acknowledged preferences. Requests await hydration rather
/// than temporarily overriding a saved opt-out with cold-start defaults.
class ModelRoutingSettingsNotifier extends AsyncNotifier<ModelRoutingSettings> {
  static const storageKey = 'model_routing_settings_v1';
  Object? _owner;
  bool _saving = false;

  @override
  Future<ModelRoutingSettings> build() async {
    final identity = ref.watch(localDataIdentityProvider);
    final owner = Object();
    _owner = owner;
    _saving = false;
    ref.onDispose(() {
      if (identical(_owner, owner)) _owner = null;
    });
    final prefs = await ref.watch(localDataPreferencesProvider(identity));
    if (!identical(_owner, owner)) throw StateError('Routing owner changed');
    final saved = prefs.getString(storageKey);
    return saved == null
        ? const ModelRoutingSettings()
        : ModelRoutingSettings.fromJson(
            jsonDecode(saved) as Map<String, dynamic>,
          );
  }

  /// Saves one complete choice and verifies persistence before exposing it.
  Future<void> setSettings(ModelRoutingSettings settings) async {
    if (_saving || !state.hasValue) return;
    final owner = _owner;
    final identity = ref.read(localDataIdentityProvider);
    final admission = ref.read(localDataWorkAdmissionBarrierProvider);
    final generation = admission.graphGeneration;
    final settled = Completer<void>();
    void Function()? removeHook;
    _saving = true;
    state = const AsyncLoading();
    try {
      final lease = admission.acquire(identity);
      try {
        removeHook = admission.addCloseHook(() => settled.future);
      } finally {
        lease.release();
      }
      final prefs = await ref.read(localDataPreferencesProvider(identity));
      admission.requireGeneration(identity, generation);
      if (!identical(_owner, owner)) throw StateError('Routing owner changed');
      final encoded = jsonEncode(settings.toJson());
      if (!await prefs.setString(storageKey, encoded)) {
        throw StateError('Routing preference save failed');
      }
      await prefs.reload();
      if (prefs.getString(storageKey) != encoded) {
        throw StateError('Routing preference readback failed');
      }
      admission.requireGeneration(identity, generation);
      if (!identical(_owner, owner)) throw StateError('Routing owner changed');
      state = AsyncData(settings);
    } catch (error, stack) {
      if (identical(_owner, owner)) state = AsyncError(error, stack);
      rethrow;
    } finally {
      if (identical(_owner, owner)) _saving = false;
      settled.complete();
      removeHook?.call();
    }
  }
}

final modelRoutingSettingsProvider =
    AsyncNotifierProvider<ModelRoutingSettingsNotifier, ModelRoutingSettings>(
      ModelRoutingSettingsNotifier.new,
      retry: (_, _) => null,
    );
