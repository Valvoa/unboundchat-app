// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/logging/log_fields.dart';

import '../../../tool/generate_failure_alert_registry.dart' as generator;

CompilationUnit _read(String path) =>
    parseString(content: File(path).readAsStringSync(), path: path).unit;

Iterable<T> _nodes<T extends AstNode>(AstNode root) sync* {
  if (root is T) yield root;
  for (final child in root.childEntities.whereType<AstNode>()) {
    yield* _nodes<T>(child);
  }
}

/// Independently extracts application declarations to audit the generator
/// used by the generated SQL and TypeScript output contracts.
Set<String> _readFailureAlertCodes() {
  final codes = <String>{};
  for (final (path, name) in [
    ('lib/core/errors/exceptions.dart', 'AppErrorCode'),
    ('lib/services/agent/trace/agent_tool_fault.dart', 'AgentFaultCode'),
  ]) {
    final registry = _read(path).declarations
        .whereType<ClassDeclaration>()
        .singleWhere((node) => node.namePart.typeName.lexeme == name);
    final fields = registry.body.members.whereType<FieldDeclaration>();
    expect(fields, isNotEmpty, reason: name);
    for (final variable in fields.expand((field) => field.fields.variables)) {
      expect(
        variable.initializer,
        isA<SimpleStringLiteral>(),
        reason:
            '$name.${variable.name.lexeme} must remain a literal registry code',
      );
      codes.add((variable.initializer! as SimpleStringLiteral).value);
    }
  }
  for (final category in [
    'agent',
    'api',
    'auth',
    'backup',
    'chat',
    'model',
    'performance',
    'recovery',
    'storage',
    'sync',
    'tools',
    'ui',
    'other',
  ]) {
    codes.add(unknownDiagnosticErrorCode(category));
  }
  return codes;
}

void main() {
  test('no literal price survives in the paywall widgets', () {
    final offenders = <String>[];
    for (final path in [
      'lib/features/subscription/presentation/widgets/subscription_widgets.dart',
      'lib/features/subscription/presentation/screens/subscription_screen.dart',
      'lib/shared/widgets/upgrade_prompt_sheet.dart',
    ]) {
      final unit = _read(path);
      // Adjacent strings are checked as their combined value; interpolated
      // strings contribute only literal text, never comments or expressions.
      final text = [
        ..._nodes<StringLiteral>(
          unit,
        ).map((literal) => literal.stringValue).nonNulls,
        ..._nodes<InterpolationString>(unit).map((part) => part.value),
      ];
      if (text.any(RegExp(r'[$€£]\s?\d').hasMatch)) offenders.add(path);
    }
    expect(
      offenders,
      isEmpty,
      reason: 'Paywall prices must come from RevenueCat.',
    );
  });

  test('wrapper passes one ignored file without printing its values', () {
    final unit = _read('lib/core/config/hermes_build_settings.dart');
    final settings = unit.declarations
        .whereType<ClassDeclaration>()
        .singleWhere(
          (node) => node.namePart.typeName.lexeme == 'HermesBuildSettings',
        );
    final methods = settings.body.members.whereType<MethodDeclaration>();
    final defines = methods.singleWhere(
      (method) => method.name.lexeme == 'dartDefineArguments',
    );
    expect(
      _nodes<InterpolationString>(defines).map((part) => part.value),
      contains('--dart-define-from-file='),
    );
    final arguments = methods.singleWhere(
      (method) => method.name.lexeme == 'flutterArguments',
    );
    final list = _nodes<ListLiteral>(arguments).single;
    expect(
      list.elements.whereType<StringLiteral>().map(
        (literal) => literal.stringValue,
      ),
      contains('--flavor'),
    );
    expect(
      _nodes<PrefixedIdentifier>(settings).where(
        (node) =>
            node.prefix.name == 'BackendBuildProfile' &&
            node.identifier.name == 'internalStagingFlutterFlavor',
      ),
      isNotEmpty,
    );
  });

  test(
    'failure alert SQL and dispatcher seeds exactly match app registries',
    () {
      final codes = _readFailureAlertCodes();
      expect(generator.readCodes(), codes);
    },
  );
}
