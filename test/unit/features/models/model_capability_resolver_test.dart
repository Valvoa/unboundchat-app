// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/models/data/capabilities/model_capability_resolver.dart';
import 'package:unboundchat/features/models/data/capabilities/model_capability_table.dart';
import 'package:unboundchat/features/models/data/capabilities/model_family_id.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/models/domain/model_capability.dart';
import 'package:unboundchat/features/self_hosted/domain/models/self_hosted_endpoint.dart';
import 'package:unboundchat/services/api/gemini_service.dart';
import 'package:unboundchat/services/api/openai_service.dart';
import 'package:unboundchat/services/api/openrouter_service.dart';
import 'package:unboundchat/services/chat/openrouter_catalog_id.dart';

const _v = ModelCapability.vision;
const _a = ModelCapability.audio;
const _f = ModelCapability.files;
const _t = ModelCapability.tools;

const _declared = CapabilitySource.providerDeclared;
const _catalog = CapabilitySource.openRouterCatalog;
const _table = CapabilitySource.bundledTable;
const _inherited = CapabilitySource.familyInheritance;
const _default = CapabilitySource.providerDefault;
const _transport = CapabilitySource.transportUnsupported;

/// OpenRouter entries as the live catalog publishes them (input modalities
/// and supported parameters), for the models the fixture cross-references.
final _openRouterCatalog = [
  const OpenRouterModel(
    id: 'google/gemini-3.8-flash',
    name: 'Gemini 3.8 Flash',
    capabilities: ['vision', 'text'],
    supportsAudio: true,
    supportsFiles: true,
    supportsTools: true,
    supportsReasoning: true,
  ),
  const OpenRouterModel(
    id: 'google/gemini-2.5-pro',
    name: 'Gemini 2.5 Pro',
    capabilities: ['vision', 'text'],
    supportsAudio: true,
    supportsFiles: true,
    supportsTools: true,
  ),
  const OpenRouterModel(
    id: 'openai/gpt-4o',
    name: 'GPT-4o',
    capabilities: ['vision', 'text'],
    supportsFiles: true,
    supportsTools: true,
  ),
  const OpenRouterModel(
    id: 'openai/gpt-4o-mini',
    name: 'GPT-4o mini',
    capabilities: ['vision', 'text'],
    supportsFiles: true,
    supportsTools: true,
  ),
  const OpenRouterModel(
    id: 'openai/o3',
    name: 'o3',
    capabilities: ['vision', 'text'],
    supportsFiles: true,
    supportsTools: true,
  ),
  const OpenRouterModel(
    id: 'meta-llama/llama-3.3-70b-instruct',
    name: 'Llama 3.3 70B',
    capabilities: ['text'],
    supportsTools: true,
  ),
];

typedef _Expected = Map<ModelCapability, (bool, CapabilitySource)>;

/// Current ids from all four providers → resolved flags → winning source.
final _fixture = <(ApiProviderType, String, bool, _Expected)>[
  // OpenRouter: the provider's own structured data always wins.
  (
    ApiProviderType.openRouter,
    'google/gemini-3.8-flash',
    true,
    {
      _v: (true, _declared),
      _a: (true, _declared),
      _f: (true, _declared),
      _t: (true, _declared),
    },
  ),
  (
    ApiProviderType.openRouter,
    'meta-llama/llama-3.3-70b-instruct',
    true,
    {
      _v: (false, _declared),
      _a: (false, _declared),
      _f: (false, _declared),
      _t: (true, _declared),
    },
  ),
  // Google direct, cross-referenced to google/<id> in the catalog.
  (
    ApiProviderType.google,
    'gemini-3.8-flash',
    true,
    {
      _v: (true, _catalog),
      _a: (true, _catalog),
      _f: (true, _catalog),
      _t: (false, _transport),
    },
  ),
  (
    ApiProviderType.google,
    'gemini-2.5-pro',
    true,
    {
      _v: (true, _catalog),
      _a: (true, _catalog),
      _f: (true, _catalog),
      _t: (false, _transport),
    },
  ),
  // Not in the catalog: the family table decides by version.
  (
    ApiProviderType.google,
    'gemini-2.0-flash-001',
    true,
    {
      _v: (true, _table),
      _a: (true, _table),
      _f: (true, _table),
      _t: (false, _transport),
    },
  ),
  (
    ApiProviderType.google,
    'gemma-3-27b-it',
    true,
    {
      _v: (true, _table),
      _a: (false, _table),
      _f: (false, _table),
      _t: (false, _transport),
    },
  ),
  (
    ApiProviderType.google,
    'gemini-2.5-flash-preview-tts',
    true,
    {
      _v: (false, _table),
      _a: (false, _table),
      _f: (false, _table),
      _t: (false, _transport),
    },
  ),
  // OpenAI direct.
  (
    ApiProviderType.openAi,
    'gpt-4o',
    true,
    {
      _v: (true, _catalog),
      _a: (false, _catalog),
      _f: (false, _transport),
      _t: (false, _transport),
    },
  ),
  (
    ApiProviderType.openAi,
    'gpt-4o-mini',
    true,
    {
      _v: (true, _catalog),
      _a: (false, _catalog),
      _f: (false, _transport),
      _t: (false, _transport),
    },
  ),
  (
    ApiProviderType.openAi,
    'o3',
    true,
    {
      _v: (true, _catalog),
      _a: (false, _catalog),
      _f: (false, _transport),
      _t: (false, _transport),
    },
  ),
  // A dated snapshot resolves through its base catalog entry.
  (
    ApiProviderType.openAi,
    'gpt-4o-2024-08-06',
    true,
    {
      _v: (true, _catalog),
      _a: (false, _catalog),
      _f: (false, _transport),
      _t: (false, _transport),
    },
  ),
  (
    ApiProviderType.openAi,
    'gpt-4o-audio-preview',
    true,
    {
      _v: (false, _table),
      _a: (true, _table),
      _f: (false, _transport),
      _t: (false, _transport),
    },
  ),
  (
    ApiProviderType.openAi,
    'o3-mini',
    true,
    {
      _v: (false, _table),
      _a: (false, _table),
      _f: (false, _transport),
      _t: (false, _transport),
    },
  ),
  (
    ApiProviderType.openAi,
    'gpt-3.5-turbo',
    true,
    {
      _v: (false, _table),
      _a: (false, _table),
      _f: (false, _transport),
      _t: (false, _transport),
    },
  ),
  // Without OpenRouter configured, the table covers the same models.
  (
    ApiProviderType.google,
    'gemini-3.8-flash',
    false,
    {
      _v: (true, _table),
      _a: (true, _table),
      _f: (true, _table),
      _t: (false, _transport),
    },
  ),
  (
    ApiProviderType.openAi,
    'gpt-4o',
    false,
    {
      _v: (true, _table),
      _a: (false, _table),
      _f: (false, _transport),
      _t: (false, _transport),
    },
  ),
  (
    ApiProviderType.openAi,
    'o3',
    false,
    {
      _v: (true, _table),
      _a: (false, _table),
      _f: (false, _transport),
      _t: (false, _transport),
    },
  ),
  // Unknown future versions and aliases inherit the newest family member.
  (
    ApiProviderType.google,
    'gemini-4.0-flash',
    true,
    {
      _v: (true, _inherited),
      _a: (true, _inherited),
      _f: (true, _inherited),
      _t: (false, _transport),
    },
  ),
  (
    ApiProviderType.google,
    'gemini-flash-latest',
    true,
    {
      _v: (true, _inherited),
      _a: (true, _inherited),
      _f: (true, _inherited),
      _t: (false, _transport),
    },
  ),
  (
    ApiProviderType.openAi,
    'gpt-6',
    true,
    {
      _v: (true, _inherited),
      _a: (false, _inherited),
      _f: (false, _transport),
      _t: (false, _transport),
    },
  ),
  // Self-hosted: arbitrary local names; conservative defaults, tools kept.
  (
    ApiProviderType.selfHosted,
    'endpoint-1/llama3.1:8b',
    true,
    {
      _v: (false, _default),
      _a: (false, _default),
      _f: (false, _transport),
      _t: (true, _default),
    },
  ),
  (
    ApiProviderType.selfHosted,
    'endpoint-1/qwen2.5vl:7b',
    true,
    {
      _v: (false, _default),
      _a: (false, _default),
      _f: (false, _transport),
      _t: (true, _default),
    },
  ),
];

ModelCapabilityResolver _resolver({bool withCatalog = true}) =>
    ModelCapabilityResolver(
      table: ModelCapabilityTable.bundled,
      catalog: withCatalog
          ? OpenRouterCatalogIndex(_openRouterCatalog)
          : OpenRouterCatalogIndex.empty,
    );

ModelCapabilityQuery _query(ApiProviderType provider, String id) {
  final declared = provider == ApiProviderType.openRouter
      ? OpenRouterCatalogIndex.declaredCapabilities(
          _openRouterCatalog.singleWhere((model) => model.id == id),
        )
      : const <ModelCapability, bool>{};
  return ModelCapabilityQuery(provider: provider, id: id, declared: declared);
}

void main() {
  group('fixture of current ids from all four providers', () {
    for (final (provider, id, withCatalog, expected) in _fixture) {
      test('${provider.name}:$id '
          '(${withCatalog ? 'OpenRouter catalog' : 'no catalog'})', () {
        final resolution = _resolver(
          withCatalog: withCatalog,
        ).resolve(_query(provider, id));
        final actual = {
          for (final capability in ModelCapability.values)
            capability: (
              resolution.supports(capability),
              resolution.decisionFor(capability)!.source,
            ),
        };
        expect(actual, expected);
      });
    }
  });

  group('ranking', () {
    const key = 'google:gemini-3.8-flash';
    final query = _query(ApiProviderType.google, 'gemini-3.8-flash');

    test('a learned rejection beats the catalog', () {
      final resolution = _resolver().resolve(
        query,
        overrides: ModelCapabilityOverrides(
          learnedRejections: {
            key: {_a: DateTime.utc(2026, 9, 22)},
          },
        ),
      );
      expect(
        resolution.decisionFor(_a),
        const CapabilityDecision(false, CapabilitySource.learnedRejection),
      );
      // Detection is kept so settings can still show what Auto found.
      expect(resolution.detected[_a], const CapabilityDecision(true, _catalog));
      expect(
        resolution.decisionFor(_v),
        const CapabilityDecision(true, _catalog),
      );
    });

    test('a user override beats a learned rejection and detection', () {
      final resolution = _resolver().resolve(
        query,
        overrides: ModelCapabilityOverrides(
          user: {
            key: {_a: true, _v: false},
          },
          learnedRejections: {
            key: {_a: DateTime.utc(2026, 9, 22)},
          },
        ),
      );
      expect(
        resolution.decisionFor(_a),
        const CapabilityDecision(true, CapabilitySource.userOverride),
      );
      expect(
        resolution.decisionFor(_v),
        const CapabilityDecision(false, CapabilitySource.userOverride),
      );
    });

    test('a transport limit beats even a user override', () {
      final resolution = _resolver().resolve(
        query,
        overrides: const ModelCapabilityOverrides(
          user: {
            key: {_t: true},
          },
        ),
      );
      expect(
        resolution.decisionFor(_t),
        const CapabilityDecision(false, _transport),
      );
    });

    test('a user override can enable an input on an unknown model', () {
      final resolution = _resolver().resolve(
        _query(ApiProviderType.selfHosted, 'endpoint-1/qwen2.5vl:7b'),
        overrides: const ModelCapabilityOverrides(
          user: {
            'selfHosted:endpoint-1/qwen2.5vl:7b': {_v: true},
          },
        ),
      );
      expect(
        resolution.decisionFor(_v),
        const CapabilityDecision(true, CapabilitySource.userOverride),
      );
    });

    test('overrides re-layer over a stored detection without refetching', () {
      final model = UnifiedModel.fromGemini(
        const GeminiModel(id: 'gemini-3.8-flash', name: 'Gemini 3.8 Flash'),
        resolver: _resolver(),
      );
      expect(model.supportsAudio, isTrue);

      final rejected = model.withCapabilityOverrides(
        ModelCapabilityOverrides(
          learnedRejections: {
            key: {_a: DateTime.utc(2026, 9, 22)},
          },
        ),
      );
      expect(rejected.supportsAudio, isFalse);
      expect(rejected.supportsFiles, isTrue);

      final restored = rejected.withCapabilityOverrides(
        ModelCapabilityOverrides.none,
      );
      expect(restored.supportsAudio, isTrue);
    });
  });

  group('UnifiedModel factories', () {
    test('fromGemini reports audio and file support for gemini-3.8-flash', () {
      final model = UnifiedModel.fromGemini(
        const GeminiModel(
          id: 'gemini-3.8-flash',
          name: 'Gemini 3.8 Flash',
          supportedMethods: ['generateContent', 'streamGenerateContent'],
        ),
      );
      expect(model.supportsAudio, isTrue);
      expect(model.supportsFiles, isTrue);
      expect(model.supportsVision, isTrue);
      expect(model.supportsTools, isFalse);
    });

    test('fromOpenAI resolves gpt-4o images and no raw audio', () {
      final model = UnifiedModel.fromOpenAI(
        const OpenAIModel(id: 'gpt-4o', name: 'Gpt 4o', ownedBy: 'openai'),
        resolver: _resolver(),
      );
      expect(model.supportsVision, isTrue);
      expect(model.supportsAudio, isFalse);
      expect(model.supportsFiles, isFalse);
    });

    test('fromSelfHosted keeps its historical tool default', () {
      final model = UnifiedModel.fromSelfHosted(
        const SelfHostedModel(
          id: 'llama3.1:8b',
          endpointId: 'endpoint-1',
          endpointName: 'Home',
        ),
      );
      expect(model.supportsTools, isTrue);
      expect(model.supportsVision, isFalse);
      expect(
        model.capabilities!.decisionFor(_t),
        const CapabilityDecision(true, _default),
      );
    });

    test('fromOpenRouter keeps declared flags', () {
      final model = UnifiedModel.fromOpenRouter(_openRouterCatalog[2]);
      expect(model.supportsVision, isTrue);
      expect(model.supportsAudio, isFalse);
      expect(model.supportsFiles, isTrue);
      expect(model.supportsTools, isTrue);
    });
  });

  group('openRouterCatalogId', () {
    test('maps direct ids onto OpenRouter ids', () {
      expect(
        openRouterCatalogId(ApiProviderType.google, 'gemini-3.8-flash'),
        'google/gemini-3.8-flash',
      );
      expect(
        openRouterCatalogId(ApiProviderType.google, 'models/gemini-3.8-flash'),
        'google/gemini-3.8-flash',
      );
      expect(
        openRouterCatalogId(ApiProviderType.openAi, 'gpt-4o'),
        'openai/gpt-4o',
      );
      expect(openRouterCatalogId(ApiProviderType.openAi, 'o3'), 'openai/o3');
      // OpenRouter ids are already namespaced: no twin to compute.
      expect(
        openRouterCatalogId(
          ApiProviderType.openRouter,
          'google/gemini-3.8-flash',
        ),
        isNull,
      );
      expect(
        openRouterCatalogIdCandidates(
          ApiProviderType.openRouter,
          'google/gemini-3.8-flash',
        ),
        ['google/gemini-3.8-flash'],
      );
      expect(
        openRouterCatalogId(
          ApiProviderType.selfHosted,
          'endpoint-1/llama3.1:8b',
        ),
        isNull,
      );
    });

    test('offers snapshot-stripped bases after the exact id', () {
      expect(
        openRouterCatalogIdCandidates(
          ApiProviderType.openAi,
          'gpt-4o-2024-08-06',
        ),
        ['openai/gpt-4o-2024-08-06', 'openai/gpt-4o'],
      );
      expect(
        openRouterCatalogIdCandidates(
          ApiProviderType.google,
          'gemini-2.5-flash-preview-05-20',
        ),
        [
          'google/gemini-2.5-flash-preview-05-20',
          'google/gemini-2.5-flash-preview',
        ],
      );
      expect(
        openRouterCatalogIdCandidates(
          ApiProviderType.openAi,
          'ft:gpt-4o-mini-2024-07-18:acme::abc123',
        ),
        [
          'openai/ft:gpt-4o-mini-2024-07-18:acme::abc123',
          'openai/gpt-4o-mini-2024-07-18',
          'openai/gpt-4o-mini',
        ],
      );
    });

    test('the catalog index cross-references direct models', () {
      final index = OpenRouterCatalogIndex(_openRouterCatalog);
      expect(
        index.crossReference(ApiProviderType.google, 'gemini-3.8-flash')?.id,
        'google/gemini-3.8-flash',
      );
      expect(
        index.crossReference(ApiProviderType.openAi, 'gpt-4o-2024-08-06')?.id,
        'openai/gpt-4o',
      );
      expect(
        index.crossReference(ApiProviderType.google, 'gemini-9.0-pro'),
        isNull,
      );
    });

    test('a fine-tuned OpenAI id resolves through its base model', () {
      final resolution = _resolver().resolve(
        _query(
          ApiProviderType.openAi,
          'ft:gpt-4o-mini-2024-07-18:acme::abc123',
        ),
      );
      expect(
        resolution.decisionFor(_v),
        const CapabilityDecision(true, _catalog),
      );
    });
  });

  group('ModelVersion', () {
    test('compares numerically, never as text', () {
      const v = ModelVersion.parse;
      expect(v('3.10') > v('3.8'), isTrue);
      expect(v('3.8') > v('3.10'), isFalse);
      expect(v('4') == v('4.0'), isTrue);
      expect(v('4').hashCode, v('4.0').hashCode);
      expect(v('2.5') < v('3'), isTrue);
      expect(v('20') > v('3.8'), isTrue);
      expect(ModelVersion.tryParse('3.x'), isNull);
    });

    test('parses family, version and tags from ids', () {
      final gemini = ParsedModelId.parse('google', 'gemini-3.8-flash')!;
      expect(gemini.family, 'gemini');
      expect(gemini.version, ModelVersion.parse('3.8'));
      expect(gemini.tags, {'flash'});

      final mini = ParsedModelId.parse('openai', 'gpt-4o-mini')!;
      expect(mini.family, 'gpt');
      expect(mini.version, ModelVersion.parse('4'));
      expect(mini.tags, {'o', 'mini'});

      final o3 = ParsedModelId.parse('openai', 'o3')!;
      expect(o3.family, 'o');
      expect(o3.version, ModelVersion.parse('3'));

      final alias = ParsedModelId.parse('google', 'gemini-flash-latest')!;
      expect(alias.version, isNull);

      expect(ParsedModelId.parse('openai', 'dall-e-3'), isNull);
    });

    test('gemini-3.10 is newer than the table and inherits', () {
      final match = ModelCapabilityTable.bundled.lookup(
        ParsedModelId.parse('google', 'gemini-3.10-flash')!,
      )!;
      expect(match.inherited, isTrue);
      expect(match.rule.capabilities[_a], isTrue);
      final known = ModelCapabilityTable.bundled.lookup(
        ParsedModelId.parse('google', 'gemini-3.8-flash')!,
      )!;
      expect(known.inherited, isFalse);
    });
  });

  group('ModelCapabilityTable', () {
    test('the bundled revision round-trips through the refresh format', () {
      final table = ModelCapabilityTable.fromJson(
        bundledModelCapabilityTableJson,
      );
      expect(table.schemaVersion, ModelCapabilityTable.supportedSchemaVersion);
      expect(table.rules, isNotEmpty);
    });

    test('a table naming tools is rejected: tools need provider data', () {
      expect(
        () => ModelCapabilityTable.fromJson({
          'schemaVersion': 1,
          'revision': 'test',
          'families': const [],
          'rules': [
            {
              'vendor': 'google',
              'family': 'gemini',
              'minVersion': '1.0',
              'capabilities': {'tools': true},
            },
          ],
        }),
        throwsFormatException,
      );
    });

    test('an unknown schema version is rejected', () {
      expect(
        () => ModelCapabilityTable.fromJson({
          'schemaVersion': 2,
          'revision': 'future',
          'families': const [],
          'rules': const [],
        }),
        throwsFormatException,
      );
    });
  });
}
