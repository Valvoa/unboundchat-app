// SPDX-License-Identifier: MIT
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';

/// Syntax-only inventory, independent of catch clauses. Unknown tear-offs stay
/// counted: a promising method name is not evidence that an error is reported.
List<AstNode> silentErrorBranches(
  CompilationUnit unit, {
  bool ownsLoggedAsyncError = false,
}) {
  final reporters = <String>{};
  final declarations = _Reporters();
  unit.accept(declarations);
  // Local wrappers can delegate to other proved local reporters.
  var changed = true;
  while (changed) {
    changed = false;
    for (final entry in declarations.bodies.entries) {
      if (!reporters.contains(entry.key) && _reports(entry.value, reporters)) {
        reporters.add(entry.key);
        changed = true;
      }
    }
  }
  final visitor = _Branches(reporters, ownsLoggedAsyncError);
  unit.accept(visitor);
  return visitor.silent;
}

class _Reporters extends RecursiveAstVisitor<void> {
  final bodies = <String, AstNode>{};
  final ambiguous = <String>{};

  void record(String name, AstNode body) {
    if (ambiguous.contains(name)) return;
    if (bodies.containsKey(name)) {
      ambiguous.add(name);
      bodies.remove(name);
    } else {
      bodies[name] = body;
    }
  }

  @override
  void visitFunctionDeclaration(FunctionDeclaration node) {
    record(node.name.lexeme, node.functionExpression.body);
    super.visitFunctionDeclaration(node);
  }

  @override
  void visitMethodDeclaration(MethodDeclaration node) {
    record(node.name.lexeme, node.body);
    super.visitMethodDeclaration(node);
  }
}

class _Branches extends RecursiveAstVisitor<void> {
  _Branches(this.reporters, this.ownsLoggedAsyncError);
  final bool ownsLoggedAsyncError;
  final Set<String> reporters;
  final silent = <AstNode>[];

  void check(AstNode site, Expression handler) {
    while (handler is ParenthesizedExpression) {
      handler = handler.expression;
    }
    if (handler is NullLiteral) return;
    if (ownsLoggedAsyncError && handler is FunctionExpression) {
      final body = handler.body;
      if (body is ExpressionFunctionBody) {
        final expression = body.expression;
        final constructor = expression is InstanceCreationExpression
            ? expression.constructorName.type.toSource()
            : expression is MethodInvocation && expression.realTarget == null
            ? expression.methodName.name
            : null;
        if (constructor == '_LoggedAsyncError') return;
      }
    }
    final body = handler is FunctionExpression ? handler.body : handler;
    if (!_reports(body, reporters, tearOff: handler is! FunctionExpression)) {
      silent.add(site);
    }
  }

  @override
  void visitNamedExpression(NamedExpression node) {
    final name = node.name.label.name;
    final call = node.parent?.parent;
    final method = call is MethodInvocation ? call.methodName.name : null;
    final constructor = call is InstanceCreationExpression
        ? call.constructorName.type.toSource().split('<').first
        : method;
    final asyncBuilder =
        constructor?.split('.').last.startsWith('AsyncValue') ?? false;
    if ((name == 'error' &&
            const {
              'when',
              'maybeWhen',
              'whenOrNull',
              'map',
              'maybeMap',
              'mapOrNull',
            }.contains(method)) ||
        (name == 'error' && asyncBuilder) ||
        name == 'errorBuilder' ||
        (name == 'onError' && const {'listen', 'then'}.contains(method))) {
      check(node, node.expression);
    }
    super.visitNamedExpression(node);
  }

  @override
  void visitMethodInvocation(MethodInvocation node) {
    if (const {
      'handleError',
      'catchError',
      'onError',
    }.contains(node.methodName.name)) {
      final args = node.argumentList.arguments;
      if (args.isNotEmpty && args.first is! NamedExpression) {
        check(node.methodName, args.first);
      }
    }
    super.visitMethodInvocation(node);
  }

  @override
  void visitIfStatement(IfStatement node) {
    _snapshotBranch(node.expression, node.thenStatement, node.elseStatement);
    super.visitIfStatement(node);
  }

  @override
  void visitIfElement(IfElement node) {
    _snapshotBranch(node.expression, node.thenElement, node.elseElement);
    super.visitIfElement(node);
  }

  @override
  void visitConditionalExpression(ConditionalExpression node) {
    _snapshotBranch(node.condition, node.thenExpression, node.elseExpression);
    super.visitConditionalExpression(node);
  }

  void _snapshotBranch(Expression condition, AstNode yes, AstNode? no) {
    final polarity = _hasErrorPolarity(
      condition,
      _builderSnapshotNames(condition),
    );
    final branch = polarity == true ? yes : (polarity == false ? no : null);
    if (branch != null && !_reports(branch, reporters)) silent.add(condition);
  }
}

// A positive hasError in a compound condition still owns an error path. Avoid
// treating unrelated hasError state flags as FutureBuilder snapshots.
bool? _hasErrorPolarity(Expression expression, Set<String> names) {
  if (expression is ParenthesizedExpression) {
    return _hasErrorPolarity(expression.expression, names);
  }
  if (expression is PrefixExpression && expression.operator.lexeme == '!') {
    final inner = _hasErrorPolarity(expression.operand, names);
    return inner == null ? null : !inner;
  }
  if (expression is BinaryExpression &&
      const {'&&', '||'}.contains(expression.operator.lexeme)) {
    return _hasErrorPolarity(expression.leftOperand, names) ??
        _hasErrorPolarity(expression.rightOperand, names);
  }
  if (expression is BinaryExpression &&
      const {'==', '!='}.contains(expression.operator.lexeme) &&
      expression.rightOperand is BooleanLiteral) {
    final inner = _hasErrorPolarity(expression.leftOperand, names);
    final right = (expression.rightOperand as BooleanLiteral).value;
    return inner == null
        ? null
        : (expression.operator.lexeme == '=='
              ? inner == right
              : inner != right);
  }
  final source = expression.toSource();
  if (names.any((name) => source == '$name.hasError')) return true;
  if (RegExp(r'^\w*[sS]napshot\.hasError$').hasMatch(source)) return true;
  return null;
}

// Track only paths that have not reported yet. This keeps early returns honest
// without repeatedly walking nested branches during helper discovery.
typedef _Flow = ({bool continues, bool silentExit});
const _unreported = (continues: true, silentExit: false);
const _reported = (continues: false, silentExit: false);

bool _reports(AstNode node, Set<String> reporters, {bool tearOff = false}) {
  if (tearOff) return _reportingName(node.toSource(), reporters);
  final flow = _flow(node, reporters);
  return !flow.continues && !flow.silentExit;
}

_Flow _flow(AstNode node, Set<String> reporters) {
  if (node is BlockFunctionBody) return _flow(node.block, reporters);
  if (node is ExpressionFunctionBody) return _flow(node.expression, reporters);
  if (node is Block) return _sequence(node.statements, reporters);
  if (node is ReturnStatement) {
    final expression = node.expression;
    return (
      continues: false,
      silentExit: expression == null || !_reports(expression, reporters),
    );
  }
  if (node is IfStatement) {
    return _either(
      _flow(node.thenStatement, reporters),
      node.elseStatement == null
          ? _unreported
          : _flow(node.elseStatement!, reporters),
    );
  }
  if (node is ConditionalExpression) {
    return _either(
      _flow(node.thenExpression, reporters),
      _flow(node.elseExpression, reporters),
    );
  }
  if (node is IfElement) {
    return _either(
      _flow(node.thenElement, reporters),
      node.elseElement == null
          ? _unreported
          : _flow(node.elseElement!, reporters),
    );
  }
  if (node is TryStatement) {
    final finallyBlock = node.finallyBlock;
    if (finallyBlock != null && _reports(finallyBlock, reporters)) {
      return _reported;
    }
    var flow = _flow(node.body, reporters);
    for (final clause in node.catchClauses) {
      flow = _either(flow, _flow(clause.body, reporters));
    }
    return flow;
  }
  if (node is SwitchStatement) {
    // Resolution is not available, so require a default for completeness.
    var flow = node.members.any((member) => member is SwitchDefault)
        ? _reported
        : _unreported;
    for (final member in node.members) {
      flow = _either(flow, _sequence(member.statements, reporters));
    }
    return flow;
  }
  if (node is SwitchExpression) {
    var flow = _reported;
    for (final arm in node.cases) {
      flow = _either(flow, _flow(arm.expression, reporters));
    }
    return flow;
  }
  if (node is ForStatement) {
    return (
      continues: true,
      silentExit: _flow(node.body, reporters).silentExit,
    );
  }
  if (node is WhileStatement) {
    return (
      continues: true,
      silentExit: _flow(node.body, reporters).silentExit,
    );
  }
  if (node is DoStatement) return _flow(node.body, reporters);
  final signals = _Signals(reporters);
  node.accept(signals);
  return signals.reported ? _reported : _unreported;
}

_Flow _either(_Flow left, _Flow right) => (
  continues: left.continues || right.continues,
  silentExit: left.silentExit || right.silentExit,
);

_Flow _sequence(Iterable<Statement> statements, Set<String> reporters) {
  var flow = _unreported;
  for (final statement in statements) {
    if (!flow.continues) break;
    final next = _flow(statement, reporters);
    flow = (
      continues: next.continues,
      silentExit: flow.silentExit || next.silentExit,
    );
  }
  return flow;
}

bool _reportingName(String source, Set<String> reporters) {
  return source == 'reportActionFailure' ||
      source == 'Sentry.captureException' ||
      source == 'FlutterError.reportError' ||
      source == 'Error.throwWithStackTrace' ||
      RegExp(r'^(?:\w+\.)*addError$').hasMatch(source) ||
      reporters.contains(
        source.startsWith('this.') ? source.substring(5) : source,
      );
}

class _Signals extends RecursiveAstVisitor<void> {
  _Signals(this.reporters);
  final Set<String> reporters;
  bool reported = false;

  @override
  void visitFunctionExpression(FunctionExpression node) {
    // A retry button or an uncalled nested closure does not report this error.
  }

  @override
  void visitIfStatement(IfStatement node) =>
      reported |= _reports(node, reporters);

  @override
  void visitConditionalExpression(ConditionalExpression node) =>
      reported |= _reports(node, reporters);

  @override
  void visitIfElement(IfElement node) => reported |= _reports(node, reporters);

  @override
  void visitBinaryExpression(BinaryExpression node) {
    if (const {'&&', '||', '??'}.contains(node.operator.lexeme)) {
      node.leftOperand.accept(this);
    } else {
      super.visitBinaryExpression(node);
    }
  }

  @override
  void visitTryStatement(TryStatement node) =>
      reported |= _reports(node, reporters);

  @override
  void visitSwitchStatement(SwitchStatement node) =>
      reported |= _reports(node, reporters);

  @override
  void visitSwitchExpression(SwitchExpression node) =>
      reported |= _reports(node, reporters);

  @override
  void visitMethodInvocation(MethodInvocation node) {
    final target = node.realTarget?.toSource();
    final method = node.methodName.name;
    final name = target == null ? method : '$target.$method';
    if (!node.isNullAware &&
        ((method == 'event' &&
                (target == 'AppLogger.instance' ||
                    RegExp(
                      r'(?:^|\.)(?:logger|_logger|log)$',
                    ).hasMatch(target ?? ''))) ||
            _reportingName(name, reporters))) {
      reported = true;
    }
    super.visitMethodInvocation(node);
  }

  @override
  void visitFunctionDeclaration(FunctionDeclaration node) {}

  @override
  void visitForStatement(ForStatement node) {}

  @override
  void visitWhileStatement(WhileStatement node) {}

  @override
  void visitForElement(ForElement node) {}

  @override
  void visitThrowExpression(ThrowExpression node) => reported = true;

  @override
  void visitRethrowExpression(RethrowExpression node) => reported = true;
}

Set<String> _builderSnapshotNames(AstNode node) {
  for (AstNode? parent = node.parent; parent != null; parent = parent.parent) {
    if (parent is! FunctionExpression) continue;
    final named = parent.parent;
    if (named is! NamedExpression || named.name.label.name != 'builder') {
      continue;
    }
    final call = named.parent?.parent;
    final type = call is InstanceCreationExpression
        ? call.constructorName.type.toSource().split('<').first
        : call is MethodInvocation
        ? call.methodName.name
        : '';
    if (!const {
      'FutureBuilder',
      'StreamBuilder',
    }.contains(type.split('.').last)) {
      continue;
    }
    final name = parent.parameters?.parameters.lastOrNull?.name?.lexeme;
    return {?name};
  }
  return const {};
}
