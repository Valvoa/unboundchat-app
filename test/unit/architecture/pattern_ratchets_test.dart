// SPDX-License-Identifier: MIT
@Timeout(Duration(minutes: 5))
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'support/pattern_ratchet.dart';

const _baselinePath = 'test/unit/architecture/pattern_ratchets_baseline.json';

void main() {
  late Map<String, dynamic> baseline;
  late Map<String, Map<String, int>> measured;

  setUpAll(() {
    baseline =
        jsonDecode(File(_baselinePath).readAsStringSync())
            as Map<String, dynamic>;
    measured = measurePatterns({
      for (final file in ratchetFiles()) file.path: file.readAsStringSync(),
    });
  });

  test('Windows listing pipeline filters before measuring and baselining', () {
    final files = ratchetFiles(
      files: [
        File(r'lib\l10n\app_localizations.dart'),
        File(r'lib\l10n\app_localizations_hr.dart'),
        File(r'lib\generated.g.dart'),
        File(r'lib\generated.freezed.dart'),
        File(r'lib\notes.txt'),
        File(r'lib\planted.dart'),
        File(r'test\unit\architecture\nested\check_test.dart'),
        File(r'test\unit\architecture_like\check_test.dart'),
        File(r'integration_test\check_test.dart'),
      ],
    );
    const source = """
// Cloudflare R2
void main() {
  Dio();
  expect(File('lib/a.dart').readAsStringSync(), contains('policy'));
}
""";
    final current = measurePatterns({
      for (final file in files) file.path: source,
    });
    expect(files.map((file) => file.path), [
      'integration_test/check_test.dart',
      'lib/planted.dart',
      'test/unit/architecture/nested/check_test.dart',
      'test/unit/architecture_like/check_test.dart',
    ]);
    expect(current['dio_construction'], {'lib/planted.dart': 1});
    expect(current['source_text_assertions'], {
      'integration_test/check_test.dart': 1,
      'test/unit/architecture_like/check_test.dart': 1,
    });
    final expectedResidue = {
      'integration_test/check_test.dart': 1,
      'lib/planted.dart': 1,
      'test/unit/architecture/nested/check_test.dart': 1,
      'test/unit/architecture_like/check_test.dart': 1,
    };
    expect(current['comment_and_filename_residue'], expectedResidue);
    expect(
      ratchetViolations(current['dio_construction']!, {'lib/planted.dart': 1}),
      isEmpty,
    );
    expect(ratchetViolations(current['dio_construction']!, {}), isNotEmpty);
    expect(
      ratchetViolations(
        current['comment_and_filename_residue']!,
        {},
        existingFiles: expectedResidue.keys.toSet(),
      ),
      isEmpty,
    );
    expect(
      ratchetViolations(
        current['comment_and_filename_residue']!,
        {},
        existingFiles: {},
      ),
      hasLength(4),
    );
  });

  for (final name in patternNames) {
    test('pattern ratchet: $name', () {
      final limits = Map<String, int>.from(baseline[name] as Map);
      final current = measured[name]!;
      final existing = name == 'comment_and_filename_residue'
          ? Set<String>.from(baseline['existing_files'] as List)
          : null;
      final violations = ratchetViolations(
        current,
        limits,
        existingFiles: existing,
      );
      final count = current.values.fold(0, (a, b) => a + b);
      final ceiling = limits.values.fold(0, (a, b) => a + b);
      stdout.writeln(
        '$name: $count occurrences in ${current.length} files '
        '(baseline $ceiling in ${limits.length} files)',
      );
      if (count < ceiling ||
          limits.entries.any((e) => (current[e.key] ?? 0) < e.value)) {
        stdout.writeln(
          'Lower $name in $_baselinePath to the measured per-path counts.',
        );
      }
      expect(violations, isEmpty, reason: violations.join('\n'));
    });
  }
  test(
    'source text fixture: architecture enforcement is exempt by directory',
    () {
      const source = """
void main() {
  expect(File('lib/a.dart').readAsStringSync(), contains('required policy'));
}
""";
      expect(
        measurePatterns({
          'test/unit/architecture/new_check_test.dart': source,
          r'test\unit\architecture\nested\new_check_test.dart': source,
        })['source_text_assertions'],
        isEmpty,
      );
      // The same check outside the enforcement directory still incurs debt.
      expect(
        measurePatterns({
          'test/unit/architecture_like/check_test.dart': source,
          'test/unit/behavior_test.dart': source,
          'integration_test/behavior_test.dart': source,
        })['source_text_assertions'],
        {
          'test/unit/architecture_like/check_test.dart': 1,
          'test/unit/behavior_test.dart': 1,
          'integration_test/behavior_test.dart': 1,
        },
      );
    },
  );
  test(
    'source text fixture: temporary inventory sources require per-path review',
    () {
      const path = 'test/unit/tooling/private_file_inventory_rekey_test.dart';
      final current = measurePatterns({
        path: r"""
void main() {
  final root = Directory.systemTemp.createTempSync('inventory_rekey.');
  final source = File('${root.path}/lib/old.dart');
  source.parent.createSync(recursive: true);
  source.writeAsStringSync('void save() {}');
  final inventory = File('${root.path}/inventory.json')
    ..writeAsStringSync('synthetic inventory');
  expect(inventory.readAsStringSync(), 'synthetic inventory');
  root.deleteSync(recursive: true);
}
""",
      })['source_text_assertions']!;
      // The syntactic conjunction cannot prove receiver provenance across setup,
      // callbacks and aliases. Keep its conservative detection and review this
      // single path rather than exempting every test that creates a temp folder.
      // This synthetic fixture has its own reviewed limit: it need not exist in
      // the repository's measured baseline.
      final reviewedLimits = {path: 1};
      expect(current, {path: 1});
      expect(ratchetViolations(current, {}), isNotEmpty);
      expect(ratchetViolations(current, reviewedLimits), isEmpty);
      expect(
        ratchetViolations({
          'test/unit/tooling/unreviewed_fixture_test.dart': 1,
        }, reviewedLimits),
        isNotEmpty,
      );
    },
  );
  for (final expression in [
    "error.message.toString().contains('bad')",
    "error.message.toString().toLowerCase().startsWith('bad')",
    "failure.error.message.toString() == 'bad'",
    r"'${error.message}'.contains('bad')",
    r"'${error.message.toString()}'.endsWith('bad')",
    r"'$error' == 'bad'",
    r"'failure: ${failure.error}'.contains('bad')",
    r"RegExp('bad').hasMatch('${error.message}')",
    r"switch ('${error.message}') { 'bad' => true, _ => false }",
  ]) {
    test('error text conversion fixture: $expression', () {
      expect(
        measurePatterns({
          'lib/fixture.dart':
              'void f(dynamic error, dynamic failure) { final checked = $expression; }',
        })['error_message_checks'],
        {'lib/fixture.dart': 1},
      );
    });
  }
  for (final receiver in [
    '(error)',
    'error!',
    '(error as dynamic)',
    '(await error)',
    '(error..observe())',
  ]) {
    for (final text in ['$receiver.message', '$receiver.toString()']) {
      test('transparent receiver fixture: $text', () {
        expect(
          measurePatterns({
            'lib/fixture.dart':
                "void f(dynamic error) async { $text.contains('bad'); }",
          })['error_message_checks'],
          {'lib/fixture.dart': 1},
        );
      });
    }
  }
  for (final text in [
    '(error.message)',
    'error.message!',
    '(error.message as String)',
    '(await error.message)',
    '(error.message..trim())',
    '((await (error! as dynamic)).message! as String)',
  ]) {
    test('transparent message fixture: $text', () {
      expect(
        measurePatterns({
          'lib/fixture.dart':
              "void f(dynamic error) async { $text.contains('bad'); }",
        })['error_message_checks'],
        {'lib/fixture.dart': 1},
      );
    });
  }
  for (final expression in [
    "error.message.contains('bad') == false",
    "false != error.message.startsWith('bad')",
    "!error.message.endsWith('bad')",
    "(!error.message.contains('bad')) == true",
    "error.message.contains('bad').toString() == 'false'",
    "switch (error.message.contains('bad')) { true => 1, _ => 0 }",
  ]) {
    test('predicate counted once fixture: $expression', () {
      expect(
        measurePatterns({
          'lib/fixture.dart':
              'void f(dynamic error) { final value = $expression; }',
        })['error_message_checks'],
        {'lib/fixture.dart': 1},
      );
    });
  }
  for (final path in [
    r"r'lib\a.dart'",
    r"'lib\\a.dart'",
    r"r'C:\project\lib\a.dart'",
    r"'${root}\\lib\\a.dart'",
  ]) {
    test('Windows source path fixture: $path', () {
      expect(
        measurePatterns({
          'test/fixture_test.dart':
              "void main() { expect(File($path).readAsStringSync(), contains('policy')); }",
        })['source_text_assertions'],
        {'test/fixture_test.dart': 1},
      );
    });
  }
  // One bounded adversarial pass: three ordinary syntax variants per policy.
  final probes = <String, List<(String, int)>>{
    'legacy_riverpod': [
      ("import 'package:riverpod/legacy.dart' as old;", 1),
      (
        "import 'clean.dart' if (dart.library.io) 'package:riverpod/legacy.dart';",
        1,
      ),
      ("export 'package:riverpod/legacy.dart' show StateProvider;", 1),
    ],
    'concrete_repository_casts': [
      ('void f(dynamic r) { r as ConcreteRepository?; }', 1),
      ('void f(dynamic r) { r as sdk.ConcreteRepository; }', 1),
      ('void f(dynamic r) { (r) as ConcreteRepository<int>; }', 1),
    ],
    'format_exception_subclasses': [
      ('class Bad extends sdk.FormatException {}', 1),
      ('final class Bad extends FormatException {}', 1),
      ('class Bad extends FormatException implements Marker {}', 1),
    ],
    'error_message_checks': [
      (
        "void f(dynamic error) { error.message.trim().replaceAll('x', '').contains('bad'); }",
        1,
      ),
      ("void f(dynamic error) { error.message.contains('bad') != true; }", 1),
      ('void f(dynamic error) { error.message != (null); }', 0),
    ],
    'supabase_instance': [
      ('void f() { sdk.Supabase.instance; }', 1),
      ('void f() { (Supabase).instance; }', 1),
      ('void f() { (sdk.Supabase).instance; }', 1),
    ],
    'dio_construction': [
      ('void f() { new Dio(); }', 1),
      ('void f() { Dio.new(); }', 1),
      ('void f() { sdk.Dio.named(); }', 1),
    ],
    'database_encryption_instance': [
      ('void f() { sdk.DatabaseEncryptionManager.instance; }', 1),
      ('void f() { (DatabaseEncryptionManager).instance; }', 1),
      ('void f() { (sdk.DatabaseEncryptionManager).instance; }', 1),
    ],
    'source_text_assertions': [
      (
        "void f() { expect(File(p.join('lib', 'a.dart')).readAsStringSync(), 'policy'); }",
        1,
      ),
      (
        "void f() { assert(File('./lib/a.dart').readAsLinesSync().contains('policy')); }",
        1,
      ),
      (
        "void f() async { expectLater(await File('lib/a.dart').readAsString(), contains('policy')); }",
        1,
      ),
    ],
    'comment_and_filename_residue': [
      ('/// phase_7\nvoid f() {}', 1),
      ('void f() {} /* lane_8 */', 1),
      ('// bd-abcd', 1),
    ],
  };
  for (final entry in probes.entries) {
    for (var i = 0; i < entry.value.length; i++) {
      final (source, expected) = entry.value[i];
      test('adversarial fixture: ${entry.key} variant ${i + 1}', () {
        final path = entry.key == 'source_text_assertions'
            ? 'test/probe_test.dart'
            : 'lib/probe.dart';
        expect(
          measurePatterns({
            'lib/repository.dart': 'class ConcreteRepository<T> {}',
            path: source,
          })[entry.key],
          expected == 0 ? <String, int>{} : {path: expected},
          reason: source,
        );
      });
    }
  }
  test('direct error toString text checks remain recognized', () {
    expect(
      measurePatterns({
        'lib/fixture.dart': """
void f(dynamic error) {
  error.toString() == 'bad';
  error.toString().toLowerCase().contains('bad');
}
""",
      })['error_message_checks'],
      {'lib/fixture.dart': 2},
    );
  });
  test('error text conversions preserve non-text-check exclusions', () {
    final measured = measurePatterns({
      'lib/fixture.dart': r"""
void f(dynamic error, dynamic other, dynamic message) {
  final text = '${error.message} $error';
  print(error.message.toString());
  error == other;
  error.message.toString() == null;
  '${message.text}'.contains('bad');
  message.toString().contains('bad');
}
""",
    });
    expect(measured['error_message_checks'], isEmpty);
  });
  test('scanners and ratchet ceilings distinguish planted violations', () {
    const source = """
import 'package:flutter_riverpod/legacy.dart';
class ConcreteRepository {}
class BadException extends FormatException {}
void run(dynamic repository, dynamic error) {
  repository as ConcreteRepository;
  error.message.contains('failure');
  Supabase.instance;
  Dio();
  DatabaseEncryptionManager.instance;
}
// round R9 #123 2026-11-15
""";
    final bad = measurePatterns({
      'lib/planted.dart': source,
      'test/planted_test.dart':
          "void main() { expect(File('lib/a.dart').readAsStringSync(), contains('bad')); }",
    });
    for (final name in patternNames.take(7)) {
      expect(bad[name], {'lib/planted.dart': 1}, reason: name);
    }
    for (final name in patternNames) {
      final found = bad[name]!;
      expect(found, isNotEmpty, reason: name);
      expect(ratchetViolations(found, {}), isNotEmpty, reason: name);
      expect(ratchetViolations(found, found), isEmpty, reason: name);
      expect(ratchetViolations({}, found), isEmpty, reason: name);
      final path = found.keys.first;
      expect(
        ratchetViolations({path: found[path]! + 1}, found),
        isNotEmpty,
        reason: '$name must reject growth in an existing path',
      );
      expect(
        ratchetViolations({'new.dart': 1}, found),
        isNotEmpty,
        reason: '$name must reject replacement paths',
      );
    }
    expect(
      ratchetViolations(
        bad['comment_and_filename_residue']!,
        {},
        existingFiles: {'lib/planted.dart'},
      ),
      isEmpty,
    );
    expect(
      ratchetViolations(
        bad['comment_and_filename_residue']!,
        {},
        existingFiles: {},
      ),
      isNotEmpty,
    );
    final alternate = measurePatterns({
      'lib/qualified.dart': """
import 'clean.dart' if (dart.library.io) 'package:hooks_riverpod/legacy.dart';
void run(dynamic error) {
  sdk.Supabase.instance;
  sdk.DatabaseEncryptionManager.instance;
  sdk.Dio();
  sdk.Dio.named();
  new sdk.Dio();
  switch (error.message) { case 'bad': break; }
}
""",
      'test/lines_test.dart':
          "void main() { assert(File('lib/a.dart').readAsLinesSync().contains('bad')); }",
    });
    expect(alternate['legacy_riverpod'], {'lib/qualified.dart': 1});
    expect(alternate['supabase_instance'], {'lib/qualified.dart': 1});
    expect(alternate['database_encryption_instance'], {
      'lib/qualified.dart': 1,
    });
    expect(alternate['dio_construction'], {'lib/qualified.dart': 3});
    expect(alternate['error_message_checks'], {'lib/qualified.dart': 1});
    expect(alternate['source_text_assertions'], {'test/lines_test.dart': 1});
    final good = measurePatterns({
      'lib/clean.dart': """
// Ordinary explanation with no work history.
abstract interface class AbstractRepository {}
void run(dynamic repository, dynamic message) {
  repository as AbstractRepository;
  message.text.contains('hello');
  error.message == null;
  errorMessage != null;
  final example = 'Supabase.instance Dio() #123';
}
""",
    });
    for (final name in patternNames) {
      expect(good[name], isEmpty, reason: name);
    }
    for (final filename in [
      'round_2.dart',
      'phase5_case.dart',
      '2026_11_15.dart',
      'agent_round_2_test.dart',
      'agent_r2a_test.dart',
      'agent_2026_11_15_test.dart',
    ]) {
      expect(
        measurePatterns({'lib/$filename': ''})['comment_and_filename_residue'],
        isNotEmpty,
        reason: filename,
      );
    }
  });
}
