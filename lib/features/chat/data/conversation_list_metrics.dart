// SPDX-License-Identifier: MIT
import '../../../core/performance/ui_work_context.dart';
import '../../../services/logging/app_logger.dart';
import '../../../services/logging/log_events.dart';
import '../../../services/logging/log_fields.dart';

/// Keeps projection diagnostics outside the transport-independent Hermes kernel.
final class HermesPreviewMetrics {
  HermesPreviewMetrics() {
    AppLogger.instance.event(
      LogEvents.chatHermesPreviewStarted,
      fields: {'source': LogValue.token('hermes_preview')},
    );
  }

  final _timer = Stopwatch()..start();

  /// Counts excluded progress without exposing any message text.
  void finish({required int rows, required int skipped}) {
    AppLogger.instance.event(
      LogEvents.chatHermesPreviewOk,
      fields: {
        'source': LogValue.token('hermes_preview'),
        'rows': LogValue.count(rows),
        'skipped': LogValue.count(skipped),
        'elapsedMs': LogValue.elapsed(_timer.elapsed),
      },
    );
  }
}

/// Bounded samples, owned by one database projection. Slow streams report at most once
/// per second; quiet ones still leave a receipt every sixty snapshots.
final class ConversationListMetrics {
  final _sinceReport = Stopwatch()..start();
  final _totals = <int>[];
  int _emissions = 0;

  int _unchanged = 0;

  void unchanged({
    required Duration query,
    required int rows,
    required String trigger,
    required int changedTables,
    required int tableKindsMask,
  }) {
    _unchanged++;
    AppLogger.instance.event(
      LogEvents.chatListProjectionObserved,
      fields: {
        'triggerKind': LogValue.token(trigger),
        'changedTableCount': LogValue.count(changedTables),
        'tableKindsMask': LogValue.count(tableKindsMask),
        'unchangedCount': LogValue.count(_unchanged),
        'rows': LogValue.count(rows),
        'queryUs': LogValue.number(query.inMicroseconds),
        'reprojected': LogValue.flag(false),
      },
    );
  }

  void record({
    required Duration query,
    required Duration preview,
    required Duration mapping,
    required int rows,
    required int computed,
    Duration worker = Duration.zero,
    String trigger = 'data_change',
    int changedTables = 0,
    int tableKindsMask = 0,
  }) {
    _emissions++;
    final total = query + mapping;
    UiWorkContext.recordQueryWait(UiWorkKind.listQuery, query, rowCount: rows);
    UiWorkContext.recordElapsed(
      UiWorkKind.listProjection,
      mapping,
      rowCount: rows,
    );
    _totals.add(total.inMicroseconds);
    if (_totals.length > 60) _totals.removeAt(0);
    if (_emissions != 1 &&
        _emissions % 60 != 0 &&
        !(total.inMilliseconds > 16 &&
            _sinceReport.elapsed >= const Duration(seconds: 1))) {
      return;
    }
    _sinceReport.reset();
    final ordered = [..._totals]..sort();
    AppLogger.instance.event(
      LogEvents.chatListProjectionOk,
      fields: {
        'emissions': LogValue.count(_emissions),
        'rows': LogValue.count(rows),
        'computed': LogValue.count(computed),
        'queryUs': LogValue.number(query.inMicroseconds),
        'previewUs': LogValue.number(preview.inMicroseconds),
        'mappingUs': LogValue.number(mapping.inMicroseconds),
        'p50Us': LogValue.number(ordered[(ordered.length * .50).ceil() - 1]),
        'p95Us': LogValue.number(ordered[(ordered.length * .95).ceil() - 1]),
        'workerUs': LogValue.number(worker.inMicroseconds),
        'triggerKind': LogValue.token(trigger),
        'changedTableCount': LogValue.count(changedTables),
        'tableKindsMask': LogValue.count(tableKindsMask),
      },
    );
  }
}
