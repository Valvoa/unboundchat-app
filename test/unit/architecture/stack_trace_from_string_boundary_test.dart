// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:flutter_test/flutter_test.dart';

const _digestFormatter = 'lib/services/logging/app_logger/line_format.dart';

void main() {
  test('production stack text construction stays in the digest formatter', () {
    final violations = _violations(
      _digestFormatter,
      File(_digestFormatter).readAsStringSync(),
    );
    for (final file in Directory(
      'lib',
    ).listSync(recursive: true, followLinks: false).whereType<File>()) {
      final path = file.path.replaceAll('\\', '/');
      if (!path.endsWith('.dart') || path == _digestFormatter) continue;
      violations.addAll(_violations(path, file.readAsStringSync()));
    }
    expect(violations..sort(), isEmpty);
  });

  test('scanner finds constructor uses and ignores comments and strings', () {
    const source = '''
import 'dart:core' as core;
// StackTrace.fromString('comment');
const example = "StackTrace.fromString('example')";
final implicit = StackTrace /* comment */ .
    fromString('stack');
final explicit = new core.StackTrace . fromString('stack');
final qualified = core . StackTrace . fromString('stack');
final tearOff = StackTrace . fromString;
final qualifiedTearOff = core . StackTrace . fromString;
''';
    expect(_violations('lib/example.dart', source), [
      'lib/example.dart:4',
      'lib/example.dart:6',
      'lib/example.dart:7',
      'lib/example.dart:8',
      'lib/example.dart:9',
    ]);
  });

  test('formatter requires exactly one constructor use', () {
    const noUses = '''
// StackTrace.fromString('comment');
const example = "StackTrace.fromString('example')";
''';
    const oneUse = "final trace = StackTrace.fromString('stack');";
    const twoUses = "$oneUse final tearOff = StackTrace.fromString;";

    expect(_violations(_digestFormatter, noUses), [
      '$_digestFormatter: expected 1 StackTrace.fromString use, found 0',
    ]);
    expect(_violations(_digestFormatter, oneUse), isEmpty);
    expect(_violations(_digestFormatter, twoUses), [
      '$_digestFormatter: expected 1 StackTrace.fromString use, found 2',
      '$_digestFormatter:1',
      '$_digestFormatter:1',
    ]);
  });

  test('parse diagnostics fail the check in every file', () {
    const malformed = "final trace = StackTrace.fromString('stack')";
    for (final path in [_digestFormatter, 'lib/example.dart']) {
      expect(_violations(path, malformed), [
        startsWith('$path:1: syntax error: '),
      ]);
    }
  });
}

List<String> _violations(String path, String source) {
  final parsed = parseString(
    content: source,
    path: path,
    throwIfDiagnostics: false,
  );
  int lineNumber(int offset) => parsed.lineInfo.getLocation(offset).lineNumber;
  if (parsed.errors.isNotEmpty) {
    return [
      for (final error in parsed.errors)
        '$path:${lineNumber(error.offset)}: syntax error: ${error.message}',
    ];
  }
  final visitor = _StackTraceConstructorUses();
  parsed.unit.accept(visitor);
  final isFormatter = path == _digestFormatter;
  if (isFormatter && visitor.useOffsets.length == 1) return [];
  return [
    if (isFormatter)
      '$path: expected 1 StackTrace.fromString use, '
          'found ${visitor.useOffsets.length}',
    for (final offset in visitor.useOffsets.values)
      '$path:${lineNumber(offset)}',
  ];
}

class _StackTraceConstructorUses extends RecursiveAstVisitor<void> {
  // Use the member token to identify a use and the enclosing node to report
  // its starting line, including for a multiline expression.
  final useOffsets = <int, int>{};

  void _record(AstNode node, String? owner, SimpleIdentifier? member) {
    if (owner == 'StackTrace' &&
        member != null &&
        member.name == 'fromString') {
      useOffsets.putIfAbsent(member.offset, () => node.offset);
    }
  }

  String? _targetName(Expression? target) => switch (target) {
    SimpleIdentifier(:final name) => name,
    PrefixedIdentifier(:final identifier) => identifier.name,
    _ => null,
  };

  @override
  void visitInstanceCreationExpression(InstanceCreationExpression node) {
    final constructor = node.constructorName;
    _record(node, constructor.type.name.lexeme, constructor.name);
    super.visitInstanceCreationExpression(node);
  }

  @override
  void visitMethodInvocation(MethodInvocation node) {
    _record(node, _targetName(node.realTarget), node.methodName);
    super.visitMethodInvocation(node);
  }

  @override
  void visitConstructorReference(ConstructorReference node) {
    final constructor = node.constructorName;
    _record(node, constructor.type.name.lexeme, constructor.name);
    super.visitConstructorReference(node);
  }

  @override
  void visitPrefixedIdentifier(PrefixedIdentifier node) {
    _record(node, node.prefix.name, node.identifier);
    super.visitPrefixedIdentifier(node);
  }

  @override
  void visitPropertyAccess(PropertyAccess node) {
    _record(node, _targetName(node.realTarget), node.propertyName);
    super.visitPropertyAccess(node);
  }
}
