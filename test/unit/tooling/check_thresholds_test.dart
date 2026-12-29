// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

import '../../../tool/check_thresholds.dart';
import '../../../tool/check_thresholds/size_policy.dart';
import '../../../tool/log_hygiene/rules.dart';

void main() {
  late Directory fixtureRoot;

  setUp(() {
    fixtureRoot = Directory.systemTemp.createTempSync('check_thresholds_test.');
    Directory('${fixtureRoot.path}/lib').createSync();
  });

  tearDown(() {
    fixtureRoot.deleteSync(recursive: true);
  });

  File writeFixture(String relativePath, String contents) {
    final file = File('${fixtureRoot.path}/$relativePath');
    file.parent.createSync(recursive: true);
    return file..writeAsStringSync(contents);
  }

  int measured(String metric) =>
      measureThresholds(fixtureRoot).countFor(metric);

  group('size policy planted regressions', () {
    Map<String, dynamic> snapshot() => measureSizePolicy(fixtureRoot).ceilings;
    SizePolicyReport check(
      Map<String, dynamic> paths, {
      bool blockExisting = blockExistingSizeCeilings,
    }) => measureSizePolicy(
      fixtureRoot,
      baseline: {'paths': paths, 'libraryExemptions': <String, dynamic>{}},
      blockExisting: blockExisting,
    );

    test('existing small file can grow one line below the limits', () {
      writeFixture('lib/small.dart', '// small\n' * 495);
      final paths = snapshot();
      expect(paths, isEmpty);
      writeFixture('lib/small.dart', '// small\n' * 496);
      expect(check(paths).failures, isEmpty);
    });

    final cases = <String, String Function(int)>{
      'libraryLines': (n) => '// library\n' * n,
      'bodyLines': (n) => 'void f() {\n${'  ;\n' * (n - 2)}}\n',
      'publicMembers': (n) =>
          'class C {\n${List.generate(n, (i) => '  int x$i = 0;\n').join()}}\n',
      'fileLines': (n) => '// file\n' * n,
      'interfaces': (n) =>
          'class C implements ${List.generate(n, (i) => 'I$i').join(', ')} {}\n',
    };
    for (final entry in cases.entries) {
      test('${entry.key}: growth reports unless blocking is enabled', () {
        final ceiling = sizeLimits[entry.key]! + 1;
        writeFixture('lib/sample.dart', entry.value(ceiling));
        final paths = snapshot();
        final initialLines = <String>[];
        final initial = check(paths);
        expect(initial.failures, isEmpty);
        printSizePolicy(initial, 0, writeLine: initialLines.add);
        expect(
          initialLines,
          contains(
            'REPORT size policy: lib/sample.dart ${entry.key} '
            'current=$ceiling ceiling=$ceiling [WITHIN CEILING]',
          ),
        );
        writeFixture('lib/sample.dart', entry.value(ceiling + 1));
        final report = check(paths);
        expect(report.failures, isEmpty);
        final lines = <String>[];
        printSizePolicy(report, 0, writeLine: lines.add);
        expect(
          lines,
          contains(
            'REPORT size policy: lib/sample.dart ${entry.key} '
            'current=${ceiling + 1} ceiling=$ceiling [OVER CEILING]',
          ),
        );
        expect(
          check(paths, blockExisting: true).failures,
          contains(contains(entry.key)),
        );
        writeFixture('lib/sample.dart', entry.value(ceiling));
        expect(check(paths).failures, isEmpty);
      });
    }

    test('same-library extension parts: growth reports until blocking', () {
      writeFixture('lib/main.dart', "part 'one.dart';\nclass C {}\n");
      writeFixture(
        'lib/one.dart',
        "part of 'main.dart';\nextension X on C {}\n",
      );
      final paths = snapshot();
      expect(check(paths).totals['extensionParts'], 1);
      expect(check(paths).failures, isEmpty);
      writeFixture(
        'lib/main.dart',
        "part 'one.dart';\npart 'two.dart';\nclass C {}\n",
      );
      writeFixture(
        'lib/two.dart',
        "part of 'main.dart';\nextension Y on C {}\n",
      );
      expect(check(paths).failures, isEmpty);
      final lines = <String>[];
      printSizePolicy(check(paths), 0, writeLine: lines.add);
      expect(
        lines,
        contains(
          'REPORT size policy: lib/main.dart extensionParts '
          'current=2 ceiling=1 [OVER CEILING]',
        ),
      );
      expect(
        check(paths, blockExisting: true).failures,
        contains(contains('extensionParts')),
      );
      writeFixture('lib/main.dart', "part 'one.dart';\nclass C {}\n");
      File('${fixtureRoot.path}/lib/two.dart').deleteSync();
      expect(check(paths).failures, isEmpty);
    });

    test('new library counts parts at 2000 and blocks 2001 lines', () {
      writeFixture('lib/main.dart', "part 'one.dart';\n${'// line\n' * 999}");
      writeFixture(
        'lib/one.dart',
        "part of 'main.dart';\n${'// line\n' * 1000}",
      );
      expect(check({}).failures, ['lib/main.dart libraryLines 2001 > 2000']);
      writeFixture(
        'lib/one.dart',
        "part of 'main.dart';\n${'// line\n' * 999}",
      );
      expect(check({}).failures, isEmpty);
    });

    test('new paths block each limit and pass at the limit', () {
      for (final entry in <String, int>{
        'bodyLines': 120,
        'publicMembers': 40,
        'interfaces': 8,
      }.entries) {
        writeFixture('lib/new.dart', cases[entry.key]!(entry.value + 1));
        expect(check({}).failures, contains(contains(entry.key)));
        writeFixture('lib/new.dart', cases[entry.key]!(entry.value));
        expect(check({}).failures.where((f) => f.contains(entry.key)), isEmpty);
      }
      writeFixture('lib/new.dart', '// file\n' * 1501);
      expect(check({}).failures, contains(contains('fileLines')));
      writeFixture('lib/new.dart', '// file\n' * 1500);
      expect(check({}).failures, isEmpty);
    });

    test('a baselined metric does not exempt another metric on the path', () {
      writeFixture('lib/sample.dart', cases['bodyLines']!(121));
      final paths = snapshot();
      writeFixture(
        'lib/sample.dart',
        '${cases['bodyLines']!(121)}${cases['publicMembers']!(41)}',
      );
      expect(check(paths).failures, ['lib/sample.dart publicMembers 41 > 40']);
    });

    test('AST counts body spans, individual fields and public accessors', () {
      writeFixture(
        'lib/surface.dart',
        'class C {\n'
            '  C(); C._(); C.named();\n'
            '  int a = 0, b = 0, _c = 0;\n'
            '${List.generate(34, (i) => '  int x$i = 0;\n').join()}'
            '  int get value => a;\n'
            '  set value(int x) {}\n'
            '  void f() {}\n'
            '  void _private() {}\n'
            '}\n'
            'final callback = () {\n${'  ;\n' * 119}};\n',
      );
      final report = measureSizePolicy(fixtureRoot);
      final values = report.ceilings['lib/surface.dart'] as Map;
      expect(values['publicMembers'], 41);
      expect(values['bodyLines'], 121);
      expect(report.totals['bodyLines'], 1);
      expect(check({}).failures, contains(contains('bodyLines')));
    });

    test(
      'extension parts count once and include classes declared in parts',
      () {
        writeFixture('lib/main.dart', "part 'one.dart';\npart 'two.dart';\n");
        writeFixture('lib/one.dart', "part of 'main.dart';\nclass C<T> {}\n");
        writeFixture(
          'lib/two.dart',
          "part of 'main.dart';\n"
              'extension X on C<int> {}\nextension Y on C<String> {}\n'
              'extension Z on Other {}\nextension W on imported.C {}\n',
        );
        expect(measureSizePolicy(fixtureRoot).totals['extensionParts'], 1);
        writeFixture(
          'lib/two.dart',
          "part of 'main.dart';\n"
              'extension Z on Other {}\nextension W on imported.C {}\n',
        );
        expect(check({}).failures, isEmpty);
      },
    );

    test(
      'baseline initialization preserves ratchets and refuses overwrites',
      () {
        writeFixture('lib/clean.dart', 'class Clean {}\n');
        writeFixture('lib/giant.dart', '// giant\n' * 2001);
        final file = writeFixture(
          'tool/thresholds_baseline.json',
          '{\n  "original": { "baseline": 3 }\n}\n',
        );
        writeSizeBaseline(fixtureRoot, file);
        final written = file.readAsStringSync();
        expect(written, startsWith('{\n  "original": { "baseline": 3 },\n'));
        final policy =
            (jsonDecode(written) as Map)['sizePolicy'] as Map<String, dynamic>;
        expect(policy['paths'], {
          'lib/giant.dart': {'libraryLines': 2001, 'fileLines': 2001},
        });
        expect(
          measureSizePolicy(fixtureRoot, baseline: policy).failures,
          isEmpty,
        );
        expect(() => writeSizeBaseline(fixtureRoot, file), throwsStateError);
        expect(file.readAsStringSync(), written);
      },
    );

    test(
      'catalog exemption has a reason and applies only to library lines',
      () {
        writeFixture('lib/log_events.dart', '// catalog\n' * 2001);
        final report = measureSizePolicy(
          fixtureRoot,
          baseline: {
            'libraryExemptions': {
              'lib/log_events.dart': 'Mechanical data catalog',
            },
          },
        );
        expect(report.totals['libraryLines'], 0);
        expect(report.failures, contains(contains('fileLines')));
        expect(
          () => measureSizePolicy(
            fixtureRoot,
            baseline: {
              'libraryExemptions': {'lib/log_events.dart': ''},
            },
          ),
          throwsFormatException,
        );
      },
    );

    test('library includes handwritten parts, excludes generated output', () {
      writeFixture(
        'lib/main.dart',
        "part 'one.dart';\npart 'database.g.dart';\nclass C {}\n",
      );
      writeFixture(
        'lib/one.dart',
        "part of 'main.dart';\nextension X on C {}\n",
      );
      for (final path in [
        'database.g.dart',
        'model.freezed.dart',
        'l10n/app_localizations.dart',
        'l10n/app_localizations_hr.dart',
      ]) {
        writeFixture('lib/$path', '// generated\n' * 3000);
      }
      final report = measureSizePolicy(fixtureRoot);
      expect(report.ceilings.keys, ['lib/main.dart']);
      expect(report.ceilings['lib/main.dart'], {'extensionParts': 1});
      expect(report.totals['extensionParts'], 1);
      expect(check({}).failures, contains(contains('extensionParts')));
      final lines = <String>[];
      printSizePolicy(report, 0, writeLine: lines.add);
      expect(lines.join('\n'), isNot(contains('database.g.dart')));
      expect(lines.join('\n'), isNot(contains('model.freezed.dart')));
      expect(lines.join('\n'), isNot(contains('app_localizations')));
      expect(report.ceilings.toString(), isNot(contains('database.g.dart')));
      expect(report.ceilings.toString(), isNot(contains('app_localizations')));
      expect(measureThresholds(fixtureRoot).countFor(largeFileMetric), 0);
    });
  });

  group('text and regex metrics', () {
    test('debugPrint counts occurrences and preserves all exemptions', () {
      writeFixture(
        'lib/features/violating.dart',
        "void bad() {\n"
            "  debugPrint('one');\n"
            "  debugPrint('two'); debugPrint('same line');\n"
            "  DEBUGPRINT('PowerShell matching is case-insensitive');\n"
            "}\n",
      );
      writeFixture('lib/features/clean.dart', 'void clean() {}\n');
      for (final path in <String>[
        'lib/services/logging/app_logger.dart',
        'lib/services/logging/app_logger/line_format.dart',
        'lib/services/logging/app_logger/nested/formatter.dart',
        'lib/services/logging/log_cleanup_service.dart',
        'lib/services/backup/backup_scheduler_isolate.dart',
        'lib/services/debug_control/session_logger.dart',
        'lib/services/Logging/App_Logger.dart',
      ]) {
        writeFixture(path, "void exempt() => debugPrint('allowed');\n");
      }
      // The scheduler itself is NOT exempt: only the extracted isolate file is
      // (chatapp-e1yi). This call must be counted, which is what keeps the
      // exemption narrow instead of covering all 1,122 lines of the scheduler.
      writeFixture(
        'lib/services/backup/backup_scheduler.dart',
        "void counted() => debugPrint('scheduler is not exempt');\n",
      );
      writeFixture(
        'lib/services/logging/app_logger_extra.dart',
        "void counted() => debugPrint('similarly named file');\n",
      );
      writeFixture(
        'lib/services/logging/other_logger/line_format.dart',
        "void counted() => debugPrint('sibling logging directory');\n",
      );

      expect(measured(debugPrintMetric), 7);
    });

    test('scaffoldMessenger counts direct calls and exempts AppFeedback', () {
      writeFixture(
        'lib/features/violating.dart',
        "void bad(context) {\n"
            "  ScaffoldMessenger.of(context).showSnackBar(null);\n"
            "  ScaffoldMessenger.of(context).clearSnackBars(); "
            "ScaffoldMessenger.of(context).hideCurrentSnackBar();\n"
            "  // ScaffoldMessenger.of(context) commented out;\n"
            "  ScaffoldMessenger.maybeOf(context); // not a .of( call\n"
            "}\n",
      );
      writeFixture('lib/features/clean.dart', 'void clean() {}\n');
      writeFixture(
        'lib/shared/widgets/app_feedback.dart',
        "void implementation(context) =>\n"
            "    ScaffoldMessenger.of(context).clearSnackBars();\n",
      );

      expect(measured(scaffoldMessengerMetric), 3);
    });

    test('raw print counts standalone uncommented calls and exemptions', () {
      writeFixture(
        'lib/features/violating.dart',
        "void bad() {\n"
            "  print('one'); print('same line');\n"
            "  PRINT('PowerShell matching is case-insensitive');\n"
            "  // print('commented out');\n"
            "  debugPrint('not raw');\n"
            "  dprint('not raw');\n"
            "  sprintf('not raw');\n"
            "}\n",
      );
      writeFixture('lib/features/clean.dart', 'void clean() {}\n');
      for (final path in <String>[
        'lib/services/logging/app_logger.dart',
        'lib/services/logging/app_logger/line_format.dart',
        'lib/services/logging/app_logger/nested/formatter.dart',
        'lib/services/backup/backup_scheduler_isolate.dart',
      ]) {
        writeFixture(path, "void exempt() => print('allowed');\n");
      }
      // The scheduler itself is NOT exempt (chatapp-e1yi); this one is counted.
      writeFixture(
        'lib/services/backup/backup_scheduler.dart',
        "void counted() => print('scheduler is not exempt');\n",
      );
      writeFixture(
        'lib/services/logging/app_logger_extra.dart',
        "void counted() => print('similarly named file');\n",
      );
      writeFixture(
        'lib/services/logging/other_logger/line_format.dart',
        "void counted() => print('sibling logging directory');\n",
      );

      expect(measured(rawPrintMetric), 6);
    });

    test('silent catch owns only undocumented wildcard catches', () {
      const documentedMarker = '// ${'ignore'}: empty_catches';
      writeFixture(
        'lib/features/catches.dart',
        'void cases() {\n'
            '  try {} catch (_) {} try {} catch (_) {}\n'
            '  $documentedMarker\n'
            '  try {}\n'
            '  catch (_) {}\n'
            '  try {} catch (error) {}\n'
            '}\n',
      );
      writeFixture(
        'lib/features/clean.dart',
        'void clean() {\n'
            '  try {} catch (error) { rethrow; }\n'
            '}\n',
      );

      expect(measured(silentCatchMetric), 2);
      expect(measured(unhandledCatchCount), 1);
    });

    test('documented silent catch owns marker-exempt wildcard catches', () {
      const documentedMarker = '// ${'ignore'}: empty_catches';
      writeFixture(
        'lib/features/catches.dart',
        'void cases() {\n'
            '  $documentedMarker\n'
            '  try {} catch (_) {} try {} catch (_) {}\n'
            '\n'
            '\n'
            '  try {} catch (_) {}\n'
            '  try {} catch (error) {}\n'
            '}\n',
      );

      expect(measured(documentedSilentCatchMetric), 2);
      expect(measured(silentCatchMetric), 1);
      expect(measured(unhandledCatchCount), 1);
    });

    test('flipping a wildcard marker preserves disjoint catch ownership', () {
      const documentedMarker = '// ${'ignore'}: empty_catches';
      final fixture = writeFixture(
        'lib/features/catches.dart',
        'void cases() {\n'
            '  $documentedMarker\n'
            '  try {} catch (_) {}\n'
            '\n'
            '\n'
            '  try {} catch (_) {}\n'
            '}\n',
      );

      final before = measureThresholds(fixtureRoot);
      expect(before.countFor(documentedSilentCatchMetric), 1);
      expect(before.countFor(silentCatchMetric), 1);
      expect(before.countFor(unhandledCatchCount), 0);
      expect(before.metric(documentedSilentCatchMetric).detail, contains(':3'));
      expect(before.metric(silentCatchMetric).detail, contains(':6'));

      fixture.writeAsStringSync(
        'void cases() {\n'
        '\n'
        '  try {} catch (_) {}\n'
        '\n'
        '  $documentedMarker\n'
        '  try {} catch (_) {}\n'
        '}\n',
      );

      final after = measureThresholds(fixtureRoot);
      expect(after.countFor(documentedSilentCatchMetric), 1);
      expect(after.countFor(silentCatchMetric), 1);
      expect(after.countFor(unhandledCatchCount), 0);
      expect(after.metric(documentedSilentCatchMetric).detail, contains(':6'));
      expect(after.metric(silentCatchMetric).detail, contains(':3'));
      expect(
        before.countFor(silentCatchMetric) +
            before.countFor(documentedSilentCatchMetric) +
            before.countFor(unhandledCatchCount),
        after.countFor(silentCatchMetric) +
            after.countFor(documentedSilentCatchMetric) +
            after.countFor(unhandledCatchCount),
      );
    });

    test('large files use real lines with an exclusive 1,500 boundary', () {
      writeFixture('lib/exactly_1500.dart', 'code\n' * 1500);
      writeFixture('lib/over_1500.dart', 'code\n' * 1501);
      writeFixture('lib/blank_heavy.dart', '${'code\n' * 1499}\n\n');
      writeFixture('lib/clean.dart', 'void clean() {}\n');
      writeFixture('lib/data/bip39_wordlist.dart', 'data\n' * 1600);

      final metric = measureThresholds(fixtureRoot).metric(largeFileMetric);
      expect(metric.count, 2);
      expect(metric.detail, contains('1501 lib/over_1500.dart'));
      expect(metric.detail, contains('1501 lib/blank_heavy.dart'));
      expect(metric.detail, isNot(contains('exactly_1500.dart')));
    });

    test('the event-registry facade is exempt from the large-file ceiling '
        'but nothing else under logging is', () {
      writeFixture('lib/services/logging/log_events.dart', 'alias\n' * 1600);
      writeFixture('lib/services/logging/other_logging.dart', 'code\n' * 1600);

      final metric = measureThresholds(fixtureRoot).metric(largeFileMetric);
      expect(metric.count, 1);
      expect(metric.detail, contains('other_logging.dart'));
      expect(metric.detail, isNot(contains('log_events.dart')));
    });

    test('stateful singleton count covers both documented regex forms', () {
      writeFixture(
        'lib/services/nullable_singleton.dart',
        'class NullableSingleton {\n'
            '  static NullableSingleton? _instance;\n'
            '}\n',
      );
      writeFixture(
        'lib/services/final_singleton.dart',
        'class FinalSingleton {\n'
            '  static final FinalSingleton Instance = FinalSingleton._();\n'
            '  FinalSingleton._();\n'
            '}\n',
      );
      writeFixture(
        'lib/services/split_across_lines.dart',
        'class SplitAcrossLines {\n'
            '  static final SplitAcrossLines\n'
            '      instance = SplitAcrossLines._();\n'
            '  SplitAcrossLines._();\n'
            '}\n',
      );
      writeFixture(
        'lib/services/clean_service.dart',
        'class CleanService {\n'
            '  final Object instance = Object();\n'
            '}\n',
      );
      writeFixture(
        'lib/features/outside_services.dart',
        'class Outside {\n'
            '  static Outside? _instance;\n'
            '}\n',
      );

      expect(measured(statefulSingletonMetric), 2);
    });

    test('l10n TODOs count occurrences in immediate app ARB files only', () {
      const marker = '[TODO: Translate]';
      writeFixture(
        'lib/l10n/app_hr.arb',
        '{"one":"$marker", "two":"$marker"}\n',
      );
      writeFixture('lib/l10n/APP_CASE.ARB', '{"one":"[todo: translate]"}\n');
      writeFixture('lib/l10n/app_en.arb', '{"one":"translated"}\n');
      writeFixture('lib/l10n/nested/app_nested.arb', '{"one":"$marker"}\n');
      writeFixture('lib/l10n/not_app.arb', '{"one":"$marker"}\n');

      expect(measured(l10nTodoMetric), 3);
    });
  });

  group('async error branch metric', () {
    test('hand-counted callback families stay disjoint from catches', () {
      writeFixture('lib/branches.dart', '''
void cases(value, stream, future) {
  value.when(error: (e, s) => Text('error'));
  value.maybeWhen(error: (e, s) {}, orElse: () {});
  value.map(error: (e) => null);
  value.whenOrNull(error: (e, s) => null);
  stream.listen((v) {}, onError: (e, s) {});
  stream.handleError((e) {});
  future.catchError((e) => null);
  future.then((v) {}, onError: (e) {});
  Image(errorBuilder: (context, e, s) => Text('error'));
  AsyncValueX(value: value, error: (e, s) => Text('error'));
  future.onError((e, s) => null);
  try {} catch (e) {}
  try {} catch (_) {}
}
''');
      expect(measured(silentErrorBranchCount), 11);
      expect(measured(unhandledCatchCount), 1);
      expect(measured(silentCatchMetric), 1);
    });

    test('logs, proved wrappers, reporting and propagation handle errors', () {
      writeFixture('lib/branches.dart', '''
void report(e, s) { AppLogger.instance.event(event, error: e); }
void wrapped(e, s) => report(e, s);
void cases(value, stream, future) {
  value.when(error: (e, s) { AppLogger.instance.event(event, error: e); });
  value.map(error: (e) => throw e.error);
  value.when(error: (e, s) => Error.throwWithStackTrace(e, s));
  stream.listen((v) {}, onError: (e, s) => sink.addError(e, s));
  stream.listen((v) {}, onError: sink.addError);
  future.then((v) {}, onError: Sentry.captureException);
  future.catchError((e) => Sentry.captureException(e));
  value.when(error: wrapped);
  value.when(error: (wrapped));
  value.when(error: (e, s) => wrapped(e, s));
  value.when(error: (e, s) => reportActionFailure(
    event: event, errorCode: code, error: e, stackTrace: s));
  value.when(error: (e, s) {
    if (enabled) { report(e, s); return; }
    report(e, s);
  });
  value.when(error: (e, s) {
    if (enabled) report(e, s); else throw e;
  });
}
''');
      expect(measured(silentErrorBranchCount), 0);
    });

    test('UI feedback, comments and deferred logs do not report failures', () {
      writeFixture('lib/branches.dart', '''
void cases(value, stream) {
  value.when(error: (e, s) { /* AppLogger.instance.event(event); */ });
  value.when(error: (e, s) => Button(onPressed: () {
    AppLogger.instance.event(event);
  }));
  value.when(error: (e, s) => AppFeedback.error(context, 'error'));
  value.when(error: (e, s) { if (enabled) AppLogger.instance.event(event); });
  value.when(error: (e, s) => enabled ? report(e) : null);
  stream.listen((v) {}, onError: unknownReporter);
}
void report(e) => AppLogger.instance.event(event, error: e);
''');
      expect(measured(silentErrorBranchCount), 6);
    });

    test(
      'snapshot statements, collection branches and ternaries are counted',
      () {
        writeFixture('lib/branches.dart', '''
Widget build(snapshot) {
  if (snapshot.hasError) return Text('error');
  if (!snapshot.hasError) {} else { return Text('error'); }
  if (snapshot.hasError || snapshot.data == null) return Text('error');
  final children = [if (snapshot.hasError) Text('error')];
  final child = snapshot.hasError ? Text('error') : Text('data');
  if (snapshot.hasError) {
    AppLogger.instance.event(event, error: snapshot.error);
    return Text('error');
  }
  return snapshot.hasError
      ? logAndBuild(snapshot.error) : Text('data');
}
Widget logAndBuild(e) {
  AppLogger.instance.event(event, error: e);
  return Text('error');
}
''');
        expect(measured(silentErrorBranchCount), 5);
      },
    );

    test('an early return and a loop cannot hide a silent path', () {
      writeFixture('lib/branches.dart', '''
void cases(value) {
  value.when(error: (e, s) {
    if (enabled) return;
    AppLogger.instance.event(event);
  });
  value.when(error: (e, s) {
    for (final item in items) AppLogger.instance.event(event);
  });
  value.when(error: (e, s) {
    void later() { AppLogger.instance.event(event); }
  });
}
''');
      expect(measured(silentErrorBranchCount), 3);
    });

    test('conditional and unrelated nested reporting cannot hide a path', () {
      writeFixture('lib/branches.dart', '''
void cases(value) {
  value.when(error: (e, s) { enabled && report(e); });
  value.when(error: (e, s) { logger?.event(event); });
  value.when(error: (e, s) {
    try { doWork(); } catch (other) { report(other); }
  });
  value.when(error: (e, s) => switch (mode) {
    1 => report(e), _ => null,
  });
  value.when(error: (e, s) => [if (enabled) report(e)]);
}
void report(e) => AppLogger.instance.event(event, error: e);
''');
      expect(measured(silentErrorBranchCount), 5);
    });

    test('snapshot builder parameter names and boolean forms are covered', () {
      writeFixture('lib/branches.dart', '''
void cases() {
  FutureBuilder(builder: (context, snap) {
    if (snap.hasError == true) return Text('error');
    return Text('data');
  });
  StreamBuilder(builder: (context, state) =>
    state.hasError != false ? Text('error') : Text('data'));
}
''');
      expect(measured(silentErrorBranchCount), 2);
    });

    test('ignore marker uses the branch line and the two lines above only', () {
      writeFixture('lib/branches.dart', '''
void cases(value) {
  // log-hygiene: ignore reported by the provider owner
  value.when(error: (e, s) {});
  // log-hygiene: ignore reported by the provider owner

  value.when(error: (e, s) {});
  value.when(error: (e, s) {}); // log-hygiene: ignore provider reports


  // log-hygiene: ignore too far away


  value.when(error: (e, s) {});
  value.when(error: (e, s) {});
  // log-hygiene: ignore below the handler
  future
      .then((value) => value)
      // log-hygiene: ignore reported by the owner
      .catchError((error) => null);
}
''');
      expect(measured(silentErrorBranchCount), 2);
    });

    test('the shared deferred logger is trusted only in its owning file', () {
      const source = '''
Widget cases(value) => value.when(
  error: (e, s) => _LoggedAsyncError(error: e, stackTrace: s),
);
''';
      writeFixture('lib/shared/widgets/async_value_view.dart', source);
      writeFixture('lib/other.dart', source);
      expect(measured(silentErrorBranchCount), 1);
    });

    test('unrelated callbacks and generated files are excluded', () {
      writeFixture('lib/branches.dart', '''
void cases() {
  Other(error: (e) {});
  other.build(onError: (e) {});
  stream.listen((value) {}, onError: null);
  Image(errorBuilder: null);
  final text = 'snapshot.hasError';
}
''');
      writeFixture(
        'lib/generated.g.dart',
        'void f(v) => v.when(error: (_) {});',
      );
      expect(measured(silentErrorBranchCount), 0);
    });
  });

  group('shared AST metrics', () {
    test('LogEvent registry finds outside declarations and duplicate IDs', () {
      writeFixture(
        'lib/features/outside.dart',
        "final outside = LogEvent(\n"
            "  LogSubsystem.sync,\n"
            "  'outside',\n"
            "  LogOutcome.success,\n"
            ");\n",
      );
      writeFixture(
        'lib/services/logging/log_events.dart',
        "final first = LogEvent(\n"
            "  LogSubsystem.sync,\n"
            "  'duplicate',\n"
            "  LogOutcome.success,\n"
            ");\n"
            "final second = LogEvent(\n"
            "  LogSubsystem.sync,\n"
            "  'duplicate',\n"
            "  LogOutcome.success,\n"
            ");\n",
      );
      writeFixture(
        'lib/services/logging/log_events/sync_events.dart',
        "final permitted = LogEvent(\n"
            "  LogSubsystem.sync,\n"
            "  'permitted',\n"
            "  LogOutcome.success,\n"
            ");\n",
      );
      writeFixture('lib/features/clean.dart', 'void clean() {}\n');

      final violations = analyzeLogHygiene(
        libRoot: Directory('${fixtureRoot.path}/lib'),
      ).violationsFor(logEventRegistryViolations);
      expect(violations, hasLength(2));
      expect(
        violations.map((violation) => violation.file),
        contains('lib/features/outside.dart'),
      );
      expect(
        violations.map((violation) => violation.detail),
        contains(startsWith('duplicate LogEvent id:')),
      );
      expect(
        violations.map((violation) => violation.file),
        isNot(contains('lib/services/logging/log_events/sync_events.dart')),
      );
    });

    test('structured fields require valid literals and LogValue values', () {
      writeFixture(
        'lib/features/fields.dart',
        "void bad() {\n"
            "  logger.event(fields: {\n"
            "    'bad_key': rawValue,\n"
            "    'goodKey': 'raw',\n"
            "  });\n"
            "}\n"
            "void clean() {\n"
            "  logger.event(fields: {'goodKey': LogValue.text('safe')});\n"
            "}\n",
      );
      writeFixture('lib/features/clean.dart', 'void other() {}\n');

      expect(measured(logFieldLiteralViolations), 3);
    });

    test('error code registries require unique, formatted string literals', () {
      writeFixture(
        'lib/core/errors/exceptions.dart',
        "class AppErrorCode {\n"
            "  static const valid = 'app_valid';\n"
            "  static const computed = valid;\n"
            "  static const malformed = 'Bad-code';\n"
            "}\n",
      );
      writeFixture(
        'lib/services/api/provider_errors.dart',
        "class ApiErrorCode {\n"
            "  static const duplicate = 'app_valid';\n"
            "  static const valid = 'api_valid';\n"
            "}\n",
      );

      expect(measured(errorCodeRegistryViolations), 3);
    });

    test('legacy structured emitters include both methods and any target', () {
      writeFixture(
        'lib/features/legacy.dart',
        'void bad() {\n'
            '  logger.recoveryProgress();\n'
            '  logger.syncProgress();\n'
            '  unrelated.recoveryProgress();\n'
            '}\n'
            'void clean() {\n'
            '  logger.event();\n'
            '}\n',
      );
      writeFixture('lib/features/clean.dart', 'void other() {}\n');

      expect(measured(legacyStructuredEmitterCalls), 3);
    });

    test('legacy prose calls count all direct AppLogger methods', () {
      writeFixture('lib/features/prose.dart', '''
void cases() {
  AppLogger.instance.debug('debug');
  AppLogger.instance.info('info');
  AppLogger.instance.warning('warning');
  AppLogger.instance.error('error');
}
''');

      expect(measured(legacyLogCallCount), 4);
    });

    test('legacy prose calls count logger aliases', () {
      writeFixture('lib/features/prose.dart', '''
final _logger = AppLogger.instance;

void cases() {
  _logger.warning('warning');
}
''');

      expect(measured(legacyLogCallCount), 1);
    });

    test('legacy prose calls exclude non-logger receivers', () {
      writeFixture('lib/features/prose.dart', '''
void cases() {
  unrelated.warning('warning');
}
''');

      expect(measured(legacyLogCallCount), 0);
    });

    test('legacy prose calls exclude structured events', () {
      writeFixture('lib/features/prose.dart', '''
void cases() {
  AppLogger.instance.event(event);
}
''');

      expect(measured(legacyLogCallCount), 0);
    });

    test(
      'legacy prose calls count unqualified and this calls in AppLogger',
      () {
        writeFixture('lib/features/prose.dart', '''
class AppLogger {
  void calls() {
    info('internal');
    this.error('internal');
  }
}

class Unrelated {
  void calls() {
    info('unrelated');
    this.error('unrelated');
  }
}
''');

        expect(measured(legacyLogCallCount), 2);
      },
    );

    test('legacy wrapper calls require an AppLogger receiver', () {
      writeFixture('lib/features/prose.dart', '''
void cases() {
  AppLogger.instance.backupStage('backup');
  unrelated.backupStage('unrelated');
}
''');

      expect(measured(legacyLogCallCount), 1);
    });

    test('legacy method declarations do not count as calls', () {
      writeFixture('lib/features/prose.dart', '''
class AppLogger {
  void info(Object message) {}
  void backupStage(Object stage) {}
}
''');

      expect(measured(legacyLogCallCount), 0);
    });

    test('internal prose calls do not expand interpolation risk', () {
      writeFixture('lib/features/prose.dart', r'''
class AppLogger {
  void calls(Object user) {
    info('internal $user');
  }
}
''');

      expect(measured(legacyLogCallCount), 1);
      expect(measured(proseInterpolationRisk), 0);
    });

    test('prose interpolation distinguishes unsafe and safe expressions', () {
      writeFixture('lib/features/prose.dart', r'''
const safeLabel = 'safe';

void cases(Object user, List<Object> values) {
  AppLogger.instance.info('unsafe $user');
  AppLogger.instance.info('safe ${values.length}');
  logger.info('safe $safeLabel');
  notLogger.info('not an AppLogger target $user');
}
''');
      writeFixture('lib/features/clean.dart', 'void clean() {}\n');

      expect(measured(proseInterpolationRisk), 1);
    });

    test('unhandled catches cover named and binder-less, not wildcard', () {
      writeFixture(
        'lib/features/catches.dart',
        'void cases() {\n'
            '  try {} catch (error) {}\n'
            '  try {} on FormatException {}\n'
            '  try {} catch (_) {}\n'
            "  try {} catch (error) { logger.warning('handled'); }\n"
            '  try {} catch (error) { rethrow; }\n'
            '}\n',
      );
      writeFixture('lib/features/clean.dart', 'void clean() {}\n');

      expect(measured(unhandledCatchCount), 2);
    });
  });

  group('coverage metrics', () {
    test('global percentage includes absent source as estimated misses', () {
      writeFixture(
        'lib/covered.dart',
        'void covered() {\n'
            '  final value = 1;\n'
            '}\n',
      );
      writeFixture(
        'lib/absent.dart',
        "import 'dart:async';\n"
            '\n'
            '// Not loaded by any test.\n'
            'void absent() {\n'
            '  final value = 1;\n'
            '}\n',
      );
      final lcov = writeFixture(
        'coverage/lcov.info',
        'SF:lib/covered.dart\n'
            'LF:4\n'
            'LH:2\n'
            'end_of_record\n',
      );

      final coverage = measureCoverage(lcov, perFileFloors: const {});
      // covered.dart contributes 2/4; absent.dart contributes 0/2: 2/6.
      expect(coverage.globalPercent, 33);
      expect(coverage.globalFound, 6);
      expect(coverage.globalHit, 2);
      expect(coverage.absentEstimatedFound, 2);
    });

    test('executable-line estimate has a hand-counted source fixture', () {
      final source = writeFixture(
        'lib/estimate.dart',
        "import 'dart:async';\n"
            "export 'other.dart';\n"
            'library fixture;\n'
            "part 'fixture_part.dart';\n"
            '\n'
            '// line comment\n'
            '/* block comment\n'
            ' * continuation\n'
            ' */\n'
            'void main() {\n'
            '  final values = <int>[\n'
            '    1,\n'
            '  ];\n'
            '  if (values.isNotEmpty) {\n'
            '    print(values); // inline comment\n'
            '  }\n'
            '}\n',
      );

      // Declaration, list declaration/value, condition and print are counted.
      expect(estimateExecutableLines(source.readAsStringSync()), 5);
    });

    test('generated-line info recognizes every generation regex branch', () {
      writeFixture('lib/clean.dart', 'void clean() {}\n');
      final lcov = writeFixture(
        'coverage/lcov.info',
        'SF:lib/one.G.DART\n'
            'LF:3\n'
            'LH:0\n'
            'end_of_record\n'
            'SF:lib/l10n/app_localizations_en.dart\n'
            'LF:5\n'
            'LH:0\n'
            'end_of_record\n'
            'SF:lib/data/bip39_wordlist.dart\n'
            'LF:7\n'
            'LH:0\n'
            'end_of_record\n'
            'SF:lib/clean.dart\n'
            'LF:1\n'
            'LH:1\n'
            'end_of_record\n',
      );

      final coverage = measureCoverage(lcov, perFileFloors: const {});
      expect(coverage.generatedFound, 15);
      expect(coverage.globalFound, 1);
    });

    test('absent-file info excludes generated files from its inventory', () {
      writeFixture('lib/covered.dart', 'void covered() {}\n');
      writeFixture('lib/absent.dart', 'void absent() {}\n');
      writeFixture('lib/model.g.dart', 'void generated() {}\n');
      writeFixture(
        'lib/l10n/app_localizations_en.dart',
        'void generatedLocalization() {}\n',
      );
      writeFixture(
        'lib/shared/providers/app_localizations_provider.dart',
        'void handWrittenProvider() {}\n',
      );
      final lcov = writeFixture(
        'coverage/lcov.info',
        'SF:lib/covered.dart\n'
            'LF:1\n'
            'LH:1\n'
            'end_of_record\n',
      );

      final coverage = measureCoverage(lcov, perFileFloors: const {});
      expect(coverage.absentFileCount, 2);
      expect(coverage.absentEstimatedFound, 2);
    });

    test(
      'per-file floors preserve present values and report absent as zero',
      () {
        writeFixture('lib/clean.dart', 'void clean() {}\n');
        final lcov = writeFixture(
          'coverage/lcov.info',
          'SF:LIB/GOOD.DART\n'
              'LF:5\n'
              'LH:4\n'
              'end_of_record\n'
              'SF:lib/low.dart\n'
              'LF:10\n'
              'LH:4\n'
              'end_of_record\n'
              'SF:lib/zero.dart\n'
              'LF:0\n'
              'LH:0\n'
              'end_of_record\n',
        );

        final coverage = measureCoverage(
          lcov,
          perFileFloors: const {
            'lib/good.dart': 50,
            'lib/low.dart': 50,
            'lib/missing.dart': 0,
            'lib/zero.dart': 0,
          },
        );
        expect(coverage.perFileFailureCount, 1);
        expect(
          coverage.perFile
              .singleWhere((entry) => entry.path == 'lib/good.dart')
              .percent,
          80,
        );
        expect(
          coverage.perFile
              .singleWhere((entry) => entry.path == 'lib/low.dart')
              .percent,
          40,
        );
        expect(
          coverage.perFile
              .singleWhere((entry) => entry.path == 'lib/zero.dart')
              .passes,
          isTrue,
        );
        final missing = coverage.perFile.singleWhere(
          (entry) => entry.path == 'lib/missing.dart',
        );
        expect(missing.percent, 0);
        expect(missing.hasRecord, isFalse);
        expect(missing.passes, isTrue);
      },
    );
  });
}
