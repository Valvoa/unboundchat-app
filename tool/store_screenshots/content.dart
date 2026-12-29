// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

/// All human-readable fixture content is translated with the caption copy.
/// Technical identifiers, timestamps and protocol values remain deterministic.
class StoreContent {
  StoreContent(this.data, {this.fallbackPaths = const []});

  final Map<String, dynamic> data;
  final List<String> fallbackPaths;
  String text(String key) => data[key] as String;
  List<String> strings(String key) => (data[key] as List).cast<String>();
  List<Map<String, dynamic>> rows(String key) =>
      (data[key] as List).cast<Map<String, dynamic>>();

  static StoreContent load(
    String locale, {
    bool allowFallback = false,
    String directory = 'tool/store_screenshots/content',
  }) {
    final english = _read('en', directory);
    _validateEnglish(english);
    final file = _localeFile(locale, directory);
    if (!file.existsSync() && !allowFallback) {
      throw FormatException('store_content_missing: $locale (${file.path})');
    }
    final translated = file.existsSync()
        ? _read(locale, directory)
        : <String, dynamic>{};
    final missing = <String>[];
    final merged = _complete(english, translated, locale, missing);
    if (missing.isNotEmpty && !allowFallback) {
      throw FormatException('store_content_incomplete: ${missing.join(', ')}');
    }
    return StoreContent(merged as Map<String, dynamic>, fallbackPaths: missing);
  }

  static Map<String, dynamic> _read(String locale, String directory) {
    final value = jsonDecode(_localeFile(locale, directory).readAsStringSync());
    if (value is! Map<String, dynamic>) {
      throw FormatException('store_content_invalid: $locale');
    }
    return value;
  }

  // ARB/translation filenames use underscores; command-line locale tags may
  // use either spelling. Preserve the existing hyphenated content convention.
  static File _localeFile(String locale, String directory) {
    final tagged = File('$directory/${locale.replaceAll('_', '-')}.json');
    return tagged.existsSync()
        ? tagged
        : File('$directory/${locale.replaceAll('-', '_')}.json');
  }

  static dynamic _complete(
    dynamic reference,
    dynamic value,
    String path,
    List<String> missing,
  ) {
    if (reference is Map<String, dynamic>) {
      final map = value is Map<String, dynamic> ? value : <String, dynamic>{};
      return <String, dynamic>{
        for (final key in reference.keys)
          key: _complete(reference[key], map[key], '$path.$key', missing),
      };
    }
    if (reference is List) {
      final list = value is List ? value : const [];
      if (list.length != reference.length) missing.add('$path.length');
      return [
        for (var i = 0; i < reference.length; i++)
          _complete(
            reference[i],
            i < list.length ? list[i] : null,
            '$path[$i]',
            missing,
          ),
      ];
    }
    if (value is! String || value.trim().isEmpty) {
      missing.add(path);
      return reference;
    }
    return value;
  }

  static void _validateEnglish(Map<String, dynamic> data) {
    const keys = [
      'featureHeadline',
      'agentName',
      'researchAgentName',
      'writingAgentName',
      'accountName',
      'accountEmail',
      'phoneName',
      'laptopName',
      'workPcName',
      'representative',
      'chatTitle',
      'chatPrompt',
      'chatAnswer',
      'researchTitle',
      'researchPrompt',
      'researchAnswer',
      'mediaTitle',
      'mediaPrompt',
      'mediaAnswer',
      'documentName',
      'imageName',
      'voiceName',
      'modelVariant',
    ];
    for (final key in keys) {
      if (data[key] is! String || (data[key] as String).trim().isEmpty) {
        throw FormatException('store_content_incomplete: en.$key');
      }
    }
    for (final entry in {
      'captions': 8,
      'topics': 26,
      'projectNames': 2,
      'chatHistory': 2,
      'mediaHistory': 3,
      'researchHistory': 2,
      'models': 12,
      'sources': 3,
    }.entries) {
      if (data[entry.key] is! List ||
          (data[entry.key] as List).length != entry.value) {
        throw FormatException('store_content_incomplete: en.${entry.key}');
      }
    }
    for (final key in ['captions', 'topics', 'projectNames']) {
      if (!(data[key] as List).every(
        (value) => value is String && value.trim().isNotEmpty,
      )) {
        throw FormatException('store_content_invalid: en.$key');
      }
    }
    for (final entry in {
      'models': ['id', 'name'],
      'chatHistory': ['prompt', 'answer'],
      'mediaHistory': ['prompt', 'answer'],
      'researchHistory': ['prompt', 'answer'],
      'sources': ['title', 'url', 'snippet'],
    }.entries) {
      for (final row in data[entry.key] as List) {
        if (row is! Map ||
            entry.value.any(
              (key) =>
                  row[key] is! String || (row[key] as String).trim().isEmpty,
            )) {
          throw FormatException('store_content_invalid: en.${entry.key}');
        }
      }
    }
    final missing = <String>[];
    _complete(data, data, 'en', missing);
    if (missing.isNotEmpty) {
      throw FormatException('store_content_incomplete: ${missing.join(', ')}');
    }
  }
}
