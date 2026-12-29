import 'dart:convert';
import 'package:crypto/crypto.dart';

import '../../../../core/utils/sensitive_data_redactor.dart';
import '../../../../features/agent/domain/runtime/session_message.dart';
import '../contracts/tool_surface.dart';

// Inspired by browser-use page/action loop checks (MIT).
// Copyright (c) 2024 Gregor Zunic. Full notice: assets/agent_skills/NOTICE.md.

/// Browser names are checked separately so other tools retain their rules.
bool isBrowserTool(String name) => name.startsWith('browser_');

/// Read/checkpoint calls never authorize another uncertain page effect.
bool isBrowserRead(String name, [Map<String, Object?> args = const {}]) =>
    name == 'browser_tabs' && args['action'] == 'list' ||
    name == 'browser_dialog' && args['action'] == 'inspect' ||
    const {
      'browser_snapshot',
      'browser_extract',
      'browser_search',
      'browser_find',
      'browser_dropdown_options',
      'browser_wait',
      'browser_vision',
      'browser_console',
      'browser_get_images',
      'browser_checkpoint',
    }.contains(name);

/// Produces a bounded digest from redacted evidence, excluding revision noise.
String? browserPageFingerprint(String content, Map<String, Object?> args) {
  final data = browserResultData(content);
  if (data == null ||
      (data['text'] is! String &&
          data['content_digest'] is! String &&
          !const [
            'rows',
            'links',
            'matches',
            'options',
            'projection',
            'result_ids',
          ].any((key) => data[key] is List))) {
    return null;
  }
  final rawText = data['text'] is String ? data['text'] as String : '';
  final text = SensitiveDataRedactor.redactBounded(rawText, maxChars: 100000)
      .split('\n')
      .map(
        (line) => line.contains('[ref=') && line.trimLeft().startsWith('* ')
            ? line.replaceFirst('* ', '')
            : line,
      )
      .join('\n')
      .replaceAll(RegExp(r'\[ref=[^\]\n]{1,120}\]'), '');
  final rawUrl = data['final_url'] ?? data['url'];
  final url = Uri.tryParse(rawUrl is String ? rawUrl : '');
  final viewport = data['viewport'];
  final evidence = {
    'url': url == null
        ? ''
        : Uri(
            scheme: url.scheme,
            host: url.host,
            port: url.hasPort ? url.port : null,
            path: url.path,
          ).toString(),
    'doc': data['doc'],
    'tab': data['active_tab_id'] ?? data['tab_id'],
    'tab_count': data['tab_count'],
    'session': data['session_id'],
    'scope': args['scope_ref'],
    'offset': data['offset'] ?? 0,
    'text': text,
    'content_digest': data['content_digest'],
    'node_count': data['node_count'],
    'result_ids': data['result_ids'],
    'rows': _observedRows(data),
    'scroll': viewport is Map
        ? {
            for (final key in [
              'scrollX',
              'scrollY',
              'scrollHeight',
              'scrollWidth',
            ])
              key: viewport[key],
          }
        : null,
    'scroll_state': _scrollFingerprint(data['scroll_state']),
  };
  return sha256
      .convert(utf8.encode(jsonEncode(_fingerprintFact(evidence))))
      .toString();
}

/// Accepts only bounded structured results; free page prose is never a signal.
Map<String, Object?>? browserResultData(String content) {
  if (content.length > 300000 || !content.trimLeft().startsWith('{')) {
    return null;
  }
  try {
    final value = jsonDecode(content);
    return value is Map<String, dynamic> ? value : null;
    // log-hygiene: ignore Malformed results do not prove progress or batch safety.
  } on FormatException {
    return null;
  }
}

/// Only these actions can leave an uncertain submission behind.
bool browserCanSubmit(String name, Map<String, Object?> args) =>
    const {
      'browser_click',
      'browser_select',
      'browser_check',
      'browser_upload',
    }.contains(name) ||
    name == 'browser_press' &&
        const {'Enter', 'Space', ' '}.contains(args['key']) ||
    name == 'browser_type' && args['submit'] == true ||
    name == 'browser_dialog' && args['action'] != 'inspect';

/// Remembers action evidence and unknown submissions for one bounded turn.
class BrowserProgressGuard {
  String? _lastActionPage;
  String? _lastActionName;
  String? _lastActionIdentity;
  int _stagnant = 0;
  int _failures = 0;
  int _nonProgressSteps = 0;
  int _steps = 0;
  final List<String> _recentActions = [];
  final List<String> _recentStates = [];
  final List<(String, bool)> _recentRevisits = [];

  final List<(String, String?, Map<String, Object?>)> _recentEffects = [];
  final List<String> _recentUrls = [];
  String? _lastUrl;
  final Map<String, String> _targetIdentities = {};
  String? _targetSession;

  int _revisits(String intent) =>
      _recentRevisits.where((entry) => entry.$1 == intent && entry.$2).length;
  bool _unknownEffect = false;
  final List<String> _intents = [];
  bool _observedSinceNudge = false;

  /// Explains the actual limit, without calling a progressing step a stall.
  String? refusal(String name, Map<String, Object?> args) {
    if (name == 'browser_close') return null;
    if (_steps >= 500) {
      return 'Browser calls stopped at the 500-call run limit. Report partial results honestly.';
    }
    if (_nonProgressSteps >= 100) {
      return 'Browser calls stopped after 100 consecutive steps without action progress.';
    }
    if (isBrowserRead(name, args)) return null;
    if (_unknownEffect && browserCanSubmit(name, args)) {
      return 'A browser submission is unknown. Do not replay it. Read evidence or ask the user to verify.';
    }
    if (_revisits(_intent(name, args)) >= 5) {
      return 'Browser actions are revisiting recent states. Change strategy or report partial results.';
    }
    // This only bypasses stagnation. The kernel still verifies exact approval,
    // ownership and payload; model-written tokens grant no authority here.
    if (args['draft_id'] case final String draft when draft.isNotEmpty) {
      if (args['confirmation_token'] case final String token
          when token.isNotEmpty) {
        return null;
      }
    }
    if (name == 'browser_navigate' &&
        args['url'] is String &&
        !_intents.contains(_intent(name, args))) {
      return null;
    }
    if (_stagnant >= 8 ||
        _failures >= 8 ||
        (_stagnant >= 3 || _failures >= 2) &&
            (!_observedSinceNudge || _intents.contains(_intent(name, args)))) {
      return 'Browser evidence shows no progress. Take a fresh observation and change strategy.';
    }
    return null;
  }

  /// Fresh reads cannot clear an uncertain submission or an action stall.
  bool blocked(String name, Map<String, Object?> args) =>
      refusal(name, args) != null;

  String _intent(String name, Map<String, Object?> args, [String? target]) {
    Object? canonical(Object? value) {
      if (value is Map) {
        final keys = value.keys.cast<String>().toList()..sort();
        return {for (final key in keys) key: canonical(value[key])};
      }
      if (value is List) return value.map(canonical).toList();
      return value;
    }

    final ref = args['ref'];
    final normalizedRef = ref is String && ref.startsWith('@')
        ? ref.substring(1)
        : ref;
    final observedTarget =
        _targetIdentities['${args['session_id'] ?? _targetSession}/$normalizedRef'];
    // Approval tokens, text and scroll amounts are not a different strategy.
    // Hash identities so URLs and selected values never become retained prose.
    final fields = switch (name) {
      'browser_click' || 'browser_check' || 'browser_type' => ['ref'],
      'browser_select' => ['ref', 'values'],
      'browser_scroll' => ['direction', 'ref'],
      'browser_press' => ['key', 'ref'],
      'browser_navigate' => ['url'],
      'browser_back' || 'browser_forward' || 'browser_reload' => <String>[],
      'browser_tab_switch' || 'browser_tab_close' => ['tab_id'],
      _ => args.keys.toList(),
    };
    return sha256
        .convert(
          utf8.encode(
            jsonEncode({
              'name': name,
              'session': args['session_id'],
              'args': canonical({
                for (final field in fields)
                  field: field == 'ref'
                      ? target ?? observedTarget ?? normalizedRef
                      : args[field],
              }),
            }),
          ),
        )
        .toString();
  }

  /// Stable browser intent used to count refused retries across other progress.
  String actionIdentity(String name, Map<String, Object?> args) =>
      _intent(name, args);

  int _repetitionCount(String intent) =>
      _recentActions.where((action) => action == intent).length;

  String? _stateDigest(Map<String, Object?>? data) {
    final digest = data?['state_digest'];
    if (digest is String && RegExp(r'^[a-f0-9]{64}$').hasMatch(digest)) {
      return digest;
    }
    // Older adapters lack the kernel hash. Use only shared structural facts;
    // their text budgets and revisions cannot establish a novel state.
    if (data?['doc'] == null ||
        data?['viewport'] == null && data?['node_count'] == null) {
      return null;
    }
    return sha256
        .convert(
          utf8.encode(
            jsonEncode(
              _fingerprintFact({
                'doc': data?['doc'],
                'url': data?['url'] ?? data?['final_url'],
                'tab': data?['active_tab_id'] ?? data?['tab_id'],
                'tab_count': data?['tab_count'],
                'viewport': data?['viewport'],
                'scroll_state': _scrollFingerprint(data?['scroll_state']),
                'node_count': data?['node_count'],
              }),
            ),
          ),
        )
        .toString();
  }

  void _recordDocument(Map<String, Object?>? data, {required bool read}) {
    final raw = data?['url'] ?? data?['final_url'];
    final url = raw is String ? Uri.tryParse(raw) : null;
    final supplied = data?['page_url_digest'];
    if ((supplied is! String ||
            !RegExp(r'^[a-f0-9]{64}$').hasMatch(supplied)) &&
        (url == null || !url.hasScheme || url.host.isEmpty)) {
      return;
    }
    final normalized = Uri(
      scheme: url?.scheme.toLowerCase() ?? '',
      host: url?.host.toLowerCase() ?? '',
      port: url != null && url.hasPort ? url.port : null,
      path: url?.normalizePath().path,
      fragment: url?.fragment,
    ).toString();
    final digest =
        supplied is String && RegExp(r'^[a-f0-9]{64}$').hasMatch(supplied)
        ? supplied
        : sha256.convert(utf8.encode(normalized)).toString();
    // Cached pages and reloads keep their history. Only a URL absent from the
    // recent action window releases it; a random document token never does.
    if (_lastUrl != null &&
        _lastUrl != digest &&
        !_recentUrls.contains(digest)) {
      _recentRevisits.clear();
      _recentStates.clear();
      _recentActions.clear();
      _recentEffects.clear();
    }
    if (!read) {
      if (_lastUrl != null && _recentUrls.isEmpty) _recentUrls.add(_lastUrl!);
      _recentUrls.add(digest);
      if (_recentUrls.length > 20) _recentUrls.removeAt(0);
    }
    _lastUrl = digest;
  }

  void _recordTargets(Map<String, Object?>? data) {
    final targets = data?['target_identities'];
    if (targets is! Map) return;
    final session = data?['session_id'];
    if (session is String) _targetSession = session;
    // Partial reads keep previously seen controls. The newest 3,000 refs are
    // bounded across documents and sessions; no raw names are retained.
    for (final entry in targets.entries.take(3000)) {
      if (entry.key is String &&
          (entry.key as String).length <= 120 &&
          entry.value is String &&
          RegExp(r'^[a-f0-9]{32}$').hasMatch(entry.value as String)) {
        final key = '$_targetSession/${entry.key}';
        _targetIdentities.remove(key);
        _targetIdentities[key] = entry.value as String;
        if (_targetIdentities.length > 3000) {
          _targetIdentities.remove(_targetIdentities.keys.first);
        }
      }
    }
  }

  String? _effectNotice(
    String name,
    String intent,
    Map<String, Object?>? data,
    Map<String, Object?> args,
    SessionToolOutcome outcome, {
    required bool novelState,
  }) {
    final action = data?['outcome'];
    final refs = action is Map ? action['changed_refs'] : null;
    final signature = outcome == SessionToolOutcome.ok && refs is List
        ? sha256
              .convert(
                utf8.encode(
                  jsonEncode({
                    'identity': intent,
                    'changed_refs':
                        refs.whereType<String>().take(100).toSet().toList()
                          ..sort(),
                    'navigated': action is Map && action['navigated'] == true,
                  }),
                ),
              )
              .toString()
        : null;
    final facts = <String, Object?>{
      'viewport': data?['viewport'],
      'scroll_state': _scrollFingerprint(data?['scroll_state']),
      'count': data?['interactive_node_count'] ?? data?['node_count'],
    };
    Map<String, Object?>? previous;
    for (final entry in _recentEffects.reversed) {
      if (entry.$1 == intent) {
        previous = entry.$3;
        break;
      }
    }
    final forward = previous != null && _forwardMovement(previous, facts, args);
    _recentEffects.add((intent, signature, facts));
    if (_recentEffects.length > 20) _recentEffects.removeAt(0);
    if (signature != null &&
        !novelState &&
        !forward &&
        _recentEffects
                .where((entry) => entry.$1 == intent && entry.$2 == signature)
                .length >=
            5) {
      return 'The repeated $name action has the same effect. If it advances the goal, keep going; otherwise change approach.';
    }
    return null;
  }

  bool _forwardMovement(
    Map<String, Object?> before,
    Map<String, Object?> after,
    Map<String, Object?> args,
  ) {
    bool growing(Object? old, Object? next) =>
        old is num &&
        next is num &&
        old.isFinite &&
        next.isFinite &&
        next > old;
    if (growing(before['count'], after['count'])) return true;
    bool moved(Object? old, Object? next) {
      if (old is Map && next is Map) {
        for (final axis in [
          'scrollX',
          'scrollY',
          'scrollLeft',
          'scrollTop',
          'x',
          'y',
        ]) {
          final backwards =
              args['direction'] == 'up' || args['direction'] == 'left';
          if (backwards
              ? growing(next[axis], old[axis])
              : growing(old[axis], next[axis])) {
            return true;
          }
        }
      }
      if (old is List && next is List && old.length == next.length) {
        for (var i = 0; i < old.length; i++) {
          if (moved(old[i], next[i])) return true;
        }
      }
      return false;
    }

    return moved(before['viewport'], after['viewport']) ||
        moved(before['scroll_state'], after['scroll_state']);
  }

  String? _recordAction(
    String name,
    Map<String, Object?> args,
    Map<String, Object?>? data,
    SessionToolOutcome outcome,
  ) {
    final target = data?['action_target_digest'];
    final intent = _intent(
      name,
      args,
      target is String && RegExp(r'^[a-f0-9]{32}$').hasMatch(target)
          ? target
          : null,
    );
    final digest = _stateDigest(data);
    final revisit = digest == null
        ? _repetitionCount(intent) > 0
        : digest == data?['pre_state_digest'] || _recentStates.contains(digest);
    if (digest != null && outcome == SessionToolOutcome.ok) {
      _recentStates.add(digest);
      if (_recentStates.length > 20) _recentStates.removeAt(0);
    }
    _recentRevisits.add((intent, revisit));
    if (_recentRevisits.length > 20) _recentRevisits.removeAt(0);
    _recentActions.add(intent);
    if (_recentActions.length > 20) _recentActions.removeAt(0);
    final effectNotice = _effectNotice(
      name,
      intent,
      data,
      args,
      outcome,
      novelState: digest != null && !revisit,
    );
    // A revisit nudge precedes refusal. Counts do not depend on argument jitter.
    if (_revisits(intent) >= 4) {
      return 'Browser actions are revisiting recent states. Change strategy or report partial results.';
    }
    if (effectNotice != null) return effectNotice;
    final repeats = _repetitionCount(intent);
    if (repeats == 8 || repeats == 12) {
      return 'You have repeated $name $repeats times. If each repetition makes progress, keep going; otherwise change approach.';
    }
    return null;
  }

  /// Actions compare their own evidence; reads only mark a fresh observation.
  String? record(
    String name,
    Map<String, Object?> args,
    String content,
    SessionToolOutcome outcome, {
    Map<String, Object?> guardData = const {},
  }) {
    final data = browserResultData(content);
    _steps++;
    _nonProgressSteps++;
    final read = isBrowserRead(name, args);
    if (outcome == SessionToolOutcome.ok &&
        (!read ||
            name == 'browser_snapshot' && data?['state_digest'] is String) &&
        args['scope_ref'] == null &&
        args['interactive_only'] != true &&
        (args['offset'] == null || args['offset'] == 0) &&
        args['since_rev'] == null) {
      _recordDocument(data, read: read);
    }
    if (data != null && guardData['interactive_node_count'] is int) {
      data['interactive_node_count'] = guardData['interactive_node_count'];
    }
    final repetitionNotice = isBrowserRead(name, args)
        ? null
        : _recordAction(name, args, data, outcome);
    _recordTargets(guardData);
    if (data?['status'] == 'needs_confirmation' ||
        data?['status'] == 'pending_confirmation') {
      return repetitionNotice;
    }
    if (isBrowserRead(name, args)) {
      if (name != 'browser_checkpoint' &&
          outcome == SessionToolOutcome.ok &&
          data != null) {
        _observedSinceNudge = true;
      }
      return null;
    }
    _observedSinceNudge = false;
    if ((outcome == SessionToolOutcome.unknown ||
            outcome == SessionToolOutcome.cancelled) &&
        browserCanSubmit(name, args)) {
      _unknownEffect = true;
    }
    if (outcome == SessionToolOutcome.error ||
        outcome == SessionToolOutcome.denied) {
      _failures++;
    }
    final action = data?['outcome'];
    final digest = browserPageFingerprint(content, const {});
    // Different action families can return different text budgets. Their
    // shared page/scroll facts are comparable; their content digests are not.
    final identity = digest == null
        ? null
        : sha256
              .convert(
                utf8.encode(
                  jsonEncode(
                    _fingerprintFact({
                      'doc': data?['doc'],
                      'url': data?['url'] ?? data?['final_url'],
                      'tab': data?['active_tab_id'] ?? data?['tab_id'],
                      'tab_count': data?['tab_count'],
                      'viewport': data?['viewport'],
                      'scroll_state': _scrollFingerprint(data?['scroll_state']),
                    }),
                  ),
                ),
              )
              .toString();
    final explicitProgress = data?['progressed'];
    final state = _stateDigest(data);
    final preState = data?['pre_state_digest'];
    final progressed =
        outcome == SessionToolOutcome.ok &&
        (state != null && preState is String
            ? state != preState
            : (explicitProgress == true ||
                  data?['targets_changed'] == true ||
                  action is Map &&
                      (action['navigated'] == true ||
                          action['changed_refs'] is List &&
                              (action['changed_refs'] as List).isNotEmpty) ||
                  explicitProgress == null &&
                      digest != null &&
                      _lastActionPage != null &&
                      (_lastActionName == name && digest != _lastActionPage ||
                          _lastActionIdentity != null &&
                              identity != _lastActionIdentity)));
    if (progressed) {
      _stagnant = 0;
      _failures = 0;
      _nonProgressSteps = 0;
      _intents.clear();
    } else {
      _stagnant++;
    }
    if (digest != null) {
      _lastActionPage = digest;
      _lastActionName = name;
      _lastActionIdentity = identity;
    }
    _intents.add(_intent(name, args));
    if (_intents.length > 20) _intents.removeAt(0);
    if (_unknownEffect) {
      return 'A browser submission is unknown. Do not replay it. Read evidence or ask the user to verify.';
    }
    if (repetitionNotice != null) return repetitionNotice;
    if (_stagnant >= 3 || _failures >= 2) {
      return 'Browser evidence shows no progress. Take a fresh observation and change strategy. Use todo for a long task; report partial results honestly.';
    }
    return null;
  }
}

/// Invalidates dependent browser calls within one model-chosen batch.
class BrowserBatchFence {
  String? _reason;

  /// Safe persisted batch fact used when resuming the exact native wrapper.
  String? get reason => _reason;

  /// Starts a new model step, without clearing the turn's unknown-effect state.
  void begin() => _reason = null;

  /// Skipped calls are explicit transcript results with no claimed effect.
  ToolExecutionOutcome? skip(String name) =>
      !isBrowserTool(name) || _reason == null
      ? null
      : ToolExecutionOutcome(
          content: jsonEncode({
            'status': 'skipped',
            'reason': _reason,
            'recovery':
                'Observe the current browser state on the next turn before choosing dependent calls.',
          }),
          outcome: SessionToolOutcome.cancelled,
          effect: SessionEffect.none,
        );

  /// Page changes and uncertain actions require a fresh model choice.
  void record(
    String name,
    Map<String, Object?> args,
    ToolExecutionOutcome result,
  ) {
    if (!isBrowserTool(name) || _reason != null) return;
    final savedReason = result.display['browserBatchInvalidated'];
    if (savedReason == 'browser_state_changed' ||
        savedReason == 'browser_action_unsettled') {
      _reason = savedReason as String;
      return;
    }
    final data = browserResultData(result.content);
    final action = data?['outcome'];
    if (result.outcome != SessionToolOutcome.ok ||
        result.effect == SessionEffect.unknown ||
        data?['timed_out'] == true ||
        data?['status'] == 'unknown' ||
        data?['status'] == 'needs_confirmation' ||
        data?['status'] == 'pending_confirmation' ||
        data?['status'] == 'dialog_pending' ||
        data?['status'] == 'needs_user' ||
        data?['error_type'] == 'dialog_pending') {
      _reason = 'browser_action_unsettled';
    } else if (const {
          'browser_navigate',
          'browser_back',
          'browser_forward',
          'browser_reload',
          'browser_close',
          'browser_tab_open',
          'browser_tab_switch',
          'browser_tab_close',
          'browser_upload',
        }.contains(name) ||
        name == 'browser_dialog' && args['action'] != 'inspect' ||
        action is Map && action['navigated'] == true ||
        data?['targets_changed'] == true ||
        data?['status'] == 'user_took_over' ||
        data?['tab_changed'] == true ||
        data?['popup_limit'] == 'popup_unsupported' ||
        name == 'browser_tabs' && args['action'] != 'list' ||
        data?['new_tab_ids'] is List &&
            (data!['new_tab_ids'] as List).isNotEmpty ||
        action is Map &&
            action['new_tab_ids'] is List &&
            (action['new_tab_ids'] as List).isNotEmpty) {
      _reason = 'browser_state_changed';
    }
  }
}

Object? _observedRows(Map<String, Object?> data) {
  for (final key in ['projection', 'rows', 'links', 'matches', 'options']) {
    final rows = data[key];
    if (rows is! List) continue;
    return [
      for (final row in rows.take(100))
        if (row is Map)
          {
            for (final field in [
              'id',
              'role',
              'name',
              'text',
              'href',
              'src',
              'value',
              'checked',
              'disabled',
              'selected',
              'label',
              'group',
              'offset',
            ])
              if (row.containsKey(field)) field: row[field],
          },
    ];
  }
  return null;
}

Object? _scrollFingerprint(Object? value) {
  if (value is List) return value.take(200).map(_scrollFingerprint).toList();
  if (value is! Map) return null;
  return {
    for (final key in [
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
      if (value[key] is num || value[key] is bool) key: value[key],
  };
}

Object? _fingerprintFact(Object? value, [int depth = 0]) {
  if (depth > 8) return null;
  if (value is num && !value.isFinite) return null;
  if (value is String) {
    return SensitiveDataRedactor.redactBounded(value, maxChars: 100000);
  }
  if (value is Map) {
    final keys = value.keys.cast<String>().toList()..sort();
    return {
      for (final key in keys.take(100))
        key: _fingerprintFact(value[key], depth + 1),
    };
  }
  if (value is List) {
    return value
        .take(200)
        .map((item) => _fingerprintFact(item, depth + 1))
        .toList();
  }
  return value;
}
