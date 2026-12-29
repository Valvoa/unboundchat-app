// SPDX-License-Identifier: MIT
/// Settings for a specific model that persist across chats.
/// Supports all parameters available in OpenRouter API.
class ModelSettings {
  // Core parameters
  final double temperature;
  final int? maxTokens;
  final String?
  reasoningEffort; // null = provider default; 'none' = explicit off

  // Sampling parameters
  final double? topP; // Nucleus sampling (0-1)
  final int? topK; // Top-k sampling (>= 0)
  final double? minP; // Minimum probability threshold (0-1)
  final double? topA; // Top-a sampling (0-1)

  // Penalty parameters
  final double? frequencyPenalty; // -2.0 to 2.0
  final double? presencePenalty; // -2.0 to 2.0
  final double? repetitionPenalty; // 0.0 to 2.0

  // Other parameters
  final int? seed; // For deterministic output
  final List<String>? stopSequences; // Stop sequences

  // Context window
  final int? contextMessageLimit; // Max messages sent to API (null = unlimited)

  // Default values
  static const double fallbackTemperature = 1.0;
  static const int? defaultMaxTokens = null;
  static const String? defaultReasoningEffort = null;
  static const double? defaultTopP = null;
  static const int? defaultTopK = null;
  static const double? defaultMinP = null;
  static const double? defaultTopA = null;
  static const double? defaultFrequencyPenalty = null;
  static const double? defaultPresencePenalty = null;
  static const double? defaultRepetitionPenalty = null;
  static const int? defaultSeed = null;
  static const List<String>? defaultStopSequences = null;
  static const int defaultContextMessageLimit = 50;

  const ModelSettings({
    this.temperature = fallbackTemperature,
    this.maxTokens = defaultMaxTokens,
    this.reasoningEffort = defaultReasoningEffort,
    this.topP = defaultTopP,
    this.topK = defaultTopK,
    this.minP = defaultMinP,
    this.topA = defaultTopA,
    this.frequencyPenalty = defaultFrequencyPenalty,
    this.presencePenalty = defaultPresencePenalty,
    this.repetitionPenalty = defaultRepetitionPenalty,
    this.seed = defaultSeed,
    this.stopSequences = defaultStopSequences,
    this.contextMessageLimit = defaultContextMessageLimit,
  });

  /// Get the default temperature for a specific model
  /// Most models default to 1.0, reasoning models work best at 1.0
  static double getDefaultTemperature(String modelId) {
    final lower = modelId.toLowerCase();

    // Reasoning/thinking models - use 1.0 (they manage their own focus)
    if (lower.contains('o1') ||
        lower.contains('o3') ||
        lower.contains('deepseek-r1') ||
        lower.contains('deepseek-reasoner') ||
        lower.contains('qwq') ||
        lower.contains('thinking') ||
        lower.contains('reasoner')) {
      return 1.0;
    }

    // Code-focused models - slightly lower for more deterministic output
    if (lower.contains('codestral') ||
        lower.contains('code-') ||
        lower.contains('starcoder') ||
        lower.contains('codellama')) {
      return 0.3;
    }

    // Most general models default to 1.0
    return 1.0;
  }

  /// Create default settings for a specific model
  factory ModelSettings.defaultsForModel(String modelId) {
    return ModelSettings(temperature: getDefaultTemperature(modelId));
  }

  /// Check if any advanced parameters are set (non-default values)
  bool get hasAdvancedParameters =>
      topP != null ||
      topK != null ||
      minP != null ||
      topA != null ||
      frequencyPenalty != null ||
      presencePenalty != null ||
      repetitionPenalty != null ||
      seed != null ||
      (stopSequences != null && stopSequences!.isNotEmpty);

  ModelSettings copyWith({
    double? temperature,
    int? maxTokens,
    String? reasoningEffort,
    double? topP,
    int? topK,
    double? minP,
    double? topA,
    double? frequencyPenalty,
    double? presencePenalty,
    double? repetitionPenalty,
    int? seed,
    List<String>? stopSequences,
    int? contextMessageLimit,
    // Clear flags
    bool clearMaxTokens = false,
    bool clearReasoningEffort = false,
    bool clearTopP = false,
    bool clearTopK = false,
    bool clearMinP = false,
    bool clearTopA = false,
    bool clearFrequencyPenalty = false,
    bool clearPresencePenalty = false,
    bool clearRepetitionPenalty = false,
    bool clearSeed = false,
    bool clearStopSequences = false,
    bool clearContextMessageLimit = false,
  }) {
    return ModelSettings(
      temperature: temperature ?? this.temperature,
      maxTokens: clearMaxTokens ? null : (maxTokens ?? this.maxTokens),
      reasoningEffort: clearReasoningEffort
          ? null
          : (reasoningEffort ?? this.reasoningEffort),
      topP: clearTopP ? null : (topP ?? this.topP),
      topK: clearTopK ? null : (topK ?? this.topK),
      minP: clearMinP ? null : (minP ?? this.minP),
      topA: clearTopA ? null : (topA ?? this.topA),
      frequencyPenalty: clearFrequencyPenalty
          ? null
          : (frequencyPenalty ?? this.frequencyPenalty),
      presencePenalty: clearPresencePenalty
          ? null
          : (presencePenalty ?? this.presencePenalty),
      repetitionPenalty: clearRepetitionPenalty
          ? null
          : (repetitionPenalty ?? this.repetitionPenalty),
      seed: clearSeed ? null : (seed ?? this.seed),
      stopSequences: clearStopSequences
          ? null
          : (stopSequences ?? this.stopSequences),
      contextMessageLimit: clearContextMessageLimit
          ? null
          : (contextMessageLimit ?? this.contextMessageLimit),
    );
  }

  Map<String, dynamic> toJson() => {
    'temperature': temperature,
    if (maxTokens != null) 'maxTokens': maxTokens,
    if (reasoningEffort != null) 'reasoningEffort': reasoningEffort,
    if (topP != null) 'topP': topP,
    if (topK != null) 'topK': topK,
    if (minP != null) 'minP': minP,
    if (topA != null) 'topA': topA,
    if (frequencyPenalty != null) 'frequencyPenalty': frequencyPenalty,
    if (presencePenalty != null) 'presencePenalty': presencePenalty,
    if (repetitionPenalty != null) 'repetitionPenalty': repetitionPenalty,
    if (seed != null) 'seed': seed,
    if (stopSequences != null && stopSequences!.isNotEmpty)
      'stopSequences': stopSequences,
    if (contextMessageLimit != null) 'contextMessageLimit': contextMessageLimit,
  };

  factory ModelSettings.fromJson(
    Map<String, dynamic> json, {
    String? modelId,
  }) => ModelSettings(
    temperature:
        (json['temperature'] as num?)?.toDouble() ??
        (modelId != null
            ? getDefaultTemperature(modelId)
            : fallbackTemperature),
    maxTokens: json['maxTokens'] as int?,
    reasoningEffort: json['reasoningEffort'] as String?,
    topP: (json['topP'] as num?)?.toDouble(),
    topK: json['topK'] as int?,
    minP: (json['minP'] as num?)?.toDouble(),
    topA: (json['topA'] as num?)?.toDouble(),
    frequencyPenalty: (json['frequencyPenalty'] as num?)?.toDouble(),
    presencePenalty: (json['presencePenalty'] as num?)?.toDouble(),
    repetitionPenalty: (json['repetitionPenalty'] as num?)?.toDouble(),
    seed: json['seed'] as int?,
    stopSequences: (json['stopSequences'] as List<dynamic>?)
        ?.map((e) => e as String)
        .toList(),
    contextMessageLimit: json['contextMessageLimit'] as int?,
  );

  static ModelSettings defaults() => const ModelSettings();

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ModelSettings &&
          runtimeType == other.runtimeType &&
          temperature == other.temperature &&
          maxTokens == other.maxTokens &&
          reasoningEffort == other.reasoningEffort &&
          topP == other.topP &&
          topK == other.topK &&
          minP == other.minP &&
          topA == other.topA &&
          frequencyPenalty == other.frequencyPenalty &&
          presencePenalty == other.presencePenalty &&
          repetitionPenalty == other.repetitionPenalty &&
          seed == other.seed &&
          _listEquals(stopSequences, other.stopSequences) &&
          contextMessageLimit == other.contextMessageLimit;

  @override
  int get hashCode => Object.hash(
    temperature,
    maxTokens,
    reasoningEffort,
    topP,
    topK,
    minP,
    topA,
    frequencyPenalty,
    presencePenalty,
    repetitionPenalty,
    seed,
    stopSequences != null ? Object.hashAll(stopSequences!) : null,
    contextMessageLimit,
  );

  static bool _listEquals(List<String>? a, List<String>? b) {
    if (a == null && b == null) return true;
    if (a == null || b == null) return false;
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }
}
