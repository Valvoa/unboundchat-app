// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/layout_class.dart';
import 'package:unboundchat/core/database/database.dart' show Citation;
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_message_segments.dart';
import 'package:unboundchat/features/chat/presentation/widgets/bubbles/text_bubble.dart';
import 'package:unboundchat/features/chat/presentation/widgets/markdown_code_highlight.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/chat/presentation/widgets/citation_section.dart';
import 'package:unboundchat/features/chat/presentation/widgets/message_links_section.dart';
import 'package:unboundchat/features/chat/presentation/widgets/ui_blocks/ui_block_skeleton.dart';
import 'package:unboundchat/features/chat/presentation/widgets/ui_blocks/ui_block_unavailable.dart';
import 'package:unboundchat/features/chat/presentation/widgets/ui_blocks/ui_block_view.dart';

import '../helpers/design_golden_harness.dart';
import '../helpers/screenshot_capture.dart';

const _output = 'build/answer_audit_v2';
const _captureKey = ValueKey('answer-audit');

// Representative answers, not live prices, schedules, or model output. Only
// the answer body is isolated; TextBubble owns all parsing and block rendering.
const _trip = r'''# Three easy days in Ljubljana

You can explore the old town on foot and save **Lake Bled** for day two.
This plan keeps the pace *relaxed*, with time for coffee and a rainy-day option.

## Day 1 · Old town and castle

Start at Prešeren Square, then follow the river towards the market.

### Morning essentials

- Walk across the Triple Bridge.
  - Stop at the riverside market for breakfast.
  - Bring a light jacket for the castle hill.
- Take the funicular if you want to skip the climb.

### A simple afternoon

1. Have lunch near the river.
2. Visit the castle and leave an hour for the view.
3. Return through the lanes before dinner.

> Leave a little room in the plan. A slow coffee by the river is part of the trip.

## Day 2 · A lake day

Check [the Slovenia travel guide](https://www.slovenia.info/en) before you go.
Save the route as `Ljubljana → Bled` so you can find it offline.

---

## Day 3 · Keep it flexible

Choose a museum if it rains, or take a final walk through Tivoli Park.
**My pick:** book only the first night's dinner and keep the rest open.''';

const _extraMarkdown = r'''## Small details for your packing list

#### Clothes

Pack layers for cool mornings and warm afternoons.

##### Shoes

Bring one pair you can walk in all day.

###### Final check

Keep your passport close. ~~Pack three coats~~ Pack one light jacket.
Use <u>a small day bag</u> and **keep it light**.

Bring H<sub>2</sub>O. A 2<sup>nd</sup> pair of socks helps.
<mark>Keep your tickets offline.</mark> Food &amp; coffee are in the budget.

- [x] Save your booking offline
- [ ] Pack a rain jacket
- [ ] Charge your phone

(x) Travel by train
( ) Travel by car

    A little extra space in your bag helps on the way home.
''';

const _python = '''from dataclasses import dataclass
from decimal import Decimal

@dataclass
class Expense:
    name: str
    cost: Decimal

def split_cost(items, people):
    if people < 1:
        raise ValueError("Choose at least one person")
    total = sum(item.cost for item in items)
    return total / people

expenses = [
    Expense("Train tickets", Decimal("48.00")),
    Expense("Lunch", Decimal("32.50")),
]
share = split_cost(expenses, people=2)
print(f"Each person pays €{share:.2f}")''';

String _markdownTable(List<String> columns, List<List<String>> rows) => [
  '| ${columns.join(' | ')} |',
  '| ${columns.map((_) => '---').join(' | ')} |',
  for (final row in rows) '| ${row.join(' | ')} |',
].join('\n');

String _visual(String prose, Map<String, Object?> block) =>
    '$prose\n\n```ui\n${jsonEncode(block)}\n```';

Map<String, String> _fixtures() => {
  'markdown_trip': _trip,
  'markdown_extra': _extraMarkdown,
  'table_small':
      'Here are four possible stops and a rough budget for each.\n\n'
      '${_markdownTable(['Stop', 'Time', 'Budget'], [
        ['Old town', '2 hours', '€15'],
        ['Castle', '90 minutes', '€18'],
        ['Tivoli Park', '1 hour', 'Free'],
        ['Lake Bled', 'Full day', '€45'],
      ])}',
  'table_wide':
      'Compare these routes before choosing a day trip. Swipe the table '
      'sideways to see all eight columns.\n\n'
      '${_markdownTable(['Route', 'Transport', 'Travel time', 'Return fare', 'Changes', 'Walking', 'Best for', 'Booking'], [
        ['Lake Bled', 'Bus', '80 min', '€16', '0', '4 km', 'Lake views', 'Recommended'],
        ['Postojna', 'Train', '65 min', '€14', '0', '3 km', 'Caves', 'Required'],
        ['Škofja Loka', 'Bus', '45 min', '€8', '0', '2 km', 'Old town', 'Optional'],
        ['Piran', 'Coach', '150 min', '€26', '1', '5 km', 'Coast', 'Recommended'],
      ])}',
  'table_long':
      'A sample trip ledger, with all 25 expenses kept in view.\n\n'
      '${_markdownTable(['Expense', 'Category', 'Cost'], [
        for (var i = 1; i <= 25; i++) [
            'Day ${(i - 1) ~/ 5 + 1} · Item $i',
            ['Food', 'Transport', 'Tickets', 'Coffee', 'Stay'][(i - 1) % 5],
            '€${(i * 3.25).toStringAsFixed(2)}',
          ],
      ])}',
  'code_python':
      'This small script splits the shared trip costs fairly.\n\n'
      '```python\n$_python\n```\n\n'
      'For two people, the result is **€40.25 each**.',
  'code_shell': r'''To find the biggest files in your trip folder, run:

```sh
du -ah ./trip-photos | sort -rh | head -n 10
```

The command only reads the folder and prints its ten largest entries.''',
  'math': r'''## Split the budget

The price per person is $p = T / n$. With $T = 240$ and $n = 3$,
each person pays **€80**.

$$
p = \frac{T}{n} = \frac{240}{3} = 80
$$

For a savings plan with monthly contributions, use:

\[
S = \sum_{k=1}^{12} c_k
\]

This keeps the monthly amount \(c_k\) separate from the final total.''',
  'web_sources': r'''## Plan around the official guides

Slovenia's tourism site is a starting point for destinations and trip ideas [1].
Ljubljana's city guide is useful for planning time in the capital [2].

Check current opening times before you leave; these links are sample sources
for this screenshot, not a claim that today's details were checked.

### Sources

[1] [Slovenia · Official travel guide](https://www.slovenia.info/en)

[2] [Visit Ljubljana · City guide](https://www.visitljubljana.com/en/visitors/)
''',
  'markdown_links': r'''## Keep these links handy

Use the [official travel guide](https://www.slovenia.info/en) for ideas.
The same site as a bare URL: https://www.slovenia.info/en

An automatic link: <https://www.visitljubljana.com/en/visitors/>

Footnote-style sources are also accepted [^1].

[^1]: https://www.slovenia.info/en
''',
  'markdown_image': r'''## A photo along the route

The app asks before loading a remote image. This sample is left unopened.

![Lake beside the walking route](https://example.org/trip/lake.jpg)

You can keep reading without loading the photo.''',
  'details': '''## A relaxed route

Stay near the old town if you want to walk to most sights.

<details>
<summary>Why this area works</summary>

You can reach **the river**, the market and the castle without a car.

</details>

<details open>
<summary>A rainy-day alternative</summary>

Visit a museum, then choose a café nearby. Keep one hour free.

</details>''',
  for (final kind in ['bar', 'line', 'area', 'pie'])
    'chart_$kind': _visual(
      kind == 'pie'
          ? 'For this sample €240 budget, stays take the largest share.'
          : 'Our sample daily costs peak on Saturday. The planned budget '
                'stays close to the estimate.',
      {
        'type': 'chart',
        'kind': kind,
        'title': kind == 'pie' ? 'Where the €240 goes' : 'Daily trip costs',
        'unit': '€',
        'labels': kind == 'pie'
            ? ['Stay', 'Food', 'Transport', 'Tickets']
            : ['Thu', 'Fri', 'Sat', 'Sun', 'Mon'],
        'series': kind == 'pie'
            ? [
                {
                  'name': 'Budget',
                  'values': [120, 60, 36, 24],
                },
              ]
            : [
                {
                  'name': 'Estimate',
                  'values': [65, 82, 108, 78, 60],
                },
                {
                  'name': 'Planned',
                  'values': [70, 80, 100, 80, 65],
                },
              ],
      },
    ),
  'block_table': _visual('The bus costs less; the train has more room.', {
    'type': 'table',
    'title': 'Ways to get to the lake',
    'columns': [
      {'label': 'Transport'},
      {'label': 'Return cost', 'align': 'end'},
      {'label': 'Time'},
    ],
    'rows': [
      ['Bus', 16, '80 min'],
      ['Train + walk', 20, '95 min'],
      ['Rental car', 65, '50 min'],
      ['Small-group tour', 75, 'Full day'],
    ],
  }),
  'block_table_long': _visual(
    'All 25 sample expenses are in this sortable table. Scroll inside it '
    'to see later rows.',
    {
      'type': 'table',
      'title': 'Trip ledger · 25 expenses',
      'columns': [
        {'label': 'Expense'},
        {'label': 'Cost (€)', 'align': 'end'},
      ],
      'rows': [
        for (var i = 1; i <= 25; i++) ['Expense $i', i * 3.25],
      ],
    },
  ),
  'compare': _visual('I would take the train for a relaxed city-centre trip.', {
    'type': 'compare',
    'title': 'Choose how you travel',
    'items': [
      {
        'name': 'Train',
        'subtitle': 'Easy and comfortable',
        'badge': 'My pick',
        'highlights': ['About €30 return'],
        'pros': ['Room to move', 'Arrive in the centre'],
        'cons': ['Fixed departure times'],
      },
      {
        'name': 'Bus',
        'subtitle': 'Lower upfront cost',
        'badge': 'Best budget',
        'highlights': ['About €18 return'],
        'pros': ['Frequent departures', 'Good value'],
        'cons': ['Traffic can add time'],
      },
      {
        'name': 'Car',
        'subtitle': 'Make your own stops',
        'highlights': ['About €65 plus parking'],
        'pros': ['Flexible route', 'Space for bags'],
        'cons': ['Parking in town', 'One person must drive'],
      },
    ],
  }),
  'steps': _visual('Book your stay first, then the train and one dinner.', {
    'type': 'steps',
    'title': 'Get ready for Friday',
    'checkable': true,
    'items': [
      {
        'title': 'Book a central stay',
        'detail': 'Choose a place within a short walk of the river.',
        'meta': 'Today · 15 min',
      },
      {
        'title': 'Reserve the train',
        'detail': 'Save the ticket offline and check the return time.',
        'meta': 'Tomorrow · 10 min',
      },
      {
        'title': 'Choose Friday dinner',
        'detail': 'Ask for a table around 19:00.',
        'meta': 'Before Thursday',
      },
      {
        'title': 'Pack a small day bag',
        'detail': 'Water, a jacket, charger and your booking details.',
      },
    ],
  }),
  'stats': _visual('Allow about €240 for two people over three days.', {
    'type': 'stats',
    'title': 'Your trip at a glance',
    'items': [
      {'label': 'Trip budget', 'value': '€240', 'note': 'For two people'},
      {'label': 'Time away', 'value': '3 days', 'note': 'Friday to Sunday'},
      {'label': 'Walking', 'value': '5 km', 'note': 'An easy daily average'},
      {'label': 'Train ride', 'value': '2 h', 'note': 'Each way'},
    ],
  }),
  'choices': _visual('I can turn this into a day-by-day plan next.', {
    'type': 'choices',
    'title': 'What should we plan next?',
    'prompt': 'Pick the part you want help with.',
    'options': [
      {
        'label': 'Find a place to stay',
        'reply': 'Help me choose a central stay',
      },
      {
        'label': 'Plan the lake day',
        'reply': 'Plan a relaxed day at Lake Bled',
      },
      {'label': 'Lower the budget', 'reply': 'Keep the trip under €200'},
    ],
  }),
  'form': _visual(
    'Tell me a little about your trip so I can tailor the plan.',
    {
      'type': 'form',
      'title': 'Shape your weekend',
      'submit': 'Plan my weekend',
      'fields': [
        {
          'id': 'starting_city',
          'label': 'Starting city',
          'kind': 'text',
          'default': 'Zagreb',
          'required': true,
        },
        {
          'id': 'budget',
          'label': 'Total budget',
          'kind': 'number',
          'min': 50,
          'max': 2000,
          'default': 240,
          'unit': '€',
          'required': true,
        },
        {
          'id': 'pace',
          'label': 'Travel pace',
          'kind': 'select',
          'options': ['Relaxed', 'Balanced', 'Active'],
          'default': 'Relaxed',
        },
        {
          'id': 'days',
          'label': 'Days away',
          'kind': 'slider',
          'min': 1,
          'max': 7,
          'step': 1,
          'default': 3,
          'unit': 'days',
        },
        {
          'id': 'car_free',
          'label': 'Prefer a trip without a car',
          'kind': 'toggle',
          'default': true,
        },
      ],
    },
  ),
  'calc': _visual('With a €240 total budget and three people, each pays €80.', {
    'type': 'calc',
    'title': 'Split the trip budget',
    'inputs': [
      {
        'id': 'total',
        'label': 'Total budget',
        'min': 60,
        'max': 1200,
        'step': 10,
        'default': 240,
        'unit': '€',
      },
      {
        'id': 'people',
        'label': 'People',
        'min': 1,
        'max': 8,
        'step': 1,
        'default': 3,
      },
    ],
    'outputs': [
      {
        'label': 'Each person pays',
        'formula': 'total/people',
        'unit': '€',
        'decimals': 2,
      },
      {
        'label': 'Each per day (3 days)',
        'formula': 'total/people/3',
        'unit': '€',
        'decimals': 2,
      },
    ],
  }),
  'visual_pending':
      'I am preparing the trip budget.\n\n```ui\n{"type":"chart",',
  'visual_invalid':
      'This deliberately invalid block shows the current fallback.\n\n'
      '```ui\n{"type":"map","title":"Unsupported map"}\n```',
};

Future<void> _loadFonts() async {
  await loadDesignGoldenFonts();
  // Math uses package fonts, not Inter. Load the same bundled fonts that the
  // application gets from FontManifest, so test-engine Ahem cannot replace them.
  final manifest =
      jsonDecode(await rootBundle.loadString('FontManifest.json'))
          as List<dynamic>;
  for (final entry in manifest.cast<Map<String, dynamic>>()) {
    final family = entry['family'] as String;
    if (!family.contains('flutter_math_fork')) continue;
    final loader = FontLoader(family);
    for (final font in (entry['fonts'] as List).cast<Map<String, dynamic>>()) {
      loader.addFont(rootBundle.load(font['asset'] as String));
    }
    await loader.load();
  }
}

void main() {
  final index = <String>[
    '# Answer screenshot audit',
    '',
    'Representative fixtures through the shipped TextBubble. '
        'Default deep-navy accent, English, text scale 1, DPR 2. '
        '390 = phone, 760 = desktop. Full answer height; '
        'native inner scrolling stays intact. No committed goldens.',
    '',
    'The twelve Markdown fixtures cover approved mockup sections 1–2. '
        'Each row maps the original capture to the new rendering.',
    '',
  ];
  final failures = <String>[];
  setUpAll(_loadFonts);
  tearDownAll(() async {
    await Directory(_output).create(recursive: true);
    await File('$_output/index.md').writeAsString(
      [
        ...index,
        '',
        '## Render errors',
        '',
        if (failures.isEmpty) 'None.' else ...failures,
        '',
      ].join('\n'),
    );
  });
  for (final brightness in Brightness.values) {
    for (final width in [390, 760]) {
      for (final entry in _fixtures().entries.where(
        (entry) => const {
          'markdown_trip',
          'markdown_extra',
          'markdown_links',
          'markdown_image',
          'table_small',
          'table_wide',
          'table_long',
          'code_python',
          'code_shell',
          'math',
          'web_sources',
          'details',
        }.contains(entry.key),
      )) {
        final name = '${brightness.name}_${width}_${entry.key}';
        testWidgets(name, (tester) async {
          await tester.runAsync(() async {
            for (final fence in RegExp(
              r'```([^\n]*)\n([\s\S]*?)```',
            ).allMatches(entry.value)) {
              await CodeHighlightCache.shared.highlight(fence[2]!, fence[1]!);
            }
          });
          final segments = splitUiSegments(entry.value);
          final blocks = segments.whereType<UiBlockSegment>().toList();
          if (entry.key != 'visual_invalid') {
            expect(
              blocks.map((s) => s.block).whereType<UiBlockInvalid>(),
              isEmpty,
            );
          }
          tester.view.devicePixelRatio = 2;
          tester.view.physicalSize = Size(width * 2, 1800);
          AppLayoutClass.debugOverride = width == 390
              ? AppLayoutClass.phone
              : AppLayoutClass.desktop;
          addTearDown(() {
            tester.view.resetPhysicalSize();
            tester.view.resetDevicePixelRatio();
            AppLayoutClass.debugOverride = null;
          });
          await pumpDesignGolden(
            tester,
            brightness: brightness,
            formFactor: width == 390
                ? DesignGoldenFormFactor.mobile
                : DesignGoldenFormFactor.desktop,
            overrides: [
              messageCitationsProvider(1).overrideWithValue(
                AsyncData([
                  Citation(
                    id: 1,
                    messageId: 1,
                    url: 'https://www.slovenia.info/en',
                    title: 'Slovenia · Official travel guide',
                    createdAt: DateTime(2026, 10, 17),
                  ),
                  Citation(
                    id: 2,
                    messageId: 1,
                    url: 'https://www.visitljubljana.com/en/visitors/',
                    title: 'Visit Ljubljana · City guide',
                    createdAt: DateTime(2026, 10, 17),
                  ),
                ]),
              ),
            ],
            home: Builder(
              builder: (context) => Scaffold(
                backgroundColor: context.chroma.canvas,
                body: SingleChildScrollView(
                  child: RepaintBoundary(
                    key: _captureKey,
                    child: ColoredBox(
                      color: context.chroma.canvas,
                      child: Padding(
                        padding: const EdgeInsets.all(16),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            TextBubble.content(
                              content: entry.value,
                              isUser: false,
                              // Mirrors the newest completed answer. No database
                              // or network access is needed.
                              onUiBlockSend: (_) async => true,
                            ),
                            if (entry.key == 'web_sources')
                              CitationSection(
                                messageContent: entry.value,
                                messageId: 1,
                                webSearchUsed: true,
                              ),
                            // MessageBubble adds this below the body even when
                            // the answer has no stored web-search citations.
                            MessageLinksSection(messageContent: entry.value),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();
          expect(find.byType(UiBlockView), findsNWidgets(blocks.length));
          expect(
            find.byType(UiBlockUnavailable),
            entry.key == 'visual_invalid' ? findsOneWidget : findsNothing,
          );
          expect(
            find.byType(UiBlockSkeleton),
            entry.key == 'visual_pending' ? findsOneWidget : findsNothing,
          );
          final errors = <String>[];
          for (
            var error = tester.takeException();
            error != null;
            error = tester.takeException()
          ) {
            errors.add(error.toString());
          }
          final boundary = tester.renderObject<RenderRepaintBoundary>(
            find.byKey(_captureKey),
          );
          // Engine image callbacks run on real time. Join the entire capture
          // through runAsync so the binding drains its fake-clock microtasks.
          final dimensions = await tester.runAsync(() async {
            final image = await boundary.toImage(pixelRatio: 2);
            try {
              expect(image.width, width * 2);
              await writeScreenshotPng(image, '$_output/$name.png');
              return '${image.width}×${image.height}';
            } finally {
              image.dispose();
            }
          });
          index.add(
            '- `$name.png` → '
            '[new: $name.png]($name.png) — $dimensions px',
          );
          failures.addAll(errors.map((error) => '- $name: $error'));
          expect(errors, isEmpty, reason: 'See $_output/$name.png');
        });
      }
    }
  }
}
