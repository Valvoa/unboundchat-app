// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('every connect-degraded event supplies full safe context', () {
    final violations = <String>[];
    for (final file
        in Directory('lib')
            .listSync(recursive: true)
            .whereType<File>()
            .where((f) => f.path.endsWith('.dart'))) {
      final source = file.readAsStringSync();
      if (!source.contains('LogEvents.apiHermesConnectDegraded')) continue;
      final result = parseString(content: source, path: file.path);
      result.unit.accept(
        _Calls((node) {
          if (!{
            'event',
            'runDetachedAction',
            'bounded',
            'boundedOr',
          }.contains(node.methodName.name)) {
            return;
          }
          if (!node.argumentList.arguments.any(
            (a) => a.toSource().contains('LogEvents.apiHermesConnectDegraded'),
          )) {
            return;
          }
          final fields = node.argumentList.arguments
              .whereType<NamedExpression>()
              .where((a) => a.name.label.name == 'fields')
              .firstOrNull;
          final keys = _Keys();
          fields?.expression.accept(keys);
          for (final key in [
            'stage',
            'gateway',
            'errorRuntimeType',
            'errorCode',
            'reason',
          ]) {
            if (!keys.values.contains(key)) {
              violations.add(
                '${file.path}:${result.lineInfo.getLocation(node.offset).lineNumber}: missing $key',
              );
            }
          }
        }),
      );
    }
    expect(violations, isEmpty, reason: violations.join('\n'));
  });
}

class _Calls extends RecursiveAstVisitor<void> {
  _Calls(this.check);
  final void Function(MethodInvocation) check;
  @override
  void visitMethodInvocation(MethodInvocation node) {
    check(node);
    super.visitMethodInvocation(node);
  }
}

class _Keys extends RecursiveAstVisitor<void> {
  final values = <String>{};
  @override
  void visitMapLiteralEntry(MapLiteralEntry node) {
    final key = node.key;
    if (key is SimpleStringLiteral) values.add(key.value);
    super.visitMapLiteralEntry(node);
  }
}
