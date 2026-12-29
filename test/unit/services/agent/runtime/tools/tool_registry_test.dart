// SPDX-License-Identifier: MIT
import 'package:unboundchat/features/connectors/data/mcp_server_repository.dart';
import 'package:unboundchat/services/mcp/mcp_http_client.dart';
import '../../../../../helpers/agent_tool_label_fixture.dart';
import 'package:unboundchat/services/agent/runtime/tools/native_tool_call_admission.dart';
import 'package:flutter/foundation.dart';
import 'package:unboundchat/services/agent/browser/agent_browser_session_service.dart';
import 'package:unboundchat/services/agent/runtime/tools/browser/browser_tool_family.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_workspace_repository.dart';
import 'package:unboundchat/features/workspace/domain/workspace_file_store.dart';
import 'package:unboundchat/features/agent/domain/runtime/turn_event.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/services/agent/runtime/contracts/model_call.dart';
import 'package:unboundchat/services/agent/runtime/contracts/tool_surface.dart';
import 'package:unboundchat/services/agent/runtime/memory/memory_tool.dart';
import 'package:unboundchat/services/agent/runtime/tools/core/core_tool_family.dart';
import 'package:unboundchat/services/agent/runtime/tools/runtime_tool_families.dart';
import 'package:unboundchat/services/agent/runtime/tools/tool_registry_impl.dart';
import 'package:unboundchat/services/agent/runtime/tools/tool_schema_catalog_adapter.dart';

import '../../../../../../tool/generate_free_tier_tools.dart';

const _model = UnifiedModel(
  id: 'test',
  name: 'Test',
  provider: ApiProviderType.openRouter,
);
const _profile = ModelCapabilityProfile(
  supportsTools: true,
  supportsServerWebSearch: true,
  supportsVision: true,
  replayKind: ProviderReplayKind.none,
  contextLength: 8000,
  cacheRoute: PromptCacheRoute.none,
);

ToolSurfaceRequest request(
  TurnKind kind, {
  bool privateChat = false,
  bool linked = false,
  bool ssh = false,
  TargetPlatform platform = TargetPlatform.android,
  UnifiedModel model = _model,
  Set<String>? whitelist,
  FrozenToolSurfaceManifest? parent,
  bool memoryEnabled = true,
  bool userProfileEnabled = true,
  ToolAdvertisementPolicy advertisementPolicy = ToolAdvertisementPolicy.eager,
  Set<String> eagerToolNames = const {},
  List<McpServer> mcpServers = const [],
  ModelCapabilityProfile profile = _profile,
}) => ToolSurfaceRequest(
  kind: kind,
  conversationId: 1,
  projectId: null,
  model: model,
  modelProfile: profile,
  privateChat: privateChat,
  memoryEnabled: memoryEnabled,
  userProfileEnabled: userProfileEnabled,
  grantedSshTargets: ssh ? const [SshTargetSummary('pc', 'PC')] : const [],
  mcpServers: mcpServers,
  connectorAccountsLinked: linked,
  platform: platform,
  parentManifest: parent,
  dispatchWhitelist: whitelist,
  advertisementPolicy: advertisementPolicy,
  eagerToolNames: eagerToolNames,
);

class _FakeFamily implements RuntimeToolFamily {
  const _FakeFamily(this.names, {this.longMcp = false});
  final List<String> names;
  final bool longMcp;
  @override
  String get familyId => 'fake';
  @override
  Map<String, ToolAdapter> get adapters => const {};
  @override
  Future<List<RuntimeToolSpec>> tools(
    ToolSurfaceRequest request,
    ToolSchemaCatalog schemas,
  ) async => [
    for (final name in names)
      RuntimeToolSpec(
        name: name,
        functionSchema: {
          'type': 'function',
          'function': {
            'name': name,
            'description': longMcp && name.startsWith('mcp__')
                ? 'x' * 16001
                : 'test',
            'parameters': {'type': 'object'},
          },
        },
        binding: KernelDirectBinding('v2_$name'),
        parallelClass: runtimeParallelClass(name),
        effectClass: ToolEffectClass.readOnly,
        kernelNames: {'v2_$name'},
        familyId: familyId,
      ),
  ];
}

class _RichBrowserEngine extends Fake
    implements BrowserSessionEngine, BrowserStructuredReadSessionEngine {}

class _Files extends Fake implements WorkspaceFileStore {}

class _RunFiles extends Fake implements AgentWorkspaceRepository {}

void main() {
  test(
    'structured reads are advertised only by a capable engine (review 7)',
    () async {
      for (final platform in TargetPlatform.values) {
        if (platform == TargetPlatform.fuchsia) continue;
        for (final rich in [false, true]) {
          final family = BrowserRuntimeToolFamily(
            () => _Files(),
            engine: rich ? () => _RichBrowserEngine() : null,
          );
          final tools = await family.tools(
            request(TurnKind.live, platform: platform),
            const HermesToolSchemaCatalog(),
          );
          expect(
            tools.map((tool) => tool.name).contains('browser_dropdown_options'),
            rich,
            reason: '$platform',
          );
          final find = tools.firstWhere((tool) => tool.name == 'browser_find');
          final findProps =
              ((find.functionSchema['function'] as Map)['parameters']
                      as Map)['properties']
                  as Map;
          final attrs =
              ((findProps['attributes'] as Map)['items'] as Map)['enum']
                  as List;
          expect(attrs.contains('href'), rich);
          expect(attrs.contains('src'), rich);
          final extract = tools.firstWhere(
            (tool) => tool.name == 'browser_extract',
          );
          final props =
              ((extract.functionSchema['function'] as Map)['parameters']
                      as Map)['properties']
                  as Map;
          expect(props.containsKey('continuation'), rich);
        }
      }
    },
  );

  test(
    'v2 deferred advertisement retains full immutable authority and restores',
    () async {
      final registry = RuntimeToolRegistry(
        schemas: const HermesToolSchemaCatalog(),
        families: const [
          _FakeFamily(['read_file', 'write_file']),
        ],
      );
      final surface = await registry.build(
        request(
          TurnKind.live,
          advertisementPolicy: ToolAdvertisementPolicy.deferredNativeV1,
          eagerToolNames: {'read_file'},
        ),
      );
      expect(
        surface.tools.map((s) => s.name),
        containsAll([
          'read_file',
          'write_file',
          'tool_search',
          'tool_describe',
          'tool_call',
        ]),
      );
      expect(surface.advertisedToolNames, [
        'read_file',
        'tool_search',
        'tool_describe',
        'tool_call',
      ]);
      expect(surface.functionSchemas.length, 4);
      expect(surface.dispatchAllowed('write_file'), isTrue);
      expect(surface.toManifest().version, 2);
      final restored = registry.restore(
        FrozenToolSurfaceManifest.fromJson(surface.toManifest().toJson()),
      );
      expect(restored.fingerprint, surface.fingerprint);
      expect(restored.advertisedToolNames, surface.advertisedToolNames);
      expect(
        () =>
            (surface.resolve('write_file')!.functionSchema['function']
                    as Map)['description'] =
                'mutated',
        throwsUnsupportedError,
      );
    },
  );
  test(
    'v1 projection bytes stay absent and future or widened v2 refuses',
    () async {
      final registry = RuntimeToolRegistry(
        schemas: const HermesToolSchemaCatalog(),
        families: const [
          _FakeFamily(['read_file', 'write_file']),
        ],
      );
      final eager = (await registry.build(
        request(TurnKind.live),
      )).toManifest().toJson();
      expect(eager['version'], 1);
      expect(eager.containsKey('advertisementPolicy'), isFalse);
      expect(eager.containsKey('advertisedToolNames'), isFalse);
      final surface = await registry.build(
        request(
          TurnKind.live,
          advertisementPolicy: ToolAdvertisementPolicy.deferredNativeV1,
        ),
      );
      final json = surface.toManifest().toJson();
      for (final patch in <Map<String, Object?>>[
        {'version': 3},
        {'version': 2.0},
        {'advertisementPolicy': 'unknown'},
        {
          'advertisedToolNames': ['foreign'],
        },
        {
          'advertisedToolNames': ['tool_call', 'tool_call'],
        },
      ]) {
        expect(
          () => registry.restore(
            FrozenToolSurfaceManifest.fromJson({...json, ...patch}),
          ),
          throwsFormatException,
        );
      }
    },
  );

  test(
    'v2 unknown server tools refuse while legacy v1 keeps its behavior',
    () async {
      final registry = RuntimeToolRegistry(
        schemas: const HermesToolSchemaCatalog(),
        families: const [
          _FakeFamily(['read_file']),
        ],
      );
      for (final policy in ToolAdvertisementPolicy.values) {
        final json = (await registry.build(
          request(TurnKind.live, advertisementPolicy: policy),
        )).toManifest().toJson();
        json['serverTools'] = [
          {'type': 'foreign:server_tool', 'parameters': {}},
        ];
        final manifest = FrozenToolSurfaceManifest.fromJson(json);
        if (policy == ToolAdvertisementPolicy.deferredNativeV1) {
          expect(() => registry.restore(manifest), throwsFormatException);
        } else {
          expect(registry.restore(manifest).serverTools, isEmpty);
        }
      }
    },
  );

  test(
    'deferred child and review discovery cannot regain excluded authority',
    () async {
      final registry = RuntimeToolRegistry(
        schemas: const HermesToolSchemaCatalog(),
        families: const [
          _FakeFamily([
            'read_file',
            'write_file',
            'delegate_task',
            'clarify',
            'memory',
            'tasks',
          ]),
        ],
      );
      final parent = await registry.build(
        request(
          TurnKind.live,
          advertisementPolicy: ToolAdvertisementPolicy.deferredNativeV1,
        ),
      );
      final child = await registry.build(
        request(TurnKind.child, parent: parent.toManifest()),
      );
      final childCatalog = nativeCatalogForSurface(child);
      expect(childCatalog.resolve('read_file').name, 'read_file');
      for (final name in [
        'delegate_task',
        'clarify',
        'memory',
        'tasks',
        'tool_call',
      ]) {
        expect(() => childCatalog.resolve(name), throwsFormatException);
      }
      final review = await registry.build(
        request(
          TurnKind.review,
          parent: parent.toManifest(),
          whitelist: {'read_file'},
        ),
      );
      final reviewCatalog = nativeCatalogForSurface(review);
      expect(reviewCatalog.resolve('read_file').name, 'read_file');
      expect(() => reviewCatalog.resolve('write_file'), throwsFormatException);
      expect(
        () => admitNativeToolBatch(review, {
          'calls': [
            {'name': 'write_file', 'arguments': {}},
          ],
        }, maxDelegates: 1),
        throwsFormatException,
      );
      expect(
        registry.restore(review.toManifest()).dispatchAllowed('write_file'),
        false,
      );
      expect(
        () => registry.restore(
          review.toManifest(),
          dispatchWhitelist: {'read_file', 'write_file'},
        ),
        throwsFormatException,
      );
      final tampered = parent.toManifest().toJson();
      tampered['aliases'] = {'loop': 'loop'};
      expect(
        () => registry.restore(FrozenToolSurfaceManifest.fromJson(tampered)),
        throwsFormatException,
      );
    },
  );

  test('one enabled memory store narrows the nested function schema', () async {
    for (final target in ['memory', 'user']) {
      final tools = await const RuntimeMemoryToolFamily().tools(
        request(
          TurnKind.live,
          memoryEnabled: target == 'memory',
          userProfileEnabled: target == 'user',
        ),
        const HermesToolSchemaCatalog(),
      );
      final function = tools.single.functionSchema['function'] as Map;
      final parameters = function['parameters'] as Map;
      final properties = parameters['properties'] as Map;
      expect((properties['target'] as Map)['enum'], [target]);
    }
  });

  test(
    'full frozen OpenRouter and Codex tool surfaces keep Hermes order',
    () async {
      final files = _Files();
      final registry = RuntimeToolRegistry(
        schemas: const HermesToolSchemaCatalog(),
        families: buildRuntimeToolFamilies(
          files: () => files,
          runFiles: _RunFiles(),
          connectorDefinitions: const [],
          listMcpTools: (_) async => const [],
          codeAvailable: true,
          imageAvailable: () => true,
          speechAvailable: () => true,
        ),
      );
      const names = [
        'web_extract',
        'terminal',
        'process',
        'read_file',
        'pdf_read',
        'write_file',
        'patch',
        'search_files',
        'vision_analyze',
        'image_generate',
        'skills_list',
        'skill_view',
        'skill_manage',
        'browser_navigate',
        'browser_snapshot',
        'browser_click',
        'browser_type',
        'browser_scroll',
        'browser_back',
        'browser_press',
        'browser_get_images',
        'browser_vision',
        'browser_console',
        'browser_dialog',
        'browser_tabs',
        'browser_upload',
        'browser_wait',
        'browser_check',
        'browser_select',
        'browser_forward',
        'browser_reload',
        'browser_close',
        'browser_search',
        'browser_find',
        'browser_extract',
        'browser_checkpoint',
        'text_to_speech',
        'transcribe_audio',
        'todo_list',
        'memory',
        'session_search',
        'clarify',
        'execute_code',
        'delegate_task',
        'cronjob',
        'tasks',
        'send_notification',
        'reminder',
        'file_manage',
        'document_write',
        'ocr_extract',
        'ui_annotate',
        'ssh_download',
        'ssh_upload',
      ];
      for (final providerModel in [
        const UnifiedModel(
          id: 'openrouter',
          name: 'OpenRouter',
          provider: ApiProviderType.openRouter,
          supportsVision: true,
        ),
        const UnifiedModel(
          id: 'codex',
          name: 'Codex',
          provider: ApiProviderType.chatGpt,
          supportsVision: true,
        ),
      ]) {
        final surface = await registry.build(
          request(TurnKind.live, ssh: true, model: providerModel),
        );
        expect(surface.tools.map((tool) => tool.name).toList(), names);
        expect(
          currentFreeTierToolNames(),
          containsAll(surface.tools.map((tool) => tool.name)),
          reason: 'Every shipped family must be present in the proxy manifest',
        );
        final restored = registry.restore(surface.toManifest());
        expect(restored.tools.map((tool) => tool.name).toList(), names);
        expect(
          surface.modelVisibleToolNames,
          containsAll(
            providerModel.provider == ApiProviderType.openRouter
                ? ['web_search', 'web_fetch']
                : ['web_search'],
          ),
        );
        if (providerModel.provider == ApiProviderType.chatGpt) {
          expect(surface.modelVisibleToolNames, isNot(contains('web_fetch')));
        }
      }
    },
  );
  test(
    'diagnostic vocabulary matches every production built-in registration',
    () async {
      final files = _Files();
      const schemas = HermesToolSchemaCatalog();
      final families = buildRuntimeToolFamilies(
        files: () => files,
        runFiles: _RunFiles(),
        connectorDefinitions: const [],
        listMcpTools: (_) async => const [
          McpTool(
            name: 'fetch',
            description: 'Fetch fixture',
            inputSchema: {'type': 'object', 'properties': <String, Object?>{}},
            readOnlyHint: true,
            destructiveHint: false,
          ),
        ],
        codeAvailable: true,
        imageAvailable: () => true,
        speechAvailable: () => true,
      );
      final full = request(
        TurnKind.live,
        ssh: true,
        model: const UnifiedModel(
          id: 'fixture',
          name: 'Fixture',
          provider: ApiProviderType.openRouter,
          supportsVision: true,
        ),
        platform: TargetPlatform.linux,
        profile: const ModelCapabilityProfile(
          supportsTools: true,
          supportsServerWebSearch: false,
          supportsVision: true,
          replayKind: ProviderReplayKind.none,
          contextLength: 8000,
          cacheRoute: PromptCacheRoute.none,
        ),
        mcpServers: [
          McpServer(
            id: 'fixture',
            name: 'Fixture',
            url: Uri.parse('https://example.invalid/mcp'),
            enabled: true,
            addedAt: DateTime.utc(2026),
          ),
        ],
      );
      final registered = <String>{};
      for (final family in families) {
        final enabled = family is BrowserRuntimeToolFamily
            ? BrowserRuntimeToolFamily(
                () => files,
                engine: _RichBrowserEngine.new,
              )
            : family;
        registered.addAll(
          (await enabled.tools(full, schemas)).map((spec) => spec.name),
        );
      }
      expect(
        registered.where((name) => name.startsWith('mcp__')),
        hasLength(1),
      );
      expect(
        registered.where((name) => !name.startsWith('mcp__')),
        unorderedEquals(expectedBuiltInToolNames),
      );
    },
  );

  final registry = RuntimeToolRegistry(
    schemas: const HermesToolSchemaCatalog(),
    families: const [CoreRuntimeToolFamily()],
  );
  test('surface order, aliases, kind gates and server tools', () async {
    final live = await registry.build(request(TurnKind.live));
    expect(live.tools.map((tool) => tool.name), ['todo_list', 'clarify']);
    expect(live.resolve('todo')?.name, 'todo_list');
    expect(
      live.modelVisibleToolNames,
      containsAll(['web_search', 'web_fetch']),
    );
    final child = await registry.build(
      request(TurnKind.child, parent: live.toManifest()),
    );
    expect(child.resolve('clarify'), isNull);
    expect(
      (await registry.build(request(TurnKind.scheduled))).resolve('clarify'),
      isNull,
    );
  });

  test('manifest round trip and missing family stub', () async {
    final surface = await registry.build(request(TurnKind.live));
    final manifest = FrozenToolSurfaceManifest.fromJson(
      surface.toManifest().toJson(),
    );
    expect(registry.restore(manifest).fingerprint, surface.fingerprint);
    final missing = RuntimeToolRegistry(
      schemas: const HermesToolSchemaCatalog(),
      families: const [],
    ).restore(manifest);
    expect(
      (missing.resolve('clarify')!.binding as KernelAdapterBinding).adapterId,
      'missing:clarify',
    );
  });

  test('MCP names are bounded and stable across collisions', () {
    expect(mcpToolName('An Example Server', 'a' * 100).length, 64);
    final names = assignMcpNames([
      (serverId: 'b', server: 'same', tool: 'x'),
      (serverId: 'a', server: 'same', tool: 'x'),
    ]);
    expect(names['a:x'], 'mcp__same__x');
    expect(names['b:x'], 'mcp__same__x_2');
    expect(
      useMcpBridge([
        {'description': 'x' * 16001},
      ]),
      isTrue,
    );
  });

  test(
    'all Hermes compatibility aliases resolve their advertised tool',
    () async {
      final registry = RuntimeToolRegistry(
        schemas: const HermesToolSchemaCatalog(),
        families: const [
          _FakeFamily(['process', 'cronjob', 'todo_list']),
        ],
      );
      final surface = await registry.build(request(TurnKind.live, ssh: true));
      expect(surface.resolve('process_manage')?.name, 'process');
      expect(surface.resolve('cronjob_manage')?.name, 'cronjob');
      expect(surface.resolve('todo')?.name, 'todo_list');
    },
  );

  test('platform, SSH, privacy and kind gates keep the right tools', () async {
    final registry = RuntimeToolRegistry(
      schemas: const HermesToolSchemaCatalog(),
      families: const [
        _FakeFamily([
          'browser_click',
          'terminal',
          'memory',
          'session_search',
          'skills_list',
          'execute_code',
          'delegate_task',
        ]),
      ],
    );
    final live = await registry.build(request(TurnKind.live, ssh: true));
    expect(live.tools.map((tool) => tool.name), [
      'terminal',
      'skills_list',
      'browser_click',
      'memory',
      'session_search',
      'execute_code',
      'delegate_task',
    ]);
    final privateParent = await registry.build(
      request(
        TurnKind.live,
        privateChat: true,
        platform: TargetPlatform.fuchsia,
      ),
    );
    final limited = await registry.build(
      request(
        TurnKind.child,
        privateChat: true,
        platform: TargetPlatform.fuchsia,
        parent: privateParent.toManifest(),
      ),
    );
    expect(limited.tools.map((tool) => tool.name), ['skills_list']);
    final curator = await registry.build(request(TurnKind.curator, ssh: true));
    expect(curator.tools.map((tool) => tool.name), ['skills_list']);
  });

  test('review reuses frozen surface and limits dispatch only', () async {
    final live = await registry.build(request(TurnKind.live));
    final review = await registry.build(
      request(
        TurnKind.review,
        parent: live.toManifest(),
        whitelist: const {'skills_list', 'todo_list'},
      ),
    );
    expect(review.functionSchemas, live.functionSchemas);
    expect(review.dispatchAllowed('todo'), isFalse);
    expect(review.dispatchAllowed('clarify'), isFalse);
    expect((await registry.build(request(TurnKind.review))).tools, isEmpty);
    expect((await registry.build(request(TurnKind.child))).tools, isEmpty);
  });

  test('MCP bridge replaces a large direct set, not a small one', () async {
    const names = [
      'mcp__fake__one',
      'tool_search',
      'tool_describe',
      'tool_call',
    ];
    final small = RuntimeToolRegistry(
      schemas: const HermesToolSchemaCatalog(),
      families: const [_FakeFamily(names)],
    );
    final large = RuntimeToolRegistry(
      schemas: const HermesToolSchemaCatalog(),
      families: const [_FakeFamily(names, longMcp: true)],
    );
    expect(
      (await small.build(
        request(TurnKind.live, linked: true),
      )).modelVisibleToolNames,
      contains('mcp__fake__one'),
    );
    final bridged = await large.build(request(TurnKind.live, linked: true));
    expect(
      bridged.modelVisibleToolNames,
      containsAll(['tool_search', 'tool_describe', 'tool_call']),
    );
    expect(bridged.modelVisibleToolNames, isNot(contains('mcp__fake__one')));
  });

  test('Codex search has no unsupported web fetch tool', () async {
    const codex = UnifiedModel(
      id: 'codex',
      name: 'Codex',
      provider: ApiProviderType.chatGpt,
    );
    final surface = await registry.build(request(TurnKind.live, model: codex));
    expect(surface.modelVisibleToolNames, contains('web_search'));
    expect(surface.modelVisibleToolNames, isNot(contains('web_fetch')));
  });

  test('execute_code schema names the allowed local tool bridge', () {
    final schema = const HermesToolSchemaCatalog().functionSchema(
      'execute_code',
    );
    final description = ((schema['function'] as Map)['description'] as String);
    expect(description, contains('tools.skill_view'));
    expect(description, isNot(contains('tools.web_search')));
  });
}
