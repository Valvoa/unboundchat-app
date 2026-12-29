// SPDX-License-Identifier: MIT
import '../../../../services/api/openrouter_service.dart' show OpenRouterModel;
import '../../../../services/chat/openrouter_catalog_id.dart';
import '../../domain/model_capability.dart';
import 'model_capability_table.dart';
import 'model_family_id.dart';

/// The OpenRouter catalog indexed for cross-referencing direct models.
///
/// This is the shared lookup for anything a direct provider does not publish
/// but OpenRouter does for the same model: input capabilities here, and
/// Google-direct pricing via [crossReference].
class OpenRouterCatalogIndex {
  OpenRouterCatalogIndex(Iterable<OpenRouterModel> models)
    : _byId = {for (final model in models) model.id.toLowerCase(): model};

  OpenRouterCatalogIndex._empty() : _byId = const {};

  static final empty = OpenRouterCatalogIndex._empty();

  final Map<String, OpenRouterModel> _byId;

  bool get isEmpty => _byId.isEmpty;
  int get length => _byId.length;

  /// The OpenRouter entry describing the direct model [id] of [provider],
  /// trying the exact normalized id before its snapshot-stripped base.
  OpenRouterModel? crossReference(ApiProviderType provider, String id) {
    for (final candidate in openRouterCatalogIdCandidates(provider, id)) {
      final model = _byId[candidate.toLowerCase()];
      if (model != null) return model;
    }
    return null;
  }

  /// The capabilities an OpenRouter entry declares.
  static Map<ModelCapability, bool> declaredCapabilities(
    OpenRouterModel model,
  ) => {
    ModelCapability.vision: model.supportsVision,
    ModelCapability.audio: model.supportsAudio,
    ModelCapability.files: model.supportsFiles,
    ModelCapability.tools: model.supportsTools,
  };
}

/// What the resolver needs to know about one catalog model.
class ModelCapabilityQuery {
  const ModelCapabilityQuery({
    required this.provider,
    required this.id,
    this.declared = const {},
  });

  final ApiProviderType provider;

  /// The provider-native id (for self-hosted: `endpointId/model`).
  final String id;

  /// Capabilities the provider itself published for this model.
  final Map<ModelCapability, bool> declared;

  String get modelKey => '${provider.name}:$id';
}

/// Resolves each capability flag from ranked sources and records which one
/// won.
///
/// Detection, highest rank first: provider-declared data, the OpenRouter
/// catalog entry for the same model, the bundled family/version table, then
/// the provider default. On top of detection: the transport limit, the
/// user's explicit override, then a learned provider rejection.
class ModelCapabilityResolver {
  const ModelCapabilityResolver({required this.table, required this.catalog});

  ModelCapabilityResolver.bundled()
    : table = ModelCapabilityTable.bundled,
      catalog = OpenRouterCatalogIndex.empty;

  final ModelCapabilityTable table;
  final OpenRouterCatalogIndex catalog;

  /// Inputs each transport can actually carry. A request converter rejects
  /// anything else, so no source may switch it on.
  static Set<ModelCapability> transportCapabilities(ApiProviderType provider) =>
      switch (provider) {
        ApiProviderType.openRouter => ModelCapability.values.toSet(),
        ApiProviderType.google => const {
          ModelCapability.vision,
          ModelCapability.audio,
          ModelCapability.files,
        },
        ApiProviderType.openAi => const {
          ModelCapability.vision,
          ModelCapability.audio,
        },
        ApiProviderType.chatGpt => const {
          ModelCapability.vision,
          ModelCapability.tools,
        },
        ApiProviderType.selfHosted => const {
          ModelCapability.vision,
          ModelCapability.audio,
          ModelCapability.tools,
        },
      };

  ModelCapabilityResolution resolve(
    ModelCapabilityQuery query, {
    ModelCapabilityOverrides overrides = ModelCapabilityOverrides.none,
  }) {
    final crossReference = _crossReferenceable(query.provider)
        ? catalog.crossReference(query.provider, query.id)
        : null;
    final catalogCapabilities = crossReference == null
        ? const <ModelCapability, bool>{}
        : OpenRouterCatalogIndex.declaredCapabilities(crossReference);
    final tableMatch = _tableMatch(query);

    final detected = <ModelCapability, CapabilityDecision>{};
    for (final capability in ModelCapability.values) {
      detected[capability] = _detect(
        query,
        capability,
        catalogCapabilities,
        tableMatch,
      );
    }
    return applyOverrides(
      provider: query.provider,
      modelKey: query.modelKey,
      detected: detected,
      overrides: overrides,
    );
  }

  /// Layers transport limits, user overrides and learned rejections over an
  /// existing detection, so overrides can change without refetching.
  static ModelCapabilityResolution applyOverrides({
    required ApiProviderType provider,
    required String modelKey,
    required Map<ModelCapability, CapabilityDecision> detected,
    required ModelCapabilityOverrides overrides,
  }) {
    final transport = transportCapabilities(provider);
    final user = overrides.userFor(modelKey);
    final effective = <ModelCapability, CapabilityDecision>{};
    for (final capability in ModelCapability.values) {
      final base =
          detected[capability] ??
          const CapabilityDecision(false, CapabilitySource.providerDefault);
      final userValue = user[capability];
      if (!transport.contains(capability)) {
        effective[capability] = const CapabilityDecision(
          false,
          CapabilitySource.transportUnsupported,
        );
      } else if (userValue != null) {
        effective[capability] = CapabilityDecision(
          userValue,
          CapabilitySource.userOverride,
        );
      } else if (base.supported && overrides.isRejected(modelKey, capability)) {
        effective[capability] = const CapabilityDecision(
          false,
          CapabilitySource.learnedRejection,
        );
      } else {
        effective[capability] = base;
      }
    }
    return ModelCapabilityResolution(
      detected: Map.unmodifiable(detected),
      effective: Map.unmodifiable(effective),
    );
  }

  // OpenRouter models carry their own data; self-hosted ids are arbitrary
  // local names with no catalog or family meaning.
  static bool _crossReferenceable(ApiProviderType provider) =>
      provider == ApiProviderType.google || provider == ApiProviderType.openAi;

  // Every catalog-shaped id (`google/gemini-3.8-flash`) names its vendor and
  // family, so OpenRouter models without declared data can use the table too.
  // The first candidate that parses wins: an OpenAI fine-tune id only parses
  // once reduced to its base model.
  CapabilityTableMatch? _tableMatch(ModelCapabilityQuery query) {
    final parsed = _parsedId(query.provider, query.id);
    return parsed == null ? null : table.lookup(parsed);
  }

  static ParsedModelId? _parsedId(ApiProviderType provider, String id) {
    if (provider == ApiProviderType.selfHosted) return null;
    for (final candidate in openRouterCatalogIdCandidates(provider, id)) {
      final slash = candidate.indexOf('/');
      if (slash <= 0) continue;
      final parsed = ParsedModelId.parse(
        candidate.substring(0, slash).toLowerCase(),
        candidate.substring(slash + 1).split(':').first,
      );
      if (parsed != null) return parsed;
    }
    return null;
  }

  /// Whether the direct model [id] reasons before answering, for providers
  /// that publish no such flag: the OpenRouter catalog entry for the same
  /// model first, then [familySupportsReasoning]. Unknown families and
  /// self-hosted ids are not assumed to reason.
  bool supportsReasoning(ApiProviderType provider, String id) {
    final crossReference = _crossReferenceable(provider)
        ? catalog.crossReference(provider, id)
        : null;
    if (crossReference != null) return crossReference.supportsReasoning;
    final parsed = _parsedId(provider, id);
    return parsed != null && familySupportsReasoning(parsed);
  }

  CapabilityDecision _detect(
    ModelCapabilityQuery query,
    ModelCapability capability,
    Map<ModelCapability, bool> catalogCapabilities,
    CapabilityTableMatch? tableMatch,
  ) {
    final declared = query.declared[capability];
    if (declared != null) {
      return CapabilityDecision(declared, CapabilitySource.providerDeclared);
    }
    // Tools stay conservative: only the provider's own data confirms them.
    if (capability != ModelCapability.tools) {
      final fromCatalog = catalogCapabilities[capability];
      if (fromCatalog != null) {
        return CapabilityDecision(
          fromCatalog,
          CapabilitySource.openRouterCatalog,
        );
      }
      final fromTable = tableMatch?.rule.capabilities[capability];
      if (fromTable != null) {
        return CapabilityDecision(
          fromTable,
          tableMatch!.inherited
              ? CapabilitySource.familyInheritance
              : CapabilitySource.bundledTable,
        );
      }
    }
    return CapabilityDecision(
      _providerDefault(query.provider, capability),
      CapabilitySource.providerDefault,
    );
  }

  // Self-hosted servers keep their historical tool default: requests degrade
  // gracefully, and a rejection is now learned per model.
  static bool _providerDefault(
    ApiProviderType provider,
    ModelCapability capability,
  ) =>
      provider == ApiProviderType.selfHosted &&
      capability == ModelCapability.tools;
}
