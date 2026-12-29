// SPDX-License-Identifier: MIT
// Family/version parsing for the bundled capability table. Mapping a direct
// id onto its OpenRouter id lives in `services/chat/openrouter_catalog_id.dart`
// so capabilities, failover and pricing share one normalizer.

/// A dotted numeric model version compared numerically, never as text:
/// `3.10` is newer than `3.8`, and `4` equals `4.0`.
class ModelVersion implements Comparable<ModelVersion> {
  const ModelVersion(this.parts);

  final List<int> parts;

  static final _pattern = RegExp(r'^\d+(\.\d+)*$');

  static ModelVersion? tryParse(String text) {
    if (!_pattern.hasMatch(text)) return null;
    return ModelVersion(text.split('.').map(int.parse).toList());
  }

  static ModelVersion parse(String text) {
    final version = tryParse(text);
    if (version == null) throw FormatException('Invalid model version', text);
    return version;
  }

  @override
  int compareTo(ModelVersion other) {
    final length = parts.length > other.parts.length
        ? parts.length
        : other.parts.length;
    for (var i = 0; i < length; i++) {
      final a = i < parts.length ? parts[i] : 0;
      final b = i < other.parts.length ? other.parts[i] : 0;
      if (a != b) return a.compareTo(b);
    }
    return 0;
  }

  bool operator <(ModelVersion other) => compareTo(other) < 0;
  bool operator <=(ModelVersion other) => compareTo(other) <= 0;
  bool operator >(ModelVersion other) => compareTo(other) > 0;
  bool operator >=(ModelVersion other) => compareTo(other) >= 0;

  @override
  bool operator ==(Object other) =>
      other is ModelVersion && compareTo(other) == 0;

  @override
  int get hashCode {
    var end = parts.length;
    while (end > 0 && parts[end - 1] == 0) {
      end--;
    }
    return Object.hashAll(parts.take(end));
  }

  @override
  String toString() => parts.join('.');
}

/// A model id split into vendor, family, version and descriptive tags.
///
/// `gemini-3.8-flash` → (google, gemini, 3.8, {flash});
/// `gpt-4o-mini` → (openai, gpt, 4, {o, mini}); `o3` → (openai, o, 3, {}).
/// [version] is null for aliases such as `gemini-flash-latest`, which then
/// inherit the newest known family member.
class ParsedModelId {
  const ParsedModelId({
    required this.vendor,
    required this.family,
    required this.version,
    required this.tags,
  });

  final String vendor;
  final String family;
  final ModelVersion? version;
  final Set<String> tags;

  // Dates and snapshot numbers describe a build, not the model. Parameter
  // sizes stay: `gemma-3-1b` is text-only while larger Gemma 3 sizes see.
  static final _noiseToken = RegExp(r'^\d+$');

  /// Parses a vendor-scoped bare id; null when the family is unknown.
  static ParsedModelId? parse(String vendor, String bareId) {
    final id = bareId.toLowerCase();
    switch (vendor) {
      case 'google':
        return _parseGoogle(id);
      case 'openai':
        return _parseOpenAi(id);
    }
    return null;
  }

  static ParsedModelId? _parseGoogle(String id) {
    final match = RegExp(r'^(gemini|gemma)-(.*)$').firstMatch(id);
    if (match == null) return null;
    final family = match.group(1)!;
    final tokens = match.group(2)!.split('-');
    // gemma-3n-e4b-it: the family generation carries an `n` variant marker.
    final head = RegExp(r'^(\d+(?:\.\d+)*)([a-z]*)$').firstMatch(tokens.first);
    if (head == null) {
      return ParsedModelId(
        vendor: 'google',
        family: family,
        version: null,
        tags: _tags(tokens),
      );
    }
    return ParsedModelId(
      vendor: 'google',
      family: family,
      version: ModelVersion.parse(head.group(1)!),
      tags: {
        if (head.group(2)!.isNotEmpty) head.group(2)!,
        ..._tags(tokens.skip(1)),
      },
    );
  }

  static ParsedModelId? _parseOpenAi(String id) {
    final gpt = RegExp(
      r'^(?:chat)?gpt-(\d+(?:\.\d+)?)([a-z]*)(?:-(.*))?$',
    ).firstMatch(id);
    if (gpt != null) {
      return ParsedModelId(
        vendor: 'openai',
        family: 'gpt',
        version: ModelVersion.parse(gpt.group(1)!),
        tags: {
          if (gpt.group(2)!.isNotEmpty) gpt.group(2)!,
          ..._tags(gpt.group(3)?.split('-') ?? const []),
        },
      );
    }
    final oSeries = RegExp(r'^o(\d+)(?:-(.*))?$').firstMatch(id);
    if (oSeries != null) {
      return ParsedModelId(
        vendor: 'openai',
        family: 'o',
        version: ModelVersion.parse(oSeries.group(1)!),
        tags: _tags(oSeries.group(2)?.split('-') ?? const []),
      );
    }
    return null;
  }

  static Set<String> _tags(Iterable<String> tokens) => {
    for (final token in tokens)
      if (token.isNotEmpty && !_noiseToken.hasMatch(token)) token,
  };
}

/// Whether a model of this family and version reasons before answering.
///
/// Decided by family and numeric version, never by id substrings, so `o4`,
/// `gpt-5` and future `o5` or `gemini-4` ids resolve without a code change
/// and no unrelated id matches by accident. The
/// bundled capability table stays about inputs; reasoning is a separate,
/// code-owned rule until the table format grows a field for it.
bool familySupportsReasoning(ParsedModelId id) {
  final version = id.version;
  switch ((id.vendor, id.family)) {
    case ('openai', 'o'):
      return true;
    case ('openai', 'gpt'):
      // GPT-5 onward reasons; its `-chat` aliases and audio models do not.
      if (version == null || version < ModelVersion.parse('5')) return false;
      return !id.tags.any(_nonReasoningOpenAiTags.contains);
    case ('google', 'gemini'):
      if (id.tags.any(_nonReasoningGeminiTags.contains)) return false;
      // 2.0 only thought in its experimental `-thinking` builds; 2.5 onward
      // thinks by default. Aliases inherit the newest (thinking) generation.
      if (id.tags.contains('thinking')) return true;
      return version == null || version >= ModelVersion.parse('2.5');
  }
  return false;
}

const _nonReasoningOpenAiTags = {
  'chat',
  'audio',
  'realtime',
  'tts',
  'transcribe',
};

const _nonReasoningGeminiTags = {'image', 'tts', 'embedding', 'live'};
