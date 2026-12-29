part of 'agent_browser_session_service.dart';

/// The partition controller serializes calls under closed work admission.
/// Keep this owner outside the account-scoped service graph so a retired
/// cutover's successor can join erasure without reusing a disposed service.
/// The shared close future is the token for one closed admission generation.
final agentBrowserIdentityDepartureErasureProvider =
    Provider<
      Future<void> Function(LocalDataIdentity, Object, LocalDataIdentity)
    >((ref) {
      ({LocalDataIdentity identity, Object generation})? erased;
      return (identity, generation, target) async {
        final departure = (identity: identity, generation: generation);
        if (erased == departure) return;
        await ref
            .read(agentBrowserProfileGateProvider)
            .depart(
              trigger: identity.kind == LocalDataIdentityKind.guest
                  ? BrowserEraseTrigger.signIn
                  : target.kind == LocalDataIdentityKind.guest
                  ? BrowserEraseTrigger.signOut
                  : BrowserEraseTrigger.switchAccount,
            );
        // A pending erase belongs to the browser latch, not authentication.
        erased = departure;
      };
    });

// Profile erasure and download import use the same run-scoped session owner.
mixin _AgentBrowserProfileManager {
  BrowserSessionEngine get _engine;
  AgentBrowserProfileGate? get profileGate;

  late final _profileAccess = _GatedBrowserProfile(
    engine: _engine,
    gate: profileGate ?? AgentBrowserProfileGate(erase: forgetAgentBrowserData),
    visitedSites: _visitedSites,
  );
  BrowserDownloadSaver? get _saveDownload;
  BrowserVisitedSiteStore? get _visitedSites;
  Map<String, BrowserSession> get _sessions;
  List<BrowserSession> sessionsForRun(int runId);
  Future<void> closeSession(String sessionId);
  Map<String, _BrowserSessionOwner> get _sessionOwners;
  Future<T> _guarded<T>({
    required String sessionId,
    required Duration? timeout,
    required bool Function()? isCancelled,
    Future<void>? cancellationSignal,
    Future<void> Function()? abort,
    required Future<T> Function() body,
  });

  final _downloadPublications =
      <String, Set<Future<AgentBrowserDownloadedFile>>>{};
  final _downloadImports = <String, Future<List<AgentBrowserDownloadedFile>>>{};

  Future<void> _settleDownloadPublications(String sessionId) async {
    while (_downloadPublications[sessionId]?.isNotEmpty ?? false) {
      await Future.wait(_downloadPublications[sessionId]!.toList());
    }
  }

  /// Imports completed browser downloads and returns new workspace files.
  Future<List<AgentBrowserDownloadedFile>> collectDownloadedFiles(
    int runId, {
    bool Function()? isCancelled,
    Future<void>? cancellationSignal,
  }) async {
    if (isCancelled?.call() ?? false) {
      throw const BrowserSessionException.cancelled();
    }
    final saver = _saveDownload;
    final engine = _engine;
    if (saver == null || engine is! BrowserDownloadSessionEngine) {
      return const [];
    }
    final downloads = engine as BrowserDownloadSessionEngine;
    final saved = <AgentBrowserDownloadedFile>[];
    final collectedOwners = <_BrowserSessionOwner>[];
    for (final session in sessionsForRun(runId)) {
      final owner = _sessionOwners[session.id];
      void requireOwner() {
        if ((isCancelled?.call() ?? false) ||
            owner == null ||
            owner.retired ||
            !identical(_sessionOwners[session.id], owner)) {
          throw const BrowserSessionException.cancelled();
        }
      }

      final files = await _guarded(
        sessionId: session.id,
        timeout: null,
        isCancelled: isCancelled,
        cancellationSignal: cancellationSignal,
        abort: () => closeSession(session.id),
        body: () => _downloadImports.putIfAbsent(session.id, () {
          late Future<List<AgentBrowserDownloadedFile>> owned;
          owned =
              (() async {
                requireOwner();
                final downloadOwner = owner!;
                final candidates = downloadOwner.downloadCandidates;
                if (candidates.isEmpty &&
                    downloadOwner.downloadReceipts.isEmpty) {
                  final drained = await downloads.takeDownloads(session.id);
                  requireOwner();
                  candidates.addAll(drained);
                }
                while (candidates.isNotEmpty) {
                  requireOwner();
                  final candidate = candidates.first;
                  if (candidate.bytes < 0 ||
                      candidate.bytes > 50 * 1024 * 1024) {
                    await downloads.acknowledgeDownload(
                      session.id,
                      candidate.path,
                    );
                    candidates.removeAt(0);
                    throw const BrowserSessionException(
                      status: BrowserNavigationStatus.blocked,
                      errorType: 'browser_download_too_large',
                    );
                  }
                  final safeName = candidate.name
                      .replaceAll(RegExp(r'[^A-Za-z0-9._ -]'), '_')
                      .replaceAll(RegExp(r'^[_ .-]+'), '');
                  final name = safeName.isEmpty
                      ? 'download'
                      : safeName.substring(0, safeName.length.clamp(0, 120));
                  final mimeType =
                      candidate.mimeType ??
                      lookupMimeType(name) ??
                      'application/octet-stream';
                  if (downloadOwner.publishedDownload == null) {
                    // The exact saver future owns source bytes through file/SQL settlement.
                    final publication = Future<AgentBrowserDownloadedFile>.sync(
                      () => saver(
                        runId,
                        candidate.path,
                        name,
                        candidate.bytes,
                        mimeType,
                      ),
                    );
                    final pending = _downloadPublications.putIfAbsent(
                      session.id,
                      () => {},
                    );
                    pending.add(publication);
                    try {
                      downloadOwner.publishedDownload = await publication;
                    } finally {
                      pending.remove(publication);
                      if (pending.isEmpty) {
                        _downloadPublications.remove(session.id);
                      }
                    }
                  }
                  requireOwner();
                  await downloads.acknowledgeDownload(
                    session.id,
                    candidate.path,
                  );
                  requireOwner();
                  candidates.removeAt(0);
                  downloadOwner.downloadReceipts.add(
                    downloadOwner.publishedDownload!,
                  );
                  downloadOwner.publishedDownload = null;
                }
                return List<AgentBrowserDownloadedFile>.of(
                  downloadOwner.downloadReceipts,
                );
              })().whenComplete(() {
                if (identical(_downloadImports[session.id], owned)) {
                  _downloadImports.remove(session.id);
                }
              });
          return owned;
        }),
      );
      saved.addAll(files);
      collectedOwners.add(owner!);
    }
    for (final owner in collectedOwners) {
      owner.downloadReceipts.clear();
    }
    return saved;
  }

  /// Erases all browser sign-in state after every open session is closed.
  Future<void> forgetAgentBrowserData() async {
    for (final id in _sessions.keys.toList(growable: false)) {
      await closeSession(id);
    }
    final engine = _engine;
    if (engine is! BrowserProfileSessionEngine) {
      throw const BrowserSessionException(
        status: BrowserNavigationStatus.failed,
        errorType: 'browser_engine_unavailable',
      );
    }
    await (engine as BrowserProfileSessionEngine).forgetAllData();
    await _visitedSites?.forgetAll();
  }

  /// Lists visited cookie domains for the active account.
  Future<List<String>> listAgentBrowserSites() async {
    final (visited, withCookies) = await _profileAccess.sites();
    return withCookies
        .where(
          (domain) => visited.any(
            (host) =>
                host == domain ||
                host.endsWith('.$domain') ||
                domain.endsWith('.$host'),
          ),
        )
        .toList()
      ..sort();
  }

  /// Deletes one site's cookies after active browser sessions have closed.
  Future<void> forgetAgentBrowserSite(String domain) async {
    final normalized = domain.trim().toLowerCase();
    if (!RegExp(r'^[a-z0-9.-]{1,253}$').hasMatch(normalized)) {
      throw ArgumentError.value(domain, 'domain');
    }
    await _profileAccess.gate.requireReady();
    for (final id in _sessions.keys.toList(growable: false)) {
      await closeSession(id);
    }
    await _profileAccess.forget(normalized);
  }
}

/// The only inspection/mutation accessor for the shared profile. Erasure is
/// deliberately separate: it is the gate's recovery operation, never its waiter.
class _GatedBrowserProfile {
  _GatedBrowserProfile({
    required this.engine,
    required this.gate,
    this.visitedSites,
  });

  final BrowserSessionEngine engine;
  final AgentBrowserProfileGate gate;
  final BrowserVisitedSiteStore? visitedSites;

  Future<(List<String>, Set<String>)> sites() async {
    await gate.requireReady();
    final visited = await visitedSites?.hosts() ?? const <String>[];
    gate.requireAdmitted();
    final profile = engine;
    if (profile is! BrowserProfileSessionEngine || visited.isEmpty) {
      return (visited, <String>{});
    }
    final cookies = await (profile as BrowserProfileSessionEngine)
        .cookieDomains(visited);
    gate.requireAdmitted();
    return (visited, cookies);
  }

  Future<void> forget(String domain) async {
    await gate.requireReady();
    final visited = await visitedSites?.hosts() ?? const <String>[];
    gate.requireAdmitted();
    final profile = engine;
    if (profile is BrowserProfileSessionEngine) {
      await (profile as BrowserProfileSessionEngine).forgetSiteCookies(
        domain,
        visited,
      );
    }
    gate.requireAdmitted();
    await visitedSites?.forget(domain);
  }
}
