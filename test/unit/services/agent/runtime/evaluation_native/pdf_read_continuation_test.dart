// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/agent/runtime/tools/files/pdf_read_executor.dart';

// The trusted production program runs unchanged against controlled PDFJS text
// items here. Actual PDF parser/browser qualification is a separate native test.
Future<Map<String, dynamic>> extract(
  List<List<Map<String, Object>>> pages, {
  int page = 1,
  int count = 20,
  int start = 0,
  int chars = 24000,
  int textBytes = 24 * 1024,
}) async {
  final program = buildPdfReadProgram(
    page: page,
    pages: count,
    startChar: start,
    maxChars: chars,
    maxTextBytes: textBytes,
  );
  final source =
      '''
const items=${jsonEncode(pages)};
const PDFJS={getDocument:()=>({promise:Promise.resolve({numPages:items.length,
 getPage:async n=>({getTextContent:async()=>({items:items[n-1]})}),destroy:async()=>{}})})};
const ub={readBytes:async()=>new Uint8Array()};
const run=new (Object.getPrototypeOf(async function(){}).constructor)('PDFJS','ub',${jsonEncode(program)});
console.log(JSON.stringify(await run(PDFJS,ub)));
''';
  final result = await Process.run(
    Platform.environment['UNBOUND_TEST_NODE'] ?? 'node',
    ['--input-type=module', '-e', source],
  ).timeout(const Duration(seconds: 5));
  expect(result.exitCode, 0, reason: '${result.stderr}');
  return (jsonDecode(result.stdout as String) as Map).cast<String, dynamic>();
}

void main() {
  test(
    'Unicode continuation preserves supplementary characters and pages',
    () async {
      final pages = [
        [
          {'str': 'A😀B𐐷C', 'hasEOL': true},
        ],
        [
          {'str': 'next page', 'hasEOL': true},
        ],
      ];
      final restored = StringBuffer();
      var page = 1, start = 0;
      var calls = 0;
      while (true) {
        final result = await extract(pages, page: page, start: start, chars: 3);
        for (final row in result['pages'] as List) {
          final text = row['text'] as String;
          expect(row['end_char'] - row['start_char'], text.runes.length);
          expect(text, isNot(contains('\uFFFD')));
          restored.write(text);
        }
        calls++;
        if (result['next_page'] == null) break;
        page = result['next_page'] as int;
        start = result['next_char'] as int;
        expect(calls, lessThan(20));
      }
      expect(restored.toString(), 'A😀B𐐷C\nnext page\n');
    },
  );

  test(
    'escaped UTF8 clipping continues without skipping or replacing digits',
    () async {
      final text = '${'😀\u0001' * 4000}3.5 41.0 41.8';
      final pages = [
        [
          {'str': text, 'hasEOL': false},
        ],
      ];
      final first = await extract(pages);
      expect(first['truncated'], true);
      expect(first['next_page'], 1);
      expect(utf8.encode(jsonEncode(first)).length, lessThanOrEqualTo(30000));
      final second = await extract(pages, start: first['next_char'] as int);
      expect(second['next_page'], isNull);
      expect(
        '${(first['pages'] as List).single['text']}${(second['pages'] as List).single['text']}',
        text,
      );
    },
  );

  test('only PDFJS explicit item whitespace and hasEOL are retained', () async {
    final result = await extract([
      [
        {'str': 'Training took ', 'hasEOL': false},
        {'str': '3.', 'hasEOL': false},
        {'str': '5 days', 'hasEOL': true},
        {'str': '41.', 'hasEOL': false},
        {'str': '0', 'hasEOL': false},
      ],
    ]);
    expect(
      (result['pages'] as List).single['text'],
      'Training took 3.5 days\n41.0',
    );
  });
  test(
    'reserved provenance budget clips escaped text without breaking continuation',
    () async {
      final text = '😀"\u0001' * 4000;
      final pages = [
        [
          {'str': text, 'hasEOL': false},
        ],
      ];
      final first = await extract(pages, textBytes: 12000);
      expect(first['truncated'], true);
      expect(utf8.encode(jsonEncode(first)).length, lessThan(13000));
      final restored = StringBuffer((first['pages'] as List).single['text']);
      var next = first;
      var calls = 1;
      while (next['next_page'] != null) {
        next = await extract(pages, start: next['next_char'] as int);
        restored.write((next['pages'] as List).single['text']);
        expect(++calls, lessThan(6));
      }
      expect(restored.toString(), text);
    },
  );
}
