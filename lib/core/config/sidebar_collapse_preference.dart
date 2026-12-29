// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../services/logging/app_logger.dart';
import '../../services/logging/log_events.dart';
import '../../services/logging/log_fields.dart';

const _key = 'sidebar_manual_collapse_v1';

/// Provides the device-local preference store to the wide workspace.
final sidebarPreferencesLoaderProvider =
    Provider<Future<SharedPreferences> Function()>(
      (_) => SharedPreferences.getInstance,
    );

/// Explicit wide-sidebar choice, or null to follow the current layout default.
final sidebarManualCollapseProvider =
    NotifierProvider<SidebarManualCollapseNotifier, bool?>(
      SidebarManualCollapseNotifier.new,
    );

/// Keeps the manual choice and transient Agent Settings reveal separate.
class SidebarManualCollapseNotifier extends Notifier<bool?> {
  bool _manuallyChanged = false;
  bool _revealRequested = false;
  Future<void> _writes = Future.value();

  @override
  bool? build() {
    final load = ref.read(sidebarPreferencesLoaderProvider);
    unawaited(_restore(load));
    return null;
  }

  Future<void> _restore(Future<SharedPreferences> Function() load) async {
    try {
      final prefs = await load();
      if (!ref.mounted || _manuallyChanged || state != null) return;
      final saved = prefs.getBool(_key);
      state = saved == true && _revealRequested ? false : saved;
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.settingsPersistFailed,
        fields: {'phase': LogValue.token('sidebar_preferences_load')},
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  /// Applies a manual action immediately, then writes choices in tap order.
  Future<void> setManual(bool collapsed) {
    _manuallyChanged = true;
    state = collapsed;
    final load = ref.read(sidebarPreferencesLoaderProvider);
    return _writes = _writes.then((_) => _save(load, collapsed));
  }

  Future<void> _save(
    Future<SharedPreferences> Function() load,
    bool collapsed,
  ) async {
    try {
      final prefs = await load();
      if (await prefs.setBool(_key, collapsed)) return;
    } on Object catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.settingsPersistFailed,
        fields: {'phase': LogValue.token('sidebar_preferences_write')},
        error: error,
        stackTrace: stackTrace,
      );
      return;
    }
    AppLogger.instance.event(
      LogEvents.settingsPersistFailed,
      fields: {'phase': LogValue.token('sidebar_preferences_write')},
    );
  }

  /// Reveals the sidebar for a pending navigation handoff without saving it.
  void reveal({required bool autoCollapsed}) {
    _revealRequested = true;
    if (state ?? autoCollapsed) state = false;
  }
}
