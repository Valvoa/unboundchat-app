// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/agent/code/agent_code_sandbox.dart';
import 'package:unboundchat/services/agent/code/fixed_pdf_parser.dart';

Map<String, dynamic> chunk(String text, {int index = 0}) => {
  'type': 'pdf_chunk',
  'index': index,
  'text': text,
  'utf16': text.length,
  'utf8': utf8.encode(text).length,
};
Map<String, dynamic> done(
  String text, {
  int frames = 1,
  String category = 'complete',
}) => {
  'type': 'pdf_done',
  'category': category,
  'frames': frames,
  'utf16': text.length,
  'utf8': utf8.encode(text).length,
  'pages': 1,
};

void main() {
  test('source is copied before caller mutation and cannot be modified', () {
    final bytes = Uint8List.fromList([1, 2, 3]);
    final request = FixedPdfRequest(bytes: bytes);
    bytes[0] = 9;
    expect(request.bytes, [1, 2, 3]);
    expect(() => request.bytes[0] = 9, throwsUnsupportedError);
  });
  test('fixed25MiB source cap is independent of public20MiB code cap', () {
    final bytes = Uint8List(fixedPdfInputBytes);
    expect(FixedPdfRequest(bytes: bytes).bytes.length, fixedPdfInputBytes);
    expect(
      () => FixedPdfRequest(bytes: Uint8List(fixedPdfInputBytes + 1)),
      throwsArgumentError,
    );
    expect(
      () => CodeRunRequest(
        code: 'return 1',
        inputs: [
          CodeInputFile(
            name: 'original.pdf',
            mimeType: 'application/pdf',
            data: bytes,
          ),
        ],
      ),
      throwsArgumentError,
    );
    expect(codeMaxInputBytes, 20 * 1024 * 1024);
    expect(codeMaxOutputBytes, 10 * 1024 * 1024);
  });
  test('scalar-preserving frames retain actual CJK and astral text', () {
    final collector = FixedPdfTextCollector();
    const text = '文字😀\nالتالي';
    collector.add(chunk(text));
    final result = collector.finish(done(text));
    expect(result.category, FixedPdfCategory.complete);
    expect(result.text, text);
  });
  for (final invalid in <String, Map<String, dynamic>>{
    'gap': chunk('data', index: 1),
    'forgedUTF16': chunk('data')..['utf16'] = 3,
    'forgedUTF8': chunk('文字')..['utf8'] = 2,
    'isolatedSurrogate': chunk(String.fromCharCode(0xd800)),
    'emptyFrame': chunk(''),
    'extraAuthority': chunk('data')..['url'] = 'http://localhost/',
    'publicRPC': {'type': 'tool_rpc', 'id': 1, 'tool': 'read_file', 'args': {}},
    'oversizedChunk': chunk('a' * (fixedPdfChunkBytes + 1)),
  }.entries) {
    test('${invalid.key} refuses before retaining text', () {
      expect(
        () => FixedPdfTextCollector().add(invalid.value),
        throwsFormatException,
      );
    });
  }
  test('duplicate frame refuses while valid first frame remains owned', () {
    final collector = FixedPdfTextCollector()..add(chunk('one'));
    expect(() => collector.add(chunk('one')), throwsFormatException);
  });
  test('forged completion counters refuse partial-result promotion', () {
    final collector = FixedPdfTextCollector()..add(chunk('one'));
    expect(
      () => collector.finish(done('one', frames: 2)),
      throwsFormatException,
    );
  });
  test('no extra data or terminal may follow the original terminal', () {
    final collector = FixedPdfTextCollector()..add(chunk('one'));
    collector.finish(done('one'));
    expect(() => collector.add(chunk('two', index: 1)), throwsFormatException);
    expect(() => collector.finish(done('one')), throwsFormatException);
  });
  test('malformed partial parser text is never an ordinary text result', () {
    final collector = FixedPdfTextCollector()..add(chunk('partial'));
    final result = collector.finish(done('partial', category: 'malformed'));
    expect(result.category, FixedPdfCategory.malformed);
    expect(result.text, isEmpty);
  });
  test('scanned multipage separators do not masquerade as a text layer', () {
    final collector = FixedPdfTextCollector()..add(chunk('\n'));
    final result = collector.finish(done('\n', category: 'empty'));
    expect(result.category, FixedPdfCategory.empty);
    expect(result.text, isEmpty);
  });
  test(
    'full old UTF16 bound uses bounded frames and independent UTF8 count',
    () {
      final collector = FixedPdfTextCollector();
      const frameUnits = 16384;
      final text = '字' * frameUnits;
      for (var index = 0; index < fixedPdfTextUnits ~/ frameUnits; index++) {
        collector.add(chunk(text, index: index));
      }
      expect(
        () => collector.add(chunk('字', index: fixedPdfTextUnits ~/ frameUnits)),
        throwsFormatException,
      );
      final result = collector.finish({
        'type': 'pdf_done',
        'category': 'complete',
        'frames': fixedPdfTextUnits ~/ frameUnits,
        'utf16': fixedPdfTextUnits,
        'utf8': fixedPdfTextBytes,
        'pages': 1,
      });
      expect(result.text.length, fixedPdfTextUnits);
    },
  );
}
