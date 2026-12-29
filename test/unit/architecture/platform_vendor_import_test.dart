// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:yaml/yaml.dart';

// Vendor SDKs belong only in the selected platform implementation.
const _pins = <String, Set<String>>{};

bool _vendor(String name) => const [
  'firebase',
  '_flutterfire',
  'sentry',
  'purchases',
  'google_sign_in',
  'in_app_update',
  'sign_in_with_apple',
].any((prefix) => name == prefix || name.startsWith('${prefix}_'));

Set<String> _imports(String source) {
  final unit = parseString(content: source).unit;
  final result = <String>{};
  for (final directive in unit.directives.whereType<UriBasedDirective>()) {
    final uris = <String?>[directive.uri.stringValue];
    if (directive is NamespaceDirective) {
      uris.addAll(directive.configurations.map((c) => c.uri.stringValue));
    }
    for (final uri in uris.whereType<String>()) {
      if (!uri.startsWith('package:')) continue;
      final name = uri.substring(8).split('/').first;
      if (_vendor(name)) result.add(name);
    }
  }
  return result;
}

void main() {
  test('both distributions expose the same app-facing facade', () {
    Set<String> surface(String distribution) {
      final unit = parseString(
        content: File(
          'packages/platform_$distribution/lib/unbound_platform.dart',
        ).readAsStringSync(),
      ).unit;
      return {
        for (final declaration
            in unit.declarations.whereType<TopLevelVariableDeclaration>())
          for (final variable in declaration.variables.variables)
            if (!variable.name.lexeme.startsWith('_')) variable.name.lexeme,
        for (final declaration
            in unit.declarations.whereType<FunctionDeclaration>())
          if (!declaration.name.lexeme.startsWith('_')) declaration.name.lexeme,
        for (final export in unit.directives.whereType<ExportDirective>())
          'export:${export.uri.stringValue}',
      };
    }

    expect(surface('play'), surface('foss'));
    expect(
      surface('play'),
      containsAll([
        'platformDistribution',
        'platformDiagnostics',
        'platformPurchases',
        'platformEntitlements',
        'platformUpdates',
        'platformGoogleAuth',
        'platformAppleSignIn',
        'platformPush',
      ]),
    );
  });

  test('shared code has no vendor SDK imports', () {
    final actual = <String, Set<String>>{};
    for (final file in Directory(
      'lib',
    ).listSync(recursive: true).whereType<File>()) {
      if (!file.path.endsWith('.dart')) continue;
      final imports = _imports(file.readAsStringSync());
      if (imports.isNotEmpty) actual[file.path.replaceAll('\\', '/')] = imports;
    }
    expect(actual, _pins, reason: 'Keep SDK imports behind unbound_platform.');
  });

  test('vendor detector catches exports and conditional imports', () {
    expect(
      _imports("""
      import 'package:platform_api/platform_api.dart'
        if (dart.library.io) 'package:firebase_core/firebase_core.dart';
      export 'package:purchases_flutter/purchases_flutter.dart';
      import 'package:sentry/sentry.dart' as vendor;
    """),
      {'firebase_core', 'purchases_flutter', 'sentry'},
    );
    expect(_imports("import 'package:googleapis/drive/v3.dart';"), isEmpty);
  });

  test('API and FOSS packages have no vendor dependency or app back-edge', () {
    for (final name in ['api', 'foss', 'play']) {
      final manifest =
          loadYaml(
                File('packages/platform_$name/pubspec.yaml').readAsStringSync(),
              )
              as YamlMap;
      final dependencies = (manifest['dependencies'] as YamlMap?) ?? YamlMap();
      expect(dependencies.containsKey('unboundchat'), isFalse);
      if (name == 'play') continue;
      expect(dependencies.keys.where((key) => _vendor(key as String)), isEmpty);
      if (name == 'api') expect(dependencies, isEmpty);
    }
    for (final file in Directory(
      'packages/platform_api/lib',
    ).listSync(recursive: true).whereType<File>()) {
      expect(file.readAsStringSync(), isNot(contains('package:')));
    }
    expect(
      (loadYaml(File('packages/platform_play/pubspec.yaml').readAsStringSync())
          as YamlMap)['name'],
      (loadYaml(File('packages/platform_foss/pubspec.yaml').readAsStringSync())
          as YamlMap)['name'],
    );
  });
}
