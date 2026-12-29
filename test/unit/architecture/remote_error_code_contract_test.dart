// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:analyzer/dart/analysis/results.dart';
import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:flutter_test/flutter_test.dart';

ParseStringResult _read(String path) =>
    parseString(content: File(path).readAsStringSync(), path: path);

Iterable<T> _nodes<T extends AstNode>(AstNode root) sync* {
  if (root is T) yield root;
  for (final child in root.childEntities.whereType<AstNode>()) {
    yield* _nodes<T>(child);
  }
}

Map<String, String> _constants(CompilationUnit unit, String className) {
  final owner = unit.declarations.whereType<ClassDeclaration>().singleWhere(
    (node) => node.namePart.typeName.lexeme == className,
  );
  return {
    for (final field in owner.body.members.whereType<FieldDeclaration>())
      if (field.isStatic && field.fields.isConst)
        for (final item in field.fields.variables)
          item.name.lexeme: (item.initializer! as StringLiteral).stringValue!,
  };
}

Iterable<Expression> _outputs(FunctionBody body) sync* {
  if (body is ExpressionFunctionBody) {
    yield body.expression;
  } else if (body is BlockFunctionBody) {
    for (final statement in _nodes<ReturnStatement>(body)) {
      if (statement.expression case final value?) yield value;
    }
  }
}

Iterable<Expression> _leaves(Expression expression) sync* {
  switch (expression) {
    case ConditionalExpression(:final thenExpression, :final elseExpression):
      yield* _leaves(thenExpression);
      yield* _leaves(elseExpression);
    case SwitchExpression(:final cases):
      for (final arm in cases) {
        yield* _leaves(arm.expression);
      }
    case ParenthesizedExpression(:final expression):
      yield* _leaves(expression);
    default:
      yield expression;
  }
}

const _ocrPath = 'lib/services/agent/ocr/agent_ocr_engine.dart';
const _toolArgumentsPath =
    'lib/services/logging/log_events/agent_tool_argument_events.dart';
const _capabilityKernelPath = 'lib/services/agent/agent_capability_kernel.dart';
const _legalLauncherPath = 'lib/shared/utils/legal_document_launcher.dart';
const _encryptionPath = 'lib/core/database/database_encryption.dart';
const _schedulePath =
    'lib/services/agent/runtime/schedule/schedule_diagnostics.dart';
const _logFieldsPath = 'lib/services/logging/log_fields.dart';
const _syncTypesPath = 'lib/services/sync/sync_types.dart';
const _downloadBatchPath =
    'lib/services/sync/attachment_sync_download_batch.dart';

// These getters delegate or read runtime state. Review the source whenever
// this list changes.
const _unresolvedOwners = <(String, String), int>{
  (
    'lib/core/database/database.g.dart',
    '\$\$AgentLearningJobsTableAnnotationComposer',
  ): 1,
  (
    'lib/core/database/database.g.dart',
    '\$\$AgentLearningJobsTableFilterComposer',
  ): 1,
  (
    'lib/core/database/database.g.dart',
    '\$\$AgentLearningJobsTableOrderingComposer',
  ): 1,
  ('lib/core/database/database.g.dart', '\$AgentLearningJobsTable'): 1,
  ('lib/core/database/tables_agent_runtime_v2.dart', 'AgentLearningJobs'): 1,
  ('lib/core/errors/exceptions.dart', 'HermesSendAdmissionException'): 1,
  ('lib/core/local_data/account_deletion.dart', 'AccountDeletionException'): 1,
  ('lib/core/storage/private_file_store.dart', 'PrivateFileException'): 1,
  (
    'lib/features/hermes/hermes_chat_lifecycle.dart',
    'HermesConversationDeleteUnavailable',
  ): 1,
  (
    'lib/features/workspace/domain/workspace_file_store.dart',
    'WorkspaceException',
  ): 1,
  (
    'lib/services/agent/agent_run_notification_service.dart',
    '_NotificationInitializationFailure',
  ): 1,
  (
    'lib/services/agent/agent_run_notification_service.dart',
    '_NotificationInitializationTimeout',
  ): 1,
  (
    'lib/services/agent/browser/android_browser_action_channel.dart',
    'BrowserNativeException',
  ): 1,
  (
    'lib/services/agent/browser/browser_upload_transport.dart',
    'BrowserUploadException',
  ): 1,
  (
    'lib/services/agent/runtime/learning/learning_coordinator_impl.dart',
    'LearningActionException',
  ): 1,
  (
    'lib/services/agent/runtime/loop/model_call_runner.dart',
    'ModelCallFailure',
  ): 1,
  (
    'lib/services/agent/runtime/migration/runtime_v2_data_migrator.dart',
    '_LegacyMemoryMigrationException',
  ): 1,
  (
    'lib/services/agent/runtime/migration/runtime_v2_data_migrator.dart',
    '_MemoryMigrationFailure',
  ): 1,
  (
    'lib/services/agent/runtime/schedule/schedule_diagnostics.dart',
    'ScheduleOperationFailure',
  ): 1,
  ('lib/services/backup/backup_models.dart', 'BackupException'): 1,
  ('lib/services/byoc/boot_admission.dart', 'BootAdmissionException'): 1,
  ('lib/services/byoc/byoc_models.dart', 'ByocException'): 3,
  (
    'lib/services/local_data/startup_wait_controller.dart',
    'StartupWaitController',
  ): 2,
  ('lib/services/logging/failure_diagnostics.dart', 'FailureDiagnostic'): 1,
  ('lib/services/mcp/mcp_http_client.dart', 'McpException'): 1,
  (
    'lib/services/sync/attachment_download_failure.dart',
    'AttachmentDownloadFailure',
  ): 1,
  (
    'lib/services/sync/attachment_sync_download_batch.dart',
    'AttachmentSyncDownloadBatch',
  ): 1, // The attachment sync boundary projects stored cursor codes.
  ('lib/services/sync/attachment_sync_result.dart', 'AttachmentSyncFailure'): 1,
  ('lib/services/sync/sync_types.dart', 'SyncReasonException'): 2,
  ('lib/services/sync/sync_types.dart', 'SyncStateError'): 1,
  (
    'lib/shared/providers/account_checkout_provider.dart',
    'AccountCheckoutUnavailable',
  ): 1,
};

String _site(String path, ParseStringResult parsed, AstNode node) =>
    '$path:${parsed.lineInfo.getLocation(node.offset).lineNumber}';

String _owner(AstNode node) => switch (node
    .thisOrAncestorOfType<CompilationUnitMember>()) {
  ClassDeclaration(:final namePart) => namePart.typeName.lexeme,
  EnumDeclaration(:final namePart) => namePart.typeName.lexeme,
  MixinDeclaration(:final name) => name.lexeme,
  ExtensionDeclaration(:final name) => name?.lexeme ?? '<unnamed extension>',
  ExtensionTypeDeclaration(:final primaryConstructor) =>
    primaryConstructor.typeName.lexeme,
  _ => '<top level>',
};

String? _code(Expression? expression, Map<String, Map<String, String>> codes) =>
    switch (expression) {
      StringLiteral(:final stringValue) => stringValue,
      PrefixedIdentifier(:final prefix, :final identifier) =>
        codes[prefix.name]?[identifier.name],
      _ => null,
    };

void main() {
  test('the logger admits the reviewed source error vocabulary', () {
    const registryPath = 'lib/core/errors/exceptions.dart';
    const faultPath = 'lib/services/agent/trace/agent_tool_fault.dart';
    const projectionPath = 'lib/services/logging/failure_diagnosis.dart';

    final registry = _constants(_read(registryPath).unit, 'AppErrorCode');
    final faults = _constants(_read(faultPath).unit, 'AgentFaultCode');
    final codes = {'AppErrorCode': registry, 'AgentFaultCode': faults};
    final reviewed = <String, String>{};
    final problems = <String>[];
    final unresolved = <(String, String), List<String>>{};

    void recordOpaque(String path, AstNode producer, String location) {
      (unresolved[(path, _owner(producer))] ??= []).add(location);
    }

    void record(String? code, String site) {
      if (code == null) {
        problems.add('$site unresolved code producer');
      } else {
        reviewed.putIfAbsent(code, () => site);
      }
    }

    void recordEnum(String path, ParseStringResult parsed, String name) {
      final reason = parsed.unit.declarations
          .whereType<EnumDeclaration>()
          .singleWhere((node) => node.namePart.typeName.lexeme == name);
      for (final constant in reason.body.constants) {
        final token = constant.arguments?.argumentList.arguments.singleOrNull;
        record(_code(token, codes), _site(path, parsed, constant));
      }
    }

    recordEnum(
      _encryptionPath,
      _read(_encryptionPath),
      'DatabaseEncryptionReason',
    );

    final paths =
        Directory('lib')
            .listSync(recursive: true)
            .whereType<File>()
            .map((file) => file.path.replaceAll(r'\', '/'))
            .where((path) => path.endsWith('.dart'))
            .toList()
          ..sort();
    for (final path in paths) {
      final content = File(path).readAsStringSync();
      // Every candidate contains one of these identifiers or map keys.
      if (!const [
            'errorCode',
            'AppErrorCode',
            'AgentFaultCode',
            'scheduleErrorCode',
          ].any(content.contains) &&
          path != _syncTypesPath &&
          path != _toolArgumentsPath &&
          path != _capabilityKernelPath) {
        continue;
      }
      final parsed = parseString(content: content, path: path);
      String site(AstNode node) => _site(path, parsed, node);

      if (path == _ocrPath) {
        recordEnum(path, parsed, 'AgentOcrFailureReason');
      }
      if (path == _toolArgumentsPath) {
        final rawRejection = parsed.unit.declarations
            .whereType<FunctionDeclaration>()
            .singleWhere(
              (node) => node.name.lexeme == 'logRawToolArgumentRejection',
            );
        final code = rawRejection.functionExpression.parameters!.parameters
            .whereType<DefaultFormalParameter>()
            .singleWhere((parameter) => parameter.name?.lexeme == 'code');
        record(_code(code.defaultValue, codes), site(code));
      }
      if (path == _toolArgumentsPath || path == _capabilityKernelPath) {
        for (final call in _nodes<MethodInvocation>(parsed.unit)) {
          final argumentName = switch ((
            call.target?.toSource(),
            call.methodName.name,
          )) {
            (null, 'toolArgumentRejectionFields') => 'rejectionCode',
            ('ToolArgumentLogScope', 'rejected') => 'code',
            _ => null,
          };
          if (argumentName == null) continue;
          for (final argument
              in call.argumentList.arguments.whereType<NamedExpression>()) {
            if (argument.name.label.name == argumentName &&
                argument.expression is StringLiteral) {
              record(_code(argument.expression, codes), site(argument));
            }
          }
        }
      }

      void recordOutputs(
        AstNode producer,
        Iterable<Expression> outputs, {
        bool getter = false,
        Set<String> delegates = const {},
      }) {
        final leaves = outputs.expand(_leaves).toList();
        if (leaves.isEmpty) {
          final location = site(producer);
          if (getter) {
            recordOpaque(path, producer, location);
          } else {
            problems.add('$location code producer has no return value');
          }
        }
        for (final leaf in leaves) {
          final code = _code(leaf, codes);
          if (delegates.contains(leaf.toSource())) continue;
          if (code != null) {
            record(code, site(leaf));
          } else if (getter) {
            recordOpaque(path, producer, site(leaf));
          } else {
            record(null, site(leaf));
          }
        }
      }

      for (final method in _nodes<MethodDeclaration>(parsed.unit)) {
        if (!method.isGetter || method.body is EmptyFunctionBody) continue;
        if (method.name.lexeme == 'errorCode') {
          final owner = method.thisOrAncestorOfType<ClassDeclaration>();
          final delegates = switch (path) {
            _ocrPath
                when owner != null &&
                    owner.body.members.whereType<FieldDeclaration>().any(
                      (field) =>
                          field.fields.type?.toSource() ==
                              'AgentOcrFailureReason' &&
                          field.fields.variables.any(
                            (variable) => variable.name.lexeme == 'reason',
                          ),
                    ) =>
              const {'reason.code'},
            // Only the two assigned outcomes reach the constructor. The
            // initial unconfirmed outcome is used by the UI feedback.
            _legalLauncherPath
                when _owner(method) == '_LegalDocumentLaunchException' =>
              const {"'legal_launch_unconfirmed'"},
            _ => const <String>{},
          };
          recordOutputs(
            method,
            _outputs(method.body),
            getter: true,
            delegates: delegates,
          );
        } else if (path == _syncTypesPath && method.name.lexeme == 'code') {
          recordOutputs(method, _outputs(method.body));
        }
      }
      for (final field in _nodes<FieldDeclaration>(parsed.unit)) {
        if (!field.metadata.any((node) => node.name.name == 'override')) {
          continue;
        }
        for (final variable in field.fields.variables) {
          if (variable.name.lexeme != 'errorCode') continue;
          recordOutputs(variable, [?variable.initializer], getter: true);
        }
      }
      for (final function
          in parsed.unit.declarations.whereType<FunctionDeclaration>()) {
        final body = function.functionExpression.body;
        final delegates = switch ((path, function.name.lexeme)) {
          (_logFieldsPath, 'stableDiagnosticErrorCode') => const {
            'errorCode',
            'unknownDiagnosticErrorCode(category)',
          },
          (_logFieldsPath, 'unknownDiagnosticErrorCode') => const <String>{},
          (_schedulePath, 'scheduleErrorCode') => const {
            'cause.errorCode',
            'scheduleFileErrorCode(cause, windows: Platform.isWindows)',
            'diagnoseFailure(cause, fallbackCode: AppErrorCode.agentCronFailureUnclassified).code',
          },
          (_schedulePath, 'scheduleFileErrorCode') => const <String>{},
          _ => null,
        };
        if (delegates != null) {
          recordOutputs(function, _outputs(body), delegates: delegates);
        } else if (function.isGetter && function.name.lexeme == 'errorCode') {
          recordOutputs(function, _outputs(body), getter: true);
        }
      }
      for (final field in _nodes<MapLiteralEntry>(parsed.unit)) {
        if (field.key case StringLiteral(stringValue: 'errorCode')) {
          if (field.value case MethodInvocation(
            target: SimpleIdentifier(name: 'LogValue'),
            methodName: SimpleIdentifier(name: 'errorCode'),
            :final argumentList,
          )) {
            final argument = argumentList.arguments.single;
            if (argument is StringLiteral) recordOutputs(field, [argument]);
          }
        }
      }
      if (path == _downloadBatchPath) {
        for (final call in _nodes<MethodInvocation>(parsed.unit)) {
          if (call.methodName.name != 'AttachmentDownloadFailure') continue;
          final code = call.argumentList.arguments.first;
          if (code is BinaryExpression && code.operator.lexeme == '??') {
            recordOpaque(path, call, site(code));
          }
        }
      }
      for (final node in _nodes<PrefixedIdentifier>(parsed.unit)) {
        if (node.thisOrAncestorOfType<VariableDeclaration>()?.name.lexeme ==
            'reviewedRemoteErrorCodes') {
          continue;
        }
        final owner = codes[node.prefix.name];
        if (owner == null) continue;
        // The tool fault wire helper validates against its own constants.
        if (node.prefix.name == 'AgentFaultCode' &&
            node.identifier.name == 'wireValue') {
          continue;
        }
        record(owner[node.identifier.name], site(node));
      }
    }

    final projection = _read(projectionPath);
    final declaration = _nodes<VariableDeclaration>(projection.unit)
        .where((node) => node.name.lexeme == 'reviewedRemoteErrorCodes')
        .singleOrNull;
    expect(
      declaration?.initializer,
      isA<SetOrMapLiteral>(),
      reason: '$projectionPath:1 missing closed code set',
    );
    final literal = declaration!.initializer! as SetOrMapLiteral;
    final admitted = <String>{};
    for (final element in literal.elements) {
      final code = element is Expression ? _code(element, codes) : null;
      expect(
        code,
        isNotNull,
        reason:
            '${_site(projectionPath, projection, element)} unresolved admitted code',
      );
      admitted.add(code!);
    }

    expect(faults['unknown'], 'unknown');
    reviewed.putIfAbsent(faults['unknown']!, () => '$faultPath:149');
    final failures = [
      ...problems,
      ...reviewed.entries
          .where((entry) => !admitted.contains(entry.key))
          .map((entry) => '${entry.value} emits ${entry.key}'),
      for (final MapEntry(:key, :value) in unresolved.entries)
        for (final location in value.skip(_unresolvedOwners[key] ?? 0))
          '$location unresolved errorCode in $key',
    ];
    if (failures.isNotEmpty) fail(failures.join('\n'));
    expect(
      unresolved.map((key, sites) => MapEntry(key, sites.length)),
      _unresolvedOwners,
    );
    expect(admitted, unorderedEquals(reviewed.keys));
  });
}
