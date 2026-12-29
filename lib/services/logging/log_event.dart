// SPDX-License-Identifier: MIT
import 'app_logger.dart';
import 'log_fields.dart';

enum LogSubsystem {
  // The automatic-add diagnostic subsystem is also its serialized identifier.
  // ignore: constant_identifier_names
  add_auto,
  chat,
  sync,
  backup,
  auth,
  storage,
  api,
  agent,
  subscription,
  settings,
  recovery,
  ui,
  tools,
  model,
  performance,
  analytics,

  /// The local log file pipeline itself.
  logging,
}

enum LogOutcome {
  started,
  progress,
  ok,
  degraded,
  failed,
  timedOut,
  cancelled,
  blocked,
  observed,
  firstToken,

  /// A developer-verbosity observation, not an operation outcome.
  ///
  /// Maps to debug level and is never emitted remotely, even when the event
  /// opts in through [LogEvent.remote].
  trace,
}

/// A source-declared structured diagnostic event.
///
/// The level derives from [outcome], never from the call site: `trace` is
/// debug; `started`, `progress`, `ok`, and `observed` are info; `degraded`,
/// `blocked`, `cancelled`, and `timedOut` are warning; and `failed` is error.
/// Encoding degradedness as data makes the requirement to log every degraded
/// state mechanically checkable.
///
/// [subsystem] and [category] are deliberately separate. The subsystem names
/// the event, while the category drives the existing per-category log-level
/// settings. [category] must be represented in AppLogger's support-category
/// allowlist so its uppercase bracket survives support-log projection.
final class LogEvent {
  const LogEvent(
    this.subsystem,
    this.operation,
    this.outcome, {
    required this.category,
    this.remote = false,
    this.localOnly = false,
  }) : assert(!(remote && localOnly));

  final LogSubsystem subsystem;

  /// A const literal matching `^[a-z][a-z0-9_]{0,63}$`.
  final String operation;

  final LogOutcome outcome;
  final LogCategory category;

  /// Whether this named event may cross the remote telemetry boundary below
  /// warning level.
  ///
  /// Trace events remain local regardless of this flag.
  final bool remote;

  /// Transport diagnostics must not re-enter telemetry, including breadcrumbs.
  final bool localOnly;

  String get id => '${subsystem.name}.$operation.${enumToken(outcome.name)}';

  LogLevel get level => switch (outcome) {
    LogOutcome.started ||
    LogOutcome.progress ||
    LogOutcome.ok ||
    LogOutcome.observed ||
    LogOutcome.firstToken => LogLevel.info,
    LogOutcome.degraded ||
    LogOutcome.blocked ||
    LogOutcome.cancelled ||
    LogOutcome.timedOut => LogLevel.warning,
    LogOutcome.failed => LogLevel.error,
    LogOutcome.trace => LogLevel.debug,
  };
}
