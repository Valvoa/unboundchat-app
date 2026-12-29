// SPDX-License-Identifier: MIT
/// Fixture tests for the syntactic log-hygiene rules.
///
/// The architecture ratchet in `test/unit/architecture/log_hygiene_test.dart`
/// measures the real tree; these tests pin the rule semantics against small
/// synthetic libraries so a rule change fails here first.
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import '../../../tool/log_hygiene/rules.dart';

void main() {
  group('propagation detection', () {
    test(
      'Error.throwWithStackTrace counts as propagation, not a silent catch',
      () {
        final report = _analyze(r'''
void restoreStack() {
  try {
    doWork();
  } on StateError catch (e, st) {
    Error.throwWithStackTrace(e, st);
  }
}

void doWork() {}
''');

        expect(report.violationsFor(unhandledCatchCount), isEmpty);
      },
    );

    test('a catch that only returns is still unhandled', () {
      final report = _analyze(r'''
int? parse(String input) {
  try {
    return int.parse(input);
  } on FormatException catch (error) {
    return null;
  }
}
''');

      final violations = report.violationsFor(unhandledCatchCount);
      expect(violations, hasLength(1));
      expect(violations.single.site, 'lib/sample.dart:4');
    });

    test('throwWithStackTrace inside a closure does not rescue the catch', () {
      final report = _analyze(r'''
void detached() {
  try {
    doWork();
  } on StateError catch (e, st) {
    schedule(() => Error.throwWithStackTrace(e, st));
  }
}

void doWork() {}
void schedule(void Function() action) {}
''');

      expect(report.violationsFor(unhandledCatchCount), hasLength(1));
    });
  });

  test(
    'deferred catch signals never rescue a catch or invalidate its exemption',
    () {
      for (final body in [
        'final later = () => logger.event(event);',
        'void later() { logger.event(event); }',
        'final later = () => AppFeedback.showError();',
        'void later() { state.error = true; }',
        'final later = () => setState(() { state.error = true; });',
        'setState(() { final later = () => logger.event(event); });',
        'final later = () => (() { logger.event(event); })();',
      ]) {
        final report = _analyze(
          'void work() { try { run(); } catch (e) { $body } }',
        );
        expect(
          report.violationsFor(unhandledCatchCount),
          hasLength(1),
          reason: body,
        );
        final exempt = _analyze(
          'void work() { try { run(); }\n'
          '// log-hygiene: ignore caller owns reporting\n'
          'catch (e) { $body } }',
        );
        expect(
          exempt.violationsFor(unusedLogHygieneExemptions),
          isEmpty,
          reason: body,
        );
      }
      for (final body in [
        'logger.event(event);',
        'AppFeedback.showError();',
        'state.error = true;',
        'setState(() { state.error = true; });',
        'this.setState(() => state.error = true);',
        '(() { logger.event(event); })();',
      ]) {
        final report = _analyze(
          'void work() { try { run(); } catch (e) { $body } }',
        );
        expect(
          report.violationsFor(unhandledCatchCount),
          isEmpty,
          reason: body,
        );
      }
    },
  );

  group('unused log-hygiene exemptions', () {
    test('a marker on a catch that already rethrows is reported', () {
      final report = _analyze(r'''
void propagate() {
  try {
    doWork();
    // log-hygiene: ignore the caller reports this
  } on StateError {
    rethrow;
  }
}

void doWork() {}
''');

      final violations = report.violationsFor(unusedLogHygieneExemptions);
      expect(violations, hasLength(1));
      expect(violations.single.site, 'lib/sample.dart:4');
      expect(violations.single.detail, contains('unused log-hygiene'));
    });

    test('a marker on a throwWithStackTrace catch is reported', () {
      final report = _analyze(r'''
void propagate() {
  try {
    doWork();
    // log-hygiene: ignore the caller reports this
  } on StateError catch (e, st) {
    Error.throwWithStackTrace(e, st);
  }
}

void doWork() {}
''');

      expect(report.violationsFor(unusedLogHygieneExemptions), hasLength(1));
    });

    test('a marker the gate actually needs is not reported', () {
      final report = _analyze(r'''
int? parse(String input) {
  try {
    return int.parse(input);
    // log-hygiene: ignore the null return is the documented outcome
  } on FormatException catch (error) {
    return null;
  }
}
''');

      expect(report.violationsFor(unusedLogHygieneExemptions), isEmpty);
      expect(report.violationsFor(unhandledCatchCount), isEmpty);
    });

    test('wildcard catch (_) markers are left to silentCatchCount', () {
      final report = _analyze(r'''
void swallow() {
  try {
    doWork();
    // log-hygiene: ignore best effort only
  } catch (_) {
    rethrow;
  }
}

void doWork() {}
''');

      expect(report.violationsFor(unusedLogHygieneExemptions), isEmpty);
    });
  });

  test('the new metric is a member of the shared metric list', () {
    expect(logHygieneMetricNames, contains(unusedLogHygieneExemptions));
  });
}

LogHygieneReport _analyze(String source) {
  final tempRoot = Directory.systemTemp.createTempSync('log_hygiene_rules.');
  addTearDown(() => tempRoot.deleteSync(recursive: true));
  final libRoot = Directory('${tempRoot.path}/lib')..createSync();
  File('${libRoot.path}/sample.dart').writeAsStringSync(source);
  return analyzeLogHygiene(libRoot: libRoot);
}
