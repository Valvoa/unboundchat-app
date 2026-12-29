// SPDX-License-Identifier: MIT
part of 'model_repository.dart';

/// Unified model that can come from any provider
class UnifiedModel {
  final String id;
  final String name;
  final ApiProviderType provider;
  final int? contextLength;
  final bool supportsVision;
  final bool supportsImageGeneration;
  final bool supportsReasoning;
  final bool? _declaredSupportsReasoning;
  final bool supportsAudio; // Whether the model accepts audio input
  final bool supportsAudioOutput; // Whether the model produces audio output
  final bool supportsFiles; // Whether the model accepts file/document input
  final bool supportsTools; // Whether the model supports tool/function calling
  final bool supportsZdr; // Zero Data Retention support
  final double? webSearchPricing; // Per search operation cost (OpenRouter only)
  final double? promptPricing; // $/token (OpenRouter only — null otherwise)
  final double? completionPricing; // $/token (OpenRouter only — null otherwise)

  /// How the vision/audio/files/tools flags were decided, when they came
  /// from [ModelCapabilityResolver]; null for hand-built models.
  final ModelCapabilityResolution? capabilities;

  const UnifiedModel({
    required this.id,
    required this.name,
    required this.provider,
    this.contextLength,
    this.supportsVision = false,
    this.supportsImageGeneration = false,
    this.supportsReasoning = false,
    this.supportsAudio = false,
    this.supportsAudioOutput = false,
    this.supportsFiles = false,
    this.supportsTools = false,
    this.supportsZdr = false,
    this.webSearchPricing,
    this.promptPricing,
    this.completionPricing,
    this.capabilities,
    bool? declaredSupportsReasoning,
  }) : _declaredSupportsReasoning = declaredSupportsReasoning;

  /// Create from OpenRouter model
  factory UnifiedModel.fromOpenRouter(
    OpenRouterModel model, {
    ModelCapabilityResolver? resolver,
    ModelCapabilityOverrides overrides = ModelCapabilityOverrides.none,
  }) {
    final capabilities = (resolver ?? ModelCapabilityResolver.bundled())
        .resolve(
          ModelCapabilityQuery(
            provider: ApiProviderType.openRouter,
            id: model.id,
            declared: OpenRouterCatalogIndex.declaredCapabilities(model),
          ),
          overrides: overrides,
        );
    return UnifiedModel(
      id: model.id,
      name: model.name,
      provider: ApiProviderType.openRouter,
      contextLength: model.contextLength,
      supportsVision: capabilities.supports(ModelCapability.vision),
      supportsImageGeneration: model.supportsImageGeneration,
      supportsReasoning: model.supportsReasoning,
      supportsAudio: capabilities.supports(ModelCapability.audio),
      supportsAudioOutput: model.supportsAudioOutput,
      supportsFiles: capabilities.supports(ModelCapability.files),
      supportsTools: capabilities.supports(ModelCapability.tools),
      supportsZdr: model.supportsZdr,
      webSearchPricing: model.webSearchPricing,
      promptPricing: model.promptPricing,
      completionPricing: model.completionPricing,
      capabilities: capabilities,
    );
  }

  /// Create from OpenAI model
  factory UnifiedModel.fromOpenAI(
    OpenAIModel model, {
    ModelCapabilityResolver? resolver,
    ModelCapabilityOverrides overrides = ModelCapabilityOverrides.none,
  }) {
    final effectiveResolver = resolver ?? ModelCapabilityResolver.bundled();
    final capabilities = effectiveResolver.resolve(
      ModelCapabilityQuery(provider: ApiProviderType.openAi, id: model.id),
      overrides: overrides,
    );
    // /v1/models publishes no reasoning flag, so it comes from the catalog
    // cross-reference or the model's family and version.
    final supportsReasoning = effectiveResolver.supportsReasoning(
      ApiProviderType.openAi,
      model.id,
    );
    return UnifiedModel(
      id: model.id,
      name: model.name,
      provider: ApiProviderType.openAi,
      contextLength: model.contextLength,
      supportsVision: capabilities.supports(ModelCapability.vision),
      supportsReasoning: supportsReasoning,
      supportsAudio: capabilities.supports(ModelCapability.audio),
      supportsFiles: capabilities.supports(ModelCapability.files),
      supportsTools: capabilities.supports(ModelCapability.tools),
      supportsZdr:
          false, // OpenAI direct doesn't have ZDR info from our endpoint
      capabilities: capabilities,
    );
  }

  /// Create from Google Gemini model
  factory UnifiedModel.fromGemini(
    GeminiModel model, {
    ModelCapabilityResolver? resolver,
    ModelCapabilityOverrides overrides = ModelCapabilityOverrides.none,
  }) {
    // ListModels' supportedGenerationMethods only says whether a model can
    // chat; it publishes no input modalities, so every input flag comes from
    // the resolver's cross-reference and family table.
    final effectiveResolver = resolver ?? ModelCapabilityResolver.bundled();
    final capabilities = effectiveResolver.resolve(
      ModelCapabilityQuery(provider: ApiProviderType.google, id: model.id),
      overrides: overrides,
    );
    return UnifiedModel(
      id: model.id,
      name: model.name,
      provider: ApiProviderType.google,
      contextLength: model.contextLength,
      supportsVision: capabilities.supports(ModelCapability.vision),
      supportsImageGeneration: false, // Gemini image gen not yet supported
      // ListModels' own `thinking` flag wins when the API sends it.
      declaredSupportsReasoning: model.thinking,
      supportsReasoning:
          model.thinking ??
          effectiveResolver.supportsReasoning(ApiProviderType.google, model.id),
      supportsAudio: capabilities.supports(ModelCapability.audio),
      supportsFiles: capabilities.supports(ModelCapability.files),
      supportsTools: capabilities.supports(ModelCapability.tools),
      supportsZdr: false, // Google direct doesn't have ZDR info
      capabilities: capabilities,
    );
  }

  /// Create from self-hosted model
  factory UnifiedModel.fromSelfHosted(
    SelfHostedModel model, {
    ModelCapabilityResolver? resolver,
    ModelCapabilityOverrides overrides = ModelCapabilityOverrides.none,
  }) {
    final capabilities = (resolver ?? ModelCapabilityResolver.bundled())
        .resolve(
          ModelCapabilityQuery(
            provider: ApiProviderType.selfHosted,
            id: model.compoundId,
          ),
          overrides: overrides,
        );
    return UnifiedModel(
      id: model.compoundId,
      name: model.displayName,
      provider: ApiProviderType.selfHosted,
      supportsVision: capabilities.supports(ModelCapability.vision),
      supportsAudio: capabilities.supports(ModelCapability.audio),
      supportsFiles: capabilities.supports(ModelCapability.files),
      supportsTools: capabilities.supports(ModelCapability.tools),
      capabilities: capabilities,
    );
  }

  /// This model with [overrides] re-applied over its detected capabilities.
  /// A supplied [resolver] refreshes detection against the current catalog.
  ///
  /// Hand-built models without a resolution are returned unchanged.
  UnifiedModel withCapabilityOverrides(
    ModelCapabilityOverrides overrides, {
    ModelCapabilityResolver? resolver,
  }) {
    final current = capabilities;
    if (current == null) return this;
    final next =
        resolver?.resolve(
          ModelCapabilityQuery(provider: provider, id: id),
          overrides: overrides,
        ) ??
        ModelCapabilityResolver.applyOverrides(
          provider: provider,
          modelKey: uniqueKey,
          detected: current.detected,
          overrides: overrides,
        );
    return UnifiedModel(
      id: id,
      name: name,
      provider: provider,
      contextLength: contextLength,
      supportsVision: next.supports(ModelCapability.vision),
      supportsImageGeneration: supportsImageGeneration,
      declaredSupportsReasoning: _declaredSupportsReasoning,
      supportsReasoning: resolver == null
          ? supportsReasoning
          : _declaredSupportsReasoning ??
                resolver.supportsReasoning(provider, id),
      supportsAudio: next.supports(ModelCapability.audio),
      supportsAudioOutput: supportsAudioOutput,
      supportsFiles: next.supports(ModelCapability.files),
      supportsTools: next.supports(ModelCapability.tools),
      supportsZdr: supportsZdr,
      webSearchPricing: webSearchPricing,
      promptPricing: promptPricing,
      completionPricing: completionPricing,
      capabilities: next,
    );
  }

  /// Display name with provider
  String get displayNameWithProvider => '$name (${provider.displayName})';

  /// Unique key combining provider and id
  String get uniqueKey => '${provider.name}:$id';
}
