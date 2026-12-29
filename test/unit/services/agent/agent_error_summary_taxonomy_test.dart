// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/agent/agent_orchestrator_service.dart';
import 'package:unboundchat/services/agent/ocr/agent_ocr_engine.dart';

void main() {
  test(
    'error audit summary adds stable code without weakening safe projection',
    () {
      const codedError = AgentUiAnnotationException(
        'private model output',
        reason: AgentOcrFailureReason.parseFailed,
      );
      final coded = safeAgentErrorAuditSummaryForTesting(
        codedError,
        additionalFields: const {'unrelatedKey': 'private content'},
      );
      final codedFields = coded['safeFields'] as Map<String, dynamic>;

      expect(codedFields['errorType'], 'AgentUiAnnotationException');
      expect(codedFields['errorCode'], 'parse_failed');
      expect(codedFields, isNot(contains('unrelatedKey')));

      final plain = safeAgentErrorAuditSummaryForTesting(
        StateError('private model output'),
      );
      final plainFields = plain['safeFields'] as Map<String, dynamic>;
      expect(plainFields['errorType'], 'StateError');
      expect(plainFields, isNot(contains('errorCode')));
    },
  );
}
