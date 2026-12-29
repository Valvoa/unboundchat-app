// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/document/agent_document_service.dart';
import 'package:unboundchat/services/document/office_package_preflight.dart';

import '../../../helpers/service_failure_logs.dart';

const service = AgentDocumentService();
Uint8List package(Map<String, String> parts) {
  final archive = Archive();
  parts.forEach(
    (name, text) => archive.addFile(ArchiveFile.string(name, text)),
  );
  return Uint8List.fromList(ZipEncoder().encode(archive));
}

Uint8List docx(String body) => package({
  'word/document.xml':
      '<w:document xmlns:w="urn:w"><w:body>$body'
      '</w:body></w:document>',
});
String paragraph(String text, {bool heading = false}) =>
    '<w:p>${heading ? '<w:pPr><w:pStyle w:val="Heading1"/></w:pPr>' : ''}'
    '<w:r><w:t>$text</w:t></w:r></w:p>';
String part(List<int> bytes, String name) =>
    utf8.decode(ZipDecoder().decodeBytes(bytes).findFile(name)!.content);

Future<Uint8List> slide(String body) async {
  final original = await service.buildPptx(
    fileName: 'test',
    slides: const [AgentDocumentSlideSpec(title: 'Title', body: 'Body')],
  );
  final archive = ZipDecoder().decodeBytes(original.bytes);
  archive.addFile(
    ArchiveFile.string(
      'ppt/slides/slide1.xml',
      '<p:sld xmlns:p="urn:p" xmlns:a="urn:a"><p:cSld><p:spTree>'
          '$body</p:spTree></p:cSld></p:sld>',
    ),
  );
  return Uint8List.fromList(ZipEncoder().encode(archive));
}

String pdfStreams(List<int> bytes) {
  final raw = latin1.decode(bytes);
  final streams = StringBuffer();
  for (final match in RegExp(
    r'<<(.*?)>>\s*stream\r?\n(.*?)\r?\nendstream',
    dotAll: true,
  ).allMatches(raw)) {
    final data = latin1.encode(match[2]!);
    streams.write(
      latin1.decode(
        match[1]!.contains('/FlateDecode')
            ? const ZLibDecoder().decodeBytes(data)
            : data,
      ),
    );
  }
  return streams.toString();
}

// This fixture uses only Inter Regular. Read actual text-showing operands;
// the font map alone can include characters from text that never reached a page.
String pdfDrawnText(List<int> bytes) {
  final streams = pdfStreams(bytes);
  final maps = RegExp(
    r'beginbfchar\s*(.*?)\s*endbfchar',
    dotAll: true,
  ).allMatches(streams).toList();
  expect(maps, hasLength(1), reason: 'Single-font paragraph fixture');
  final characters = <String, int>{
    for (final entry in RegExp(
      r'<([0-9A-Fa-f]{4})>\s*<([0-9A-Fa-f]{4})>',
    ).allMatches(maps.single[1]!))
      entry[1]!.toLowerCase(): int.parse(entry[2]!, radix: 16),
  };
  final text = StringBuffer();
  for (final show in RegExp(
    r'BT\s+[^\[]*\[(.*?)\]\s*TJ',
    dotAll: true,
  ).allMatches(streams)) {
    for (final operand in RegExp(r'<([0-9A-Fa-f]+)>').allMatches(show[1]!)) {
      final glyphs = operand[1]!;
      expect(glyphs.length % 4, 0);
      for (var i = 0; i < glyphs.length; i += 4) {
        final code = glyphs.substring(i, i + 4).toLowerCase();
        expect(
          characters,
          contains(code),
          reason: 'Unmapped drawn glyph $code',
        );
        text.writeCharCode(characters[code]!);
      }
    }
  }
  return text.toString();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  for (final replacement in [
    'Name,Value\n"unclosed,42',
    'Name,Value\n"closed"extra,42',
    List.filled(81, 'cell').join(','),
    List.filled(5001, 'cell').join('\n'),
  ]) {
    test(
      'g1xvw rejects malformed or oversized records ${replacement.length}',
      () async {
        final original = await service.buildXlsx(
          fileName: 'test',
          rows: const [
            ['old'],
          ],
        );
        final logs = captureServiceFailureLogs();
        await expectLater(
          service.rewrite(
            bytes: original.bytes,
            fileName: 'test.xlsx',
            selector: 'xlsx:sheet:0',
            replacementText: replacement,
          ),
          throwsA(isA<FormatException>()),
        );
        expectServiceFailureLog(
          logs,
          event: 'agent.document_worker.degraded',
          source: 'agent_document_service',
        );
      },
    );
  }
  test('g1xvw quoted TSV and empty cells retain their positions', () async {
    final original = await service.buildXlsx(
      fileName: 'test',
      rows: const [
        ['old'],
      ],
    );
    final rewritten = await service.rewrite(
      bytes: original.bytes,
      fileName: 'test.xlsx',
      selector: 'xlsx:sheet:0',
      replacementText: 'Name\tValue\tTail\n"a\tb"\t\t""',
    );
    final xml = part(rewritten.bytes, 'xl/worksheets/sheet1.xml');
    expect(xml, contains('a\tb'));
    expect(xml, contains('r="B2"'));
    expect(xml, contains('r="C2"'));
  });
  test(
    'y795m valid against corrupt is an error rather than deletions',
    () async {
      final bytes = docx(paragraph('Keep'));
      final logs = captureServiceFailureLogs();
      await expectLater(
        service.compare(
          oldBytes: bytes,
          newBytes: docx('<broken>'),
          fileName: 'test.docx',
        ),
        throwsA(isA<FormatException>()),
      );
      expectServiceFailureLog(
        logs,
        event: 'agent.document_worker.degraded',
        source: 'agent_document_service',
      );
    },
  );
  for (final format in ['docx', 'xlsx', 'pptx']) {
    test('y795m rejects a wrong required XML root for $format', () async {
      final generated = switch (format) {
        'docx' => await service.buildDocx(
          fileName: 'test',
          content: 'Original',
        ),
        'xlsx' => await service.buildXlsx(
          fileName: 'test',
          rows: const [
            ['Original'],
          ],
        ),
        _ => await service.buildPptx(
          fileName: 'test',
          slides: const [
            AgentDocumentSlideSpec(title: 'Title', body: 'Original'),
          ],
        ),
      };
      final archive = ZipDecoder().decodeBytes(generated.bytes);
      final name = switch (format) {
        'docx' => 'word/document.xml',
        'xlsx' => 'xl/workbook.xml',
        _ => 'ppt/presentation.xml',
      };
      archive.addFile(ArchiveFile.string(name, '<broken/>'));
      final corrupt = ZipEncoder().encode(archive);
      final logs = captureServiceFailureLogs();
      await expectLater(
        service.compare(
          oldBytes: corrupt,
          newBytes: corrupt,
          fileName: 'test.$format',
        ),
        throwsA(isA<FormatException>()),
      );
      expectServiceFailureLog(
        logs,
        event: 'agent.document_worker.degraded',
        source: 'agent_document_service',
      );
    });
  }
  test('dzp5j line allocation is bounded before splitting', () async {
    final bytes = docx(paragraph('x\n' * 100001));
    final logs = captureServiceFailureLogs();
    await expectLater(
      service.compare(oldBytes: bytes, newBytes: bytes, fileName: 'test.docx'),
      throwsA(isA<FormatException>()),
    );
    expectServiceFailureLog(
      logs,
      event: 'agent.document_worker.degraded',
      source: 'agent_document_service',
    );
  });
  for (final type in [0xa000, 0x2000, 0x1000, 0xc000]) {
    for (final suffix in ['', '/']) {
      test('9jnjg keeps rejecting special Unix type $type suffix $suffix', () {
        final bytes = package({'special$suffix': 'target'});
        final view = ByteData.sublistView(bytes);
        for (var i = 0; i + 46 < bytes.length; i++) {
          if (view.getUint32(i, Endian.little) == 0x02014b50) {
            view.setUint16(i + 4, 3 << 8 | 20, Endian.little);
            view.setUint32(i + 38, (type | 0x180) << 16, Endian.little);
          }
        }
        expect(
          preflightOfficePackage(
            bytes,
            maxEntries: 10,
            maxExpandedBytes: 10000,
          ),
          OfficePackagePreflightRejection.unsupportedEntry,
        );
      });
    }
  }
  test('dzp5j shared-string derived text is bounded before comparison', () async {
    final original = await service.buildXlsx(
      fileName: 'test',
      rows: const [
        ['x'],
      ],
    );
    final archive = ZipDecoder().decodeBytes(original.bytes);
    archive.addFile(
      ArchiveFile.string(
        'xl/sharedStrings.xml',
        '<sst><si><t>${'x' * 32000}</t></si></sst>',
      ),
    );
    archive.addFile(
      ArchiveFile.string(
        'xl/worksheets/sheet1.xml',
        '<worksheet><sheetData><row>${List.generate(900, (i) => '<c r="A${i + 1}" t="s"><v>0</v></c>').join()}</row></sheetData></worksheet>',
      ),
    );
    final bytes = ZipEncoder().encode(archive);
    final logs = captureServiceFailureLogs();
    await expectLater(
      service.compare(oldBytes: bytes, newBytes: bytes, fileName: 'test.xlsx'),
      throwsA(isA<FormatException>()),
    );
    expectServiceFailureLog(
      logs,
      event: 'agent.document_worker.degraded',
      source: 'agent_document_service',
    );
  });

  test(
    '6fzdo advertised heading selector ignores empty headings consistently',
    () async {
      final original = docx(
        paragraph('', heading: true) +
            paragraph('Keep') +
            paragraph('Results', heading: true) +
            paragraph('Old results'),
      );
      final outline = await service.outline(
        bytes: original,
        fileName: 'test.docx',
      );
      final selector = outline.sections
          .singleWhere((s) => s.label == 'Results')
          .id;
      final result = await service.rewrite(
        bytes: original,
        fileName: 'test.docx',
        selector: selector,
        replacementText: 'New results',
      );
      final xml = part(result.bytes, 'word/document.xml');
      expect(xml, contains('Keep'));
      expect(xml, contains('Results'));
      expect(xml, isNot(contains('Old results')));
      expect(part(original, 'word/document.xml'), contains('Old results'));
    },
  );

  test(
    '9jnjg Unix permission-only entries are readable and rewritable',
    () async {
      final bytes = docx(paragraph('Original'));
      final view = ByteData.sublistView(bytes);
      for (var i = 0; i + 46 < bytes.length; i++) {
        if (view.getUint32(i, Endian.little) == 0x02014b50) {
          view.setUint16(i + 4, 3 << 8 | 20, Endian.little);
          view.setUint32(i + 38, 0x180 << 16, Endian.little);
        }
      }
      expect(
        preflightOfficePackage(bytes, maxEntries: 10, maxExpandedBytes: 10000),
        isNull,
      );
      expect(
        (await service.outline(bytes: bytes, fileName: 'test.docx')).supported,
        isTrue,
      );
      final rewritten = await service.rewrite(
        bytes: bytes,
        fileName: 'test.docx',
        selector: 'docx:p:0',
        replacementText: 'Changed',
      );
      expect(part(rewritten.bytes, 'word/document.xml'), contains('Changed'));
    },
  );

  test(
    'gayah service rejects paragraph overflow instead of successful truncation',
    () async {
      final logs = captureServiceFailureLogs();
      await expectLater(
        service.buildPdf(
          fileName: 'test',
          content: List.filled(301, 'Paragraph').join('\n'),
        ),
        throwsA(isA<FormatException>()),
      );
      expectServiceFailureLog(
        logs,
        event: 'agent.document_worker.degraded',
        source: 'agent_document_service',
      );
    },
  );

  test('0fqxu long PDF paragraph spans pages and keeps its tail', () async {
    final pdf = await service.buildPdf(
      fileName: 'test',
      content: '${'word ' * 4000}FINALPARAGRAPH',
    );
    final text = pdfDrawnText(pdf.bytes);
    expect(text, endsWith('FINALPARAGRAPH'));
    expect(RegExp('word').allMatches(text), hasLength(4000));
    expect(
      RegExp(r'/Type\s*/Page\b').allMatches(latin1.decode(pdf.bytes)).length,
      greaterThan(1),
    );
  });

  for (final name in [
    'test.docx',
    'test.xlsx',
    'test.pptx',
    'test.pdf',
    'test.bin',
  ]) {
    test(
      'y795m $name extraction failure cannot become successful comparison',
      () async {
        final logs = captureServiceFailureLogs();
        await expectLater(
          service.compare(oldBytes: [1, 2], newBytes: [1, 2], fileName: name),
          throwsA(isA<FormatException>()),
        );
        expectServiceFailureLog(
          logs,
          event: 'agent.document_worker.degraded',
          source: 'agent_document_service',
        );
      },
    );
  }
  test('y795m valid empty DOCX still compares successfully', () async {
    final bytes = docx('');
    expect(
      (await service.compare(
        oldBytes: bytes,
        newBytes: bytes,
        fileName: 'test.docx',
      )).changed,
      isFalse,
    );
  });
  for (final pair in [('A\nA', 'A'), ('A\nB', 'B\nA')]) {
    test('c3pu0 preserves sequence and multiplicity $pair', () async {
      final old = await service.buildDocx(fileName: 'old', content: pair.$1);
      final next = await service.buildDocx(fileName: 'next', content: pair.$2);
      final diff = await service.compare(
        oldBytes: old.bytes,
        newBytes: next.bytes,
        fileName: 'test.docx',
        maxExcerpts: 1,
      );
      expect(diff.changedLineCount, pair.$1 == 'A\nA' ? 1 : 2);
      expect(diff.excerpts, hasLength(1));
    });
  }
  test('c3pu0 excessive diff work is rejected explicitly', () async {
    final old = await service.buildDocx(
      fileName: 'old',
      content: List.generate(2000, (i) => 'old$i').join('\n'),
    );
    final next = await service.buildDocx(
      fileName: 'next',
      content: List.generate(2000, (i) => 'new$i').join('\n'),
    );
    final logs = captureServiceFailureLogs();
    await expectLater(
      service.compare(
        oldBytes: old.bytes,
        newBytes: next.bytes,
        fileName: 'test.docx',
      ),
      throwsA(isA<FormatException>()),
    );
    expectServiceFailureLog(
      logs,
      event: 'agent.document_worker.degraded',
      source: 'agent_document_service',
    );
  });

  test('t9eil reads table paragraphs in slide order', () async {
    final bytes = await slide(
      '<p:sp><p:txBody><a:p><a:r><a:t>Before</a:t>'
      '</a:r></a:p></p:txBody></p:sp><p:graphicFrame><a:graphic><a:graphicData>'
      '<a:tbl><a:tr><a:tc><a:txBody><a:p><a:r><a:t>Revenue 42</a:t></a:r>'
      '</a:p></a:txBody></a:tc></a:tr></a:tbl></a:graphicData></a:graphic>'
      '</p:graphicFrame><p:sp><p:txBody><a:p><a:r><a:t>After</a:t></a:r>'
      '</a:p></p:txBody></p:sp>',
    );
    final result = await service.readOfficeText(
      bytes: bytes,
      format: AgentDocumentFormat.pptx,
    );
    expect(result.category, AgentOfficeTextCategory.complete);
    expect(result.text, 'Slide 1\nBefore\nRevenue 42\nAfter\n');
  });
  test(
    'j4yd9 runs join within paragraphs and explicit breaks remain',
    () async {
      final bytes = await slide(
        '<p:sp><p:txBody><a:p><a:r><a:t>Un</a:t></a:r>'
        '<a:r><a:rPr b="1"/><a:t>bound</a:t></a:r><a:br/><a:r><a:t>Chat</a:t>'
        '</a:r></a:p><a:p><a:r><a:t>Next</a:t></a:r></a:p></p:txBody></p:sp>',
      );
      expect(
        await service.readPresentationText(bytes: bytes, fileName: 'test.pptx'),
        'Slide 1\nUnbound\nChat\nNext\n',
      );
    },
  );
  for (final format in ['docx', 'pptx']) {
    test(
      'eqxkq $format preserves supplementary scalars across styled runs',
      () async {
        final bytes = format == 'docx'
            ? docx(
                '<w:p><w:r><w:rPr><w:b/></w:rPr><w:t>A</w:t></w:r>'
                '<w:r><w:rPr><w:i/></w:rPr><w:t>B</w:t></w:r></w:p>',
              )
            : await slide(
                '<p:sp><p:txBody><a:p><a:r><a:rPr b="1"/><a:t>A</a:t>'
                '</a:r><a:r><a:rPr i="1"/><a:t>B</a:t></a:r></a:p></p:txBody></p:sp>',
              );
        final result = await service.rewrite(
          bytes: bytes,
          fileName: 'test.$format',
          selector: format == 'docx' ? 'docx:p:0' : 'pptx:shape:0:0',
          replacementText: '😀',
        );
        final xml = part(
          result.bytes,
          format == 'docx' ? 'word/document.xml' : 'ppt/slides/slide1.xml',
        );
        expect(xml, contains('😀'));
        expect(xml, isNot(contains('�')));
        expect(xml, contains(format == 'docx' ? 'w:i' : 'i="1"'));
      },
    );
  }
  test(
    'g1xvw quoted delimiters newlines quotes and spaces stay literal',
    () async {
      final original = await service.buildXlsx(
        fileName: 'test',
        rows: const [
          ['old'],
        ],
      );
      final rewritten = await service.rewrite(
        bytes: original.bytes,
        fileName: 'test.xlsx',
        selector: 'xlsx:sheet:0',
        replacementText:
            'Name,Amount\r\n"Smith, Jane",42\r\n"two\nlines","a""b"\r\n" spaced ",7',
      );
      final table = await service.readWorkbookTables(
        bytes: rewritten.bytes,
        fileName: 'test.xlsx',
      );
      expect(table.sheets.single.rows[0], ['Smith, Jane', '42']);
      final xml = part(rewritten.bytes, 'xl/worksheets/sheet1.xml');
      expect(xml, contains('two\nlines'));
      expect(xml, contains('a"b'));
      expect(xml, contains(' spaced '));
    },
  );
}
