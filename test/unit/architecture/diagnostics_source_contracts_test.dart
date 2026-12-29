// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/logging/log_events.dart';

CompilationUnit _read(String path) =>
    parseString(content: File(path).readAsStringSync(), path: path).unit;

Iterable<T> _nodes<T extends AstNode>(AstNode root) sync* {
  if (root is T) yield root;
  for (final child in root.childEntities.whereType<AstNode>()) {
    yield* _nodes<T>(child);
  }
}

String? _name(Expression? expression) => switch (expression) {
  SimpleIdentifier(:final name) => name,
  PrefixedIdentifier(:final prefix, :final identifier) =>
    '${_name(prefix)}.${identifier.name}',
  PropertyAccess(:final target, :final propertyName) =>
    '${_name(target)}.${propertyName.name}',
  _ => null,
};

bool _call(MethodInvocation call, String target, String method) =>
    _name(call.target) == target && call.methodName.name == method;

bool _constructs(Expression? expression, String type) => switch (expression) {
  InstanceCreationExpression(:final constructorName) =>
    constructorName.type.name.lexeme == type,
  MethodInvocation(:final target, :final methodName) =>
    methodName.name == type || _name(target)?.split('.').last == type,
  _ => false,
};

Expression _named(MethodInvocation call, String name) => call
    .argumentList
    .arguments
    .whereType<NamedExpression>()
    .singleWhere((argument) => argument.name.label.name == name)
    .expression;

(Expression?, String?) _access(AstNode? node) => switch (node) {
  PrefixedIdentifier(:final prefix, :final identifier) => (
    prefix,
    identifier.name,
  ),
  PropertyAccess(:final target, :final propertyName) => (
    target,
    propertyName.name,
  ),
  _ => (null, null),
};

/// A part file shares the imports of the library it belongs to.
bool _importsLogging(String path) => _read(path).directives.any(
  (directive) => switch (directive) {
    ImportDirective(:final uri) =>
      uri.stringValue?.startsWith('package:logging/') ?? false,
    PartOfDirective(:final uri?) => _importsLogging(
      Uri.file(path).resolve(uri.stringValue!).toFilePath(),
    ),
    _ => false,
  },
);

/// The locked GoTrue client logs whole sessions, tokens included, to the
/// package:logging `supabase.auth` logger at FINEST. No production listener,
/// level change or hierarchical logger may exist to deliver them. The AST is
/// unresolved: `.onRecord` and `.level =` count in libraries that import
/// package:logging; `Logger.root` and `hierarchicalLoggingEnabled` count
/// everywhere.
String? _loggingSink(AstNode node, {required bool importsLogging}) {
  final (target, member) = _access(node);
  return switch (node) {
    SimpleIdentifier(name: 'hierarchicalLoggingEnabled') =>
      'hierarchicalLoggingEnabled',
    _ when member == 'root' && _name(target)?.split('.').last == 'Logger' =>
      'Logger.root',
    _ when importsLogging && member == 'onRecord' => 'onRecord',
    AssignmentExpression(:final leftHandSide)
        when importsLogging && _access(leftHandSide).$2 == 'level' =>
      'level =',
    _ => null,
  };
}

/// The framework console receives [FlutterErrorDetails] only through the
/// wrapper that withholds a FormatException's message and source.
bool _consoleSafe(MethodInvocation present) =>
    switch (present.argumentList.arguments.single) {
      MethodInvocation(target: null, :final methodName, :final argumentList) =>
        methodName.name == 'consoleSafeFlutterErrorDetails' &&
            argumentList.arguments.length == 1 &&
            _name(argumentList.arguments.single) == 'details',
      _ => false,
    };

const _deferredTypes = {'Future', 'Timer', 'Stream'};

/// The top-level error guard each launch mode in main.dart must call.
const _zoneGuards = {
  '_main': 'runZonedWithErrorSource',
  '_agentTestMain': 'runZonedGuarded',
};

Iterable<(String, AstNode)> _reachableAdmission(
  CompilationUnit adapter,
  Iterable<FunctionExpression> callbacks,
) sync* {
  final bodies = <String, AstNode>{
    for (final method in _nodes<MethodDeclaration>(adapter))
      method.name.lexeme: method.body,
    for (final function
        in adapter.declarations.whereType<FunctionDeclaration>())
      function.name.lexeme: function.functionExpression,
    for (final field in _nodes<VariableDeclaration>(adapter))
      field.name.lexeme: ?field.initializer,
    for (final field in _nodes<ConstructorFieldInitializer>(adapter))
      field.fieldName.name: field.expression,
    for (final helper in adapter.declarations.whereType<ClassDeclaration>())
      if (helper.namePart.typeName.lexeme != 'PlayDiagnostics')
        helper.namePart.typeName.lexeme: helper,
  };
  final pending = [
    for (final callback in callbacks) ('beforeSend', callback as AstNode),
  ];
  final visited = <AstNode>{};
  while (pending.isNotEmpty) {
    final (name, body) = pending.removeLast();
    if (!visited.add(body)) continue;
    yield (name, body);
    final references = {
      ..._nodes<SimpleIdentifier>(body).map((node) => node.name),
      ..._nodes<InstanceCreationExpression>(
        body,
      ).map((node) => node.constructorName.type.name.lexeme),
    };
    for (final reference in references) {
      if (bodies[reference] case final next?) {
        pending.add((reference, next));
      }
    }
  }
}

const _exemptions = {
  'lib/core/network/http_client_factory.dart': (
    count: 1,
    reason: 'Factory owners attach diagnostics to their independent transport.',
  ),
  'lib/features/support/data/repositories/developer_contact_repository.dart': (
    count: 1,
    reason:
        'Contact submission reports confirmed rejection or unknown outcome.',
  ),
};

void main() {
  const name =
      'candidate session warning carries safe metadata without the decode exception';
  test(name, () {
    final unit = _read('lib/services/sync/sync_owned_auth_callbacks.dart');
    final method = _nodes<MethodDeclaration>(
      unit,
    ).singleWhere((node) => node.name.lexeme == '_serverSessionId');
    final call = _nodes<MethodInvocation>(
      method,
    ).singleWhere((node) => _call(node, 'AppLogger.instance', 'event'));
    final args = call.argumentList.toSource();
    expect(args.contains('error:'), isFalse);
    expect(call.argumentList.arguments.length, 3);
    expect(args.startsWith('(LogEvents.syncAuthenticationDegraded,'), isTrue);
    expect(
      _named(call, 'errorMetadata').toSource(),
      "(type: LogValue.errorType(error), code: stableDiagnosticErrorCode(error, 'sync'), bucket: sessionStatsErrorBucket(error))",
    );
    expect(
      method.toSource(),
      contains("decodeJwt(session.accessToken).payload.claims['session_id']"),
    );
    expect(
      _nodes<CatchClause>(method).single.exceptionType?.toSource(),
      'AuthInvalidJwtException',
    );
  });
  test(
    'repeat admission is synchronous and stays inside the Sentry adapter',
    () {
      final adapter = _read('packages/platform_play/lib/src/diagnostics.dart');
      final imports = adapter.directives.whereType<ImportDirective>();
      expect(
        imports.map((item) => item.uri.stringValue),
        unorderedEquals([
          'package:flutter/foundation.dart',
          'package:platform_api/platform_api.dart',
          'package:sentry_flutter/sentry_flutter.dart',
          'diagnostics_privacy.dart',
        ]),
      );
      final callbacks = _nodes<AssignmentExpression>(adapter)
          .where(
            (assignment) =>
                _name(assignment.leftHandSide) == 'options.beforeSend',
          )
          .map((assignment) => assignment.rightHandSide as FunctionExpression);
      expect(callbacks, hasLength(2));
      for (final (name, body) in _reachableAdmission(adapter, callbacks)) {
        expect(
          _nodes<FunctionBody>(body).where((node) => node.isAsynchronous),
          isEmpty,
          reason: name,
        );
        expect(_nodes<AwaitExpression>(body), isEmpty, reason: name);
        for (final call in _nodes<MethodInvocation>(body)) {
          final method = call.methodName.name;
          expect(
            _deferredTypes,
            isNot(contains(_name(call.target) ?? method)),
            reason: '$name calls ${call.toSource()}',
          );
          expect(
            method,
            isNot(
              anyOf([
                startsWith('capture'),
                startsWith('write'),
                'flush',
                'send',
                'synchronized',
                'scheduleMicrotask',
                'unawaited',
                'then',
                'whenComplete',
              ]),
            ),
            reason: name,
          );
        }
        for (final creation in _nodes<InstanceCreationExpression>(body)) {
          expect(
            _deferredTypes,
            isNot(contains(creation.constructorName.type.name.lexeme)),
            reason: '$name creates ${creation.constructorName}',
          );
        }
      }
    },
  );

  test(
    'main delegates Flutter and platform capture ownership to SDK hooks',
    () {
      final functions = _read(
        'lib/main.dart',
      ).declarations.whereType<FunctionDeclaration>();
      final production = functions.singleWhere(
        (function) => function.name.lexeme == '_main',
      );
      final assignments = _nodes<AssignmentExpression>(production);
      for (final (handler, event, fatal, error, stack) in [
        (
          'FlutterError.onError',
          'uiFrameworkErrorFailed',
          'flutter_error',
          'details.exception',
          'details.stack',
        ),
        (
          'PlatformDispatcher.instance.onError',
          'uiPlatformErrorFailed',
          'platform_error',
          'error',
          'stack',
        ),
      ]) {
        final closure = assignments
            .singleWhere(
              (assignment) => _name(assignment.leftHandSide) == handler,
            )
            .rightHandSide;
        expect(closure, isA<FunctionExpression>());
        final installedBody = (closure as FunctionExpression).body;
        final FunctionBody body;
        if (handler == 'FlutterError.onError') {
          final delegate =
              (installedBody as ExpressionFunctionBody).expression
                  as MethodInvocation;
          expect(delegate.target, isNull);
          expect(delegate.methodName.name, 'handleFlutterError');
          expect(delegate.argumentList.arguments.map(_name), [
            'analytics',
            'details',
          ]);
          body = functions
              .singleWhere(
                (function) => function.name.lexeme == 'handleFlutterError',
              )
              .functionExpression
              .body;
        } else {
          body = installedBody;
        }
        final calls = _nodes<MethodInvocation>(body).toList();
        final local = calls.singleWhere(
          (call) =>
              _call(call, 'AppLogger.instance', 'event') &&
              _name(call.argumentList.arguments.first) == 'LogEvents.$event',
        );
        expect(_name(_named(local, 'error')), error);
        expect(_name(_named(local, 'stackTrace')), stack);
        final analytics = calls.singleWhere(
          (call) =>
              _call(call, 'analytics', 'logFatal') &&
              (call.argumentList.arguments.first as StringLiteral)
                      .stringValue ==
                  fatal,
        );
        expect(_name(analytics.argumentList.arguments[1]), error);
        if (handler == 'FlutterError.onError') {
          final present = calls.singleWhere(
            (call) => _call(call, 'FlutterError', 'presentError'),
          );
          expect(_consoleSafe(present), isTrue);
          expect(
            (body as BlockFunctionBody).block.statements.map(
              (statement) => (statement as ExpressionStatement).expression,
            ),
            orderedEquals([same(present), same(local), same(analytics)]),
            reason: 'The framework handler runs all three calls in order.',
          );
        }
        expect(
          calls.where(
            (call) =>
                _name(call.target) == 'sentry' &&
                call.methodName.name.startsWith('capture'),
          ),
          isEmpty,
        );
      }
      final zone = _nodes<MethodInvocation>(
        production,
      ).singleWhere((call) => _call(call, 'sentry', 'captureException'));
      expect(zone.argumentList.arguments, hasLength(3));
      expect(_name(zone.argumentList.arguments[0]), 'error');
      expect(_name(zone.argumentList.arguments[1]), 'stack');
      expect(
        (zone.argumentList.arguments[2] as StringLiteral).stringValue,
        'zone_error',
      );
    },
  );

  test('every framework console presentation in main is console-safe', () {
    final presents = _nodes<MethodInvocation>(
      _read('lib/main.dart'),
    ).where((call) => _call(call, 'FlutterError', 'presentError')).toList();
    expect(presents, hasLength(2), reason: 'production and agent-test hooks');
    expect(presents.every(_consoleSafe), isTrue);
  });

  test('both launch modes install the console-safe presenter first', () {
    final functions = _read(
      'lib/main.dart',
    ).declarations.whereType<FunctionDeclaration>();
    for (final launch in ['_main', '_agentTestMain']) {
      final calls = _nodes<MethodInvocation>(
        functions.singleWhere((function) => function.name.lexeme == launch),
      ).toList();
      final installs = calls
          .where(
            (call) =>
                call.methodName.name ==
                'ensureBindingWithConsoleSafeFlutterErrors',
          )
          .toList();
      expect(installs, hasLength(1), reason: '$launch installs it once');
      expect(installs.single.target, isNull, reason: launch);
      final zones = calls
          .where(
            (call) =>
                call.target == null &&
                call.methodName.name == _zoneGuards[launch],
          )
          .toList();
      expect(zones, hasLength(1), reason: launch);
      final startup = zones.single.argumentList.arguments.firstOrNull;
      expect(startup, isA<FunctionExpression>(), reason: launch);
      final body = (startup as FunctionExpression).body;
      expect(body, isA<BlockFunctionBody>(), reason: launch);
      expect(
        installs.single.parent,
        same((body as BlockFunctionBody).block.statements.firstOrNull),
        reason: '$launch installs it as the first guarded startup statement',
      );
      final frames = calls.where(
        (call) => call.methodName.name == 'paintFirstFrame',
      );
      expect(frames, isNotEmpty, reason: launch);
      for (final frame in frames) {
        expect(
          installs.single.offset,
          lessThan(frame.offset),
          reason: '$launch installs the presenter before ${frame.toSource()}',
        );
      }
    }
  });

  test('both launch modes record platform errors before the first frame', () {
    final helper = _read('lib/services/logging/flutter_error_console.dart')
        .declarations
        .whereType<FunctionDeclaration>()
        .singleWhere(
          (function) =>
              function.name.lexeme ==
              'ensureBindingWithConsoleSafeFlutterErrors',
        );
    final helperBody = helper.functionExpression.body;
    expect(helperBody, isA<BlockFunctionBody>());
    final early = (helperBody as BlockFunctionBody).block.statements
        .whereType<ExpressionStatement>()
        .map((statement) => statement.expression)
        .whereType<AssignmentExpression>()
        .where(
          (assignment) =>
              _name(assignment.leftHandSide) ==
              'PlatformDispatcher.instance.onError',
        );
    expect(early, hasLength(1), reason: 'the binding helper installs it');
    final functions = _read(
      'lib/main.dart',
    ).declarations.whereType<FunctionDeclaration>();
    for (final launch in ['_main', '_agentTestMain']) {
      final function = functions.singleWhere(
        (function) => function.name.lexeme == launch,
      );
      final install = _nodes<MethodInvocation>(function).singleWhere(
        (call) =>
            call.methodName.name == 'ensureBindingWithConsoleSafeFlutterErrors',
      );
      final frames = _nodes<MethodInvocation>(
        function,
      ).where((call) => call.methodName.name == 'paintFirstFrame').toList();
      expect(frames, isNotEmpty, reason: launch);
      for (final frame in frames) {
        expect(
          install.offset,
          lessThan(frame.offset),
          reason: '$launch records platform errors before ${frame.toSource()}',
        );
      }
      // The launch's own handler must replace the early one, never precede it.
      final handlers = _nodes<AssignmentExpression>(function)
          .where(
            (assignment) =>
                _name(assignment.leftHandSide) ==
                'PlatformDispatcher.instance.onError',
          )
          .toList();
      expect(handlers, hasLength(1), reason: launch);
      expect(handlers.single.offset, greaterThan(install.offset));
    }
  });

  test('both launch modes publish zone reporting services once created', () {
    final functions = _read(
      'lib/main.dart',
    ).declarations.whereType<FunctionDeclaration>();
    for (final launch in ['_main', '_agentTestMain']) {
      final function = functions.singleWhere(
        (function) => function.name.lexeme == launch,
      );
      final gate = _nodes<VariableDeclaration>(
        function,
      ).singleWhere((variable) => variable.name.lexeme == 'zoneErrors');
      expect(
        _constructs(gate.initializer, 'StartupZoneErrors'),
        isTrue,
        reason: launch,
      );
      final zone = _nodes<MethodInvocation>(function).singleWhere(
        (call) =>
            call.target == null && call.methodName.name == _zoneGuards[launch],
      );
      if (launch == '_main') {
        // The stock guard drops the zone an error came from, and its source.
        expect(
          _nodes<MethodInvocation>(
            function,
          ).where((call) => call.methodName.name == 'runZonedGuarded'),
          isEmpty,
          reason: '_main guards startup with runZonedWithErrorSource alone',
        );
      }
      final arguments = zone.argumentList.arguments;
      expect(arguments, hasLength(2), reason: launch);
      final onError = arguments.last;
      expect(
        onError is MethodInvocation && _call(onError, 'zoneErrors', 'handler'),
        isTrue,
        reason: '$launch reports zone errors through zoneErrors.handler',
      );
      if (launch == '_main') {
        // Branches that read no startup service run before the services check.
        final first = _named(onError as MethodInvocation, 'first');
        expect(
          _nodes<MethodInvocation>(first).map((call) => call.methodName.name),
          containsAll([
            'isUnrecoverableAuthError',
            '_suppressExpectedNonCrash',
          ]),
        );
      }
      // Without publish, every zone error stays on the local-only record.
      final publishes = _nodes<MethodInvocation>(
        function,
      ).where((call) => _call(call, 'zoneErrors', 'publish')).toList();
      expect(
        publishes,
        hasLength(1),
        reason: '$launch publishes its zone reporting services exactly once',
      );
      final startup = arguments.first as FunctionExpression;
      final statements = (startup.body as BlockFunctionBody).block.statements;
      final index = statements.indexWhere(
        (statement) => identical(statement, publishes.single.parent),
      );
      expect(
        index,
        greaterThan(0),
        reason: '$launch publishes as a guarded startup statement',
      );
      final published = _name(publishes.single.argumentList.arguments.single);
      final created = statements[index - 1];
      expect(
        created is VariableDeclarationStatement &&
            created.variables.variables.any(
              (variable) => variable.name.lexeme == published,
            ),
        isTrue,
        reason: '$launch publishes $published right after it creates it',
      );
    }
  });

  test('both launch modes mark their reported zone errors as running', () {
    final functions = _read(
      'lib/main.dart',
    ).declarations.whereType<FunctionDeclaration>();
    for (final launch in ['_main', '_agentTestMain']) {
      final function = functions.singleWhere(
        (function) => function.name.lexeme == launch,
      );
      final handler = _nodes<MethodInvocation>(
        function,
      ).singleWhere((call) => _call(call, 'zoneErrors', 'handler'));
      // The report closure, which runs only after publish.
      final report = handler.argumentList.arguments
          .whereType<FunctionExpression>()
          .single;
      final records = _nodes<MethodInvocation>(report)
          .where(
            (call) =>
                _call(call, 'AppLogger.instance', 'event') &&
                _name(call.argumentList.arguments.firstOrNull) ==
                    'LogEvents.uiZoneErrorFailed',
          )
          .toList();
      expect(records, hasLength(1), reason: launch);
      final fields = _named(records.single, 'fields');
      expect(fields, isA<SetOrMapLiteral>(), reason: launch);
      final stage = _nodes<MapLiteralEntry>(fields)
          .singleWhere(
            (entry) =>
                entry.key is StringLiteral &&
                (entry.key as StringLiteral).stringValue == 'stage',
          )
          .value;
      expect(stage.toSource(), "LogValue.token('running')", reason: launch);
    }
  });

  test('every HTTP client owner has release diagnostics or an exemption', () {
    final uncovered = <String>[];
    for (final file in Directory(
      'lib',
    ).listSync(recursive: true).whereType<File>()) {
      if (!file.path.endsWith('.dart')) continue;
      final unit = _read(file.path);
      final constructions = _nodes<Expression>(unit)
          .where(
            (node) =>
                _constructs(node, 'Dio') ||
                node is MethodInvocation &&
                    node.methodName.name == 'httpClientFactory',
          )
          .length;
      final exemption = _exemptions[file.path];
      if (exemption != null) {
        expect(
          constructions,
          exemption.count,
          reason: '${file.path}: ${exemption.reason}',
        );
        continue;
      }
      final attachments = _nodes<MethodInvocation>(unit)
          .where((call) => _call(call, 'ApiLoggingInterceptor', 'attachTo'))
          .length;
      if (attachments < constructions) {
        uncovered.add(
          '${file.path}: $constructions clients, $attachments attachments',
        );
      }
    }
    expect(uncovered, isEmpty);
  });

  test('documented exemptions still exist and describe their diagnostics', () {
    for (final entry in _exemptions.entries) {
      expect(File(entry.key).existsSync(), isTrue, reason: entry.value.reason);
      expect(entry.value.reason, isNotEmpty);
    }
    final factory = _read('lib/core/network/http_client_factory.dart')
        .declarations
        .whereType<FunctionDeclaration>()
        .singleWhere((function) => function.name.lexeme == 'createHttpClient');
    expect(factory.returnType, isA<NamedType>());
    expect((factory.returnType! as NamedType).name.lexeme, 'Dio');
    final body = factory.functionExpression.body as ExpressionFunctionBody;
    expect(_constructs(body.expression, 'Dio'), isTrue);
    final args = switch (body.expression) {
      MethodInvocation(:final argumentList) => argumentList,
      InstanceCreationExpression(:final argumentList) => argumentList,
      _ => throw StateError('factory must return its transport'),
    };
    expect(args.arguments.map(_name), ['options']);
    final contact = _read(
      'lib/features/support/data/repositories/developer_contact_repository.dart',
    );
    expect(
      _nodes<Expression>(contact).where(
        (node) => _name(node) == 'LogEvents.uiContactDeveloperSubmitDegraded',
      ),
      isNotEmpty,
    );
  });

  test('production and harness use buffered logger admission', () {
    final unit = _read('lib/main.dart');
    for (final name in ['_main', '_agentTestMain']) {
      final function = unit.declarations
          .whereType<FunctionDeclaration>()
          .singleWhere((function) => function.name.lexeme == name);
      final calls = _nodes<MethodInvocation>(function).toList();
      final restore = calls.where(
        (call) => _call(call, 'AppLogger.instance', 'restoreSettings'),
      );
      expect(restore, hasLength(1), reason: name);
      expect(restore.single.argumentList.arguments.map(_name), ['preferences']);
      final waits = calls.where(
        (call) =>
            (call.target == null && call.methodName.name == 'waitLoggerStep' ||
                _call(call, 'startup', 'wait')) &&
            call.argumentList.arguments.firstOrNull is StringLiteral &&
            (call.argumentList.arguments.first as StringLiteral).stringValue ==
                'logger',
      );
      expect(waits, hasLength(1), reason: name);
      expect(
        _name(waits.single.argumentList.arguments[1]),
        'AppLogger.instance.start',
      );
      expect(
        calls
            .expand((call) => call.argumentList.arguments)
            .where((argument) => _name(argument) == 'AppLogger.instance.init'),
        isEmpty,
      );
    }
  });

  test('every throttle notice event carries count and error code fields', () {
    final notices = _nodes<MethodInvocation>(_read('lib/main.dart'))
        .where(
          (call) =>
              _call(call, 'AppLogger.instance', 'event') &&
              call.argumentList.arguments.firstOrNull is Expression &&
              _name(call.argumentList.arguments.first) ==
                  'LogEvents.performanceErrorThrottleDegraded',
        )
        .toList();
    expect(notices, hasLength(4));
    for (final notice in notices) {
      final fields = _named(notice, 'fields');
      expect(fields, isA<SetOrMapLiteral>());
      final entries = _nodes<MapLiteralEntry>(fields).toList();
      for (final key in ['count', 'errorCode']) {
        final value = entries
            .singleWhere(
              (entry) =>
                  entry.key is StringLiteral &&
                  (entry.key as StringLiteral).stringValue == key,
            )
            .value;
        expect(value, isA<MethodInvocation>());
        expect(_call(value as MethodInvocation, 'LogValue', key), isTrue);
      }
    }
  });

  test('every declared event is listed in LogEvents.values', () {
    final libraries = Directory('lib/services/logging/log_events')
        .listSync()
        .whereType<File>()
        .where((file) => file.path.endsWith('.dart'))
        .toList();
    expect(libraries, isNotEmpty);
    var declaredCount = 0;
    final lists = <String>{};
    for (final library in libraries) {
      final variables = _read(library.path).declarations
          .whereType<TopLevelVariableDeclaration>()
          .expand((declaration) => declaration.variables.variables)
          .toList();
      final declared = variables
          .where((variable) => _constructs(variable.initializer, 'LogEvent'))
          .map((variable) => variable.name.lexeme)
          .toSet();
      final list = variables.singleWhere(
        (variable) =>
            variable.initializer is ListLiteral &&
            (variable.initializer! as ListLiteral)
                    .typeArguments
                    ?.arguments
                    .single
                is NamedType &&
            ((variable.initializer! as ListLiteral)
                            .typeArguments!
                            .arguments
                            .single
                        as NamedType)
                    .name
                    .lexeme ==
                'LogEvent',
      );
      lists.add(list.name.lexeme);
      final elements = (list.initializer! as ListLiteral).elements;
      expect(elements.every((element) => element is SimpleIdentifier), isTrue);
      expect(
        elements
            .cast<SimpleIdentifier>()
            .map((element) => element.name)
            .toSet(),
        declared,
        reason: library.path,
      );
      declaredCount += declared.length;
    }
    expect(declaredCount, greaterThan(0));
    final facade = _read('lib/services/logging/log_events.dart').declarations
        .whereType<ClassDeclaration>()
        .singleWhere((node) => node.namePart.typeName.lexeme == 'LogEvents');
    final fields = facade.body.members
        .whereType<FieldDeclaration>()
        .expand((field) => field.fields.variables)
        .toList();
    expect(
      fields.where((field) => _constructs(field.initializer, 'LogEvent')),
      isEmpty,
    );
    final values = fields
        .singleWhere((field) => field.name.lexeme == 'values')
        .initializer;
    expect(values, isA<ListLiteral>());
    final spreads = (values! as ListLiteral).elements
        .whereType<SpreadElement>()
        .map(
          (spread) => switch (spread.expression) {
            PrefixedIdentifier(:final identifier) => identifier.name,
            PropertyAccess(:final propertyName) => propertyName.name,
            _ => null,
          },
        )
        .toSet();
    expect(spreads, lists);
    expect(LogEvents.values, hasLength(declaredCount));
  });

  test('no production logging sink can receive SDK session records', () {
    final sinks = <String>[];
    final initializers = <MethodInvocation>[];
    final files = [
      Directory('lib'),
      for (final package in Directory(
        'packages',
      ).listSync().whereType<Directory>())
        Directory('${package.path}/lib'),
    ].where((directory) => directory.existsSync());
    for (final file
        in files
            .expand((directory) => directory.listSync(recursive: true))
            .whereType<File>()) {
      if (!file.path.endsWith('.dart')) continue;
      final unit = _read(file.path);
      final importsLogging = _importsLogging(file.path);
      for (final node in unit.declarations.expand(_nodes<AstNode>)) {
        if (_loggingSink(node, importsLogging: importsLogging)
            case final sink?) {
          final line = unit.lineInfo.getLocation(node.offset).lineNumber;
          sinks.add('${file.path}:$line $sink: ${node.toSource()}');
        }
        if (node is MethodInvocation &&
            node.methodName.name == 'initialize' &&
            _name(node.target)?.split('.').last == 'Supabase') {
          initializers.add(node);
        }
      }
    }
    expect(sinks, isEmpty);
    expect(initializers, hasLength(1));
    expect(
      initializers.single.argumentList.arguments
          .whereType<NamedExpression>()
          .where((argument) => argument.name.label.name == 'debug')
          .map((argument) => argument.expression.toSource()),
      ['false'],
      reason: 'supabase_flutter otherwise prints supabase records in debug',
    );
  });
}
