// SPDX-License-Identifier: MIT
part of '../app_logger.dart';

/// Parses and projects privacy-safe support log metadata.
abstract final class SupportLogProjection {
  static final _supportEntryPattern = RegExp(
    r'^\[(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}\.\d{3}'
    r'(?:[+-]\d{2}:\d{2})?)\]\s+'
    r'(DEBUG|INFO|WARNING|ERROR)\s+(?:\[([A-Z]+)\]\s+)?',
  );
  static final _supportErrorTypePattern = RegExp(
    r'^\s+Error type:\s+(_?[A-Za-z][A-Za-z0-9_.$<>]{0,79})\s*$',
  );
  static final _supportRecoveryEntryPattern = RegExp(
    r'^\[(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}\.\d{3}'
    r'(?:[+-]\d{2}:\d{2})?)\]\s+'
    r'(INFO|ERROR)\s+\[RECOVERY\]\s+'
    r'operation=([a-z0-9_]{1,64})\s+'
    r'stage=([a-z0-9_]{1,64})\s+'
    r'status=([a-z_]{1,16})\s+'
    r'elapsedMs=(\d{1,12})'
    r'(?:\s+count=(\d{1,12}))?'
    r'(?:\s+errorCode=([A-Za-z0-9_.-]{1,80}))?$',
  );
  static final _supportSyncEntryPattern = RegExp(
    r'^\[(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}\.\d{3}'
    r'(?:[+-]\d{2}:\d{2})?)\]\s+'
    r'(INFO|ERROR)\s+\[SYNC\]\s+'
    r'operation=([a-z0-9_]{1,64})\s+'
    r'stage=([a-z0-9_]{1,64})\s+'
    r'status=([a-z_]{1,16})\s+'
    r'elapsedMs=(\d{1,12})\s+'
    r'completed=(\d{1,12})\s+'
    r'total=(\d{1,12})\s+'
    r'failed=(\d{1,12})'
    r'(?:\s+errorCode=([A-Za-z0-9_.-]{1,80}))?$',
  );
  // add_auto is a registered subsystem with an underscore in its stable id.
  // Admit it explicitly without admitting arbitrary underscore-bearing prefixes.
  static final _supportEventEntryPattern = RegExp(
    r'^\[(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}\.\d{3}'
    r'(?:[+-]\d{2}:\d{2})?)\]\s+'
    r'(DEBUG|INFO|WARNING|ERROR)\s+\[([A-Z]+)\]\s+'
    r'event=((?:add_auto|[a-z]{2,16})\.[a-z][a-z0-9_]{0,63}\.'
    r'[a-z][a-z0-9_]{0,23})'
    '((?:\\s+${AppLogger._structuredEventFieldPattern})*)\$',
  );
  static final _supportEventCandidatePattern = RegExp(
    r'^\[\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}\.\d{3}'
    r'(?:[+-]\d{2}:\d{2})?\]\s+'
    r'(?:DEBUG|INFO|WARNING|ERROR)\s+\[[A-Z]+\]\s+event=',
  );
  static final _supportEventFieldTailPattern = RegExp(
    '^(?:\\s+${AppLogger._structuredEventFieldPattern})*\$',
  );
  static final _agentSessionFieldPattern = RegExp(
    r'(?:^|,\s)([A-Za-z][A-Za-z0-9]*)=([^\s]+?)'
    r'(?=,\s[A-Za-z][A-Za-z0-9]*=|$)',
  );
  static final _agentSessionStructuredEventPattern = RegExp(
    r'^event=(agent\.[a-z][a-z0-9_]{0,63}\.'
    r'[a-z][a-z0-9_]{0,23})'
    r'((?:\s+[a-z][A-Za-z0-9]{0,31}=[A-Za-z0-9_.+-]{1,80})*)$',
  );
  static final _agentSessionStructuredFieldPattern = RegExp(
    r'\s+([a-z][A-Za-z0-9]{0,31})=([A-Za-z0-9_.+-]{1,80})',
  );
  static final _agentSessionArgumentKeyPattern = RegExp(r'^argKey(\d+)$');
  static final _agentSessionValuePattern = RegExp(r'^[A-Za-z0-9_.:,-]{1,256}$');
  static final _trailingCommaPattern = RegExp(r',$');
  static const _agentSessionEvents = {
    'Capability start',
    'Capability waiting for confirmation',
    'Capability denied',
    'Capability finish',
    'Capability failed',
    'Orchestrator run failed',
  };
  static const _agentSessionStructuredLabels = {
    'agent.capability_execution.started': 'Capability start',
    'agent.capability_execution.ok': 'Capability finish',
    'agent.capability_execution.failed': 'Capability failed',
    'agent.orchestrator_run.failed': 'Orchestrator run failed',
  };
  static const _supportCategories = {
    'GENERAL',
    'API',
    'MODEL',
    'CHAT',
    'AUTH',
    'STORAGE',
    'UI',
    'PERFORMANCE',
    'SYNC',
    'BACKUP',
    'AGENT',
    'TOOLS',
  };

  static String formatAgentSessionMetadata(
    String levelName,
    String message, {
    Object? error,
    required Set<String> agentSessionFields,
  }) {
    final timestamp = _formatLogTimestamp(DateTime.now());
    final structuredMatch = _agentSessionStructuredEventPattern.firstMatch(
      message,
    );
    if (structuredMatch != null) {
      final eventId = structuredMatch.group(1)!;
      final fields = <String>[];
      final argumentKeys = <int, String>{};
      for (final match in _agentSessionStructuredFieldPattern.allMatches(
        structuredMatch.group(2)!,
      )) {
        final key = match.group(1)!;
        final argumentKeyMatch = _agentSessionArgumentKeyPattern.firstMatch(
          key,
        );
        if (agentSessionFields.contains('argKeys') &&
            argumentKeyMatch != null) {
          argumentKeys[int.parse(argumentKeyMatch.group(1)!)] = match.group(2)!;
          continue;
        }
        if (agentSessionFields.contains(key)) {
          final value = match.group(2)!;
          fields.add('$key=$value');
        }
      }
      if (argumentKeys.isNotEmpty) {
        final orderedKeys = argumentKeys.entries.toList()
          ..sort((left, right) => left.key.compareTo(right.key));
        fields.add(
          'argKeys=${orderedKeys.map((entry) => entry.value).join(',')}',
        );
      }
      final label = _agentSessionStructuredLabels[eventId] ?? 'Agent event';
      final fieldSuffix = fields.isEmpty ? '' : ' ${fields.join(' ')}';
      return '[$timestamp] ${levelName.toUpperCase().padRight(7)} '
          '[AGENT] $label event=$eventId$fieldSuffix';
    }
    final separatorIndex = message.indexOf(':');
    final candidateEvent = separatorIndex < 0
        ? message
        : message.substring(0, separatorIndex);
    final event = _agentSessionEvents.contains(candidateEvent)
        ? candidateEvent
        : 'Agent event';
    final fields = <String>[];
    if (separatorIndex >= 0) {
      // `: ` after the event name leaves a leading space, and the field
      // pattern anchors the first pair on `^` — without the trim the first
      // field (conventionally `name`) can never match.
      final payload = message.substring(separatorIndex + 1).trim();
      for (final match in _agentSessionFieldPattern.allMatches(payload)) {
        final key = match.group(1)!;
        final value = match.group(2)!.replaceFirst(_trailingCommaPattern, '');
        if (agentSessionFields.contains(key) &&
            _agentSessionValuePattern.hasMatch(value)) {
          fields.add('$key=$value');
        }
      }
    }
    final safeErrorType = error == null
        ? null
        : supportErrorTypes.contains(error.runtimeType.toString())
        ? error.runtimeType.toString()
        : null;
    final fieldSuffix = fields.isEmpty ? '' : ': ${fields.join(', ')}';
    final errorSuffix = safeErrorType == null
        ? ''
        : '\n  Error type: $safeErrorType';
    return '[$timestamp] ${levelName.toUpperCase().padRight(7)} '
        '[AGENT] $event$fieldSuffix$errorSuffix';
  }

  /// Project local logs to the finite metadata schema permitted to leave the
  /// device in support submissions or manual exports.
  ///
  /// Free-form messages, stack frames, paths, identifiers, and malformed rows
  /// are intentionally omitted rather than redacted heuristically.
  static String project(String content) {
    final projected = <String>[];
    String? currentEntry;

    void flushCurrentEntry() {
      final entry = currentEntry;
      if (entry != null) projected.add(entry);
      currentEntry = null;
    }

    for (final line in const LineSplitter().convert(content)) {
      final eventMatch = _supportEventEntryPattern.firstMatch(line);
      if (eventMatch != null) {
        flushCurrentEntry();
        final fieldTail = eventMatch.group(5)!;
        // Wholesale projection is safe for structured events because
        // LogValue is the only producer and every encoded value is therefore
        // within the field-specific grammar. It is not safe for the older
        // _agentSessionFieldPattern path, whose values begin as free text.
        // Re-validation remains a backstop against hand-written log lines.
        if (_supportEventFieldTailPattern.hasMatch(fieldTail)) {
          final category = eventMatch.group(3)!;
          projected.add(
            '[${eventMatch.group(1)}] ${eventMatch.group(2)}'
            '${_supportCategories.contains(category) ? ' [$category]' : ''} '
            'event=${eventMatch.group(4)}$fieldTail',
          );
        }
        continue;
      }
      if (_supportEventCandidatePattern.hasMatch(line)) {
        flushCurrentEntry();
        continue;
      }
      final syncMatch = _supportSyncEntryPattern.firstMatch(line);
      if (syncMatch != null) {
        flushCurrentEntry();
        final errorCode = syncMatch.group(10);
        projected.add(
          '[${syncMatch.group(1)}] ${syncMatch.group(2)} '
          '[SYNC] operation=${syncMatch.group(3)} '
          'stage=${syncMatch.group(4)} '
          'status=${syncMatch.group(5)} '
          'elapsedMs=${syncMatch.group(6)} '
          'completed=${syncMatch.group(7)} '
          'total=${syncMatch.group(8)} '
          'failed=${syncMatch.group(9)}'
          '${errorCode == null ? '' : ' errorCode=$errorCode'}',
        );
        continue;
      }
      final recoveryMatch = _supportRecoveryEntryPattern.firstMatch(line);
      if (recoveryMatch != null) {
        flushCurrentEntry();
        final count = recoveryMatch.group(7);
        final errorCode = recoveryMatch.group(8);
        projected.add(
          '[${recoveryMatch.group(1)}] ${recoveryMatch.group(2)} '
          '[RECOVERY] operation=${recoveryMatch.group(3)} '
          'stage=${recoveryMatch.group(4)} '
          'status=${recoveryMatch.group(5)} '
          'elapsedMs=${recoveryMatch.group(6)}'
          '${count == null ? '' : ' count=$count'}'
          '${errorCode == null ? '' : ' errorCode=$errorCode'}',
        );
        continue;
      }
      final entryMatch = _supportEntryPattern.firstMatch(line);
      if (entryMatch != null) {
        flushCurrentEntry();
        final category = entryMatch.group(3);
        currentEntry =
            '[${entryMatch.group(1)}] ${entryMatch.group(2)}'
            '${category != null && _supportCategories.contains(category) ? ' [$category]' : ''}';
        continue;
      }

      final errorMatch = _supportErrorTypePattern.firstMatch(line);
      if (currentEntry != null && errorMatch != null) {
        final errorType = errorMatch.group(1)!;
        currentEntry =
            '$currentEntry errorType='
            '${supportErrorTypes.contains(errorType) ? errorType : 'ApplicationError'}';
      }
    }
    flushCurrentEntry();

    return projected.isEmpty
        ? 'No diagnostic metadata available'
        : projected.join('\n');
  }
}

/// Format one durable log entry.
///
/// Privacy boundary: every free-text channel (message, stack frames) is
/// redacted through [SensitiveDataRedactor] *at write time* and hard-bounded,
/// so a credential cannot reach the file at rest — the log is only
/// `chmod 600` on Linux/macOS. An error contributes its type and the
/// content-free fields of [_allowedErrorDetail], never its own text: a
/// message, details, request or wrapped error can carry user input that no
/// redactor recognises. Call sites remain responsible for never passing user
/// content in the message; that rule is enforced separately by the
/// log-hygiene gate.
///
/// The layout deliberately keeps the historical prefix
/// `[ts] LEVEL [CATEGORY]` and the `  Error type:` continuation, so
/// [AppLogger.projectSupportLogMetadata] and [LogCleanupService] continue to
/// recognize entries without any prefix or timestamp migration.
String _formatEntry(
  LogLevel level,
  String message, {
  LogCategory? category,
  Object? error,
  StackTrace? stackTrace,
  String? sessionId,
  String? Function(String?) formatStack = _formatStackFrames,
}) {
  final timestamp = _formatLogTimestamp(DateTime.now());
  final levelValue = level.name.toUpperCase().padRight(7);
  final categoryValue = category == null
      ? ''
      : '[${category.name.toUpperCase()}] ';
  final buffer = StringBuffer('[$timestamp] $levelValue $categoryValue')
    ..write(_boundedText(message, AppLogger._maxMessageChars));
  if (sessionId != null) buffer.write(' session=$sessionId');

  if (error != null) {
    if (error is FormatException) {
      buffer.write('\n  Error type: FormatException');
      // The exception's message and source can contain the rejected input.
      final offset = error.offset;
      if (offset != null) buffer.write('\n  Error: offset $offset');
    } else {
      buffer.write('\n  Error type: ${error.runtimeType}');
      final detail = _allowedErrorDetail(error);
      if (detail != null) buffer.write('\n  Error: $detail');
    }
  }

  final frames = formatStack(stackTrace?.toString());
  if (frames != null) buffer.write('\n  Stack: $frames');

  return buffer.toString();
}

final _platformErrorCodePattern = RegExp(r'^[A-Za-z0-9_.-]{1,64}$');

/// The typed, content-free fields an error may add after its type.
///
/// Everything else on these objects, and every other error's `toString()`,
/// stays out of the entry.
String? _allowedErrorDetail(Object error) {
  if (error is PlatformException) {
    final code = error.code;
    // A plugin chooses the code, so a token-shaped one must still pass the
    // write-time redactor.
    if (_platformErrorCodePattern.hasMatch(code) &&
        SensitiveDataRedactor.redact(code) == code) {
      return 'code=$code';
    }
    return null;
  }
  if (error is DioException) {
    final statusCode = error.response?.statusCode;
    return 'type=${error.type.name}'
        '${statusCode == null ? '' : ' statusCode=$statusCode'}';
  }
  return null;
}

// Bound only the typed event producer. Legacy/forged messages still pass
// through free-text redaction and the metadata projector stays strict.
String _boundedStructuredMessage(List<String> parts) {
  final message = parts.join(' ');
  if (message.length <= AppLogger._maxMessageChars) return message;
  final retained = <String>[parts.first];
  final priority = parts
      .skip(1)
      .where((p) => p.startsWith('errorCode=') || p.startsWith('errorType='));
  retained.addAll(priority);
  // Reserve enough space for a grammatical omission counter.
  var length = retained.join(' ').length + ' fieldsDropped=9999999999'.length;
  var dropped = 0;
  for (final field in parts.skip(1)) {
    if (field.startsWith('errorCode=') || field.startsWith('errorType=')) {
      continue;
    }
    if (length + field.length + 1 <= AppLogger._maxMessageChars &&
        !field.startsWith('fieldsDropped=')) {
      retained.add(field);
      length += field.length + 1;
    } else {
      dropped++;
    }
  }
  retained.add('fieldsDropped=$dropped');
  return retained.join(' ');
}

/// Redact, flatten to a single line, and bound a free-text field.
///
/// Flattening matters: the persisted format is line-oriented, and an embedded
/// newline would forge what looks like a new entry to every downstream parser.
String _boundedText(String value, int maxChars) {
  final redactionMaxChars =
      maxChars + SensitiveDataRedactor.boundedRedactionSafetyMargin;
  final inputWasBounded = value.length > redactionMaxChars;
  final redacted = SensitiveDataRedactor.redactBounded(
    value,
    maxChars: redactionMaxChars,
  ).replaceAll(RegExp(r'\s*[\r\n]+\s*'), ' ').trim();
  if (redacted.length <= maxChars && !inputWasBounded) return redacted;
  final retained = redacted.length <= maxChars
      ? redacted
      : redacted.substring(0, maxChars);
  // Once the input is capped, its exact post-redaction length is intentionally
  // unavailable; report the raw characters omitted from the retained field.
  final dropped = inputWasBounded
      ? value.length - retained.length
      : redacted.length - retained.length;
  return '$retained ...(truncated $dropped chars)';
}

@visibleForTesting
String boundedLogTextForTesting(String value, int maxChars) =>
    _boundedText(value, maxChars);

const _asyncSuspension = '<asynchronous suspension>';
const _aotDivider =
    '*** *** *** *** *** *** *** *** *** *** *** *** *** *** *** ***';
const _hex = r'[0-9a-fA-F]+';
const _sourceCoordinates = r':[0-9]+(?::[0-9]+)?';
const _nativePathPrefix = r'(?:[A-Za-z]:[\\/]|[\\/]|\.{1,2}[\\/])';
const _maxStackClassificationChars = 4096;
const _unknownNativeLocation = '<unknown>';

// The VM prefixes constructors with "new " and numbers unnamed extensions.
const _vmFrameMember =
    r'(?:new |_extension#[0-9]+\.)?'
    r'(?:[\p{L}\p{N}_.$:|&^%~+*/=!?<>@\[\]-]|'
    r'<anonymous closure(?: @(?:[0-9]+|no position))?>)+';

// VM locations may omit the column, or both coordinates for async frames.
final _vmStackFrame = RegExp(
  r'^#[0-9]+ +'
  '$_vmFrameMember \\('
  r'(?:(?:(?:dart:|package:|file://(?:/[A-Za-z]:/)?|'
  r'https?://[^/():\s]+(?::[0-9]+)?/)'
  r'[^\s():]+|'
  '$_nativePathPrefix'
  r'[^():\r\n]+|[^\s():]+\.dart)'
  '(?:$_sourceCoordinates)?'
  r'|[^\s():]+'
  '$_sourceCoordinates'
  r')\)$',
  unicode: true,
);

// The VM may emit a virtual address, a deferred loading unit, and location
// information from the snapshot's dynamic symbol or library.
const _aotAddress = '#[0-9]+ abs $_hex(?: unit [0-9]+)?(?: virt $_hex)?';
final _aotStackAddress = RegExp(
  '^$_aotAddress'
  r'(?= |$)',
);
final _aotStackLocation = RegExp(
  r'^(?:[A-Za-z_.$][A-Za-z0-9_.$@]*\+(?:0x)?'
  '$_hex|$_unknownNativeLocation|$_nativePathPrefix'
  r'[^\s()]+)$',
);
// Match the address fields of native_stack_traces 0.6.1's _traceLineRE.
// firstMatch accepts a logging prefix and leaves the location opaque.
final _decoderStackFrame = RegExp(
  r'(?<address>#\d+ abs [\da-f]+(?: unit \d+)?(?: virt [\da-f]+)?)'
  r' (?<location>.*)$',
);
// Allow spaces and parentheses in rooted library paths with a recognised
// filename ending, including extensionless Apple framework executables.
const _snapshotPathComponent = r'[\p{L}\p{M}\p{N}_.() +@-]';
final _snapshotLibraryPath = RegExp(
  '^$_nativePathPrefix(?:$_snapshotPathComponent+[\\\\/])*'
  '(?:$_snapshotPathComponent+'
  r'\.(?:so(?:\.\d+)*|dll|dylib|bundle|aot|snapshot|exe)'
  '|(?<framework>$_snapshotPathComponent+)'
  r'\.framework[\\/]\k<framework>)$',
  unicode: true,
  caseSensitive: false,
);
final _persistedAotPathPrefix = RegExp(
  '^(?:  Stack: | {9})$_aotAddress (?=$_nativePathPrefix)',
);
const _truncationReceipt = r' \.\.\.\(truncated [0-9]+ chars\)';
// A persisted VM frame with a native location ends with its closing
// parenthesis, or with the write-time truncation receipt when the bounded row
// was cut, possibly inside the native prefix. Any other location, or a cut
// inside the member (or its closure name), leaves the terminal group empty.
// dotAll: a native location may hold U+2028 or U+2029.
final _persistedVmFrame = RegExp(
  '^((?:  Stack: | {9})#[0-9]+ +$_vmFrameMember'
  '(?: \\(|(?=(?: [^()]*)?$_truncationReceipt\$)))'
  '(?:(?:$_nativePathPrefix.*?|(?:[A-Za-z]:?|\\.{1,2})'
  '(?=$_truncationReceipt))(\\)|$_truncationReceipt)|.*)\$',
  unicode: true,
  dotAll: true,
);
// The member grammar admits ':' and '/', and the general export rule keeps a
// rooted path that follows ':'.
final _memberRootedPath = RegExp(r'(?<=:)(?:[A-Za-z]:|\.{1,2}|~)?/\S+');
final _aotStackHeader = RegExp(
  r'^(?:pid: [0-9]+, tid: [0-9]+, name [A-Za-z0-9_.-]+'
  r'|os: (?:android|fuchsia|ios|linux|macos|windows) '
  r'arch: (?:arm|arm64|ia32|riscv32|riscv64|x64) '
  r'comp: (?:yes|no) sim: (?:yes|no)'
  "|build_id: '$_hex'"
  '|isolate_dso_base: $_hex, vm_dso_base: $_hex'
  '|isolate_instructions: $_hex, vm_instructions: $_hex'
  "|loading_unit: [0-9]+(?:, build_id: '$_hex')?, "
  'dso_base: $_hex, instructions: $_hex'
  r')$',
);

({String text, bool redact})? _classifyNativeStackLine(
  String line, {
  required bool hasTrailingSpace,
}) {
  if (line == _asyncSuspension ||
      line == _aotDivider ||
      _vmStackFrame.hasMatch(line) ||
      _aotStackHeader.hasMatch(line)) {
    return (text: line, redact: true);
  }

  final address = _aotStackAddress.matchAsPrefix(line);
  if (address != null) {
    final end = address.end;
    if (end > AppLogger._maxMessageChars) return null;
    if (end == line.length) {
      // The decoder reads an empty location only after an address it parses
      // whole; other casing leaves part of the address as its location.
      final decoded = hasTrailingSpace
          ? _decoderStackFrame.firstMatch('$line ')?.namedGroup('address')
          : null;
      if (decoded != address[0]) return (text: line, redact: true);
    } else {
      final location = line.substring(end + 1);
      if (_aotStackLocation.hasMatch(location) ||
          _snapshotLibraryPath.hasMatch(location)) {
        return (text: line, redact: true);
      }
    }
    return _opaqueNativeStackLine(address[0]!);
  }

  final decoderAddress = _decoderStackFrame
      .firstMatch(hasTrailingSpace ? '$line ' : line)
      ?.namedGroup('address');
  return decoderAddress == null ? null : _opaqueNativeStackLine(decoderAddress);
}

({String text, bool redact})? _opaqueNativeStackLine(String address) {
  final fallback = '$address $_unknownNativeLocation';
  return fallback.length <= AppLogger._maxMessageChars
      ? (text: fallback, redact: false)
      : null;
}

/// Render bounded, redacted native stack lines in their original order.
///
/// Framework accounting uses the historical detailed rendering transiently.
String? _formatStackFrames(String? stackText, {bool filter = true}) {
  if (stackText == null) return null;
  final kept = <String>[];
  var rejected = 0;
  var omitted = 0;
  for (final rawLine in LineSplitter.split(stackText)) {
    final rightTrimmed = filter ? rawLine.trimRight() : null;
    final line = rightTrimmed?.trimLeft() ?? rawLine.trim();
    if (line.isEmpty) continue;
    if (filter && line.length > _maxStackClassificationChars) {
      rejected++;
      continue;
    }
    ({String text, bool redact})? nativeLine;
    if (rightTrimmed != null) {
      // Trimming can remove the decoder's separator for an empty location.
      final trimmedEnd = rightTrimmed.length;
      nativeLine = _classifyNativeStackLine(
        line,
        hasTrailingSpace:
            trimmedEnd < rawLine.length &&
            rawLine.codeUnitAt(trimmedEnd) == 0x20,
      );
    }
    if (filter && nativeLine == null) {
      rejected++;
    } else if (kept.length == AppLogger._maxStackFrames) {
      omitted++;
    } else {
      // Opaque locations retain only structured fields and a fixed marker.
      kept.add(
        nativeLine != null && !nativeLine.redact
            ? nativeLine.text
            : _boundedText(
                nativeLine?.text ?? line,
                AppLogger._maxMessageChars,
              ),
      );
    }
  }
  if (kept.isEmpty) return null;
  if (omitted > 0) kept.add('...($omitted more frames)');
  if (rejected > 0) kept.add('...($rejected unrecognised stack lines)');
  return kept.join('\n         ');
}

/// Scrub credentials and host-user paths from local diagnostics.
/// Redact a whole log file, one entry at a time.
///
/// NOT `SensitiveDataRedactor.redact(wholeFile)`. That call is bounded to
/// [SensitiveDataRedactor.maxInputChars] (64 KiB) and keeps the FIRST 64 KiB
/// of anything larger, so a longer export would silently ship its oldest
/// entries and drop everything after them, including the failure that the
/// export is meant to show. It would end mid-entry at a "[truncated N chars]"
/// marker.
///
/// Per entry is both correct and safe: every line was already bounded and
/// newline-flattened at write time by [_boundedText], so no secret can span
/// entries, and each pass stays far below the input bound that exists to keep
/// redaction linear.
String _sanitizeLogText(String text) {
  return text
      .split('\n')
      .map(
        (line) => SensitiveDataRedactor.redact(
          // Valid structured lines contain only typed fields. Their model
          // catalog ids may contain slashes without being filesystem paths.
          SupportLogProjection._supportEventEntryPattern.hasMatch(line)
              ? line
              : _redactExportPaths(line),
        ),
      )
      .join('\n');
}

String _redactExportPaths(String line) {
  // The whole native location is a path, including spaces and parentheses
  // that the general export path matcher uses as delimiters.
  final prefix = _persistedAotPathPrefix.firstMatch(line);
  if (prefix != null) return '${prefix[0]}[PATH_REDACTED]';
  final frame = _persistedVmFrame.firstMatch(line);
  if (frame == null) return SensitiveDataRedactor.redactExportPaths(line);
  // A VM member may itself be path-shaped, so it keeps the general rule.
  final head = frame[1]!.replaceAll(_memberRootedPath, '[PATH_REDACTED]');
  if (frame[2] == null) {
    return SensitiveDataRedactor.redactExportPaths(
      '$head${line.substring(frame[1]!.length)}',
    );
  }
  return '${SensitiveDataRedactor.redactExportPaths(head)}'
      '[PATH_REDACTED]${frame[2]}';
}

String _formatLogTimestamp(DateTime value) {
  final offset = value.timeZoneOffset;
  final sign = offset.isNegative ? '-' : '+';
  final totalMinutes = offset.inMinutes.abs();
  final hours = (totalMinutes ~/ 60).toString().padLeft(2, '0');
  final minutes = (totalMinutes % 60).toString().padLeft(2, '0');
  final localTimestamp = DateFormat('yyyy-MM-dd HH:mm:ss.SSS').format(value);
  return '$localTimestamp$sign$hours:$minutes';
}

typedef _EntryAccounting = ({
  int bytes,
  String? eventId,
  _PreInitStartupStep? step,
  bool terminal,
});

typedef _PreInitLogEntry = ({
  String line,
  LogLevel level,
  LogCategory? category,
  bool always,
  _EntryAccounting? accounting,
});

final class _FrameworkError {
  const _FrameworkError(this.original, this.code);

  final Object original;
  final String code;
}

Object? _localError(
  LogEvent event,
  Object? original,
  Object? selected,
  String message,
  String? remoteCode,
) {
  if (original == null || selected != null) return selected;
  if (event != LogEvents.uiFrameworkErrorFailed) return selected;
  final rendered = _boundedText(message, AppLogger._maxMessageChars);
  final carried = RegExp(r' errorCode=(\S+)').firstMatch(rendered)?.group(1);
  final code = carried ?? LogValue.errorCode(remoteCode!).encoded;
  return _FrameworkError(original, code);
}

String? _preInitEventId(String line) =>
    _preInitEventPattern.firstMatch(line)?.group(1);

(String, _EntryAccounting?) _formatWrite(
  LogLevel level,
  String message, {
  LogCategory? category,
  Object? error,
  StackTrace? stackTrace,
  String? sessionId,
}) {
  final framework = error is _FrameworkError ? error : null;
  String? digest;
  final line = _formatEntry(
    level,
    message,
    category: category,
    error: framework?.original ?? error,
    stackTrace: stackTrace,
    sessionId: sessionId,
    formatStack: framework == null
        ? _formatStackFrames
        : (text) {
            if (text != null) {
              digest = AppLogger._stackDigest(StackTrace.fromString(text));
            }
            return _formatStackFrames(text, filter: false);
          },
  );
  if (framework == null) return (line, null);
  final charge = (
    bytes: utf8.encode('$line\n').length,
    eventId: _preInitEventId(line),
    step: _preInitStartupStep(line),
    terminal: AppLogger._terminalEventPattern.hasMatch(line),
  );
  // The timestamp is yyyy-MM-dd HH:mm:ss.SSS followed by the UTC offset.
  final headerWidth = 29 + 4 + level.name.padRight(7).length;
  final prefixWidth =
      headerWidth + (category == null ? 0 : category.name.length + 3);
  final base =
      '${line.substring(0, prefixWidth)}'
      'event=${LogEvents.uiFrameworkErrorFailed.id} errorCode=${framework.code}';
  if (digest == null) return (base, charge);
  final withDigest = '$base ${LogFields.errorDetail}=$digest';
  final fits = utf8.encode('$withDigest\n').length <= charge.bytes;
  return (fits ? withDigest : base, charge);
}
