// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

const _baselinePath = 'test/unit/architecture/test_doubles_baseline.json';
const _sharedMock = 'test/helpers/mock_secure_storage_service.dart';
const _secureStorage =
    'lib/services/storage/secure_storage_service.dart#SecureStorageService';

String? _target(String from, String? uri) {
  if (uri == null) return null;
  const package = 'package:unboundchat/';
  if (uri.startsWith(package)) return 'lib/${uri.substring(package.length)}';
  if (Uri.parse(uri).hasScheme) return null;
  return p.posix.normalize(p.posix.join(p.posix.dirname(from), uri));
}

bool _visible(NamespaceDirective directive, String name) {
  for (final combinator in directive.combinators) {
    if (combinator is ShowCombinator &&
        !combinator.shownNames.any((n) => n.name == name)) {
      return false;
    }
    if (combinator is HideCombinator &&
        combinator.hiddenNames.any((n) => n.name == name)) {
      return false;
    }
  }
  return true;
}

Iterable<String> _targets(String file, NamespaceDirective directive) sync* {
  for (final uri in [
    directive.uri.stringValue,
    for (final config in directive.configurations) config.uri.stringValue,
  ]) {
    final target = _target(file, uri);
    if (target != null) yield target;
  }
}

String? _typeName(CompilationUnitMember node) => switch (node) {
  ClassDeclaration() => node.namePart.typeName.lexeme,
  ClassTypeAlias() => node.name.lexeme,
  MixinDeclaration() => node.name.lexeme,
  EnumDeclaration() => node.namePart.typeName.lexeme,
  GenericTypeAlias() => node.name.lexeme,
  ExtensionTypeDeclaration() => node.primaryConstructor.typeName.lexeme,
  _ => null,
};

/// Parse, rather than regex-match, declarations and their import/export scopes.
/// Identities include the defining lib path to distinguish equal type names.
class _Inventory {
  _Inventory(this.sources) {
    for (final file in sources.keys) {
      for (final part in unit(file).directives.whereType<PartDirective>()) {
        final target = _target(file, part.uri.stringValue);
        if (target != null) owners[target] = file;
      }
    }
  }

  final Map<String, String> sources;
  final units = <String, CompilationUnit>{};
  final owners = <String, String>{};
  final interfaces = <String, List<List<String>>>{};
  final emptySecureStorageMocks = <List<String>>[];

  CompilationUnit unit(String file) => units.putIfAbsent(
    file,
    () => parseString(content: sources[file]!, path: file).unit,
  );

  Set<String> _exported(String file, String name, Set<String> seen) {
    if (!sources.containsKey(file) || !seen.add(file)) return {};
    final ast = unit(file);
    final local = ast.declarations.any((d) => _typeName(d) == name);
    if (local) return {'$file#$name'};
    final found = <String>{};
    for (final part in ast.directives.whereType<PartDirective>()) {
      final target = _target(file, part.uri.stringValue);
      if (target != null && sources.containsKey(target)) {
        if (unit(target).declarations.any((d) => _typeName(d) == name)) {
          found.add('$target#$name');
        }
      }
    }
    if (name.startsWith('_')) return found;
    for (final export in ast.directives.whereType<ExportDirective>()) {
      if (!_visible(export, name)) continue;
      for (final target in _targets(file, export)) {
        found.addAll(_exported(target, name, {...seen}));
      }
    }
    return found;
  }

  Set<String> _lookup(String file, NamedType type) {
    final owner = owners[file] ?? file;
    final name = type.name.lexeme;
    final prefix = type.importPrefix?.name.lexeme;
    if (prefix == null) {
      final local = _exported(owner, name, {});
      if (local.isNotEmpty) return local;
    }
    final found = <String>{};
    for (final import in unit(owner).directives.whereType<ImportDirective>()) {
      if (import.prefix?.name != prefix || !_visible(import, name)) continue;
      for (final target in _targets(owner, import)) {
        if (!name.startsWith('_')) {
          found.addAll(_exported(target, name, {}));
        }
      }
    }
    return found;
  }

  Set<String> _resolve(
    String file,
    NamedType type, [
    Set<String> seen = const {},
  ]) {
    final found = <String>{};
    for (final identity in _lookup(file, type)) {
      if (seen.contains(identity)) continue;
      final separator = identity.indexOf('#');
      final definingFile = identity.substring(0, separator);
      final name = identity.substring(separator + 1);
      for (final declaration in unit(definingFile).declarations) {
        if (_typeName(declaration) != name) continue;
        if (declaration is GenericTypeAlias) {
          // Typedefs are transparent; resolve in the alias's own library scope.
          // A visited identity bounds malformed cycles without hiding siblings.
          final aliased = declaration.type;
          if (aliased is NamedType) {
            found.addAll(_resolve(definingFile, aliased, {...seen, identity}));
          }
        } else {
          found.add(identity);
        }
      }
    }
    return found;
  }

  void measure() {
    final files = sources.keys.where((f) => f.startsWith('test/')).toList()
      ..sort();
    for (final file in files) {
      for (final node in unit(file).declarations) {
        final (name, types) = switch (node) {
          ClassDeclaration() => (
            node.namePart.typeName.lexeme,
            [
              ?node.extendsClause?.superclass,
              ...?node.implementsClause?.interfaces,
            ],
          ),
          ClassTypeAlias() => (
            node.name.lexeme,
            [node.superclass, ...?node.implementsClause?.interfaces],
          ),
          MixinDeclaration() => (
            node.name.lexeme,
            [...?node.implementsClause?.interfaces],
          ),
          EnumDeclaration() => (
            node.namePart.typeName.lexeme,
            [...?node.implementsClause?.interfaces],
          ),
          ExtensionTypeDeclaration() => (
            node.primaryConstructor.typeName.lexeme,
            [...?node.implementsClause?.interfaces],
          ),
          _ => (null, <NamedType>[]),
        };
        if (name == null) continue;
        final implemented = {
          for (final type in types)
            ..._resolve(file, type).where((id) => id.startsWith('lib/')),
        };
        for (final interface in implemented) {
          interfaces.putIfAbsent(interface, () => []).add([file, name]);
        }
        if (implemented.contains(_secureStorage) &&
            node is ClassDeclaration &&
            node.extendsClause?.superclass.name.lexeme == 'Mock' &&
            node.body.members.isEmpty &&
            node.withClause == null) {
          emptySecureStorageMocks.add([file, name]);
        }
      }
    }
  }

  Map<String, Object> toJson() => {
    'interfaces': {
      for (final key in interfaces.keys.toList()..sort()) key: interfaces[key]!,
    },
    'emptySecureStorageMocks': emptySecureStorageMocks,
  };
}

Set<String> _entries(Map<String, dynamic> baseline) => {
  for (final entry in (baseline['interfaces'] as Map<String, dynamic>).entries)
    for (final double in entry.value as List<dynamic>)
      '${entry.key}: ${(double as List<dynamic>).join(' :: ')}',
};

List<String> _violations(_Inventory inventory, Map<String, dynamic> baseline) {
  final additions = _entries(inventory.toJson()).difference(_entries(baseline));
  final allowedEmpty = {
    for (final double in baseline['emptySecureStorageMocks'] as List<dynamic>)
      (double as List<dynamic>).join(' :: '),
  };
  return [
    for (final entry in additions.toList()..sort()) 'New test double: $entry',
    for (final double in inventory.emptySecureStorageMocks)
      if (double.first != _sharedMock &&
          !allowedEmpty.contains(double.join(' :: ')))
        'New empty SecureStorageService mock: ${double.join(' :: ')}; '
            'use $_sharedMock',
  ];
}

void main() {
  test('test doubles per lib interface stay within the measured baseline', () {
    final sources = {
      for (final root in ['lib', 'test'])
        for (final file in Directory(
          root,
        ).listSync(recursive: true, followLinks: false).whereType<File>())
          if (file.path.endsWith('.dart'))
            p.posix.joinAll(p.split(file.path)): file.readAsStringSync(),
    };
    final inventory = _Inventory(sources)..measure();
    // Deliberate maintenance only, after reviewing the measured additions:
    // UPDATE_TEST_DOUBLES_BASELINE=1 flutter test --no-pub
    //   test/unit/architecture/test_doubles_test.dart
    if (Platform.environment['UPDATE_TEST_DOUBLES_BASELINE'] == '1') {
      File(_baselinePath).writeAsStringSync(
        '${const JsonEncoder.withIndent('  ').convert(inventory.toJson())}\n',
      );
    }
    final baseline =
        jsonDecode(File(_baselinePath).readAsStringSync())
            as Map<String, dynamic>;
    expect(
      _violations(inventory, baseline),
      isEmpty,
      reason:
          'Reuse an existing double, or explicitly review a baseline update. '
          'Removed doubles need no baseline update.',
    );
    // The JSON is the complete, deterministic listing; avoid flooding CI logs.
    // ignore: avoid_print
    print(
      'Test doubles: ${inventory.interfaces.length} lib interfaces, '
      '${_entries(inventory.toJson()).length} interface/class pairs.',
    );
  });

  test('inventory follows prefixes, exports, combinators and part scopes', () {
    final inventory = _Inventory({
      'lib/api.dart': 'abstract class Service {}',
      'lib/barrel.dart': "export 'api.dart' show Service;",
      'test/fixture.dart': '''
import 'package:unboundchat/barrel.dart' as app;
import 'package:external/api.dart';
part 'fixture_part.dart';
class Stub extends Mock implements app.Service {}
class Alias = Fake with Extra implements app.Service;
mixin Extra {}
class External implements Service {}
''',
      'test/fixture_part.dart': '''
part of 'fixture.dart';
class PartStub extends Fake implements app.Service {}
''',
      'test/hidden.dart': '''
import 'package:unboundchat/barrel.dart' hide Service;
class Hidden implements Service {}
''',
      'test/shadow.dart': '''
import 'package:unboundchat/api.dart';
class Service {}
class Local implements Service {}
''',
    })..measure();
    expect(inventory.interfaces, {
      'lib/api.dart#Service': [
        ['test/fixture.dart', 'Stub'],
        ['test/fixture.dart', 'Alias'],
        ['test/fixture_part.dart', 'PartStub'],
      ],
    });
  });

  test('inventory includes mixins, enums and extension types', () {
    final inventory = _Inventory({
      'lib/api.dart': 'abstract interface class Service {}',
      'test/fixture.dart': '''
import 'package:unboundchat/api.dart';
mixin Forwarding implements Service {}
enum Choice implements Service { stub }
extension type Wrapper(Service value) implements Service {}
''',
    })..measure();
    expect(inventory.interfaces, {
      'lib/api.dart#Service': [
        ['test/fixture.dart', 'Forwarding'],
        ['test/fixture.dart', 'Choice'],
        ['test/fixture.dart', 'Wrapper'],
      ],
    });
    expect(_violations(inventory, _Inventory({}).toJson()), hasLength(3));
  });

  test('inventory follows typedef aliases to their production identity', () {
    final inventory = _Inventory({
      'lib/api.dart': '''
part 'api_part.dart';
abstract interface class Service<T> {}
''',
      'lib/api_part.dart': '''
part of 'api.dart';
typedef PublicAlias<T> = Service<T>;
''',
      'lib/barrel.dart': "export 'api.dart' show PublicAlias;",
      'test/fixture.dart': '''
import 'package:unboundchat/api.dart';
import 'package:unboundchat/barrel.dart' as app;
part 'fixture_part.dart';
typedef Alias = Service<int>;
typedef Chain = Alias;
typedef Generic<T> = app.PublicAlias<T>;
typedef CycleA = CycleB;
typedef CycleB = CycleA;
typedef Callback = Service<int> Function();
class Stub extends Mock implements Alias {}
class Chained extends Mock implements Chain {}
class GenericStub extends Mock implements Generic<int> {}
class PartStub extends Mock implements PartAlias {}
class Cyclic implements CycleA {}
class FunctionStub implements Callback {}
''',
      'test/fixture_part.dart': '''
part of 'fixture.dart';
typedef PartAlias = app.PublicAlias<int>;
''',
    })..measure();
    expect(inventory.interfaces, {
      'lib/api.dart#Service': [
        ['test/fixture.dart', 'Stub'],
        ['test/fixture.dart', 'Chained'],
        ['test/fixture.dart', 'GenericStub'],
        ['test/fixture.dart', 'PartStub'],
      ],
    });
    expect(_violations(inventory, _Inventory({}).toJson()), hasLength(4));
  });

  test(
    'ratchet rejects additions and newly emptied mocks, permits removals',
    () {
      const service = 'lib/services/storage/secure_storage_service.dart';
      _Inventory scan(String body) => _Inventory({
        service: 'class SecureStorageService {}',
        'test/fixture.dart':
            '''
import 'package:unboundchat/services/storage/secure_storage_service.dart' as app;
class Storage extends Mock implements app.SecureStorageService {$body}
''',
      })..measure();
      final behavioral = scan('final value = 1;');
      final baseline = behavioral.toJson();
      final empty = scan('/* no members */');
      expect(_violations(behavioral, baseline), isEmpty);
      expect(_violations(empty, baseline), [
        contains('New empty SecureStorageService mock'),
      ]);
      expect(_violations(empty, empty.toJson()), isEmpty);
      expect(_violations(_Inventory({})..measure(), baseline), isEmpty);
      expect(
        _violations(empty, {
          'interfaces': <String, dynamic>{},
          'emptySecureStorageMocks': <dynamic>[],
        }),
        [
          contains('New test double'),
          contains('New empty SecureStorageService'),
        ],
      );
    },
  );
}
