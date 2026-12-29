// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:flutter_test/flutter_test.dart';

const _root = 'lib/services/agent/browser/';

/// Derive the protected surface from the interface, so new engine capabilities
/// cannot silently bypass this boundary. Identifiers include method tear-offs.
Set<String> _profileMethods() {
  final unit = parseString(
    content: File(
      '${_root}agent_browser_session_contracts.dart',
    ).readAsStringSync(),
  ).unit;
  final contract = unit.declarations.whereType<ClassDeclaration>().singleWhere(
    (node) => node.namePart.typeName.lexeme == 'BrowserProfileSessionEngine',
  );
  return contract.body.members
      .whereType<MethodDeclaration>()
      .map((node) => node.name.lexeme)
      .toSet();
}

class _ProfileAccess extends RecursiveAstVisitor<void> {
  _ProfileAccess(this.path, this.methods);
  final String path;
  final Set<String> methods;
  final violations = <String>[];

  @override
  void visitSimpleIdentifier(SimpleIdentifier node) {
    if (methods.contains(node.name) ||
        (path.startsWith(_root) && node.name == 'hosts')) {
      final method = node.thisOrAncestorOfType<MethodDeclaration>();
      final owner = node
          .thisOrAncestorOfType<ClassDeclaration>()
          ?.namePart
          .typeName
          .lexeme;
      final erase =
          path == '${_root}agent_browser_profile_manager.dart' &&
          method?.name.lexeme == 'forgetAgentBrowserData' &&
          node.name == 'forgetAllData';
      final gated =
          path == '${_root}agent_browser_profile_manager.dart' &&
          owner == '_GatedBrowserProfile' &&
          {'sites', 'forget'}.contains(method?.name.lexeme) &&
          method?.body is BlockFunctionBody &&
          (method!.body as BlockFunctionBody).block.statements.first
                  .toSource() ==
              'await gate.requireReady();';
      if (!erase && !gated) {
        violations.add('$path:${node.offset}: ${node.name}');
      }
    }
    super.visitSimpleIdentifier(node);
  }
}

List<String> _violations(String path, String source, Set<String> methods) {
  final visitor = _ProfileAccess(path, methods);
  parseString(content: source).unit.accept(visitor);
  return visitor.violations;
}

void main() {
  test(
    'shared profile capabilities are accessible only through the gated facade or erase',
    () {
      final methods = _profileMethods();
      expect(methods, isNotEmpty);
      final violations = <String>[];
      for (final file in Directory(
        'lib',
      ).listSync(recursive: true).whereType<File>()) {
        if (!file.path.endsWith('.dart')) continue;
        final source = file.readAsStringSync();
        if (!methods.any(source.contains) &&
            !(file.path.startsWith(_root) && source.contains('hosts'))) {
          continue;
        }
        violations.addAll(_violations(file.path, source, methods));
      }
      expect(violations, isEmpty);
    },
  );

  test(
    'contract rejects new ungated calls and tear-offs, including concrete engines',
    () {
      for (final method in _profileMethods()) {
        expect(
          _violations(
            'lib/new_reader.dart',
            'void read(dynamic engine) { engine.$method(); }',
            {method},
          ),
          hasLength(1),
        );
        expect(
          _violations(
            'lib/new_reader.dart',
            'void read(dynamic engine) { final access = engine.$method; }',
            {method},
          ),
          hasLength(1),
        );
        expect(
          _violations(
            '${_root}agent_browser_profile_manager.dart',
            'class _GatedBrowserProfile { void sites(dynamic engine) { engine.$method(); } }',
            {method},
          ),
          hasLength(1),
        );
      }
    },
  );
}
