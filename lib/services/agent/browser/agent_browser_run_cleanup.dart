part of 'agent_browser_session_service.dart';

// Terminal run knowledge grants close authority, never page or user-input authority.
extension _AgentBrowserRunCleanup on AgentBrowserSessionService {
  Future<void> _refreshOwnerTerminal(
    String sessionId,
    _BrowserSessionOwner owner,
  ) async {
    final probe = runIsTerminal;
    if (owner.terminalConfirmed || probe == null) return;
    final terminal = await boundedOr<bool>(
      Future<bool>.sync(() => probe(owner.runId)),
      fallback: false,
      within: cleanupTimeout,
      onFailure: LogEvents.agentBrowserSessionCleanupTimedOut,
      fields: {
        'runRef': LogValue.ref(LogRef.rowId(owner.runId)),
        'stage': LogValue.token('owner_probe'),
      },
    );
    if (terminal && identical(_sessionOwners[sessionId], owner)) {
      owner.terminal = true;
      owner.terminalConfirmed = true;
    }
  }

  Future<void> _closeEndedTakeoverBounded(String sessionId) async {
    final owner = _sessionOwners[sessionId];
    if (owner == null) return;
    await _refreshOwnerTerminal(sessionId, owner);
    if (!owner.terminal || !identical(_sessionOwners[sessionId], owner)) return;
    await _closeFailedOpen(sessionId, owner.runId, stage: 'handback');
  }

  Future<void> _reclaimRunSessions(int runId) async {
    await Future.wait(
      _sessionOwners.entries.toList().map(
        (entry) => _refreshOwnerTerminal(entry.key, entry.value),
      ),
    );
    final reclaimIds = {
      ..._sessionOwners.entries
          .where((entry) => _shouldReclaimSession(entry.key, entry.value))
          .map((entry) => entry.key),
      ..._closeOwners.keys,
    };
    if (reclaimIds.isEmpty) return;
    await boundedOr<void>(
      Future.wait(reclaimIds.map(closeSession)).then((_) {}),
      fallback: null,
      within: cleanupTimeout,
      onFailure: LogEvents.agentBrowserSessionCleanupTimedOut,
      fields: {
        'runRef': LogValue.ref(LogRef.rowId(runId)),
        'stage': LogValue.token('reclaim'),
      },
    );
  }

  bool _shouldReclaimSession(String sessionId, _BrowserSessionOwner owner) {
    // A takeover stays usable after its run ends; only idle bounds reclaim it.
    if (!_takeoverWaiters.containsKey(sessionId)) return owner.terminal;
    final attached = _liveControllers[sessionId]?.hasListener ?? false;
    // An hour leaves room for reading and sign-in without retaining a forgotten
    // native session forever. Preview frames do not refresh this input clock.
    // A paused run is protected unless its attached takeover is abandoned.
    if (!owner.terminal && !attached) return false;
    final idleLimit = attached
        ? const Duration(minutes: 60)
        : const Duration(minutes: 10);
    var idleSince = _takeoverActivityAt[sessionId] ?? _now();
    final detachedAt = _takeoverDetachedAt[sessionId];
    if (!attached && detachedAt != null && detachedAt.isAfter(idleSince)) {
      idleSince = detachedAt;
    }
    return _now().difference(idleSince) >= idleLimit;
  }

  Future<void> _closeFailedOpen(
    String sessionId,
    int runId, {
    String stage = 'failed_open',
  }) async {
    await boundedOr<void>(
      closeSession(sessionId),
      fallback: null,
      within: cleanupTimeout,
      onFailure: LogEvents.agentBrowserSessionCleanupTimedOut,
      fields: {
        'runRef': LogValue.ref(LogRef.rowId(runId)),
        'sessionRef': LogValue.ref(LogRef.opaque(sessionId)),
        'stage': LogValue.token(stage),
      },
    );
  }

  Future<void> _closeRunSessionsBounded(
    int runId, {
    bool preserveTakeover = true,
  }) async {
    final ids = {
      ..._sessionOwners.entries
          .where((entry) => entry.value.runId == runId)
          .map((entry) => entry.key),
      ..._closeOwners.entries
          .where((entry) => entry.value.runId == runId)
          .map((entry) => entry.key),
    };
    final closes = <Future<void>>[];
    for (final id in ids) {
      final owner = _sessionOwners[id];
      if (owner != null && !owner.terminal) {
        owner.terminal = true;
        // Ending a run is not human input and must not extend a watched lease.
        if (_takeoverWaiters.containsKey(id) &&
            _liveControllers[id]?.hasListener != true) {
          _takeoverDetachedAt[id] = _now();
        }
      }
      // The user may still be signing in or reading; handback or the idle
      // bounds close it.
      if (preserveTakeover && _takeoverWaiters.containsKey(id)) continue;
      closes.add(closeSession(id));
    }
    if (closes.isEmpty) return;
    await boundedOr<void>(
      Future.wait(closes).then((_) {}),
      fallback: null,
      within: cleanupTimeout,
      onFailure: LogEvents.agentBrowserSessionCleanupTimedOut,
      fields: {
        'runRef': LogValue.ref(LogRef.rowId(runId)),
        'stage': LogValue.token('turn_end'),
      },
    );
  }
}

class _BrowserSessionOwner {
  _BrowserSessionOwner(this.runId);
  final int runId;
  bool retired = false;
  bool opened = false;
  bool terminal = false;
  bool terminalConfirmed = false;
  // Engine queues drain on read. Keep their candidates and publication receipts
  // with this exact owner until acknowledgement and collection both succeed.
  final downloadCandidates = <BrowserDownloadCandidate>[];
  final downloadReceipts = <AgentBrowserDownloadedFile>[];
  AgentBrowserDownloadedFile? publishedDownload;
}

void _observeBrowserDisposal(Future<void> cleanup) {
  unawaited(
    cleanup.then<void>(
      (_) {},
      onError: (Object error) {
        AppLogger.instance.event(
          LogEvents.agentBrowserSessionCleanupDegraded,
          fields: {
            'failureType': LogValue.errorType(error),
            'phase': LogValue.token('provider_dispose'),
          },
        );
      },
    ),
  );
}

/// Reads the production run row without treating a deleted row as a DB error.
/// Probe failures propagate to the bounded caller, which keeps the owner alive.
Future<bool> browserRunIsTerminal(AgentRunRepository runs, int runId) async {
  final run = await runs.watchRun(runId).first;
  return run == null ||
      {
        AgentRunStatus.completed,
        AgentRunStatus.failed,
        AgentRunStatus.cancelled,
      }.contains(run.status);
}

/// Profile erasure can construct the service before startup allows DB readers.
/// Resolve the repository only when cleanup actually needs a terminal verdict.
Future<bool> Function(int) _browserRunTerminalProbe(Ref ref) =>
    (runId) =>
        browserRunIsTerminal(ref.read(agentRunRepositoryProvider), runId);
