// SPDX-License-Identifier: MIT
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../../core/async/bounded.dart';
import '../../core/config/interaction_budgets.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';

/// Android view selection. This device preference never syncs with an account.
enum AndroidRenderMode { texture, surface }

/// Native owns the preference because Flutter preferences load after attachment.
class RenderModeChannel {
  RenderModeChannel({
    MethodChannel channel = const MethodChannel(
      'com.marko.unboundchat/render_mode',
    ),
  }) : _channel = channel;

  final MethodChannel _channel;
  Future<void>? _observation;

  Future<AndroidRenderMode> read() => bounded(
    _read('getMode'),
    within: InteractionBudgets.storage,
    onTimeout: LogEvents.settingsRenderModeDegraded,
  );

  Future<void> write(AndroidRenderMode mode) => bounded(
    _channel.invokeMethod<void>('setMode', mode.name),
    within: InteractionBudgets.storage,
    onTimeout: LogEvents.settingsRenderModeDegraded,
  );

  Future<AndroidRenderMode> _read(String method) async {
    final value = await _channel.invokeMethod<String>(method);
    return switch (value) {
      'texture' => AndroidRenderMode.texture,
      'surface' => AndroidRenderMode.surface,
      _ => throw StateError('Invalid native render mode'),
    };
  }

  /// The active view can differ from the saved next-start choice, including
  /// when Android restores a fragment. Observe the view, never the preference.
  Future<void> observeActiveMode(AppLogger logger) {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) {
      return Future.value();
    }
    return _observation ??= _observeActiveMode(logger);
  }

  Future<void> _observeActiveMode(AppLogger logger) async {
    final mode = await boundedOr<AndroidRenderMode?>(
      _read('getActiveMode'),
      fallback: null,
      within: InteractionBudgets.storage,
      onFailure: LogEvents.performanceRenderModeDegraded,
    );
    if (mode == null) return;
    logger.event(
      LogEvents.performanceRenderModeObserved,
      fields: {'renderMode': LogValue.token(mode.name)},
    );
  }
}
