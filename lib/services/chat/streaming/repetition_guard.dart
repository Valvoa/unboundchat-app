// SPDX-License-Identifier: MIT
/// Detects and locates a low-entropy "runaway" tail in streamed model output.
///
/// Some models degenerate mid-response into a repetition loop — emitting the
/// same handful of short tokens (emoticons, filler like ":) ^_^ <3") thousands
/// of times until they stop on their own. Because the provider reports a normal
/// `finish_reason=stop`, nothing downstream flags it, so a 10 KB wall of emoji
/// gets persisted as the assistant's answer.
///
/// [RepetitionGuard] finds where that tail begins so the streaming layer can
/// trim it and mark the message truncated. It is a pure, deterministic value
/// type: cheap enough to run on the streaming hot path and trivially
/// unit-testable.
///
/// It is deliberately **conservative**, gated by a hard length floor and a
/// cheap tail probe, and it uses a *local* sliding window so a huge degenerate
/// tail can never swallow the genuine answer that precedes it. Legitimately
/// repetitive content — markdown tables, bulleted lists, code with repeated
/// lines — stays intact because such content keeps enough per-window token
/// diversity (or its tokens are too long, per the average-length guard). When
/// uncertain, the guard does nothing.
class RepetitionGuard {
  const RepetitionGuard({
    this.minContentChars = 2000,
    this.minRunawayChars = 800,
    this.minRunawayTokens = 40,
    this.maxDistinctRatio = 0.30,
    this.maxAverageTokenLength = 8.0,
    this.tailProbeChars = 240,
    this.windowTokens = 40,
    this.minWindowTokens = 20,
  });

  /// Below this total length the guard never fires: short answers can look
  /// repetitive without being pathological.
  final int minContentChars;

  /// The degenerate tail must span at least this many characters to be trimmed.
  final int minRunawayChars;

  /// ...and contain at least this many whitespace-separated tokens.
  final int minRunawayTokens;

  /// A window is "degenerate" when its distinctTokens / tokenCount is at or
  /// below this. 0.30 catches a loop cycling a small set of short tokens (e.g.
  /// five emoticons) while staying well clear of natural prose (~0.7+).
  final double maxDistinctRatio;

  /// Degenerate loops are dominated by short tokens (emoticons, punctuation).
  /// A larger average token length signals real prose or code and disqualifies
  /// the window, which is what keeps repeated code lines from being trimmed.
  final double maxAverageTokenLength;

  /// Cheap pre-check window. The full backward scan only runs when the last
  /// [tailProbeChars] already look degenerate, so healthy streams pay almost
  /// nothing per chunk.
  final int tailProbeChars;

  /// Size of the local sliding window (in tokens) used to locate the runaway's
  /// leading edge.
  final int windowTokens;

  /// Windows shorter than this (only near the very tail, already confirmed
  /// degenerate by the probe) are treated as part of the runaway rather than
  /// judged on their own — a 3-token window is not a meaningful ratio.
  final int minWindowTokens;

  /// Analyze [content]. Returns `null` when no runaway is detected, otherwise a
  /// [RepetitionCutoff] whose [RepetitionCutoff.cutIndex] is the offset at
  /// which the runaway begins — the caller should keep `content[0, cutIndex)`
  /// and discard the rest.
  RepetitionCutoff? analyze(String content) {
    if (content.length < minContentChars) return null;

    // Cheap gate: is the very tail low-diversity? Skips the full scan on
    // healthy streams (the overwhelmingly common case).
    final probeStart = content.length - tailProbeChars;
    if (!_looksDegenerate(
      probeStart <= 0 ? content : content.substring(probeStart),
    )) {
      return null;
    }

    final tokens = _tokenize(content);
    if (tokens.length < minRunawayTokens) return null;

    // Walk backward one token at a time, judging a fixed-size local window that
    // starts at the current token. While the window stays degenerate we push
    // the cut earlier; the first non-degenerate window marks the boundary where
    // the genuine answer resumes, so we stop. A local window (unlike a global
    // ratio) cannot be dominated by the length of the runaway.
    int? cutTokenIndex;
    for (var i = tokens.length - 1; i >= 0; i--) {
      final end = (i + windowTokens < tokens.length)
          ? i + windowTokens
          : tokens.length;
      final windowLen = end - i;

      if (windowLen < minWindowTokens) {
        // Near the tail (probe already confirmed it degenerate): keep going.
        cutTokenIndex = i;
        continue;
      }

      final distinct = <String>{};
      var charTotal = 0;
      for (var j = i; j < end; j++) {
        distinct.add(tokens[j].text);
        charTotal += tokens[j].text.length;
      }
      final ratio = distinct.length / windowLen;
      final averageTokenLength = charTotal / windowLen;

      if (ratio <= maxDistinctRatio &&
          averageTokenLength <= maxAverageTokenLength) {
        cutTokenIndex = i;
      } else {
        break;
      }
    }

    if (cutTokenIndex == null) return null;

    final cutIndex = tokens[cutTokenIndex].start;
    final suffixTokens = tokens.length - cutTokenIndex;
    final suffixChars = content.length - cutIndex;
    if (suffixTokens < minRunawayTokens || suffixChars < minRunawayChars) {
      return null;
    }

    return RepetitionCutoff(cutIndex: cutIndex, trimmedChars: suffixChars);
  }

  bool _looksDegenerate(String window) {
    final tokens = _tokenize(window);
    if (tokens.length < minWindowTokens) return false;
    final distinct = <String>{};
    var charTotal = 0;
    for (final token in tokens) {
      distinct.add(token.text);
      charTotal += token.text.length;
    }
    final ratio = distinct.length / tokens.length;
    final averageTokenLength = charTotal / tokens.length;
    return ratio <= maxDistinctRatio &&
        averageTokenLength <= maxAverageTokenLength;
  }

  List<_Token> _tokenize(String source) {
    final tokens = <_Token>[];
    final length = source.length;
    var i = 0;
    while (i < length) {
      while (i < length && _isWhitespace(source.codeUnitAt(i))) {
        i++;
      }
      if (i >= length) break;
      final start = i;
      while (i < length && !_isWhitespace(source.codeUnitAt(i))) {
        i++;
      }
      tokens.add(_Token(source.substring(start, i), start));
    }
    return tokens;
  }

  static bool _isWhitespace(int codeUnit) =>
      codeUnit == 0x20 || // space
      codeUnit == 0x09 || // tab
      codeUnit == 0x0A || // LF
      codeUnit == 0x0D || // CR
      codeUnit == 0x0C; // FF
}

/// Where a runaway tail begins, as reported by [RepetitionGuard.analyze].
class RepetitionCutoff {
  const RepetitionCutoff({required this.cutIndex, required this.trimmedChars});

  /// Offset into the analyzed content at which the runaway begins. Keep
  /// `content.substring(0, cutIndex)`; discard the rest.
  final int cutIndex;

  /// Number of characters that would be discarded (`content.length - cutIndex`).
  final int trimmedChars;
}

class _Token {
  const _Token(this.text, this.start);
  final String text;
  final int start;
}
