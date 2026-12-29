// SPDX-License-Identifier: MIT
import 'dart:async';

/// Per-subscription retry authority. A runtime owner admits each paid attempt;
/// provider clients keep their normal retry policy for other callers.
abstract final class ModelRetryScope {
  static final Object _ownerKey = Object();
  static final Object _progressKey = Object();
  static final Object _reasoningKey = Object();

  /// Whether the caller owns all retry admission and waiting.
  static bool get callerOwnsRetries => Zone.current[_ownerKey] == true;

  /// Runs provider subscription in a call-local scope, safe for shared clients.
  static T run<T>(
    T Function() action, {
    required void Function() toolDelta,
    void Function(int)? reasoningTokens,
  }) => runZoned(
    action,
    zoneValues: {
      _ownerKey: true,
      _progressKey: toolDelta,
      _reasoningKey: reasoningTokens,
    },
  );

  /// Retains valid reasoning usage even when the shared chunk lacks that field.
  static void captureReasoningTokens(Object? value) {
    if (value is! num || !value.isFinite || value < 0) return;
    final callback = Zone.current[_reasoningKey] as void Function(int)?;
    callback?.call(value.toInt());
  }

  /// Reports argument/name deltas without exposing or replaying partial tools.
  static void toolDelta() {
    final callback = Zone.current[_progressKey] as void Function()?;
    callback?.call();
  }
}
