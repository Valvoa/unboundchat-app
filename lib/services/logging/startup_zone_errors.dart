// SPDX-License-Identifier: MIT
import 'dart:async';

import 'app_logger.dart';
import 'log_events.dart';
import 'log_fields.dart';

/// Zone value key of the error source set by [runWithErrorSource].
final Object _errorSourceKey = Object();

/// Runs [body] like `runZonedGuarded`, and also gives [handler] the source
/// that [runWithErrorSource] set in the zone the error came from, or null.
///
/// A synchronous throw of [body] reaches [handler] and the result is null.
/// An error [handler] throws is not caught here: the SDK hands what an
/// uncaught-error handler throws to the parent zone, the same error with its
/// original stack, and so never back to [handler].
R? runZonedWithErrorSource<R>(
  R Function() body,
  void Function(Object error, StackTrace stack, String? source) handler,
) {
  final parentZone = Zone.current;
  final guarded = parentZone.fork(
    specification: ZoneSpecification(
      // The tag lives in the zone the error came from, not in Zone.current.
      handleUncaughtError: (self, parent, zone, error, stack) => parentZone.run(
        () => handler(error, stack, zone[_errorSourceKey] as String?),
      ),
    ),
  );
  R? result;
  guarded.runGuarded(() {
    result = body();
  });
  return result;
}

/// Runs [body] so that an error escaping unhandled from it, or from async
/// work it starts, reaches [runZonedWithErrorSource] labelled with [source],
/// a fixed token. It catches nothing and changes no error delivery.
R runWithErrorSource<R>(String source, R Function() body) =>
    runZoned(body, zoneValues: {_errorSourceKey: source});

/// The `source` field of a `ui.zone_error.failed` record for an error whose
/// [runWithErrorSource] token is [tag]: no field at all when [tag] is null.
Map<String, LogValue> sourceField(String? tag) => {
  if (tag != null)
    // The closed vocabulary of tags; a new tag is added here too.
    'source': LogValue.token(switch (tag) {
      'window_callback' ||
      'notification_signal' ||
      'connectivity_snapshot' => tag,
      _ => 'unlisted',
    }),
};

/// The zone error handler of a launch mode whose reporting
/// services exist only after its first startup steps.
///
/// Until [publish] supplies those services, the [handler] records each zone
/// error once as `ui.zone_error.failed` through [AppLogger], which buffers
/// entries before its storage starts. That record uses no throttle, analytics
/// or Sentry, and the handler never reads a service that does not exist yet.
/// After [publish], every zone error goes to the launch mode's own report.
final class StartupZoneErrors<T extends Object> {
  T? _services;

  /// Makes [services] available to the report for every later zone error.
  void publish(T services) => _services = services;

  /// Returns the zone handler; [report] runs only once services exist.
  ///
  /// [first], when given, sees every zone error before the services check,
  /// in both phases, and returns true when it has handled the error. It must
  /// not read a service that [publish] supplies.
  ///
  /// The source is the [runWithErrorSource] token of the failing callback. It
  /// is null for an untagged error and under a stock `runZonedGuarded`.
  void Function(Object error, StackTrace stack, [String? source]) handler(
    void Function(T services, Object error, StackTrace stack, String? source)
    report, {
    bool Function(Object error, StackTrace stack)? first,
  }) => (error, stack, [source]) {
    if (first != null && first(error, stack)) return;
    final services = _services;
    if (services == null) {
      AppLogger.instance.event(
        LogEvents.uiZoneErrorFailed,
        fields: {'stage': LogValue.token('startup'), ...sourceField(source)},
        error: error,
        stackTrace: stack,
        localErrorDetail: true,
      );
      return;
    }
    report(services, error, stack, source);
  };
}
