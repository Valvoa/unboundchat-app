// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/config/agent_test_config.dart';

/// Bounded in-memory tail of `app.log` lines for `app.readLogSlice`.
///
/// AppLogger forwards each formatted (and redacted) line into this buffer
/// in addition to writing it to disk. The agent can then pull the slice
/// of lines emitted between any two `stepNumber` markers without paying
/// the cost of re-reading the on-disk log file.
///
/// The buffer is monotonic — every line gets a sequence number that only
/// increases, even after the bounded ring evicts old entries. Slice
/// requests by `fromSeq`/`toSeq` therefore stay correct even when the
/// underlying storage has wrapped.
class LogRingBuffer {
  LogRingBuffer();

  final List<_LogEntry> _entries = <_LogEntry>[];
  int _nextSeq = 0;
  final int _capacity = AgentTestConfig.logRingBufferLines;

  /// Last assigned sequence number (== count of lines ever appended).
  /// Used as a cursor: capture before a step, then read all entries with
  /// `seq > cursor` to get just the lines emitted during the step.
  int get cursor => _nextSeq;

  /// Append a redacted formatted line. Called from `AppLogger._write`
  /// when the agent-test session sink is installed.
  void append(String line) {
    final seq = ++_nextSeq;
    _entries.add(_LogEntry(seq, line));
    if (_entries.length > _capacity) {
      // Drop oldest entries in chunks to keep amortized cost low when the
      // buffer churns (a settings-deep scenario can produce >10k lines).
      final overflow = _entries.length - _capacity;
      _entries.removeRange(0, overflow);
    }
  }

  /// Read all buffered lines whose seq lies in `(fromSeq, toSeq]`.
  ///
  /// Either bound is optional. If `fromSeq` is null, slice starts at the
  /// oldest still-buffered entry. If `toSeq` is null, slice ends at the
  /// most recent entry. Returns at most `maxLines` lines (default 200);
  /// `truncated` indicates the slice was capped.
  ({List<String> lines, bool truncated}) slice({
    int? fromSeq,
    int? toSeq,
    int maxLines = 200,
  }) {
    final from = fromSeq ?? -1;
    final to = toSeq ?? _nextSeq;
    final out = <String>[];
    var truncated = false;
    for (final e in _entries) {
      if (e.seq <= from) continue;
      if (e.seq > to) break;
      if (out.length >= maxLines) {
        truncated = true;
        break;
      }
      out.add(e.line);
    }
    return (lines: out, truncated: truncated);
  }

  /// Drop all buffered entries. Used on session boundaries.
  void clear() {
    _entries.clear();
    _nextSeq = 0;
  }
}

class _LogEntry {
  _LogEntry(this.seq, this.line);
  final int seq;
  final String line;
}

/// Provider for [LogRingBuffer]. Agent-test boot path constructs the
/// buffer eagerly (before the ProviderContainer exists) and overrides
/// this provider with the live instance via `overrideWithValue`. Other
/// debug-control services either receive the buffer via ctor or read
/// `ref.read(logRingBufferProvider)`.
final logRingBufferProvider = Provider<LogRingBuffer>((ref) {
  return LogRingBuffer();
});
