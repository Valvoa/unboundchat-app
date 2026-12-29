// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:analyzer/dart/analysis/features.dart';
import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('file archive pumps never use an untracked whole-file read', () {
    for (final name in [
      'backup_stream_encryption',
      'backup_crypto_worker',
      'backup_disk_archive',
    ]) {
      expect(_calls(_unit(name), 'readAsBytes'), isEmpty, reason: name);
    }
  });

  test('scheduler and dispatcher share one WorkManager task contract', () {
    final scheduler = _unit('backup_scheduler');
    final isolate = _unit('backup_scheduler_isolate');
    expect(
      scheduler.directives.whereType<PartDirective>().map(
        (d) => d.uri.stringValue,
      ),
      contains('backup_scheduler_isolate.dart'),
    );
    expect(
      isolate.directives.whereType<PartOfDirective>().map(
        (d) => d.uri?.stringValue,
      ),
      contains('backup_scheduler.dart'),
    );
    final units = [scheduler, isolate];
    for (final name in [
      '_kBackupTaskName',
      '_kSyncTaskName',
      '_kPendingScheduledBackupKey',
      '_kPendingSyncKey',
      '_kWorkManagerPreferenceKeyInput',
    ]) {
      final definitions = units
          .expand(_nodes<VariableDeclaration>)
          .where((v) => v.name.lexeme == name)
          .toList();
      expect(definitions, hasLength(1), reason: name);
      final variables = definitions.single.parent! as VariableDeclarationList;
      expect(variables.isConst, isTrue, reason: name);
      expect(
        variables.parent,
        isA<TopLevelVariableDeclaration>(),
        reason: name,
      );
      final value =
          (definitions.single.initializer as StringLiteral).stringValue;
      expect(
        units
            .expand(_nodes<StringLiteral>)
            .where((s) => s.stringValue == value),
        hasLength(1),
        reason: name,
      );
    }
    expect(
      _calls(scheduler, 'registerPeriodicTask').where((call) {
        final args = call.argumentList.arguments;
        return args.length >= 2 &&
            _id(args[0], 'uniqueName') &&
            _id(args[1], '_kBackupTaskName');
      }),
      hasLength(1),
    );
    final dispatcher = _dispatcher(isolate);
    expect(
      _nodes<IfStatement>(dispatcher).where((s) {
        final e = s.expression;
        return e is BinaryExpression &&
            e.operator.lexeme == '==' &&
            _id(e.leftOperand, 'task') &&
            _id(e.rightOperand, '_kBackupTaskName');
      }),
      hasLength(1),
    );
    final saved = _nodes<VariableDeclaration>(
      dispatcher,
    ).singleWhere((v) => v.name.lexeme == 'saved');
    expect((saved.parent! as VariableDeclarationList).isFinal, isTrue);
    final awaited = saved.initializer as AwaitExpression;
    final call = awaited.expression as MethodInvocation;
    expect(_id(call.target, 'prefs'), isTrue);
    expect(call.operator?.lexeme, '.');
    expect(call.methodName.name, 'setString');
    expect(
      call.argumentList.arguments.map((a) => (a as SimpleIdentifier).name),
      ['preferenceKey', 'timestamp'],
    );
    final statement = saved.parent!.parent as VariableDeclarationStatement;
    final block = statement.parent as Block;
    final guard =
        block.statements[block.statements.indexOf(statement) + 1]
            as IfStatement;
    final condition = guard.expression as PrefixExpression;
    expect(condition.operator.lexeme, '!');
    expect(_id(condition.operand, 'saved'), isTrue);
    expect(_nodes<ThrowExpression>(guard.thenStatement), isNotEmpty);
    expect(
      dispatcher.returnType,
      isA<NamedType>().having((t) => t.name.lexeme, 'name', 'void'),
    );
    expect(dispatcher.functionExpression.parameters!.parameters, isEmpty);
    expect(
      dispatcher.metadata.where(
        (a) =>
            a.name.name == 'pragma' &&
            a.arguments?.arguments.single is StringLiteral &&
            (a.arguments!.arguments.single as StringLiteral).stringValue ==
                'vm:entry-point',
      ),
      hasLength(1),
    );
    expect(
      _calls(scheduler, 'initialize').where(
        (c) =>
            c.operator?.lexeme == '.' &&
            c.target is MethodInvocation &&
            (c.target as MethodInvocation).methodName.name == 'Workmanager' &&
            (c.target as MethodInvocation).target == null &&
            (c.target as MethodInvocation).argumentList.arguments.isEmpty &&
            c.argumentList.arguments.length == 1 &&
            _id(c.argumentList.arguments.single, 'callbackDispatcher'),
      ),
      hasLength(1),
    );
  });

  test('dispatcher keeps WorkManager return semantics on all paths', () {
    final dispatcher = _dispatcher(_unit('backup_scheduler_isolate'));
    final callback =
        _calls(dispatcher, 'executeTask').single.argumentList.arguments.single
            as FunctionExpression;
    final returns = _nodes<ReturnStatement>(callback);
    for (final entry in {true: 2, false: 4}.entries) {
      expect(
        returns.where(
          (r) =>
              r.expression is BooleanLiteral &&
              (r.expression as BooleanLiteral).value == entry.key,
        ),
        hasLength(entry.value),
      );
    }
    final catches = _nodes<CatchClause>(
      callback,
    ).where((c) => _phase(c.body, 'taskFailed')).toList();
    expect(catches, hasLength(2));
    for (final clause in catches) {
      final statements = clause.body.statements;
      expect(statements, hasLength(3));
      final journal =
          (statements[0] as ExpressionStatement).expression as AwaitExpression;
      expect(
        (journal.expression as MethodInvocation).methodName.name,
        '_persistBackupIsolateError',
      );
      expect(_phase(journal, 'taskFailed'), isTrue);
      final printCall =
          (statements[1] as ExpressionStatement).expression as MethodInvocation;
      expect(printCall.methodName.name, 'print');
      final message =
          printCall.argumentList.arguments.single as StringInterpolation;
      expect(
        message.elements.whereType<InterpolationString>().map((s) => s.value),
        [
          clause == catches.first
              ? 'WorkManager callback errorType='
              : 'WorkManager sync callback errorType=',
          '',
        ],
      );
      final property =
          message.elements
                  .whereType<InterpolationExpression>()
                  .single
                  .expression
              as PrefixedIdentifier;
      expect(property.prefix.name, clause.exceptionParameter!.name.lexeme);
      expect(property.identifier.name, 'runtimeType');
      _expectFalse(statements.last);
    }
    final unknown = _calls(
      callback,
      '_persistBackupIsolateError',
    ).singleWhere((c) => _phase(c, 'unknownTask'));
    expect(unknown.parent, isA<AwaitExpression>());
    final statement = unknown.parent!.parent as ExpressionStatement;
    final block = statement.parent as Block;
    _expectFalse(block.statements[block.statements.indexOf(statement) + 1]);
  });

  test('dispatcher installs and closes its isolate error listener', () {
    final dispatcher = _dispatcher(_unit('backup_scheduler_isolate'));
    final declaration = _nodes<VariableDeclaration>(
      dispatcher,
    ).singleWhere((v) => v.name.lexeme == 'errorPort');
    expect((declaration.parent! as VariableDeclarationList).isFinal, isTrue);
    final port = declaration.initializer as MethodInvocation;
    expect(port.methodName.name, 'RawReceivePort');
    expect(port.target, isNull);
    expect(port.argumentList.arguments, isEmpty);
    for (final method in ['addErrorListener', 'removeErrorListener']) {
      final call = _calls(dispatcher, method).single;
      expect(call.operator?.lexeme, '.');
      final target = call.target as PrefixedIdentifier;
      expect(target.prefix.name, 'Isolate');
      expect(target.identifier.name, 'current');
      final argument = call.argumentList.arguments.single as PrefixedIdentifier;
      expect(argument.prefix.name, 'errorPort');
      expect(argument.identifier.name, 'sendPort');
    }
    final cleanup = _nodes<FunctionDeclaration>(
      dispatcher,
    ).singleWhere((f) => f.name.lexeme == 'closeErrorListener');
    expect(_calls(cleanup, 'removeErrorListener'), hasLength(1));
    expect(
      _calls(cleanup, 'close').where(
        (c) =>
            c.operator?.lexeme == '.' &&
            _id(c.target, 'errorPort') &&
            c.argumentList.arguments.isEmpty,
      ),
      hasLength(1),
    );
  });
}

void _expectFalse(Statement statement) {
  expect(statement, isA<ReturnStatement>());
  expect(
    (statement as ReturnStatement).expression,
    isA<BooleanLiteral>().having((b) => b.value, 'value', false),
  );
}

bool _phase(AstNode node, String value) => _nodes<PrefixedIdentifier>(node).any(
  (p) =>
      p.prefix.name == 'BackupIsolateErrorPhase' && p.identifier.name == value,
);
bool _id(AstNode? node, String name) =>
    node is SimpleIdentifier && node.name == name;
FunctionDeclaration _dispatcher(CompilationUnit unit) => unit.declarations
    .whereType<FunctionDeclaration>()
    .singleWhere((f) => f.name.lexeme == 'callbackDispatcher');
Iterable<MethodInvocation> _calls(AstNode node, String name) =>
    _nodes<MethodInvocation>(node).where((c) => c.methodName.name == name);
CompilationUnit _unit(String name) => parseString(
  content: File('lib/services/backup/$name.dart').readAsStringSync(),
  path: 'lib/services/backup/$name.dart',
  featureSet: FeatureSet.latestLanguageVersion(),
  throwIfDiagnostics: true,
).unit;
Iterable<T> _nodes<T extends AstNode>(AstNode node) sync* {
  if (node is T) yield node;
  for (final child in node.childEntities.whereType<AstNode>()) {
    yield* _nodes<T>(child);
  }
}
