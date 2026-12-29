// SPDX-License-Identifier: MIT
// Known limits: syntax only, without symbol resolution or data flow. Aliases,
// helper-returned values and indirect constructor tear-offs can evade policies;
// same-named unrelated symbols can match. Error text follows known String
// transformations only. Source assertions use file-wide co-occurrence, and paths
// assembled from arbitrary fragments or encoded escapes can evade the prefilter.
// Residue follows the explicit lexical vocabulary below, not semantic history.

import 'dart:io';

import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:analyzer/dart/ast/token.dart';

const patternNames = [
  'legacy_riverpod',
  'concrete_repository_casts',
  'format_exception_subclasses',
  'error_message_checks',
  'supabase_instance',
  'dio_construction',
  'database_encryption_instance',
  'source_text_assertions',
  'comment_and_filename_residue',
];

/// Handwritten Dart only; generated output cannot be repaired at its call site.
bool isHandwrittenDart(String path) =>
    path.endsWith('.dart') &&
    !path.endsWith('.g.dart') &&
    !path.endsWith('.freezed.dart') &&
    !path.contains('/l10n/app_localizations');

/// Normalize listed paths before generated-file filtering or downstream policy.
/// [files] supplies synthetic listings for platform-independent fixtures.
List<File> ratchetFiles({Iterable<File>? files}) => [
  ...(files ??
          [
            for (final root in ['lib', 'test', 'integration_test', 'tool'])
              if (Directory(root).existsSync())
                ...Directory(root)
                    .listSync(recursive: true, followLinks: false)
                    .whereType<File>(),
          ])
      .map((file) => File(file.path.replaceAll('\\', '/')))
      .where((file) => isHandwrittenDart(file.path)),
]..sort((a, b) => a.path.compareTo(b.path));

// Deliberately lexical conventions, applied only to scanner comment tokens and
// filenames, never string literals. Protocol versions and ordinary numbers do
// not qualify. Tracker forms include GitHub references and Beads-style IDs.
final residuePattern = RegExp(
  r'(?:#\d+\b|\b(?:chatapp|unboundchat|bd)-[a-z0-9]+\b|'
  r'(?<![a-z0-9])(?:round|phase|lane)[ _-]*[a-z]*\d+[a-z]*(?=\b|_)|'
  r'(?<![a-z0-9])R\d+[a-z]?(?=\b|_)|(?<![a-z0-9])\d{4}[-_]\d{2}[-_]\d{2}(?=\b|_)|'
  r'\b\d{1,2}\.\s*\d{1,2}\.\s*\d{4}\.)',
  caseSensitive: false,
);

/// Counts occurrences per path (source assertions count files). Parsing is
/// syntactic: no application imports are resolved or executed by this scanner.
Map<String, Map<String, int>> measurePatterns(Map<String, String> sources) {
  sources = {
    for (final entry in sources.entries)
      entry.key.replaceAll('\\', '/'): entry.value,
  };
  final result = {for (final name in patternNames) name: <String, int>{}};
  final concreteRepositories = <String>{};
  for (final entry in sources.entries) {
    if (!entry.key.startsWith('lib/') || !entry.value.contains('Repository')) {
      continue;
    }
    for (final declaration in parseString(
      content: entry.value,
      throwIfDiagnostics: false,
    ).unit.declarations) {
      if (declaration is ClassDeclaration &&
          RegExp(
            r'Repository(?:Impl)?$',
          ).hasMatch(declaration.namePart.typeName.lexeme) &&
          declaration.abstractKeyword == null) {
        concreteRepositories.add(declaration.namePart.typeName.lexeme);
      }
    }
  }
  for (final entry in sources.entries) {
    final path = entry.key;
    if (!path.startsWith('lib/') &&
        !((entry.value.contains('readAsString') ||
                entry.value.contains('readAsLines')) &&
            (entry.value.replaceAll('\\', '/').contains('lib/') ||
                entry.value.contains("'lib'") ||
                entry.value.contains('"lib"'))) &&
        !residuePattern.hasMatch(entry.value) &&
        !residuePattern.hasMatch(path)) {
      continue;
    }
    final parsed = parseString(content: entry.value, throwIfDiagnostics: false);
    void hit(String name) =>
        result[name]!.update(path, (count) => count + 1, ifAbsent: () => 1);
    final visitor = _PatternVisitor(concreteRepositories);
    parsed.unit.accept(visitor);
    if (path.startsWith('lib/')) {
      for (final name in patternNames.take(7)) {
        final count = visitor.counts[name] ?? 0;
        if (count > 0) result[name]![path] = count;
      }
    }
    // Architecture/static-analysis tests enforce source policies by design;
    // this ratchet discourages behavior tests coupled to lib implementation text.
    if ((path.startsWith('test/') || path.startsWith('integration_test/')) &&
        !path.startsWith('test/unit/architecture/') &&
        visitor.readsText &&
        visitor.mentionsLib &&
        visitor.assertsText) {
      hit('source_text_assertions');
    }
    var residue = residuePattern.allMatches(path.split('/').last).length;
    // The scanner attaches all ordinary and documentation comments to tokens.
    for (
      var token = parsed.unit.beginToken;
      !token.isEof;
      token = token.next!
    ) {
      for (
        Token? comment = token.precedingComments;
        comment != null;
        comment = comment.next
      ) {
        residue += residuePattern.allMatches(comment.lexeme).length;
      }
    }
    // Include comments attached to EOF (e.g. a comments-only file).
    for (
      Token? comment = parsed.unit.endToken.precedingComments;
      comment != null;
      comment = comment.next
    ) {
      residue += residuePattern.allMatches(comment.lexeme).length;
    }
    if (residue > 0) result['comment_and_filename_residue']![path] = residue;
  }
  return result;
}

/// Fail on any new path or any per-path increase: deleting one violation must
/// never buy room for a different file (or for another occurrence in a file).
List<String> ratchetViolations(
  Map<String, int> measured,
  Map<String, int> baseline, {
  Set<String>? existingFiles,
}) => [
  for (final entry in measured.entries)
    if (existingFiles != null
        ? !existingFiles.contains(entry.key)
        : entry.value > (baseline[entry.key] ?? 0))
      '${entry.key}: ${entry.value} (baseline ${baseline[entry.key] ?? 0})',
];

class _PatternVisitor extends RecursiveAstVisitor<void> {
  _PatternVisitor(this.concreteRepositories);
  final Set<String> concreteRepositories;
  final counts = <String, int>{};
  bool readsText = false;
  bool mentionsLib = false;
  bool assertsText = false;

  void count(String name) =>
      counts.update(name, (value) => value + 1, ifAbsent: () => 1);

  @override
  void visitImportDirective(ImportDirective node) {
    checkLegacyNamespace(node);
    super.visitImportDirective(node);
  }

  @override
  void visitExportDirective(ExportDirective node) {
    checkLegacyNamespace(node);
    super.visitExportDirective(node);
  }

  void checkLegacyNamespace(NamespaceDirective node) {
    for (final uri in [node.uri, ...node.configurations.map((c) => c.uri)]) {
      if (uri.stringValue?.endsWith('riverpod/legacy.dart') ?? false) {
        count('legacy_riverpod');
      }
    }
  }

  @override
  void visitAsExpression(AsExpression node) {
    if (node.type is NamedType &&
        concreteRepositories.contains((node.type as NamedType).name.lexeme)) {
      count('concrete_repository_casts');
    }
    super.visitAsExpression(node);
  }

  @override
  void visitExtendsClause(ExtendsClause node) {
    if (node.superclass.name.lexeme == 'FormatException') {
      count('format_exception_subclasses');
    }
    super.visitExtendsClause(node);
  }

  String? receiverName(Expression? node) => switch (unwrap(node)) {
    SimpleIdentifier(:final name) => name,
    PrefixedIdentifier(:final identifier) => identifier.name,
    PropertyAccess(:final propertyName) => propertyName.name,
    _ => null,
  };

  void checkInstance(String? target, String property) {
    if (property != 'instance') return;
    if (target == 'Supabase') count('supabase_instance');
    if (target == 'DatabaseEncryptionManager') {
      count('database_encryption_instance');
    }
  }

  @override
  void visitPrefixedIdentifier(PrefixedIdentifier node) {
    checkInstance(node.prefix.name, node.identifier.name);
    super.visitPrefixedIdentifier(node);
  }

  @override
  void visitPropertyAccess(PropertyAccess node) {
    checkInstance(receiverName(node.realTarget), node.propertyName.name);
    super.visitPropertyAccess(node);
  }

  @override
  void visitInstanceCreationExpression(InstanceCreationExpression node) {
    if (node.constructorName.type.name.lexeme == 'Dio') {
      count('dio_construction');
    }
    super.visitInstanceCreationExpression(node);
  }

  // These wrappers preserve the value's provenance; logical negation does not.
  Expression? unwrap(Expression? node) => switch (node) {
    ParenthesizedExpression() => unwrap(node.expression),
    PostfixExpression() when node.operator.lexeme == '!' => unwrap(
      node.operand,
    ),
    AsExpression() => unwrap(node.expression),
    AwaitExpression() => unwrap(node.expression),
    CascadeExpression() => unwrap(node.target),
    _ => node,
  };

  bool errorText(Expression? expression) {
    bool errorName(String name) => RegExp(
      r'^(?:e|err|error|exception|cause|failure|.*Error|.*Exception|.*ErrorMessage)$',
      caseSensitive: false,
    ).hasMatch(name);
    bool errorObject(Expression? node) => switch (unwrap(node)) {
      SimpleIdentifier(:final name) => errorName(name),
      PrefixedIdentifier(:final identifier) => errorName(identifier.name),
      PropertyAccess(:final propertyName) => errorName(propertyName.name),
      _ => false,
    };
    expression = unwrap(expression);
    if (expression is PrefixedIdentifier) {
      return expression.identifier.name == 'message' &&
          errorName(expression.prefix.name);
    }
    if (expression is PropertyAccess) {
      return expression.propertyName.name == 'message' &&
          errorObject(expression.realTarget);
    }
    if (expression is SimpleIdentifier) {
      return expression.name.toLowerCase().endsWith('errormessage');
    }
    if (expression is StringInterpolation) {
      return expression.elements.whereType<InterpolationExpression>().any(
        (element) =>
            errorText(element.expression) || errorObject(element.expression),
      );
    }
    if (expression is MethodInvocation) {
      return expression.methodName.name == 'toString'
          ? errorText(expression.realTarget) ||
                errorObject(expression.realTarget)
          : {
                  'toLowerCase',
                  'toUpperCase',
                  'trim',
                  'trimLeft',
                  'trimRight',
                  'replaceAll',
                  'replaceFirst',
                  'replaceAllMapped',
                  'replaceFirstMapped',
                  'substring',
                  'padLeft',
                  'padRight',
                }.contains(expression.methodName.name) &&
                errorText(expression.realTarget);
    }
    return false;
  }

  @override
  void visitMethodInvocation(MethodInvocation node) {
    final name = node.methodName.name;
    final target = receiverName(node.realTarget);
    if (name == 'Dio' || target == 'Dio') {
      count('dio_construction');
    }
    if ({
          'contains',
          'startsWith',
          'endsWith',
          'matches',
          'hasMatch',
        }.contains(name) &&
        (errorText(node.realTarget) ||
            node.argumentList.arguments.any(errorText))) {
      count('error_message_checks');
    }
    if ({
      'readAsString',
      'readAsStringSync',
      'readAsLines',
      'readAsLinesSync',
    }.contains(name)) {
      readsText = true;
    }
    if ({'expect', 'expectLater', 'assert'}.contains(name)) assertsText = true;
    super.visitMethodInvocation(node);
  }

  @override
  void visitSwitchStatement(SwitchStatement node) {
    if (errorText(node.expression)) count('error_message_checks');
    super.visitSwitchStatement(node);
  }

  @override
  void visitSwitchExpression(SwitchExpression node) {
    if (errorText(node.expression)) count('error_message_checks');
    super.visitSwitchExpression(node);
  }

  @override
  void visitAssertStatement(AssertStatement node) {
    assertsText = true;
    super.visitAssertStatement(node);
  }

  @override
  void visitAssertInitializer(AssertInitializer node) {
    assertsText = true;
    super.visitAssertInitializer(node);
  }

  @override
  void visitBinaryExpression(BinaryExpression node) {
    if (unwrap(node.leftOperand) is! NullLiteral &&
        unwrap(node.rightOperand) is! NullLiteral &&
        {'==', '!='}.contains(node.operator.lexeme) &&
        (errorText(node.leftOperand) || errorText(node.rightOperand))) {
      count('error_message_checks');
    }
    super.visitBinaryExpression(node);
  }

  @override
  void visitInterpolationString(InterpolationString node) {
    if (node.value.replaceAll('\\', '/').contains('lib/')) {
      mentionsLib = true;
    }
    super.visitInterpolationString(node);
  }

  @override
  void visitSimpleStringLiteral(SimpleStringLiteral node) {
    final value = node.value.replaceAll('\\', '/');
    if (value == 'lib' || value.startsWith('lib/') || value.contains('/lib/')) {
      mentionsLib = true;
    }
    super.visitSimpleStringLiteral(node);
  }
}
