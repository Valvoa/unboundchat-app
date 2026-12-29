// SPDX-License-Identifier: MIT
import 'dart:convert';
import '../contracts/repeated_result_stub.dart';
import 'browser_progress_guard.dart';
import 'package:crypto/crypto.dart';

import '../../../../features/agent/domain/runtime/session_message.dart';
import '../../../../features/workspace/domain/workspace_path.dart';

/// Guidance or a stop decision for one tool call.
class ToolGuardrailDecision {
  const ToolGuardrailDecision({
    this.notice,
    this.blocked = false,
    this.halt = false,
  });
  final String? notice;
  final bool blocked;
  final bool halt;
}

/// Detects repeated calls and failures within one turn.
class ToolCallGuardrailController {
  ToolCallGuardrailController({required this.hardStopEnabled});
  final bool hardStopEnabled;
  final browserProgress = BrowserProgressGuard();
  final browserBatch = BrowserBatchFence();
  final Map<String, int> _attachmentFailures = {};
  String? _attachmentStop;
  final Map<String, int> _failures = {};
  final Map<String, int> _sameToolFailures = {};
  final Set<String> _progressSinceFailure = {};
  final Map<String, (String, int)> _readResults = {};
  String? _lastSignature;
  String? _lastResultHash;
  String? _firstResultCallId;
  int _identicalStreak = 0;
  int _delegateCount = 0;
  final List<(String, String, bool)> _history = [];
  bool halted = false;
  int _browserRefusals = 0;
  final Map<String, int> _browserRefusedIntents = {};

  static const _boundedDocumentNames = {'pdf_read', 'ocr_extract'};

  static const idempotentNames = {
    'read_file',
    'search_files',
    'web_extract',
    'session_search',
    'skill_view',
    'skills_list',
    'browser_snapshot',
    'browser_console',
    'browser_get_images',
  };
  static const failureTolerantNames = {
    'terminal',
    'execute_code',
    'process_manage',
    'process',
    'browser_navigate',
    'web_extract',
  };
  static const progressResetNames = {
    'write_file',
    'patch',
    'terminal',
    'execute_code',
    'browser_click',
    'browser_type',
    'browser_press',
    'browser_navigate',
    'process_manage',
    'process',
    'delegate_task',
    'send_message',
    'send_notification',
    'cronjob',
    'cronjob_manage',
    'todo',
    'todo_list',
    'memory',
    'skill_manage',
  };

  String _signature(String name, Map<String, Object?> args) {
    Object? canonical(Object? value) {
      if (value is Map) {
        final keys = value.keys.cast<String>().toList()..sort();
        return {for (final key in keys) key: canonical(value[key])};
      }
      if (value is List) return value.map(canonical).toList();
      return value;
    }

    return '$name:${sha256.convert(utf8.encode(jsonEncode(canonical(args))))}';
  }

  ToolGuardrailDecision beforeCall(String name, Map<String, Object?> args) {
    if (_attachmentStop != null) {
      return ToolGuardrailDecision(
        notice: _attachmentStop,
        blocked: true,
        halt: true,
      );
    }
    final signature = _signature(name, args);
    if ((hardStopEnabled ||
            isBrowserTool(name) ||
            _boundedDocumentNames.contains(name)) &&
        (_boundedDocumentNames.contains(name) ||
            !_progressSinceFailure.contains(signature)) &&
        (_failures[signature] ?? 0) >= 5) {
      return _stopIdenticalFailure(name);
    }
    if (isBrowserTool(name)) {
      final identity = browserProgress.actionIdentity(name, args);
      final notice = browserProgress.refusal(name, args);
      if (notice != null) {
        _browserRefusals++;
        final retries = (_browserRefusedIntents.remove(identity) ?? 0) + 1;
        _browserRefusedIntents[identity] = retries;
        if (_browserRefusedIntents.length > 20) {
          _browserRefusedIntents.remove(_browserRefusedIntents.keys.first);
        }
        if (hardStopEnabled && (_browserRefusals >= 5 || retries >= 5) ||
            !hardStopEnabled &&
                (_failures[signature] ?? 0) > 0 &&
                (_failures[signature]! + retries) >= 5) {
          halted = true;
        }
        return ToolGuardrailDecision(
          blocked: true,
          notice: notice,
          halt: halted,
        );
      }
      _browserRefusals = 0;
      _browserRefusedIntents.remove(identity);
    }
    if (name == 'delegate_task') {
      final tasks = args['tasks'];
      final requested = tasks is List
          ? tasks.length
          : args['goal'] is String
          ? 1
          : 0;
      final remaining = 50 - _delegateCount;
      if (requested > remaining) {
        return ToolGuardrailDecision(
          notice:
              'Blocked delegate_task: refused $requested requested children; '
              '$remaining of the 50-child turn allowance remain.',
          blocked: true,
        );
      }
      _delegateCount += requested;
    }
    if (!hardStopEnabled) return const ToolGuardrailDecision();
    if ((_readResults[signature]?.$2 ?? 0) >= 5) {
      halted = true;
      return ToolGuardrailDecision(
        notice:
            'Blocked $name: this read-only call returned the same result 5 times. Stop repeating it unchanged; use the result already provided or try a different query.',
        blocked: true,
        halt: true,
      );
    }
    return const ToolGuardrailDecision();
  }

  /// Refusals have no dispatch, but still consume the identical-failure budget.
  ToolGuardrailDecision recordRefusedCall(
    String name,
    Map<String, Object?> args,
    String reason,
  ) {
    final decision = _afterGeneralCall(
      name,
      args,
      ToolExecutionOutcomeView(reason, SessionToolOutcome.error),
    );
    if ((_failures[_signature(name, args)] ?? 0) >= 5) {
      return _stopIdenticalFailure(name);
    }
    return decision;
  }

  ToolGuardrailDecision _stopIdenticalFailure(String name) {
    halted = true;
    return ToolGuardrailDecision(
      notice:
          'Blocked $name: the same tool call failed 5 times with identical arguments. Stop retrying it unchanged; change strategy or explain the blocker.',
      blocked: true,
      halt: true,
    );
  }

  ToolGuardrailDecision afterCall(
    String name,
    Map<String, Object?> args,
    ToolExecutionOutcomeView result,
  ) {
    final browser = isBrowserTool(name);
    final browserNotice = browser
        ? browserProgress.record(
            name,
            args,
            result.content,
            result.outcome,
            guardData: result.browserGuard,
          )
        : null;
    final general = _afterGeneralCall(name, args, result);
    return browser
        ? ToolGuardrailDecision(
            notice: browserNotice ?? general.notice,
            halt: general.halt,
          )
        : general;
  }

  ToolGuardrailDecision _afterGeneralCall(
    String name,
    Map<String, Object?> args,
    ToolExecutionOutcomeView result,
  ) {
    final attachment = _recordAttachment(name, args, result);
    if (attachment != null) return attachment;
    final signature = _signature(name, args);
    if (result.failed) {
      if (_progressSinceFailure.remove(signature) &&
          !_boundedDocumentNames.contains(name)) {
        _failures.remove(signature);
      }
      final count = _failures.update(
        signature,
        (n) => n + 1,
        ifAbsent: () => 1,
      );
      final sameCount = _sameToolFailures.update(
        name,
        (n) => n + 1,
        ifAbsent: () => 1,
      );
      if ((hardStopEnabled || _boundedDocumentNames.contains(name)) &&
          !failureTolerantNames.contains(name) &&
          sameCount >= 8) {
        halted = true;
        return ToolGuardrailDecision(
          notice:
              'Stopped $name: it failed $sameCount times this turn. Stop retrying the same failing tool path and choose a different approach.',
          halt: true,
        );
      }
      if (_boundedDocumentNames.contains(name) && count >= 5) {
        return _stopIdenticalFailure(name);
      }
      if (count >= 2) {
        return ToolGuardrailDecision(
          notice:
              '$name has failed $count times with identical arguments. This looks like a loop; inspect the error and change strategy instead of retrying it unchanged.',
        );
      }
      if (sameCount >= 3) {
        return ToolGuardrailDecision(
          notice:
              '$name has failed $sameCount times this turn. Change approach before retrying.',
        );
      }
      return const ToolGuardrailDecision();
    }
    _failures.remove(signature);
    _sameToolFailures.remove(name);
    if (progressResetNames.contains(name)) {
      _progressSinceFailure.addAll(_failures.keys);
      _sameToolFailures.removeWhere(
        (tool, count) => !_boundedDocumentNames.contains(tool),
      );
    }
    if (!idempotentNames.contains(name)) return const ToolGuardrailDecision();
    final digest = sha256.convert(utf8.encode(result.content)).toString();
    final previous = _readResults[signature];
    final count = previous?.$1 == digest ? previous!.$2 + 1 : 1;
    _readResults[signature] = (digest, count);
    if (count >= 2) {
      return ToolGuardrailDecision(
        notice:
            '$name returned the same result $count times. Use the result already provided or change the query instead of repeating it unchanged.',
      );
    }
    return const ToolGuardrailDecision();
  }

  // Keep one budget for the source, even when the model changes tools or
  // options. Successful bookkeeping/code dispatch is not proof of a read.
  ToolGuardrailDecision? _recordAttachment(
    String name,
    Map<String, Object?> args,
    ToolExecutionOutcomeView result,
  ) {
    if (!const {
      'pdf_read',
      'ocr_extract',
      'vision_analyze',
      'read_file',
      'execute_code',
      'web_extract',
    }.contains(name)) {
      return null;
    }
    final paths = <String>{};
    for (final key in ['path', 'url', 'image_url']) {
      final raw = args[key];
      if (raw is String) {
        final path = raw.startsWith('file://') ? raw.substring(7) : raw;
        final attachment = _attachmentPath(path);
        if (attachment != null) paths.add(attachment);
      }
    }
    if (name == 'execute_code' && args['code'] is String) {
      // Only literal workspace handles identify an attachment. Never derive
      // identity from the whole program, result body, question or prompt.
      final literals = RegExp(r"""['"](/(?:chat|project)/[^'"\r\n]+)['"]""");
      for (final match in literals.allMatches(args['code'] as String)) {
        final path = match[1]!;
        final attachment = _attachmentPath(path);
        if (attachment != null) paths.add(attachment);
      }
    }
    if (paths.isEmpty) return null;
    Map? data;
    try {
      final decoded = jsonDecode(result.content);
      if (decoded is Map) data = decoded;
      // log-hygiene: ignore Plain tool errors remain visible in the round executor's model result and count by their typed outcome.
    } on FormatException {
      // Plain tool failures are still counted using their typed outcome.
      data = null;
    }
    final pages = data?['pages'];
    final empty =
        pages is List &&
        pages.isNotEmpty &&
        pages.every(
          (row) => row is Map && row['status'] == 'no_extractable_text',
        );
    final text = data?['text'];
    final tables = data?['tables'];
    final charts = data?['charts'];
    final ocrStructures =
        name == 'ocr_extract' &&
        (tables is List && tables.isNotEmpty ||
            charts is List && charts.isNotEmpty);
    final emptyOcr =
        name == 'ocr_extract' &&
        data?['ocr_status'] == 'extracted' &&
        text is String &&
        text.trim().isEmpty &&
        !ocrStructures;
    final failed =
        result.failed ||
        result.outcome == SessionToolOutcome.ok &&
            (data?['ok'] == false || empty || emptyOcr);
    final images = data?['image_paths'];
    final readable =
        result.outcome == SessionToolOutcome.ok &&
        !failed &&
        (name == 'ocr_extract' ||
            name == 'pdf_read' ||
            name == 'vision_analyze') &&
        (ocrStructures ||
            (name == 'vision_analyze' && images is List && images.isNotEmpty) ||
            (text is String && text.trim().isNotEmpty) ||
            (pages is List &&
                pages.any(
                  (row) =>
                      row is Map &&
                      row['text'] is String &&
                      (row['text'] as String).trim().isNotEmpty,
                )));
    for (final path in paths) {
      if (readable) _attachmentFailures.remove(path);
      if (!failed) continue;
      final count = _attachmentFailures.update(
        path,
        (n) => n + 1,
        ifAbsent: () => 1,
      );
      if (count < 3) continue;
      halted = true;
      _attachmentStop =
          'Stopped reading this attachment after 3 attempts '
          'returned no readable content across tools. Explain the blocker '
          'to the user; do not keep trying code, image or browser paths.';
      return ToolGuardrailDecision(notice: _attachmentStop, halt: true);
    }
    return null;
  }

  static String? _attachmentPath(String raw) {
    if (raw.contains('://')) return null;
    final path = WorkspacePath.tryParse(raw);
    if (path == null ||
        path.mount == WorkspaceMount.home ||
        !RegExp(
          r'\.(pdf|png|jpe?g|webp|gif|bmp|tiff?)$',
          caseSensitive: false,
        ).hasMatch(path.name)) {
      return null;
    }
    return path.display;
  }

  ({String? notice, String? stub}) observeCall(
    String name,
    Map<String, Object?> args,
    String content,
    String callId, {
    required bool failed,
  }) {
    final signature = _signature(name, args);
    final digest = sha256.convert(utf8.encode(content)).toString();
    if (_lastSignature == signature && _lastResultHash == digest) {
      _identicalStreak++;
    } else {
      _identicalStreak = 1;
      _firstResultCallId = callId;
    }
    _lastSignature = signature;
    _lastResultHash = digest;
    final repeatable =
        name == 'process_manage' ||
        name.endsWith('_poll') ||
        name.endsWith('_get_result');
    _history.add((signature, digest, repeatable));
    if (_history.length > 64) _history.removeAt(0);
    final cycle = _detectCycle();
    if (hardStopEnabled && _identicalStreak >= 5 && name != 'process_manage') {
      halted = true;
    }
    if (hardStopEnabled && cycle != null && cycle.$2 >= 5) halted = true;
    if (isBrowserTool(name)) return (notice: null, stub: null);
    return (
      notice: _identicalStreak >= 3 && name != 'process_manage'
          ? '[note: this is the ${_identicalStreak}th consecutive identical call to $name with identical arguments returning the same result. Do not repeat it — change arguments, use a different tool, or proceed with what you have.]'
          : cycle == null
          ? null
          : '[note: the last ${cycle.$2} rounds repeated the same cycle of ${cycle.$1} tool calls (ending with $name) with identical arguments and identical results. Do not repeat the batch — change arguments, use a different tool, or proceed with what you have.]',
      stub: _identicalStreak >= 2 && !failed && content.length >= 512
          ? repeatedResultStub('$_firstResultCallId')
          : null,
    );
  }

  (int, int)? _detectCycle() {
    for (var period = 2; period <= 4; period++) {
      if (_history.length < period * 3) continue;
      var laps = 1;
      while (_history.length >= period * (laps + 1)) {
        final start = _history.length - period * (laps + 1);
        final tail = _history.length - period;
        if (!List.generate(period, (i) => i).every(
          (i) =>
              _history[start + i].$1 == _history[tail + i].$1 &&
              _history[start + i].$2 == _history[tail + i].$2,
        )) {
          break;
        }
        laps++;
      }
      if (laps < 3) continue;
      final tail = _history.skip(_history.length - period);
      if (tail.every((entry) => entry.$3)) continue;
      return (period, laps);
    }
    return null;
  }
}

/// The result fields the loop guard needs after a tool finishes.
class ToolExecutionOutcomeView {
  const ToolExecutionOutcomeView(
    this.content,
    this.outcome, {
    this.browserGuard = const {},
  });
  final Map<String, Object?> browserGuard;
  final String content;
  final SessionToolOutcome outcome;
  bool get failed => outcome == SessionToolOutcome.error;
}
