// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:analyzer/dart/analysis/features.dart';
import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('application code has no start_own_trial RPC call', () {
    for (final file
        in Directory('lib')
            .listSync(recursive: true)
            .whereType<File>()
            .where((f) => f.path.endsWith('.dart'))) {
      final unit = _unit(file.path);
      expect(
        _nodes<SimpleIdentifier>(
          unit,
        ).where((i) => i.name.contains('start_own_trial')),
        isEmpty,
        reason: file.path,
      );
      expect(
        _text(unit).where((s) => s.contains('start_own_trial')),
        isEmpty,
        reason: file.path,
      );
      expect(
        _calls(unit, 'rpc').where(
          (c) => c.argumentList.arguments.whereType<StringLiteral>().any(
            (s) => s.stringValue == 'start_own_trial',
          ),
        ),
        isEmpty,
        reason: file.path,
      );
    }
  });

  // GoTrue's unexpired recoverSession branch compares only
  // user ids and emits nothing, so a same-user A->B->A swap on the shared
  // client is invisible to the recovery Save fences. Calls, cascades and
  // tear-offs are all forbidden; an isolated client is a reviewed edit here.
  // Only files whose text names it are parsed: a Dart identifier cannot be
  // spelled without its literal name, so the text filter cannot miss a use.
  // The platform packages are scanned too; a missing root fails, not skips.
  test('application code never uses GoTrue recoverSession', () {
    for (final root in [
      'lib',
      'packages/platform_api/lib',
      'packages/platform_play/lib',
      'packages/platform_foss/lib',
    ]) {
      final directory = Directory(root);
      expect(directory.existsSync(), isTrue, reason: root);
      for (final file
          in directory
              .listSync(recursive: true)
              .whereType<File>()
              .where(
                (f) =>
                    f.path.endsWith('.dart') &&
                    f.readAsStringSync().contains('recoverSession'),
              )) {
        expect(
          _nodes<SimpleIdentifier>(
            _unit(file.path),
          ).where((i) => i.name == 'recoverSession'),
          isEmpty,
          reason:
              '${file.path}: recoverSession is a silent same-user session '
              'swap the recovery Save fences cannot observe; use '
              'setInitialSession on an isolated GoTrueClient as in '
              'lib/services/sync/auth/recovery_password_mutation.dart',
        );
      }
    }
  });

  test('the attachment directory scan never blocks on listSync', () {
    expect(_calls(_sync('attachment_sync_service'), 'listSync'), isEmpty);
  });

  // This private control-flow exception is consumed as a successful skip;
  // there is no public exception object for a behavioral mapping assertion.
  test('_LocalSnapshotSuperseded has a stable fieldless source mapping', () {
    final declaration = _sync('sync_pipeline/push_pipeline').declarations
        .whereType<ClassDeclaration>()
        .singleWhere(
          (c) => c.namePart.typeName.lexeme == '_LocalSnapshotSuperseded',
        );
    expect(
      declaration.withClause!.mixinTypes.map((t) => t.toSource()),
      contains('LoggableError'),
    );
    final getters = declaration.body.members
        .whereType<MethodDeclaration>()
        .where((m) => m.isGetter);
    final body =
        getters.singleWhere((m) => m.name.lexeme == 'errorCode').body
            as ExpressionFunctionBody;
    expect(
      _ref(body.expression, 'AppErrorCode', 'syncLocalSnapshotSuperseded'),
      isTrue,
    );
    expect(
      getters.where((m) => m.name.lexeme == 'fields'),
      isEmpty,
      reason: 'the LoggableError default must keep this message-free',
    );
  });

  test('mobile Google auth uses the shared SDK initializer', () {
    final unit = _sync('sync_auth_service');
    expect(
      _calls(unit, 'ensureInitialized').where(
        (c) =>
            c.operator?.lexeme == '.' &&
            _id(c.target, '_googleSignInInitialization') &&
            c.argumentList.arguments.isEmpty,
      ),
      hasLength(1),
    );
    expect(
      _calls(unit, 'initialize').where((c) => _id(c.target, '_googleSignIn')),
      isEmpty,
    );
  });

  test('sync producers emit typed reasons instead of progress prose', () {
    final units = {
      'service': _sync('sync_service'),
      'migration': _sync('ciphertext_migration_coordinator'),
      'trigger': _sync('realtime_sync_trigger'),
      'reporter': _sync('sync_pipeline/sync_progress_reporter'),
      'hooks': _sync('sync_pipeline/post_sync_hooks'),
      'push': _sync('sync_pipeline/push_pipeline'),
      'pull': _sync('sync_pipeline/pull_pipeline'),
      'pullContext': _sync('sync_pipeline/pull_pipeline_context'),
      'realtime': _sync('sync_pipeline/realtime_subscription'),
    };
    final service = units['service']!;
    final hooks = units['hooks']!;
    const counts = {
      'trigger': {'syncing': 1},
      'service': {
        'recoveringUncertainUpload': 1,
        'uploadingChanges': 1,
        'complete': 1,
      },
      'reporter': {'syncing': 1, 'syncingAttachments': 1},
      'hooks': {'complete': 1},
      'push': {'networkErrorWillRetry': 2, 'pendingRetry': 2},
    };
    for (final entry in counts.entries) {
      for (final count in entry.value.entries) {
        expect(
          _reasons(units[entry.key]!).where((e) => _reason(e, count.key)),
          hasLength(count.value),
          reason: '${entry.key}: ${count.key}',
        );
      }
    }
    for (final entry in {
      'recoveringPreviousUploads': 1,
      'uploadingChanges': 1,
      'downloadingChanges': 2,
    }.entries) {
      expect(
        _calls(service, 'setPhase').where(
          (c) =>
              c.operator?.lexeme == '.' &&
              _id(c.target, 'progress') &&
              c.argumentList.arguments.length == 1 &&
              _reason(c.argumentList.arguments.single, entry.key),
        ),
        hasLength(entry.value),
        reason: entry.key,
      );
    }
    expect(
      _reasons(service).where((e) => _id(e, 'pendingReason')),
      hasLength(2),
    );
    final pendingDeclaration = _nodes<VariableDeclaration>(
      service,
    ).singleWhere((v) => v.name.lexeme == 'pendingReason');
    expect(
      (pendingDeclaration.parent! as VariableDeclarationList).isFinal,
      isTrue,
    );
    final pending = pendingDeclaration.initializer as ConditionalExpression;
    final condition = pending.condition as PrefixExpression;
    expect(condition.operator.lexeme, '!');
    expect(_ref(condition.operand, 'pushResult', 'success'), isTrue);
    const references = {
      'service': [
        'localRepairRequired',
        'accountValidityCheckFailed',
        'accountWiped',
        'reauthenticationRequired',
        'aadUpgradePreparing',
        'encryptionUpgradePreparing',
        'pushFailed',
        'forceResyncFailed',
      ],
      'trigger': ['pendingDependencies', 'realtimePullFailed'],
      'migration': ['aadUpgradeBlocked', 'encryptionUpgradeBlocked'],
      'hooks': [
        'fullSyncFailed',
        'quarantinedItems',
        'encryptionUpgradePreparing',
      ],
    };
    for (final entry in references.entries) {
      for (final value in entry.value) {
        expect(
          _nodes<PrefixedIdentifier>(
            units[entry.key]!,
          ).where((p) => _reason(p, value)),
          isNotEmpty,
          reason: '${entry.key}: $value',
        );
      }
    }
    for (final unit in [service, hooks]) {
      expect(_calls(unit, 'writeDenialStatusReason'), isNotEmpty);
    }
    final denial = _sync('sync_types').declarations
        .whereType<FunctionDeclaration>()
        .singleWhere((f) => f.name.lexeme == 'writeDenialStatusReason');
    for (final value in ['subscriptionRequired', 'serverWriteDenied']) {
      expect(
        _nodes<PrefixedIdentifier>(denial).where((p) => _reason(p, value)),
        isNotEmpty,
      );
    }
    final phase = _nodes<MethodDeclaration>(
      units['reporter']!,
    ).singleWhere((m) => m.name.lexeme == 'setPhase');
    expect(
      phase.returnType,
      isA<NamedType>().having((t) => t.name.lexeme, 'name', 'void'),
    );
    final parameter =
        phase.parameters!.parameters.single as SimpleFormalParameter;
    expect(parameter.name!.lexeme, 'reason');
    final parameterType = parameter.type as NamedType;
    expect(parameterType.name.lexeme, 'SyncStatusReason');
    expect(parameterType.question, isNull);
    expect(parameterType.importPrefix, isNull);
    expect(parameterType.typeArguments, isNull);
    final selected = _nodes<VariableDeclaration>(hooks)
        .where(
          (v) =>
              v.name.lexeme == 'reason' &&
              v.initializer is ConditionalExpression,
        )
        .where(
          (v) => _repairCondition(
            (v.initializer as ConditionalExpression).condition,
          ),
        )
        .single;
    expect((selected.parent! as VariableDeclarationList).isFinal, isTrue);
    _expectReasonPriority(selected.initializer! as ConditionalExpression);
    // Both result and status retain the selection in their own lexical scopes.
    final resultBlock = selected.parent!.parent!.parent as Block;
    expect(_reasons(resultBlock).where((e) => _id(e, 'reason')), isNotEmpty);
    final statusSelection = _reasons(hooks)
        .whereType<ConditionalExpression>()
        .where((e) => _repairCondition(e.condition))
        .single;
    _expectReasonPriority(statusSelection);
    final pulls = [units['pull']!, units['pullContext']!];
    expect(
      pulls.expand(_reasons).where((e) => _reason(e, 'downloadingChanges')),
      hasLength(1),
    );
    for (final value in [
      'reauthenticationRequired',
      'accountWipeHandlingFailed',
      'accountWiped',
    ]) {
      expect(
        _reasons(units['realtime']!).where((e) => _reason(e, value)),
        isNotEmpty,
      );
    }
    _expectNoLegacyProse(units);
    for (final pull in pulls) {
      expect(
        _nodes<SimpleIdentifier>(
          pull,
        ).where((i) => i.name == 'formatDownloadProgressMessage'),
        isEmpty,
      );
      expect(
        _nodes<StringInterpolation>(pull).where(
          (s) =>
              s.elements.first is InterpolationString &&
              (s.elements.first as InterpolationString).value.startsWith(
                'Downloading ',
              ) &&
              s.elements.whereType<InterpolationExpression>().any(
                (e) => _id(e.expression, 'total'),
              ),
        ),
        isEmpty,
      );
    }
  });
}

void _expectNoLegacyProse(Map<String, CompilationUnit> units) {
  const progress = [
    'Syncing updates...',
    'Starting sync...',
    'Uploading changes...',
    'Downloading changes...',
    'Syncing attachments...',
    'Full sync required before retrying an uncertain upload',
    'Quick sync complete',
    'All synced',
    'Network error - will retry...',
  ];
  // The inventory says fourteen; the original assertion enumerates thirteen.
  // Preserve its entire list, including substring policies for longer messages.
  const errors = [
    'Account validity check failed',
    'ACCOUNT_WIPED:',
    'SYNC_REAUTHENTICATION_REQUIRED',
    'ACCOUNT_WIPE_HANDLER_FAILED',
    'SYNC_AAD_UPGRADE_PREPARING',
    'SERVER_WRITE_DENIED',
    'Sync AAD upgrade is preparing',
    'Sync encryption upgrade is preparing',
    'Sync AAD upgrade is active on another device',
    'Sync AAD upgrade could not be authorized',
    'Sync encryption upgrade is active on another device',
    'Sync encryption upgrade could not be authorized',
    'could not be applied',
  ];
  for (final entry in units.entries) {
    final forbidden = [
      ...progress,
      if ([
        'service',
        'migration',
        'trigger',
        'hooks',
        'realtime',
      ].contains(entry.key))
        ...errors,
    ];
    for (final text in _text(entry.value)) {
      for (final prose in forbidden) {
        expect(text, isNot(contains(prose)), reason: entry.key);
      }
    }
  }
}

void _expectReasonPriority(ConditionalExpression expression) {
  expect(_repairCondition(expression.condition), isTrue);
  expect(_reason(expression.thenExpression, 'localRepairRequired'), isTrue);
  final dependency = expression.elseExpression as ConditionalExpression;
  final condition = dependency.condition as BinaryExpression;
  expect(condition.operator.lexeme, '>');
  expect(
    _ref(condition.leftOperand, 'summary', 'deferredDependencyCount'),
    isTrue,
  );
  expect(
    condition.rightOperand,
    isA<IntegerLiteral>().having((i) => i.value, 'value', 0),
  );
  expect(_reason(dependency.thenExpression, 'pendingDependencies'), isTrue);
  expect(_reason(dependency.elseExpression, 'pendingRetry'), isTrue);
}

bool _repairCondition(Expression e) =>
    e is BinaryExpression &&
    e.operator.lexeme == '>' &&
    _id(e.leftOperand, 'repairRequiredCount') &&
    e.rightOperand is IntegerLiteral &&
    (e.rightOperand as IntegerLiteral).value == 0;
bool _id(AstNode? node, String name) =>
    node is SimpleIdentifier && node.name == name;
bool _ref(AstNode node, String prefix, String name) =>
    node is PrefixedIdentifier &&
    node.prefix.name == prefix &&
    node.identifier.name == name;
bool _reason(AstNode node, String name) => _ref(node, 'SyncStatusReason', name);
Iterable<Expression> _reasons(AstNode node) => _nodes<NamedExpression>(
  node,
).where((n) => n.name.label.name == 'reason').map((n) => n.expression);
Iterable<String> _text(AstNode node) => [
  ..._nodes<StringLiteral>(node).map((s) => s.stringValue).whereType<String>(),
  ..._nodes<InterpolationString>(node).map((s) => s.value),
];
Iterable<MethodInvocation> _calls(AstNode node, String name) =>
    _nodes<MethodInvocation>(node).where((c) => c.methodName.name == name);
CompilationUnit _sync(String name) => _unit('lib/services/sync/$name.dart');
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
