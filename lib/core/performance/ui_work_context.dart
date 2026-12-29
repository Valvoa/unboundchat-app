// SPDX-License-Identifier: MIT
import 'dart:collection';
import 'dart:developer' as developer;

import '../../services/logging/log_fields.dart';

/// Only source-declared names can enter a frame receipt. No content or IDs.
enum UiWorkKind {
  listProjection,
  transcriptQuery,
  transcriptProjection,
  syncApply,
  attachmentCycle,
  hermesLiveEvent,
  listQuery,
  homeListProjection,
  homeResumeProjection,
  transcriptRowMapping,
  transcriptConstruction,
  transcriptRowConstruction,
}

/// Bounded recent work on this isolate, using the engine's monotonic clock.
/// Timings describe elapsed work spans, not sampled CPU attribution.
abstract final class UiWorkContext {
  static const capacity = 128;
  static const _retentionUs = 5000000;
  static const _leadUs = 16000;
  static final _work = Queue<_Work>();
  static final _routes = Queue<({int at, String kind})>();
  static String _route = 'unknown';
  static int _droppedSpanCount = 0;

  static void route(String kind) {
    // Callers pass route categories, never a path or a chat title.
    const allowed = {
      'unknown',
      'empty',
      'home',
      'chat',
      'new_chat',
      'search',
      'popup',
      'other_page',
      'other_route',
    };
    _route = allowed.contains(kind) ? kind : 'unknown';
    _routes.add((at: developer.Timeline.now, kind: _route));
    if (_routes.length > capacity) _routes.removeFirst();
  }

  /// Measures only a synchronous callback on this isolate.
  static T measure<T>(
    UiWorkKind kind,
    T Function() action, {
    int rowCount = 0,
  }) {
    final start = developer.Timeline.now;
    try {
      return action();
    } finally {
      record(
        kind,
        start: start,
        end: developer.Timeline.now,
        rowCount: rowCount,
      );
    }
  }

  /// Awaited latency is retained without charging it as synchronous work.
  static Future<T> measureAsync<T>(
    UiWorkKind kind,
    Future<T> Function() action,
  ) async {
    final start = developer.Timeline.now;
    var rows = 0;
    try {
      final value = await action();
      if (value is List) rows = value.length;
      return value;
    } finally {
      record(
        kind,
        start: start,
        end: developer.Timeline.now,
        rowCount: rows,
        asynchronous: true,
      );
    }
  }

  /// End-to-end query latency is retained separately from isolate work.
  static void recordQueryWait(
    UiWorkKind kind,
    Duration elapsed, {
    int rowCount = 0,
  }) {
    final end = developer.Timeline.now;
    record(
      kind,
      start: end - elapsed.inMicroseconds,
      end: end,
      rowCount: rowCount,
      asynchronous: true,
    );
  }

  /// Records an already measured local operation without another clock owner.
  static void recordElapsed(
    UiWorkKind kind,
    Duration elapsed, {
    int rowCount = 0,
  }) {
    final end = developer.Timeline.now;
    record(
      kind,
      start: end - elapsed.inMicroseconds,
      end: end,
      rowCount: rowCount,
    );
  }

  /// Accepts engine-clock microseconds, also allowing deterministic frame tests.
  static void record(
    UiWorkKind kind, {
    required int start,
    required int end,
    int rowCount = 0,
    bool asynchronous = false,
  }) {
    if (end < start) return;
    while (_work.isNotEmpty && _work.first.end < end - _retentionUs) {
      _work.removeFirst();
      _droppedSpanCount++;
    }
    if (_work.length == capacity) {
      _work.removeFirst();
      _droppedSpanCount++;
    }
    _work.add(_Work(kind, start, end, rowCount, asynchronous));
  }

  /// Read by the frame-timings consumer, whose callback may arrive much later.
  static Map<String, LogValue> fields({required int start, required int end}) {
    final totals = <UiWorkKind, int>{};
    var count = 0;
    var queryWait = 0;
    var asyncWait = 0;
    final rows = <UiWorkKind, int>{};
    for (final work in _work) {
      if (work.end < start - _leadUs || work.start > end) continue;
      if (work.asynchronous) {
        asyncWait += work.end - work.start;
        if (work.kind == UiWorkKind.transcriptQuery ||
            work.kind == UiWorkKind.listQuery ||
            work.kind == UiWorkKind.listProjection) {
          queryWait += work.end - work.start;
        }
        continue;
      }
      rows.update(work.kind, (n) => n + work.rows, ifAbsent: () => work.rows);
      totals.update(
        work.kind,
        (n) => n + work.end - work.start,
        ifAbsent: () => work.end - work.start,
      );
      count++;
    }
    final ordered = totals.entries.toList()
      ..sort((a, b) {
        final byTime = b.value.compareTo(a.value);
        return byTime != 0 ? byTime : a.key.index.compareTo(b.key.index);
      });
    var routeKind = 'unknown';
    for (final route in _routes) {
      if (route.at > end) break;
      routeKind = route.kind;
    }
    String name(int i) =>
        i < ordered.length ? enumToken(ordered[i].key.name) : 'none';
    Duration elapsed(int i) =>
        Duration(microseconds: i < ordered.length ? ordered[i].value : 0);
    return {
      'topRouteKind': LogValue.token(routeKind),
      'frameStartUs': LogValue.count(start),
      'frameEndUs': LogValue.count(end),
      'droppedSpanCount': LogValue.count(_droppedSpanCount),
      'queryWaitMs': LogValue.elapsed(Duration(microseconds: queryWait)),
      'asyncWaitMs': LogValue.elapsed(Duration(microseconds: asyncWait)),
      'uiWorkCount': LogValue.count(count),
      'uiWorkKinds': LogValue.count(ordered.length),
      'uiWork1': LogValue.token(name(0)),
      'uiWork1Ms': LogValue.elapsed(elapsed(0)),
      'uiWork1Rows': LogValue.count(
        ordered.isNotEmpty ? rows[ordered[0].key] ?? 0 : 0,
      ),
      'uiWork2': LogValue.token(name(1)),
      'uiWork2Ms': LogValue.elapsed(elapsed(1)),
      'uiWork2Rows': LogValue.count(
        1 < ordered.length ? rows[ordered[1].key] ?? 0 : 0,
      ),
      'uiWork3': LogValue.token(name(2)),
      'uiWork3Ms': LogValue.elapsed(elapsed(2)),
      'uiWork3Rows': LogValue.count(
        2 < ordered.length ? rows[ordered[2].key] ?? 0 : 0,
      ),
      'uiWork4': LogValue.token(name(3)),
      'uiWork4Ms': LogValue.elapsed(elapsed(3)),
      'uiWork4Rows': LogValue.count(
        3 < ordered.length ? rows[ordered[3].key] ?? 0 : 0,
      ),
    };
  }

  /// Clears process-only evidence between isolated tests.
  static void reset() {
    _work.clear();
    _routes.clear();
    _route = 'unknown';
    _droppedSpanCount = 0;
  }
}

final class _Work {
  const _Work(this.kind, this.start, this.end, this.rows, this.asynchronous);
  final UiWorkKind kind;
  final int start;
  final int end;
  final int rows;
  final bool asynchronous;
}
