// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:flutter_test/flutter_test.dart';

/// Follow packages as well as relative imports: a local-only scan misses plugin
/// dependencies hidden behind otherwise innocuous shared helpers.
final class _ImportGraph {
  _ImportGraph(this.packageRoots, this.readSource);

  final Map<String, Uri> packageRoots;
  final String Function(Uri) readSource;
  final _edges = <Uri, List<String>>{};

  Uri _resolve(Uri source, String target) {
    final uri = Uri.parse(target);
    if (uri.scheme != 'package') return source.resolveUri(uri);
    final segments = uri.pathSegments;
    final root = packageRoots[segments.first];
    if (root == null) throw StateError('Unresolved package import: $target');
    return root.resolve(segments.skip(1).join('/'));
  }

  List<String> _imports(Uri source) => _edges.putIfAbsent(source, () {
    final unit = parseString(
      content: readSource(source),
      throwIfDiagnostics: false,
    ).unit;
    return [
      for (final directive
          in unit.directives.whereType<UriBasedDirective>()) ...[
        if (directive.uri.stringValue case final String uri) uri,
        if (directive is NamespaceDirective)
          for (final configuration in directive.configurations)
            if (configuration.uri.stringValue case final String uri) uri,
      ],
    ];
  });

  List<String> violations(Uri root) {
    final visited = <Uri>{};
    final failures = <String>[];
    void visit(Uri source, List<String> chain) {
      if (!visited.add(source)) return;
      final targets = _imports(source);
      final forbidden = targets.where((target) {
        final uri = Uri.parse(target);
        return target == 'dart:ui' ||
            (uri.scheme == 'package' &&
                {
                  'flutter',
                  'supabase_flutter',
                }.contains(uri.pathSegments.first));
      }).toList();
      if (forbidden.isNotEmpty) {
        failures.addAll(
          forbidden.map((target) => [...chain, target].join(' -> ')),
        );
        // This root already violates purity. Stop at the platform boundary
        // rather than inspecting unrelated implementation details beyond it.
        return;
      }
      for (final target in targets) {
        if (Uri.parse(target).scheme != 'dart') {
          visit(_resolve(source, target), [...chain, target]);
        }
      }
    }

    visit(root, [root.toFilePath()]);
    return failures;
  }
}

Map<String, Uri> _packageRoots(Uri configUri, Map<String, dynamic> config) {
  final roots = <String, Uri>{};
  for (final package in config['packages'] as List<dynamic>) {
    // Package-config rootUri denotes a directory even without a trailing slash.
    final root = package['rootUri'] as String;
    roots[package['name'] as String] = configUri
        .resolve(root.endsWith('/') ? root : '$root/')
        .resolve(package['packageUri'] as String? ?? '');
  }
  return roots;
}

void main() {
  test(
    'package roots resolve directory URIs with or without trailing slashes',
    () {
      expect(
        _packageRoots(Uri.file('/app/.dart_tool/package_config.json'), {
          'packages': [
            {'name': 'app', 'rootUri': '../', 'packageUri': 'lib/'},
            {
              'name': 'helper',
              'rootUri': 'file:///cache/helper',
              'packageUri': 'lib/',
            },
          ],
        }),
        {
          'app': Uri.directory('/app/lib'),
          'helper': Uri.directory('/cache/helper/lib'),
        },
      );
    },
  );

  test(
    'pure-Dart child programs keep their transitive imports free of Flutter',
    () {
      final configFile = File('.dart_tool/package_config.json').absolute;
      final config =
          jsonDecode(configFile.readAsStringSync()) as Map<String, dynamic>;
      final packages = _packageRoots(configFile.uri, config);
      final graph = _ImportGraph(
        packages,
        (uri) => File.fromUri(uri).readAsStringSync(),
      );
      final children = Directory('test/fixtures')
          .listSync(recursive: true)
          .whereType<File>()
          .where((file) => file.path.endsWith('_child.dart'))
          .toList();
      expect(children, isNotEmpty);
      final failures = [
        for (final root in children) ...graph.violations(root.absolute.uri),
      ];
      expect(failures, isEmpty, reason: failures.join('\n'));
    },
  );

  test(
    'scanner catches relative, package, export and conditional back-edges',
    () {
      final root = Uri.file('/fixture/child.dart');
      final sources = <Uri, String>{
        root: "import 'bridge.dart';",
        root.resolve('bridge.dart'): "export 'package:helper/helper.dart';",
        Uri.file('/packages/helper/helper.dart'): '''
        import 'safe.dart' if (dart.library.ui) 'package:flutter/services.dart';
        export 'package:supabase_flutter/supabase_flutter.dart';
        part 'native.dart';
      ''',
        Uri.file('/packages/helper/safe.dart'): "import 'dart:io';",
        Uri.file('/packages/helper/native.dart'): "import 'dart:ui';",
      };
      final graph = _ImportGraph({
        'helper': Uri.directory('/packages/helper'),
      }, (uri) => sources[uri]!);
      final prefix =
          '${root.toFilePath()} -> bridge.dart -> '
          'package:helper/helper.dart -> ';
      expect(graph.violations(root), [
        '${prefix}package:flutter/services.dart',
        '${prefix}package:supabase_flutter/supabase_flutter.dart',
      ]);
      sources[Uri.file('/packages/helper/helper.dart')] =
          "import 'safe.dart'; part 'native.dart';";
      final partGraph = _ImportGraph({
        'helper': Uri.directory('/packages/helper'),
      }, (uri) => sources[uri]!);
      expect(partGraph.violations(root), ['${prefix}native.dart -> dart:ui']);
    },
  );

  test(
    'scanner accepts pure Dart packages, cycles and similarly named packages',
    () {
      final root = Uri.file('/fixture/child.dart');
      final sources = <Uri, String>{
        root: "import 'package:flutter_like/helper.dart';",
        Uri.file('/packages/helper.dart'):
            "import 'dart:io'; export 'cycle.dart';",
        Uri.file('/packages/cycle.dart'): "export 'helper.dart';",
      };
      final graph = _ImportGraph({
        'flutter_like': Uri.directory('/packages'),
      }, (uri) => sources[uri]!);
      expect(graph.violations(root), isEmpty);
    },
  );
}
