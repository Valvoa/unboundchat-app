// SPDX-License-Identifier: MIT
/// What the history import page shows. Built by the import controller from
/// `history_import_v1` list pages and the saved import checkpoints.
library;

/// Where one past conversation stands relative to this device.
enum HermesPastConversationStatus {
  /// Found on the server, not imported yet. Selectable.
  available,

  /// Already imported (or imported in this run). Not selectable.
  imported,

  /// Being imported right now.
  importing,

  /// Selected for the running import, waiting for its turn.
  queued,

  /// The last attempt failed. Selectable again.
  failed,
}

/// One stock Hermes session as listed by the connector. Content-free apart
/// from the title, which is shown to the owner only.
class HermesPastConversation {
  const HermesPastConversation({
    required this.session,
    required this.title,
    required this.platform,
    required this.startedAt,
    required this.messageCount,
    this.status = HermesPastConversationStatus.available,
  });

  /// Opaque session ID from the connector.
  final String session;

  /// Stock Hermes title, or null when the session never got one.
  final String? title;

  /// Stock platform token, for example `telegram` or `cli`.
  final String platform;

  final DateTime startedAt;

  /// Stock metadata count; the imported count can be lower.
  final int messageCount;

  final HermesPastConversationStatus status;

  bool get selectable =>
      status == HermesPastConversationStatus.available ||
      status == HermesPastConversationStatus.failed;
}

/// Loading state of the list itself, separate from any running import.
enum HermesHistoryListPhase { loading, ready, failed }

/// A running, paused or finished import of the selected conversations.
class HermesHistoryImportRun {
  const HermesHistoryImportRun({
    required this.done,
    required this.total,
    this.failed = 0,
    this.paused = false,
    this.cancelling = false,
  });

  final int done;
  final int total;
  final int failed;

  /// Interrupted (the app closed or the connection dropped); resumable.
  final bool paused;
  final bool cancelling;

  bool get finished => !paused && done + failed >= total;
}

class HermesHistoryImportViewState {
  const HermesHistoryImportViewState({
    required this.phase,
    this.conversations = const [],
    this.selected = const {},
    this.hasMore = false,
    this.loadingMore = false,
    this.run,
    this.listTimedOut = false,
  });

  final HermesHistoryListPhase phase;
  final List<HermesPastConversation> conversations;

  /// Session IDs the owner ticked.
  final Set<String> selected;
  final bool hasMore;
  final bool loadingMore;
  final HermesHistoryImportRun? run;
  final bool listTimedOut;

  bool get allImported =>
      phase == HermesHistoryListPhase.ready &&
      !loadingMore &&
      conversations.isNotEmpty &&
      conversations.every(
        (c) => c.status == HermesPastConversationStatus.imported,
      );

  List<MapEntry<String, int>> get platformCounts {
    final counts = <String, int>{};
    for (final row in conversations) {
      counts.update(row.platform, (n) => n + 1, ifAbsent: () => 1);
    }
    return counts.entries.toList()..sort((a, b) {
      final count = b.value.compareTo(a.value);
      return count == 0 ? a.key.compareTo(b.key) : count;
    });
  }

  bool get running => run != null && !run!.paused && !run!.finished;

  Iterable<HermesPastConversation> get selectable =>
      conversations.where((c) => c.selectable);
}
