// SPDX-License-Identifier: MIT
/// Recognises stock Hermes tool-progress and lifecycle messages from their
/// text alone.
///
/// Stock sends tool progress as an ORDINARY assistant message. Nothing on the
/// wire distinguishes it from a real answer: the gateway's `_interim_send`
/// marker is popped by the relay adapter before the socket, `non_conversational`
/// is only set for Discord, and our relay's outbound metadata allow-list would
/// reject an unknown key rather than forward it. So the text is the only
/// signal, and this file is the whole detector.
///
/// The bias is deliberately toward FALSE NEGATIVES, because a false positive
/// silently reshapes a real answer into a list of tool steps. Three rules carry
/// that weight: a tool name must be lower snake_case ASCII (or stock's
/// `mcp__server__tool`), so prose after an emoji, in any script, cannot match;
/// a line the grammar does not consume is kept, verbatim, as text; and a
/// message that mixes text with steps only turns the unambiguous step shapes
/// (an argument list, or a header over a fence) into rows.
///
/// Parsing is per step because stock's progress bubble is not purely
/// stock's. It can open with a headerless terminal fence (the "💻 terminal"
/// header is dropped whenever the previous step was a terminal call, and that
/// state survives a bubble roll-over at the platform length limit and a
/// content bubble in between), and it can carry lines that are not tool calls
/// at all (`💬` thinking progress, the `/verbose` onboarding hint). One such
/// line must not turn the whole bubble, including tool signatures and raw
/// JSON payloads, back into plain text.
///
/// Pure Dart on purpose — no Flutter import — so the grammar can be tested
/// without a widget tester. The glyph-to-icon table lives with the widget.
library;

/// One tool step parsed out of an accumulated progress message.
final class HermesToolActivityEntry {
  const HermesToolActivityEntry({
    required this.glyph,
    required this.toolName,
    this.argKeys = const <String>[],
    this.argsJson,
    this.fencedCommand,
    this.preview,
    this.repeatCount = 1,
  });

  /// The leading pictograph exactly as stock sent it. Empty only when a
  /// headerless fence inherited its identity from a previous terminal entry.
  final String glyph;

  /// Raw tool name as stock sent it. Never translated: it is an identifier,
  /// not copy, and the app has no ARB key for the open-ended stock registry.
  final String toolName;

  /// Keys from the `(['a', 'b'])` argument spec; empty when absent.
  final List<String> argKeys;

  /// The raw one-line `json.dumps` payload, unparsed. Pretty-printing is a
  /// render-time concern, so the stored text stays byte-identical to stock's.
  final String? argsJson;

  /// The full command from a bare ``` fence.
  final String? fencedCommand;

  /// The preview from the `: "…"` or verb forms.
  final String? preview;

  /// From the trailing `(×N)` dedup suffix; 1 when absent.
  final int repeatCount;

  /// Stable identity for render-time expansion state.
  ///
  /// Stock only ever APPENDS to an accumulated progress message, so an entry
  /// keeps its index, glyph and tool name across every growth edit.
  String keyAt(int index) => '$index:$glyph:$toolName';
}

/// One run of a parsed message, in message order.
sealed class HermesToolActivitySegment {
  const HermesToolActivitySegment();
}

/// Consecutive tool steps.
final class HermesToolStepsSegment extends HermesToolActivitySegment {
  const HermesToolStepsSegment({
    required this.firstIndex,
    required this.entries,
  });

  /// The message-wide index of `entries.first`, so an entry's key does not
  /// depend on how the message around it is cut into segments.
  final int firstIndex;
  final List<HermesToolActivityEntry> entries;
}

/// Lines the grammar did not consume: the model's own words, kept verbatim.
final class HermesToolProseSegment extends HermesToolActivitySegment {
  const HermesToolProseSegment(this.text);

  final String text;
}

/// A parsed tool-progress message: at least one step, in message order with
/// whatever text stock interleaved with it.
final class HermesToolActivity {
  HermesToolActivity({required this.segments})
    : entries = List.unmodifiable([
        for (final segment in segments)
          if (segment is HermesToolStepsSegment) ...segment.entries,
      ]);

  final List<HermesToolActivitySegment> segments;

  /// Every step, message-wide; `entries[i]` has key `keyAt(i)`.
  final List<HermesToolActivityEntry> entries;

  /// Whether any text survives besides the steps. Such a message still
  /// reads, and acts, like an answer.
  bool get hasProse =>
      segments.any((segment) => segment is HermesToolProseSegment);

  /// The text segments alone, for copy and notification previews.
  String get proseText => segments
      .whereType<HermesToolProseSegment>()
      .map((segment) => segment.text)
      .join('\n\n');

  /// Whether the last step is a terminal fence. Stock drops the next
  /// terminal call's header after one, even across bubbles in the same turn.
  bool get endsInTerminalFence {
    if (segments.isEmpty || segments.last is! HermesToolStepsSegment) {
      return false;
    }
    return entries.isNotEmpty && entries.last.fencedCommand != null;
  }
}

/// The lifecycle acknowledgements stock sends as their own messages.
enum HermesLifecycleAckKind {
  approved,
  denied,
  expired,
  typeYourAnswer,
  choice,
  working,
  warning,
  blocked,
}

/// A one-line status message that stock sends instead of editing its prompt.
final class HermesLifecycleAck {
  const HermesLifecycleAck({required this.kind, required this.text});

  final HermesLifecycleAckKind kind;

  /// The message verbatim, so nothing stock said is lost or re-worded.
  final String text;

  /// The text without its leading glyph, for a row that shows an app icon.
  String get displayText {
    final glyph = _glyphPrefixLength(text);
    if (glyph == 0) return text;
    return text.substring(glyph).trimLeft();
  }
}

// ---------------------------------------------------------------------------
// Glyph scanning
// ---------------------------------------------------------------------------

/// A pictograph/symbol rune. Deliberately broader than the pinned stock
/// vocabulary: a plugin can register any emoji, and the discriminating power
/// of this grammar lives in the tool name, not in the glyph.
final RegExp _symbolRune = RegExp(r'^\p{S}', unicode: true);

/// `tools/xai_video_tools.py` registers the literal string `video` as its
/// emoji (a stock bug), so a real header can begin with that word.
const String _literalVideoGlyph = 'video';

bool _isGlyphContinuation(int rune) =>
    rune == 0xfe0e || // variation selector-15
    rune == 0xfe0f || // variation selector-16
    rune == 0x20e3 || // combining enclosing keycap
    (rune >= 0x1f3fb && rune <= 0x1f3ff); // skin tone modifiers

/// Length in UTF-16 code units of the leading grapheme cluster, or 0 when the
/// line does not start with one.
///
/// Whole clusters, never `runes.first`: nine of the stock glyphs carry a
/// variation selector (`⌨️`, `◀️`, `⚙️`, `✉️`, `✍️`, `👁️`, `🖥️`, `🖱️`, `🖼️`)
/// and comparing only the base rune would leave the selector in the tool name.
int _glyphPrefixLength(String line) {
  if (line.isEmpty) return 0;
  if (line.startsWith(_literalVideoGlyph)) return _literalVideoGlyph.length;
  // ASCII symbols (`+`, `|`, `$`, a backtick) are markdown, never a stock
  // pictograph: every registered glyph is outside ASCII.
  if (line.codeUnitAt(0) < 0x80) return 0;
  if (!_symbolRune.hasMatch(line)) return 0;
  final iterator = line.runes.iterator;
  if (!iterator.moveNext()) return 0;
  var end = iterator.rawIndex + iterator.currentSize;
  while (iterator.moveNext()) {
    final rune = iterator.current;
    if (_isGlyphContinuation(rune)) {
      end = iterator.rawIndex + iterator.currentSize;
      continue;
    }
    if (rune == 0x200d) {
      // Zero-width joiner: absorb it and whatever it joins to.
      if (!iterator.moveNext()) break;
      end = iterator.rawIndex + iterator.currentSize;
      continue;
    }
    break;
  }
  return end;
}

// ---------------------------------------------------------------------------
// Tool-progress grammar
// ---------------------------------------------------------------------------

/// Lower snake_case, or stock's MCP spelling `mcp__<server>__<tool>`, whose
/// components keep their case (`tools/mcp_tool.py`
/// `sanitize_mcp_name_component`).
final RegExp _toolName = RegExp(
  r'^(?:mcp__[A-Za-z0-9_]{1,120}|[a-z][a-z0-9_]{0,63})',
);

/// `list(args.keys())` interpolated through Python `repr`, hence single
/// quotes. `[^\]]*` keeps the scan linear — no backtracking blow-up on a long
/// accumulated message that is rebuilt for every frame of the transcript.
final RegExp _argKeySpec = RegExp(r'^\(\[([^\]]*)\]\)');
final RegExp _argKeyItem = RegExp('\'([^\']*)\'|"([^"]*)"');
final RegExp _previewSpec = RegExp(r'^: "(.*)"$');

/// The trailing dedup counter. `×` is U+00D7; stock appends it to the END of
/// the whole repeated entry, so it can land on the header line, on the args
/// line, or on a closing fence.
final RegExp _dedupSuffix = RegExp(r' \(×([0-9]+)\)$');

/// Verb phrases from `agent/display.py:_TOOL_VERBS`, used by the non-verbose
/// display modes. Only the unambiguous shapes are accepted (see `_parseVerb`).
const Set<String> _toolVerbs = {
  'Searching the web',
  'Reading',
  'Browsing',
  'Clicking',
  'Typing',
  'Writing',
  'Editing',
  'Searching files',
  'Running',
  'Running code',
  'Generating image',
  'Generating video',
  'Generating speech',
  'Looking at the image',
  'Searching past sessions',
  'Reading skill',
  'Listing skills',
  'Updating skill',
  'Delegating',
  'Scheduling',
  'Asking',
  'Updating memory',
  'Updating tasks',
};

/// Verbs that take stock's `" for "` connector before the preview.
const Set<String> _forConnectorVerbs = {'Searching the web', 'Searching files'};

class _Header {
  const _Header({
    required this.glyph,
    required this.toolName,
    required this.argKeys,
    required this.hasArgSpec,
    required this.preview,
    required this.repeatCount,
    this.strong = false,
    this.inlineArgsJson,
  });

  final String glyph;
  final String toolName;
  final List<String> argKeys;

  /// Whether this line is unambiguous on its own: an argument list, `()`.
  /// The `...`, `: "…"` and verb shapes are only trusted in a message that
  /// is nothing but steps.
  final bool strong;

  /// Whether an ARGSPEC was present. A bare `GLYPH SP TOOL_NAME` is only a
  /// header when a fence follows it, otherwise `⚙️ tip` style prose would be
  /// indistinguishable from a tool step.
  final bool hasArgSpec;
  final String? preview;
  final int repeatCount;
  final String? inlineArgsJson;
}

int _stripDedup(String line) {
  final match = _dedupSuffix.firstMatch(line);
  if (match == null) return 1;
  final count = int.tryParse(match.group(1)!);
  if (count == null || count < 2) return 1;
  return count;
}

String _withoutDedup(String line, int repeatCount) {
  if (repeatCount <= 1) return line;
  final match = _dedupSuffix.firstMatch(line);
  if (match == null) return line;
  return line.substring(0, match.start);
}

_Header? _parseHeader(String rawLine) {
  final repeatCount = _stripDedup(rawLine);
  final line = _withoutDedup(rawLine, repeatCount);
  final glyphEnd = _glyphPrefixLength(line);
  if (glyphEnd == 0) return null;
  if (glyphEnd >= line.length || line.codeUnitAt(glyphEnd) != 0x20) return null;
  final glyph = line.substring(0, glyphEnd);
  final rest = line.substring(glyphEnd + 1);
  if (rest.isEmpty) return null;

  final name = _toolName.matchAsPrefix(rest);
  if (name != null) {
    final toolName = name.group(0)!;
    final spec = rest.substring(toolName.length);
    if (spec.isEmpty) {
      return _Header(
        glyph: glyph,
        toolName: toolName,
        argKeys: const [],
        hasArgSpec: false,
        preview: null,
        repeatCount: repeatCount,
      );
    }
    final keySpec = _argKeySpec.matchAsPrefix(spec);
    final inlineArgs = keySpec == null
        ? ''
        : spec.substring(keySpec.end).trim();
    if (keySpec != null && (inlineArgs.isEmpty || inlineArgs.startsWith('{'))) {
      return _Header(
        glyph: glyph,
        toolName: toolName,
        argKeys: _argKeyItem
            .allMatches(keySpec.group(1)!)
            .map((match) => match.group(1) ?? match.group(2) ?? '')
            .toList(growable: false),
        hasArgSpec: true,
        preview: null,
        repeatCount: repeatCount,
        strong: true,
        inlineArgsJson: inlineArgs.isEmpty ? null : inlineArgs,
      );
    }
    if (spec == '()') {
      return _Header(
        glyph: glyph,
        toolName: toolName,
        argKeys: const [],
        hasArgSpec: true,
        preview: null,
        repeatCount: repeatCount,
        strong: true,
      );
    }
    if (spec == '...') {
      return _Header(
        glyph: glyph,
        toolName: toolName,
        argKeys: const [],
        hasArgSpec: true,
        preview: null,
        repeatCount: repeatCount,
      );
    }
    final preview = _previewSpec.firstMatch(spec);
    if (preview != null) {
      return _Header(
        glyph: glyph,
        toolName: toolName,
        argKeys: const [],
        hasArgSpec: true,
        preview: preview.group(1),
        repeatCount: repeatCount,
      );
    }
    // A snake_case word followed by something that is not an ARGSPEC is
    // prose, not a tool step.
    return null;
  }
  return _parseVerb(glyph, rest, repeatCount);
}

/// The non-verbose `"{emoji} {verb}"` shapes.
///
/// why: stock's third shape, `"{emoji} {verb} {preview}"` with a bare space
/// connector, is NOT accepted. `📖 Reading is fun` would match it, and that is
/// an ordinary answer. Only an exact whole-line verb and the explicit `" for "`
/// connector are unambiguous, so the other shape is a deliberate false
/// negative — the owner runs verbose, where this path is unused.
_Header? _parseVerb(String glyph, String rest, int repeatCount) {
  if (_toolVerbs.contains(rest)) {
    return _Header(
      glyph: glyph,
      toolName: rest,
      argKeys: const [],
      hasArgSpec: true,
      preview: null,
      repeatCount: repeatCount,
    );
  }
  for (final verb in _forConnectorVerbs) {
    final prefix = '$verb for ';
    if (rest.length > prefix.length && rest.startsWith(prefix)) {
      return _Header(
        glyph: glyph,
        toolName: verb,
        argKeys: const [],
        hasArgSpec: true,
        preview: rest.substring(prefix.length),
        repeatCount: repeatCount,
      );
    }
  }
  return null;
}

bool _isFenceLine(String line) => line.trim() == '```';

/// Any fence opener, bare or with a language tag.
bool _opensFence(String line) => line.trimLeft().startsWith('```');

bool _startsJsonPayload(String line) {
  final trimmed = line.trimLeft();
  if (trimmed.isEmpty) return false;
  final first = trimmed.codeUnitAt(0);
  return first == 0x7b || first == 0x5b; // '{' or '['
}

/// A line that opens with a non-ASCII pictograph, or stock's `video` literal.
/// The whole-message pre-check: nothing else can hold a step.
final RegExp _mayOpenStep = RegExp(
  r'^(?:(?![\x00-\x7f])\p{S}|video )',
  multiLine: true,
  unicode: true,
);

/// The glyph and name stock uses for its terminal fences.
const String _terminalGlyph = '💻';
const String _terminalName = 'terminal';

/// One parsed piece, before text and steps are grouped into segments.
sealed class _Piece {
  const _Piece();
}

final class _StepPiece extends _Piece {
  const _StepPiece(this.entry, {required this.strong, required this.lines});

  final HermesToolActivityEntry entry;
  final bool strong;

  /// The exact source lines, so a demoted step becomes text unchanged.
  final List<String> lines;
}

final class _TextPiece extends _Piece {
  const _TextPiece(this.lines);

  final List<String> lines;
}

/// Parses a stock tool-progress message into steps and text.
///
/// Returns null when there is no step at all, or when the message mixes text
/// with nothing but the ambiguous step shapes — it is then an ordinary
/// answer. [continuesTerminal] says the same turn's previous progress bubble
/// ended in a terminal fence, so a headerless fence opening this one is that
/// terminal's next call.
HermesToolActivity? parseHermesToolActivity(
  String content, {
  bool continuesTerminal = false,
}) {
  final trimmed = content.trim();
  if (trimmed.isEmpty) return null;
  // Cheap reject before any allocation: this runs in build for every Hermes
  // bubble on screen.
  final opensWithFence = _opensFence(trimmed);
  if (!opensWithFence && !_mayOpenStep.hasMatch(trimmed)) return null;

  final lines = trimmed.split('\n');
  // Stock only emits a headerless fence right after a terminal step, or at
  // the top of a bubble whose predecessor ended in one. Without the
  // predecessor, a message that opens with a bare fence is only trusted when
  // it also carries an unambiguous step: a bare code block alone is an
  // ordinary answer.
  final leadingFencesAreTerminal =
      continuesTerminal ||
      (opensWithFence &&
          lines.any((line) => _parseHeader(line)?.strong ?? false));

  final pieces = <_Piece>[];
  String? terminalGlyph;
  String? terminalName;
  var index = 0;

  void addText(Iterable<String> text) {
    final last = pieces.isEmpty ? null : pieces.last;
    if (last is _TextPiece) {
      last.lines.addAll(text);
    } else {
      pieces.add(_TextPiece([...text]));
    }
    terminalGlyph = null;
    terminalName = null;
  }

  while (index < lines.length) {
    final line = lines[index];
    if (line.trim().isEmpty) {
      // A blank line is paragraph structure inside text, and nothing between
      // steps.
      if (pieces.isNotEmpty && pieces.last is _TextPiece) {
        (pieces.last as _TextPiece).lines.add(line);
      }
      index++;
      continue;
    }

    if (_isFenceLine(line)) {
      final leading = pieces.isEmpty && leadingFencesAreTerminal;
      if (terminalName != null || leading) {
        final fence = _consumeFence(lines, index);
        final glyph = terminalGlyph ?? _terminalGlyph;
        final name = terminalName ?? _terminalName;
        pieces.add(
          _StepPiece(
            HermesToolActivityEntry(
              glyph: glyph,
              toolName: name,
              fencedCommand: fence.command,
              repeatCount: fence.repeatCount,
            ),
            strong: true,
            lines: lines.sublist(index, fence.nextIndex),
          ),
        );
        terminalGlyph = glyph;
        terminalName = name;
        index = fence.nextIndex;
        continue;
      }
    }
    if (_opensFence(line)) {
      // A code block in the model's own text. Consumed whole, so a line
      // inside it can never be read as a step.
      final fence = _consumeFence(lines, index);
      addText(lines.sublist(index, fence.nextIndex));
      index = fence.nextIndex;
      continue;
    }

    final header = _parseHeader(line);
    if (header == null) {
      addText([line]);
      index++;
      continue;
    }

    final next = index + 1 < lines.length ? lines[index + 1] : null;

    if (next != null && _isFenceLine(next)) {
      final fence = _consumeFence(lines, index + 1);
      pieces.add(
        _StepPiece(
          HermesToolActivityEntry(
            glyph: header.glyph,
            toolName: header.toolName,
            argKeys: header.argKeys,
            fencedCommand: fence.command,
            repeatCount: fence.repeatCount > 1
                ? fence.repeatCount
                : header.repeatCount,
          ),
          strong: true,
          lines: lines.sublist(index, fence.nextIndex),
        ),
      );
      terminalGlyph = header.glyph;
      terminalName = header.toolName;
      index = fence.nextIndex;
      continue;
    }

    if (!header.hasArgSpec) {
      addText([line]);
      index++;
      continue;
    }

    String? argsJson = header.inlineArgsJson;
    var repeatCount = header.repeatCount;
    var consumed = index + 1;
    if (argsJson == null &&
        header.argKeys.isNotEmpty &&
        next != null &&
        _startsJsonPayload(next)) {
      repeatCount = _stripDedup(next);
      argsJson = _withoutDedup(next, repeatCount).trim();
      if (repeatCount == 1) repeatCount = header.repeatCount;
      consumed = index + 2;
    }

    pieces.add(
      _StepPiece(
        HermesToolActivityEntry(
          glyph: header.glyph,
          toolName: header.toolName,
          argKeys: header.argKeys,
          argsJson: argsJson,
          preview: header.preview,
          repeatCount: repeatCount,
        ),
        strong: header.strong,
        lines: lines.sublist(index, consumed),
      ),
    );
    terminalGlyph = null;
    terminalName = null;
    index = consumed;
  }

  final mixed = pieces.any((piece) => piece is _TextPiece);
  final segments = <HermesToolActivitySegment>[];
  final steps = <HermesToolActivityEntry>[];
  final text = <String>[];
  var stepCount = 0;

  void flushSteps() {
    if (steps.isEmpty) return;
    segments.add(
      HermesToolStepsSegment(
        firstIndex: stepCount - steps.length,
        entries: List.unmodifiable(steps),
      ),
    );
    steps.clear();
  }

  void flushText() {
    final body = text.join('\n').trim();
    text.clear();
    if (body.isNotEmpty) segments.add(HermesToolProseSegment(body));
  }

  for (final piece in pieces) {
    switch (piece) {
      // In a mixed message only an unambiguous step becomes a row; the
      // others stay exactly the text they were.
      case _StepPiece(:final entry, :final strong) when strong || !mixed:
        flushText();
        steps.add(entry);
        stepCount++;
      case _StepPiece(:final lines):
        flushSteps();
        text.addAll(lines);
      case _TextPiece(:final lines):
        flushSteps();
        text.addAll(lines);
    }
  }
  flushSteps();
  flushText();

  if (stepCount == 0) return null;
  return HermesToolActivity(segments: List.unmodifiable(segments));
}

class _Fence {
  const _Fence({
    required this.command,
    required this.nextIndex,
    required this.repeatCount,
  });

  final String command;
  final int nextIndex;
  final int repeatCount;
}

/// Consumes `lines[open]` (a bare fence) through its closing fence.
///
/// An unterminated fence consumes to the end: stock never emits one, but a
/// truncated growth edit could, and the parser must stay total.
_Fence _consumeFence(List<String> lines, int open) {
  final body = <String>[];
  var index = open + 1;
  var repeatCount = 1;
  while (index < lines.length) {
    final line = lines[index];
    final count = _stripDedup(line);
    if (_isFenceLine(_withoutDedup(line, count))) {
      repeatCount = count;
      index++;
      break;
    }
    body.add(line);
    index++;
  }
  return _Fence(
    command: body.join('\n'),
    nextIndex: index,
    repeatCount: repeatCount,
  );
}

// ---------------------------------------------------------------------------
// Lifecycle acknowledgements
// ---------------------------------------------------------------------------

const Map<String, HermesLifecycleAckKind> _ackLiterals = {
  '✅ Approved once': HermesLifecycleAckKind.approved,
  '✅ Approved for session': HermesLifecycleAckKind.approved,
  '✅ Approved permanently': HermesLifecycleAckKind.approved,
  '🔒 Always approve': HermesLifecycleAckKind.approved,
  'Resolved': HermesLifecycleAckKind.approved,
  '❌ Denied': HermesLifecycleAckKind.denied,
  '❌ Cancelled': HermesLifecycleAckKind.denied,
  '⌛ Approval expired — no command was waiting.':
      HermesLifecycleAckKind.expired,
  '⌛ That prompt is no longer waiting for an answer. Send your reply as a '
          'normal message.':
      HermesLifecycleAckKind.expired,
  '✏️ Type your answer:': HermesLifecycleAckKind.typeYourAnswer,
};

const Map<String, HermesLifecycleAckKind> _ackPrefixes = {
  '⏳ Working — ': HermesLifecycleAckKind.working,
  '⚠️ No activity for ': HermesLifecycleAckKind.warning,
  '⛔ /': HermesLifecycleAckKind.blocked,
};

/// Recognises a single-line stock lifecycle/status message.
///
/// [nearbyPromptOptionLabels] carries the option labels of the nearest
/// preceding prompt in the transcript.
///
/// why: stock's clarify acknowledgement is `f"✅ {choices[idx]}"`, i.e. a tick
/// followed by arbitrary user-authored text. Treating any `✅ <text>` message
/// as an acknowledgement would silently demote a real answer that happens to
/// start with a tick to a muted status line. So the choice form is recognised
/// ONLY on an exact match against a nearby option label; when the caller has
/// no labels (a cold transcript window, or a prompt scrolled out of the scan
/// range) the message simply renders as a normal answer. That false negative
/// is the correct trade: the worst case is the status line looking like it
/// does today.
HermesLifecycleAck? parseHermesLifecycleAck(
  String content, {
  List<String> nearbyPromptOptionLabels = const [],
}) {
  final text = content.trim();
  if (text.isEmpty || text.contains('\n')) return null;

  final literal = _ackLiterals[text];
  if (literal != null) return HermesLifecycleAck(kind: literal, text: text);

  for (final entry in _ackPrefixes.entries) {
    if (text.length > entry.key.length && text.startsWith(entry.key)) {
      return HermesLifecycleAck(kind: entry.value, text: text);
    }
  }

  const tick = '✅ ';
  if (text.startsWith(tick)) {
    final label = text.substring(tick.length);
    if (label.isNotEmpty && nearbyPromptOptionLabels.contains(label)) {
      return HermesLifecycleAck(
        kind: HermesLifecycleAckKind.choice,
        text: text,
      );
    }
  }
  return null;
}

// ---------------------------------------------------------------------------
// Turn signals (the relay adapter's reaction vocabulary)
// ---------------------------------------------------------------------------

/// What stock's relay adapter has told us about one turn, through the
/// reactions it sets on the USER's inbound message.
///
/// `gateway/relay/adapter.py` sets `👀` when it picks the message up, then
/// REMOVES `👀` and sets `✅` on success or `❌` on failure, and sets nothing
/// on cancel. `✅` is never removed, so an answered message keeps its reaction
/// forever — which is why the app folds these three into one delivery glyph
/// instead of drawing a permanent emoji chip under every sent message.
enum HermesTurnSignal { pickedUp, completed, failed }

/// The whole vocabulary, keyed by the emoji stripped of variation selectors.
///
/// Three literals and nothing else: a relay that starts setting a fourth
/// emoji, or a plugin that reacts with anything at all, must keep rendering as
/// an ordinary chip rather than being silently reinterpreted as delivery
/// truth.
const Map<String, HermesTurnSignal> _turnSignalLiterals = {
  '\u{1F440}': HermesTurnSignal.pickedUp, // 👀
  '\u{2705}': HermesTurnSignal.completed, // ✅
  '\u{274C}': HermesTurnSignal.failed, // ❌
};

/// Whether [rune] is a variation selector.
///
/// `✅` and `❌` are emoji-presentation by default and stock sends them bare,
/// but a relay, a client or a database round-trip may add `U+FE0F`, and `👀`
/// can arrive with `U+FE0E`. Comparing the bare base character makes all four
/// spellings the same signal.
bool _isVariationSelector(int rune) => rune == 0xfe0e || rune == 0xfe0f;

String _withoutVariationSelectors(String emoji) {
  if (!emoji.runes.any(_isVariationSelector)) return emoji;
  return String.fromCharCodes(
    emoji.runes.where((rune) => !_isVariationSelector(rune)),
  );
}

/// The signal one emoji carries, or null when it is outside the vocabulary.
HermesTurnSignal? hermesTurnSignalFor(String emoji) =>
    _turnSignalLiterals[_withoutVariationSelectors(emoji.trim())];

/// The single signal a whole reaction snapshot carries.
///
/// The snapshot is authoritative and whole-array, so in practice it holds at
/// most one of these. The precedence `failed > completed > pickedUp` exists
/// for the transitional frame where an edit has not yet removed the older
/// emoji: the worse, later state must win, never the stale `👀`.
HermesTurnSignal? hermesTurnSignal(Iterable<String> emojis) {
  HermesTurnSignal? best;
  for (final emoji in emojis) {
    final signal = hermesTurnSignalFor(emoji);
    if (signal == null) continue;
    if (best == null || signal.index > best.index) best = signal;
  }
  return best;
}

/// The reactions that must still render as ordinary chips.
///
/// [foldable] decides which reactions are candidates for the glyph at all —
/// on the transcript that is "set by the Hermes actor, on a user message".
/// Anything else is returned untouched whatever its emoji, so a reaction this
/// app cannot attribute to the relay never disappears from the transcript.
List<T> hermesNonLifecycleReactions<T>(
  Iterable<T> reactions, {
  required String Function(T) emojiOf,
  required bool Function(T) foldable,
}) => reactions
    .where(
      (reaction) =>
          !foldable(reaction) || hermesTurnSignalFor(emojiOf(reaction)) == null,
    )
    .toList(growable: false);
