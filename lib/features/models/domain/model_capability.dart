// SPDX-License-Identifier: MIT
/// Input capabilities the app gates features on.
///
/// Each one is resolved per model by `ModelCapabilityResolver` from ranked
/// sources, so a gate never depends on guessing from the model id.
enum ModelCapability {
  /// Image input (attachments, OCR tools).
  vision('vision'),

  /// Audio input. Voice messages are transcribed by the helper model, so this
  /// only gates recording without a helper and audio title generation.
  audio('audio'),

  /// Native document input (PDF as a file part).
  files('files'),

  /// Tool/function calling.
  tools('tools');

  const ModelCapability(this.key);

  /// Stable persistence and log key. Never rename: stored overrides use it.
  final String key;

  static ModelCapability? fromKey(String key) {
    for (final capability in values) {
      if (capability.key == key) return capability;
    }
    return null;
  }
}

/// Where a capability decision came from, in precedence order.
enum CapabilitySource {
  /// The app cannot carry this input to the provider at all.
  transportUnsupported,

  /// The user set the capability explicitly in model settings.
  userOverride,

  /// The provider rejected a request that used this input.
  learnedRejection,

  /// The provider's own structured model data (OpenRouter modalities and
  /// supported parameters).
  providerDeclared,

  /// The same model's entry in the OpenRouter catalog, found by id
  /// normalization.
  openRouterCatalog,

  /// The bundled capability table matched the model's family and version.
  bundledTable,

  /// The model is newer than, or unversioned relative to, the bundled table
  /// and inherits the newest known member of its family.
  familyInheritance,

  /// No source knew the model; the provider's conservative default applies.
  providerDefault,
}

/// One resolved capability value and the source that won.
class CapabilityDecision {
  const CapabilityDecision(this.supported, this.source);

  final bool supported;
  final CapabilitySource source;

  @override
  bool operator ==(Object other) =>
      other is CapabilityDecision &&
      other.supported == supported &&
      other.source == source;

  @override
  int get hashCode => Object.hash(supported, source);

  @override
  String toString() => 'CapabilityDecision($supported, ${source.name})';
}

/// The capability picture for one model.
///
/// [detected] is what the automatic sources concluded; [effective] adds the
/// user's overrides, learned rejections and transport limits on top. Keeping
/// both lets overrides be re-applied without refetching the catalog, and lets
/// settings show what "Auto" currently means.
class ModelCapabilityResolution {
  const ModelCapabilityResolution({
    required this.detected,
    required this.effective,
  });

  final Map<ModelCapability, CapabilityDecision> detected;
  final Map<ModelCapability, CapabilityDecision> effective;

  bool supports(ModelCapability capability) =>
      effective[capability]?.supported ?? false;

  CapabilityDecision? decisionFor(ModelCapability capability) =>
      effective[capability];
}

/// Persisted per-model corrections applied over detection.
///
/// Keys are `UnifiedModel.uniqueKey` values (`provider:id`).
class ModelCapabilityOverrides {
  const ModelCapabilityOverrides({
    this.user = const {},
    this.learnedRejections = const {},
  });

  static const none = ModelCapabilityOverrides();

  /// Explicit user choices; absent means "Auto".
  final Map<String, Map<ModelCapability, bool>> user;

  /// Capabilities a provider rejected, with when that was learned.
  final Map<String, Map<ModelCapability, DateTime>> learnedRejections;

  Map<ModelCapability, bool> userFor(String modelKey) =>
      user[modelKey] ?? const {};

  bool isRejected(String modelKey, ModelCapability capability) =>
      learnedRejections[modelKey]?.containsKey(capability) ?? false;

  bool get isEmpty => user.isEmpty && learnedRejections.isEmpty;
}
