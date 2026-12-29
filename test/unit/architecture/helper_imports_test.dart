// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:flutter_test/flutter_test.dart';

Set<String> _testImportsAndExports(String source) {
  final unit = parseString(content: source, throwIfDiagnostics: false).unit;
  return {
    for (final directive in unit.directives.whereType<NamespaceDirective>())
      for (final uri in [
        directive.uri.stringValue,
        ...directive.configurations.map(
          (configuration) => configuration.uri.stringValue,
        ),
      ])
        if (uri != null &&
            Uri.parse(uri).scheme != 'package' &&
            Uri.parse(uri).path.endsWith('_test.dart'))
          uri,
  };
}

void main() {
  test('test files import or export helpers instead of other test files', () {
    final baselineFile = File(
      'test/unit/architecture/helper_imports_baseline.json',
    );
    final baselineRows = jsonDecode(baselineFile.readAsStringSync()) as List;
    final baseline = baselineRows.map(jsonEncode).toSet();
    expect(
      baseline.length,
      baselineRows.length,
      reason: 'Duplicate baseline pairs',
    );
    final actual = <String>{};
    for (final file in Directory(
      'test',
    ).listSync(recursive: true, followLinks: false).whereType<File>()) {
      if (!file.path.endsWith('.dart')) continue;
      for (final target in _testImportsAndExports(file.readAsStringSync())) {
        actual.add(jsonEncode([file.path.replaceAll('\\', '/'), target]));
      }
    }
    final added = actual.difference(baseline).toList()..sort();
    final removed = baseline.difference(actual).toList()..sort();
    // Keep removals green so independent helper extractions can land first.
    // ignore: avoid_print
    print(
      'Test import/export baseline: ${baseline.length}; actual: ${actual.length}.',
    );
    if (removed.isNotEmpty) {
      // ignore: avoid_print
      print(
        'Lower helper_imports_baseline.json by removing ${removed.length} stale pairs:\n${removed.join('\n')}',
      );
    }
    expect(
      added,
      isEmpty,
      reason:
          'Move shared fixtures to helpers. New test imports/exports:\n${added.join('\n')}',
    );
  });

  test('scanner checks imports and exports and ignores embedded source', () {
    expect(
      _testImportsAndExports('''
      // import 'comment_test.dart';
      const source = "import 'embedded_test.dart';";
      import 'base_test.dart'
        if (dart.library.io) 'native_test.dart' as fixture;
      import 'safe.dart';
      export 'exported_test.dart';
      export 'export_base_test.dart'
        if (dart.library.io) 'export_native_test.dart';
      export 'package:fixtures/package_test.dart';
    '''),
      {
        'base_test.dart',
        'native_test.dart',
        'exported_test.dart',
        'export_base_test.dart',
        'export_native_test.dart',
      },
    );
  });
}
