// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block_catalog.g.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block_catalog_entry.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block_guidance.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block_hint_text.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block_parser.dart';

// Explicit wire paths, checked against parseUiBlock, ui_block_validation.dart,
// and every types/<type> parser (the models barrel exports those same modules).
// Conditional shapes use the example's branch: grouped checklist, slider/select
// form, open place. This is deliberately independent of catalog wording.
const _required = <String, List<String>>{
  'chart': ['kind', 'labels', 'series', 'series[].name', 'series[].values'],
  'table': ['columns', 'columns[].label', 'rows'],
  'compare': ['items', 'items[].name'],
  'steps': ['items', 'items[].title'],
  'stats': ['items', 'items[].label', 'items[].value'],
  'choices': ['options', 'options[].label'],
  'form': [
    'fields',
    'fields[].id',
    'fields[].label',
    'fields[].kind',
    'fields[0].min',
    'fields[0].max',
    'fields[1].options',
  ],
  'calc': [
    'inputs',
    'inputs[].id',
    'inputs[].label',
    'inputs[].min',
    'inputs[].max',
    'inputs[].default',
    'outputs',
    'outputs[].label',
    'outputs[].formula',
  ],
  'checklist': ['groups', 'groups[].items', 'groups[].items[].text'],
  'faq': ['items', 'items[].q', 'items[].a'],
  'tabs': ['tabs', 'tabs[].label', 'tabs[].content'],
  'recipe': [
    'servings',
    'ingredients',
    'ingredients[].qty',
    'ingredients[].name',
    'steps',
  ],
  'event': ['title', 'start'],
  'links': ['items', 'items[].title', 'items[].url'],
  'gallery': ['images', 'images[].url'],
  'callout': ['kind', 'text'],
  'facts': ['items', 'items[].label', 'items[].value'],
  'proscons': ['pros', 'cons'],
  'scorecard': [
    'score',
    'caption',
    'criteria',
    'criteria[].label',
    'criteria[].score',
  ],
  'timeline': ['items', 'items[].date', 'items[].title'],
  'place': ['name', 'open.now'],
  'places': ['items', 'items[].name'],
  'dayplan': [
    'items',
    'items[].time',
    'items[].title',
    'items[0].place.name',
    'legs[].mode',
    'legs[].duration',
  ],
  'weather': [
    'location',
    'now',
    'now.temp',
    'now.condition',
    'hourly[].time',
    'hourly[].temp',
    'hourly[].condition',
    'daily[].day',
    'daily[].min',
    'daily[].max',
    'daily[].condition',
  ],
  'news': ['title', 'summary', 'sources[].title', 'sources[].url'],
  'quote': ['text', 'author'],
  'score': [
    'status',
    'home',
    'away',
    'home.name',
    'away.name',
    'events[].minute',
    'events[].side',
    'events[].kind',
    'events[].text',
  ],
  'booking': ['kind', 'title'],
  'flight': ['from', 'to', 'from.code', 'to.code'],
  'contact': ['name', 'phones[].number'],
  'ticker': [
    'symbol',
    'name',
    'price',
    'currency',
    'asOf',
    'stats[].label',
    'stats[].value',
  ],
  'progress': ['title', 'items', 'items[].label', 'items[].status'],
  'tree': ['title', 'nodes', 'nodes[].label', 'nodes[].children[].label'],
};

final _enums = <String, Iterable<String>>{
  'chart': UiChartKind.values.map((v) => v.name),
  'table': UiColumnAlign.values.map((v) => v.name),
  'form': UiFormFieldKind.values.map((v) => v.name),
  'callout': UiCalloutKind.values.map((v) => v.name),
  'place': ['€', '€€', '€€€', '€€€€'],
  'dayplan': UiTravelMode.values.map((v) => v.name),
  'weather': [...UiWeatherCondition.values.map((v) => v.code), 'C', 'F'],
  'news': UiNewsUrgency.values.map((v) => v.name),
  'score': [
    ...UiScoreStatus.values.map((v) => v.code),
    ...UiScoreSide.values.map((v) => v.name),
    ...UiScoreKind.values.map((v) => v.name),
  ],
  'booking': [
    ...UiBookingKind.values.map((v) => v.name),
    ...UiBookingStatus.values.map((v) => v.name),
  ],
  'flight': UiFlightStatus.values.map((v) => v.name),
  // String whitelist in parseUiTicker, rather than a Dart enum.
  'ticker': ['1D', '5D', '1M', '6M', '1Y', '5Y', 'MAX'],
  'progress': UiProgressStatus.values.map((v) => v.name),
};

List<Map<String, dynamic>> _examples(String guide) =>
    RegExp(r'^\s*(\{[^\n]+\})\s*$', multiLine: true)
        .allMatches(guide)
        .map((match) => jsonDecode(match[1]!) as Map<String, dynamic>)
        .toList();

bool _hasPath(Object? value, String path) {
  if (path.isEmpty) return value != null;
  final parts = path.split('.');
  final match = RegExp(r'^(\w+)(?:\[(\d*)\])?$').firstMatch(parts.first)!;
  if (value is! Map || !value.containsKey(match[1])) return false;
  final next = value[match[1]];
  final rest = parts.skip(1).join('.');
  if (match[2] == null) return _hasPath(next, rest);
  if (next is! List || next.isEmpty) return false;
  if (match[2]!.isEmpty) return next.every((item) => _hasPath(item, rest));
  final index = int.parse(match[2]!);
  return index < next.length && _hasPath(next[index], rest);
}

String _section(String guide, String type) =>
    guide.split('- "$type": ').last.split('\n- "').first;

void main() {
  test('completeness inventory covers the whole catalog', () {
    expect(_required.keys, unorderedEquals(uiBlockCatalog.map((e) => e.type)));
  });

  for (final entry in uiBlockCatalog) {
    test('${entry.type} guidance completeness', () {
      for (final relay in [false, true]) {
        final guide = uiBlockGuidance(uiBlockCatalog, relay: relay);
        final section = _section(guide, entry.type);
        final example = _examples(section).single;
        expect(example['type'], entry.type);
        for (final path in _required[entry.type]!) {
          expect(
            _hasPath(example, path),
            isTrue,
            reason: '${entry.type}: required $path missing from shown JSON',
          );
        }
        for (final name in _enums[entry.type] ?? <String>[]) {
          expect(
            RegExp(
              '(?<![\\w€-])${RegExp.escape(name)}(?![\\w€-])',
            ).hasMatch(section),
            isTrue,
            reason: '${entry.type}: enum $name missing from guide',
          );
        }
      }
    });
  }

  test('every shown JSON example passes the real parser', () {
    for (final generation in UiBlockCapability.values.skip(1)) {
      for (final relay in [false, true]) {
        final guide = uiBlockGuidance(
          uiBlockCatalog,
          capability: generation,
          relay: relay,
        );
        final examples = _examples(guide);
        final count = uiBlockCatalog
            .where((e) => e.introducedIn.index <= generation.index)
            .length;
        expect(
          examples,
          hasLength(count + 1),
        ); // Plus the shared fence example.
        for (final example in examples) {
          final source = jsonEncode(example);
          expect(
            parseUiBlock(source),
            isNot(isA<UiBlockInvalid>()),
            reason: source,
          );
          if (relay) expect('```ui\n$source\n```'.length, lessThan(4096));
        }
      }
    }
  });

  test('generation subsets, visual preference and transport stay distinct', () {
    for (final generation in UiBlockCapability.values) {
      for (final relay in [false, true]) {
        final guide = uiBlockGuidance(
          uiBlockCatalog,
          capability: generation,
          relay: relay,
        );
        for (final entry in uiBlockCatalog) {
          expect(
            guide.contains('- "${entry.type}":') ||
                guide.contains('- ${entry.type}:'),
            entry.introducedIn.index <= generation.index,
            reason: '${generation.name}/${entry.type}',
          );
        }
      }
    }
    expect(
      uiBlockGuidance(uiBlockCatalog, visuals: UiBlockVisuals.off),
      isEmpty,
    );
    final v2 = uiBlockGuidance(
      uiBlockCatalog,
      capability: UiBlockCapability.v2,
    );
    for (final type in ['ticker', 'booking', 'news']) {
      expect(v2, isNot(contains(type)), reason: 'v2 must not teach $type');
    }
    expect(uiBlockGuidance(uiBlockCatalog), contains('at most 4 blocks'));
    expect(
      uiBlockGuidance(uiBlockCatalog, visuals: UiBlockVisuals.less),
      contains('at most one block'),
    );
    expect(uiBlockGuidance(uiBlockCatalog), contains('524288 bytes'));
    final relay = uiBlockGuidance(uiBlockCatalog, relay: true);
    for (final rule in [
      'below 4096 characters',
      'within ONE message',
      'never inside a fence',
      'before any trailing buttons fence',
      'return as user replies',
    ]) {
      expect(relay, contains(rule));
    }
  });

  test('shared rules cover observed usage and validity failures', () {
    for (final rule in [
      'feelings',
      'emotional support',
      'small talk',
      'opinions',
      'short facts',
      'plain text/no blocks',
      'help menu',
      're-ask for supplied data',
      'user-supplied or tool-returned market quote snapshots',
      'Close EVERY fence',
      'The fence language is always ui',
      '"type"',
      'within ranges',
      'defaults in bounds',
      'oversize blocks are rejected',
      '±HH:mm',
    ]) {
      expect('$uiBlockSharedRules\n$uiBlockV3Rules', contains(rule));
    }
  });

  test('guide character budgets', () {
    for (final capability in UiBlockCapability.values) {
      final text = uiBlockGuidance(uiBlockCatalog, capability: capability);
      stdout.writeln('Normal ${capability.name}: ${text.length}');
    }
    final normal = uiBlockGuidance(uiBlockCatalog);
    final fewer = uiBlockGuidance(uiBlockCatalog, visuals: UiBlockVisuals.less);
    final relayV2 = uiBlockGuidance(
      uiBlockCatalog,
      capability: UiBlockCapability.v2,
      relay: true,
    );
    final relayV3 = uiBlockGuidance(uiBlockCatalog, relay: true);
    stdout.writeln('Fewer v3: ${fewer.length}');
    stdout.writeln('Relay v2: ${relayV2.length}');
    stdout.writeln('Relay v3: ${relayV3.length}');
    expect(normal.length, lessThanOrEqualTo(18000));
    expect(fewer.length, lessThanOrEqualTo(18000));
    expect(relayV2.length, lessThanOrEqualTo(12500));
    expect(relayV3.length, lessThanOrEqualTo(18300));
  });

  // Text contracts for the live round-1 failures. These do not claim to prove
  // model compliance; the orchestrator repeats the live evaluation separately.
  final round2Rules = <String, List<String>>{
    'prose': [
      '\n\nStart EVERY answer with 1–3 plain sentences',
      'outside all fences',
      'Blocks support the prose; they never replace it.',
    ],
    'choices': [
      'Never append unasked follow-up menus',
      'What next?',
      'unless the user asks for a choice or a decision is needed',
    ],
    'place': [
      'Required: name. All other fields are optional',
      'If open is supplied, now is required',
      'user notes',
    ],
    'places': ['Only name is required per place', 'not table/callout'],
    'ticker': [
      'user-supplied or tool-returned quote snapshots',
      'Preserve the supplied time and source',
      'never label supplied/historic numbers as live',
    ],
    'score': [
      'start requires a full timestamp with offset',
      'if only a date is known, omit start',
    ],
    'chart': ['For line/pie omit stacked entirely, even false'],
    'JSON': [
      'Close each array with ] before closing its object with }',
      'Write compact JSON on one line',
      'Finish each block and its closing fence before starting another',
    ],
    'tabs': ['Alternative plans or versions', 'compare for distinct options'],
  };
  for (final rule in round2Rules.entries) {
    test('round2 ${rule.key} regression wording', () {
      for (final relay in [false, true]) {
        final guide = uiBlockGuidance(uiBlockCatalog, relay: relay);
        final text = ['prose', 'JSON'].contains(rule.key)
            ? guide
            : _section(guide, rule.key);
        for (final phrase in rule.value) {
          expect(text, contains(phrase), reason: '${rule.key}: $phrase');
        }
      }
    });
  }

  test('round2 sparse places and date-only sports data stay usable', () {
    for (final payload in [
      {'type': 'place', 'name': 'Park', 'distance': '500 m'},
      {
        'type': 'places',
        'items': [
          {'name': 'Cafe'},
          {'name': 'Park'},
        ],
      },
      {
        'type': 'score',
        'status': 'final',
        'home': {'name': 'Home', 'score': 2},
        'away': {'name': 'Away', 'score': 1},
      },
    ]) {
      expect(parseUiBlock(jsonEncode(payload)), isNot(isA<UiBlockInvalid>()));
    }
  });
}
