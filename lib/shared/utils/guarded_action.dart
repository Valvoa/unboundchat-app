// SPDX-License-Identifier: MIT
import 'package:flutter/widgets.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../core/async/bounded.dart';
import '../../core/config/interaction_budgets.dart';
import '../../services/logging/app_logger.dart';
import '../../services/logging/log_event.dart';
import '../../services/logging/log_events.dart';
import '../../services/logging/log_fields.dart';
import '../widgets/app_feedback.dart';

/// Run a user-initiated async action with a bounded deadline, a guaranteed
/// terminal state, visible failure feedback, and exactly one structured log.
///
/// Enforces the busy-state and mounted-context invariants:
///  * [setBusy] is called with `true` before the first await and with `false`
///    in a `finally` while [context] remains mounted. No live widget is left
///    displaying a spinner after an early return, throw, or timeout.
///  * The action is bounded by [within]; a timeout is a failure, not a hang.
///  * Every non-success terminal state emits exactly one structured log line.
///  * Every non-success terminal state shows feedback unless [silent] is set,
///    and `silent: true` still logs.
///
/// [bounded] is the sole emitter for failure and timeout, so this helper's
/// catch block handles feedback only and must never log again — that split is
/// what guarantees exactly one line per outcome.
///
/// Abandonment is the one case this helper logs itself, as
/// [LogEvents.uiActionAbandoned] at INFO. A widget leaving the tree mid-flight
/// is not a failure: the action may have succeeded, and reporting it as one
/// would write an ERROR every time a user navigates away during a load.
///
/// Returns `null` when the action failed, timed out, or the context unmounted.
Future<T?> runGuardedAction<T>(
  BuildContext context, {
  required LogEvent event,
  required Future<T> Function() action,
  Duration within = InteractionBudgets.provider,
  void Function(bool busy)? setBusy,
  String Function(AppLocalizations l10n)? failureMessage,
  FeedbackLevel failureLevel = FeedbackLevel.error,
  Map<String, LogValue> fields = const {},
  String Function(AppLocalizations l10n)? retryLabel,
  Future<void> Function()? onRetry,
  bool silent = false,
  bool localOnly = false,
}) async {
  if (!context.mounted) return null;
  setBusy?.call(true);

  try {
    final result = await bounded<T>(
      Future<T>.sync(action),
      within: within,
      onTimeout: event,
      localOnly: localOnly,
      fields: fields,
    );

    // The widget left the tree while the action was in flight. The result is
    // no longer deliverable, but nothing failed — log it as an observation and
    // return null without showing feedback on a dead context.
    if (!context.mounted) {
      AppLogger.instance.event(
        LogEvents.uiActionAbandoned,
        localOnly: localOnly,
        fields: fields,
      );
      return null;
    }
    return result;
    // `bounded` already logged this with the caller's event, so this block
    // deliberately does not log — that is what keeps it to one line per
    // outcome. The binder is named rather than `_` because a wildcard would
    // count against the silent-catch ratchet even though this is handled.
  } catch (error) {
    if (!context.mounted) return null;

    final messageBuilder = failureMessage;
    if (!silent && messageBuilder != null) {
      final l10n = AppLocalizations.of(context)!;
      AppFeedback.show(
        context,
        message: messageBuilder(l10n),
        level: failureLevel,
        actionLabel: retryLabel?.call(l10n),
        onAction: onRetry,
      );
    }
    return null;
  } finally {
    if (context.mounted) {
      setBusy?.call(false);
    }
  }
}

/// Reports a rejected UI action at the shared diagnostics boundary.
/// Feature kernels can surface failures without owning a logger dependency.
void reportActionFailure({
  required LogEvent event,
  required String errorCode,
  required Object error,
  required StackTrace stackTrace,
  Map<String, LogValue> fields = const {},
}) {
  AppLogger.instance.event(
    event,
    fields: {...fields, 'errorCode': LogValue.errorCode(errorCode)},
    error: error,
    stackTrace: stackTrace,
  );
}
