// SPDX-License-Identifier: MIT
// Regenerate deliberately, then review the fixture diff:
// UPDATE_TOOL_SURFACE=1 flutter test --no-pub test/unit/architecture/agent_tool_surface_freeze_test.dart
//
// Freeze capability runtime tiers (chat/agent; `both` is a membership marker),
// plus the shipped runtime's model-facing schemas per TurnKind and advertisement
// policy. Prompt tiers are cache segments, not tool-availability tiers.
// The kernel is the real provider with inert service dependencies; runtime tools
// use the production family builder, registry and schema catalogue. No calls
// execute. The fixed Linux profile enables vision, SSH, code, media, memory and
// all linked Google services, with no user-installed MCP servers or server-side
// search. External MCP schemas and provider-owned search are not app-owned JSON.
// Deferred surfaces also freeze the full discoverable catalogue separately.

import 'dart:convert';
import 'dart:io';

import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/features/agent/data/providers/agent_memory_provider.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_memory_repository.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_workspace_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/agent/domain/runtime/turn_event.dart';
import 'package:unboundchat/features/chat/domain/repositories/message_repository.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/connectors/data/content/connector_content_fetch_service.dart';
import 'package:unboundchat/features/connectors/data/google/google_connector_calendar_read_client.dart';
import 'package:unboundchat/features/connectors/data/google/google_connector_calendar_write_client.dart';
import 'package:unboundchat/features/connectors/data/google/google_connector_drive_write_client.dart';
import 'package:unboundchat/features/connectors/data/google/google_connector_gmail_draft_client.dart';
import 'package:unboundchat/features/connectors/data/google/google_connector_gmail_search_client.dart';
import 'package:unboundchat/features/connectors/data/google/google_connector_gmail_send_client.dart';
import 'package:unboundchat/features/connectors/data/google/google_contact_recipient_resolver.dart';
import 'package:unboundchat/features/connectors/data/repositories/connector_metadata_repository.dart';
import 'package:unboundchat/features/connectors/data/repositories/connector_repository.dart'
    show connectorRepositoryProvider;
import 'package:unboundchat/features/connectors/data/sync/connector_metadata_item_upserter.dart';
import 'package:unboundchat/features/connectors/domain/repositories/connector_repository.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/projects/data/repositories/project_repository.dart';
import 'package:unboundchat/features/workspace/domain/workspace_file_store.dart';
import 'package:unboundchat/services/agent/agent_capability_kernel.dart';
import 'package:unboundchat/services/agent/agent_json_schema_validator.dart';
import 'package:unboundchat/services/agent/agent_permission_service.dart';
import 'package:unboundchat/services/agent/browser/agent_browser_session_service.dart';
import 'package:unboundchat/services/agent/runtime/contracts/model_call.dart';
import 'package:unboundchat/services/agent/runtime/contracts/tool_surface.dart';
import 'package:unboundchat/services/agent/runtime/tool_schemas/hermes_tool_schemas.dart';
import 'package:unboundchat/services/agent/runtime/tools/native_tool_call_admission.dart';
import 'package:unboundchat/services/agent/runtime/tools/runtime_tool_families.dart';
import 'package:unboundchat/services/agent/runtime/tools/tool_registry_impl.dart';
import 'package:unboundchat/services/agent/runtime/tools/tool_schema_catalog_adapter.dart';
import 'package:unboundchat/services/api/openrouter_service.dart';

late ProviderContainer _registryContainer;
final _fixture = File('test/unit/architecture/agent_tool_surface_freeze.json');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('tool faults use the vocabulary without importing the registry', () {
    final source = File(
      'lib/services/agent/trace/agent_tool_fault.dart',
    ).readAsStringSync();
    final imports = parseString(
      content: source,
    ).unit.directives.whereType<ImportDirective>();
    expect(
      imports.any(
        (import) =>
            import.uri.stringValue?.endsWith('/tool_registry_impl.dart') ??
            false,
      ),
      isFalse,
    );
  });

  test('agent tool names and schemas remain frozen per tier', () async {
    SharedPreferences.setMockInitialValues({});
    final kernel = _registeredKernel();
    final actual = <String, Map<String, String>>{};
    for (final tier in AgentCapabilityTier.values.where(
      (tier) => tier != AgentCapabilityTier.both,
    )) {
      actual['capability.${tier.name}'] = _hashTools(
        kernel.toolDefinitionsForTier(tier),
      );
    }
    final registry = _runtimeRegistry(kernel);
    for (final policy in ToolAdvertisementPolicy.values) {
      final parent = await registry.build(_request(TurnKind.live, policy));
      for (final kind in TurnKind.values) {
        final surface = await registry.build(
          _request(kind, policy, parent: parent.toManifest()),
        );
        final tier = 'runtime.${policy.name}.${kind.name}';
        actual[tier] = _hashTools(surface.functionSchemas);
        if (policy == ToolAdvertisementPolicy.deferredNativeV1) {
          actual['$tier.discoverable'] = _hashTools(
            surface.tools.map((tool) => tool.functionSchema),
          );
        }
      }
    }
    final sorted = {
      for (final key in actual.keys.toList()..sort()) key: actual[key],
    };
    for (final entry in sorted.entries) {
      // Counts are useful when deliberately reviewing regeneration output.
      stdout.writeln('${entry.key}: ${entry.value!.length} tools');
    }
    if (Platform.environment['UPDATE_TOOL_SURFACE'] == '1') {
      _fixture.writeAsStringSync(
        '${const JsonEncoder.withIndent('  ').convert(sorted)}\n',
      );
    }
    expect(
      _fixture.existsSync(),
      isTrue,
      reason:
          'Missing freeze fixture; regenerate explicitly (see file header).',
    );
    final expected = (jsonDecode(_fixture.readAsStringSync()) as Map).map(
      (tier, tools) =>
          MapEntry(tier as String, (tools as Map).cast<String, String>()),
    );
    final changes = <String>[];
    for (final tier in {...expected.keys, ...actual.keys}.toList()..sort()) {
      final before = expected[tier] ?? <String, String>{};
      final after = actual[tier] ?? <String, String>{};
      if (!expected.containsKey(tier)) changes.add('$tier: tier added');
      if (!actual.containsKey(tier)) changes.add('$tier: tier removed');
      final removed = before.keys.toSet().difference(after.keys.toSet());
      final added = after.keys.toSet().difference(before.keys.toSet());
      if (removed.length == 1 && added.length == 1) {
        changes.add(
          '$tier: possible tool renamed: ${removed.single} -> ${added.single} (removed/added pair)',
        );
      }
      for (final name in removed.toList()..sort()) {
        changes.add('$tier: $name removed');
      }
      for (final name in added.toList()..sort()) {
        changes.add('$tier: $name added');
      }
      for (final name
          in before.keys.where(after.containsKey).toList()..sort()) {
        if (before[name] != after[name]) {
          changes.add('$tier: $name schema changed');
        }
      }
    }
    expect(
      changes,
      isEmpty,
      reason:
          'Tool surface changed:\n${changes.join('\n')}\nRegenerate only for intentional API changes (see file header).',
    );
  });

  test(
    'fault origin fields equal registered code-owned schema fields',
    () async {
      SharedPreferences.setMockInitialValues({});
      final kernel = _registeredKernel();
      final kernelFields = <String>{};
      for (final definition in kernel.definitions) {
        _checkPropertyNames(definition.name, definition.parameters);
        _kernelFields(definition.name, definition.parameters, '', kernelFields);
      }

      final nativeFields = <String>{};
      const catalog = HermesToolSchemaCatalog();
      for (final name in hermesToolSchemas.keys) {
        _nativeFields(name, catalog.functionSchema(name), nativeFields);
      }
      final surface = await _runtimeRegistry(kernel).build(
        _request(TurnKind.live, ToolAdvertisementPolicy.deferredNativeV1),
      );
      for (final spec in surface.tools.where(
        (spec) => spec.binding is! NativeDiscoveryBinding,
      )) {
        _nativeFields(spec.name, spec.functionSchema, nativeFields);
      }

      final allowlists = _literalOriginFields();
      final differences = <String>[];
      for (final (name, expected) in [
        ('_kernelArgumentFields', kernelFields),
        ('_nativeAdmissionFields', nativeFields),
      ]) {
        final actual = allowlists[name]!;
        final missing = expected.difference(actual).toList()..sort();
        final extra = actual.difference(expected).toList()..sort();
        if (missing.isNotEmpty || extra.isNotEmpty) {
          differences.add('$name missing $missing, extra $extra');
        }
      }
      expect(differences, isEmpty);
    },
  );
}

RuntimeToolRegistry _runtimeRegistry(AgentCapabilityKernel kernel) {
  final store = _MockWorkspaceFileStore();
  return RuntimeToolRegistry(
    schemas: const HermesToolSchemaCatalog(),
    families: buildRuntimeToolFamilies(
      files: () => store,
      runFiles: _MockAgentWorkspaceRepository(),
      connectorDefinitions: kernel.definitions,
      listMcpTools: (_) async =>
          throw StateError('External discovery forbidden'),
      codeAvailable: true,
      imageAvailable: () => true,
      speechAvailable: () => true,
    ),
  );
}

final _identifier = RegExp(r'^[A-Za-z_][A-Za-z0-9_]*$');
final _shippedToken = RegExp(r'^[A-Za-z0-9_.-]{1,64}$');
const _probeValues = <Object?>[null, false, 0, '', [], {}];

Map<String, Map<String, dynamic>> _properties(
  String tool,
  Map<String, dynamic> schema,
) {
  final properties = (schema['properties'] as Map?) ?? const {};
  for (final key in properties.keys) {
    expect(key, matches(_identifier), reason: '$tool schema property');
  }
  return properties.map(
    (name, value) => MapEntry(name as String, (value as Map).cast()),
  );
}

void _kernelFields(
  String tool,
  Map<String, dynamic> schema,
  String path,
  Set<String> fields,
) {
  final required = (schema['required'] as List?) ?? const [];
  for (final key in required) {
    expect(key, matches(_identifier), reason: '$tool required property');
  }
  final properties = _properties(tool, schema);
  for (final key in {...properties.keys, ...required.cast<String>()}) {
    final property = properties[key] ?? const <String, dynamic>{};
    final field = path.isEmpty ? key : '$path.$key';
    if (_shippedToken.hasMatch('kernel.arguments.$field') &&
        (required.contains(key) ||
            key.length <= 48 &&
                _probeValues.any(
                  (value) => validateAgentJsonValue(
                    property,
                    value,
                  ).any((problem) => problem.startsWith(r'$ ')),
                ))) {
      fields.add(field);
    }
    _kernelFields(tool, property, field, fields);
  }
  if (schema['items'] case final Map items) {
    _kernelFields(tool, items.cast(), '$path[0]', fields);
  }
}

void _nativeFields(
  String tool,
  Map<String, Object?> functionSchema,
  Set<String> fields,
) {
  final function = functionSchema['function'] as Map;
  final schema = (function['parameters'] as Map).cast<String, dynamic>();
  _checkPropertyNames(tool, schema);
  final required = (schema['required'] as List?) ?? const [];
  for (final MapEntry(key: key, value: property) in _properties(
    tool,
    schema,
  ).entries) {
    if (!_shippedToken.hasMatch('round.native_admission.$key')) continue;
    final isolated = {
      'properties': {key: property},
      'required': [if (required.contains(key)) key],
    };
    final reasons = [
      NativeToolArgumentException(isolated, {}).reason,
      for (final value in _probeValues)
        NativeToolArgumentException(isolated, {key: value}).reason,
    ];
    if (reasons.any((reason) => reason.contains('field "$key"'))) {
      fields.add(key);
    }
  }
}

void _checkPropertyNames(String tool, Map<String, dynamic> schema) {
  for (final property in _properties(tool, schema).values) {
    _checkPropertyNames(tool, property);
  }
  for (final key in ['items', 'additionalProperties']) {
    if (schema[key] case final Map child) {
      _checkPropertyNames(tool, child.cast());
    }
  }
  for (final key in ['anyOf', 'oneOf', 'allOf']) {
    if (schema[key] case final List branches) {
      for (final branch in branches.cast<Map>()) {
        _checkPropertyNames(tool, branch.cast());
      }
    }
  }
}

// Private constants have no runtime accessor. The expected fields come from
// the registered schema objects, while this reads only the actual literals.
Map<String, Set<String>> _literalOriginFields() =>
    parseString(
          content: File(
            'lib/services/agent/trace/agent_tool_fault.dart',
          ).readAsStringSync(),
        ).unit.declarations
        .whereType<ClassDeclaration>()
        .singleWhere(
          (node) =>
              node.namePart.typeName.lexeme == 'AgentToolFaultDiagnostics',
        )
        .body
        .members
        .whereType<FieldDeclaration>()
        .where((field) => field.isStatic && field.fields.isConst)
        .expand((field) => field.fields.variables)
        .where(
          (variable) => const {
            '_kernelArgumentFields',
            '_nativeAdmissionFields',
          }.contains(variable.name.lexeme),
        )
        .fold({}, (sets, variable) {
          final elements = (variable.initializer as SetOrMapLiteral).elements;
          sets[variable.name.lexeme] = {
            for (final element in elements)
              (element as SimpleStringLiteral).value,
          };
          return sets;
        });

Map<String, String> _hashTools(Iterable<Map<String, Object?>> tools) {
  final hashes = <String, String>{};
  for (final schema in tools) {
    final name = (schema['function'] as Map)['name'] as String;
    expect(
      hashes.containsKey(name),
      isFalse,
      reason: 'Duplicate advertised tool: $name',
    );
    hashes[name] = sha256
        .convert(utf8.encode(jsonEncode(_canonical(schema))))
        .toString();
  }
  return {for (final name in hashes.keys.toList()..sort()) name: hashes[name]!};
}

Object? _canonical(Object? value) {
  if (value is Map) {
    return {
      for (final key in value.keys.cast<String>().toList()..sort())
        key: _canonical(value[key]),
    };
  }
  if (value is List) return value.map(_canonical).toList();
  return value;
}

ToolSurfaceRequest _request(
  TurnKind kind,
  ToolAdvertisementPolicy policy, {
  FrozenToolSurfaceManifest? parent,
}) => ToolSurfaceRequest(
  kind: kind,
  conversationId: 1,
  projectId: 1,
  model: const UnifiedModel(
    id: 'freeze',
    name: 'Freeze',
    provider: ApiProviderType.openRouter,
    // Production derives the profile's vision support from this model flag.
    supportsVision: true,
    supportsTools: true,
  ),
  modelProfile: const ModelCapabilityProfile(
    supportsTools: true,
    supportsServerWebSearch: false,
    supportsVision: true,
    replayKind: ProviderReplayKind.none,
    contextLength: 128000,
    cacheRoute: PromptCacheRoute.none,
  ),
  privateChat: false,
  memoryEnabled: true,
  userProfileEnabled: true,
  grantedSshTargets: const [SshTargetSummary('freeze', 'Freeze')],
  mcpServers: const [],
  connectorAccountsLinked: true,
  linkedConnectorServices: const {
    'google_drive',
    'gmail',
    'google_calendar',
    'google_contacts',
  },
  platform: TargetPlatform.linux,
  parentManifest: parent,
  advertisementPolicy: policy,
);

class _MockWorkspaceFileStore extends Mock implements WorkspaceFileStore {}

AgentCapabilityKernel _registeredKernel() {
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
  addTearDown(_registryContainer.dispose);
  return _registryContainer.read(agentCapabilityKernelProvider);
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
