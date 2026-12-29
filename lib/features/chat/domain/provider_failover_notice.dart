// SPDX-License-Identifier: MIT
import 'dart:convert';

/// Records that an assistant reply came from a different provider than the
/// one the user selected, after that provider refused the request as
/// overloaded. Stored in the reply's request metadata under [metadataKey] so
/// the notice survives reloads and sync.
///
/// Holds provider tokens only (`ApiProviderType.name`), never content.
final class ProviderFailoverNotice {
  const ProviderFailoverNotice({
    required this.fromProvider,
    required this.toProvider,
    required this.modelId,
  });

  static const metadataKey = 'providerFailover';

  /// Provider the user selected, e.g. `google`.
  final String fromProvider;

  /// Provider that answered, e.g. `openRouter`.
  final String toProvider;

  /// Model id on [toProvider] that produced the reply.
  final String modelId;

  Map<String, String> toJson() => {
    'from': fromProvider,
    'to': toProvider,
    'modelId': modelId,
  };

  /// Reads the notice from decoded message metadata, if present and valid.
  static ProviderFailoverNotice? fromMetadata(Map<String, dynamic>? metadata) {
    final raw = metadata?[metadataKey];
    if (raw is! Map) return null;
    final from = raw['from'];
    final to = raw['to'];
    final modelId = raw['modelId'];
    if (from is! String || to is! String || from.isEmpty || to.isEmpty) {
      return null;
    }
    return ProviderFailoverNotice(
      fromProvider: from,
      toProvider: to,
      modelId: modelId is String ? modelId : '',
    );
  }

  /// [existing] metadata JSON with this notice added. Returns null when the
  /// existing metadata is not a JSON object, so it is never overwritten.
  /// Throws [FormatException] for malformed JSON.
  String? mergeInto(String? existing) {
    if (existing == null || existing.trim().isEmpty) {
      return jsonEncode({metadataKey: toJson()});
    }
    final decoded = jsonDecode(existing);
    if (decoded is! Map) return null;
    return jsonEncode({
      for (final entry in decoded.entries) entry.key.toString(): entry.value,
      metadataKey: toJson(),
    });
  }
}

/// User-facing brand for a provider token. Brand names are not translated.
String providerFailoverBrandName(String providerToken) =>
    switch (providerToken) {
      'google' => 'Google Gemini',
      'openRouter' => 'OpenRouter',
      'openAi' => 'OpenAI',
      _ => providerToken,
    };
