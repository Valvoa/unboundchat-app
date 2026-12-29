// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:analyzer/dart/analysis/features.dart';
import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';

void main() {
  test('pause table is local only', () {
    for (final file
        in Directory('lib/services/sync')
            .listSync(recursive: true)
            .whereType<File>()
            .where((file) => file.path.endsWith('.dart'))) {
      final unit = _unit(file.path);
      expect(
        file.readAsStringSync(),
        allOf(
          isNot(contains('agentPermissionPauses')),
          isNot(contains('agent_permission_pauses')),
        ),
        reason: file.path,
      );
      expect(
        _nodes<SimpleIdentifier>(unit).map((node) => node.name),
        everyElement(
          allOf(
            isNot(contains('agentPermissionPauses')),
            isNot(contains('agent_permission_pauses')),
          ),
        ),
        reason: file.path,
      );
      expect(
        [
          ..._nodes<StringLiteral>(
            unit,
          ).map((node) => node.stringValue).whereType<String>(),
          ..._nodes<InterpolationString>(unit).map((node) => node.value),
        ],
        everyElement(
          allOf(
            isNot(contains('agentPermissionPauses')),
            isNot(contains('agent_permission_pauses')),
          ),
        ),
        reason: file.path,
      );
    }
  });

  test('migration dispatcher covers v2..v74 with no gaps', () {
    final dispatcher =
        _unit('lib/core/database/migrations/migration_steps.dart').declarations
            .whereType<FunctionDeclaration>()
            .singleWhere((node) => node.name.lexeme == 'runMigrationSteps');
    final versions = <int>[];
    for (final statement in _nodes<IfStatement>(dispatcher)) {
      final condition = statement.expression;
      if (condition is! BinaryExpression ||
          condition.leftOperand is! SimpleIdentifier ||
          (condition.leftOperand as SimpleIdentifier).name != 'from') {
        continue;
      }
      expect(condition.operator.lexeme, '<');
      final version = (condition.rightOperand as IntegerLiteral).value!;
      versions.add(version);
      final body = statement.thenStatement;
      expect(body, isA<ExpressionStatement>());
      final expression = (body as ExpressionStatement).expression;
      expect(expression, isA<AwaitExpression>());
      final call =
          (expression as AwaitExpression).expression as MethodInvocation;
      expect(call.target, isNull);
      expect(call.methodName.name, 'migrateToV$version');
      expect(
        call.argumentList.arguments.map(
          (argument) => (argument as SimpleIdentifier).name,
        ),
        ['m', 'db'],
      );
    }
    expect(versions, [for (var version = 2; version <= 74; version++) version]);
  });

  test('database schemaVersion matches the dispatcher ceiling', () {
    expect(AppDatabase.currentSchemaVersion, 74);
    final database = _unit('lib/core/database/database.dart').declarations
        .whereType<ClassDeclaration>()
        .singleWhere((node) => node.namePart.typeName.lexeme == 'AppDatabase');
    final getter = database.body.members
        .whereType<MethodDeclaration>()
        .singleWhere(
          (node) => node.isGetter && node.name.lexeme == 'schemaVersion',
        );
    final expression = (getter.body as ExpressionFunctionBody).expression;
    expect(expression, isA<SimpleIdentifier>());
    expect((expression as SimpleIdentifier).name, 'currentSchemaVersion');
  });
}

CompilationUnit _unit(String path) => parseString(
  content: File(path).readAsStringSync(),
  path: path,
  featureSet: FeatureSet.latestLanguageVersion(),
  throwIfDiagnostics: true,
).unit;

Iterable<T> _nodes<T extends AstNode>(AstNode node) sync* {
  if (node is T) yield node;
  for (final child in node.childEntities.whereType<AstNode>()) {
    yield* _nodes<T>(child);
  }
}
