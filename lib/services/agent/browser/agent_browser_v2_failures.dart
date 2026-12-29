part of 'agent_browser_v2_capabilities.dart';

AgentCapabilityResult _argumentFailure(String code, List<String> problems) =>
    _failure(
      code,
      facts: {
        'error_code': code,
        'hint': 'Fix the listed arguments and retry.',
        'problems': problems.take(8).toList(),
      },
    );

// Match only fixed parser diagnostics. Never return exception text or source.
String _browserParseProblem(FormatException error) {
  const fields = {
    'Invalid browser document id': 'result.doc',
    'Invalid browser URL': 'result.url',
    'Invalid browser ref': 'result.nodes.ref',
    'Invalid browser view': 'result.nodes.view',
    'Invalid browser sensitivity': 'result.nodes.sensitivity',
    'Invalid continuation document': 'continuation.doc',
    'Invalid removed ref': 'result.delta.removed',
    'Invalid browser action code': 'result.outcome.code',
    'Invalid browser action URL': 'result.outcome.url',
    'Invalid changed ref': 'result.outcome.changed_refs',
    'Invalid browser effect': 'result.effect',
    'Invalid form payload': 'result.effect.payload',
    'Invalid browser read ref': 'result.ref',
    'Invalid browser read field': 'result.attributes',
  };
  return '${fields[error.message] ?? 'result'}: could not parse browser payload; take a fresh snapshot';
}

AgentCapabilityResult _failure(
  String errorType, {
  String? code,
  Object? detail,
  bool timedOut = false,
  BrowserNavigationResult? navigation,
  String? requestedUrl,
  Map<String, Object?> facts = const {},
}) {
  timedOut =
      timedOut || errorType == 'timeout' || errorType == 'outcome_unknown';
  return AgentCapabilityResult(
    data: {
      ...facts,
      if (navigation != null) ...{
        ...navigation.toToolJson(),
        'requested_url': ?requestedUrl == null
            ? null
            : WebExtractor.resultUrl(requestedUrl),
        if (navigation.url != null) ...{
          'final_url': WebExtractor.resultUrl(navigation.url.toString()),
          if (requestedUrl != null)
            'redirected': !sameWebUrl(requestedUrl, navigation.url.toString()),
        },
      },
      'status': timedOut ? 'unknown' : 'failed',
      'error_type': errorType,
      if (errorType == 'dialog_pending' || detail == 'dialog_pending')
        'recovery_hint':
            'Answer or dismiss the page dialog with agent_browser_dialog first.',
      if (errorType == 'browser_actions_require_webview_update') ...{
        'actions_available': false,
        'read_only': true,
        'recovery_hint': _updateWebViewHint(),
      },
      'code': ?code,
      'detail': ?detail,
      if (timedOut) ...{'timed_out': true, 'outcome_unknown': true},
      if (errorType == 'invalid_session_id' ||
          errorType == 'browser_session_not_found')
        'recovery_hint':
            'Open the URL again with browser_navigate. No user input or credentials are needed to recreate a browser session.',
    },
    error: timedOut
        ? 'Browser action outcome is unknown: $errorType.'
        : 'Browser action failed: $errorType.',
  );
}

// These refusals precede input dispatch in the snapshot's document. Preserve
// the address observed by the refusal, using the shared public URL projection.
Map<String, Object?> _refusalPageFacts(
  BrowserActionOutcome outcome,
  BrowserAxSnapshot snapshot,
) => switch (outcome.code) {
  BrowserActionCode.notVisible || BrowserActionCode.covered => {
    'final_url': outcome.toToolJson()['url'],
    'doc': snapshot.doc,
  },
  _ => const {},
};
