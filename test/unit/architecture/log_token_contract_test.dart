// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/utils/sensitive_data_redactor.dart';

// Dynamic state vocabularies elsewhere still have the runtime guard. The
// central builders are additionally reviewed here: adding a new dynamic input
// requires documenting its vocabulary instead of silently accepting prose.
const _reviewedDynamicInputs = <String, Set<String>>{
  'log_fields.dart::name': {'value.name'},
  // Throttle signatures contain two validated source-owned identifiers; the
  // complete signature passes the redactor before the historical 64-char bound.
  'log_fields.dart::throttleBucketValue': {
    "_boundedToken(signature.replaceAll(':', '_'))",
  },
  'log_fields.dart::failureReasonFields': {'diagnosis.reason'},
  'log_fields.dart::traceWriteFailureFields': {'phase', 'stage'},
  'log_fields.dart::asyncFailureFields': {
    'lifecycleState',
    'source',
    'operation',
  },
  'log_fields.dart::recoveryCheckpointFields': {
    '_recoveryStageToken(stage)',
    'enumToken(operation.name)',
  },
  'log_fields.dart::syncCheckpointFields': {'stage'},
  'log_fields.dart::settingsSnapshotFields': {
    'appLockMode',
    'themeMode',
    'planCohortValue(plan)',
  },
  'log_fields.dart::migrationRepairFields': {'tableName', 'check'},
  'log_fields.dart::migrationProgressFields': {'step'},
  'log_fields.dart::restoreValidationFields': {'check', 'tableName'},
  'log_fields.dart::apiProviderFailureFields': {
    'operation',
    'provider',
    'enumToken(dioExceptionType.name)',
  },
  'log_fields.dart::apiRequestFailureFields': {
    // TelemetryBreadcrumbNormalizer classifies host/path before this builder;
    // method comes from the request's fixed HTTP verb vocabulary.
    'method',
    'host',
    'path',
    'enumToken(dioExceptionType.name)',
  },
  'log_fields.dart::backupIsolateJournalFailureFields': {
    'enumToken(reason.name)',
  },
  'log_fields.dart::backupIsolateErrorFields': {
    'taskName',
    'phase',
    "supportErrorTypes.contains(errorRuntimeType) ? errorRuntimeType : 'ApplicationError'",
  },
  'log_fields.dart::toolArgumentRejectionFields': {
    "malformedJson ? 'malformed' : _jsonType(arguments)",
  },
  'log_fields.dart::downloadSaveFields': {'mode'},
  'app_logger.dart::_logStartup': {'Platform.operatingSystem', '_sessionId!'},
  'app_logger.dart::_logDeviceInfo': {'Platform.operatingSystem'},
  'app_logger.dart::_logLoggingMode': {'phase'},
  'app_logger.dart::_logAppVersion': {'packageInfo.version'},
  // exportAllApiKeys enumerates the three source-declared ApiProvider slots;
  // these are slot names, never credential values or user-defined providers.
  'app_logger.dart::_logApiKeyStatus': {"configuredProviders.join('_')"},
  'failure_diagnostics.dart::fields': {'reason', 'providerCode!'},
  'recovery_diagnostics.dart::traceProviderRebuild': {'provider'},
  'log_events_hermes_chat_action.dart::recordHermesChatActionEvent': {
    'operation',
    'reason',
  },
  // HermesLiveStopFlights passes one source literal per failure site:
  // binding_read, flight_deadline or leaf.
  'log_events_hermes_chat_action.dart::recordHermesLiveStopFailure': {'phase'},
};

// These render non-negative BigInt cursors, not exception or content strings.
const _sequenceFiles = {
  'lib/services/sync/sync_pipeline/cursor_manager.dart',
  'lib/services/sync/sync_pipeline/pull_pipeline.dart',
  'lib/services/sync/sync_pipeline/legacy_bootstrap_reconciler.dart',
  'lib/services/sync/sync_pipeline/pull_pipeline_context.dart',
  'lib/services/sync/sync_pipeline/pull_pipeline_folders.dart',
  'lib/services/sync/sync_pipeline/pull_pipeline_conversations.dart',
  'lib/services/sync/sync_pipeline/pull_pipeline_messages.dart',
};
const _sequenceArguments = {
  'seq.toString()',
  'currentCursor.changeSeq!.toString()',
  'horizon.toString()',
  'v2Window.lowerExclusive.toString()',
  'v2Window.upperInclusive.toString()',
};

class _Interpolation extends RecursiveAstVisitor<void> {
  bool found = false;

  @override
  void visitStringInterpolation(StringInterpolation node) {
    found = true;
    super.visitStringInterpolation(node);
  }
}

class _Tokens extends RecursiveAstVisitor<void> {
  _Tokens(this.path);
  final String path;
  final violations = <String>[];

  @override
  void visitMethodInvocation(MethodInvocation node) {
    if (node.target?.toSource() == 'LogValue' &&
        node.methodName.name == 'token') {
      check(node.argumentList.arguments.single);
    }
    super.visitMethodInvocation(node);
  }

  @override
  void visitInstanceCreationExpression(InstanceCreationExpression node) {
    if (node.constructorName.toSource() == 'LogValue.token') {
      check(node.argumentList.arguments.single);
    }
    super.visitInstanceCreationExpression(node);
  }

  void check(Expression argument) {
    final source = argument.toSource();
    AstNode? owner = argument;
    String? member;
    while (owner != null) {
      if (owner is FunctionDeclaration) {
        member = owner.name.lexeme;
        break;
      }
      if (owner is MethodDeclaration) {
        member = owner.name.lexeme;
        break;
      }
      if (owner is ConstructorDeclaration) {
        member = owner.name?.lexeme;
        break;
      }
      owner = owner.parent;
    }
    final reviewed =
        _reviewedDynamicInputs['${path.split('/').last}::$member'] ??
        const <String>{};
    final interpolation = _Interpolation();
    argument.accept(interpolation);
    // This expression interpolates an integer status class, never caller text.
    final numericStatusClass =
        path == 'lib/services/byoc/boot_pairing_log.dart' &&
        member == 'bootPairingLog' &&
        source == r"status == null ? 'unknown' : '${status ~/ 100}xx'";
    if (argument is SimpleStringLiteral) {
      final match = RegExp(
        r'^[A-Za-z0-9_.\-]{1,64}$',
      ).firstMatch(argument.value);
      if (match == null ||
          match.end != argument.value.length ||
          SensitiveDataRedactor.redact(argument.value) != argument.value) {
        violations.add('$path: invalid literal $source');
      }
    } else if ((interpolation.found && !numericStatusClass) ||
        source.contains('.message') ||
        (source.contains('.toString(') &&
            !(_sequenceFiles.contains(path) &&
                _sequenceArguments.contains(source))) ||
        (path.startsWith('lib/services/logging/') &&
            argument is! SwitchExpression &&
            !reviewed.contains(source))) {
      violations.add('$path: unreviewed token $source');
    }
  }
}

void main() {
  test(
    'scanner rejects prose, interpolation and unreviewed dynamic tokens',
    () {
      final visitor = _Tokens('lib/services/logging/fixture.dart');
      parseString(
        content: r'''
void sample(String message) {
  LogValue.token('private prose');
  LogValue.token('private_$message');
  LogValue.token(message);
  LogValue.token(phase);
  LogValue.token(error.message);
  LogValue.token(error.toString());
  LogValue.token(condition ? 'private_$message' : 'fixed_code');
  LogValue.token(switch (state) { _ => 'private_$message' });
  LogValue.token('fixed_code');
  LogValue.token('appleSignIn');
  LogValue.token('BAD_STATE');
  LogValue.name(state);
}
''',
      ).unit.accept(visitor);
      expect(visitor.violations, hasLength(8));
    },
  );

  test(
    'scanner accepts dotted labels but rejects secrets and unsafe tokens',
    () {
      final visitor = _Tokens('lib/services/logging/fixture.dart');
      parseString(
        content:
            '''
void sample() {
  LogValue.token('');
  LogValue.token('has.dot');
  LogValue.token('vendor/model');
  LogValue.token('has-dash');
  LogValue.token('1.5.90');
  LogValue.token('sk-project-key');
  LogValue.token('café');
  LogValue.token('${'A' * 65}');
  LogValue.token('${'A' * 64}');
}
''',
      ).unit.accept(visitor);
      expect(visitor.violations, hasLength(5));
      expect(visitor.violations, isNot(contains(contains('has.dot'))));
      expect(visitor.violations, contains(contains('sk-project-key')));
    },
  );

  test(
    'production token calls use bounded literals or reviewed vocabularies',
    () {
      final violations = <String>[];
      for (final file
          in Directory('lib')
              .listSync(recursive: true)
              .whereType<File>()
              .where((file) => file.path.endsWith('.dart'))) {
        final visitor = _Tokens(file.path);
        parseString(
          content: file.readAsStringSync(),
          path: file.path,
        ).unit.accept(visitor);
        violations.addAll(visitor.violations);
      }
      expect(violations, isEmpty, reason: violations.join('\n'));
    },
  );
}
