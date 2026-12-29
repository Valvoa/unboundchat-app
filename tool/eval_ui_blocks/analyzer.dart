// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block_invalid.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block_parser.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block_registry.g.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_message_segments.dart';

import 'prompts.dart';
import 'expectations.dart';

export 'prompts.dart';

Map<String, dynamic> analyzeResponse(
  String text,
  EvalPrompt prompt, {
  EvalExpectation? expectation,
}) {
  final valid = <String, int>{};
  final invalid = <String, int>{};
  final failures = <Map<String, String>>[];
  var aliasBlocks = 0;
  var renderedAttempts = 0;
  void failure(String kind, String source) =>
      failures.add({'kind': kind, 'snippet': truncateSnippet(source)});

  // The app owns rendering and schema decisions, including alias injection.
  for (final segment in splitUiSegments(text)) {
    if (segment is! UiBlockSegment) continue;
    renderedAttempts++;
    if (segment.impliedType != null) aliasBlocks++;
    final block = parseUiBlock(
      segment.source,
      impliedType: segment.impliedType,
    );
    if (block is UiBlockInvalid) {
      invalid.update(
        block.reason.name,
        (count) => count + 1,
        ifAbsent: () => 1,
      );
      failure(block.reason.name, segment.source);
    } else {
      final type = uiBlockDefinitions
          .firstWhere((entry) => entry.accepts(block))
          .type;
      valid.update(type, (count) => count + 1, ifAbsent: () => 1);
    }
  }

  final fences = scanFences(text);
  var jsonFenceBlocks = 0;
  for (final fence in fences.fences) {
    if (fence.language.toLowerCase() != 'json' || !fence.closed) continue;
    try {
      final decoded = jsonDecode(fence.source);
      if (decoded is Map && registeredTypes.contains(decoded['type'])) {
        jsonFenceBlocks++;
        failure('jsonFence', fence.source);
      }
    } on FormatException {
      // This is ordinary code to the app; retain evidence without scoring it
      // as a malformed native block.
      failure('malformedJsonFence', fence.source);
    }
  }
  final unclosed = fences.fences.where((fence) => !fence.closed).length;
  for (final fence in fences.fences.where((fence) => !fence.closed)) {
    failure('unclosedFence', '${fence.language}\n${fence.source}');
  }
  final pendingNative = fences.fences
      .where(
        (fence) =>
            !fence.closed &&
            (fence.language.toLowerCase() == 'ui' ||
                registeredTypes.contains(fence.language.toLowerCase())),
      )
      .length;
  final hasAttempt = renderedAttempts + jsonFenceBlocks + pendingNative > 0;
  final underUse = prompt.expect.isNotEmpty && valid.isEmpty;
  final overUse = prompt.expect.isEmpty && hasAttempt;
  final wrongType =
      prompt.expect.isNotEmpty &&
      valid.isNotEmpty &&
      !valid.keys.any(prompt.expect.contains);
  if (underUse) failure('underUse', text);
  if (overUse) failure('overUse', text);
  if (wrongType) failure('wrongType', text);
  // Include decoded JSON strings so Unicode escapes do not look like lost facts.
  final factText = StringBuffer(text);
  void collect(Object? value) {
    if (value is String) factText.writeln(value);
    if (value is List) value.forEach(collect);
    if (value is Map) value.values.forEach(collect);
  }

  for (final fence in fences.fences.where(
    (f) =>
        f.closed &&
        ({'ui', 'json'}.contains(f.language.toLowerCase()) ||
            registeredTypes.contains(f.language.toLowerCase())),
  )) {
    try {
      collect(jsonDecode(fence.source));
    } on FormatException {
      // The native parser reports malformed blocks above; exact checks still
      // inspect their literal text.
      continue;
    }
  }
  final missing =
      expectation?.mustContain
          .where((s) => !factText.toString().contains(s))
          .toList() ??
      <String>[];
  final forbidden =
      expectation?.mustNotContain
          .where((s) => factText.toString().contains(s))
          .toList() ??
      <String>[];
  final accuracyFail = expectation?.checksAccuracy == true
      ? missing.isNotEmpty || forbidden.isNotEmpty
      : null;
  if (accuracyFail == true) failure('accuracy', text);
  final language = expectation?.language;
  final detected = language == null
      ? null
      : detectProseLanguage(fences.outside);
  final mismatch = detected == null ? null : detected != language;
  if (mismatch == true) failure('languageMismatch', fences.outside);
  return {
    'languageExpected': language,
    'languageDetected': detected,
    'languageMismatch': mismatch,
    'accuracyFail': accuracyFail,
    'missingExpected': missing,
    'forbiddenFound': forbidden,
    'validByType': valid,
    'invalidByReason': invalid,
    'validBlocks': valid.values.fold(0, (sum, count) => sum + count),
    'invalidBlocks': invalid.values.fold(0, (sum, count) => sum + count),
    'aliasBlocks': aliasBlocks,
    'jsonFenceBlocks': jsonFenceBlocks,
    'unclosedFences': unclosed,
    'prose': hasProse(fences.outside),
    'overUse': overUse,
    'underUse': underUse,
    'wrongType': wrongType,
    'unexpectedTypes': valid.keys
        .where((type) => !prompt.expect.contains(type))
        .toList(),
    'failures': failures,
  };
}

String truncateSnippet(String text, [int limit = 240]) {
  final compact = text.replaceAll(RegExp(r'\s+'), ' ').trim();
  return compact.length <= limit ? compact : '${compact.substring(0, limit)}…';
}

bool hasProse(String text) {
  final letter = RegExp(r'\p{L}', unicode: true);
  for (final line in text.split('\n')) {
    if (RegExp(r'^\s*(?:#{1,6}\s|\|)').hasMatch(line)) continue;
    final cleaned = line
        .replaceFirst(RegExp(r'^\s*(?:[-*+]\s|\d+[.)]\s)'), '')
        .replaceAll(RegExp(r'`[^`]*`|https?://\S+'), ' ');
    if (RegExp(r'\p{L}+', unicode: true).allMatches(cleaned).length >= 3) {
      return true;
    }
    if (RegExp(
      r'[^.!?。！？]*[.!?。！？]+(?:\s|$)',
    ).allMatches(cleaned).any((match) => letter.hasMatch(match[0]!))) {
      return true;
    }
  }
  return false;
}

class ScannedFence {
  const ScannedFence(this.language, this.source, this.closed);
  final String language;
  final String source;
  final bool closed;
}

class FenceScan {
  const FenceScan(this.fences, this.outside);
  final List<ScannedFence> fences;
  final String outside;
}

// Supplemental fence metrics only. This scanner never decides native validity.
FenceScan scanFences(String text) {
  final fences = <ScannedFence>[];
  final outside = StringBuffer();
  final source = StringBuffer();
  String? marker;
  var length = 0;
  var language = '';
  for (final line in const LineSplitter().convert(text)) {
    if (marker == null) {
      final opening = RegExp(r'^ {0,3}(`{3,}|~{3,})(.*)$').firstMatch(line);
      if (opening == null) {
        outside.writeln(line);
      } else {
        marker = opening[1]![0];
        length = opening[1]!.length;
        language = opening[2]!.trim();
        source.clear();
      }
    } else {
      final closing = RegExp(r'^ {0,3}(`{3,}|~{3,})[ \t]*$').firstMatch(line);
      if (closing != null &&
          closing[1]![0] == marker &&
          closing[1]!.length >= length) {
        fences.add(ScannedFence(language, source.toString(), true));
        marker = null;
        outside.writeln();
      } else {
        source.writeln(line);
      }
    }
  }
  if (marker != null) {
    fences.add(ScannedFence(language, source.toString(), false));
  }
  return FenceScan(fences, outside.toString());
}

/// Script-only proxy for the ru/en corpus, not a general language detector.
/// Fences, URLs and inline code cannot vote. Fewer than 12 letters or a
/// mixed script (neither share >= 60%) is unknown, never a passing sample.
String? detectProseLanguage(String outside) {
  final text = outside.replaceAll(RegExp(r'`[^`]*`|https?://\S+'), ' ');
  final letters = RegExp(r'\p{L}', unicode: true).allMatches(text).length;
  if (letters < 12) return null;
  final cyrillic = RegExp(r'[А-Яа-яЁё]').allMatches(text).length;
  final latin = RegExp(r'[A-Za-z]').allMatches(text).length;
  if (cyrillic / letters >= 0.6) return 'ru';
  if (latin / letters >= 0.6) return 'en';
  return null;
}
