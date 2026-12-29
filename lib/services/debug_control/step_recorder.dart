// SPDX-License-Identifier: MIT
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import 'log_ring_buffer.dart';
import 'session_logger.dart';
import 'widget_diff.dart';
import 'widget_inspector.dart';

/// Wraps every mutating RPC (tap/type/key/scroll/route + auth ops) so each
/// invocation produces a structured `steps.jsonl` entry with pre/post
/// screenshots, a filtered-tree diff, the slice of `app.log` lines emitted
/// during the step, the elapsed wall time, and any invariants the agent
/// recorded against the step.
///
/// This is the load-bearing v2 artifact — the per-step ledger turns the
/// flat session log into a navigable trace that pairs cause (tap on key X)
/// with effect (widget Y appeared, log line Z fired, invariant W passed).
class StepRecorder {
  StepRecorder({
    required this.widgetInspector,
    required this.sessionLogger,
    required this.ringBuffer,
  });

  final WidgetInspector widgetInspector;
  final SessionLogger sessionLogger;
  final LogRingBuffer ringBuffer;

  final Map<int, ({int start, int end})> _logBounds = {};

  int? logStart(int step) => _logBounds[step]?.start;
  int? logEnd(int step) => _logBounds[step]?.end;
  void clearLogBounds() => _logBounds.clear();

  /// Run [perform] inside the step envelope.
  ///
  /// On any thrown exception the step entry still gets written (with an
  /// `error` field) before the exception is re-raised so the caller sees
  /// the same outcome it would have without the wrapper.
  Future<dynamic> run({
    required String action,
    Map<String, dynamic>? target,
    required Future<dynamic> Function() perform,
  }) async {
    final stepNumber = sessionLogger.allocateStep();
    final scenario = sessionLogger.scenario;
    final startTs = DateTime.now().toUtc();
    final startMs = DateTime.now().millisecondsSinceEpoch;
    final preCursor = ringBuffer.cursor;

    final pad = stepNumber.toString().padLeft(4, '0');
    final preName = 'screenshots/step_${pad}_pre.png';
    final postName = 'screenshots/step_${pad}_post.png';

    Map<String, dynamic>? preSnap;
    Map<String, dynamic>? postSnap;
    Object? error;
    StackTrace? errStack;
    dynamic result;

    try {
      preSnap = await widgetInspector.snapshot(
        withTree: true,
        withScreenshot: true,
        screenshotName: preName,
      );
    } catch (e) {
      AppLogger.instance.event(
        LogEvents.toolsHarnessDegraded,
        fields: {
          'operation': LogValue.token('step_snapshot'),
          'phase': LogValue.token('before'),
        },
        error: e,
      );
    }

    try {
      result = await perform();
    } catch (e, st) {
      error = e;
      errStack = st;
    }

    try {
      postSnap = await widgetInspector.snapshot(
        withTree: true,
        withScreenshot: true,
        screenshotName: postName,
      );
    } catch (e) {
      AppLogger.instance.event(
        LogEvents.toolsHarnessDegraded,
        fields: {
          'operation': LogValue.token('step_snapshot'),
          'phase': LogValue.token('after'),
        },
        error: e,
      );
    }

    final preTree =
        (preSnap?['tree'] as List?)?.cast<Map<String, dynamic>>() ?? const [];
    final postTree =
        (postSnap?['tree'] as List?)?.cast<Map<String, dynamic>>() ?? const [];
    final treeDiff = WidgetDiff.compute(preTree, postTree);

    final postCursor = ringBuffer.cursor;
    _logBounds[stepNumber] = (start: preCursor, end: postCursor);
    final logSliceResult = ringBuffer.slice(
      fromSeq: preCursor,
      toSeq: postCursor,
      maxLines: 50,
    );

    final invariants = sessionLogger.drainPendingInvariants();

    final entry = <String, dynamic>{
      'stepNumber': stepNumber,
      'scenario': ?scenario,
      'ts': startTs.toIso8601String(),
      'action': action,
      'target': ?target,
      if (preSnap?['screenshot'] != null)
        'preScreenshot': preSnap!['screenshot'],
      if (postSnap?['screenshot'] != null)
        'postScreenshot': postSnap!['screenshot'],
      if (preSnap?['route'] != null) 'preRoute': preSnap!['route'],
      if (postSnap?['route'] != null) 'postRoute': postSnap!['route'],
      'treeDiff': treeDiff,
      'logSlice': logSliceResult.lines,
      if (logSliceResult.truncated) 'logSliceTruncated': true,
      if (invariants.isNotEmpty) 'invariants': invariants,
      'elapsedMs': DateTime.now().millisecondsSinceEpoch - startMs,
      if (error != null) 'error': error.toString(),
    };
    sessionLogger.writeStep(entry);

    if (error != null) {
      Error.throwWithStackTrace(error, errStack ?? StackTrace.current);
    }
    return result;
  }
}
