// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:flutter_test/flutter_test.dart';

const _owner = 'lib/core/storage/shared_secure_storage.dart';
// This relay-only identity has a different native preference namespace, excluded
// from backup. It cannot initialize the default database-key preference owner.
const _isolated =
    'lib/services/installation/installation_identity_service.dart';

List<String> _violations(String source, {bool allowIsolated = false}) {
  final visitor = _StorageVisitor(allowIsolated: allowIsolated);
  parseString(content: source, throwIfDiagnostics: false).unit.accept(visitor);
  return visitor.violations;
}

class _StorageVisitor extends RecursiveAstVisitor<void> {
  _StorageVisitor({required this.allowIsolated});
  final bool allowIsolated;
  final violations = <String>[];

  void _checkConstructor(String type, ArgumentList arguments, String source) {
    if (type != 'FlutterSecureStorage' && type != 'AndroidOptions') return;
    final named = {
      for (final argument in arguments.arguments.whereType<NamedExpression>())
        argument.name.label.name: argument.expression.toSource(),
    };
    final isolated =
        allowIsolated &&
        ((type == 'FlutterSecureStorage' &&
                named['aOptions'] ==
                    'hermesInstallationAndroidStorageOptions') ||
            (type == 'AndroidOptions' &&
                named['storageNamespace'] ==
                    "'unboundchat_hermes_relay_installation'"));
    if (!isolated) violations.add(source);
  }

  @override
  void visitInstanceCreationExpression(InstanceCreationExpression node) {
    _checkConstructor(
      node.constructorName.type.name.lexeme,
      node.argumentList,
      node.toSource(),
    );
    super.visitInstanceCreationExpression(node);
  }

  @override
  void visitMethodInvocation(MethodInvocation node) {
    // An unresolved qualified constructor without const/new is parsed as a
    // method invocation. Check both AST shapes rather than trusting spelling.
    final target = node.realTarget?.toSource().split('.').last;
    final type = {'FlutterSecureStorage', 'AndroidOptions'}.contains(target)
        ? target!
        : node.methodName.name;
    _checkConstructor(type, node.argumentList, node.toSource());
    super.visitMethodInvocation(node);
  }

  @override
  void visitConstructorReference(ConstructorReference node) {
    if ({
      'FlutterSecureStorage',
      'AndroidOptions',
    }.contains(node.constructorName.type.name.lexeme)) {
      violations.add(node.toSource());
    }
    super.visitConstructorReference(node);
  }

  @override
  void visitPrefixedIdentifier(PrefixedIdentifier node) {
    if (const {
      'FlutterSecureStorage',
      'AndroidOptions',
    }.contains(node.prefix.name)) {
      violations.add(node.toSource());
    }
    super.visitPrefixedIdentifier(node);
  }

  @override
  void visitPropertyAccess(PropertyAccess node) {
    if (const {
      'FlutterSecureStorage',
      'AndroidOptions',
    }.contains(node.realTarget.toSource().split('.').last)) {
      violations.add(node.toSource());
    }
    super.visitPropertyAccess(node);
  }

  @override
  void visitNamedExpression(NamedExpression node) {
    if (node.name.label.name == 'aOptions' &&
        !(allowIsolated &&
            node.expression.toSource() ==
                'hermesInstallationAndroidStorageOptions')) {
      violations.add(node.toSource());
    }
    super.visitNamedExpression(node);
  }

  @override
  void visitExtendsClause(ExtendsClause node) {
    if (node.superclass.name.lexeme == 'FlutterSecureStorage') {
      violations.add(node.toSource());
    }
    super.visitExtendsClause(node);
  }
}

void main() {
  test('default native preferences can only be opened by the policy owner', () {
    final violations = <String>[];
    for (final file in Directory(
      'lib',
    ).listSync(recursive: true).whereType<File>()) {
      if (!file.path.endsWith('.dart') || file.path == _owner) {
        continue;
      }
      for (final violation in _violations(
        file.readAsStringSync(),
        allowIsolated: file.path == _isolated,
      )) {
        violations.add('${file.path}: $violation');
      }
    }
    expect(violations, isEmpty);
  });

  test('policy scanner rejects unsafe defaults, overrides and subclasses', () {
    for (final source in [
      'final storage = const FlutterSecureStorage();',
      'final storage = plugin.FlutterSecureStorage();',
      'final options = AndroidOptions(resetOnError: true);',
      'final options = plugin.AndroidOptions.biometric(resetOnError: true);',
      'final factory = FlutterSecureStorage.new;',
      'final factory = plugin.FlutterSecureStorage.new;',
      'void run() { storage.read(key: "k", aOptions: options); }',
      'class Unsafe extends FlutterSecureStorage {}',
    ]) {
      expect(_violations(source), isNotEmpty, reason: source);
      expect(
        _violations(source, allowIsolated: true),
        isNotEmpty,
        reason: source,
      );
    }
    expect(
      _violations('final storage = SharedSecureStorage.standard;'),
      isEmpty,
    );
  });
}
