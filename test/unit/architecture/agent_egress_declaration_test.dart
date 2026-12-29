// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/features/agent/data/providers/agent_memory_provider.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_memory_repository.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_workspace_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/agent/domain/agent_capability_audit.dart';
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
import 'package:unboundchat/services/agent/agent_permission_service.dart';
import 'package:unboundchat/services/agent/browser/agent_browser_session_service.dart';
import 'package:unboundchat/services/api/openrouter_service.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';

const _networkCategories = {
  AgentPermissionCategory.urlFetch,
  AgentPermissionCategory.webSearch,
  AgentPermissionCategory.browserInteract,
  AgentPermissionCategory.browserSubmit,
  AgentPermissionCategory.connectorExternalWrite,
};

// These tools have no caller-supplied text or URL to classify as egress.
const _noEgress = {
  'agent_browser_click',
  'agent_browser_press',
  'agent_browser_check',
  'agent_browser_scroll',
  // Validates a local artifact and saves a local confirmation record.
  'agent_connector_draft_gmail_draft_create',
  // Validates a local artifact and saves a local confirmation record.
  'agent_connector_draft_gmail_send',
  // Reads a local event artifact and saves a local confirmation record.
  'agent_connector_draft_calendar_event_create',
  // Reads a local event artifact and saves a local confirmation record.
  'agent_connector_draft_calendar_event_update',
  // Reads cached event metadata and saves a local confirmation record.
  'agent_connector_draft_calendar_event_delete',
  // Validates local file/account metadata without uploading bytes.
  'agent_connector_draft_drive_upload',
  // Validates cached targets and proposed access without calling Drive.
  'agent_connector_draft_drive_share',
  // Validates cached targets and proposed names without calling Drive.
  'agent_connector_draft_drive_move',
  // Validates cached targets without calling Drive.
  'agent_connector_draft_drive_delete',
};

const _localEgressKinds = <String, Set<AgentEgressKind>>{
  // These workspace artifact tools send bounded text to the configured model.
  'agent_generate_image': {AgentEgressKind.requestBody},
  'agent_text_to_speech': {AgentEgressKind.requestBody},
};

final _sensitiveName = RegExp(
  r'^(url|uri|href|link|endpoint|webhook|query|q|search|to|cc|bcc|recipient.*|subject|body|text|value|content|message|task|instructions|prompt)$',
);

bool _isLocal(AgentPermissionCategory category) =>
    category.name.startsWith('workspace') ||
    category.name.startsWith('projectVault') ||
    category.name.startsWith('memory') ||
    category == AgentPermissionCategory.historyRead ||
    category == AgentPermissionCategory.exportShare;

Map<String, Map> _schemaProperties(Map schema, [String prefix = '']) {
  final result = <String, Map>{};
  final properties = schema['properties'];
  if (properties is Map) {
    for (final entry in properties.entries) {
      if (entry.value is! Map) continue;
      final path = prefix.isEmpty ? '${entry.key}' : '$prefix.${entry.key}';
      final property = entry.value as Map;
      result[path] = property;
      result.addAll(_schemaProperties(property, path));
    }
  }
  final items = schema['items'];
  if (items is Map) result.addAll(_schemaProperties(items, prefix));
  return result;
}

List<String> _checkEgress(Iterable<AgentCapabilityDefinition> definitions) {
  final failures = <String>[];
  for (final definition in definitions) {
    final properties = _schemaProperties(definition.parameters);
    final declared = definition.egress.map((field) => field.argument).toSet();
    for (final field in definition.egress) {
      if (!properties.containsKey(field.argument)) {
        failures.add('${definition.name}: unknown egress ${field.argument}');
      }
    }
    final network = definition.requiredPermissionCategories.any(
      _networkCategories.contains,
    );
    // Named exception: user-confirmed binary upload. Every upload needs an
    // exact user-confirmed draft regardless of autonomy; bytes leave only at
    // the sealed upload sink. Arguments identify local scoped workspace state.
    // The binary sink's one-use approval is exercised by the upload capability
    // tests and the real fixture server. Do not classify a path as raw content.
    final binaryUpload = definition.name == 'agent_browser_upload';
    if (binaryUpload) {
      const identifiers = {
        'session_id',
        'ref',
        'path',
        'draft_id',
        'confirmation_token',
      };
      const required = {'session_id', 'ref', 'path'};
      final actualRequired = definition.parameters['required'];
      if (properties.length != identifiers.length ||
          !properties.keys.every(identifiers.contains) ||
          properties.values.any((value) => value['type'] != 'string') ||
          definition.parameters['additionalProperties'] != false ||
          actualRequired is! List ||
          actualRequired.length != required.length ||
          !actualRequired.every(required.contains) ||
          declared.isNotEmpty) {
        failures.add('${definition.name}: invalid binary file schema');
      }
      const permissions = {
        AgentPermissionCategory.browserInteract,
        AgentPermissionCategory.workspaceContentRead,
        AgentPermissionCategory.browserSubmit,
      };
      if (definition.requiredPermissionCategories.length !=
              permissions.length ||
          !definition.requiredPermissionCategories.every(
            permissions.contains,
          )) {
        failures.add('${definition.name}: invalid binary file permissions');
      }
      if (definition.purity != AgentCapabilityPurity.sideEffecting) {
        failures.add(
          '${definition.name}: binary assignment must be side effecting',
        );
      }
    }
    if (_noEgress.contains(definition.name) && declared.isNotEmpty) {
      failures.add('${definition.name}: no-egress exception declares egress');
    }
    if (network && !_noEgress.contains(definition.name) && !binaryUpload) {
      if (declared.isEmpty) {
        failures.add('${definition.name}: no egress declared');
      }
      for (final entry in properties.entries) {
        if (entry.value['type'] != 'string' ||
            !_sensitiveName.hasMatch(entry.key.split('.').last)) {
          continue;
        }
        // A declaration on the whole object/array covers its nested content.
        if (!declared.any(
          (path) => entry.key == path || entry.key.startsWith('$path.'),
        )) {
          failures.add('${definition.name}: undeclared ${entry.key}');
        }
      }
    }
    // Mixed-category tools (e.g. connector writes reading workspace files)
    // are not purely local just because they also need local read access.
    if (definition.requiredPermissionCategories.every(_isLocal)) {
      final allowed = _localEgressKinds[definition.name] ?? const {};
      for (final field in definition.egress) {
        if (!allowed.contains(field.kind)) {
          failures.add(
            '${definition.name}: local capability declares ${field.kind.name}',
          );
        }
      }
    }
  }
  return failures;
}

late ProviderContainer _registryContainer;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  SharedPreferences.setMockInitialValues({});
  test('browser text and URL tools keep egress declarations', () {
    final definitions = {
      for (final definition in _registeredDefinitions())
        definition.name: definition,
    };
    addTearDown(_registryContainer.dispose);
    for (final (name, argument, kind) in [
      ('agent_browser_open', 'url', AgentEgressKind.url),
      ('agent_browser_navigate', 'url', AgentEgressKind.url),
      ('agent_browser_type', 'text', AgentEgressKind.browserInput),
      (
        'agent_browser_select',
        'values_or_labels',
        AgentEgressKind.browserInput,
      ),
      ('agent_browser_dialog', 'prompt_text', AgentEgressKind.browserInput),
    ]) {
      expect(
        definitions[name]!.egress,
        contains(
          isA<AgentEgressField>()
              .having((field) => field.argument, 'argument', argument)
              .having((field) => field.kind, 'kind', kind),
        ),
      );
    }
  });

  test('real registry declares tool egress', () {
    final definitions = _registeredDefinitions();
    addTearDown(_registryContainer.dispose);
    expect(definitions, isNotEmpty);
    final names = definitions.map((definition) => definition.name).toSet();
    expect(names, containsAll(_noEgress));
    expect(names, containsAll(_localEgressKinds.keys));
    expect(_checkEgress(definitions), isEmpty);
  });

  test('capability audits list every registered argument name', () {
    final definitions = _registeredDefinitions();
    addTearDown(_registryContainer.dispose);
    final unlisted = <String>{};
    for (final definition in definitions) {
      final properties = definition.parameters['properties'];
      if (properties is! Map) continue;
      final names = [for (final name in properties.keys) '$name'];
      final listed = AgentCapabilityAudit.inputSummary(
        capabilityName: definition.name,
        category: definition.requiredPermissionCategory,
        permissionDecision: AgentPermissionDecision.allow,
        arguments: {for (final name in names) name: null},
      )['argumentKeys'];
      unlisted.addAll(names.where((name) => !(listed as List).contains(name)));
    }
    final missing = unlisted.toList()..sort();
    expect(missing, isEmpty, reason: 'audit vocabulary: ${missing.join(' ')}');
  });

  test('binary upload contract rejects raw payloads and missing authority', () {
    final original = _registeredDefinitions().singleWhere(
      (definition) => definition.name == 'agent_browser_upload',
    );
    addTearDown(_registryContainer.dispose);
    for (final mutation in ['raw', 'permission', 'pure', 'string-egress']) {
      final changed = AgentCapabilityDefinition(
        name: original.name,
        description: original.description,
        parameters: {
          ...original.parameters,
          if (mutation == 'raw')
            'properties': {
              ...(original.parameters['properties'] as Map),
              'bytes_base64': {'type': 'string'},
            },
        },
        requiredPermissionCategory: original.requiredPermissionCategory,
        requiredPermissionCategories: [
          for (final permission in original.requiredPermissionCategories)
            if (mutation != 'permission' ||
                permission != AgentPermissionCategory.browserSubmit)
              permission,
        ],
        purity: mutation == 'pure'
            ? AgentCapabilityPurity.pureRead
            : original.purity,
        costClass: original.costClass,
        egress: mutation == 'string-egress'
            ? const [
                AgentEgressField(
                  argument: 'path',
                  kind: AgentEgressKind.upload,
                ),
              ]
            : const [],
      );
      expect(_checkEgress([changed]), [
        switch (mutation) {
          'permission' =>
            'agent_browser_upload: invalid binary file permissions',
          'pure' =>
            'agent_browser_upload: binary assignment must be side effecting',
          _ => 'agent_browser_upload: invalid binary file schema',
        },
      ]);
    }
  });

  test('checker rejects a fixture with an undeclared URL', () {
    expect(_checkEgress([_fixture()]), [
      'fixture: no egress declared',
      'fixture: undeclared url',
      'fixture: undeclared fields.value',
    ]);
  });

  test('checker follows objects and array items and rejects missing paths', () {
    expect(
      _checkEgress([
        _fixture(
          egress: const [
            AgentEgressField(argument: 'url', kind: AgentEgressKind.url),
            AgentEgressField(
              argument: 'fields.value',
              kind: AgentEgressKind.browserInput,
            ),
          ],
        ),
      ]),
      isEmpty,
    );
    expect(
      _checkEgress([
        _fixture(
          egress: const [
            AgentEgressField(argument: 'url', kind: AgentEgressKind.url),
            AgentEgressField(
              argument: 'fields.missing',
              kind: AgentEgressKind.browserInput,
            ),
          ],
        ),
      ]),
      [
        'fixture: unknown egress fields.missing',
        'fixture: undeclared fields.value',
      ],
    );
  });

  test('whole-object declarations cover nested string content', () {
    expect(
      _checkEgress([
        _fixture(
          egress: const [
            AgentEgressField(argument: 'url', kind: AgentEgressKind.url),
            AgentEgressField(
              argument: 'fields',
              kind: AgentEgressKind.browserInput,
            ),
          ],
        ),
      ]),
      isEmpty,
    );
  });

  test('local categories reject egress without an explicit exception', () {
    for (final category in AgentPermissionCategory.values.where(_isLocal)) {
      expect(
        _checkEgress([
          _fixture(
            category: category,
            egress: const [
              AgentEgressField(argument: 'url', kind: AgentEgressKind.url),
            ],
          ),
        ]),
        ['fixture: local capability declares url'],
        reason: category.name,
      );
    }
  });

  test('remote reads and OCR keep their payload declarations', () {
    final definitions = _registeredDefinitions();
    addTearDown(_registryContainer.dispose);
    final byName = {
      for (final definition in definitions) definition.name: definition,
    };
    void expectFields(String name, AgentEgressKind kind, Set<String> fields) {
      expect(byName, contains(name));
      expect(
        byName[name]!.egress
            .where((field) => field.kind == kind)
            .map((field) => field.argument),
        containsAll(fields),
        reason: name,
      );
    }

    for (final name in [
      'agent_connector_search_gmail',
      'agent_connector_resolve_recipients',
    ]) {
      expectFields(name, AgentEgressKind.searchQuery, {'query'});
    }
    for (final scope in ['workspace', 'project']) {
      for (final action in ['extract_ocr', 'annotate_ui_screenshot']) {
        final name = 'agent_${scope}_$action';
        expectFields(name, AgentEgressKind.upload, {'file_id', 'file_name'});
        expectFields(name, AgentEgressKind.requestBody, {'purpose'});
      }
    }
  });

  test('local exception permits only its exact declared kinds', () {
    expect(
      _checkEgress([
        _fixture(
          name: 'agent_generate_image',
          category: AgentPermissionCategory.workspaceMetadataList,
          egress: const [
            AgentEgressField(argument: 'url', kind: AgentEgressKind.url),
          ],
        ),
      ]),
      ['agent_generate_image: local capability declares url'],
    );
  });
}

AgentCapabilityDefinition _fixture({
  String name = 'fixture',
  AgentPermissionCategory category = AgentPermissionCategory.urlFetch,
  List<AgentEgressField> egress = const [],
}) => AgentCapabilityDefinition(
  name: name,
  description: 'Fixture',
  requiredPermissionCategory: category,
  purity: AgentCapabilityPurity.pureRead,
  costClass: AgentCapabilityCostClass.cheap,
  egress: egress,
  parameters: const {
    'type': 'object',
    'properties': {
      'url': {'type': 'string'},
      'fields': {
        'type': 'array',
        'items': {
          'type': 'object',
          'properties': {
            'value': {'type': 'string'},
          },
        },
      },
    },
  },
);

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
