import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_fields.dart';
import 'dart:async';

import 'package:uuid/uuid.dart';

import '../../../core/async/bounded.dart';
import '../../../features/agent/domain/agent_browser_tab.dart';
import '../../logging/log_events.dart';
import 'agent_browser_session_service.dart'
    show BrowserDownloadCandidate, BrowserLiveTabOwner;

// Tab ownership idea: assets/agent_skills/NOTICE.md, Copyright (c) 2024
// Gregor Zunic. Ref/permit fencing and exact cleanup are UnboundChat boundaries.

/// An observed target, valid only for its tab, page, frame and focus epoch.
class BrowserTabReference {
  BrowserTabReference._(this.tabId, this.pageId, this.frameId, this.ref);
  final String tabId;
  final String pageId;
  final String frameId;
  final String ref;
}

/// A single-use approval bound to an observed target and exact action payload.
class BrowserTabPermit {
  BrowserTabPermit._(this.reference, this.operation, this.digest);
  final BrowserTabReference reference;
  final String operation;
  final String digest;
}

/// Identifies the exact pending native dialog, including background dialogs.
class BrowserTabDialog {
  BrowserTabDialog._(this.tabId, this.pageId, this.id, this.type, this.message);
  final String tabId;
  final String pageId;
  final String id;
  final String type;
  final String message;
  bool _answering = false;
  bool _unknown = false;

  /// Native failure or timeout forbids replay until a new dialog arrives.
  bool get unknown => _unknown;
}

/// A native answer was delivered, even if it caused a page change.
class BrowserTabDialogAnswer {
  const BrowserTabDialogAnswer({required this.pageNavigated});
  final bool pageNavigated;
}

/// Staging belongs to the source tab until its exact download is acknowledged.
class BrowserTabDownload {
  BrowserTabDownload._(this.tabId, this.candidate);
  final String tabId;
  final BrowserDownloadCandidate candidate;
}

/// Stop could not retire these exact tabs; a timeout is still unknown.
class BrowserTabCleanupException implements Exception {
  BrowserTabCleanupException(Map<String, Object> failures)
    : failures = Map.unmodifiable(failures);
  final Map<String, Object> failures;
}

/// Owns native pages for exactly one browser run/session. It performs no I/O.
class BrowserTabController<T extends Object> implements BrowserLiveTabOwner {
  BrowserTabController({
    required this.runId,
    required this.sessionId,
    required Future<void> Function(T) closePage,
    this.maxTabs = 8,
    this.closeWithin = const Duration(seconds: 5),
  }) : _closePage = closePage {
    if (maxTabs < 1 || maxTabs > 32) throw ArgumentError.value(maxTabs);
    if (closeWithin <= Duration.zero) throw ArgumentError.value(closeWithin);
  }

  @override
  final int runId;
  @override
  final String sessionId;
  final int maxTabs;
  final Duration closeWithin;
  final Future<void> Function(T) _closePage;
  final _tabs = <String, _Tab<T>>{};
  String? _activeId;
  int _nextOrder = 0;
  bool _stopped = false;

  /// Native handle of the currently selected live page.
  T? get activePage => _tabs[_activeId]?.page;
  String? get activeId => _activeId;

  /// Includes a retiring page, so setup failures can join its exact cleanup.
  bool ownsTab(String id) => _tabs.containsKey(id);

  /// Live selection uses this owner, never just a matching run number.
  @override
  bool ownsLivePage(Object page) =>
      !_stopped &&
      _tabs.values.any((tab) => !tab.retiring && identical(tab.page, page));

  /// Includes retiring handles until their actual close settles successfully.
  Map<String, T> get cleanupDebt => Map.unmodifiable({
    for (final entry in _tabs.entries)
      if (entry.value.retiring) entry.key: entry.value.page,
  });

  /// Checks capacity before an engine allocates a native view.
  void requireCapacity() {
    if (_stopped) throw const BrowserTabException(BrowserTabFault.retired);
    if (_tabs.length >= maxTabs) {
      throw const BrowserTabException(BrowserTabFault.limit);
    }
  }

  /// Adopts an already guarded page. Engines must serialize page creation.
  AgentBrowserTab admit(T page, {String? openerId, bool activate = true}) {
    requireCapacity();
    if (openerId != null) _require(openerId);
    if (_tabs.values.any((tab) => identical(tab.page, page))) {
      throw const BrowserTabException(BrowserTabFault.wrongOwner);
    }
    final id = const Uuid().v4();
    _tabs[id] = _Tab(page, openerId, _nextOrder++);
    if (activate || _activeId == null) switchTo(id);
    return _record(id);
  }

  List<AgentBrowserTab> list() => List.unmodifiable(
    _tabs.entries
        .where((entry) => !entry.value.retiring)
        .map((entry) => _record(entry.key)),
  );

  T pageFor(String id) => _require(id).page;

  /// Both sides need a fresh observation after any focus change.
  AgentBrowserTab switchTo(String id) {
    final next = _require(id);
    if (_activeId != id) {
      _tabs[_activeId]?.revokeActions();
      next.revokeActions();
      _activeId = id;
    }
    return _record(id);
  }

  /// Navigation replaces document authority, but never answers a dialog.
  void observePage(String id, String pageId, {Uri? url}) {
    final tab = _require(id);
    if (tab.pageId != pageId) tab.revokeActions();
    tab.pageId = pageId;
    tab.url = url;
  }

  BrowserTabReference bindReference(
    String id, {
    required String frameId,
    required String ref,
  }) {
    final tab = _require(id);
    if (_activeId != id) {
      throw const BrowserTabException(BrowserTabFault.inactiveTab);
    }
    if (tab.pageId == null) {
      throw const BrowserTabException(BrowserTabFault.staleReference);
    }
    final key = (frameId, ref);
    final existing = tab.references[key];
    if (existing != null) {
      tab.references.remove(key);
      tab.references[key] = existing;
      return existing;
    }
    if (tab.references.length >= 3000) {
      tab.references.remove(tab.references.keys.first);
    }
    final ticket = BrowserTabReference._(id, tab.pageId!, frameId, ref);
    tab.references[key] = ticket;
    return ticket;
  }

  /// Optional page/frame arguments prevent borrowing a ref across frame calls.
  void requireReference(
    String id,
    BrowserTabReference reference, {
    String? pageId,
    String? frameId,
  }) {
    final tab = _require(id);
    if (reference.tabId != id ||
        (frameId != null && reference.frameId != frameId)) {
      throw const BrowserTabException(BrowserTabFault.wrongOwner);
    }
    if (_activeId != id ||
        !identical(
          tab.references[(reference.frameId, reference.ref)],
          reference,
        ) ||
        reference.pageId != tab.pageId ||
        (pageId != null && pageId != reference.pageId)) {
      throw const BrowserTabException(BrowserTabFault.staleReference);
    }
  }

  BrowserTabPermit mintPermit(
    BrowserTabReference reference, {
    required String operation,
    required String digest,
  }) {
    requireReference(reference.tabId, reference);
    final tab = _require(reference.tabId);
    if (tab.permits.length >= 32) {
      tab.permits.remove(tab.permits.first);
    }
    final permit = BrowserTabPermit._(reference, operation, digest);
    tab.permits.add(permit);
    return permit;
  }

  /// The caller must still verify expiry, file bytes and native effect policy.
  void consumePermit(
    String id,
    BrowserTabPermit permit, {
    required String operation,
    required String digest,
  }) {
    requireReference(id, permit.reference);
    final tab = _require(id);
    if (permit.operation != operation ||
        permit.digest != digest ||
        !tab.permits.remove(permit)) {
      throw const BrowserTabException(BrowserTabFault.permitMismatch);
    }
  }

  BrowserTabDialog holdDialog(
    String id, {
    required String pageId,
    required String type,
    String message = '',
    required Future<void> Function(bool accept, String? promptText) answer,
  }) {
    final tab = _require(id);
    if (pageId != tab.pageId) {
      throw const BrowserTabException(BrowserTabFault.staleDialog);
    }
    // Native pages can have only one modal at once. A new callback proves the
    // old native dialog has ended; its ID can no longer authorize an answer.
    final dialog = BrowserTabDialog._(
      id,
      pageId,
      const Uuid().v4(),
      type,
      message.length > 500 ? message.substring(0, 500) : message,
    );
    tab.dialog = dialog;
    tab.answer = answer;
    return dialog;
  }

  BrowserTabDialog? pendingDialog(String id) => _require(id).dialog;

  /// An explicit answer may target a background tab. Never retries an answer.
  Future<BrowserTabDialogAnswer> answerDialog(
    String id,
    BrowserTabDialog dialog, {
    required bool accept,
    String? promptText,
  }) async {
    final tab = _require(id);
    if (dialog.tabId != id) {
      throw const BrowserTabException(BrowserTabFault.wrongOwner);
    }
    if (!identical(tab.dialog, dialog) ||
        dialog.pageId != tab.pageId ||
        dialog._answering ||
        dialog._unknown) {
      throw const BrowserTabException(BrowserTabFault.staleDialog);
    }
    dialog._answering = true;
    final answer = tab.answer!;
    final operation = Future<void>.sync(() => answer(accept, promptText)).then((
      _,
    ) {
      final result = BrowserTabDialogAnswer(
        pageNavigated: tab.pageId != dialog.pageId,
      );
      // Late settlement must never clear a newer native modal.
      if (identical(tab.dialog, dialog)) {
        tab.dialog = null;
        tab.answer = null;
      }
      _require(id);
      return result;
    });
    try {
      return await bounded(
        operation,
        within: closeWithin,
        onTimeout: LogEvents.agentBrowserDialogAnswerTimedOut,
      );
    } on Object {
      dialog._unknown = true;
      rethrow;
    }
  }

  /// Owners call this after native auto-dismiss or another external close.
  /// A stale notification cannot clear a replacement dialog.
  bool dialogClosedExternally(String id, BrowserTabDialog dialog) {
    final tab = _require(id);
    if (dialog.tabId != id) {
      throw const BrowserTabException(BrowserTabFault.wrongOwner);
    }
    if (!identical(tab.dialog, dialog)) return false;
    tab.dialog = null;
    tab.answer = null;
    return true;
  }

  /// Bounded in-memory diagnostic content; never sent to application logs.
  void addConsole(String id, String message) {
    final buffer = _require(id).console;
    if (buffer.length == 100) buffer.removeAt(0);
    buffer.add(message.length > 1000 ? message.substring(0, 1000) : message);
  }

  List<String> console(String id) => List.unmodifiable(_require(id).console);

  BrowserTabDownload addDownload(
    String id,
    BrowserDownloadCandidate candidate,
  ) {
    final buffer = _require(id).downloads;
    if (buffer.length >= 32) {
      throw const BrowserTabException(BrowserTabFault.bufferLimit);
    }
    final ticket = BrowserTabDownload._(id, candidate);
    buffer[ticket] = false;
    return ticket;
  }

  List<BrowserTabDownload> takeDownloads(String id) {
    final buffer = _require(id).downloads;
    final result = List<BrowserTabDownload>.unmodifiable(
      buffer.entries.where((entry) => !entry.value).map((entry) => entry.key),
    );
    for (final ticket in result) {
      buffer[ticket] = true;
    }
    return result;
  }

  /// Must run before the backend deletes or imports any staged file.
  void requireDownload(String id, BrowserTabDownload ticket) {
    if (ticket.tabId != id || !_require(id).downloads.containsKey(ticket)) {
      throw const BrowserTabException(BrowserTabFault.wrongOwner);
    }
  }

  void acknowledgeDownload(String id, BrowserTabDownload ticket) {
    requireDownload(id, ticket);
    _require(id).downloads.remove(ticket);
  }

  /// Retires authority immediately; timeout retains the exact native close.
  Future<void> close(String id) async {
    final tab = _tabs[id];
    if (tab == null) {
      throw const BrowserTabException(BrowserTabFault.unknownTab);
    }
    _retire(id, tab);
    final operation = tab.closeTask ??=
        Future<void>.sync(() => _closePage(tab.page))
            .then<void>((_) => _tabs.remove(id))
            .whenComplete(() => tab.closeTask = null);
    await bounded(
      operation,
      within: closeWithin,
      onTimeout: LogEvents.agentBrowserSessionCleanupDegraded,
    );
  }

  /// Stop fences every tab before waiting; failures never skip sibling cleanup.
  Future<void> closeAll() async {
    _stopped = true;
    final ids = _tabs.keys.toList();
    for (final id in ids) {
      _retire(id, _tabs[id]!);
    }
    final failures = <String, Object>{};
    await Future.wait(
      ids.map(
        (id) => close(id).then<void>(
          (_) {},
          onError: (Object error) {
            AppLogger.instance.event(
              error is TimeoutException
                  ? LogEvents.agentBrowserObservationTimedOut
                  : LogEvents.agentBrowserObservationDegraded,
              fields: asyncFailureFields(
                error,
                source: 'browser_tab_controller',
                operation: 'close_all',
                category: 'agent',
              ),
            );

            failures[id] = error;
          },
        ),
      ),
    );
    if (failures.isNotEmpty) throw BrowserTabCleanupException(failures);
  }

  void _retire(String id, _Tab<T> tab) {
    tab.retiring = true;
    tab.revokeActions();
    if (_activeId != id) return;
    _activeId = null;
    final opener = _tabs[tab.openerId];
    final next = opener != null && !opener.retiring
        ? tab.openerId
        : _tabs.entries
              .where((entry) => !entry.value.retiring)
              .firstOrNull
              ?.key;
    if (next != null && !_stopped) switchTo(next);
  }

  _Tab<T> _require(String id) {
    final tab = _tabs[id];
    if (tab == null) {
      throw const BrowserTabException(BrowserTabFault.unknownTab);
    }
    if (tab.retiring || _stopped) {
      throw const BrowserTabException(BrowserTabFault.retired);
    }
    return tab;
  }

  AgentBrowserTab _record(String id) {
    final tab = _tabs[id]!;
    return AgentBrowserTab(
      id: id,
      sessionId: sessionId,
      runId: runId,
      createdOrder: tab.order,
      openerId: tab.openerId,
      active: id == _activeId,
      url: tab.url,
    );
  }
}

class _Tab<T> {
  _Tab(this.page, this.openerId, this.order);
  final T page;
  final String? openerId;
  final int order;
  Uri? url;
  String? pageId;
  bool retiring = false;
  Future<void>? closeTask;
  final references = <(String, String), BrowserTabReference>{};
  final permits = <BrowserTabPermit>{};
  final console = <String>[];
  final downloads = <BrowserTabDownload, bool>{};
  BrowserTabDialog? dialog;
  Future<void> Function(bool, String?)? answer;

  void revokeActions() {
    references.clear();
    permits.clear();
  }
}
