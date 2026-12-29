// SPDX-License-Identifier: MIT
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block_catalog.g.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block_guidance.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block_catalog_entry.dart';

final registeredTypes = uiBlockCatalog.map((entry) => entry.type).toSet();
const evaluationModes = ['direct', 'direct-fewer', 'relay-v3', 'relay-v2'];
String get evaluationGuidance => guidanceForMode('direct');

String guidanceForMode(String mode) {
  if (!evaluationModes.contains(mode)) {
    throw const FormatException('Unknown guidance mode');
  }
  return uiBlockGuidance(
    uiBlockCatalog,
    visuals: mode == 'direct-fewer'
        ? UiBlockVisuals.less
        : UiBlockVisuals.normal,
    relay: mode.startsWith('relay-'),
    capability: mode == 'relay-v2'
        ? UiBlockCapability.v2
        : UiBlockCapability.v3,
  );
}

/// Replay reports describe saved requests, never today's replacement guidance.
Map<String, dynamic> guidanceMetadata(List<Map<String, dynamic>> records) {
  final modes = <String>{};
  final sizes = <int>{};
  var unknownSize = false;
  for (final record in records) {
    final request = record['request'];
    if (request is! Map) {
      modes.add('unknown');
      unknownSize = true;
      continue;
    }
    if (request['guidanceChars'] is int) {
      sizes.add(request['guidanceChars'] as int);
    } else {
      unknownSize = true;
    }
    final savedMode = request['mode'];
    if (savedMode is String) {
      modes.add(savedMode);
      continue;
    }
    final body = request['body'];
    final messages = body is Map ? body['messages'] : null;
    final system =
        messages is List && messages.isNotEmpty && messages.first is Map
        ? messages.first['content']
        : null;
    if (system is! String) {
      modes.add('unknown');
    } else if (system.contains('below 4096 characters')) {
      modes.add(system.contains('- "news":') ? 'relay-v3' : 'relay-v2');
    } else if (system.contains('## Visual answers')) {
      modes.add(
        system.contains('at most one block') ? 'direct-fewer' : 'direct',
      );
    } else {
      modes.add('unknown');
    }
  }
  return {
    'mode': modes.length == 1 ? modes.single : 'mixed',
    'modes': modes.toList()..sort(),
    'guidanceChars': !unknownSize && sizes.length == 1 ? sizes.single : null,
    'savedGuidanceChars': sizes.toList()..sort(),
  };
}

class EvalPrompt {
  const EvalPrompt({
    required this.id,
    required this.text,
    required this.expect,
    required this.lang,
    this.locale,
  });

  factory EvalPrompt.fromJson(Map<String, dynamic> value) {
    final id = value['id'];
    final text = value['text'];
    final expect = value['expect'];
    final lang = value['lang'];
    final locale = value['locale'];
    if (id is! String ||
        !RegExp(r'^[a-zA-Z0-9_-]+$').hasMatch(id) ||
        text is! String ||
        text.trim().isEmpty ||
        lang is! String ||
        lang.trim().isEmpty ||
        expect is! List ||
        expect.any((type) => !registeredTypes.contains(type)) ||
        (locale != null && (locale is! String || locale.trim().isEmpty))) {
      throw const FormatException(
        'Invalid prompt id, text, lang, expect or locale',
      );
    }
    return EvalPrompt(
      id: id,
      text: text,
      expect: expect.cast<String>(),
      lang: lang,
      locale: locale as String?,
    );
  }

  final String id;
  final String text;
  final List<String> expect;
  final String lang;
  final String? locale;

  Map<String, dynamic> toJson() => {
    'id': id,
    'text': text,
    'expect': expect,
    'lang': lang,
    if (locale != null) 'locale': locale,
  };
}

List<EvalPrompt> parsePrompts(Object? value) {
  if (value is! List || value.isEmpty) {
    throw const FormatException('Prompts must be a nonempty JSON array');
  }
  final prompts = <EvalPrompt>[];
  final ids = <String>{};
  for (final item in value) {
    if (item is! Map<String, dynamic>) {
      throw const FormatException('Each prompt must be an object');
    }
    final prompt = EvalPrompt.fromJson(item);
    if (!ids.add(prompt.id)) throw const FormatException('Duplicate prompt id');
    prompts.add(prompt);
  }
  return prompts;
}

String systemPrompt(EvalPrompt prompt, {String mode = 'direct'}) => [
  'You are a helpful assistant.',
  guidanceForMode(mode),
  if (prompt.locale != null) prompt.locale!,
].join('\n\n');
