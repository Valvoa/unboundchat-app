// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/agent/domain/agent_capability_audit.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';

void main() {
  group('AgentCapabilityAudit', () {
    test('summarizes arguments without retaining raw sensitive values', () {
      final summary = AgentCapabilityAudit.inputSummary(
        capabilityName: 'agent_web_search',
        category: AgentPermissionCategory.webSearch,
        permissionDecision: AgentPermissionDecision.allow,
        arguments: {
          'query': 'private search text',
          'url': 'https://example.com/path?token=secret-token',
          'api_token': 'sk-test-secret',
        },
      );

      final encoded = jsonEncode(summary);

      expect(encoded, contains('argumentKeys'));
      expect(encoded, contains('query'));
      expect(encoded, contains('byteCount'));
      expect(encoded, isNot(contains('private search text')));
      expect(encoded, isNot(contains('https://example.com')));
      expect(encoded, isNot(contains('secret-token')));
      expect(encoded, isNot(contains('sk-test-secret')));
    });

    test('counts undeclared and nested argument names without listing', () {
      final summary = AgentCapabilityAudit.inputSummary(
        capabilityName: 'agent_mcp_call',
        category: AgentPermissionCategory.mcpToolCall,
        permissionDecision: AgentPermissionDecision.allow,
        arguments: {
          'arguments': {'secret_project_name': 1},
          'custom_key': 'x',
        },
      );

      final encoded = jsonEncode(summary);
      final arguments = summary['arguments'] as Map<String, dynamic>;
      final fields = arguments['fields'] as Map<String, dynamic>;

      expect(encoded, isNot(contains('secret_project_name')));
      expect(encoded, isNot(contains('custom_key')));
      expect(summary['argumentKeys'], ['arguments']);
      expect(summary['argumentCount'], 2);
      expect(arguments['keyCount'], 2);
      expect(fields['arguments'], containsPair('keyCount', 1));
    });

    test('summarizes results without retaining raw content or URLs', () {
      final summary = AgentCapabilityAudit.outputSummary(
        capabilityName: 'agent_fetch_url',
        category: AgentPermissionCategory.urlFetch,
        permissionDecision: AgentPermissionDecision.allow,
        status: AgentRunStepStatus.completed,
        result: {
          'url': 'https://example.com/report?token=secret-token',
          'content': 'sensitive extracted file text',
          'results': [
            {'title': 'raw title', 'snippet': 'raw snippet'},
          ],
        },
      );

      final encoded = jsonEncode(summary);

      expect(encoded, contains('resultKeys'));
      expect(encoded, contains('content'));
      expect(encoded, contains('itemCount'));
      expect(encoded, isNot(contains('sensitive extracted file text')));
      expect(encoded, isNot(contains('https://example.com')));
      expect(encoded, isNot(contains('secret-token')));
      expect(encoded, isNot(contains('raw snippet')));
    });

    test('keeps only scalar external action protocol fields', () {
      final summary = AgentCapabilityAudit.outputSummary(
        capabilityName: 'agent_external_action_draft',
        category: AgentPermissionCategory.connectorExternalWrite,
        permissionDecision: AgentPermissionDecision.allow,
        status: AgentRunStepStatus.completed,
        result: {
          'action_type': 'email_send',
          'draft_status': 'pending',
          'risk_level': 'high',
          'expires_in_seconds': 300,
          'operation_binding_hash': 'a' * 64,
          'confirmation_token': 'confirmation-token',
          'recipient_email': 'person@example.com',
          'provider_item_id': 'raw-drive-file-id',
          'target_summary': 'person@example.com',
          'sanitized_payload_summary': 'Send full private body',
        },
      );

      final encoded = jsonEncode(summary);

      expect(encoded, contains('email_send'));
      expect(encoded, contains('pending'));
      expect(encoded, contains('high'));
      expect(encoded, contains('expires_in_seconds'));
      expect(encoded, isNot(contains('person@example.com')));
      expect(encoded, isNot(contains('Send full private body')));
      expect(encoded, isNot(contains('confirmation-token')));
      expect(encoded, isNot(contains('raw-drive-file-id')));
      expect(encoded, isNot(contains('aaaaaaaaaaaaaaaa')));
    });

    test('browser submit audit omits labels values queries and tokens', () {
      final summary = AgentCapabilityAudit.outputSummary(
        capabilityName: 'agent_browser_draft_submit',
        category: AgentPermissionCategory.browserSubmit,
        permissionDecision: AgentPermissionDecision.allow,
        status: AgentRunStepStatus.completed,
        result: {
          'status': 'pending_confirmation',
          'action_type': 'payment_submit',
          'risk_level': 'critical',
          'draft_status': 'pending',
          'browser_draft_id': 'browser-draft-1',
          'target_element_id': 'pay-button',
          'form_field_count': 4,
          'sensitive_field_count': 2,
          'current_value_count': 3,
          'confirmation_token': 'confirmation-token',
          'operation_binding_hash': 'a' * 64,
          'target_summary': 'Pay now',
          'url': 'https://example.com/checkout?token=secret',
          'form_values': {'email': 'private@example.com'},
        },
      );

      final encoded = jsonEncode(summary);
      final safeFields = summary['safeResultFields'] as Map<String, dynamic>;

      expect(safeFields['action_type'], 'payment_submit');
      expect(safeFields['risk_level'], 'critical');
      expect(safeFields['form_field_count'], 4);
      expect(safeFields['target_element_id'], 'pay-button');
      expect(encoded, isNot(contains('Pay now')));
      expect(encoded, isNot(contains('private@example.com')));
      expect(encoded, isNot(contains('confirmation-token')));
      expect(encoded, isNot(contains('secret')));
      expect(encoded, isNot(contains('aaaaaaaaaaaaaaaa')));
    });

    test('browser recovery audit keeps taxonomy without raw page values', () {
      final summary = AgentCapabilityAudit.outputSummary(
        capabilityName: 'agent_browser_follow_link',
        category: AgentPermissionCategory.browserInteract,
        permissionDecision: AgentPermissionDecision.allow,
        status: AgentRunStepStatus.failed,
        result: {
          'status': 'stopped',
          'error_type': 'captcha_required',
          'browser_recovery_status': 'pending',
          'browser_recovery_reason': 'captcha_required',
          'browser_recovery_action': 'open_browser',
          'host': 'example.com',
          'path': '/account',
          'target_count': 3,
          'browser_recovery': {
            'status': 'pending',
            'reason': 'captcha_required',
            'action': 'open_browser',
            'page_text': 'CAPTCHA private page text',
            'fallback_url': 'https://example.com/account?token=secret',
          },
          'form_values': {'password': 'secret-password'},
        },
      );

      final encoded = jsonEncode(summary);
      final safeFields = summary['safeResultFields'] as Map<String, dynamic>;

      expect(safeFields['browser_recovery_status'], 'pending');
      expect(safeFields['browser_recovery_reason'], 'captcha_required');
      expect(safeFields['browser_recovery_action'], 'open_browser');
      expect(safeFields['host'], 'example.com');
      expect(safeFields['path'], '/account');
      expect(safeFields['target_count'], 3);
      expect(encoded, isNot(contains('CAPTCHA private page text')));
      expect(encoded, isNot(contains('secret-password')));
      expect(encoded, isNot(contains('token=secret')));
    });

    test('UI annotation audit keeps counts without labels or issue text', () {
      final summary = AgentCapabilityAudit.outputSummary(
        capabilityName: 'agent_workspace_annotate_ui_screenshot',
        category: AgentPermissionCategory.ocrImageExtraction,
        permissionDecision: AgentPermissionDecision.allow,
        status: AgentRunStepStatus.completed,
        categories: const [
          AgentPermissionCategory.ocrImageExtraction,
          AgentPermissionCategory.workspaceContentRead,
        ],
        result: {
          'ui_annotation_status': 'annotated',
          'element_count': 1,
          'issue_count': 1,
          'coordinate_count': 1,
          'coordinate_status': 'partial',
          'max_elements': 20,
          'max_issues': 10,
          'elements': [
            {
              'id': 'private_button',
              'label': 'PRIVATE_VISIBLE_UI_LABEL',
              'bounds': {'x': 0.1, 'y': 0.2, 'width': 0.3, 'height': 0.1},
            },
          ],
          'issues': [
            {
              'id': 'issue_1',
              'summary': 'PRIVATE_UI_ISSUE_SUMMARY',
              'recommendation': 'PRIVATE_UI_FIX_TEXT',
            },
          ],
          'image_base64': 'cHJpdmF0ZS1pbWFnZQ==',
          'file_path': r'C:\Users\example\screen.png',
        },
      );

      final encoded = jsonEncode(summary);
      final safeFields = summary['safeResultFields'] as Map<String, dynamic>;

      expect(safeFields['ui_annotation_status'], 'annotated');
      expect(safeFields['element_count'], 1);
      expect(safeFields['issue_count'], 1);
      expect(safeFields['coordinate_count'], 1);
      expect(safeFields['coordinate_status'], 'partial');
      expect(safeFields['max_elements'], 20);
      expect(safeFields['max_issues'], 10);
      for (final sensitive in const [
        'PRIVATE_VISIBLE_UI_LABEL',
        'PRIVATE_UI_ISSUE_SUMMARY',
        'PRIVATE_UI_FIX_TEXT',
        'cHJpdmF0ZS1pbWFnZQ==',
        r'C:\Users\example',
      ]) {
        expect(encoded, isNot(contains(sensitive)));
      }
    });

    test(
      'summarizes connector body and attachment metadata without values',
      () {
        final summary = AgentCapabilityAudit.outputSummary(
          capabilityName: 'agent_connector_fetch_content',
          category: AgentPermissionCategory.connectorContentRead,
          permissionDecision: AgentPermissionDecision.allow,
          status: AgentRunStepStatus.completed,
          result: {
            'provider': 'gmail',
            'item_kind': 'thread',
            'content_kind': 'mail_thread',
            'content': 'private Gmail body text',
            'message_count': 2,
            'attachment_count': 1,
            'returned_attachment_count': 1,
            'attachments': [
              {
                'file_name': 'private-plan.pdf',
                'mime_type': 'application/pdf',
                'size_bytes': 1234,
                'attachment_id': 'raw-attachment-id',
              },
            ],
          },
        );

        final encoded = jsonEncode(summary);

        expect(encoded, contains('attachment_count'));
        expect(encoded, contains('returned_attachment_count'));
        expect(encoded, contains('itemCount'));
        expect(encoded, isNot(contains('private Gmail body text')));
        expect(encoded, isNot(contains('private-plan.pdf')));
        expect(encoded, isNot(contains('application/pdf')));
        expect(encoded, isNot(contains('raw-attachment-id')));
      },
    );

    test('adds sanitized file operation summaries and recovery hints', () {
      final input = AgentCapabilityAudit.inputSummary(
        capabilityName: 'agent_project_write_text_file',
        category: AgentPermissionCategory.projectVaultWrite,
        permissionDecision: AgentPermissionDecision.allow,
        arguments: {
          'file_name': r'C:\Users\example\private-plan.md',
          'content': 'private project file body',
          'mode': 'overwrite',
          'expected_revision': 4,
        },
      );
      final output = AgentCapabilityAudit.outputSummary(
        capabilityName: 'agent_project_write_text_file',
        category: AgentPermissionCategory.projectVaultWrite,
        permissionDecision: AgentPermissionDecision.allow,
        status: AgentRunStepStatus.failed,
        result: {
          'status': 'failed',
          'error_type': 'revision_conflict',
          'error': 'Project file revision changed.',
        },
      );

      final inputOperation = input['fileOperation'] as Map<String, dynamic>;
      final outputOperation = output['fileOperation'] as Map<String, dynamic>;
      final encoded = jsonEncode([input, output]);

      expect(inputOperation['operation_kind'], 'write');
      expect(inputOperation['scope'], 'project');
      expect(inputOperation['file_name'], 'private-plan.md');
      expect(inputOperation['mode'], 'overwrite');
      expect(inputOperation['expected_revision'], 4);
      expect(outputOperation['error_type'], 'revision_conflict');
      expect(outputOperation['recovery_hint_key'], 'revision_conflict');
      expect(encoded, isNot(contains(r'C:\Users')));
      expect(encoded, isNot(contains('private project file body')));
    });

    test(
      'summarizes table transform file operation without raw row values',
      () {
        final input = AgentCapabilityAudit.inputSummary(
          capabilityName: 'agent_workspace_transform_table',
          category: AgentPermissionCategory.workspaceArtifactWrite,
          permissionDecision: AgentPermissionDecision.allow,
          categories: const [
            AgentPermissionCategory.workspaceContentRead,
            AgentPermissionCategory.workspaceArtifactWrite,
          ],
          arguments: {
            'file_name': r'C:\Users\example\private-source.csv',
            'output_file_name': r'..\private-output.csv',
            'filters': [
              {
                'column': 'name',
                'op': 'eq',
                'value': 'PRIVATE_ROW_VALUE_SHOULD_NOT_PERSIST',
              },
            ],
          },
        );
        final output = AgentCapabilityAudit.outputSummary(
          capabilityName: 'agent_workspace_transform_table',
          category: AgentPermissionCategory.workspaceArtifactWrite,
          permissionDecision: AgentPermissionDecision.allow,
          status: AgentRunStepStatus.completed,
          categories: const [
            AgentPermissionCategory.workspaceContentRead,
            AgentPermissionCategory.workspaceArtifactWrite,
          ],
          result: {
            'source_file_name': 'private-source.csv',
            'target_file_name': 'private-output.csv',
            'source_row_count': 10,
            'output_row_count': 2,
            'operation_count': 1,
            'preview': [
              {'name': 'PRIVATE_ROW_VALUE_SHOULD_NOT_PERSIST'},
            ],
          },
        );

        final inputOperation = input['fileOperation'] as Map<String, dynamic>;
        final outputOperation = output['fileOperation'] as Map<String, dynamic>;
        final encoded = jsonEncode([input, output]);

        expect(inputOperation['operation_kind'], 'write');
        expect(inputOperation['scope'], 'workspace');
        expect(inputOperation['source_file_name'], 'private-source.csv');
        expect(inputOperation['target_file_name'], 'private-output.csv');
        expect(outputOperation['source_file_name'], 'private-source.csv');
        expect(outputOperation['target_file_name'], 'private-output.csv');
        expect(outputOperation['source_row_count'], 10);
        expect(outputOperation['output_row_count'], 2);
        expect(encoded, contains('workspace_content_read'));
        expect(encoded, contains('workspace_artifact_write'));
        expect(encoded, isNot(contains(r'C:\Users')));
        expect(
          encoded,
          isNot(contains('PRIVATE_ROW_VALUE_SHOULD_NOT_PERSIST')),
        );
      },
    );
  });
}
