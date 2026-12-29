// SPDX-License-Identifier: MIT
part of '../../../browser/agent_browser_v2_capabilities.dart';

Map<String, dynamic> _parameters(String name) {
  final properties = <String, dynamic>{
    'session_id': _field(
      'string',
      'The session_id returned by agent_browser_open.',
    ),
  };
  final required = <String>['session_id'];
  switch (name) {
    case 'agent_browser_upload':
      properties.addAll(
        (browserAdditionalToolSchemas['browser_upload']!['parameters']['properties']
                as Map)
            .cast<String, dynamic>(),
      );
      required.addAll(['ref', 'path']);
    case 'agent_browser_tabs':
      properties.addAll(
        (browserTabsToolSchema['parameters']['properties'] as Map)
            .cast<String, dynamic>(),
      );
      required.add('action');
    case 'agent_browser_open':
      properties['url'] = _field(
        'string',
        'Absolute public HTTPS URL, such as https://example.com/shop.',
      );
      required
        ..clear()
        ..add('url');
    case 'agent_browser_snapshot':
      properties.addAll({
        'continuation': _field(
          'object',
          'Exact token from the previous snapshot.',
        ),
        'scope_ref': _field(
          'string',
          'Ref from the latest snapshot to inspect only that subtree.',
        ),
        'interactive_only': _field(
          'boolean',
          'Show only controls that can be used.',
        ),
        'max_chars': _field(
          'integer',
          'Text budget from 200 to 50000 characters.',
        ),
        'offset': _field('integer', 'Next offset from a truncated snapshot.'),
        'since_rev': _field(
          'integer',
          'Revision from the last snapshot to request a small delta.',
        ),
      });
    case 'agent_browser_click':
      properties['x'] = _field(
        'number',
        'Viewport point; must resolve to an observed safe ref.',
      );
      properties['y'] = _field(
        'number',
        'Viewport point; canvas without a ref needs takeover.',
      );
      properties['ref'] = _field(
        'string',
        'Fresh [ref=e17] from the latest snapshot.',
      );
      properties['expect_name'] = _field(
        'string',
        'Optional accessible name to catch a changed target.',
      );

      properties['draft_id'] = _field(
        'string',
        'Confirmed draft id returned by this same tool.',
      );
      properties['confirmation_token'] = _field(
        'string',
        'Confirmation token returned with the draft.',
      );
    case 'agent_browser_type':
      properties['expect_name'] = _field(
        'string',
        'Expected current accessible name.',
      );
      properties['ref'] = _field(
        'string',
        'Fresh textbox ref from the latest snapshot.',
      );
      properties['text'] = _field(
        'string',
        'Text to type. Never send a password, card number, or code.',
      );
      properties['submit'] = _field(
        'boolean',
        'Press Enter after typing; a POST needs confirmation.',
      );
      properties['clear'] = _field(
        'boolean',
        'Replace the current value before typing.',
      );
      required.addAll(['ref', 'text']);
      properties['draft_id'] = _field(
        'string',
        'Confirmed draft id when submit needs approval.',
      );
      properties['confirmation_token'] = _field(
        'string',
        'Confirmation token returned with the draft.',
      );
    case 'agent_browser_press':
      properties['expect_name'] = _field(
        'string',
        'Expected current accessible name.',
      );
      properties['key'] = _field(
        'string',
        'Key such as Enter, Tab, Escape, ArrowDown, or Backspace.',
      );
      properties['ref'] = _field(
        'string',
        'Optional fresh ref; without it, use the focused element.',
      );
      required.add('key');
      properties['draft_id'] = _field(
        'string',
        'Confirmed draft id returned by this same tool.',
      );
      properties['confirmation_token'] = _field(
        'string',
        'Confirmation token returned with the draft.',
      );
    case 'agent_browser_select':
      properties['ref'] = _field(
        'string',
        'Fresh select ref from the latest snapshot.',
      );
      properties['values_or_labels'] = {
        'type': 'array',
        'items': {'type': 'string'},
        'description': 'Option values or visible labels, such as ["Medium"].',
      };
      required.addAll(['ref', 'values_or_labels']);
    case 'agent_browser_check':
      properties['ref'] = _field('string', 'Fresh checkbox or radio ref.');
      properties['checked'] = _field('boolean', 'Desired checked state.');
      required.addAll(['ref', 'checked']);
    case 'agent_browser_scroll':
      properties['mode'] = _field(
        'string',
        'page, container, element or text movement.',
      );
      properties['text'] = _field(
        'string',
        'Literal text to scroll to when mode=text.',
      );
      properties['direction'] = _field('string', 'up, down, left, or right.');
      properties['amount'] = _field(
        'integer',
        'CSS pixels to scroll, up to 5000.',
      );
      properties['ref'] = _field(
        'string',
        'Optional ref for a scroll container; omit for the page.',
      );

    case 'agent_browser_navigate':
      properties['url'] = _field(
        'string',
        'Public URL to open, if navigating to a URL.',
      );
      properties['direction'] = _field(
        'string',
        'back, forward, or reload instead of a URL.',
      );
    case 'agent_browser_wait':
      properties['text'] = _field('string', 'Visible text to wait for.');
      properties['ref_gone'] = _field(
        'string',
        'Fresh ref that should disappear.',
      );
      properties['url_contains'] = _field(
        'string',
        'URL fragment to wait for.',
      );
      properties['timeout_ms'] = _field(
        'integer',
        'Wait at most 15000 milliseconds.',
      );
    case 'agent_browser_extract':
      properties['continuation'] = _field(
        'string',
        'Page/scope/content-bound continuation token.',
      );
      properties['output_schema'] = {'type': 'object'};
      properties['already_collected'] = {
        'type': 'array',
        'maxItems': 100,
        'items': {'type': 'string', 'maxLength': 2048},
      };
      properties['scope_ref'] = _field(
        'string',
        'Optional article or main ref.',
      );
      properties['max_chars'] = _field(
        'integer',
        'Maximum markdown characters, up to 100000.',
      );
    case 'agent_browser_dialog':
    case 'agent_browser_dialog_inspect':
      if (name == 'agent_browser_dialog') {
        properties['accept'] = _field(
          'boolean',
          'Accept or dismiss the pending alert, confirm, or prompt.',
        );
      }
      properties['prompt_text'] = _field(
        'string',
        'Optional text for a prompt. Never enter a secret.',
      );
      properties['dialog_id'] = _field('string', 'Observed exact dialog id.');
      properties['doc'] = _field(
        'string',
        'Legacy observed document spelling.',
      );
      properties['page_id'] = _field('string', 'Observed owning document.');
      properties['tab_id'] = _field('string', 'Observed owning tab.');
    case 'agent_browser_screenshot':
      properties['annotate'] = _field(
        'boolean',
        'Overlay numbered boxes on visible controls.',
      );
    case 'agent_browser_console':
      properties['clear'] = _field('boolean', 'Clear buffers after reading.');
    case 'agent_browser_close':
      properties['owning_run_id'] = _field(
        'integer',
        'Close only: an obsolete run owning this session in the same conversation and optional project.',
      );
    case 'agent_browser_search':
      properties.addAll({
        'text': _field('string', 'Literal text, never a script or regex.'),
        'scope_ref': _field('string', 'Current scope ref.'),
        'max_results': _field('integer', 'At most 100 matches.'),
        'case_sensitive': _field('boolean', 'Use exact case.'),
        'context_chars': _field('integer', 'Up to 500 context characters.'),
      });
      required.add('text');
    case 'agent_browser_find':
      properties.addAll({
        'role': _field('string', 'Observed accessibility role.'),
        'name': _field('string', 'Literal accessible name.'),
        'scope_ref': _field('string', 'Current scope ref.'),
        'max_results': _field('integer', 'At most 100 matches.'),
        'attributes': {
          'type': 'array',
          'maxItems': 8,
          'items': {
            'type': 'string',
            'enum': [
              'href',
              'src',
              'role',
              'name',
              'checked',
              'disabled',
              'value',
              'hint',
            ],
          },
        },
      });
    case 'agent_browser_dropdown_options':
      properties['ref'] = _field(
        'string',
        'Current select/listbox ref. Read only.',
      );
      required.add('ref');
    case 'agent_browser_get_images':
      break;
  }
  return {
    'type': 'object',
    'additionalProperties': false,
    'properties': properties,
    'required': required,
  };
}

extension _BrowserKernelReads on AgentBrowserV2Capability {
  Future<AgentCapabilityResult> _structuredRead(
    AgentCapabilityCall call,
  ) async {
    final id = _sessionId(call);
    if (id == null) return _failure('invalid_session_id');
    final operation = name.substring('agent_browser_'.length);
    final problems = browserToolArgumentProblems('browser_$operation', {
      for (final entry in call.arguments.entries)
        if (entry.key != 'session_id') entry.key: entry.value,
    });
    if (problems.isNotEmpty) {
      return _argumentFailure('browser_invalid_request', problems);
    }
    final rawSchema = call.arguments['output_schema'];
    try {
      if (rawSchema != null) validateBrowserProjection(rawSchema);
      final collected = call.arguments['already_collected'] ?? const <String>[];
      if (collected is! List ||
          collected.length > 100 ||
          collected.any((item) => item is! String || item.length > 2048)) {
        return _failure('browser_invalid_request');
      }
      if (operation == 'search' &&
              _string(call.arguments['text'], 500) == null ||
          operation == 'dropdown_options' &&
              _string(call.arguments['ref'], 120) == null ||
          call.arguments.containsKey('regex') ||
          call.arguments.containsKey('selector')) {
        return _failure('browser_invalid_request');
      }
      final result = await _browser.readPage(
        runId: call.run.id,
        sessionId: id,
        operation: operation,
        arguments: {
          for (final entry in call.arguments.entries)
            if (![
              'session_id',
              'output_schema',
              'already_collected',
            ].contains(entry.key))
              entry.key: entry.value,
        },
        isCancelled: call.isCancelled,
        cancellationSignal: call.cancellationSignal,
      );
      if (result['ok'] == false || result['error'] != null) {
        return _failure(
          'browser_invalid_request',
          code: result['code'] is String ? result['code'] as String : null,
        );
      }
      final safe = safeBrowserReadResult(
        result,
        _integer(call.arguments['max_chars'], 20000, 200, 100000),
      );
      return AgentCapabilityResult.ok({
        ...safe,
        'session_id': id,
        'status': 'observed',
        'untrusted_evidence': true,
        if (rawSchema != null)
          'projection': projectBrowserRows(
            safe['rows'] ?? safe['links'],
            rawSchema,
            collected.cast<String>(),
          ),
      });
      // log-hygiene: ignore Invalid schema/evidence is returned as a typed tool refusal.
    } on FormatException catch (error) {
      final code = switch (error.message) {
        'browser_invalid_schema' => 'browser_invalid_schema',
        'browser_invalid_evidence' => 'browser_invalid_evidence',
        'browser_missing_evidence' => 'browser_missing_evidence',
        'browser_schema_mismatch' => 'browser_schema_mismatch',
        _ => 'browser_invalid_payload',
      };
      return _argumentFailure(code, [
        code == 'browser_invalid_schema'
            ? 'output_schema: use the supported browser projection schema'
            : _browserParseProblem(error),
      ]);
    }
  }
}

bool _browserTargetsChanged(BrowserAxSnapshot before, BrowserAxSnapshot after) {
  String digest(BrowserAxSnapshot page) => sha256
      .convert(
        utf8.encode(
          jsonEncode({
            'doc': page.doc,
            'url': page.url.toString(),
            'targets': [
              for (final node in page.nodes.where((node) => node.actionable))
                {
                  'ref': node.ref,
                  'role': node.role,
                  'name': node.name,
                  'disabled': node.disabled,
                  'view': node.view,
                },
            ],
          }),
        ),
      )
      .toString();
  return digest(before) != digest(after);
}

// Text budgets and document-bound refs are not page facts. Sort multisets so
// re-created elements and changed traversal order cannot disguise a revisit.
final _browserProgressObservations =
    Expando<Map<String, _BrowserProgressObservation>>();

// Keep only private hashes and the last bounded observation. The service owns
// the lifetime; separate capability instances must share the same read history.
class _BrowserProgressObservation {
  BrowserAxSnapshot? last;
  Map<String, String> names = {};
  Map<String, String> slots = {};
  final Set<String> volatileNames = {};
  final Set<String> volatileSlots = {};

  void observe(
    BrowserAxSnapshot page,
    Map<String, String> next,
    Map<String, String> nextSlots, {
    required bool afterAction,
  }) {
    if (identical(last, page)) return;
    final previousNodes = last?.nodes;
    final sameShape =
        previousNodes != null &&
        previousNodes.length == page.nodes.length &&
        page.nodes.indexed.every(
          (entry) => previousNodes[entry.$1].role == entry.$2.role,
        );
    if (!sameShape) volatileSlots.clear();
    if (!afterAction && last?.url == page.url) {
      final previousSlots = {
        for (final entry in slots.entries) entry.value: entry.key,
      };
      for (final entry in next.entries) {
        var previous = names[entry.key];
        final slot = nextSlots[entry.key]!;
        // A rotating slide can replace its text element on every read. Match
        // an unclaimed slot only when the document's role layout is unchanged;
        // retained refs still win over position when traversal order changes.
        final replaced = previousSlots[slot];
        if (previous == null && sameShape && !next.containsKey(replaced)) {
          previous = names[replaced];
        }
        if (previous != null && previous != entry.value) {
          volatileNames.add(entry.key);
          volatileSlots.add(slot);
        }
      }
    }
    volatileNames.removeWhere((key) => !next.containsKey(key));
    names = next;
    slots = nextSlots;
    last = page;
  }
}

// Only a ticking clock shows seconds. Timetables and opening hours show
// hh:mm, and a page whose only change is those times still made progress.
final _browserClockText = RegExp(
  r'\b(?:[01]?\d|2[0-3]):[0-5]\d:[0-5]\d(?:\s*[ap]m)?\b',
  caseSensitive: false,
);
final _browserRelativeTimeText = RegExp(
  r'\b(?:\d+(?:\.\d+)?\s*(?:seconds?|secs?|minutes?|mins?|hours?|hrs?|days?)\s*(?:ago|remaining|left)|in\s+\d+\s*(?:seconds?|secs?|minutes?|mins?|hours?|hrs?|days?))\b',
  caseSensitive: false,
);

String _browserStableText(String text) => text
    .replaceAll(_browserClockText, '<time>')
    .replaceAll(_browserRelativeTimeText, '<relative-time>');

extension _BrowserKernelProgress on AgentBrowserV2Capability {
  String _browserStateDigest(
    BrowserAxSnapshot page, {
    bool afterAction = false,
  }) {
    final wire = page.toToolJson();
    final observations = _browserProgressObservations[_browser] ??= {};
    final key = '${page.sessionId}/${page.doc}';
    final observation = observations.putIfAbsent(
      key,
      _BrowserProgressObservation.new,
    );
    // Bound retained documents as well as each document's 3,000-node history.
    if (observations.length > 20) observations.remove(observations.keys.first);
    if (!identical(observation.last, page)) {
      final names = <String, String>{};
      final slots = <String, String>{};
      for (final (index, node) in page.nodes.indexed) {
        if (!node.actionable && node.value == null && node.checked == null) {
          final key = '${node.ref}/${node.role}';
          names[key] = _browser.progressDigest(
            sessionId: page.sessionId,
            facts: node.sensitive == null ? node.name : null,
          );
          slots[key] = '$index/${node.role}';
        }
      }
      observation.observe(page, names, slots, afterAction: afterAction);
    }
    String? stableName(BrowserAxNode node) =>
        node.sensitive != null ||
            observation.volatileNames.contains('${node.ref}/${node.role}') ||
            observation.volatileSlots.contains(
              observation.slots['${node.ref}/${node.role}'],
            )
        ? null
        : _browserStableText(node.name);
    List<String> sortedFacts(Iterable<Object?> facts) =>
        facts.map(jsonEncode).toList()..sort();
    final roots = page.scrollRoots.toList()..sort();
    return _browser.progressDigest(
      sessionId: page.sessionId,
      facts: {
        'url': _browserNormalizedUrl(page.url),
        'query': page.url.query,
        'tab': _browser.tabMetadata(page.sessionId)['active_tab_id'],
        'tab_count': _browser.tabMetadata(page.sessionId)['tab_count'],
        'scroll': _browserScrollFacts(page.viewport.toJson()),
        // Root refs stay useful for target admission, but never identify state.
        'scroll_roots': roots.length,
        'scroll_state': _browserScrollFacts(wire['scroll_state']),
        'node_count': page.nodes.length,
        'targets': sortedFacts([
          for (final node in page.nodes.where((node) => node.actionable))
            [node.role, stableName(node), node.disabled],
        ]),
        'fields': sortedFacts([
          for (final node in page.nodes.where(
            (node) => node.value != null || node.checked != null,
          ))
            [
              node.role,
              stableName(node),
              node.sensitive == null ? node.value : null,
              node.checked,
            ],
        ]),
        // Full node names remain comparable even when the rendered text is cut.
        // Live-region noise must not release a stalled action.
        'content': sortedFacts([
          for (final node in page.nodes.where(
            (node) =>
                !node.actionable &&
                !const {
                  'status',
                  'timer',
                  'marquee',
                  'log',
                }.contains(node.role),
          ))
            [node.role, stableName(node)],
        ]),
      },
    );
  }

  String _browserUrlDigest(Uri url, String sessionId) =>
      _browser.progressDigest(
        sessionId: sessionId,
        facts: ['url', _browserNormalizedUrl(url), url.query],
      );

  String _browserNormalizedUrl(Uri url) => Uri(
    scheme: url.scheme.toLowerCase(),
    host: url.host.toLowerCase(),
    port: url.hasPort ? url.port : null,
    path: url.normalizePath().path,
    fragment: url.fragment,
  ).toString();

  Object? _browserScrollFacts(Object? value) {
    if (value is List) {
      return value.take(200).map(_browserScrollFacts).map(jsonEncode).toList()
        ..sort();
    }
    if (value is! Map) return null;
    return {
      for (final key in const [
        'scrollX',
        'scrollY',
        'scrollLeft',
        'scrollTop',
        'scrollHeight',
        'scrollWidth',
        'clientHeight',
        'clientWidth',
        'atStart',
        'atEnd',
        'atTop',
        'atBottom',
        'x',
        'y',
        'maxX',
        'maxY',
      ])
        if (value[key] is num || value[key] is bool)
          key: _browserScrollCoordinate(key, value[key]),
    };
  }

  // A one-pixel drift cannot establish a new browsing state. Eight-pixel bands
  // bound that noise; content and scroll extent changes remain exact signals.
  Object? _browserScrollCoordinate(String key, Object? value) =>
      value is num &&
          value.isFinite &&
          const {
            'scrollX',
            'scrollY',
            'scrollLeft',
            'scrollTop',
            'x',
            'y',
          }.contains(key)
      ? (value / 8).floor() * 8
      : value;

  String _browserTargetIdentity(BrowserAxNode node, String sessionId) =>
      _browser
          .progressDigest(
            sessionId: sessionId,
            facts: ['target', node.role, node.name],
          )
          .substring(0, 32);

  // These hashes group action intent across re-renders. They grant no target
  // authority: the action still requires its exact fresh document-bound ref.
  Map<String, String> _browserTargetIdentities(BrowserAxSnapshot page) => {
    for (final node in page.nodes.take(3000))
      if (node.actionable || page.scrollRoots.contains(node.ref))
        node.ref: _browserTargetIdentity(node, page.sessionId),
  };

  // Compare the same before/after facts that the revisit guard receives.
  bool _browserActionProgressed(
    BrowserAxSnapshot before,
    BrowserAxSnapshot after,
  ) =>
      _browserStateDigest(before) !=
      _browserStateDigest(after, afterAction: true);
}

// Tab operations share the capability guard without enlarging page actions.
extension _BrowserKernelTabs on AgentBrowserV2Capability {
  Future<AgentCapabilityResult> _tabs(AgentCapabilityCall call) async {
    final id = _sessionId(call);
    final args = {...call.arguments}..remove('session_id');
    if (id == null || !validBrowserToolArguments('browser_tabs', args)) {
      return _failure('browser_invalid_request');
    }
    final before = _browser.tabMetadata(id);
    final result = await _browser.tabs(
      runId: call.run.id,
      sessionId: id,
      action: args['action'] as String,
      url: args['url'] as String?,
      tabId: args['tab_id'] as String?,
      activate: args['activate'] != false,
      isCancelled: call.isCancelled,
      cancellationSignal: call.cancellationSignal,
    );
    return AgentCapabilityResult.ok({
      'status': 'ok',
      'session_id': id,
      ...result,
      'progressed':
          before['active_tab_id'] != result['active_tab_id'] ||
          before['tab_count'] != result['tab_count'],
    });
  }
}

// Binary disclosure uses its own approval binding, not a string form hash.
extension _BrowserKernelUploads on AgentBrowserV2Capability {
  Future<AgentCapabilityResult> _upload(AgentCapabilityCall call) async {
    final id = _string(call.arguments['session_id'], 120);
    final ref = _string(call.arguments['ref'], 120);
    final path = _string(call.arguments['path'], 1024);
    final reader = uploadFileReader ?? _browser.uploadFileReader;
    if (id == null || ref == null || path == null || reader == null) {
      return _failure(AppErrorCode.browserUploadInvalid);
    }
    final draftId = _string(call.arguments['draft_id'], 120);
    final token = _string(call.arguments['confirmation_token'], 120);
    if ((draftId == null) != (token == null)) {
      return _failure('invalid_confirmation');
    }
    BrowserUploadPermit? permit;
    if (draftId != null) {
      permit = await _browser.consumeUploadDraft(
        repository: _runs,
        runId: call.run.id,
        sessionId: id,
        draftId: draftId,
        confirmationToken: token!,
      );
    }
    final page = await _browser.snapshot(
      runId: call.run.id,
      sessionId: id,
      isCancelled: call.isCancelled,
      cancellationSignal: call.cancellationSignal,
    );
    final limit = _browser.uploadLimit(id);
    if (limit != null) {
      return AgentCapabilityResult.ok({
        'status': 'needs_user',
        'error_type': limit,
        'session_id': id,
        'limit':
            'Ask the user to pick the file during browser takeover. No file was assigned.',
      });
    }
    final file = await reader(call, path);
    call.throwIfCancelled();
    final target = await _browser.inspectUpload(
      runId: call.run.id,
      sessionId: id,
      doc: page.doc,
      ref: ref,
      isCancelled: call.isCancelled,
      cancellationSignal: call.cancellationSignal,
    );
    if (!browserUploadAccepts(target['accept'] as String? ?? '', file)) {
      return _failure(AppErrorCode.browserUploadInvalid);
    }
    final binding = agentExternalActionOperationBindingHash(
      provider: 'browser',
      actionType: AgentExternalActionType.browserSubmit,
      payload: {
        'operation': 'upload',
        'run_id': call.run.id,
        'session_id': id,
        'target': target,
        'file': file.metadata,
      },
    );
    if (draftId == null) {
      final draft = await _runs.createExternalActionDraft(
        runId: call.run.id,
        provider: 'browser',
        actionType: AgentExternalActionType.browserSubmit,
        targetSummary: '${file.name} → ${target['origin']}',
        riskLevel: AgentExternalActionRiskLevel.high,
        sanitizedPayloadSummary:
            '${_browserLocalizations().runtimeHubSkillFileSize('${file.bytes.length}')}; ${file.mime}',
        expiresAt: DateTime.now().toUtc().add(const Duration(minutes: 5)),
        context: browserUploadPreviewContext(file, target['origin'] as String),
        operationBindingHash: binding,
      );
      return AgentCapabilityResult.ok({
        'status': 'pending_confirmation',
        'session_id': id,
        'draft_id': draft.id,
        'confirmation_token': draft.confirmationToken,
        'file_id': file.id,
        'file_name': file.name,
        'destination_origin': target['origin'],
        'bytes': file.bytes.length,
        'mime': file.mime,
      });
    }
    if (binding != permit!.bindingHash) {
      return _failure(AppErrorCode.browserUploadChanged);
    }
    // Re-read after approval is consumed. The sink uses this frozen selection,
    // never a path that the page or another writer can replace later.
    final fresh = await reader(call, path);
    call.throwIfCancelled();
    if (jsonEncode(fresh.metadata) != jsonEncode(file.metadata)) {
      return _failure(AppErrorCode.browserUploadChanged);
    }
    permit.bind(target: target, file: fresh);
    final outcome = await _browser.assignUpload(
      permit: permit,
      isCancelled: call.isCancelled,
      cancellationSignal: call.cancellationSignal,
    );
    call.throwIfCancelled();
    if (outcome['code'] == 'OK') {
      await _runs.markExternalActionDraftExecuted(
        runId: call.run.id,
        draftId: draftId,
        confirmationToken: token!,
        provider: 'browser',
        actionType: AgentExternalActionType.browserSubmit,
        requiredOperationBindingHash: binding,
      );
    }
    return outcome['code'] == 'OK'
        ? AgentCapabilityResult.ok({
            'status': 'assigned',
            'session_id': id,
            'file_id': fresh.id,
            'bytes': fresh.bytes.length,
            'assignment': outcome,
          })
        : _failure(
            outcome['code'] == 'TIMEOUT'
                ? 'outcome_unknown'
                : AppErrorCode.browserUploadChanged,
            timedOut: outcome['code'] == 'TIMEOUT',
          );
  }
}

String _description(String name) {
  var rules =
      'Refs come from the latest snapshot. After navigation take a fresh '
      'snapshot. If COVERED, handle the covering dialog first. Never type '
      'passwords, card numbers, or one-time codes; ask the user to enter them.';
  if (defaultTargetPlatform == TargetPlatform.android) {
    rules +=
        ' '
        'Android providers without native isolated-world support are read-only: '
        'actions return browser_actions_require_webview_update. Pages can still '
        'be opened, read and extracted; update Android System WebView to enable actions.';
  }
  return switch (name) {
    'agent_browser_upload' =>
      'Assign one existing chat workspace file to a current file input. User approval is required before selection; Windows needs qualification; Android/Apple need takeover. Never retry UNKNOWN.',
    'agent_browser_open' =>
      'Open a public web page and return its first accessibility snapshot. $rules',
    'agent_browser_snapshot' =>
      'Read the page as a compact tree of roles, names, context, refs, and visibility. Page through a long result with offset. $rules',
    'agent_browser_click' =>
      'Click a fresh ref, such as [ref=e18] for Add to cart. A submit or payment asks the user to confirm. $rules',
    'agent_browser_type' =>
      'Type into a fresh field ref. Use clear to replace text and submit only when Enter is intended. $rules',
    'agent_browser_press' =>
      'Send Enter, Tab, Escape, or an arrow key to a ref or focused control. Enter may submit a form. $rules',
    'agent_browser_select' =>
      'Choose a native select option by visible label or value. Custom listboxes need click then option click. $rules',
    'agent_browser_check' =>
      'Set a checkbox or radio to the requested state. $rules',
    'agent_browser_scroll' =>
      'Scroll the page or a named scroll area, then take a new snapshot. $rules',
    'agent_browser_navigate' =>
      'Open a public URL or move back, forward, or reload. Use click for page links. $rules',
    'agent_browser_wait' =>
      'Wait for text, a ref to vanish, or part of the URL; timeout means unknown. $rules',
    'agent_browser_extract' =>
      'Read article or page content as markdown. Prefer this over snapshot when reading long text. $rules',
    'agent_browser_screenshot' =>
      'Attach a page image for a vision-capable model. $rules',
    'agent_browser_get_images' =>
      'List bounded page images with URLs, alt text, size, and visibility. $rules',
    'agent_browser_console' =>
      'Read bounded console messages and uncaught errors since navigation. $rules',
    'agent_browser_dialog_inspect' =>
      'Read the pending dialog without answering it. $rules',
    'agent_browser_dialog' =>
      'Answer the pending alert, confirm, or prompt. $rules',
    'agent_browser_close' => 'Close the browser session. $rules',
    _ => rules,
  };
}
