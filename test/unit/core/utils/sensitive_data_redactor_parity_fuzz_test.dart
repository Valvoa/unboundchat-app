// SPDX-License-Identifier: MIT
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/utils/sensitive_data_redactor.dart';

/// Randomized differential test for the three patterns that were rewritten as
/// hand-written scanners (email, sensitive query parameter, JWT).
///
/// The scanners are file-private, so both sides are driven through the public
/// [SensitiveDataRedactor.redact] / [SensitiveDataRedactor.redactGeneric]. The
/// reference reproduces the whole pipeline — the three patterns in their
/// original backtracking form, plus verbatim copies of the seven that were not
/// touched — so a mismatch can only come from the rewrite. Copying the
/// untouched seven is deliberate: a reference covering only the three would
/// leave "no other pattern can fire on this alphabet" as an argument, which is
/// exactly what this test exists to replace. Changing any pattern in the
/// redactor fails this test loudly rather than silently narrowing its reach.
void main() {
  // Verbatim copies of the patterns as they stood before the linear-time
  // rewrite. Order below matches `_redactUnbounded`.
  final legacySqlBoundParameters = RegExp(
    r',\s*parameters:(?:(?!\n#\d+\s+\S[^\n]*\()[\s\S])*',
    caseSensitive: false,
  );
  final legacyBearer = RegExp(
    r'Bearer\s+[A-Za-z0-9\-._~+/]+=*',
    caseSensitive: false,
  );
  final legacyApiKey = RegExp(r'sk-[A-Za-z0-9][A-Za-z0-9_-]{7,}');
  final legacyGoogleApiKey = RegExp(r'AIza[A-Za-z0-9_-]{20,}');
  final legacyPrefixedVendorKey = RegExp(
    r'\b(?:'
    r'AKIA[0-9A-Z]{16}'
    r'|sbp_[A-Za-z0-9]{20,}'
    r'|gh[pousr]_[A-Za-z0-9]{20,}'
    r'|xox[baprs]-[A-Za-z0-9-]{10,}'
    r'|1//0[A-Za-z0-9_-]{20,}'
    r'|rcb_[A-Za-z0-9]{20,}'
    r')',
  );
  // The three under test.
  final legacyJwt = RegExp(
    r'eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]+',
  );
  final legacySensitiveQueryParam = RegExp(
    r'([?&][^=#&\s]*(?:auth|key|token|secret)[^=&#\s]*=)[^&#\s]+',
    caseSensitive: false,
  );
  final legacyEmail = RegExp(
    r'[a-zA-Z0-9._%+\-]+@[a-zA-Z0-9.\-]+\.[a-zA-Z]{2,}',
  );
  final legacyUuid = RegExp(
    r'\b[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[1-5][0-9a-fA-F]{3}-[89abAB][0-9a-fA-F]{3}-[0-9a-fA-F]{12}\b',
  );
  final legacyWindowsUserPath = RegExp(
    r'([A-Za-z]:[\\/]+Users[\\/]+)([^\\/\s]+)([\\/][^\s"<>)]*)?',
    caseSensitive: false,
  );
  final legacyMacUserPath = RegExp(r'(/Users/)([^/\s]+)(/[^\s"<>)]*)?');
  final legacyLinuxUserPath = RegExp(r'(/home/)([^/\s]+)(/[^\s"<>)]*)?');

  String legacyUserPaths(String input) {
    var s = input.replaceAllMapped(
      legacyWindowsUserPath,
      (match) => '${match.group(1)}[USER_REDACTED]${match.group(3) ?? ''}',
    );
    s = s.replaceAllMapped(
      legacyMacUserPath,
      (match) => '${match.group(1)}[USER_REDACTED]${match.group(3) ?? ''}',
    );
    return s.replaceAllMapped(
      legacyLinuxUserPath,
      (match) => '${match.group(1)}[USER_REDACTED]${match.group(3) ?? ''}',
    );
  }

  /// The pipeline exactly as `_redactUnbounded` / `redactGeneric` ran it before
  /// the rewrite. The high-entropy sweep is not under test here, so it is
  /// reached through the redactor's own testing hook rather than copied.
  String legacyPipeline(String input, {required bool generic}) {
    String label(String specific) => generic ? '[REDACTED]' : specific;

    var s = input.replaceAll(
      legacySqlBoundParameters,
      ', parameters: [REDACTED]',
    );
    s = s.replaceAll(
      legacyBearer,
      generic ? '[REDACTED]' : 'Bearer [REDACTED]',
    );
    s = s.replaceAll(legacyApiKey, label('sk-[REDACTED]'));
    s = s.replaceAll(legacyGoogleApiKey, label('AIza[REDACTED]'));
    s = s.replaceAll(legacyPrefixedVendorKey, label('[VENDOR_KEY_REDACTED]'));
    s = s.replaceAll(legacyJwt, label('[JWT_REDACTED]'));
    s = s.replaceAll(legacyUuid, label('[UUID_REDACTED]'));
    s = s.replaceAllMapped(
      legacySensitiveQueryParam,
      (match) => '${match.group(1)}[REDACTED]',
    );
    s = legacyUserPaths(s);
    s = s.replaceAll(legacyEmail, label('[EMAIL_REDACTED]'));
    return SensitiveDataRedactor.redactHighEntropyTokensForTesting(
      s,
      replacement: label('[HIGH_ENTROPY_REDACTED]'),
    );
  }

  String escape(String value) {
    final buffer = StringBuffer();
    for (final codeUnit in value.codeUnits) {
      if (codeUnit >= 0x20 && codeUnit <= 0x7e) {
        buffer.writeCharCode(codeUnit);
      } else {
        buffer.write('\\u${codeUnit.toRadixString(16).padLeft(4, '0')}');
      }
    }
    return buffer.toString();
  }

  // U+212A KELVIN SIGN. Spelled by code point because it renders as a plain
  // `K`: `toLowerCase` folds it onto `k`, while the regex's ASCII-only
  // case-insensitive matching does not, so it is the character that catches a
  // scanner that reached for `toLowerCase` to find the keywords.
  final kelvin = String.fromCharCode(0x212a);

  const emailAlphabet = ['a', 'b', '.', '@', '-', '_', '%', '+', '1', ' '];
  final queryAlphabet = [
    '?', '&', '=', '#', //
    'k', 'e', 'y', 't', 'o', 'n', 's', 'c', 'r', 'a', 'u', 'h',
    'K', 'E', 'Y', 'T', 'O', 'N', 'S', 'C', 'R', 'A', 'U', 'H',
    kelvin,
    ' ', '\t', '\n',
  ];
  const jwtAlphabet = ['e', 'y', 'J', 'a', '1', '_', '-', '.', ' '];
  final mixedAlphabet = <String>{
    ...emailAlphabet,
    ...queryAlphabet,
    ...jwtAlphabet,
  }.toList(growable: false);

  final alphabets = <({String name, List<String> symbols})>[
    (name: 'email', symbols: emailAlphabet),
    (name: 'query', symbols: queryAlphabet),
    (name: 'jwt', symbols: jwtAlphabet),
    (name: 'mixed', symbols: mixedAlphabet),
  ];

  const seeds = [1, 2, 3, 4, 5, 6, 7, 8];
  const casesPerRun = 150;
  var totalCases = 0;
  var redactingCases = 0;

  String draw(Random random, List<String> symbols, int minimum, int maximum) {
    final length = minimum + random.nextInt(maximum - minimum + 1);
    final buffer = StringBuffer();
    for (var index = 0; index < length; index++) {
      buffer.write(symbols[random.nextInt(symbols.length)]);
    }
    return buffer.toString();
  }

  String randomCase(Random random, List<String> symbols) =>
      draw(random, symbols, 0, 48);

  final keywordChunks = [
    'key',
    'token',
    'secret',
    'auth',
    'KEY',
    'Auth',
    'sEcReT',
    '${kelvin}ey',
  ];

  // Sub-alphabets that keep a match alive, so a skeleton built from them
  // actually completes. Each is a subset of its family's alphabet.
  const emailLocalCore = ['a', 'b', '1', '.', '-', '_', '%', '+'];
  const emailDomainCore = ['a', 'b', '1', '.', '-'];
  const emailTldCore = ['a', 'b'];
  const jwtCore = ['e', 'y', 'J', 'a', '1', '_', '-'];
  final queryNameCore = [
    'k', 'e', 'y', 't', 'o', 'n', 's', 'c', 'r', 'a', 'u', 'h', //
    'K', 'E', 'Y', 'T', 'O', 'N', 'S', 'C', 'R', 'A', 'U', 'H',
    kelvin,
    '?', // not excluded from `[^=#&\s]`, so it can sit inside a name
  ];

  /// Replaces one character with an arbitrary symbol from the full alphabet.
  ///
  /// Drawing whole cases from the alphabet almost never completes an email, a
  /// JWT or a closed query parameter, so the fuzz would have been checking
  /// agreement on inputs that match nothing. Building from the cores above and
  /// then corrupting a single position instead puts roughly half the cases on a
  /// real match and lands the other half one character off it — a missing TLD
  /// letter, a `.` inside a JWT segment, a space that ends a value early — which
  /// is where a scanner and its regex would actually part company.
  String poison(Random random, String value, List<String> symbols) {
    if (value.isEmpty) return value;
    final index = random.nextInt(value.length);
    return value.replaceRange(
      index,
      index + 1,
      symbols[random.nextInt(symbols.length)],
    );
  }

  /// Cases built on the skeleton of a real match.
  String structuredCase(Random random, String family, List<String> symbols) {
    final chosen = family == 'mixed'
        ? ['email', 'query', 'jwt'][random.nextInt(3)]
        : family;
    final String skeleton;
    switch (chosen) {
      // Draw ranges straddle each pattern's own minimum rather than starting at
      // it, so lengths one below the threshold are generated too. A range that
      // starts exactly at the minimum leaves the off-by-one untested: an
      // earlier version of this file drew JWT header segments at 13 or more and
      // happily accepted a scanner that admitted 12.
      case 'email':
        skeleton =
            '${draw(random, emailLocalCore, 0, 6)}@'
            '${draw(random, emailDomainCore, 0, 5)}.'
            '${draw(random, emailTldCore, 1, 4)}';
      case 'jwt':
        // `eyJ` supplies three of the header segment's required thirteen, so a
        // draw of 10 is the boundary and 7 is comfortably under it.
        skeleton =
            'eyJ${draw(random, jwtCore, 7, 16)}.'
            '${draw(random, jwtCore, 8, 14)}.'
            '${draw(random, jwtCore, 0, 8)}';
      default:
        final lead = random.nextBool() ? '?' : '&';
        final keyword = keywordChunks[random.nextInt(keywordChunks.length)];
        skeleton =
            '$lead${draw(random, queryNameCore, 0, 4)}$keyword'
            '${draw(random, queryNameCore, 0, 4)}='
            '${draw(random, queryNameCore, 0, 6)}';
    }
    return random.nextBool() ? skeleton : poison(random, skeleton, symbols);
  }

  void checkCase(String input, String seedLabel, int index) {
    final reason = 'seed=$seedLabel case=$index input="${escape(input)}"';
    final redacted = SensitiveDataRedactor.redact(input);
    if (redacted != input) redactingCases++;
    expect(
      redacted,
      legacyPipeline(input, generic: false),
      reason: 'redact mismatch: $reason',
    );
    expect(
      SensitiveDataRedactor.redactGeneric(input),
      legacyPipeline(input, generic: true),
      reason: 'redactGeneric mismatch: $reason',
    );
  }

  group('SensitiveDataRedactor differential fuzz', () {
    for (final alphabet in alphabets) {
      for (final seed in seeds) {
        test('${alphabet.name} alphabet, seed $seed', () {
          final random = Random(seed);
          for (var index = 0; index < casesPerRun; index++) {
            checkCase(
              randomCase(random, alphabet.symbols),
              '${alphabet.name}/$seed',
              index,
            );
            checkCase(
              structuredCase(random, alphabet.name, alphabet.symbols),
              '${alphabet.name}-structured/$seed',
              index,
            );
            totalCases += 2;
          }
        });
      }
    }

    // Targeted at the scanner's skip-to-name-end step, which is the one place
    // it moves by more than a character on a failed match.
    //
    // Two things have to hold. An inner `?` must fail for the same reason the
    // outer delimiter did — `?` is not excluded from `[^=#&\s]`, so it sits
    // inside the name run. And the skip must land *on* the character that ended
    // the run, never past it: when a name ends at a `&` rather than an `=`,
    // skipping one further would step over that `&` and lose the parameter
    // behind it. So the separators below include the run-ending characters, and
    // a keyword-bearing parameter is appended behind them.
    final nameChunks = [
      'key',
      'token',
      'secret',
      'auth',
      'KEY',
      'Token',
      'sEcReT',
      'nonsense',
      'cr',
      '',
      'hunk',
      'a',
      '${kelvin}ey',
    ];
    const tails = ['=v', '=', '', '==v', '=v&key=w', '=v#f', '=v ', '=v\tx'];
    // `?` stays inside a name run; the rest end it, and are the cases where
    // skipping past the run-ending character would lose a parameter.
    const separators = ['?', '&', '#', ' ', '\t', '\n', '='];
    // Appended behind a possibly-failing name so there is always something to
    // lose if the skip overshoots.
    const trailers = ['', '&key=w', '&nope=w', '?token=w', '#key=w', ' key=w'];

    for (final seed in seeds) {
      test('delimiters inside and around parameter names, seed $seed', () {
        final random = Random(seed);
        for (var index = 0; index < 100; index++) {
          final buffer = StringBuffer(random.nextBool() ? '?' : '&');
          final segmentCount = 1 + random.nextInt(4);
          for (var part = 0; part < segmentCount; part++) {
            if (part > 0) {
              buffer.write(separators[random.nextInt(separators.length)]);
            }
            buffer.write(nameChunks[random.nextInt(nameChunks.length)]);
          }
          buffer.write(tails[random.nextInt(tails.length)]);
          buffer.write(trailers[random.nextInt(trailers.length)]);
          checkCase(buffer.toString(), 'delimiters/$seed', index);
          totalCases++;
        }
      });
    }

    // Declared last so it runs after the generators above: pins how much input
    // the fuzz actually compared, so a future edit cannot quietly shrink it.
    //
    // The second assertion is the one that matters. Agreement on inputs nothing
    // matches is worth nothing, so this fails if the generators drift into an
    // alphabet or a length distribution where the redactor rarely fires.
    test('compared the full case budget on inputs that actually redact', () {
      expect(
        totalCases,
        alphabets.length * seeds.length * casesPerRun * 2 + seeds.length * 100,
      );
      // A fifth, not a half: the generators deliberately spend cases on lengths
      // just under each pattern's minimum, which cannot redact by design. The
      // bar only has to be high enough to catch the generators drifting back to
      // near-vacuous — the first version of this file redacted on 9% of cases.
      expect(redactingCases, greaterThan(totalCases ~/ 5));
    });
  });
}
