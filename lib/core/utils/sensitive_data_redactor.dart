// SPDX-License-Identifier: MIT
/// Redacts sensitive data (API keys, tokens, emails) from arbitrary strings.
///
/// Used by [AppLogger], [SentryService], and the agent-test [SessionLogger]
/// so all three share a single source of truth for redaction patterns.
///
/// Two output styles are supported:
/// - [redact] preserves a category label (`Bearer [REDACTED]`,
///   `[EMAIL_REDACTED]`) so logs remain diagnosable.
/// - [redactGeneric] collapses every match to `[REDACTED]` for callers
///   that already used that style (e.g. Sentry breadcrumbs).
final class _HighEntropyTokenPattern implements Pattern {
  const _HighEntropyTokenPattern();

  @override
  Match? matchAsPrefix(String string, [int start = 0]) {
    RangeError.checkValueInInterval(start, 0, string.length, 'start');
    if (start == string.length || !_isTokenCodeUnit(string.codeUnitAt(start))) {
      return null;
    }

    var index = start;
    var hasLowercase = false;
    var hasUppercase = false;
    var hasDigit = false;
    while (index < string.length &&
        _isTokenCodeUnit(string.codeUnitAt(index))) {
      final codeUnit = string.codeUnitAt(index);
      hasLowercase |= codeUnit >= 0x61 && codeUnit <= 0x7a;
      hasUppercase |= codeUnit >= 0x41 && codeUnit <= 0x5a;
      hasDigit |= codeUnit >= 0x30 && codeUnit <= 0x39;
      index++;
    }
    if (index - start < 32 || !hasLowercase || !hasUppercase || !hasDigit) {
      return null;
    }
    return _ScannedMatch(string, this, start, index);
  }

  @override
  Iterable<Match> allMatches(String string, [int start = 0]) sync* {
    RangeError.checkValueInInterval(start, 0, string.length, 'start');
    var index = start;
    while (index < string.length) {
      while (index < string.length &&
          !_isTokenCodeUnit(string.codeUnitAt(index))) {
        index++;
      }
      final runStart = index;
      var hasLowercase = false;
      var hasUppercase = false;
      var hasDigit = false;
      while (index < string.length &&
          _isTokenCodeUnit(string.codeUnitAt(index))) {
        final codeUnit = string.codeUnitAt(index);
        hasLowercase |= codeUnit >= 0x61 && codeUnit <= 0x7a;
        hasUppercase |= codeUnit >= 0x41 && codeUnit <= 0x5a;
        hasDigit |= codeUnit >= 0x30 && codeUnit <= 0x39;
        index++;
      }
      if (index - runStart >= 32 && hasLowercase && hasUppercase && hasDigit) {
        yield _ScannedMatch(string, this, runStart, index);
      }
    }
  }

  static bool _isTokenCodeUnit(int codeUnit) =>
      (codeUnit >= 0x41 && codeUnit <= 0x5a) ||
      (codeUnit >= 0x61 && codeUnit <= 0x7a) ||
      (codeUnit >= 0x30 && codeUnit <= 0x39) ||
      codeUnit == 0x5f ||
      codeUnit == 0x2d ||
      codeUnit == 0x2b ||
      codeUnit == 0x3d;
}

/// Matches `[a-zA-Z0-9._%+\-]+@[a-zA-Z0-9.\-]+\.[a-zA-Z]{2,}` in one pass.
///
/// The regex form retried the whole pattern from every start position, so a
/// long run of local-part characters with no completing `@domain` made each of
/// n positions consume the rest of the run before failing. On a capped 64 KB
/// log line that is tens of seconds on the UI isolate.
///
/// This anchors on `@` — rare, and by construction at most one per candidate —
/// then walks outward: left to the start of the local-part run, right across
/// the single domain run. `@` belongs to neither character class, so the runs
/// either side of distinct `@`s are disjoint and nothing is scanned twice.
final class _EmailPattern implements Pattern {
  const _EmailPattern();

  @override
  Match? matchAsPrefix(String string, [int start = 0]) {
    RangeError.checkValueInInterval(start, 0, string.length, 'start');
    if (start == string.length || !_isLocalCodeUnit(string.codeUnitAt(start))) {
      return null;
    }

    var at = start;
    while (at < string.length && _isLocalCodeUnit(string.codeUnitAt(at))) {
      at++;
    }
    // The greedy local part has to end exactly on the `@` for the match to
    // begin at `start`.
    if (at == string.length || string.codeUnitAt(at) != 0x40) return null;
    final end = _domainEnd(string, at);
    return end < 0 ? null : _ScannedMatch(string, this, start, end);
  }

  @override
  Iterable<Match> allMatches(String string, [int start = 0]) sync* {
    RangeError.checkValueInInterval(start, 0, string.length, 'start');
    var searchStart = start;
    var at = start;
    while (at < string.length) {
      if (string.codeUnitAt(at) != 0x40) {
        at++;
        continue;
      }

      var localStart = at;
      while (localStart > searchStart &&
          _isLocalCodeUnit(string.codeUnitAt(localStart - 1))) {
        localStart--;
      }
      final end = localStart == at ? -1 : _domainEnd(string, at);
      if (end < 0) {
        at++;
        continue;
      }

      yield _ScannedMatch(string, this, localStart, end);
      searchStart = end;
      at = end;
    }
  }

  /// End of `[a-zA-Z0-9.\-]+\.[a-zA-Z]{2,}` following the `@` at [at], or -1.
  ///
  /// Greedy `[domain]+` takes the longest prefix it can, so the dot the regex
  /// settles on is the rightmost one with at least two trailing letters. Each
  /// candidate dot's letter run sits between it and the next non-letter, so the
  /// candidates partition the domain run rather than re-walking it.
  static int _domainEnd(String string, int at) {
    var runEnd = at + 1;
    while (runEnd < string.length &&
        _isDomainCodeUnit(string.codeUnitAt(runEnd))) {
      runEnd++;
    }
    for (var dot = runEnd - 1; dot >= at + 2; dot--) {
      if (string.codeUnitAt(dot) != 0x2e) continue;
      var lettersEnd = dot + 1;
      while (lettersEnd < runEnd &&
          _isLetterCodeUnit(string.codeUnitAt(lettersEnd))) {
        lettersEnd++;
      }
      if (lettersEnd - dot - 1 >= 2) return lettersEnd;
    }
    return -1;
  }

  static bool _isLocalCodeUnit(int codeUnit) =>
      _isLetterCodeUnit(codeUnit) ||
      (codeUnit >= 0x30 && codeUnit <= 0x39) ||
      codeUnit == 0x2e ||
      codeUnit == 0x5f ||
      codeUnit == 0x25 ||
      codeUnit == 0x2b ||
      codeUnit == 0x2d;

  static bool _isDomainCodeUnit(int codeUnit) =>
      _isLetterCodeUnit(codeUnit) ||
      (codeUnit >= 0x30 && codeUnit <= 0x39) ||
      codeUnit == 0x2e ||
      codeUnit == 0x2d;

  static bool _isLetterCodeUnit(int codeUnit) =>
      (codeUnit >= 0x41 && codeUnit <= 0x5a) ||
      (codeUnit >= 0x61 && codeUnit <= 0x7a);
}

/// Matches `eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]+` in one
/// pass.
///
/// `eyJ` is itself made of base64url characters, so `eyJeyJeyJ…` gave the regex
/// n/3 anchors, and at each one `{10,}` consumed the whole run and then gave a
/// character back at a time hunting a `.` that was never there — the same
/// quadratic shape as the email pattern, reached by a payload a provider error
/// body can plausibly carry.
///
/// Because `.` is outside the segment class, `{10,}` can only ever end at the
/// end of its run: any shorter prefix is followed by another segment character,
/// not a dot. That turns each segment into a length check, and lets a failed
/// anchor skip its entire run — every later `eyJ` inside it shares that run's
/// end and is strictly shorter, so none of them can match either.
final class _JwtPattern implements Pattern {
  const _JwtPattern();

  static const String _prefix = 'eyJ';

  @override
  Match? matchAsPrefix(String string, [int start = 0]) {
    RangeError.checkValueInInterval(start, 0, string.length, 'start');
    if (!string.startsWith(_prefix, start)) return null;
    final end = _matchEnd(string, start, _runEnd(string, start));
    return end < 0 ? null : _ScannedMatch(string, this, start, end);
  }

  @override
  Iterable<Match> allMatches(String string, [int start = 0]) sync* {
    RangeError.checkValueInInterval(start, 0, string.length, 'start');
    var index = start;
    while (index < string.length) {
      final anchor = string.indexOf(_prefix, index);
      if (anchor < 0) return;

      final firstEnd = _runEnd(string, anchor);
      final end = _matchEnd(string, anchor, firstEnd);
      if (end < 0) {
        index = firstEnd;
        continue;
      }

      yield _ScannedMatch(string, this, anchor, end);
      index = end;
    }
  }

  /// End of the JWT anchored at [start] whose first run ends at [firstEnd],
  /// or -1.
  static int _matchEnd(String string, int start, int firstEnd) {
    // 3 prefix characters plus the `{10,}` the header segment must carry.
    if (firstEnd - start < 13 ||
        firstEnd == string.length ||
        string.codeUnitAt(firstEnd) != 0x2e) {
      return -1;
    }

    final secondEnd = _runEnd(string, firstEnd + 1);
    if (secondEnd - firstEnd - 1 < 10 ||
        secondEnd == string.length ||
        string.codeUnitAt(secondEnd) != 0x2e) {
      return -1;
    }

    final thirdEnd = _runEnd(string, secondEnd + 1);
    return thirdEnd > secondEnd + 1 ? thirdEnd : -1;
  }

  static int _runEnd(String string, int from) {
    var index = from;
    while (index < string.length &&
        _isSegmentCodeUnit(string.codeUnitAt(index))) {
      index++;
    }
    return index;
  }

  static bool _isSegmentCodeUnit(int codeUnit) =>
      (codeUnit >= 0x41 && codeUnit <= 0x5a) ||
      (codeUnit >= 0x61 && codeUnit <= 0x7a) ||
      (codeUnit >= 0x30 && codeUnit <= 0x39) ||
      codeUnit == 0x5f ||
      codeUnit == 0x2d;
}

/// One-pass replacement for
/// `([?&][^=#&\s]*(?:auth|key|token|secret)[^=&#\s]*=)[^&#\s]+`.
///
/// The regex had two `*` quantifiers over the same character set with only the
/// keyword alternation between them, so a `?` followed by a long parameter name
/// with no `=` cost every split point against every keyword occurrence, and the
/// whole attempt was repeated from each later delimiter.
///
/// The keywords are letters, so they can never cross the parameter-name run;
/// that collapses both quantifiers into a single scan of the run plus one
/// keyword search over it. A delimiter that fails skips to the end of its run,
/// which is sound because the only delimiter that can occur inside a name run
/// is `?` (`&` is excluded from the class), and a `?` there yields a strictly
/// shorter name ending at the same place — so it fails for the same reason.
final class _SensitiveQueryParamScanner {
  const _SensitiveQueryParamScanner._();

  static const List<String> _keywords = ['auth', 'key', 'token', 'secret'];

  static String redact(String input, String replacement) {
    StringBuffer? buffer;
    var copiedTo = 0;
    var index = 0;
    while (index < input.length) {
      final codeUnit = input.codeUnitAt(index);
      if (codeUnit != 0x3f && codeUnit != 0x26) {
        index++;
        continue;
      }

      var nameEnd = index + 1;
      while (nameEnd < input.length &&
          _isNameCodeUnit(input.codeUnitAt(nameEnd))) {
        nameEnd++;
      }
      if (nameEnd == input.length ||
          input.codeUnitAt(nameEnd) != 0x3d ||
          !_containsKeyword(input, index + 1, nameEnd)) {
        index = nameEnd;
        continue;
      }

      var valueEnd = nameEnd + 1;
      while (valueEnd < input.length &&
          _isValueCodeUnit(input.codeUnitAt(valueEnd))) {
        valueEnd++;
      }
      if (valueEnd == nameEnd + 1) {
        index = nameEnd;
        continue;
      }

      buffer ??= StringBuffer();
      buffer.write(input.substring(copiedTo, nameEnd + 1));
      buffer.write(replacement);
      copiedTo = valueEnd;
      index = valueEnd;
    }

    if (buffer == null) return input;
    buffer.write(input.substring(copiedTo));
    return buffer.toString();
  }

  static bool _containsKeyword(String input, int start, int end) {
    for (var index = start; index < end; index++) {
      for (final keyword in _keywords) {
        if (_matchesAsciiIgnoreCase(input, index, end, keyword)) return true;
      }
    }
    return false;
  }

  /// Deliberately ASCII-only: the regex ran in ECMAScript's non-unicode
  /// case-insensitive mode, which folds `A-Z` and nothing else, so folding
  /// U+212A KELVIN SIGN onto `k` the way `toLowerCase` does would redact a
  /// parameter the old pattern left alone.
  static bool _matchesAsciiIgnoreCase(
    String input,
    int start,
    int end,
    String lowercaseKeyword,
  ) {
    if (end - start < lowercaseKeyword.length) return false;
    for (var offset = 0; offset < lowercaseKeyword.length; offset++) {
      var codeUnit = input.codeUnitAt(start + offset);
      if (codeUnit >= 0x41 && codeUnit <= 0x5a) codeUnit += 0x20;
      if (codeUnit != lowercaseKeyword.codeUnitAt(offset)) return false;
    }
    return true;
  }

  static bool _isNameCodeUnit(int codeUnit) =>
      codeUnit != 0x3d && _isValueCodeUnit(codeUnit);

  static bool _isValueCodeUnit(int codeUnit) =>
      codeUnit != 0x23 && codeUnit != 0x26 && !_isRegExpWhitespace(codeUnit);

  /// Whitespace exactly as ECMAScript `\s` defines it, so the scanner cuts a
  /// parameter at the same characters `[^=#&\s]` did.
  static bool _isRegExpWhitespace(int codeUnit) {
    switch (codeUnit) {
      case 0x09:
      case 0x0a:
      case 0x0b:
      case 0x0c:
      case 0x0d:
      case 0x20:
      case 0xa0:
      case 0x1680:
      case 0x2028:
      case 0x2029:
      case 0x202f:
      case 0x205f:
      case 0x3000:
      case 0xfeff:
        return true;
      default:
        return codeUnit >= 0x2000 && codeUnit <= 0x200a;
    }
  }
}

final class _ScannedMatch implements Match {
  const _ScannedMatch(this.input, this.pattern, this.start, this.end);

  @override
  final String input;

  @override
  final Pattern pattern;

  @override
  final int start;

  @override
  final int end;

  @override
  int get groupCount => 0;

  @override
  String? group(int group) => group == 0 ? input.substring(start, end) : null;

  @override
  String? operator [](int group) => this.group(group);

  @override
  List<String?> groups(List<int> groupIndices) =>
      groupIndices.map(group).toList(growable: false);
}

class SensitiveDataRedactor {
  SensitiveDataRedactor._();

  static final RegExp _bearer = RegExp(
    r'Bearer\s+[A-Za-z0-9\-._~+/]+=*',
    caseSensitive: false,
  );

  /// Bound values of a failing SQL statement.
  ///
  /// `SqliteException.toString()` appends `, parameters: <values>` after the
  /// causing statement, so a failed conversation write would otherwise put the
  /// row's title, model id and agent settings into the log — exactly the
  /// content the diagnostic export promises never to carry. The statement
  /// itself uses `?` placeholders and names the table and columns, which is
  /// the part worth keeping, so only the values are dropped.
  ///
  /// Consumes to the end of the input because bound values themselves may
  /// contain newlines (message bodies usually do), so a single-line bound
  /// would leak every line after the first. The parameter list is the final
  /// component of `SqliteException.toString()`, and [AppLogger] redacts the
  /// error text and the stack trace as separate strings, so there is normally
  /// no trailing diagnosable content to preserve.
  ///
  /// Stack-shaped text can also be bound content. Never infer a trusted stack
  /// boundary inside an error string; callers supply stacks independently.
  static final RegExp _sqlBoundParameters = RegExp(
    r',\s*parameters:[\s\S]*',
    caseSensitive: false,
  );

  // Lower bound is deliberately short. The previous `{18,}` let short
  // self-hosted and test keys through untouched; the entropy sweep below is
  // the real backstop, but a known prefix should never depend on it.
  static final RegExp _apiKey = RegExp(r'sk-[A-Za-z0-9][A-Za-z0-9_-]{7,}');
  static final RegExp _googleApiKey = RegExp(r'AIza[A-Za-z0-9_-]{20,}');

  /// Vendor key prefixes that carry no other distinguishing shape.
  ///
  /// Each is a credential the app or its tooling can plausibly hold, and each
  /// would otherwise reach the log intact whenever a provider echoes it back
  /// in an error body.
  static final RegExp _prefixedVendorKey = RegExp(
    r'\b(?:'
    r'AKIA[0-9A-Z]{16}' // AWS access key id
    r'|sbp_[A-Za-z0-9]{20,}' // Supabase personal access token
    r'|gh[pousr]_[A-Za-z0-9]{20,}' // GitHub tokens
    r'|xox[baprs]-[A-Za-z0-9-]{10,}' // Slack tokens
    r'|1//0[A-Za-z0-9_-]{20,}' // Google OAuth refresh token
    r'|rcb_[A-Za-z0-9]{20,}' // RevenueCat billing key
    r')',
  );

  /// Catch-all for opaque credentials nobody has enumerated yet.
  ///
  /// Mistral, Cohere, Groq and most self-hosted gateways issue bare
  /// high-entropy strings with no prefix, so a denylist of known vendors will
  /// always trail reality. Requiring length plus all three character classes
  /// keeps this off Dart symbols, snake_case identifiers, hex digests, model
  /// slugs (which contain `/`), and ordinary prose, while still catching the
  /// shape every opaque key shares.
  static const int maxInputChars = 64 * 1024;
  static const int boundedRedactionSafetyMargin = 128;
  static const Pattern _highEntropyToken = _HighEntropyTokenPattern();
  static String redactHighEntropyTokensForTesting(
    String input, {
    String replacement = '[REDACTED]',
  }) => input.replaceAll(_highEntropyToken, replacement);
  static const Pattern _jwt = _JwtPattern();
  static const Pattern _email = _EmailPattern();
  static final RegExp _uuid = RegExp(
    r'\b[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[1-5][0-9a-fA-F]{3}-[89abAB][0-9a-fA-F]{3}-[0-9a-fA-F]{12}\b',
  );
  static final RegExp _windowsUserPath = RegExp(
    r'([A-Za-z]:[\\/]+Users[\\/]+)([^\\/\s]+)([\\/][^\s"<>)]*)?',
    caseSensitive: false,
  );
  static final RegExp _macUserPath = RegExp(
    r'(/Users/)([^/\s]+)(/[^\s"<>)]*)?',
  );
  static final RegExp _linuxUserPath = RegExp(
    r'(/home/)([^/\s]+)(/[^\s"<>)]*)?',
  );
  static final RegExp _sensitiveKey = RegExp(
    r'(auth|key|token|secret|passphrase|password|credential|cookie|bearer)',
    caseSensitive: false,
  );

  // Export is a stricter boundary than local storage. Remove the entire
  // location, including source locations in stacks, rather than just a user.
  static final _quotedExportPath = RegExp(
    r'''(["'])[^\r\n"']*[\\/][^\r\n"']*\1''',
  );
  static final _exportPath = RegExp(
    r'''(?<![A-Za-z0-9_:/\\])(?:file://|package:|[A-Za-z]:[\\/]|\\\\|(?:\.{1,2}|~)?/)[^\s"'<>),;]*''',
  );

  static final _relativeExportPath = RegExp(
    r'''(?<![A-Za-z0-9_:/\\])(?:[^\s/\\:"'<>),;=]+[\\/])+(?:[^\s/\\:"'<>),;=]+)?(?::\d+(?::\d+)?)?''',
  );

  /// Removes filesystem and source paths from diagnostic exports, including
  /// legacy retained entries that predate the stricter content contract.
  static String redactExportPaths(String input) => input
      .replaceAll(_quotedExportPath, '[PATH_REDACTED]')
      .replaceAll(_exportPath, '[PATH_REDACTED]')
      .replaceAll(_relativeExportPath, '[PATH_REDACTED]');

  /// Redact with category-specific replacement tokens.
  static String redact(String input) {
    if (input.length <= maxInputChars) {
      return _redactUnbounded(input);
    }

    final droppedChars = input.length - maxInputChars;
    const scanLimit = maxInputChars + boundedRedactionSafetyMargin;
    final scanEnd = scanLimit < input.length ? scanLimit : input.length;
    final redacted = _redactUnbounded(input.substring(0, scanEnd));
    final boundedRedacted = redacted.length <= maxInputChars
        ? redacted
        : redacted.substring(0, maxInputChars);
    return '$boundedRedacted\n[truncated $droppedChars chars]';
  }

  /// Redacts only enough input to produce an already-bounded diagnostic value.
  ///
  /// The margin lets a token crossing the output boundary be recognized without
  /// making callers scan an otherwise unbounded payload.
  static String redactBounded(
    String input, {
    required int maxChars,
    int safetyMargin = boundedRedactionSafetyMargin,
  }) {
    RangeError.checkNotNegative(maxChars, 'maxChars');
    RangeError.checkNotNegative(safetyMargin, 'safetyMargin');
    if (input.length <= maxChars) {
      return redact(input);
    }

    final retainedChars = maxChars + safetyMargin;
    final retainedEnd = retainedChars < input.length
        ? retainedChars
        : input.length;
    final redacted = _redactUnbounded(input.substring(0, retainedEnd));
    return redacted.length <= maxChars
        ? redacted
        : redacted.substring(0, maxChars);
  }

  static String _redactUnbounded(String input) {
    var s = input;
    // First: this one deletes a whole span rather than a matched token, so
    // running it before the others keeps arbitrary row content from having to
    // survive every later pattern on its own merits.
    s = s.replaceAll(_sqlBoundParameters, ', parameters: [REDACTED]');
    s = s.replaceAll(_bearer, 'Bearer [REDACTED]');
    s = s.replaceAll(_apiKey, 'sk-[REDACTED]');
    s = s.replaceAll(_googleApiKey, 'AIza[REDACTED]');
    s = s.replaceAll(_prefixedVendorKey, '[VENDOR_KEY_REDACTED]');
    s = s.replaceAll(_jwt, '[JWT_REDACTED]');
    s = s.replaceAll(_uuid, '[UUID_REDACTED]');
    s = _redactSensitiveQueryParams(s);
    s = _redactUserPaths(s);
    s = s.replaceAll(_email, '[EMAIL_REDACTED]');
    // Last: the entropy sweep is the catch-all, so every better-labelled
    // pattern gets first refusal. Its replacement token carries no digits and
    // therefore cannot re-match on a second pass.
    s = s.replaceAll(_highEntropyToken, '[HIGH_ENTROPY_REDACTED]');
    return s;
  }

  /// Redact with a single `[REDACTED]` token (legacy Sentry behavior).
  static String? redactGeneric(String? input) {
    if (input == null) return null;
    var s = input;
    s = s.replaceAll(_sqlBoundParameters, ', parameters: [REDACTED]');
    s = s.replaceAll(_bearer, '[REDACTED]');
    s = s.replaceAll(_apiKey, '[REDACTED]');
    s = s.replaceAll(_googleApiKey, '[REDACTED]');
    s = s.replaceAll(_prefixedVendorKey, '[REDACTED]');
    s = s.replaceAll(_jwt, '[REDACTED]');
    s = s.replaceAll(_uuid, '[REDACTED]');
    s = _redactSensitiveQueryParams(s);
    s = _redactUserPaths(s);
    s = s.replaceAll(_email, '[REDACTED]');
    s = s.replaceAll(_highEntropyToken, '[REDACTED]');
    return s;
  }

  /// Recursively redact strings in JSON-like values.
  ///
  /// Map values under sensitive keys are fully replaced because those values
  /// are commonly opaque credentials that may not match known token patterns.
  static dynamic redactValue(dynamic value, {bool generic = false}) {
    if (value == null) return null;
    if (value is String) {
      return generic ? redactGeneric(value) : redact(value);
    }
    if (value is Map) {
      return value.map((key, child) {
        final keyString = key.toString();
        if (_sensitiveKey.hasMatch(keyString)) {
          return MapEntry(key, '[REDACTED]');
        }
        return MapEntry(key, redactValue(child, generic: generic));
      });
    }
    if (value is Iterable) {
      return value
          .map((child) => redactValue(child, generic: generic))
          .toList();
    }
    return value;
  }

  static bool isSensitiveKey(String key) => _sensitiveKey.hasMatch(key);

  static String _redactSensitiveQueryParams(String input) =>
      _SensitiveQueryParamScanner.redact(input, '[REDACTED]');

  static String _redactUserPaths(String input) {
    var s = input;
    s = s.replaceAllMapped(_windowsUserPath, (match) {
      return '${match.group(1)}[USER_REDACTED]${match.group(3) ?? ''}';
    });
    s = s.replaceAllMapped(_macUserPath, (match) {
      return '${match.group(1)}[USER_REDACTED]${match.group(3) ?? ''}';
    });
    s = s.replaceAllMapped(_linuxUserPath, (match) {
      return '${match.group(1)}[USER_REDACTED]${match.group(3) ?? ''}';
    });
    return s;
  }
}
