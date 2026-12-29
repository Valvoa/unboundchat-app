// SPDX-License-Identifier: MIT
/// OpenRouter quality preferences, independent of the selected catalog model.
class ModelRoutingSettings {
  const ModelRoutingSettings({
    this.exactoEnabled = true,
    this.nonQuantizedOnly = false,
  });

  final bool exactoEnabled;
  final bool nonQuantizedOnly;

  /// Unknown precision keeps proprietary models eligible. This excludes known
  /// lower-precision endpoints, without claiming unknown weights are verified.
  static const preferredPrecisions = ['fp16', 'bf16', 'fp32', 'unknown'];

  Map<String, dynamic> toJson() => {
    'exactoEnabled': exactoEnabled,
    'nonQuantizedOnly': nonQuantizedOnly,
  };

  factory ModelRoutingSettings.fromJson(Map<String, dynamic> json) =>
      ModelRoutingSettings(
        exactoEnabled: json['exactoEnabled'] as bool? ?? true,
        nonQuantizedOnly: json['nonQuantizedOnly'] as bool? ?? false,
      );

  /// Applies preferences only to the wire payload; saved IDs and catalog
  /// metadata keep their original identity, including explicit :free variants.
  Map<String, dynamic> applyTo(
    Map<String, dynamic> body, {
    bool proxy = false,
  }) {
    final model = body['model'];
    final provider = <String, dynamic>{
      if (body['provider'] case final Map preferences) ...preferences,
      if (nonQuantizedOnly) 'quantizations': preferredPrecisions,
      if (proxy && exactoEnabled) 'sort': 'exacto',
    };
    return {
      ...body,
      if (!proxy && exactoEnabled && model is String)
        'model': [
          ...model.split(':').where((part) => part != 'exacto'),
          'exacto',
        ].join(':'),
      if (provider.isNotEmpty) 'provider': provider,
    };
  }
}
