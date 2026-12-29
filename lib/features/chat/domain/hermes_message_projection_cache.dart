// SPDX-License-Identifier: MIT
import '../../../core/performance/ui_work_context.dart';
import 'hermes_cron_delivery.dart';
import 'hermes_message_buttons.dart';

/// Pure envelope data; no widgets, callbacks, or interaction owners are kept.
final class HermesMessageProjection {
  /// Extracts only stock transport envelopes; displayed text stays exact.
  HermesMessageProjection(String source) {
    cron = parseHermesCronDelivery(source);
    final withoutCron = cron?.body ?? source;
    // Exact fence syntax is case sensitive. Absence proves the parser cannot
    // extract actions, so ordinary reply targets need no full line scan.
    buttons =
        withoutCron.contains('```buttons') || withoutCron.contains('~~~buttons')
        ? parseHermesMessageButtons(withoutCron)
        : null;
    body = buttons?.body ?? withoutCron;
  }

  /// Scheduled-delivery metadata, when stock wrapped the message.
  late final HermesCronDelivery? cron;

  /// Trailing actions and their unmodified send values.
  late final HermesButtonsExtraction? buttons;

  /// Body after stock transport wrappers have been removed.
  late final String body;
}

/// Partition-owned, bounded LRU. Exact source fences edits even when a writer
/// keeps the message timestamp unchanged. Entries survive route disposal.
final class HermesMessageProjectionCache {
  /// Sets both entry and byte limits; oversize messages remain renderable.
  HermesMessageProjectionCache({
    this.maxEntries = 1024,
    this.maxBytes = 4 * 1024 * 1024,
  });

  /// Maximum number of retained message revisions.
  final int maxEntries;

  /// Conservative bound on retained source and parsed envelope data.
  final int maxBytes;
  final _entries =
      <int, ({String source, HermesMessageProjection value, int bytes})>{};
  int _bytes = 0;

  /// Actual misses, including entries too large to retain.
  int computations = 0;

  /// Number of retained message revisions.
  int get length => _entries.length;

  /// Conservative retained-memory charge.
  int get bytes => _bytes;

  /// Reuses only an exact content revision for this message ID.
  HermesMessageProjection get(int id, String source) {
    final old = _entries.remove(id);
    if (old != null) {
      _bytes -= old.bytes;
      if (old.source == source) {
        _entries[id] = old;
        _bytes += old.bytes;
        return old.value;
      }
    }
    computations++;
    final value = UiWorkContext.measure(
      UiWorkKind.transcriptProjection,
      () => HermesMessageProjection(source),
    );
    // Count retained source, extracted bodies and button metadata. A button
    // label/send/url can only come from the source; charge that source again.
    final bytes = 256 + 8 * source.length;
    if (maxEntries <= 0 || bytes > maxBytes) return value;
    while (_entries.isNotEmpty &&
        (_entries.length >= maxEntries || _bytes + bytes > maxBytes)) {
      _bytes -= _entries.remove(_entries.keys.first)!.bytes;
    }
    _entries[id] = (source: source, value: value, bytes: bytes);
    _bytes += bytes;
    return value;
  }

  /// Drops retained source when its owning partition is released.
  void clear() {
    _entries.clear();
    _bytes = 0;
  }
}
