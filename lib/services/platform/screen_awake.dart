// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../../core/async/bounded.dart';
import '../../core/config/interaction_budgets.dart';
import '../e2e/add_code_diagnostics.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';

/// Route leases share the native flag; closing one cannot release another's.
/// Consent still depends on its time witness if the OS suspends the process.
final class ScreenAwake {
  final _owners = <Object>{};
  static const _channel = MethodChannel('com.marko.unboundchat/screen_awake');

  void setEnabled(
    Object owner, {
    required bool enabled,
    required String reason,
  }) {
    if (kIsWeb ||
        !{
          TargetPlatform.android,
          TargetPlatform.iOS,
        }.contains(defaultTargetPlatform)) {
      return;
    }
    final before = _owners.isNotEmpty;
    if (enabled) {
      _owners.add(owner);
    } else {
      _owners.remove(owner);
    }
    final after = _owners.isNotEmpty;
    if (before == after) return;
    // MethodChannel guarantees FIFO delivery. Send release immediately even
    // when an earlier native acknowledgement is delayed or lost.
    unawaited(_apply(after, reason));
  }

  Future<void> _apply(bool enabled, String reason) async {
    addCodeEvent(
      AddCodeOperation.screenAwake,
      'started',
      enabled: enabled,
      waitingFor: reason,
    );
    final applied = await boundedOr(
      _channel.invokeMethod<void>('setEnabled', enabled).then((_) => true),
      fallback: false,
      within: InteractionBudgets.storage,
      onFailure: LogEvents.apiAddCodeDegraded,
      fields: {
        'operation': LogValue.token('screen_awake'),
        'enabled': LogValue.flag(enabled),
        'reason': LogValue.token(reason),
      },
    );
    if (applied) {
      addCodeEvent(
        AddCodeOperation.screenAwake,
        'ok',
        enabled: enabled,
        waitingFor: reason,
      );
    }
  }
}
