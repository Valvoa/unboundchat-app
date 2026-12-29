// SPDX-License-Identifier: MIT
import 'dart:convert';

/// A saved preset of model settings for quick application.
class ModelPreset {
  final String id;
  final String name;
  final String? modelId;
  final double? temperature;
  final int? maxTokens;
  final String? systemPrompt;
  final String? reasoningEffort;
  final DateTime createdAt;

  const ModelPreset({
    required this.id,
    required this.name,
    this.modelId,
    this.temperature,
    this.maxTokens,
    this.systemPrompt,
    this.reasoningEffort,
    required this.createdAt,
  });

  /// Create from JSON map
  factory ModelPreset.fromJson(Map<String, dynamic> json) {
    return ModelPreset(
      id: json['id'] as String,
      name: json['name'] as String,
      modelId: json['modelId'] as String?,
      temperature: (json['temperature'] as num?)?.toDouble(),
      maxTokens: json['maxTokens'] as int?,
      systemPrompt: json['systemPrompt'] as String?,
      reasoningEffort: json['reasoningEffort'] as String?,
      createdAt: DateTime.parse(json['createdAt'] as String),
    );
  }

  /// Convert to JSON map
  Map<String, dynamic> toJson() {
    return {
      'id': id,
      'name': name,
      'modelId': modelId,
      'temperature': temperature,
      'maxTokens': maxTokens,
      'systemPrompt': systemPrompt,
      'reasoningEffort': reasoningEffort,
      'createdAt': createdAt.toIso8601String(),
    };
  }

  /// Create a copy with updated fields
  ModelPreset copyWith({
    String? id,
    String? name,
    String? modelId,
    double? temperature,
    int? maxTokens,
    String? systemPrompt,
    String? reasoningEffort,
    DateTime? createdAt,
  }) {
    return ModelPreset(
      id: id ?? this.id,
      name: name ?? this.name,
      modelId: modelId ?? this.modelId,
      temperature: temperature ?? this.temperature,
      maxTokens: maxTokens ?? this.maxTokens,
      systemPrompt: systemPrompt ?? this.systemPrompt,
      reasoningEffort: reasoningEffort ?? this.reasoningEffort,
      createdAt: createdAt ?? this.createdAt,
    );
  }

  /// Encode list of presets to JSON string
  static String encodeList(List<ModelPreset> presets) {
    return jsonEncode(presets.map((p) => p.toJson()).toList());
  }

  /// Decode list of presets from JSON string
  static List<ModelPreset> decodeList(String jsonStr) {
    final list = jsonDecode(jsonStr) as List;
    return list
        .map((item) => ModelPreset.fromJson(item as Map<String, dynamic>))
        .toList();
  }
}
