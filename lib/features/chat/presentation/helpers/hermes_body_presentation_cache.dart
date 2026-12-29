// SPDX-License-Identifier: MIT
import 'package:flutter/foundation.dart' show listEquals;

import '../../../../core/performance/ui_work_context.dart';
import '../../../hermes/hermes_rich_message.dart';
import '../widgets/hermes_rich_message_content.dart';
import '../../domain/hermes_tool_activity.dart';

/// Pure body classification survives snapshots and opens. Context is part of
/// the revision: editing an earlier prompt or terminal step changes this row.
final class HermesBodyPresentationCache {
  final _entries = <int, _Entry>{};
  int _bytes = 0;
  final _terminalEndings = <int, ({String body, bool? ending, int bytes})>{};
  int _terminalBytes = 0;
  static const _maxEntries = 512;
  static const _maxBytes = 2 * 1024 * 1024;

  /// Actual parses of neighbouring tool activity, including negative results.
  int terminalComputations = 0;

  /// Counts actual classifications, independently of snapshot count.
  int computations = 0;

  /// Includes neighbouring prompt/terminal context in the content revision.
  HermesBodyPresentation get(
    HermesConversationMessage message, {
    required String body,
    required List<String> labels,
    required bool continuesTerminal,
  }) {
    final id = message.message.id;
    final old = _entries.remove(id);
    if (old != null) {
      _bytes -= old.bytes;
      if (old.body == body &&
          old.role == message.message.role &&
          old.prompt == (message.prompt != null) &&
          old.continuesTerminal == continuesTerminal &&
          listEquals(old.labels, labels)) {
        _entries[id] = old;
        _bytes += old.bytes;
        return old.value;
      }
    }
    computations++;
    final value = UiWorkContext.measure(
      UiWorkKind.transcriptProjection,
      () => hermesBodyPresentation(
        message,
        contentOverride: body,
        nearbyPromptOptionLabels: labels,
        continuesTerminal: continuesTerminal,
      ),
    );
    final entry = _Entry(
      body,
      message.message.role,
      message.prompt != null,
      continuesTerminal,
      List.unmodifiable(labels),
      value,
    );
    if (entry.bytes > _maxBytes) return value;
    while (_entries.isNotEmpty &&
        (_entries.length >= 1024 || _bytes + entry.bytes > _maxBytes)) {
      _bytes -= _entries.remove(_entries.keys.first)!.bytes;
    }
    _entries[id] = entry;
    _bytes += entry.bytes;
    return value;
  }

  /// Null means ordinary prose, false means activity ending outside a
  /// terminal fence. Both must stay cached: the bounded lookback scans past
  /// prose and stops at the first actual activity message.
  bool? terminalEnding(int id, String body) {
    final old = _terminalEndings.remove(id);
    if (old != null) {
      _terminalBytes -= old.bytes;
      if (old.body == body) {
        _terminalEndings[id] = old;
        _terminalBytes += old.bytes;
        return old.ending;
      }
    }
    terminalComputations++;
    final ending = UiWorkContext.measure(
      UiWorkKind.transcriptProjection,
      () => parseHermesToolActivity(body)?.endsInTerminalFence,
    );
    final bytes = 128 + 2 * body.length;
    if (bytes > _maxBytes) return ending;
    while (_terminalEndings.isNotEmpty &&
        (_terminalEndings.length >= _maxEntries ||
            _terminalBytes + bytes > _maxBytes)) {
      _terminalBytes -= _terminalEndings
          .remove(_terminalEndings.keys.first)!
          .bytes;
    }
    _terminalEndings[id] = (body: body, ending: ending, bytes: bytes);
    _terminalBytes += bytes;
    return ending;
  }

  /// Drops retained source when its owning partition is released.
  void clear() {
    _entries.clear();
    _bytes = 0;
    _terminalEndings.clear();
    _terminalBytes = 0;
  }
}

final class _Entry {
  const _Entry(
    this.body,
    this.role,
    this.prompt,
    this.continuesTerminal,
    this.labels,
    this.value,
  );
  final String body;
  final Object role;
  final bool prompt;
  final bool continuesTerminal;
  final List<String> labels;
  final HermesBodyPresentation value;
  // Tool steps and prose slices are derived from body; charge room for both.
  int get bytes =>
      256 + 8 * body.length + labels.fold(0, (n, s) => n + 2 * s.length);
}
