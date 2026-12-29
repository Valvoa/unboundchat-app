// SPDX-License-Identifier: MIT
/// Syntactic log-hygiene rules shared by the CLI and architecture test.
library;

import 'dart:convert';
import 'dart:io';

import 'package:analyzer/dart/analysis/features.dart';
import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:analyzer/source/line_info.dart';
import 'package:path/path.dart' as p;

import 'error_branches.dart';

const logEventRegistryViolations = 'logEventRegistryViolations';
const logFieldLiteralViolations = 'logFieldLiteralViolations';
const errorCodeRegistryViolations = 'errorCodeRegistryViolations';
const legacyStructuredEmitterCalls = 'legacyStructuredEmitterCalls';
const legacyLogCallCount = 'legacyLogCallCount';
const proseInterpolationRisk = 'proseInterpolationRisk';
const silentErrorBranchCount = 'silentErrorBranchCount';
const unhandledCatchCount = 'unhandledCatchCount';
const unusedLogHygieneExemptions = 'unusedLogHygieneExemptions';

const logHygieneMetricNames = <String>[
  logEventRegistryViolations,
  logFieldLiteralViolations,
  errorCodeRegistryViolations,
  legacyStructuredEmitterCalls,
  legacyLogCallCount,
  proseInterpolationRisk,
  unhandledCatchCount,
  silentErrorBranchCount,
  unusedLogHygieneExemptions,
];

const _logEventsRegistryPath = 'lib/services/logging/log_events.dart';
const _logEventsRegistryDirectory = 'lib/services/logging/log_events/';
const _proseMethods = {'debug', 'info', 'warning', 'error'};
// logSessionSummary was removed from this set on 2026-07-31 (PR 7.7): it
// converted to a structured performance.session_summary.observed emitter
// rather than retiring. The remaining names are deleted methods kept here
// as resurrection guards.
const _legacyWrapperEmitterMethods = {
  'modelSelected',
  'modelSwitched',
  'apiRequestStart',
  'apiResponseReceived',
  'apiStreamingStarted',
  'apiStreamingCompleted',
  'apiError',
  'conversationCreated',
  'messageSent',
  'streamingStatus',
  'startTimer',
  'stopTimer',
  'backupStage',
  'backupError',
  'syncOperation',
  'syncConflict',
  'syncError',
  'logLocalDataStartupInfo',
};
const _structuredMethods = {
  ..._proseMethods,
  'event',
  'recoveryProgress',
  'syncProgress',
};
const _userFeedbackMethods = {
  'showSnackBar',
  'showMaterialBanner',
  'showDialog',
  'showAppSheet',
};

final _operationPattern = RegExp(r'^[a-z][a-z0-9_]{0,63}$');
final _errorCodePattern = RegExp(r'^[a-z][a-z0-9_]{0,63}$');
final _fieldKeyPattern = RegExp(r'^[a-z][A-Za-z0-9]{0,31}$');
final _degradedMemberPattern = RegExp(
  r'error|failure|degraded|unavailable',
  caseSensitive: false,
);
final _safePropertyPattern = RegExp(
  r'\.(runtimeType|length|inMilliseconds|name|code)$',
);
final _logHygieneIgnorePattern = RegExp(
  r'//\s*log-hygiene:\s*ignore\s+(\S.*)$',
);
// `Error.throwWithStackTrace(e, st)` is a throw that preserves the original
// stack; syntactically it is a MethodInvocation, not a ThrowExpression.
final _throwWithStackTracePattern = RegExp(r'(?:^|\.)Error$');

/// A single actionable source location contributing to a hygiene metric.
final class LogHygieneViolation {
  const LogHygieneViolation({
    required this.file,
    required this.line,
    required this.detail,
  });

  final String file;
  final int line;
  final String detail;

  String get site => '$file:$line';

  Map<String, Object> toJson() => {'site': site, 'detail': detail};
}

/// The measured count and source sites for every log-hygiene metric.
final class LogHygieneReport {
  LogHygieneReport._(Map<String, List<LogHygieneViolation>> violations)
    : _violations = {
        for (final name in logHygieneMetricNames)
          name: List.unmodifiable(violations[name] ?? const []),
      };

  final Map<String, List<LogHygieneViolation>> _violations;

  int countFor(String metric) => violationsFor(metric).length;

  List<LogHygieneViolation> violationsFor(String metric) {
    final violations = _violations[metric];
    if (violations == null) {
      throw ArgumentError.value(metric, 'metric', 'Unknown log-hygiene metric');
    }
    return violations;
  }
}

/// The log-hygiene subset of the unified threshold ratchet limits.
final class LogHygieneBaselines {
  LogHygieneBaselines._(this._values);

  final Map<String, int> _values;

  int valueFor(String metric) {
    final value = _values[metric];
    if (value == null) {
      throw StateError('Missing baseline for $metric');
    }
    return value;
  }
}

/// Loads and validates log-hygiene baselines.
///
/// [allowOtherMetrics] accepts the unified thresholds file. The default keeps
/// validating the legacy compatibility mirror strictly for its architecture
/// test reader.
LogHygieneBaselines loadLogHygieneBaselines(
  File file, {
  bool allowOtherMetrics = false,
}) {
  final decoded = jsonDecode(file.readAsStringSync());
  if (decoded is! Map<String, dynamic>) {
    throw const FormatException('Log-hygiene baseline must be a JSON object');
  }

  final values = <String, int>{};
  for (final metric in logHygieneMetricNames) {
    final entry = decoded[metric];
    if (entry is! Map<String, dynamic>) {
      throw FormatException('Missing baseline object for $metric');
    }
    final baseline = entry['baseline'];
    final why = entry['why'] ?? entry['_history'] ?? entry['_comment'];
    if (baseline is! int || baseline < 0) {
      throw FormatException('$metric.baseline must be a non-negative integer');
    }
    if ((metric == logEventRegistryViolations ||
            metric == logFieldLiteralViolations) &&
        baseline != 0) {
      throw FormatException(
        '$metric is a hard rule and its baseline must be 0',
      );
    }
    if (why is! String || why.trim().isEmpty) {
      throw FormatException('$metric.why must be a non-empty string');
    }
    values[metric] = baseline;
  }

  final unknown = decoded.keys
      .where((key) => !key.startsWith('_'))
      .toSet()
      .difference(logHygieneMetricNames.toSet());
  if (allowOtherMetrics) return LogHygieneBaselines._(Map.unmodifiable(values));
  if (unknown.isNotEmpty) {
    throw FormatException(
      'Unknown log-hygiene baseline metrics: ${unknown.join(', ')}',
    );
  }
  return LogHygieneBaselines._(Map.unmodifiable(values));
}

/// Analyzes non-generated Dart sources below [libRoot] using syntax only.
///
/// Generated `*.g.dart` and `*.freezed.dart` files and `lib/l10n/**` are
/// excluded. Files are decoded with malformed UTF-8 replacement so legacy
/// source bytes cannot abort the gate.
LogHygieneReport analyzeLogHygiene({required Directory libRoot}) {
  if (!libRoot.existsSync()) {
    throw ArgumentError.value(
      libRoot.path,
      'libRoot',
      'Directory does not exist',
    );
  }

  final collector = _Collector();
  final files = _dartFiles(libRoot).toList()
    ..sort((left, right) => left.path.compareTo(right.path));
  for (final file in files) {
    final source = utf8.decode(file.readAsBytesSync(), allowMalformed: true);
    final relativePath = _toPosix(
      p.relative(file.absolute.path, from: libRoot.parent.absolute.path),
    );
    final parsed = parseString(
      content: source,
      path: file.absolute.path,
      featureSet: FeatureSet.latestLanguageVersion(),
      throwIfDiagnostics: false,
    );
    final declarations = _IdentifierDeclarationVisitor();
    parsed.unit.accept(declarations);
    final sourceLines = const LineSplitter().convert(source);
    for (final site in silentErrorBranches(
      parsed.unit,
      ownsLoggedAsyncError:
          relativePath == 'lib/shared/widgets/async_value_view.dart',
    )) {
      final line = parsed.lineInfo.getLocation(site.offset).lineNumber;
      final start = line > 2 ? line - 3 : 0;
      if (sourceLines
          .sublist(start, line)
          .any((text) => _logHygieneIgnorePattern.hasMatch(text))) {
        continue;
      }
      collector.add(
        silentErrorBranchCount,
        LogHygieneViolation(
          file: relativePath,
          line: line,
          detail: 'error branch has no structured log or error propagation',
        ),
      );
    }
    parsed.unit.accept(
      _LogHygieneVisitor(
        collector: collector,
        file: relativePath,
        sourceLines: const LineSplitter().convert(source),
        lineInfo: parsed.lineInfo,
        constIdentifiers: declarations.constOnlyNames,
      ),
    );
  }
  return LogHygieneReport._(collector.violations);
}

Iterable<File> _dartFiles(Directory libRoot) sync* {
  for (final entity in libRoot.listSync(recursive: true, followLinks: false)) {
    if (entity is! File || !entity.path.endsWith('.dart')) continue;
    final relative = _toPosix(
      p.relative(entity.absolute.path, from: libRoot.absolute.path),
    );
    if (relative == 'l10n' || relative.startsWith('l10n/')) continue;
    if (relative.endsWith('.g.dart') || relative.endsWith('.freezed.dart')) {
      continue;
    }
    yield entity;
  }
}

final class _Collector {
  final violations = <String, List<LogHygieneViolation>>{
    for (final name in logHygieneMetricNames) name: [],
  };
  final eventIds = <String, LogHygieneViolation>{};
  final errorCodes = <String, LogHygieneViolation>{};

  void add(String metric, LogHygieneViolation violation) {
    violations[metric]!.add(violation);
  }
}

final class _IdentifierDeclarationVisitor extends RecursiveAstVisitor<void> {
  final _constness = <String, bool>{};

  Set<String> get constOnlyNames => {
    for (final entry in _constness.entries)
      if (entry.value) entry.key,
  };

  @override
  void visitVariableDeclarationList(VariableDeclarationList node) {
    for (final variable in node.variables) {
      _record(variable.name.lexeme, isConst: node.isConst);
    }
    super.visitVariableDeclarationList(node);
  }

  @override
  void visitFormalParameterList(FormalParameterList node) {
    for (final parameter in node.parameters) {
      final name = parameter.name?.lexeme;
      if (name != null) _record(name, isConst: false);
    }
    super.visitFormalParameterList(node);
  }

  @override
  void visitCatchClauseParameter(CatchClauseParameter node) {
    _record(node.name.lexeme, isConst: false);
    super.visitCatchClauseParameter(node);
  }

  void _record(String name, {required bool isConst}) {
    _constness.update(
      name,
      (wasConst) => wasConst && isConst,
      ifAbsent: () => isConst,
    );
  }
}

final class _LogHygieneVisitor extends RecursiveAstVisitor<void> {
  _LogHygieneVisitor({
    required this.collector,
    required this.file,
    required this.sourceLines,
    required this.lineInfo,
    required this.constIdentifiers,
  });

  final _Collector collector;
  final String file;
  final List<String> sourceLines;
  final LineInfo lineInfo;
  final Set<String> constIdentifiers;
  final List<String> _enclosingClasses = [];

  @override
  void visitClassDeclaration(ClassDeclaration node) {
    final className = node.namePart.typeName.lexeme;
    if (className == 'AppErrorCode' || className == 'ApiErrorCode') {
      _checkErrorCodeRegistry(node);
    }
    _enclosingClasses.add(className);
    try {
      super.visitClassDeclaration(node);
    } finally {
      _enclosingClasses.removeLast();
    }
  }

  @override
  void visitInstanceCreationExpression(InstanceCreationExpression node) {
    final type = node.constructorName.type.toSource();
    if (type == 'LogEvent' || type.endsWith('.LogEvent')) {
      _checkLogEventConstruction(node, node.argumentList);
    }
    super.visitInstanceCreationExpression(node);
  }

  @override
  void visitMethodInvocation(MethodInvocation node) {
    final method = node.methodName.name;
    final appLoggerTarget = _isAppLoggerTarget(node.realTarget);
    final internalAppLoggerCall = _isInternalAppLoggerCall(node.realTarget);

    if (method == 'LogEvent') {
      _checkLogEventConstruction(node, node.argumentList);
    }
    if (method == 'event') {
      _checkStructuredFields(node);
    }
    if (method == 'recoveryProgress' || method == 'syncProgress') {
      _add(
        legacyStructuredEmitterCalls,
        node,
        'legacy structured emitter call: $method',
      );
    }
    if (_proseMethods.contains(method) &&
        (appLoggerTarget || internalAppLoggerCall)) {
      _add(legacyLogCallCount, node, 'legacy prose log call: $method');
    }
    if (_proseMethods.contains(method) && appLoggerTarget) {
      _checkProseInterpolation(node);
    }
    if (_legacyWrapperEmitterMethods.contains(method) &&
        (appLoggerTarget || internalAppLoggerCall)) {
      _add(legacyLogCallCount, node, 'legacy wrapper emitter call: $method');
    }
    super.visitMethodInvocation(node);
  }

  bool _isInternalAppLoggerCall(Expression? target) {
    return _enclosingClasses.isNotEmpty &&
        _enclosingClasses.last == 'AppLogger' &&
        (target == null || target is ThisExpression);
  }

  @override
  void visitCatchClause(CatchClause node) {
    final exemptionLine = _logHygieneExemptionLine(node);
    if (_isUnhandledCatch(node, hasExemption: exemptionLine != null)) {
      _add(
        unhandledCatchCount,
        node,
        'catch clause has no log, throw, user feedback, or hygiene exemption',
      );
    } else if (exemptionLine != null &&
        _isNamedBinderCatch(node) &&
        _catchReportsFailure(node)) {
      collector.add(
        unusedLogHygieneExemptions,
        LogHygieneViolation(
          file: file,
          line: exemptionLine,
          detail:
              'unused log-hygiene exemption: the catch below already logs, '
              'throws, rethrows or shows user feedback; delete the marker',
        ),
      );
    }
    super.visitCatchClause(node);
  }

  void _checkLogEventConstruction(AstNode node, ArgumentList arguments) {
    if (file != _logEventsRegistryPath &&
        !file.startsWith(_logEventsRegistryDirectory)) {
      _add(
        logEventRegistryViolations,
        node,
        'LogEvent may only be constructed in $_logEventsRegistryPath or '
        'libraries under $_logEventsRegistryDirectory',
      );
      return;
    }

    final positional = arguments.arguments
        .where((argument) => argument is! NamedExpression)
        .toList();
    final operation = positional.length > 1 ? positional[1] : null;
    if (operation is! SimpleStringLiteral ||
        !_operationPattern.hasMatch(operation.value)) {
      _add(
        logEventRegistryViolations,
        operation ?? node,
        'operation must be a literal matching ${_operationPattern.pattern}',
      );
      return;
    }

    if (positional.length < 3) return;
    final subsystem = _enumMember(positional[0], 'LogSubsystem');
    final outcome = _enumMember(positional[2], 'LogOutcome');
    if (subsystem == null || outcome == null) return;

    final id = '$subsystem.${operation.value}.${_enumToken(outcome)}';
    final site = _violation(node, 'duplicate LogEvent id: $id');
    final previous = collector.eventIds[id];
    if (previous == null) {
      collector.eventIds[id] = site;
    } else {
      collector.add(
        logEventRegistryViolations,
        LogHygieneViolation(
          file: site.file,
          line: site.line,
          detail: '${site.detail} (first declared at ${previous.site})',
        ),
      );
    }
  }

  void _checkErrorCodeRegistry(ClassDeclaration node) {
    final className = node.namePart.typeName.lexeme;
    for (final field in node.body.members.whereType<FieldDeclaration>()) {
      for (final variable in field.fields.variables) {
        final initializer = variable.initializer;
        if (initializer is! SimpleStringLiteral) {
          _add(
            errorCodeRegistryViolations,
            initializer ?? variable,
            '$className.${variable.name.lexeme} must use a plain '
            'string literal initializer',
          );
          continue;
        }

        final value = initializer.value;
        if (!_errorCodePattern.hasMatch(value)) {
          _add(
            errorCodeRegistryViolations,
            initializer,
            '$className.${variable.name.lexeme} must match '
            '${_errorCodePattern.pattern}',
          );
          continue;
        }

        final site = _violation(
          initializer,
          'duplicate error code value: $value',
        );
        final previous = collector.errorCodes[value];
        if (previous == null) {
          collector.errorCodes[value] = site;
        } else {
          collector.add(
            errorCodeRegistryViolations,
            LogHygieneViolation(
              file: site.file,
              line: site.line,
              detail: '${site.detail} (first declared at ${previous.site})',
            ),
          );
        }
      }
    }
  }

  void _checkStructuredFields(MethodInvocation node) {
    final fields = node.argumentList.arguments.whereType<NamedExpression>();
    for (final named in fields) {
      if (named.name.label.name != 'fields') continue;
      final expression = named.expression;
      if (expression is! SetOrMapLiteral) return;

      for (final element in expression.elements) {
        if (element is! MapLiteralEntry) continue;
        final key = element.key;
        if (key is! SimpleStringLiteral ||
            !_fieldKeyPattern.hasMatch(key.value)) {
          _add(
            logFieldLiteralViolations,
            key,
            'field key must be a literal matching ${_fieldKeyPattern.pattern}',
          );
        }
        if (!_isLogValueConstruction(element.value)) {
          _add(
            logFieldLiteralViolations,
            element.value,
            'field value must use a LogValue constructor',
          );
        }
      }
      return;
    }
  }

  void _checkProseInterpolation(MethodInvocation node) {
    final message = _firstPositionalArgument(node.argumentList);
    if (message is! StringInterpolation) return;

    final unsafe = message.elements
        .whereType<InterpolationExpression>()
        .map((element) => element.expression)
        .where((expression) => !_isSafeInterpolation(expression))
        .toList();
    if (unsafe.isEmpty) return;
    _add(
      proseInterpolationRisk,
      node,
      'unsafe prose interpolation: '
      '${unsafe.map((expression) => expression.toSource()).join(', ')}',
    );
  }

  /// Returns whether [node] belongs to the strict silent-failure population.
  ///
  /// R5 covers named-binder catches and binder-less `on X {}` clauses.
  /// Wildcard `catch (_)` clauses are excluded because `silentCatchCount` owns
  /// that population exclusively. Renaming `catch (_)` to `catch (error)` only
  /// moves a site between the two metrics and improves nothing. A real fix adds
  /// a log, rethrows/throws, or renders a degraded state.
  bool _isUnhandledCatch(CatchClause node, {required bool hasExemption}) {
    if (!_isNamedBinderCatch(node)) return false;
    if (hasExemption) return false;
    return !_catchReportsFailure(node);
  }

  /// Wildcard `catch (_)` sites belong exclusively to `silentCatchCount`, so
  /// neither R5 nor the unused-exemption report looks at them.
  bool _isNamedBinderCatch(CatchClause node) =>
      node.exceptionParameter?.name.lexeme != '_';

  /// Whether the catch body logs, rethrows, throws or renders a degraded
  /// state, i.e. satisfies the rule on its own without an exemption marker.
  bool _catchReportsFailure(CatchClause node) {
    final signals = _CatchSignalVisitor();
    node.body.accept(signals);
    if (signals.hasLog || signals.hasUserFeedback) return true;

    final throws = _NonNestedThrowVisitor();
    node.body.accept(throws);
    return throws.hasThrow;
  }

  /// The 1-based line of the `// log-hygiene: ignore <reason>` marker on or
  /// above [node], or null when the catch carries no marker.
  int? _logHygieneExemptionLine(CatchClause node) {
    final offset = node.catchKeyword?.offset ?? node.offset;
    final catchLine = lineInfo.getLocation(offset).lineNumber - 1;
    final firstLine = catchLine - 2 < 0 ? 0 : catchLine - 2;
    for (var index = firstLine; index <= catchLine; index++) {
      if (index >= sourceLines.length) break;
      final match = _logHygieneIgnorePattern.firstMatch(sourceLines[index]);
      if (match != null && match.group(1)!.trim().isNotEmpty) return index + 1;
    }
    return null;
  }

  bool _isSafeInterpolation(Expression expression) {
    var candidate = expression;
    while (candidate is ParenthesizedExpression) {
      candidate = candidate.expression;
    }
    if (candidate is IntegerLiteral ||
        candidate is DoubleLiteral ||
        candidate is BooleanLiteral) {
      return true;
    }
    if (candidate is SimpleIdentifier &&
        constIdentifiers.contains(candidate.name)) {
      return true;
    }
    if ((candidate is PropertyAccess || candidate is PrefixedIdentifier) &&
        _safePropertyPattern.hasMatch(candidate.toSource())) {
      return true;
    }
    if (candidate is InvocationExpression) {
      final source = candidate.toSource();
      return source.startsWith('SyncLog.') ||
          source.startsWith('LogRef.') ||
          source.startsWith('LogValue.');
    }
    return false;
  }

  void _add(String metric, AstNode node, String detail) {
    collector.add(metric, _violation(node, detail));
  }

  LogHygieneViolation _violation(AstNode node, String detail) {
    final line = lineInfo.getLocation(node.offset).lineNumber;
    return LogHygieneViolation(file: file, line: line, detail: detail);
  }
}

final class _CatchSignalVisitor extends RecursiveAstVisitor<void> {
  bool hasLog = false;
  bool hasUserFeedback = false;

  @override
  void visitFunctionExpression(FunctionExpression node) {
    // Deferred callbacks and local functions do not handle the outer catch.
  }

  @override
  void visitFunctionExpressionInvocation(FunctionExpressionInvocation node) {
    var function = node.function;
    while (function is ParenthesizedExpression) {
      function = function.expression;
    }
    if (function is FunctionExpression && !function.body.isAsynchronous) {
      function.body.accept(this);
    }
    super.visitFunctionExpressionInvocation(node);
  }

  @override
  void visitMethodInvocation(MethodInvocation node) {
    final method = node.methodName.name;
    final target = node.realTarget;
    final targetText = target?.toSource() ?? '';
    final lowerTarget = targetText.toLowerCase();

    if ((_structuredMethods.contains(method) && _isAppLoggerTarget(target)) ||
        (method == 'captureException' && targetText == 'Sentry') ||
        method == 'debugPrint' ||
        method == 'print' ||
        lowerTarget.contains('analytics')) {
      hasLog = true;
    }

    if ((targetText == 'AppFeedback' ||
            targetText.startsWith('AppFeedback.')) ||
        (method == 'of' && targetText == 'ScaffoldMessenger') ||
        _userFeedbackMethods.contains(method)) {
      hasUserFeedback = true;
    }
    // Flutter's setState executes its inline callback synchronously. Preserve
    // immediate feedback while excluding arbitrary/deferred callback bodies.
    if (method == 'setState' && (target == null || target is ThisExpression)) {
      final callback = _firstPositionalArgument(node.argumentList);
      if (callback is FunctionExpression && !callback.body.isAsynchronous) {
        callback.body.accept(this);
      }
    }
    super.visitMethodInvocation(node);
  }

  @override
  void visitAssignmentExpression(AssignmentExpression node) {
    final memberName = RegExp(
      r'([A-Za-z_][A-Za-z0-9_]*)$',
    ).firstMatch(node.leftHandSide.toSource())?.group(1);
    if (memberName != null && _degradedMemberPattern.hasMatch(memberName)) {
      hasUserFeedback = true;
    }
    super.visitAssignmentExpression(node);
  }
}

final class _NonNestedThrowVisitor extends RecursiveAstVisitor<void> {
  bool hasThrow = false;

  @override
  void visitFunctionExpression(FunctionExpression node) {
    // A throw in a callback/local function does not handle the outer catch.
  }

  @override
  void visitMethodInvocation(MethodInvocation node) {
    if (node.methodName.name == 'throwWithStackTrace') {
      final target = node.realTarget?.toSource();
      if (target != null && _throwWithStackTracePattern.hasMatch(target)) {
        hasThrow = true;
      }
    }
    super.visitMethodInvocation(node);
  }

  @override
  void visitThrowExpression(ThrowExpression node) {
    hasThrow = true;
  }

  @override
  void visitRethrowExpression(RethrowExpression node) {
    hasThrow = true;
  }
}

Expression? _firstPositionalArgument(ArgumentList arguments) {
  for (final argument in arguments.arguments) {
    if (argument is! NamedExpression) return argument;
  }
  return null;
}

bool _isLogValueConstruction(Expression expression) {
  if (expression is! InvocationExpression) return false;
  return RegExp(
    r'^LogValue\.[A-Za-z_][A-Za-z0-9_]*\s*(?:<[^>]*>)?\s*\(',
  ).hasMatch(expression.toSource());
}

bool _isAppLoggerTarget(Expression? target) {
  if (target == null) return false;
  final source = target.toSource();
  if (source == 'AppLogger.instance') return true;
  return RegExp(r'(?:^|\.)(?:logger|_logger|log)$').hasMatch(source);
}

String? _enumMember(Expression expression, String enumName) {
  final source = expression.toSource();
  final match = RegExp(
    '^${RegExp.escape(enumName)}\\.([A-Za-z_][A-Za-z0-9_]*)\$',
  ).firstMatch(source);
  return match?.group(1);
}

String _enumToken(String value) {
  return value
      .replaceAllMapped(
        RegExp(r'([a-z0-9])([A-Z])'),
        (match) => '${match.group(1)}_${match.group(2)}',
      )
      .toLowerCase();
}

String _toPosix(String path) => path.replaceAll('\\', '/');
