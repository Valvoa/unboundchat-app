// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/source/line_info.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:platform_api/diagnostic_projection.dart';
import 'package:unboundchat/services/agent/trace/agent_tool_fault.dart';

const _projection = 'packages/platform_api/lib/diagnostic_projection.dart';
const _kernel = 'lib/services/agent/agent_capability_kernel.dart';
const _sshCapabilities =
    'lib/services/agent/capabilities/ssh_capabilities.dart';
const _faultClassifier = 'lib/services/agent/trace/agent_fault_classifier.dart';
const _faultTypes = 'lib/services/agent/trace/agent_tool_fault.dart';
const _bounded = 'lib/core/async/bounded.dart';
const _forwarders = {'bounded', 'boundedOr', 'runDetachedAction'};
const _scheduleEngine =
    'lib/services/agent/runtime/schedule/schedule_engine.dart';

enum _Family { cron, script, ssh }

typedef _Emission = ({
  Expression event,
  Expression? fields,
  MethodInvocation? forwarding,
});

Iterable<T> _nodes<T extends AstNode>(AstNode root) sync* {
  if (root is T) yield root;
  for (final child in root.childEntities.whereType<AstNode>()) {
    yield* _nodes<T>(child);
  }
}

Expression _unwrap(Expression expression) {
  while (expression is ParenthesizedExpression) {
    expression = expression.expression;
  }
  return expression;
}

Expression? _named(Iterable<Expression> arguments, String name) => arguments
    .whereType<NamedExpression>()
    .where((argument) => argument.name.label.name == name)
    .firstOrNull
    ?.expression;

String? _method(AstNode node) =>
    node.thisOrAncestorOfType<MethodDeclaration>()?.name.lexeme;

Iterable<File> _dartFiles(Directory directory) => directory
    .listSync(recursive: true, followLinks: false)
    .whereType<File>()
    .where(
      (file) =>
          file.path.endsWith('.dart') &&
          !file.path.endsWith('.g.dart') &&
          !file.path.endsWith('.freezed.dart'),
    );

class _Sources {
  final units = <String, CompilationUnit>{};
  final _locations = <AstNode, (String, LineInfo)>{};
  final _members = <(String, String), List<Declaration>>{};

  void readProduction() {
    final files = [
      ..._dartFiles(Directory('lib')),
      for (final package in Directory(
        'packages',
      ).listSync().whereType<Directory>())
        if (Directory('${package.path}/lib').existsSync())
          ..._dartFiles(Directory('${package.path}/lib')),
    ]..sort((left, right) => left.path.compareTo(right.path));
    for (final file in files) {
      final parsed = parseString(
        content: file.readAsStringSync(),
        path: file.path,
        throwIfDiagnostics: false,
      );
      units[file.path] = parsed.unit;
      _locations[parsed.unit] = (file.path, parsed.lineInfo);
      for (final declaration in parsed.unit.declarations) {
        switch (declaration) {
          case TopLevelVariableDeclaration(:final variables):
            for (final variable in variables.variables) {
              (_members[(file.path, variable.name.lexeme)] ??= []).add(
                variable,
              );
            }
          case ClassDeclaration(:final namePart):
            (_members[(file.path, namePart.typeName.lexeme)] ??= []).add(
              declaration,
            );
          case FunctionDeclaration(:final name):
            (_members[(file.path, name.lexeme)] ??= []).add(declaration);
        }
      }
    }
  }

  String path(AstNode node) => _locations[node.root]!.$1;

  String location(AstNode node) {
    final (file, lines) = _locations[node.root]!;
    return '$file:${lines.getLocation(node.offset).lineNumber}';
  }

  Never unresolved(AstNode node, String role) =>
      fail('${location(node)}: unresolved $role');

  static final _root = Directory.current.uri;

  String? _library(String file, String? uri) {
    if (uri == null || uri.startsWith('dart:')) return null;
    if (uri.startsWith('package:')) {
      final parts = uri.substring('package:'.length).split('/');
      if (parts.length < 2) return null;
      final package = parts.first;
      final relative = parts.skip(1).join('/');
      return package == 'unboundchat'
          ? 'lib/$relative'
          : 'packages/$package/lib/$relative';
    }
    final resolved = _root.resolve(file).resolve(uri).toFilePath();
    return resolved.startsWith(_root.toFilePath())
        ? resolved.substring(_root.toFilePath().length)
        : null;
  }

  bool _visible(Iterable<Combinator> combinators, String name) =>
      combinators.every(
        (combinator) => switch (combinator) {
          ShowCombinator(:final shownNames) => shownNames.any(
            (item) => item.name == name,
          ),
          HideCombinator(:final hiddenNames) => hiddenNames.every(
            (item) => item.name != name,
          ),
        },
      );

  Iterable<Declaration> _exported(
    String? file,
    String name,
    Set<String> visited,
  ) sync* {
    if (file == null || !visited.add(file)) return;
    yield* _members[(file, name)] ?? const [];
    for (final export
        in units[file]?.directives.whereType<ExportDirective>() ??
            const <ExportDirective>[]) {
      if (_visible(export.combinators, name)) {
        yield* _exported(_library(file, export.uri.stringValue), name, visited);
      }
    }
  }

  Declaration? _declaration(AstNode node, String name, {String? prefix}) {
    final file = path(node);
    final local = _members[(file, name)];
    if (prefix == null && local != null) return local.singleOrNull;
    if (name.startsWith('_')) return null;
    final found = <Declaration>{
      for (final import in units[file]!.directives.whereType<ImportDirective>())
        if (import.prefix?.name == prefix && _visible(import.combinators, name))
          ..._exported(_library(file, import.uri.stringValue), name, {}),
    };
    return found.singleOrNull;
  }

  VariableDeclaration? _local(AstNode node, String name) {
    for (AstNode? scope = node.parent; scope != null; scope = scope.parent) {
      final variables = switch (scope) {
        Block(:final statements) =>
          statements.whereType<VariableDeclarationStatement>().expand(
            (statement) => statement.variables.variables,
          ),
        ClassDeclaration(:final body) =>
          body.members.whereType<FieldDeclaration>().expand(
            (field) => field.fields.variables,
          ),
        _ => const <VariableDeclaration>[],
      };
      final match = variables
          .where(
            (variable) =>
                variable.name.lexeme == name &&
                (scope is ClassDeclaration || variable.end <= node.offset),
          )
          .lastOrNull;
      if (match != null) return match;
    }
    return null;
  }

  Expression? _initializer(VariableDeclaration? variable) {
    final list = variable?.parent;
    return list is VariableDeclarationList && (list.isFinal || list.isConst)
        ? variable?.initializer
        : null;
  }

  Expression? binding(Expression expression) {
    final name = expression.toSource();
    if (expression is SimpleIdentifier) {
      final local = _local(expression, name);
      if (local != null) return _initializer(local);
      final declaration = _declaration(expression, name);
      return declaration is VariableDeclaration
          ? _initializer(declaration)
          : null;
    }
    if (expression is! PrefixedIdentifier && expression is! PropertyAccess) {
      return null;
    }
    final parts = name.split('.');
    if (parts.length == 2) {
      final imported = _declaration(
        expression,
        parts.last,
        prefix: parts.first,
      );
      if (imported is VariableDeclaration) return _initializer(imported);
    }
    if (parts.length < 2 || parts.length > 3) return null;
    final owner = _declaration(
      expression,
      parts[parts.length - 2],
      prefix: parts.length == 3 ? parts.first : null,
    );
    if (owner is! ClassDeclaration) return null;
    return _initializer(
      owner.body.members
          .whereType<FieldDeclaration>()
          .where((field) => field.isStatic)
          .expand((field) => field.fields.variables)
          .where((variable) => variable.name.lexeme == parts.last)
          .singleOrNull,
    );
  }

  Expression? topValue(String file, String name) => _initializer(
    _members[(file, name)]?.singleOrNull as VariableDeclaration?,
  );

  Expression registryValue(String name) =>
      topValue(_projection, name) ??
      unresolved(units[_projection]!, '$name registry');

  Set<String> registry(String name) {
    final value = registryValue(name);
    if (value is! SetOrMapLiteral) {
      unresolved(units[_projection]!, '$name registry');
    }
    return {
      for (final entry in value.elements)
        if (entry is Expression)
          ...closed(entry, '$name entry')
        else
          unresolved(entry, '$name entry'),
    };
  }

  Set<String> closed(Expression expression, String role) {
    final result = strings(expression);
    if (result.contains(null) || result.isEmpty) unresolved(expression, role);
    return result.nonNulls.toSet();
  }

  FunctionBody? _calledBody(MethodInvocation call) {
    final target = call.target;
    final prefix = target is SimpleIdentifier ? target.name : null;
    if (target != null && prefix == null) return null;
    final name = call.methodName.name;
    if (target == null) {
      final owner = call.thisOrAncestorOfType<ClassDeclaration>();
      final method = owner?.body.members
          .whereType<MethodDeclaration>()
          .where((method) => method.name.lexeme == name)
          .singleOrNull;
      if (method != null) return method.body;
    }
    final declaration = _declaration(call, name, prefix: prefix);
    return declaration is FunctionDeclaration
        ? declaration.functionExpression.body
        : null;
  }

  Set<String?> strings(
    Expression expression, [
    Set<Expression> active = const {},
  ]) {
    expression = _unwrap(expression);
    if (active.contains(expression)) return {null};
    final branch = {...active, expression};
    Set<String?> read(Expression value) => strings(value, branch);
    switch (expression) {
      case StringLiteral(:final stringValue):
        return {stringValue};
      case ConditionalExpression(:final thenExpression, :final elseExpression):
        return {...read(thenExpression), ...read(elseExpression)};
      case SwitchExpression(:final cases):
        return {for (final arm in cases) ...read(arm.expression)};
      case BinaryExpression(
            :final leftOperand,
            :final rightOperand,
            :final operator,
          )
          when operator.lexeme == '??':
        if (_unwrap(leftOperand) is NullLiteral) return read(rightOperand);
        final left = read(leftOperand);
        return {...left, if (left.contains(null)) ...read(rightOperand)};
      case MethodInvocation(
            :final target,
            :final methodName,
            :final argumentList,
          )
          when target.toString() == 'LogValue' &&
              {'token', 'errorCode'}.contains(methodName.name) &&
              argumentList.arguments.length == 1:
        return read(argumentList.arguments.single);
      case InstanceCreationExpression(
            :final constructorName,
            :final argumentList,
          )
          when constructorName.type.name.lexeme == 'LogEvent':
        return _eventId(argumentList.arguments, read);
      case MethodInvocation(:final methodName, :final argumentList)
          when methodName.name == 'LogEvent':
        return _eventId(argumentList.arguments, read);
      case PrefixedIdentifier(:final prefix, :final identifier)
          when identifier.name == 'id':
        return read(prefix);
      case PropertyAccess(:final target?, :final propertyName)
          when propertyName.name == 'id':
        return read(target);
      case PropertyAccess(propertyName: SimpleIdentifier(name: 'name')):
        final definition = _sshActionName(expression);
        if (definition != null) return read(definition);
        final value = binding(expression);
        return value == null ? {null} : read(value);
      case MethodInvocation():
        final body = _calledBody(expression);
        if (body is ExpressionFunctionBody) return read(body.expression);
        if (body is BlockFunctionBody) {
          final returns = _nodes<ReturnStatement>(
            body,
          ).where((node) => node.thisOrAncestorOfType<FunctionBody>() == body);
          return {
            for (final statement in returns)
              if (statement.expression case final result?)
                ...read(result)
              else
                null,
          };
        }
        return {null};
      default:
        final value = binding(expression);
        return value == null ? {null} : read(value);
    }
  }

  Expression? _sshActionName(PropertyAccess expression) {
    final accessor = expression.target;
    if (accessor == null || !accessor.toSource().endsWith('.definition')) {
      return null;
    }
    final receiver = switch (accessor) {
      PrefixedIdentifier(:final prefix) => prefix,
      PropertyAccess(:final target) => target,
      _ => null,
    };
    if (receiver == null) return null;
    final constructor = _unwrap(binding(receiver) ?? receiver);
    final arguments = switch (constructor) {
      InstanceCreationExpression(:final constructorName, :final argumentList)
          when constructorName.type.name.lexeme == 'AgentSshCapability' =>
        argumentList.arguments,
      MethodInvocation(:final methodName, :final argumentList)
          when methodName.name == 'AgentSshCapability' =>
        argumentList.arguments,
      _ => null,
    };
    final action = arguments?.firstOrNull;
    if (action == null) return null;
    final name = _sshNameExpression(this);
    final selector = _unwrap(binding(name) ?? name);
    if (selector is! SwitchExpression ||
        selector.expression.toSource() != 'action') {
      unresolved(selector, 'SSH definition action selector');
    }
    return selector.cases
            .where((arm) => arm.guardedPattern.toSource() == action.toSource())
            .singleOrNull
            ?.expression ??
        unresolved(action, 'SSH definition action');
  }

  Set<String?> _eventId(
    List<Expression> args,
    Set<String?> Function(Expression) read,
  ) {
    if (args.length < 3) return {null};
    final subsystem = args[0].toSource().split('.').last;
    final outcome = args[2]
        .toSource()
        .split('.')
        .last
        .replaceAllMapped(
          RegExp('[A-Z]'),
          (match) => '_${match[0]!.toLowerCase()}',
        );
    return {
      for (final operation in read(args[1]))
        operation == null ? null : '$subsystem.$operation.$outcome',
    };
  }

  Set<Expression?> field(
    Expression expression,
    String key, {
    bool discovery = false,
    Set<Expression> active = const {},
  }) {
    final value = _unwrap(expression);
    if (active.contains(value)) unresolved(value, '$key map alias');
    final branch = {...active, value};
    Set<Expression?> read(Expression map) =>
        field(map, key, discovery: discovery, active: branch);
    Set<Expression?> opaque(AstNode node, String role) =>
        discovery ? {null} : unresolved(node, '$key $role');
    switch (value) {
      case SetOrMapLiteral(:final elements):
        Set<Expression?> entry(CollectionElement element) {
          switch (element) {
            case MapLiteralEntry(key: final mapKey, :final value):
              final names = strings(mapKey);
              // Indexed argument keys have a fixed prefix.
              if (mapKey case StringInterpolation(:final elements)
                  when elements.firstOrNull is InterpolationString &&
                      !key.startsWith(
                        (elements.first as InterpolationString).value,
                      )) {
                return {null};
              }
              if (names.contains(null)) return opaque(mapKey, 'map key');
              return {
                if (names.contains(key)) value,
                if (names.any((name) => name != key)) null,
              };
            case SpreadElement(:final expression):
              return read(expression);
            case IfElement(:final thenElement, :final elseElement):
              return {
                ...entry(thenElement),
                if (elseElement == null) null else ...entry(elseElement),
              };
            case ForElement(:final body):
              return {null, ...entry(body)};
            default:
              return opaque(element, 'collection entry');
          }
        }

        var values = <Expression?>{null};
        for (final element in elements) {
          final next = entry(element);
          values = {...next.nonNulls, if (next.contains(null)) ...values};
        }
        return values;
      case ConditionalExpression(:final thenExpression, :final elseExpression):
        return {...read(thenExpression), ...read(elseExpression)};
      case SwitchExpression(:final cases):
        return {for (final arm in cases) ...read(arm.expression)};
      case BinaryExpression(
            :final leftOperand,
            :final rightOperand,
            :final operator,
          )
          when operator.lexeme == '??':
        return {...read(leftOperand), ...read(rightOperand)};
      case SimpleIdentifier(name: 'fields')
          when path(value) == _bounded &&
              _forwarders.contains(
                value.thisOrAncestorOfType<FunctionDeclaration>()?.name.lexeme,
              ):
        // These inputs are checked at their forwarding call sites.
        return {null};
      case NullLiteral():
        return {null};
      case MethodInvocation():
        final body = _calledBody(value);
        if (body is ExpressionFunctionBody) return read(body.expression);
        if (body is BlockFunctionBody) {
          final tail = body.block.statements.lastOrNull;
          if (tail is ReturnStatement && tail.expression != null) {
            return read(tail.expression!);
          }
        }
        return opaque(value, 'map helper');
      case PrefixedIdentifier()
          when path(value) == 'lib/services/logging/log_fields.dart' &&
              value.toSource() == 'error.fields':
        // Legacy exception fields are carried separately from producer fields.
        return {null};
      default:
        final alias = binding(value);
        if (alias != null) return read(alias);
        return opaque(value, 'map or spread');
    }
  }
}

_Emission? _emission(AstNode node) {
  if (node is MethodInvocation) {
    final args = node.argumentList.arguments;
    switch (node.methodName.name) {
      case 'event':
      case 'addBreadcrumb':
        if (args.isEmpty || args.first is NamedExpression) return null;
        return (
          event: args.first,
          fields: _named(args, 'fields') ?? _named(args, 'data'),
          forwarding: null,
        );
    }
  }
  if (node is InstanceCreationExpression &&
      {
        'DiagnosticBreadcrumb',
        'Breadcrumb',
      }.contains(node.constructorName.type.name.lexeme)) {
    final args = node.argumentList.arguments;
    final event = _named(args, 'message');
    if (event != null) {
      return (event: event, fields: _named(args, 'data'), forwarding: null);
    }
  }
  return null;
}

Iterable<_Emission> _emissions(AstNode node) sync* {
  final direct = _emission(node);
  if (direct != null) yield direct;
  if (node is! MethodInvocation ||
      !_forwarders.contains(node.methodName.name)) {
    return;
  }
  final args = node.argumentList.arguments;
  for (final role in ['onTimeout', 'onFailure', 'onDegraded', 'event']) {
    final event = _named(args, role);
    if (event != null) {
      yield (event: event, fields: _named(args, 'fields'), forwarding: node);
    }
  }
}

Set<String> _schedulePhases(_Sources sources, Expression expression) {
  final value = _unwrap(expression);
  if (value is MethodInvocation &&
      value.target.toString() == 'LogValue' &&
      value.methodName.name == 'token' &&
      value.argumentList.arguments.length == 1 &&
      _unwrap(value.argumentList.arguments.single).toSource() == 'phase' &&
      _method(value) == '_logRefusal' &&
      sources.binding(_unwrap(value.argumentList.arguments.single)) == null) {
    final owner = value.thisOrAncestorOfType<ClassDeclaration>()!;
    Set<String> inputs(String name) {
      final calls = _nodes<MethodInvocation>(owner)
          .where((call) => call.target == null && call.methodName.name == name)
          .toList();
      if (calls.isEmpty) sources.unresolved(value, '$name callers');
      return {
        for (final call in calls)
          if (_named(call.argumentList.arguments, 'phase') case final input?)
            if (name == '_logRefusal' &&
                _method(call) == '_skipOverlap' &&
                _unwrap(input).toSource() == 'phase' &&
                sources.binding(_unwrap(input)) == null)
              ...inputs('_skipOverlap')
            else
              ...sources.closed(input, '$name phase argument')
          else
            sources.unresolved(call, '$name phase argument'),
      };
    }

    return inputs('_logRefusal');
  }
  return sources.closed(value, 'schedule phase');
}

String _text(AstNode? node) => node?.toSource() ?? '';

MethodDeclaration _findMethod(_Sources sources, String file, String name) {
  final unit = sources.units[file]!;
  final method = _nodes<MethodDeclaration>(
    unit,
  ).where((method) => method.name.lexeme == name).singleOrNull;
  return method ?? sources.unresolved(unit, '$name method');
}

void _require(_Sources sources, AstNode node, bool condition, String role) {
  if (!condition) sources.unresolved(node, role);
}

Expression _sshNameExpression(_Sources sources) {
  final getter = _findMethod(sources, _sshCapabilities, 'definition');
  final definition = _nodes<ReturnStatement>(
    getter.body,
  ).singleOrNull?.expression;
  final args = switch (definition) {
    InstanceCreationExpression(:final argumentList)
        when definition.constructorName.type.name.lexeme ==
            'AgentCapabilityDefinition' =>
      argumentList.arguments,
    MethodInvocation(:final argumentList, :final methodName)
        when methodName.name == 'AgentCapabilityDefinition' =>
      argumentList.arguments,
    _ => sources.unresolved(getter, 'SSH capability definition'),
  };
  return _named(args, 'name') ??
      sources.unresolved(getter, 'SSH capability definition name');
}

Set<String> _sshDefinitionNames(_Sources sources) => sources.closed(
  _sshNameExpression(sources),
  'SSH capability definition names',
);

Expression? _tokenInput(Expression? value) {
  if (value == null) return null;
  final expression = _unwrap(value);
  if (expression is MethodInvocation &&
      expression.target.toString() == 'LogValue' &&
      expression.methodName.name == 'token') {
    final input = expression.argumentList.arguments.singleOrNull;
    return input == null ? null : _unwrap(input);
  }
  return null;
}

Set<String> _kernelNames(_Sources sources, AstNode site, Expression? name) {
  final kernel = sources.units[_kernel]!;
  final register = _nodes<ForElement>(kernel)
      .where(
        (loop) =>
            _text(loop.forLoopParts) ==
                'final action in SshCapabilityAction.values' &&
            loop.body.toSource().startsWith('AgentSshCapability(action,'),
      )
      .singleOrNull;
  _require(sources, kernel, register != null, 'kernel SSH registration');
  final index = _nodes<ConstructorFieldInitializer>(kernel)
      .where((initializer) => initializer.fieldName.name == '_executors')
      .singleOrNull;
  _require(
    sources,
    kernel,
    _text(index?.expression) ==
            '{for (final executor in executors) executor.definition.name : executor}' ||
        _text(index?.expression) ==
            '{for (final executor in executors) executor.definition.name: executor}',
    'kernel name index',
  );
  final nameInput = _tokenInput(name);
  _require(
    sources,
    site,
    _text(nameInput) ==
        '_executors[call.name]?.definition.name ?? AgentToolLabel.unknown.value',
    'kernel diagnostic name',
  );
  final names = _sshDefinitionNames(
    sources,
  ).intersection(sources.registry('_sshActions'));
  if (names.isEmpty) sources.unresolved(site, 'recognized kernel SSH name');
  return names;
}

void _checkKernelStage(_Sources sources, AstNode site, Expression value) {
  _require(
    sources,
    value,
    _text(_tokenInput(value)) == "result.faultStage ?? 'result'",
    'kernel phase source',
  );
  final execute = site.thisOrAncestorOfType<MethodDeclaration>()!;
  final body = execute.body;
  final classification = _nodes<VariableDeclaration>(
    body,
  ).where((variable) => variable.name.lexeme == 'terminalFault').singleOrNull;
  _require(
    sources,
    execute,
    _text(classification?.initializer) ==
            'AgentFaultClassifier.capability(result, call.name)' &&
        classification!.offset < site.offset,
    'kernel terminal classification',
  );
  final assignments = _nodes<AssignmentExpression>(body)
      .where((assignment) => assignment.leftHandSide.toSource() == 'result')
      .toList();
  final rewrite = assignments.lastOrNull;
  _require(
    sources,
    execute,
    rewrite != null &&
        rewrite.offset > classification!.offset &&
        rewrite.offset < site.offset &&
        _text(rewrite.rightHandSide) ==
            '_withFault(result, terminalFault, attempt: result.attempt)' &&
        _text(rewrite.thisOrAncestorOfType<IfStatement>()?.expression) ==
            'terminalFault != null' &&
        _text(site.thisOrAncestorOfType<IfStatement>()?.expression) ==
            'result.faultCode != null',
    'kernel classified result forwarding',
  );
  final withFault = _findMethod(sources, _kernel, '_withFault');
  final rewriteFields = _nodes<NamedExpression>(withFault.body);
  for (final (field, expected) in [
    ('faultStage', 'fault.stage.name'),
    ('faultCode', 'fault.code'),
  ]) {
    final expression = rewriteFields
        .where((entry) => entry.name.label.name == field)
        .singleOrNull
        ?.expression;
    _require(
      sources,
      withFault,
      _text(expression) == expected,
      'kernel $field rewrite',
    );
  }
  final classifier = _findMethod(
    sources,
    _faultClassifier,
    '_classifyCapability',
  );
  final classifierBody = classifier.body;
  final closedStage = _nodes<MethodInvocation>(
    classifierBody,
  ).where((call) => call.methodName.name == 'byName').singleOrNull;
  _require(
    sources,
    classifier,
    _text(closedStage) ==
            "AgentFaultStage.values.byName(value.faultStage ?? 'execute')" &&
        classifierBody is ExpressionFunctionBody &&
        classifierBody.expression is ConditionalExpression &&
        (classifierBody.expression as ConditionalExpression).condition
                .toSource() ==
            'value.faultCode == null',
    'classifier enum normalization',
  );
  final type = _nodes<FieldDeclaration>(sources.units[_faultClassifier]!)
      .where(
        (field) => field.fields.variables.any(
          (variable) => variable.name.lexeme == 'stage',
        ),
      )
      .singleOrNull;
  _require(
    sources,
    classifier,
    _text(type?.fields.type) == 'AgentFaultStage',
    'classified fault stage type',
  );
}

void _checkBoundedForwarding(_Sources sources) {
  final unit = sources.units[_bounded]!;
  for (final name in _forwarders) {
    final function = unit.declarations
        .whereType<FunctionDeclaration>()
        .where((function) => function.name.lexeme == name)
        .singleOrNull;
    if (function == null) sources.unresolved(unit, '$name forwarding helper');
    final call = _nodes<MethodInvocation>(
      function,
    ).where((call) => call.methodName.name == 'event').singleOrNull;
    if (call == null) sources.unresolved(function, '$name logging call');
    final map = _named(call.argumentList.arguments, 'fields');
    if (map is! SetOrMapLiteral) sources.unresolved(call, 'bounded envelope');
    _require(
      sources,
      call,
      map.elements.whereType<SpreadElement>().any(
        (spread) => _unwrap(spread.expression).toSource() == 'fields',
      ),
      'bounded caller field forwarding',
    );
    _require(
      sources,
      call,
      sources.field(map, 'phase').every((value) => value == null),
      'bounded wrapper phase',
    );
    if (name != 'runDetachedAction') {
      final requested = name == 'bounded' ? 'onTimeout' : 'onFailure';
      final fallback = sources.field(map, 'boundedEvent').nonNulls.singleOrNull;
      _require(
        sources,
        call,
        _text(_tokenInput(fallback)) == "$requested.id.replaceAll('.', '_')",
        'bounded fallback event',
      );
    }
  }
}

void main() {
  late _Sources sources;

  setUpAll(() {
    sources = _Sources()..readProduction();
  });

  test('Schedule producer phases survive diagnostic projection exactly', () {
    _checkBoundedForwarding(sources);
    final cron = sources.registry('_cronFire');
    final script = {
      ...sources.registry('_scheduleTerminals'),
      ...sources.closed(
        sources.registryValue('_capabilityStarted'),
        'script start event',
      ),
    };
    final sshOnly = sources.registry('_sshOnlyEvents');
    final ssh = sources.registry('_sshEvents');
    final bounded = sources.registry('_boundedTerminals');
    final scriptPhases = sources.registry('_scriptPhases');
    final sshFields = {
      'name': sources.registry('_sshActions'),
      'entityKind': sources.registry('_sshEntities'),
      'errorCode': sources.closed(
        sources.registryValue('_sshAuthorizationUnavailable'),
        'SSH authorization code',
      ),
      'boundedEvent': sources.registry('_sshRequestedEvents'),
    };
    final records = <_Family, Set<AstNode>>{
      for (final family in _Family.values) family: {},
    };
    final pairs = <(String, String)>{};
    final literalSites = <AstNode>{};
    final checkedShapes = <AstNode>{};
    for (final unit in sources.units.values) {
      for (final node in _nodes<AstNode>(unit)) {
        for (final emission in _emissions(node)) {
          final events = sources.strings(emission.event);
          final map = emission.fields;
          final file = sources.path(node);
          final isCron = events.nonNulls.any(
            (event) =>
                cron.contains(event) ||
                event.startsWith('agent.runtime_cron_fire.'),
          );
          final scriptEvent = events.any(script.contains);
          final isScript =
              _method(node) == '_runScheduledScript' ||
              (scriptEvent &&
                  map != null &&
                  (sources
                          .field(map, 'phase', discovery: true)
                          .nonNulls
                          .expand(sources.strings)
                          .any(scriptPhases.contains) ||
                      file.contains('/runtime/schedule/') &&
                          sources
                              .field(map, 'jobId', discovery: true)
                              .nonNulls
                              .isNotEmpty));
          final sshEvent =
              events.any(ssh.contains) || events.any(bounded.contains);
          final inKernel =
              file == _kernel &&
              {'execute', '_execute'}.contains(_method(node));
          final routesToSsh =
              (sshEvent ||
                  events.contains(null) ||
                  emission.forwarding != null) &&
              map != null &&
              sshFields.entries.any(
                (entry) => sources
                    .field(map, entry.key, discovery: true)
                    .nonNulls
                    .expand(sources.strings)
                    .any(entry.value.contains),
              );
          final isSsh =
              events.any(sshOnly.contains) ||
              sshEvent &&
                  (file.startsWith('lib/features/ssh/') ||
                      file == _sshCapabilities ||
                      inKernel) ||
              routesToSsh;
          if (!isCron && !isScript && !isSsh) continue;

          final phases = map == null
              ? <Expression?>{null}
              : sources.field(map, 'phase');
          checkedShapes.add(node);
          if (isCron || isScript) {
            final family = isCron ? _Family.cron : _Family.script;
            final registry = isCron ? cron : script;
            if (events.isEmpty ||
                events.any((event) => !registry.contains(event))) {
              sources.unresolved(emission.event, '${family.name} event');
            }
            if (phases.contains(null)) {
              sources.unresolved(
                node,
                '${family.name} phase on every map branch',
              );
            }
            records[family]!.add(node);
            for (final phase in phases.nonNulls) {
              if ((_tokenInput(phase) ?? _unwrap(phase)) is StringLiteral) {
                literalSites.add(node);
              }
              for (final event in events.nonNulls) {
                for (final token in _schedulePhases(sources, phase)) {
                  pairs.add((event, token));
                  expect(
                    projectDiagnosticBreadcrumb(event, {
                      'phase': token,
                    })?['phase'],
                    token,
                    reason:
                        '${sources.location(phase)}: $event must round-trip $token',
                  );
                }
              }
            }
            continue;
          }
          if (events.contains(null)) {
            sources.unresolved(emission.event, 'SSH-capable producer event');
          }
          if (phases.every((phase) => phase == null)) continue;

          if (sources.path(node) == _kernel &&
              _method(node) == 'execute' &&
              phases.length == 1 &&
              _text(_tokenInput(phases.single)) ==
                  "result.faultStage ?? 'result'") {
            _kernelNames(
              sources,
              node,
              sources.field(map!, 'name').singleOrNull,
            );
            _checkKernelStage(sources, node, phases.nonNulls.single);
            expect(events, {
              'agent.capability_execution.failed',
              'agent.capability_execution.timed_out',
              'agent.capability_execution.blocked',
              'agent.capability_execution.cancelled',
            }, reason: '${sources.location(node)}: kernel terminal events');
            records[_Family.ssh]!.add(node);
            continue;
          }
          if (isSsh) {
            sources.unresolved(
              phases.nonNulls.first,
              'SSH-capable producer phase',
            );
          }
        }
      }
    }
    // Keep coverage for the reviewed owners while admitting new producers.
    for (final (family, file, minimum) in [
      (_Family.cron, _scheduleEngine, 6),
      (
        _Family.cron,
        'lib/services/agent/runtime/schedule/schedule_run_ownership.dart',
        1,
      ),
      (
        _Family.cron,
        'lib/features/chat/data/repositories/conversation_repository_impl.dart',
        1,
      ),
      (
        _Family.cron,
        'lib/features/agent/data/repositories/agent_schedule_job_repository.dart',
        1,
      ),
      (_Family.script, _scheduleEngine, 2),
      (_Family.ssh, _kernel, 1),
    ]) {
      final sites = records[family]!.where(
        (node) => sources.path(node) == file,
      );
      expect(
        sites.length,
        greaterThanOrEqualTo(minimum),
        reason: '$file:1: missing ${family.name} phase producers',
      );
    }
    final count = records.values.fold(0, (sum, sites) => sum + sites.length);
    stdout.writeln(
      'Diagnostic source coverage: $count producers '
      '(${literalSites.length} literal, ${count - literalSites.length} runtime), '
      '${pairs.length} distinct schedule pairs, ${checkedShapes.length} checked shapes.',
    );
  });

  test('Reviewed SSH fault stages stay out of projected breadcrumbs', () {
    final stages = AgentFaultStage.values.map((stage) => stage.name).toSet();
    expect(stages, {
      'arguments',
      'permission',
      'execute',
      'timeout',
      'result',
      'model',
    }, reason: '$_faultTypes: AgentFaultStage requires review');
    final kernelSite = _findMethod(sources, _kernel, 'execute');
    final names = _sshDefinitionNames(
      sources,
    ).intersection(sources.registry('_sshActions'));
    expect(
      names,
      isNotEmpty,
      reason: '${sources.location(kernelSite)}: kernel SSH names',
    );
    for (final name in names) {
      for (final stage in AgentFaultStage.values) {
        for (final outcome in ['failed', 'timed_out', 'blocked', 'cancelled']) {
          final event = 'agent.capability_execution.$outcome';
          final projected = projectDiagnosticBreadcrumb(event, {
            'name': name,
            'phase': stage.name,
          });
          final reason =
              '${sources.location(kernelSite)}: $event $name / ${stage.name}';
          if (outcome == 'blocked' || outcome == 'cancelled') {
            expect(projected, isNull, reason: reason);
          } else {
            expect(projected, isNotNull, reason: reason);
            expect(projected!.containsKey('phase'), isFalse, reason: reason);
          }
        }
      }
    }
    stdout.writeln(
      'SSH projection coverage: ${stages.length} stages omit phase.',
    );
  });
}
