// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/features/agent/data/providers/agent_memory_provider.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_memory_repository.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_workspace_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/features/chat/domain/repositories/message_repository.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/connectors/data/content/connector_content_fetch_service.dart';
import 'package:unboundchat/features/connectors/data/google/google_contact_recipient_resolver.dart';
import 'package:unboundchat/features/connectors/data/google/google_connector_calendar_read_client.dart';
import 'package:unboundchat/features/connectors/data/google/google_connector_calendar_write_client.dart';
import 'package:unboundchat/features/connectors/data/google/google_connector_drive_write_client.dart';
import 'package:unboundchat/features/connectors/data/google/google_connector_gmail_draft_client.dart';
import 'package:unboundchat/features/connectors/data/google/google_connector_gmail_search_client.dart';
import 'package:unboundchat/features/connectors/data/google/google_connector_gmail_send_client.dart';
import 'package:unboundchat/features/connectors/data/repositories/connector_metadata_repository.dart';
import 'package:unboundchat/features/connectors/data/repositories/connector_repository.dart'
    show connectorRepositoryProvider;
import 'package:unboundchat/features/connectors/data/sync/connector_metadata_item_upserter.dart';
import 'package:unboundchat/features/connectors/domain/repositories/connector_repository.dart';
import 'package:unboundchat/features/projects/data/repositories/project_repository.dart';
import 'package:unboundchat/services/agent/agent_capability_kernel.dart';
import 'package:unboundchat/services/agent/agent_json_schema_validator.dart';
import 'package:unboundchat/services/agent/agent_permission_service.dart';
import 'package:unboundchat/services/agent/browser/agent_browser_session_service.dart';
import 'package:unboundchat/services/api/openrouter_service.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';

// This explicit set is intentionally independent of orchestration scheduling.
// The task brief said the originally planned orchestrator allow-list did not
// exist, but this checkout does contain one; it includes web calls that persist
// source rows and omits other pure reads. Executor behavior therefore remains
// the authoritative basis for this bidirectional regression guard.
const expectedPureReadNames = <String>{
  'agent_browser_snapshot',
  'agent_browser_wait',
  'agent_browser_extract',
  'agent_browser_get_images',
  'agent_browser_console',
  'agent_browser_dialog_inspect',
  'agent_browser_search',
  'agent_browser_find',
  'agent_browser_dropdown_options',
  'agent_mcp_list_servers',
  'agent_mcp_list_tools',
  'agent_browser_screenshot',
  'agent_connector_fetch_content',
  'agent_connector_find_calendar_availability',
  'agent_connector_list_gmail_inbox',
  'agent_connector_search_drive_metadata',
  'agent_project_annotate_ui_screenshot',
  'agent_project_compare_document_versions',
  'agent_project_document_outline',
  'agent_project_extract_ocr',
  'agent_project_list_files',
  'agent_project_read_file',
  'agent_project_view_image',
  'agent_current_time',
  'agent_list_reminders',
  'agent_workspace_annotate_ui_screenshot',
  'agent_workspace_extract_document',
  'agent_workspace_extract_ocr',
  'agent_workspace_list_files',
  'agent_workspace_parse_csv',
  'agent_workspace_parse_json',
  'agent_workspace_profile_table',
  'agent_workspace_query_table',
  'agent_workspace_read_file',
  'agent_workspace_view_image',
  'agent_workspace_summarize_document',
  'v2_read_file',
  'v2_search_files',
  'v2_project_read_file',
  'v2_project_search_files',
  'v2_web_extract_url',
  'v2_web_search',
  'v2_pdf_read',
  'v2_project_pdf_read',
  'v2_vision_analyze_file',
  'v2_project_vision_analyze_file',
  'v2_vision_analyze_url',
  'v2_vision_analyze_data',
  'v2_session_search',
  'v2_tasks_read',
  'v2_skills_list',
  'v2_skill_view',
};

const _legacyCoreFallbackNames = <String>{
  'agent_current_time',
  'agent_schedule_reminder',
  'agent_list_reminders',
  'agent_cancel_reminder',
  'agent_notify',
  'agent_generate_image',
  'agent_text_to_speech',
  'agent_ask_user',
};

late ProviderContainer _registryContainer;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  SharedPreferences.setMockInitialValues({});
  test('egress fields and definitions support const construction', () {
    const field = AgentEgressField(
      argument: 'fields.value',
      kind: AgentEgressKind.browserInput,
    );
    expect(field.argument, 'fields.value');
    expect(field.kind, AgentEgressKind.browserInput);
    const definition = AgentCapabilityDefinition(
      name: 'example',
      description: 'Example',
      parameters: {},
      requiredPermissionCategory: AgentPermissionCategory.urlFetch,
      purity: AgentCapabilityPurity.pureRead,
      costClass: AgentCapabilityCostClass.cheap,
      egress: [field],
    );
    expect(definition.egress, [field]);
    expect(() => definition.egress.add(field), throwsUnsupportedError);
  });

  test('egress defaults empty and never changes exact model tool JSON', () {
    const parameters = {
      'type': 'object',
      'properties': {
        'url': {'type': 'string'},
      },
      'required': ['url'],
    };
    const before = AgentCapabilityDefinition(
      name: 'example',
      description: 'Example',
      parameters: parameters,
      requiredPermissionCategory: AgentPermissionCategory.urlFetch,
      purity: AgentCapabilityPurity.pureRead,
      costClass: AgentCapabilityCostClass.cheap,
    );
    const after = AgentCapabilityDefinition(
      name: 'example',
      description: 'Example',
      parameters: parameters,
      requiredPermissionCategory: AgentPermissionCategory.urlFetch,
      purity: AgentCapabilityPurity.pureRead,
      costClass: AgentCapabilityCostClass.cheap,
      egress: [AgentEgressField(argument: 'url', kind: AgentEgressKind.url)],
    );
    const expected =
        '{"type":"function","function":{"name":"example","description":"Example","parameters":{"type":"object","properties":{"url":{"type":"string"}},"required":["url"]}}}';
    expect(before.egress, isEmpty);
    expect(jsonEncode(before.toToolJson()), expected);
    expect(jsonEncode(after.toToolJson()), expected);
  });

  late List<AgentCapabilityDefinition> definitions;

  setUpAll(() {
    definitions = _registeredDefinitions();
  });

  tearDownAll(() {
    _registryContainer.dispose();
  });

  test(
    'page URLs require fetch approval and fixed search uses search policy',
    () {
      final urlCapabilities = definitions.where((definition) {
        final properties = definition.parameters['properties'];
        return properties is Map && properties.containsKey('url');
      }).toList();
      expect(urlCapabilities, isNotEmpty);
      for (final definition in urlCapabilities) {
        expect(
          definition.requiredPermissionCategories,
          contains(
            definition.name == 'v2_web_search'
                ? AgentPermissionCategory.webSearch
                : AgentPermissionCategory.urlFetch,
          ),
          reason: definition.name,
        );
      }
    },
  );

  test('pure-read classification matches the explicit executor audit', () {
    // Attached-audio transcription adds workspace and project executors.
    // Both send bytes to a provider after consent; neither is a local read.
    expect(definitions, hasLength(154));
    final byName = {
      for (final definition in definitions) definition.name: definition,
    };
    expect(
      byName,
      hasLength(definitions.length),
      reason: 'names must be unique',
    );
    for (final name in ['v2_transcribe_audio', 'v2_project_transcribe_audio']) {
      expect(byName, contains(name));
      expect(byName[name]!.purity, AgentCapabilityPurity.sideEffecting);
      expect(byName[name]!.costClass, AgentCapabilityCostClass.expensive);
      expect(byName[name]!.requiredPermissionCategories, [
        name == 'v2_project_transcribe_audio'
            ? AgentPermissionCategory.projectVaultRead
            : AgentPermissionCategory.workspaceContentRead,
      ]);
    }
    for (final name in ['agent_browser_upload', 'agent_browser_tabs']) {
      expect(byName, contains(name));
      expect(byName[name]!.purity, AgentCapabilityPurity.sideEffecting);
      expect(
        byName[name]!.requiredPermissionCategory,
        AgentPermissionCategory.browserInteract,
      );
      expect(
        byName[name]!.requiredPermissionCategories,
        name == 'agent_browser_upload'
            ? [
                AgentPermissionCategory.browserInteract,
                AgentPermissionCategory.workspaceContentRead,
                AgentPermissionCategory.browserSubmit,
              ]
            : [
                AgentPermissionCategory.browserInteract,
                AgentPermissionCategory.urlFetch,
              ],
      );
    }

    for (final name in expectedPureReadNames) {
      expect(byName, contains(name));
      expect(byName[name]!.purity, AgentCapabilityPurity.pureRead);
    }

    final actualPureReadNames = definitions
        .where(
          (definition) => definition.purity == AgentCapabilityPurity.pureRead,
        )
        .map((definition) => definition.name)
        .toSet();
    expect(actualPureReadNames, expectedPureReadNames);
    for (final definition in definitions) {
      expect(
        definition.purity,
        expectedPureReadNames.contains(definition.name)
            ? AgentCapabilityPurity.pureRead
            : AgentCapabilityPurity.sideEffecting,
        reason:
            'Every registered executor must match the independent audit: ${definition.name}',
      );
    }
  });

  test(
    'task executor metadata separates reads ordinary writes and notification effects',
    () {
      final byName = {
        for (final definition in definitions) definition.name: definition,
      };
      final expected =
          <String, (AgentCapabilityPurity, List<AgentPermissionCategory>)>{
            'v2_tasks_read': (
              AgentCapabilityPurity.pureRead,
              [AgentPermissionCategory.memoryRead],
            ),
            'v2_tasks': (
              AgentCapabilityPurity.sideEffecting,
              [AgentPermissionCategory.memoryWrite],
            ),
            'v2_tasks_with_notifications': (
              AgentCapabilityPurity.sideEffecting,
              [
                AgentPermissionCategory.memoryWrite,
                AgentPermissionCategory.deviceNotification,
              ],
            ),
          };
      expect(
        byName.keys.where((name) => name.startsWith('v2_tasks')).toSet(),
        expected.keys.toSet(),
      );
      for (final entry in expected.entries) {
        final definition = byName[entry.key]!;
        expect(definition.purity, entry.value.$1, reason: entry.key);
        expect(
          definition.requiredPermissionCategories,
          entry.value.$2,
          reason: entry.key,
        );
        expect(definition.tier, AgentCapabilityTier.agent, reason: entry.key);
        expect(
          definition.costClass,
          AgentCapabilityCostClass.cheap,
          reason: entry.key,
        );
        expect(definition.egress, isEmpty, reason: entry.key);
      }
    },
  );

  test(
    'current time needs no permission and reminder tools use device permission',
    () {
      final byName = {
        for (final definition in definitions) definition.name: definition,
      };
      expect(
        byName['agent_current_time']!.requiredPermissionCategories,
        isEmpty,
      );
      for (final name in [
        'agent_schedule_reminder',
        'agent_list_reminders',
        'agent_cancel_reminder',
        'agent_notify',
      ]) {
        expect(byName[name]!.requiredPermissionCategories, [
          AgentPermissionCategory.deviceNotification,
        ]);
      }
      expect(
        AgentPermissionCategory.deviceNotification.allowsByDefault,
        isTrue,
      );
    },
  );

  test('write-like capability names are never marked pure-read', () {
    const writeMarkers = <String>{
      'write',
      'create',
      'delete',
      'rename',
      'move',
      'send',
      'execute',
      'upload',
      'remember',
      'update',
    };

    for (final definition in definitions) {
      if (writeMarkers.any(definition.name.contains)) {
        expect(
          definition.purity,
          AgentCapabilityPurity.sideEffecting,
          reason: definition.name,
        );
      }
    }
  });

  test('every registered schema accepts a minimal valid payload', () {
    for (final definition in definitions) {
      final payload = _minimalPayload(definition.parameters);
      expect(
        validateAgentArguments(definition.parameters, payload),
        isEmpty,
        reason: definition.name,
      );
    }
  });

  test('validator lists all supported argument problems', () {
    final problems = validateAgentArguments(
      const {
        'type': 'object',
        'required': ['name', 'count', 'items'],
        'additionalProperties': false,
        'properties': {
          'name': {'type': 'string', 'minLength': 2, 'maxLength': 4},
          'count': {'type': 'integer', 'minimum': 1, 'maximum': 3},
          'items': {'type': 'array', 'minItems': 1, 'maxItems': 2},
          'status': {
            'type': 'string',
            'enum': ['open', 'done'],
          },
        },
      },
      {'name': 'x', 'count': 9, 'items': [], 'status': 'wrong', 'extra': true},
    );
    expect(problems, hasLength(5));
    expect(problems, contains(r'$: unknown field: extra'));
    expect(
      validateAgentArguments(
        const {'type': 'object', 'additionalProperties': false},
        const {'unexpected': true},
      ),
      [r'$: unknown field: unexpected'],
    );
  });

  test('family classification has only the retained core fallbacks', () {
    // Runtime v2 executors use internal `v2_` names that the legacy
    // orchestrator never advertises (contract D25); they are not legacy
    // core fallbacks.
    final actualCoreFallbackNames = definitions
        .where((definition) => !definition.name.startsWith('v2_'))
        .where((definition) => definition.family == AgentCapabilityFamily.core)
        .map((definition) => definition.name)
        .toSet();

    // Keep the exception exact so new core capabilities require review.
    expect(actualCoreFallbackNames, _legacyCoreFallbackNames);
    for (final definition in definitions) {
      if (definition.name.startsWith('v2_')) continue;
      final hasExplicitFamilyName =
          definition.name.startsWith('agent_workspace_') ||
          definition.name.startsWith('agent_project_') ||
          definition.name.startsWith('agent_connector_') ||
          definition.name.startsWith('agent_web_') ||
          definition.name == 'agent_fetch_url' ||
          definition.name.startsWith('agent_browser_') ||
          definition.name.startsWith('agent_memory_') ||
          definition.name.startsWith('agent_skill_') ||
          definition.name.startsWith('agent_mcp_') ||
          definition.name.startsWith('agent_ssh_');
      expect(
        hasExplicitFamilyName ||
            _legacyCoreFallbackNames.contains(definition.name),
        isTrue,
        reason: definition.name,
      );
    }
  });
}

Map<String, dynamic> _minimalPayload(Map<String, dynamic> schema) {
  final required =
      (schema['required'] as List?)?.whereType<String>() ?? const <String>[];
  final properties = schema['properties'] as Map? ?? const {};
  return {
    for (final key in required)
      key: _minimalValue(Map<String, dynamic>.from(properties[key] as Map)),
  };
}

Object? _minimalValue(Map<String, dynamic> schema) {
  final choices = schema['enum'];
  if (choices is List && choices.isNotEmpty) return choices.first;
  return switch (schema['type']) {
    'object' => _minimalPayload(schema),
    'array' => List.generate(
      (schema['minItems'] as int?) ?? 0,
      (_) => _minimalValue(
        Map<String, dynamic>.from(schema['items'] as Map? ?? const {}),
      ),
    ),
    'string' => 'x' * ((schema['minLength'] as int?) ?? 0),
    'integer' => (schema['minimum'] as num?)?.ceil() ?? 0,
    'number' => schema['minimum'] ?? 0,
    'boolean' => false,
    _ => null,
  };
}

List<AgentCapabilityDefinition> _registeredDefinitions() {
  final workspaceRepository = _MockAgentWorkspaceRepository();
  final projectRepository = _MockProjectRepository();
  final runRepository = _MockAgentRunRepository();
  final memoryRepository = _MockAgentMemoryRepository();
  final connectorRepository = _MockConnectorRepository();
  final metadataRepository = _MockConnectorMetadataRepository();
  final metadataItemUpserter = _MockConnectorMetadataItemUpserter();
  final contentFetchService = _MockConnectorContentFetchService();
  final driveWriteClient = _MockGoogleDriveWriteClient();
  final calendarReadClient = _MockGoogleCalendarReadClient();
  final calendarWriteClient = _MockGoogleCalendarWriteClient();
  final gmailSearchClient = _MockGoogleGmailSearchClient();
  final recipientResolver = _MockGoogleContactRecipientResolver();
  final gmailDraftCreateClient = _MockGoogleGmailDraftCreateClient();
  final gmailSendClient = _MockGoogleGmailSendClient();
  final browserSessionService = _MockAgentBrowserSessionService();
  final openRouterService = _MockOpenRouterService();
  final messageRepository = _MockMessageRepository();
  final permissionService = _MockAgentPermissionService();
  _registryContainer = ProviderContainer(
    overrides: [
      agentRunRepositoryProvider.overrideWithValue(runRepository),
      agentPermissionServiceProvider.overrideWithValue(permissionService),
      agentMemoryRepositoryProvider.overrideWithValue(memoryRepository),
      messageRepositoryProvider.overrideWithValue(messageRepository),
      agentWorkspaceRepositoryProvider.overrideWithValue(workspaceRepository),
      projectRepositoryProvider.overrideWithValue(projectRepository),
      connectorContentFetchServiceProvider.overrideWithValue(
        contentFetchService,
      ),
      connectorMetadataRepositoryProvider.overrideWithValue(metadataRepository),
      connectorMetadataItemUpserterProvider.overrideWithValue(
        metadataItemUpserter,
      ),
      connectorRepositoryProvider.overrideWithValue(connectorRepository),
      googleDriveWriteClientProvider.overrideWithValue(driveWriteClient),
      googleCalendarReadClientProvider.overrideWithValue(calendarReadClient),
      googleCalendarWriteClientProvider.overrideWithValue(calendarWriteClient),
      googleGmailSearchClientProvider.overrideWithValue(gmailSearchClient),
      googleContactRecipientResolverProvider.overrideWithValue(
        recipientResolver,
      ),
      googleGmailDraftCreateClientProvider.overrideWithValue(
        gmailDraftCreateClient,
      ),
      googleGmailSendClientProvider.overrideWithValue(gmailSendClient),
      agentBrowserSessionServiceProvider.overrideWithValue(
        browserSessionService,
      ),
      asyncOpenRouterServiceProvider.overrideWith(
        (ref) async => openRouterService,
      ),
    ],
  );
  return _registryContainer.read(agentCapabilityKernelProvider).definitions;
}

class _MockAgentWorkspaceRepository extends Mock
    implements AgentWorkspaceRepository {}

class _MockProjectRepository extends Mock implements ProjectRepository {}

class _MockAgentRunRepository extends Mock implements AgentRunRepository {}

class _MockAgentMemoryRepository extends Mock
    implements AgentMemoryRepository {}

class _MockConnectorRepository extends Mock implements ConnectorRepository {}

class _MockConnectorMetadataRepository extends Mock
    implements ConnectorMetadataRepository {}

class _MockConnectorMetadataItemUpserter extends Mock
    implements ConnectorMetadataItemUpserter {}

class _MockConnectorContentFetchService extends Mock
    implements ConnectorContentFetchService {}

class _MockGoogleDriveWriteClient extends Mock
    implements GoogleDriveWriteClient {}

class _MockGoogleCalendarReadClient extends Mock
    implements GoogleCalendarReadClient {}

class _MockGoogleCalendarWriteClient extends Mock
    implements GoogleCalendarWriteClient {}

class _MockGoogleGmailSearchClient extends Mock
    implements GoogleGmailSearchClient {}

class _MockGoogleContactRecipientResolver extends Mock
    implements GoogleContactRecipientResolver {}

class _MockGoogleGmailDraftCreateClient extends Mock
    implements GmailDraftCreateClient {}

class _MockGoogleGmailSendClient extends Mock implements GmailSendClient {}

class _MockAgentBrowserSessionService extends Mock
    implements AgentBrowserSessionService {}

class _MockOpenRouterService extends Mock implements OpenRouterService {}

class _MockMessageRepository extends Mock implements MessageRepository {}

class _MockAgentPermissionService extends Mock
    implements AgentPermissionService {
  @override
  void Function(int runId)? get onAllowed => null;
}
