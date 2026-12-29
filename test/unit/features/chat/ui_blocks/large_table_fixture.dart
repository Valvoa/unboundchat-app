// SPDX-License-Identifier: MIT
import 'dart:convert';

// Representative CSV records, not live inventory or model availability.
String largeTableSource({
  int rows = 60,
}) => const JsonEncoder.withIndent('  ').convert({
  'v': 1,
  'type': 'table',
  'title': 'Regional equipment delivery schedule',
  'columns': [
    for (final label in [
      'Reference',
      'Customer',
      'Destination',
      'Equipment',
      'Delivery',
      'Notes',
    ])
      {'label': label},
  ],
  'rows': [
    for (var i = 1; i <= rows; i++)
      [
        'ORDER-${i.toString().padLeft(3, '0')}',
        'Adriatic field operations team $i',
        'Warehouse $i, northern distribution district, Zagreb',
        'Weather-resistant monitoring station with mounting kit',
        '2026-10-${(i % 28 + 1).toString().padLeft(2, '0')} morning delivery window',
        'Call the site coordinator before arrival; check all seals.',
      ],
  ],
});

String fullUnicodeTableSource() => jsonEncode({
  'type': 'table',
  'columns': List.generate(8, (i) => {'label': 'Column $i'}),
  'rows': List.generate(100, (_) => List.filled(8, '🌍' * 120)),
});

// Reconstructed from the retained emulator CSV and its code-block UI dump.
// The dump has five layout-inserted U+200B marks; this is the original JSON.
String emulatorTableSource() {
  final payload = {
    'type': 'table',
    'title': 'unbound-large.csv (60 rows)',
    'columns': [
      {'label': 'row', 'align': 'end'},
      {'label': 'item'},
      {'label': 'value', 'align': 'end'},
    ],
    'rows': [
      for (var i = 1; i <= 60; i++)
        ['$i', 'item-${i.toString().padLeft(2, '0')}', '${i * 7}'],
    ],
  };
  return '${jsonEncode(payload)}\n';
}
