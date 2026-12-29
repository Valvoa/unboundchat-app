// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/agent/trace/agent_fault_classifier.dart';
import 'package:unboundchat/services/agent/trace/agent_tool_fault.dart';
import 'package:unboundchat/services/logging/log_fields.dart';

void main() {
  test(
    'declared agent fault codes and classified results survive transport',
    () {
      final agentCodes = _stringConstants(
        'lib/services/agent/trace/agent_tool_fault.dart',
        'AgentFaultCode',
      );
      final appCodes = _stringConstants(
        'lib/core/errors/exceptions.dart',
        'AppErrorCode',
      );

      final classifier = _readClass(
        'lib/services/agent/trace/agent_fault_classifier.dart',
        'AgentFaultClassifier',
      );
      final mapping = classifier.body.members
          .whereType<MethodDeclaration>()
          .singleWhere((method) => method.name.lexeme == 'tokenCode');
      final body = mapping.body as ExpressionFunctionBody;
      final cases = (body.expression as SwitchExpression).cases;
      final wildcardArms = cases
          .where((entry) => entry.guardedPattern.pattern is WildcardPattern)
          .toList();
      expect(
        wildcardArms.map((entry) => entry.toSource()),
        ['_ => AgentFaultCode.unknown'],
        reason: 'tokenCode must have exactly one unguarded wildcard arm',
      );
      expect(cases.last, same(wildcardArms.single));
      final classified = {
        for (final entry in cases.take(cases.length - 1))
          for (final token in _tokens(entry.guardedPattern.pattern, {
            'AgentFaultCode': agentCodes,
            'AppErrorCode': appCodes,
          }))
            AgentFaultClassifier.tokenCode(token),
      };

      final codes = {...agentCodes.values, ...classified};
      expect(
        codes.where((code) => AgentFaultCode.wireValue(code) != code),
        isEmpty,
      );
    },
  );

  test('literal agent fault origins survive transport in both spellings', () {
    final rejected = <String>[];
    for (final file in Directory(
      'lib/services/agent',
    ).listSync(recursive: true, followLinks: false).whereType<File>()) {
      if (!file.path.endsWith('.dart')) continue;
      final parsed = parseString(
        path: file.path,
        content: file.readAsStringSync(),
        throwIfDiagnostics: false,
      );
      final visitor = _FaultOrigins();
      parsed.unit.accept(visitor);
      for (final literal in visitor.literals) {
        final dot = literal.stringValue!;
        final wire = LogValue.token(dot).encoded;
        if (wire != 'invalid_token' &&
            AgentToolFaultDiagnostics.origin(dot) == dot &&
            AgentToolFaultDiagnostics.origin(wire) == wire) {
          continue;
        }
        final line = parsed.lineInfo.getLocation(literal.offset).lineNumber;
        rejected.add('${file.path}:$line $dot');
      }
    }
    expect(rejected, isEmpty);
  });
}

// The contract scans direct producer calls. Computed arguments, including
// interpolated fields and stages, are covered by the behavior tests.
final class _FaultOrigins extends RecursiveAstVisitor<void> {
  final literals = <StringLiteral>[];

  @override
  void visitArgumentList(ArgumentList node) {
    final arguments = node.arguments;
    final parent = node.parent;
    final constructor = switch (parent) {
      InstanceCreationExpression(:final constructorName) =>
        constructorName.type.toSource(),
      MethodInvocation(target: null, :final methodName) => methodName.name,
      _ => null,
    };
    if (constructor == 'AgentFault' && arguments.length >= 3) {
      _add(arguments[2]);
    }
    if (constructor == 'AgentToolFault' ||
        parent is MethodInvocation &&
            parent.target?.toSource() == 'AgentFaultClassifier') {
      for (final argument in arguments.whereType<NamedExpression>()) {
        if (argument.name.toSource() == 'origin:') _add(argument.expression);
      }
    }
    super.visitArgumentList(node);
  }

  void _add(Expression expression) {
    if (expression case StringLiteral(stringValue: String())) {
      literals.add(expression);
    }
  }
}

ClassDeclaration _readClass(String path, String name) =>
    parseString(content: File(path).readAsStringSync()).unit.declarations
        .whereType<ClassDeclaration>()
        .singleWhere((type) => type.namePart.typeName.lexeme == name);

Map<String, String> _stringConstants(String path, String name) => {
  for (final field in _readClass(
    path,
    name,
  ).body.members.whereType<FieldDeclaration>())
    if (field.isStatic && field.fields.isConst)
      for (final variable in field.fields.variables)
        if (variable.initializer case final SimpleStringLiteral literal)
          variable.name.lexeme: literal.value,
};

Iterable<String> _tokens(
  DartPattern pattern,
  Map<String, Map<String, String>> constants,
) sync* {
  switch (pattern) {
    case LogicalOrPattern(:final leftOperand, :final rightOperand):
      yield* _tokens(leftOperand, constants);
      yield* _tokens(rightOperand, constants);
    case ConstantPattern(:final expression):
      yield switch (expression) {
        StringLiteral(:final stringValue?) => stringValue,
        PrefixedIdentifier(:final prefix, :final identifier) =>
          constants[prefix.name]![identifier.name]!,
        _ => throw StateError(
          'Unexpected fault token: ${expression.toSource()}',
        ),
      };
    default:
      throw StateError('Unexpected fault pattern: ${pattern.toSource()}');
  }
}
