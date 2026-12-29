part of 'agent_browser_v2_capabilities.dart';

// Keep first-snapshot failure cleanup with the session creation it owns.
extension _BrowserKernelSessionOpen on AgentBrowserV2Capability {
  Future<AgentCapabilityResult> _open(AgentCapabilityCall call) async {
    final url = _string(call.arguments['url'], 2048);
    if (url == null) return _failure('missing_url');
    final result = await _browser.openUrl(
      runId: call.run.id,
      url: url,
      sessionId: _string(call.arguments['session_id'], 120),
      isCancelled: call.isCancelled,
      cancellationSignal: call.cancellationSignal,
    );
    if (!result.isSuccess) {
      return _failure(
        result.errorType ?? 'browser_navigation_failed',
        timedOut: result.timedOut,
        navigation: result,
        requestedUrl: url,
      );
    }
    try {
      final snap = await _browser.snapshot(
        runId: call.run.id,
        isCancelled: call.isCancelled,
        cancellationSignal: call.cancellationSignal,
        sessionId: result.sessionId,
      );
      await _runs.addSanitizedBrowserSource(
        runId: call.run.id,
        url: snap.url.toString(),
        metadata: const {},
      );
      return _snapshotResult(
        snap,
        status: 'opened',
        action: 'open',
        requestedUrl: url,
      );
    } on BrowserTakeoverResumedException {
      // execute joins the resumed user's snapshot using this same session.
      rethrow;
    } on Object catch (error) {
      logBrowserStartupIssue(stage: 'initial_snapshot', error: error);
      if (_string(call.arguments['session_id'], 120) == null) {
        // The caller never received this new session. Leaving it admitted
        // would block every later Android open behind an unreachable owner.
        final closed = await boundedOr<bool>(
          _browser.closeSession(result.sessionId).then((_) => true),
          fallback: false,
          within: _browser.cleanupTimeout,
          onFailure: LogEvents.agentBrowserSessionCleanupDegraded,
          fields: {
            'stage': LogValue.token('initial_snapshot_cleanup'),
            'sessionRef': LogValue.ref(LogRef.opaque(result.sessionId)),
          },
        );
        if (error is BrowserNativeException) {
          return _failure(
            error.errorCode,
            facts: {
              'error_code': error.errorCode,
              'new_session_closed': closed,
              'recovery_hint': closed
                  ? 'The initial snapshot failed and the new browser session was closed. Open the URL again. Do not replay a previous page action.'
                  : 'The initial snapshot failed and native cleanup was not confirmed. Wait, then open the URL again. Export the app logs if this persists.',
            },
          );
        }
      }
      rethrow;
    }
  }
}
