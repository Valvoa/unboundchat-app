// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/utils/sensitive_data_redactor.dart';

String _repeat(String value, int count) => List.filled(count, value).join();

/// Builds exactly [totalChars] characters by tiling [unit], cutting the final
/// repeat short when the unit does not divide the length.
String _fill(String unit, int totalChars) =>
    _repeat(unit, (totalChars / unit.length).ceil()).substring(0, totalChars);

void main() {
  group('SensitiveDataRedactor high-entropy scanner', () {
    final legacyPattern = RegExp(
      r'(?=[A-Za-z0-9_\-+=]{32,})'
      r'(?=[A-Za-z0-9_\-+=]*[a-z])'
      r'(?=[A-Za-z0-9_\-+=]*[A-Z])'
      r'(?=[A-Za-z0-9_\-+=]*[0-9])'
      r'[A-Za-z0-9_\-+=]{32,}',
    );

    final equivalenceCases = <({String name, String input})>[
      (
        name: 'OpenRouter key',
        input: 'sk-or-v1-AbCdEf0123456789AbCdEf0123456789AbCdEf0123456789',
      ),
      (
        name: 'OpenAI project key',
        input: 'sk-proj-AbCdEf0123456789AbCdEf0123456789AbCdEf0123456789',
      ),
      (name: 'Google key', input: 'AIzaSyAbCdEf0123456789AbCdEf0123456789AbCd'),
      (name: 'Groq key', input: 'gsk_AbCdEf0123456789AbCdEf0123456789AbCdEf'),
      (name: 'xAI key', input: 'xai-AbCdEf0123456789AbCdEf0123456789AbCdEf'),
      (
        name: 'Hugging Face key',
        input: 'hf_AbCdEf0123456789AbCdEf0123456789AbCdEf',
      ),
      (
        name: 'JWT',
        input:
            'eyJhbGciOiJIUzI1NiJ9.'
            'eyJzdWIiOiIxMjM0NTY3ODkwIiwibmFtZSI6IkphbmUifQ.'
            'AbCdEf0123456789AbCdEf0123456789',
      ),
      (name: 'UUID', input: '550e8400-e29b-41d4-a716-446655440000'),
      (name: 'email', input: 'person.name+chat@example.test'),
      (name: 'Unix path', input: '/home/person/Documents/private.txt'),
      (name: 'Windows path', input: r'C:\Users\Person\private.txt'),
      (name: 'lowercase base64', input: _repeat('a', 256)),
      (name: 'hex digest', input: _repeat('0123456789abcdef', 8)),
      (name: 'uppercase and digits only', input: _repeat('A1', 128)),
      (
        name: 'ordinary prose',
        input: 'A normal diagnostic message with short identifiers.',
      ),
      (
        name: 'token between delimiters',
        input: 'before:AbCdEf0123456789AbCdEf0123456789:after',
      ),
    ];

    for (final testCase in equivalenceCases) {
      test('matches legacy output for ${testCase.name}', () {
        final legacyOutput = testCase.input.replaceAll(
          legacyPattern,
          '[REDACTED]',
        );
        final scannerOutput =
            SensitiveDataRedactor.redactHighEntropyTokensForTesting(
              testCase.input,
            );

        expect(scannerOutput, legacyOutput);
      });
    }

    test('handles a pathological non-matching run in linear time', () {
      final input = _repeat('A1', 100000);
      final stopwatch = Stopwatch()..start();

      final output = SensitiveDataRedactor.redactHighEntropyTokensForTesting(
        input,
      );

      stopwatch.stop();
      expect(output, input);
      expect(stopwatch.elapsed, lessThan(const Duration(seconds: 5)));
    });
  });

  group('SensitiveDataRedactor input cap', () {
    test(
      'redacts the retained prefix and reports the original dropped count',
      () {
        final secret = _repeat('Ab1', 20);
        final input =
            '$secret${_repeat('x', SensitiveDataRedactor.maxInputChars * 3)}';
        final expectedDropped =
            input.length - SensitiveDataRedactor.maxInputChars;

        final output = SensitiveDataRedactor.redact(input);

        expect(output, isNot(contains(secret)));
        expect(output, contains('[truncated $expectedDropped chars]'));
        expect(
          output.length,
          lessThan(SensitiveDataRedactor.maxInputChars + 64),
        );
      },
    );

    test('bounded redaction never exceeds the caller limit', () {
      final input =
          '${_repeat('A1', 100000)}'
          'AbCdEf0123456789AbCdEf0123456789';
      final stopwatch = Stopwatch()..start();

      final output = SensitiveDataRedactor.redactBounded(input, maxChars: 500);

      stopwatch.stop();
      expect(output.length, lessThanOrEqualTo(500));
      expect(stopwatch.elapsed, lessThan(const Duration(seconds: 5)));
    });

    test('bounded redaction catches a secret crossing the output cut', () {
      final input =
          '${_repeat('x', 480)}:'
          '${_repeat('Ab1', 30)}:${_repeat('y', 100)}';
      final fullyRedacted = SensitiveDataRedactor.redact(input);
      final expected = fullyRedacted.length <= 500
          ? fullyRedacted
          : fullyRedacted.substring(0, 500);

      final output = SensitiveDataRedactor.redactBounded(input, maxChars: 500);

      expect(output, expected);
      expect(output, isNot(contains(_repeat('Ab1', 6))));
    });
  });

  // Adversarial inputs that match nothing. Each shape is one a backtracking
  // engine rescans from every start position, so a pattern with overlapping
  // quantifiers turns the full input cap into a multi-second UI freeze. The
  // whole pipeline is exercised, not a single pattern, because that is what a
  // logging caller actually pays for.
  group('SensitiveDataRedactor adversarial pipeline input', () {
    const cap = SensitiveDataRedactor.maxInputChars;
    const budget = Duration(milliseconds: 500);
    const caseTimeout = Timeout(Duration(seconds: 90));

    final cases = <({String name, String input})>[
      (name: 'email local-part run with no at sign', input: _fill('a', cap)),
      (name: 'at signs with no completing domain', input: _fill('aaaa@', cap)),
      (name: 'dotted local-part run', input: _fill('a.', cap)),
      (
        name: 'local-part run followed by a dotted domain run',
        input: '${_fill('a', cap ~/ 2)}@${_fill('a.', cap ~/ 2 - 1)}',
      ),
      (
        name: 'query key repeats with no equals',
        input: '?${_fill('key', cap - 1)}',
      ),
      (
        name: 'query token repeats with no equals',
        input: '?${_fill('token', cap - 1)}',
      ),
      (
        name: 'query secret repeats with no equals',
        input: '?${_fill('secret', cap - 1)}',
      ),
      (name: 'jwt prefix repeats with no dot', input: _fill('eyJ', cap)),
    ];

    for (final testCase in cases) {
      test('redacts ${testCase.name} within the budget', () {
        expect(testCase.input.length, cap);
        final stopwatch = Stopwatch()..start();

        final output = SensitiveDataRedactor.redact(testCase.input);

        stopwatch.stop();
        expect(output, testCase.input);
        expect(stopwatch.elapsed, lessThan(budget));
      }, timeout: caseTimeout);
    }

    // The same shapes straddling the truncation cut, so the run the engine
    // rescans spans the retained prefix and the safety margin.
    final boundaryCases = <({String name, String input})>[
      (name: 'email local-part run', input: _fill('a', cap * 2)),
      (name: 'query key repeats', input: '?${_fill('key', cap * 2)}'),
      (name: 'jwt prefix repeats', input: _fill('eyJ', cap * 2)),
    ];

    for (final testCase in boundaryCases) {
      test(
        'truncating redact handles ${testCase.name} within the budget',
        () {
          final stopwatch = Stopwatch()..start();

          final output = SensitiveDataRedactor.redact(testCase.input);

          stopwatch.stop();
          expect(output, startsWith(testCase.input.substring(0, 256)));
          expect(output, contains('[truncated '));
          expect(stopwatch.elapsed, lessThan(budget));
        },
        timeout: caseTimeout,
      );

      test(
        'bounded redact handles ${testCase.name} within the budget',
        () {
          final stopwatch = Stopwatch()..start();

          final output = SensitiveDataRedactor.redactBounded(
            testCase.input,
            maxChars: cap,
          );

          stopwatch.stop();
          expect(output.length, lessThanOrEqualTo(cap));
          expect(stopwatch.elapsed, lessThan(budget));
        },
        timeout: caseTimeout,
      );
    }
  });

  // Byte-for-byte parity against the original backtracking patterns. Inputs are
  // kept free of the other pipeline families so the reference only has to
  // reproduce these three, in the order `_redactUnbounded` applies them.
  group('SensitiveDataRedactor pattern parity', () {
    final legacyJwt = RegExp(
      r'eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]+',
    );
    final legacyQueryParam = RegExp(
      r'([?&][^=#&\s]*(?:auth|key|token|secret)[^=&#\s]*=)[^&#\s]+',
      caseSensitive: false,
    );
    final legacyEmail = RegExp(
      r'[a-zA-Z0-9._%+\-]+@[a-zA-Z0-9.\-]+\.[a-zA-Z]{2,}',
    );

    String legacyRedact(String input) {
      var s = input.replaceAll(legacyJwt, '[JWT_REDACTED]');
      s = s.replaceAllMapped(
        legacyQueryParam,
        (match) => '${match.group(1)}[REDACTED]',
      );
      return s.replaceAll(legacyEmail, '[EMAIL_REDACTED]');
    }

    // Assembled from its segments so the repository secret scanner, which
    // matches whole token shapes, does not read this fixture as a credential.
    const jwtHeader = 'eyJhbGciOiJIUzI1NiJ9';
    const jwtPayload = 'eyJyb2xlIjoiYW5vbiJ9';
    const jwt = '$jwtHeader.$jwtPayload.c2lnbmF0dXJl';

    final parityCases = <({String name, String input})>[
      // Email.
      (name: 'plain email', input: 'person@example.com'),
      (
        name: 'email with plus and dots',
        input: 'person.name+chat@example.test',
      ),
      (name: 'shortest valid email', input: 'a@b.co'),
      (name: 'one-letter tld', input: 'a@b.c'),
      (name: 'trailing dot after tld', input: 'a@b.co.'),
      (name: 'domain starting with a dot', input: 'a@.com'),
      (name: 'multi-label domain', input: 'user@sub.domain-name.example.org'),
      (name: 'hyphenated domain', input: 'z@x-y.io'),
      (name: 'uppercase email', input: 'UPPER@EXAMPLE.COM'),
      (name: 'two emails in a row', input: 'first@a.com second@b.org'),
      (name: 'emails with no separator', input: 'x@a.comy@b.com'),
      (name: 'email at string start', input: 'start@x.com trailing words'),
      (name: 'email at string end', input: 'leading words end@x.com'),
      (name: 'second at sign after a match', input: 'a@b.com@c.org'),
      (name: 'dotted local part with no domain', input: 'a.a.a.a.a@b'),
      (name: 'no at sign at all', input: 'no-at-sign here'),
      // Sensitive query parameters.
      (name: 'api key param', input: '?api_key=secret-value'),
      (name: 'refresh token param', input: '&refresh_token=abc'),
      (name: 'mixed params', input: '?a=1&key=2'),
      (name: 'empty param value', input: '?key='),
      (name: 'param with no equals', input: '?key'),
      (name: 'uppercase param name', input: '?KEY=Value'),
      (name: 'equals inside the value', input: '?key==v'),
      (name: 'second question mark inside a value', input: '?a=b?key=c'),
      (name: 'adjacent sensitive params', input: '?key=v&token=w'),
      (name: 'param at string end', input: 'url?key=v'),
      (name: 'param followed by a fragment', input: '?key=v#frag'),
      (name: 'param followed by a space', input: '?key=v hello'),
      (name: 'param followed by a no-break space', input: '?key=v\u00a0tail'),
      (name: 'param followed by a line separator', input: '?key=v\u2028tail'),
      (name: 'param followed by a byte order mark', input: '?key=v\ufefftail'),
      (name: 'param with no sensitive keyword', input: '?nonsense=plain'),
      (name: 'keyword as a substring', input: '?secretive=x'),
      (name: 'keyword in the middle of the name', input: '?x-auth-thing=y'),
      // JWT.
      (name: 'valid jwt', input: jwt),
      (name: 'jwt in surrounding prose', input: 'prefix $jwt suffix'),
      (name: 'two segment near miss', input: '$jwtHeader.$jwtPayload'),
      (name: 'empty third segment', input: '$jwtHeader.$jwtPayload.'),
      (name: 'segments below the minimum', input: 'eyJshort.eyJalsoshort.sig'),
      (name: 'repeated prefix with no dot', input: 'eyJeyJeyJeyJeyJeyJ'),
      // Families meeting each other.
      (
        name: 'jwt inside a sensitive param',
        input: 'https://x.test/cb?token=$jwt&ok=true',
      ),
      (name: 'email beside a sensitive param', input: 'mail@x.com?key=v'),
    ];

    for (final testCase in parityCases) {
      test('matches legacy output for ${testCase.name}', () {
        expect(
          SensitiveDataRedactor.redact(testCase.input),
          legacyRedact(testCase.input),
        );
      });
    }
  });
}
