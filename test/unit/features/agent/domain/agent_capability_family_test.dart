// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';

void main() {
  group('agentCapabilityFamilyForName', () {
    test('classifies each capability family by name prefix', () {
      expect(
        agentCapabilityFamilyForName('agent_workspace_read_file'),
        AgentCapabilityFamily.workspace,
      );
      expect(
        agentCapabilityFamilyForName('agent_project_list_files'),
        AgentCapabilityFamily.project,
      );
      expect(
        agentCapabilityFamilyForName('agent_connector_search_drive_metadata'),
        AgentCapabilityFamily.connector,
      );
      expect(
        agentCapabilityFamilyForName('agent_web_search'),
        AgentCapabilityFamily.web,
      );
      expect(
        agentCapabilityFamilyForName('agent_fetch_url'),
        AgentCapabilityFamily.web,
      );
      expect(
        agentCapabilityFamilyForName('agent_browser_open_page'),
        AgentCapabilityFamily.browser,
      );
      expect(
        agentCapabilityFamilyForName('agent_memory_remember'),
        AgentCapabilityFamily.memory,
      );
      expect(
        agentCapabilityFamilyForName('agent_ssh_exec'),
        AgentCapabilityFamily.ssh,
      );
    });

    test('unrecognized names fall back to core so they are never hidden', () {
      expect(
        agentCapabilityFamilyForName('agent_something_new'),
        AgentCapabilityFamily.core,
      );
      expect(
        agentCapabilityFamilyForName('totally_unknown'),
        AgentCapabilityFamily.core,
      );
    });

    test('definition.family delegates to the classifier', () {
      const definition = AgentCapabilityDefinition(
        name: 'agent_connector_list_gmail_inbox',
        description: 'x',
        parameters: {'type': 'object', 'properties': {}},
        requiredPermissionCategory:
            AgentPermissionCategory.connectorMetadataRead,
        purity: AgentCapabilityPurity.pureRead,
        costClass: AgentCapabilityCostClass.cheap,
      );
      expect(definition.family, AgentCapabilityFamily.connector);
    });
  });
}
