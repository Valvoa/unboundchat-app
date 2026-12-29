// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

import '../../services/logging/app_logger.dart';
import '../../services/logging/log_event.dart';
import '../../services/logging/log_events.dart';
import '../../services/logging/log_fields.dart';
import '../../core/utils/log_ref.dart';

/// Observes an existing technical [detail] while rendering [child] unchanged.
///
/// [detail] must already be privacy-safe diagnostic text, never user content.
///
/// Logging directly from `build()` emits a line on every frame for as long as
/// the detail remains on screen. This wrapper logs on mount, then only when the
/// failure identity genuinely changes. Remounts never repeat the same receipt.
class LoggedDetail extends StatefulWidget {
  const LoggedDetail({
    super.key,
    required this.detail,
    required this.event,
    required this.child,
    this.sourceFailureRef,
    this.reason,
    this.sourceEvent = 'sync.status.degraded',
  });

  final String detail;
  final LogEvent event;
  final Widget child;

  /// Stable identity from the source failure, preserved across widget mounts.
  final String? sourceFailureRef;

  /// Source-declared reason for observing this existing status.
  final String? reason;

  /// Source event kind, independent of the surface displaying the status.
  final String sourceEvent;

  @override
  State<LoggedDetail> createState() => _LoggedDetailState();
}

class _LoggedDetailState extends State<LoggedDetail> {
  static final _observedFailures = <String>{};
  @override
  void initState() {
    super.initState();
    _log();
  }

  @override
  void didUpdateWidget(LoggedDetail oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.detail != oldWidget.detail ||
        widget.event != oldWidget.event ||
        widget.sourceFailureRef != oldWidget.sourceFailureRef ||
        widget.reason != oldWidget.reason ||
        widget.sourceEvent != oldWidget.sourceEvent) {
      _log();
    }
  }

  void _log() {
    final receipt = switch (widget.event) {
      LogEvents.syncIndicatorStatusReportedFailed =>
        LogEvents.syncIndicatorStatusReportedObserved,
      LogEvents.syncHeaderOfflineStatusReportedFailed =>
        LogEvents.syncHeaderOfflineStatusReportedObserved,
      LogEvents.syncHeaderStatusReportedFailed =>
        LogEvents.syncHeaderStatusReportedObserved,
      LogEvents.syncSidebarStatusReportedFailed =>
        LogEvents.syncSidebarStatusReportedObserved,
      LogEvents.syncFooterStatusReportedFailed =>
        LogEvents.syncFooterStatusReportedObserved,
      _
          when widget.event.outcome == LogOutcome.observed ||
              widget.event.outcome == LogOutcome.degraded =>
        widget.event,
      _ => LogEvents.syncStatusObserved,
    };
    final ref =
        widget.sourceFailureRef ??
        logRefDigest(widget.detail, salt: 'unboundchat-sync-detail:');
    if (!_observedFailures.add('${receipt.id}:$ref')) return;
    AppLogger.instance.event(
      receipt,
      fields: {
        'reason': LogValue.token(widget.reason ?? 'existing_sync_error'),
        'sourceFailureRef': LogValue.token(ref),
        'sourceEvent': LogValue.token(
          widget.sourceFailureRef == null ? 'unknown' : widget.sourceEvent,
        ),
        if (receipt != widget.event)
          'surface': LogValue.token(widget.event.operation),
      },
    );
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
