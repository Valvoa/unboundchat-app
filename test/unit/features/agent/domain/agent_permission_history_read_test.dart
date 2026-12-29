// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';

void main() {
  group('historyRead permission category', () {
    test('is a registered category', () {
      expect(
        AgentPermissionCategory.values,
        contains(AgentPermissionCategory.historyRead),
      );
    });

    test('has a stable snake_case wire name that round-trips', () {
      expect(AgentPermissionCategory.historyRead.jsonName, 'history_read');
      expect(
        agentPermissionCategoryFromJson('history_read'),
        AgentPermissionCategory.historyRead,
      );
    });

    test('is allow-by-default (reads the user\'s own local data)', () {
      expect(AgentPermissionCategory.historyRead.allowsByDefault, isTrue);
      expect(
        const AgentPermissionState().decisionFor(
          AgentPermissionCategory.historyRead,
        ),
        AgentPermissionDecision.allow,
      );
    });

    test('fails closed for a post-v1 category in legacy metadata', () {
      // A version-1 permission blob cannot carry a decision for a category
      // introduced later, so the entire permission state becomes ask-first.
      final state = AgentPermissionState.fromRunMetadata({
        agentPermissionsMetadataKey: {
          'version': 1,
          'denials': ['history_read'],
        },
      });
      expect(
        state.denials,
        isNot(contains(AgentPermissionCategory.historyRead)),
      );
      expect(
        state.decisionFor(AgentPermissionCategory.historyRead),
        AgentPermissionDecision.needsConfirmation,
      );
    });
  });
}
