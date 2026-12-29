// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../domain/model_capability.dart';
import 'model_family_id.dart';

/// API Provider types
enum ApiProviderType {
  openRouter('OpenRouter'),
  openAi('OpenAI'),
  chatGpt('ChatGPT'),
  google('Google'),
  selfHosted('Self-Hosted');

  final String displayName;
  const ApiProviderType(this.displayName);
}

/// Shared capability and transport admission for transcription helpers.
/// Unknown OpenRouter keys retain the runtime's catalog-unavailable fallback.
bool isAudioTranscriptionEligible({
  required ApiProviderType provider,
  required String modelId,
  required bool? supportsAudio,
}) {
  if (modelId.isEmpty || provider == ApiProviderType.chatGpt) return false;
  if (supportsAudio == false ||
      (supportsAudio == null && provider != ApiProviderType.openRouter)) {
    return false;
  }
  if (provider == ApiProviderType.selfHosted) {
    final slash = modelId.indexOf('/');
    return slash > 0 && slash < modelId.length - 1;
  }
  return true;
}

/// One family rule: models of [family] at or above [minVersion] that carry
/// every tag in [tags] accept the listed inputs.
///
/// The table never describes tools: direct Google and OpenAI transports send
/// no tool definitions, and tools stay off unless a provider confirms them.
class CapabilityFamilyRule {
  const CapabilityFamilyRule({
    required this.vendor,
    required this.family,
    required this.minVersion,
    this.tags = const {},
    required this.capabilities,
  });

  final String vendor;
  final String family;
  final ModelVersion minVersion;
  final Set<String> tags;
  final Map<ModelCapability, bool> capabilities;

  factory CapabilityFamilyRule.fromJson(Map<String, dynamic> json) {
    final capabilities = <ModelCapability, bool>{};
    final rawCapabilities = json['capabilities'] as Map<String, dynamic>;
    for (final entry in rawCapabilities.entries) {
      final capability = ModelCapability.fromKey(entry.key);
      if (capability == null || capability == ModelCapability.tools) {
        throw FormatException('Unsupported table capability', entry.key);
      }
      capabilities[capability] = entry.value as bool;
    }
    return CapabilityFamilyRule(
      vendor: json['vendor'] as String,
      family: json['family'] as String,
      minVersion: ModelVersion.parse(json['minVersion'] as String),
      tags: {...?(json['tags'] as List<dynamic>?)?.cast<String>()},
      capabilities: capabilities,
    );
  }

  bool _matches(ParsedModelId id) {
    if (id.vendor != vendor || id.family != family) return false;
    if (!id.tags.containsAll(tags)) return false;
    final version = id.version;
    return version == null || version >= minVersion;
  }
}

/// The table's answer for one model id.
class CapabilityTableMatch {
  const CapabilityTableMatch({required this.rule, required this.inherited});

  final CapabilityFamilyRule rule;

  /// True when the model is unversioned or newer than the newest family
  /// member the table was written against, so the answer is inherited
  /// optimistically rather than known.
  final bool inherited;
}

/// A versioned capability table keyed by model family and minimum version.
///
/// The bundled revision ships with the app. The JSON shape is the contract
/// for a future remote refresh: a newer revision parsed by [fromJson] can
/// replace [bundled] through `modelCapabilityTableProvider` without code
/// changes. Matching compares numeric versions, never id substrings.
class ModelCapabilityTable {
  const ModelCapabilityTable({
    required this.schemaVersion,
    required this.revision,
    required this.newestKnown,
    required this.rules,
  });

  static const supportedSchemaVersion = 1;

  final int schemaVersion;
  final String revision;

  /// `vendor/family` → newest version the table was written against.
  final Map<String, ModelVersion> newestKnown;
  final List<CapabilityFamilyRule> rules;

  factory ModelCapabilityTable.fromJson(Map<String, dynamic> json) {
    final schemaVersion = json['schemaVersion'] as int;
    if (schemaVersion != supportedSchemaVersion) {
      throw FormatException('Unsupported capability table schema', json);
    }
    final newestKnown = <String, ModelVersion>{};
    for (final raw in json['families'] as List<dynamic>) {
      final family = raw as Map<String, dynamic>;
      newestKnown['${family['vendor']}/${family['family']}'] =
          ModelVersion.parse(family['newestKnown'] as String);
    }
    return ModelCapabilityTable(
      schemaVersion: schemaVersion,
      revision: json['revision'] as String,
      newestKnown: newestKnown,
      rules: [
        for (final raw in json['rules'] as List<dynamic>)
          CapabilityFamilyRule.fromJson(raw as Map<String, dynamic>),
      ],
    );
  }

  static final ModelCapabilityTable bundled = ModelCapabilityTable.fromJson(
    bundledModelCapabilityTableJson,
  );

  /// The most specific rule for [id]: most required tags first, then the
  /// highest minimum version, then the later rule. For an unversioned or
  /// newer-than-known id that is the newest known family member.
  CapabilityTableMatch? lookup(ParsedModelId id) {
    CapabilityFamilyRule? best;
    for (final rule in rules) {
      if (!rule._matches(id)) continue;
      if (best == null ||
          rule.tags.length > best.tags.length ||
          (rule.tags.length == best.tags.length &&
              rule.minVersion >= best.minVersion)) {
        best = rule;
      }
    }
    if (best == null) return null;
    final newest = newestKnown['${id.vendor}/${id.family}'];
    final version = id.version;
    return CapabilityTableMatch(
      rule: best,
      inherited: version == null || newest == null || version > newest,
    );
  }
}

/// The capability table in force. A future remote refresh overrides this
/// with a newer parsed revision; today it is always the bundled one.
final modelCapabilityTableProvider = Provider<ModelCapabilityTable>(
  (ref) => ModelCapabilityTable.bundled,
);

const _none = {'vision': false, 'audio': false, 'files': false};
const _allInputs = {'vision': true, 'audio': true, 'files': true};
const _imagesAndDocuments = {'vision': true, 'audio': false, 'files': true};
const _imagesOnly = {'vision': true, 'audio': false, 'files': false};
const _audioOnly = {'vision': false, 'audio': true, 'files': false};

/// Bundled revision. Written against Gemini 3.8, Gemma 3, GPT-5 and o4.
const Map<String, dynamic> bundledModelCapabilityTableJson = {
  'schemaVersion': 1,
  'revision': '2026-09-22',
  'families': [
    {'vendor': 'google', 'family': 'gemini', 'newestKnown': '3.8'},
    {'vendor': 'google', 'family': 'gemma', 'newestKnown': '3'},
    {'vendor': 'openai', 'family': 'gpt', 'newestKnown': '5'},
    {'vendor': 'openai', 'family': 'o', 'newestKnown': '4'},
  ],
  'rules': [
    // Gemini 1.0 was text-only; 1.5 onward take images, audio and PDFs.
    {
      'vendor': 'google',
      'family': 'gemini',
      'minVersion': '1.0',
      'capabilities': _none,
    },
    {
      'vendor': 'google',
      'family': 'gemini',
      'minVersion': '1.5',
      'capabilities': _allInputs,
    },
    {
      'vendor': 'google',
      'family': 'gemini',
      'minVersion': '2.0',
      'tags': ['image'],
      'capabilities': _imagesOnly,
    },
    {
      'vendor': 'google',
      'family': 'gemini',
      'minVersion': '1.0',
      'tags': ['tts'],
      'capabilities': _none,
    },
    {
      'vendor': 'google',
      'family': 'gemini',
      'minVersion': '1.0',
      'tags': ['embedding'],
      'capabilities': _none,
    },
    // Gemma 3 sees images at 4B and above; 1B and 3n are text-only here.
    {
      'vendor': 'google',
      'family': 'gemma',
      'minVersion': '1',
      'capabilities': _none,
    },
    {
      'vendor': 'google',
      'family': 'gemma',
      'minVersion': '3',
      'capabilities': _imagesOnly,
    },
    {
      'vendor': 'google',
      'family': 'gemma',
      'minVersion': '3',
      'tags': ['1b'],
      'capabilities': _none,
    },
    {
      'vendor': 'google',
      'family': 'gemma',
      'minVersion': '3',
      'tags': ['n'],
      'capabilities': _none,
    },
    // GPT: 3.5 and 4 are text-only; 4 Turbo sees; 4o, 4.1 and later see and
    // read PDFs. Audio input needs the dedicated audio models.
    {
      'vendor': 'openai',
      'family': 'gpt',
      'minVersion': '3.5',
      'capabilities': _none,
    },
    {
      'vendor': 'openai',
      'family': 'gpt',
      'minVersion': '4',
      'tags': ['turbo'],
      'capabilities': _imagesOnly,
    },
    {
      'vendor': 'openai',
      'family': 'gpt',
      'minVersion': '4',
      'tags': ['o'],
      'capabilities': _imagesAndDocuments,
    },
    {
      'vendor': 'openai',
      'family': 'gpt',
      'minVersion': '4.1',
      'capabilities': _imagesAndDocuments,
    },
    {
      'vendor': 'openai',
      'family': 'gpt',
      'minVersion': '4',
      'tags': ['o', 'audio'],
      'capabilities': _audioOnly,
    },
    {
      'vendor': 'openai',
      'family': 'gpt',
      'minVersion': '4',
      'tags': ['o', 'search'],
      'capabilities': _none,
    },
    {
      'vendor': 'openai',
      'family': 'gpt',
      'minVersion': '4',
      'tags': ['o', 'transcribe'],
      'capabilities': _none,
    },
    {
      'vendor': 'openai',
      'family': 'gpt',
      'minVersion': '4',
      'tags': ['o', 'tts'],
      'capabilities': _none,
    },
    // o-series: full models see and read PDFs; o1-mini, o3-mini and
    // o1-preview are text-only; o4-mini sees again.
    {
      'vendor': 'openai',
      'family': 'o',
      'minVersion': '1',
      'capabilities': _imagesAndDocuments,
    },
    {
      'vendor': 'openai',
      'family': 'o',
      'minVersion': '1',
      'tags': ['mini'],
      'capabilities': _none,
    },
    {
      'vendor': 'openai',
      'family': 'o',
      'minVersion': '1',
      'tags': ['preview'],
      'capabilities': _none,
    },
    {
      'vendor': 'openai',
      'family': 'o',
      'minVersion': '4',
      'tags': ['mini'],
      'capabilities': _imagesAndDocuments,
    },
  ],
};
