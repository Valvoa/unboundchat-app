// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/agent/agent_run_lifecycle.dart'
    show AgentRunCancelledException;
import 'package:unboundchat/services/document/agent_document_service.dart';
import 'package:xml/xml.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const service = AgentDocumentService();

  test('cancelling a busy Office worker ends it without a result', () async {
    final cancellation = Completer<void>();
    final workerMessages = ReceivePort();
    final started = Completer<void>();
    final observed = <String>[];
    final subscription = workerMessages.listen((message) {
      observed.add(message as String);
      if (message == 'started') started.complete();
    });
    var exits = 0;
    final worker = AgentDocumentService(
      officeWorkerProbePort: workerMessages.sendPort,
      officeWorkerTestDelay: const Duration(seconds: 3),
      onOfficeWorkerExited: () => exits++,
    );
    try {
      final pending = worker.readWorkbookTables(
        bytes: _paddedSheetXlsxBytes(paddingBytes: 256 * 1024, stored: true),
        fileName: 'large.xlsx',
        cancellationSignal: cancellation.future,
      );
      await started.future.timeout(const Duration(seconds: 2));
      cancellation.complete();
      await expectLater(
        pending.timeout(const Duration(seconds: 1)),
        throwsA(isA<AgentRunCancelledException>()),
      );
      expect(exits, 1, reason: 'Cancellation must wait for worker exit.');
      expect(observed, ['started'], reason: 'No worker output may escape.');
    } finally {
      await subscription.cancel();
      workerMessages.close();
    }
  });

  test('a large workbook is parsed on another isolate', () async {
    var runs = 0;
    final worker = AgentDocumentService(
      officeWorkRunner: <R>(R Function() work) async {
        runs++;
        return work();
      },
    );
    final bytes = _paddedSheetXlsxBytes(paddingBytes: 256 * 1024, stored: true);
    expect(bytes.length, greaterThanOrEqualTo(256 * 1024));
    final pending = worker.readWorkbookTables(
      bytes: bytes,
      fileName: 'large.xlsx',
    );
    expect(pending, isA<Future<AgentWorkbookTableReadResult>>());
    final result = await pending;
    expect(runs, 1);
    expect(result.supported, isTrue);
    expect(result.sheets.single.rawHeaders, ['Region']);
  });

  test(
    'a deflated large worksheet uses a worker and yields to UI events',
    () async {
      final bytes = _paddedSheetXlsxBytes(paddingBytes: 8 * 1024 * 1024);
      expect(bytes.length, lessThan(256 * 1024));
      var workerRuns = 0;
      final probe = AgentDocumentService(
        officeWorkRunner: <R>(R Function() work) async {
          workerRuns++;
          return work();
        },
      );
      final probed = await probe.readWorkbookTables(
        bytes: bytes,
        fileName: 'compressed.xlsx',
      );
      expect(probed.supported, isTrue);
      expect(
        workerRuns,
        1,
        reason: 'ZIP size does not bound XML parsing work.',
      );

      var heartbeat = false;
      Timer.run(() => heartbeat = true);
      final result = await service.readWorkbookTables(
        bytes: bytes,
        fileName: 'compressed.xlsx',
      );
      expect(
        heartbeat,
        isTrue,
        reason: 'The caller event loop must keep running.',
      );
      expect(result.supported, isTrue);
      expect(result.sheets.single.rawHeaders, ['Region']);
    },
  );

  test('the inflation budget still applies off the isolate', () async {
    const bounded = AgentDocumentService(officeExpansionLimitBytes: 320 * 1024);
    final bytes = _paddedSheetXlsxBytes(
      paddingBytes: 128 * 1024,
      sheetCount: 3,
      stored: true,
    );
    expect(bytes.length, greaterThanOrEqualTo(256 * 1024));
    final pending = bounded.readWorkbookTables(
      bytes: bytes,
      fileName: 'large.xlsx',
    );
    expect(pending, isA<Future<AgentWorkbookTableReadResult>>());
    final result = await pending;
    expect(result.supported, isFalse);
    expect(result.error, contains('expands beyond the supported size'));
    final single = await bounded.readWorkbookTables(
      bytes: _paddedSheetXlsxBytes(paddingBytes: 128 * 1024, stored: true),
      fileName: 'single.xlsx',
    );
    expect(single.supported, isTrue);
  });

  test(
    "a malformed package's FormatException still crosses the isolate boundary",
    () async {
      final small = await service.readWorkbookTables(
        bytes: const [1, 2, 3],
        fileName: 'broken.xlsx',
      );
      final pending = service.readWorkbookTables(
        bytes: Uint8List(256 * 1024),
        fileName: 'broken.xlsx',
      );
      expect(pending, isA<Future<AgentWorkbookTableReadResult>>());
      final large = await pending;
      expect(large.supported, isFalse);
      expect(large.error, small.error);
      expect(large.error, 'Malformed XLSX document: invalid ZIP package.');
      await expectLater(
        () => service.rewrite(
          bytes: Uint8List(256 * 1024),
          fileName: 'broken.docx',
          selector: 'docx:p:0',
          replacementText: 'New body',
        ),
        throwsA(
          isA<FormatException>().having(
            (error) => error.message,
            'message',
            'Malformed DOCX document: invalid ZIP package.',
          ),
        ),
      );
    },
  );

  test('a small workbook is also dispatched to the worker', () async {
    var runs = 0;
    final worker = AgentDocumentService(
      officeWorkRunner: <R>(R Function() work) async {
        runs++;
        return work();
      },
    );
    final bytes = _paddedSheetXlsxBytes(paddingBytes: 0);
    expect(bytes.length, lessThan(256 * 1024));
    final pending = worker.readWorkbookTables(
      bytes: bytes,
      fileName: 'small.xlsx',
    );
    expect(runs, 1);
    final result = await pending;
    expect(runs, 1);
    expect(result.supported, isTrue);
    expect(result.sheets.single.rawHeaders, ['Region']);
  });

  test('an inflation probe forces the inline path', () async {
    var runs = 0;
    var inflated = 0;
    final worker = AgentDocumentService(
      onOfficeBytesInflated: (count) => inflated += count,
      officeWorkRunner: <R>(R Function() work) async {
        runs++;
        return work();
      },
    );
    final bytes = _paddedSheetXlsxBytes(paddingBytes: 256 * 1024, stored: true);
    expect(bytes.length, greaterThanOrEqualTo(256 * 1024));
    final pending = worker.readWorkbookTables(
      bytes: bytes,
      fileName: 'large.xlsx',
    );
    // Inflation has happened before the future is awaited.
    expect(inflated, greaterThanOrEqualTo(256 * 1024));
    final result = await pending;
    expect(runs, 0);
    expect(result.supported, isTrue);
    expect(result.sheets.single.rawHeaders, ['Region']);
  });

  test('the symbolic-link package is still rejected off the isolate', () async {
    final bytes = _forgeSymbolicLink(
      _paddedSheetXlsxBytes(paddingBytes: 256 * 1024, stored: true),
      'xl/worksheets/sheet1.xml',
    );
    expect(bytes.length, greaterThanOrEqualTo(256 * 1024));
    final result = await service.readWorkbookTables(
      bytes: bytes,
      fileName: 'link.xlsx',
    );
    expect(result.supported, isFalse);
    expect(result.error, 'Malformed XLSX document: invalid ZIP package.');
  });

  test(
    'outline rewrite and compare return data across a real isolate',
    () async {
      final bytes = _paddedSheetXlsxBytes(
        paddingBytes: 256 * 1024,
        stored: true,
      );
      expect(bytes.length, greaterThanOrEqualTo(256 * 1024));
      final outline = await service.outline(
        bytes: bytes,
        fileName: 'large.xlsx',
      );
      expect(outline.supported, isTrue);
      expect(outline.sections.single.toJson()['headers'], ['Region']);
      final rewritten = await service.rewrite(
        bytes: bytes,
        fileName: 'large.xlsx',
        selector: 'xlsx:sheet:0',
        replacementText: 'Region\nWest',
      );
      expect(rewritten.replacementCount, 2);
      final comparison = await service.compare(
        oldBytes: bytes,
        newBytes: rewritten.bytes,
        fileName: 'large.xlsx',
      );
      expect(comparison.changed, isTrue);
      expect(comparison.excerpts, contains('+ A2: West'));
    },
  );

  test('builds structurally valid DOCX package', () async {
    final generated = await _syntheticDocx(service);

    expect(generated.fileName, 'synthetic.docx');
    expect(generated.mimeType, agentDocumentDocxMimeType);
    expect(generated.format, AgentDocumentFormat.docx);
    _expectDocxPackage(generated.bytes);

    final document = _zipXml(generated.bytes, 'word/document.xml');
    expect(_descendants(document, 'p').map(_paragraphText), [
      'Title',
      'Old body',
    ]);
  });

  test('builds structurally valid XLSX package', () async {
    final generated = await _syntheticXlsx(service);

    expect(generated.fileName, 'synthetic.xlsx');
    expect(generated.mimeType, agentDocumentXlsxMimeType);
    expect(generated.format, AgentDocumentFormat.xlsx);
    _expectXlsxPackage(generated.bytes);

    final workbook = _zipXml(generated.bytes, 'xl/workbook.xml');
    final sheet = _zipXml(generated.bytes, 'xl/worksheets/sheet1.xml');
    final styles = _zipXml(generated.bytes, 'xl/styles.xml');
    expect(_attr(_descendants(workbook, 'sheet').single, 'name'), 'Data');
    expect(_attr(_descendants(styles, 'cellXfs').single, 'count'), '2');
    expect(_attr(_firstDescendant(sheet, 'dimension')!, 'ref'), 'A1:B2');
    expect(_attr(_firstDescendant(sheet, 'pane')!, 'state'), 'frozen');
    expect(_attr(_firstDescendant(sheet, 'pane')!, 'topLeftCell'), 'A2');
    expect(_descendants(sheet, 'col'), hasLength(2));
    expect(_attr(_firstDescendant(sheet, 'autoFilter')!, 'ref'), 'A1:B2');
    final cells = _descendants(sheet, 'c').toList(growable: false);
    expect(cells.take(2).map((cell) => _attr(cell, 's')), ['1', '1']);
    expect(cells.skip(2).map((cell) => _attr(cell, 's')), [null, null]);
    expect(_descendants(sheet, 'c').map((cell) => _attr(cell, 't')).toSet(), {
      'inlineStr',
    });
    expect(_descendants(sheet, 't').map((text) => text.innerText), [
      'Region',
      'Amount',
      'West',
      '10',
    ]);
  });

  test(
    'builds multi-sheet XLSX workbooks with unique sanitized names',
    () async {
      final generated = await service.buildXlsxWorkbook(
        fileName: 'multi',
        sheets: const [
          AgentXlsxSheetSpec(
            sheetName: 'Revenue/2026*Draft?',
            rows: [
              ['Region', 'Amount'],
              ['West', '10'],
            ],
          ),
          AgentXlsxSheetSpec(
            sheetName: 'Revenue 2026 Draft',
            rows: [
              ['Owner', 'Status'],
              ['Mina', 'Open'],
            ],
          ),
          AgentXlsxSheetSpec(
            sheetName: '   ',
            rows: [
              ['Only'],
            ],
          ),
        ],
      );

      _expectXlsxPackage(generated.bytes, sheetCount: 3);
      final workbook = _zipXml(generated.bytes, 'xl/workbook.xml');
      expect(
        _descendants(workbook, 'sheet').map((sheet) => _attr(sheet, 'name')),
        ['Revenue 2026 Draft', 'Revenue 2026 Draft (2)', 'Sheet3'],
      );
      expect(
        _descendants(workbook, 'sheet').map((sheet) => _attr(sheet, 'r:id')),
        ['rId1', 'rId2', 'rId3'],
      );

      final secondSheet = _zipXml(generated.bytes, 'xl/worksheets/sheet2.xml');
      expect(
        _attr(_firstDescendant(secondSheet, 'dimension')!, 'ref'),
        'A1:B2',
      );
      expect(
        _attr(_firstDescendant(secondSheet, 'autoFilter')!, 'ref'),
        'A1:B2',
      );

      final tables = await service.readWorkbookTables(
        bytes: generated.bytes,
        fileName: generated.fileName,
        mimeType: generated.mimeType,
        maxRows: 10,
        maxColumns: 10,
        maxCellChars: 80,
      );
      expect(tables.supported, isTrue);
      expect(tables.sheets.map((sheet) => sheet.sheetName), [
        'Revenue 2026 Draft',
        'Revenue 2026 Draft (2)',
        'Sheet3',
      ]);
      expect(tables.sheets[0].rawHeaders, ['Region', 'Amount']);
      expect(tables.sheets[0].rows, [
        ['West', '10'],
      ]);
      expect(tables.sheets[1].rawHeaders, ['Owner', 'Status']);
      expect(tables.sheets[1].rows, [
        ['Mina', 'Open'],
      ]);
    },
  );

  test('rejects workbook input larger than the package byte cap', () async {
    final oversized = Uint8List(agentDocumentMaxOfficePackageBytes + 1);

    final tables = await service.readWorkbookTables(
      bytes: oversized,
      fileName: 'huge.xlsx',
      maxRows: 10,
      maxColumns: 10,
      maxCellChars: 80,
    );

    expect(tables.supported, isFalse);
    expect(tables.error, contains('too large'));
  });

  test(
    'rejects workbook packages that expand beyond the safe budget',
    () async {
      // High-compression package: >100 MB of spaces deflates to a tiny file,
      // so only the declared decompressed size can reject it before parsing.
      final bomb = Archive()
        ..addFile(
          ArchiveFile.bytes(
            'xl/worksheets/sheet1.xml',
            Uint8List(101 * 1024 * 1024)..fillRange(0, 101 * 1024 * 1024, 0x20),
          ),
        );
      final bytes = ZipEncoder().encode(bomb);
      expect(bytes.length, lessThan(agentDocumentMaxOfficePackageBytes));

      final tables = await service.readWorkbookTables(
        bytes: bytes,
        fileName: 'bomb.xlsx',
        maxRows: 10,
        maxColumns: 10,
        maxCellChars: 80,
      );

      expect(tables.supported, isFalse);
      expect(tables.error, contains('expands beyond the supported size'));
    },
  );

  test('rejects workbook packages with too many entries', () async {
    final archive = Archive();
    for (var i = 0; i < 4097; i++) {
      archive.addFile(ArchiveFile.bytes('part$i.xml', const [0x20]));
    }
    final bytes = ZipEncoder().encode(archive);

    final tables = await service.readWorkbookTables(
      bytes: bytes,
      fileName: 'entries.xlsx',
      maxRows: 10,
      maxColumns: 10,
      maxCellChars: 80,
    );

    expect(tables.supported, isFalse);
    expect(tables.error, contains('too many entries'));
  });

  test(
    'rejects workbook entries that understate their inflated size',
    () async {
      // The declared sizes are all the cheap gate can look at, and the package
      // author writes them: 8 MB of filler is declared as 1 KB.
      final bytes = _forgeDeclaredSizes(
        _paddedSheetXlsxBytes(paddingBytes: 8 * 1024 * 1024),
        const {'xl/worksheets/sheet1.xml': 1024},
      );
      expect(bytes.length, lessThan(agentDocumentMaxOfficePackageBytes));

      final tables = await service.readWorkbookTables(
        bytes: bytes,
        fileName: 'lying.xlsx',
        maxRows: 10,
        maxColumns: 10,
        maxCellChars: 80,
      );

      expect(tables.supported, isFalse);
      expect(tables.error, contains('expands beyond the supported size'));
    },
  );

  test(
    'stops inflating a lying entry before its payload materializes',
    () async {
      final inflatedChunks = <int>[];
      final probed = AgentDocumentService(
        onOfficeBytesInflated: inflatedChunks.add,
      );
      final bytes = _forgeDeclaredSizes(
        _paddedSheetXlsxBytes(paddingBytes: 8 * 1024 * 1024),
        const {'xl/worksheets/sheet1.xml': 1024},
      );

      final tables = await probed.readWorkbookTables(
        bytes: bytes,
        fileName: 'lying.xlsx',
        maxRows: 10,
        maxColumns: 10,
        maxCellChars: 80,
      );

      expect(tables.error, contains('expands beyond the supported size'));
      expect(
        inflatedChunks.fold<int>(0, (total, count) => total + count),
        lessThan(1024 * 1024),
      );
    },
  );

  test(
    'rejects workbook entries whose inflated total crosses the cap',
    () async {
      // Every entry declares its true size and stays well under the cap; only
      // the running total of what they actually inflate to crosses it.
      const bounded = AgentDocumentService(
        officeExpansionLimitBytes: 96 * 1024,
      );

      final tables = await bounded.readWorkbookTables(
        bytes: _paddedSheetXlsxBytes(paddingBytes: 40 * 1024, sheetCount: 3),
        fileName: 'aggregate.xlsx',
        maxRows: 10,
        maxColumns: 10,
        maxCellChars: 80,
      );

      expect(tables.supported, isFalse);
      expect(tables.error, contains('expands beyond the supported size'));

      // A single sheet of the same size is read normally: it is the package
      // total, not any one entry, that crosses the cap above.
      final single = await bounded.readWorkbookTables(
        bytes: _paddedSheetXlsxBytes(paddingBytes: 40 * 1024),
        fileName: 'aggregate.xlsx',
        maxRows: 10,
        maxColumns: 10,
        maxCellChars: 80,
      );

      expect(single.supported, isTrue);
    },
  );

  test('still reads a normally deflated workbook', () async {
    final tables = await service.readWorkbookTables(
      bytes: _multiSheetXlsxBytes(),
      fileName: 'normal.xlsx',
      maxRows: 10,
      maxColumns: 10,
      maxCellChars: 80,
    );

    expect(tables.supported, isTrue);
    expect(tables.sheets, hasLength(2));
    expect(tables.sheets.first.rawHeaders.first, 'Region');
    expect(tables.sheets.last.rawHeaders, ['Owner', 'Status']);
  });

  test('rejects a symbolic-link package without decoding it', () async {
    var decoded = 0;
    var inflated = 0;
    final probed = AgentDocumentService(
      onOfficeArchiveDecoded: () => decoded++,
      onOfficeBytesInflated: (count) => inflated += count,
    );
    final tables = await probed.readWorkbookTables(
      bytes: _symbolicLinkXlsxBytes(paddingBytes: 8 * 1024 * 1024),
      fileName: 'link.xlsx',
      maxRows: 10,
      maxColumns: 10,
      maxCellChars: 80,
    );

    expect(tables.supported, isFalse);
    expect(tables.error, startsWith('Malformed XLSX document:'));
    expect(decoded, 0);
    expect(inflated, 0);
  });

  test('a normal workbook still decodes and reads', () async {
    var decoded = 0;
    final probed = AgentDocumentService(
      onOfficeArchiveDecoded: () => decoded++,
    );
    final tables = await probed.readWorkbookTables(
      bytes: _multiSheetXlsxBytes(),
      fileName: 'normal.xlsx',
      maxRows: 10,
      maxColumns: 10,
      maxCellChars: 80,
    );

    expect(tables.supported, isTrue);
    expect(tables.sheets, hasLength(2));
    expect(tables.sheets.first.rawHeaders.first, 'Region');
    expect(tables.sheets.last.rawHeaders, ['Owner', 'Status']);
    expect(decoded, 1);
  });

  test('rejects an entry count over the cap before decoding', () async {
    final archive = Archive();
    for (var i = 0; i < 4097; i++) {
      archive.addFile(ArchiveFile.bytes('part$i.xml', const [0x20]));
    }
    await _expectRejectedBeforeDecode(
      ZipEncoder().encode(archive),
      'Document package contains too many entries to process safely.',
    );
  });

  test(
    'rejects a package whose declared sizes exceed the expansion cap before decoding',
    () async {
      await _expectRejectedBeforeDecode(
        _paddedSheetXlsxBytes(paddingBytes: 40 * 1024),
        'Document package expands beyond the supported size',
        maxExpandedBytes: 32 * 1024,
      );
      await _expectRejectedBeforeDecode(
        _paddedSheetXlsxBytes(paddingBytes: 40 * 1024, sheetCount: 3),
        'Document package expands beyond the supported size',
        maxExpandedBytes: 96 * 1024,
      );
    },
  );

  test('rejects an unsupported compression method before decoding', () async {
    await _expectRejectedBeforeDecode(
      _patchCentralDirectory(_multiSheetXlsxBytes(), (
        view,
        entryOffset,
        localOffset,
        name,
      ) {
        view.setUint16(entryOffset + 10, 12, Endian.little);
      }),
      'Malformed XLSX document: invalid ZIP package.',
    );
  });

  test('rejects encrypted entries before decoding', () async {
    await _expectRejectedBeforeDecode(
      _patchCentralDirectory(_multiSheetXlsxBytes(), (
        view,
        entryOffset,
        localOffset,
        name,
      ) {
        view.setUint16(entryOffset + 8, 1, Endian.little);
      }),
      'Malformed XLSX document: invalid ZIP package.',
    );
  });

  test('rejects malformed directory metadata before decoding', () async {
    await _expectRejectedBeforeDecode(const [
      1,
      2,
      3,
    ], 'Malformed XLSX document: invalid ZIP package.');
    final bytes = Uint8List.fromList(_multiSheetXlsxBytes());
    // The fixture has no ZIP comment, so its directory footer is the last 22 bytes.
    ByteData.sublistView(bytes).setUint16(bytes.length - 18, 1, Endian.little);
    await _expectRejectedBeforeDecode(
      bytes,
      'Malformed XLSX document: invalid ZIP package.',
    );
  });

  test('rejects symlinks disguised as folders before decoding', () async {
    for (final name in ['xl/link/', 'xl/link\\']) {
      final bytes = _forgeSymbolicLink(
        _zipBytes({
          ..._paddedSheetParts(paddingBytes: 0),
          name: 'xl/worksheets/sheet1.xml',
        }),
        name,
      );
      await _expectRejectedBeforeDecode(
        bytes,
        'Malformed XLSX document: invalid ZIP package.',
      );
    }
  });

  test('reads packages with directories and stored parts', () async {
    final archive = ZipDecoder().decodeBytes(_multiSheetXlsxBytes())
      ..addFile(ArchiveFile.directory('xl/'))
      ..addFile(ArchiveFile.directory('xl/worksheets/'))
      ..addFile(ArchiveFile.string('stored.xml', '<part/>'));
    var decoded = 0;
    final probed = AgentDocumentService(
      onOfficeArchiveDecoded: () => decoded++,
    );
    final tables = await probed.readWorkbookTables(
      bytes: ZipEncoder().encode(archive, level: 0),
      fileName: 'stored.xlsx',
      maxRows: 10,
      maxColumns: 10,
      maxCellChars: 80,
    );

    expect(tables.supported, isTrue);
    expect(tables.sheets, hasLength(2));
    expect(tables.sheets.first.rawHeaders.first, 'Region');
    expect(tables.sheets.last.rawHeaders, ['Owner', 'Status']);
    expect(decoded, 1);
  });

  test('rejects workbook packages containing a symbolic link', () async {
    final tables = await service.readWorkbookTables(
      bytes: _symbolicLinkXlsxBytes(),
      fileName: 'link.xlsx',
      maxRows: 10,
      maxColumns: 10,
      maxCellChars: 80,
    );

    expect(tables.supported, isFalse);
    expect(tables.error, startsWith('Malformed XLSX document:'));
  });

  test('bounds generated XLSX column widths', () async {
    final generated = await service.buildXlsx(
      fileName: 'widths',
      rows: const [
        ['Short', 'Very long header title'],
        ['A', 'A much longer generated value'],
      ],
    );

    final sheet = _zipXml(generated.bytes, 'xl/worksheets/sheet1.xml');
    final widths = _descendants(
      sheet,
      'col',
    ).map((col) => double.parse(_attr(col, 'width')!)).toList(growable: false);
    expect(widths, hasLength(2));
    expect(widths[0], 8);
    expect(widths[1], greaterThan(20));
    expect(widths[1], lessThanOrEqualTo(40));
  });

  test('builds structurally valid multi-slide PPTX package', () async {
    final generated = await _syntheticPptx(service);

    expect(generated.fileName, 'synthetic.pptx');
    expect(generated.mimeType, agentDocumentPptxMimeType);
    expect(generated.format, AgentDocumentFormat.pptx);
    _expectPptxPackage(generated.bytes, slideCount: 2);

    final presentation = _zipXml(generated.bytes, 'ppt/presentation.xml');
    final slideIds = _descendants(presentation, 'sldId').toList();
    expect(slideIds.map((slideId) => _attr(slideId, 'r:id')), ['rId1', 'rId2']);
    expect(
      _zipText(generated.bytes, 'ppt/slides/slide2.xml'),
      contains('Risks'),
    );
  });

  test('builds outlines and rewrites DOCX paragraphs', () async {
    final generated = await _syntheticDocx(service);

    final outline = await service.outline(
      bytes: generated.bytes,
      fileName: generated.fileName,
      mimeType: generated.mimeType,
    );
    expect(outline.supported, isTrue);
    expect(outline.sections.map((section) => section.id), contains('docx:p:1'));

    final rewritten = await service.rewrite(
      bytes: generated.bytes,
      fileName: generated.fileName,
      mimeType: generated.mimeType,
      selector: 'docx:p:1',
      replacementText: 'New body',
    );
    final rewrittenText = await service.compare(
      oldBytes: generated.bytes,
      newBytes: rewritten.bytes,
      fileName: generated.fileName,
      mimeType: generated.mimeType,
    );

    expect(rewritten.replacementCount, 1);
    _expectDocxPackage(rewritten.bytes);
    expect(rewrittenText.changed, isTrue);
    expect(rewrittenText.insertedLineCount, 1);
    expect(rewrittenText.deletedLineCount, 1);
    expect(rewrittenText.changedLineCount, 2);
    expect(
      _zipText(rewritten.bytes, 'word/document.xml'),
      contains('New body'),
    );
    expect(
      _zipText(rewritten.bytes, 'word/document.xml'),
      isNot(contains('Old body')),
    );
  });

  test('rewrites DOCX paragraphs without dropping run properties', () async {
    final bytes = _zipBytes({
      'word/document.xml': '''
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">
  <w:body>
    <w:p>
      <w:pPr><w:pStyle w:val="BodyText"/></w:pPr>
      <w:r><w:rPr><w:b/></w:rPr><w:t>Old </w:t></w:r>
      <w:r><w:rPr><w:i/></w:rPr><w:t>body</w:t></w:r>
    </w:p>
  </w:body>
</w:document>
''',
    });

    final rewritten = await service.rewrite(
      bytes: bytes,
      fileName: 'styled.docx',
      selector: 'docx:p:0',
      replacementText: 'New combined body',
    );
    final paragraph = _descendants(
      _zipXml(rewritten.bytes, 'word/document.xml'),
      'p',
    ).single;

    expect(_paragraphText(paragraph), 'New combined body');
    expect(
      _attr(_directChild(_directChild(paragraph, 'pPr')!, 'pStyle')!, 'val'),
      'BodyText',
    );
    expect(_firstDescendant(paragraph, 'b'), isNotNull);
    expect(_firstDescendant(paragraph, 'i'), isNotNull);
  });

  test('rewrites DOCX sections with paragraph-specific templates', () async {
    final bytes = _zipBytes({
      'word/document.xml': '''
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">
  <w:body>
    <w:p>
      <w:pPr><w:pStyle w:val="Heading1"/></w:pPr>
      <w:r><w:t>Heading</w:t></w:r>
    </w:p>
    <w:p>
      <w:pPr><w:pStyle w:val="BodyA"/></w:pPr>
      <w:r><w:rPr><w:b/></w:rPr><w:t>Old A</w:t></w:r>
    </w:p>
    <w:p>
      <w:pPr><w:pStyle w:val="BodyB"/></w:pPr>
      <w:r><w:rPr><w:i/></w:rPr><w:t>Old B</w:t></w:r>
    </w:p>
    <w:p>
      <w:pPr><w:pStyle w:val="Heading1"/></w:pPr>
      <w:r><w:t>Next</w:t></w:r>
    </w:p>
  </w:body>
</w:document>
''',
    });

    final rewritten = await service.rewrite(
      bytes: bytes,
      fileName: 'section.docx',
      selector: 'docx:section:0',
      replacementText:
          'First replacement\nSecond replacement\nThird replacement',
    );
    final paragraphs = _descendants(
      _zipXml(rewritten.bytes, 'word/document.xml'),
      'p',
    ).toList(growable: false);

    expect(paragraphs, hasLength(5));
    expect(_paragraphText(paragraphs[1]), 'First replacement');
    expect(_docxStyle(paragraphs[1]), 'BodyA');
    expect(_firstDescendant(paragraphs[1], 'b'), isNotNull);
    expect(_paragraphText(paragraphs[2]), 'Second replacement');
    expect(_docxStyle(paragraphs[2]), 'BodyB');
    expect(_firstDescendant(paragraphs[2], 'i'), isNotNull);
    expect(_paragraphText(paragraphs[3]), 'Third replacement');
    expect(_docxStyle(paragraphs[3]), 'BodyB');
    expect(_firstDescendant(paragraphs[3], 'i'), isNotNull);
    expect(_paragraphText(paragraphs[4]), 'Next');
  });

  test('builds and outlines XLSX rows', () async {
    final generated = await _syntheticXlsx(service);

    final outline = await service.outline(
      bytes: generated.bytes,
      fileName: generated.fileName,
      mimeType: generated.mimeType,
    );

    expect(outline.supported, isTrue);
    expect(outline.sections.single.id, 'xlsx:sheet:0');
    expect(outline.sections.single.childCount, 4);
    expect(outline.sections.single.toJson(), {
      'id': 'xlsx:sheet:0',
      'kind': 'sheet',
      'label': 'Data',
      'text_preview': 'Region | Amount | West | 10',
      'index': 0,
      'child_count': 4,
      'sheet_name': 'Data',
      'dimension': 'A1:B2',
      'non_empty_cell_count': 4,
      'headers': ['Region', 'Amount'],
      'sample_rows': [
        ['West', '10'],
      ],
      'formula_count': 0,
      'formula_samples': [],
      'table_count': 0,
      'tables': [],
      'chart_count': 0,
      'truncated': false,
    });
    expect(
      _zipText(generated.bytes, 'xl/worksheets/sheet1.xml'),
      contains('West'),
    );
  });

  test('outlines multi-sheet XLSX metadata and shared string values', () async {
    final outline = await service.outline(
      bytes: _multiSheetXlsxBytes(),
      fileName: 'workbook.xlsx',
      mimeType: agentDocumentXlsxMimeType,
    );

    expect(outline.supported, isTrue);
    expect(outline.sections.map((section) => section.id), [
      'xlsx:sheet:0',
      'xlsx:sheet:1',
    ]);

    final first = outline.sections[0].toJson();
    expect(first['label'], 'Revenue');
    expect(first['sheet_name'], 'Revenue');
    expect(first['dimension'], 'A1:C3');
    expect(first['child_count'], 9);
    expect(first['non_empty_cell_count'], 9);
    expect(first['headers'], ['Region', 'Amount', 'Cached Total']);
    expect(first['sample_rows'], [
      ['West', '10', '15'],
      ['East', '12', '18'],
    ]);
    expect(first['formula_count'], 2);
    expect(first['formula_samples'], [
      {'cell': 'C2', 'formula_preview': 'B2+5'},
      {'cell': 'C3', 'formula_preview': 'B3+6'},
    ]);
    expect(first['table_count'], 0);
    expect(first['tables'], isEmpty);
    expect(first['chart_count'], 0);
    expect(first['truncated'], isFalse);

    final second = outline.sections[1].toJson();
    expect(second['label'], 'Owners');
    expect(second['dimension'], 'A1:B2');
    expect(second['headers'], ['Owner', 'Status']);
    expect(second['sample_rows'], [
      ['Mina', 'Open'],
    ]);
    expect(second['formula_count'], 0);
    expect(second['formula_samples'], isEmpty);
  });

  test(
    'reads XLSX workbook tables with cached cell values for profiling',
    () async {
      final tables = await service.readWorkbookTables(
        bytes: _multiSheetXlsxBytes(),
        fileName: 'workbook.xlsx',
        mimeType: agentDocumentXlsxMimeType,
        maxRows: 10,
        maxColumns: 10,
        maxCellChars: 80,
      );

      expect(tables.supported, isTrue);
      expect(tables.format, AgentDocumentFormat.xlsx);
      expect(tables.sheets.map((sheet) => sheet.sheetName), [
        'Revenue',
        'Owners',
      ]);
      expect(tables.truncated, isFalse);

      final revenue = tables.sheets.first;
      expect(revenue.rawHeaders, ['Region', 'Amount', 'Cached Total']);
      expect(revenue.rows, [
        ['West', '10', '15'],
        ['East', '12', '18'],
      ]);
      expect(revenue.nonEmptyCellCount, 9);
      expect(jsonEncode(revenue.rows), isNot(contains('B2+5')));
      expect(jsonEncode(revenue.rows), isNot(contains('B3+6')));
    },
  );

  test('outlines XLSX formula, table, and chart metadata', () async {
    final outline = await service.outline(
      bytes: _metadataRichXlsxBytes(),
      fileName: 'metadata-rich.xlsx',
      mimeType: agentDocumentXlsxMimeType,
    );

    expect(outline.supported, isTrue);
    final section = outline.sections.single.toJson();
    expect(section['sheet_name'], 'Revenue');
    expect(section['sample_rows'], [
      ['Plan', '10', '5', '15'],
    ]);
    expect(section['formula_count'], 1);
    expect(section['formula_samples'], [
      {'cell': 'D2', 'formula_preview': 'B2+C2'},
    ]);
    expect(section['table_count'], 1);
    expect(section['tables'], [
      {'sheet_name': 'Revenue', 'name': 'RevenueTable', 'range': 'A1:D2'},
    ]);
    expect(section['chart_count'], 1);
    expect(section['truncated'], isFalse);
  });

  test('ignores malformed XLSX optional metadata parts', () async {
    final outline = await service.outline(
      bytes: _malformedOptionalMetadataXlsxBytes(),
      fileName: 'optional-broken.xlsx',
      mimeType: agentDocumentXlsxMimeType,
    );

    expect(outline.supported, isTrue);
    final section = outline.sections.single.toJson();
    expect(section['formula_count'], 1);
    expect(section['formula_samples'], [
      {'cell': 'B2', 'formula_preview': 'A2+1'},
    ]);
    expect(section['table_count'], 0);
    expect(section['tables'], isEmpty);
    expect(section['chart_count'], 0);
  });

  test('outlines empty XLSX workbooks and sheets', () async {
    final emptyWorkbook = await service.outline(
      bytes: _emptyWorkbookXlsxBytes(),
      fileName: 'empty.xlsx',
      mimeType: agentDocumentXlsxMimeType,
    );
    expect(emptyWorkbook.supported, isTrue);
    expect(emptyWorkbook.sections, isEmpty);

    final emptySheet = await service.outline(
      bytes: _emptySheetXlsxBytes(),
      fileName: 'empty-sheet.xlsx',
      mimeType: agentDocumentXlsxMimeType,
    );
    expect(emptySheet.supported, isTrue);
    expect(emptySheet.sections.single.toJson(), {
      'id': 'xlsx:sheet:0',
      'kind': 'sheet',
      'label': 'Blank',
      'text_preview': '',
      'index': 0,
      'child_count': 0,
      'sheet_name': 'Blank',
      'dimension': 'A1',
      'non_empty_cell_count': 0,
      'headers': [],
      'sample_rows': [],
      'formula_count': 0,
      'formula_samples': [],
      'table_count': 0,
      'tables': [],
      'chart_count': 0,
      'truncated': false,
    });
  });

  test('reports sanitized malformed XLSX workbook errors', () async {
    final outline = await service.outline(
      bytes: _zipBytes({
        'xl/workbook.xml': '<workbook><sheets><sheet name="PrivateCellValue"',
        'xl/_rels/workbook.xml.rels': _emptyRelsXml,
      }),
      fileName: 'broken.xlsx',
      mimeType: agentDocumentXlsxMimeType,
    );

    expect(outline.supported, isFalse);
    expect(outline.sections, isEmpty);
    expect(outline.error, startsWith('Malformed XLSX document:'));
    expect(outline.error, isNot(contains('PrivateCellValue')));
  });

  test('bounds XLSX headers and sample rows', () async {
    final outline = await service.outline(
      bytes: _wideTallXlsxBytes(),
      fileName: 'wide.xlsx',
      mimeType: agentDocumentXlsxMimeType,
    );

    final section = outline.sections.single.toJson();
    expect(section['headers'], hasLength(12));
    expect(section['sample_rows'], hasLength(5));
    expect((section['sample_rows'] as List).first, hasLength(12));
    expect(section['truncated'], isTrue);
    expect(jsonEncode(section), isNot(contains('row-7')));
    expect(jsonEncode(section), isNot(contains('col-13')));
  });

  test('rewrites XLSX sheets while preserving package structure', () async {
    final generated = await _syntheticXlsx(service);

    final rewritten = await service.rewrite(
      bytes: generated.bytes,
      fileName: generated.fileName,
      mimeType: generated.mimeType,
      selector: 'xlsx:sheet:0',
      replacementText: 'Region,Amount\nEast,42',
    );
    final comparison = await service.compare(
      oldBytes: generated.bytes,
      newBytes: rewritten.bytes,
      fileName: generated.fileName,
      mimeType: generated.mimeType,
    );

    expect(rewritten.format, AgentDocumentFormat.xlsx);
    expect(rewritten.mimeType, agentDocumentXlsxMimeType);
    expect(rewritten.replacementCount, 2);
    _expectXlsxPackage(rewritten.bytes);
    expect(comparison.changed, isTrue);
    expect(comparison.insertedLineCount, 2);
    expect(comparison.deletedLineCount, 2);
    expect(comparison.changedLineCount, 4);
    expect(
      _zipText(rewritten.bytes, 'xl/worksheets/sheet1.xml'),
      allOf(contains('East'), contains('42'), isNot(contains('West'))),
    );
  });

  test('builds and rewrites PPTX shape text', () async {
    final generated = await _syntheticPptx(service);

    final outline = await service.outline(
      bytes: generated.bytes,
      fileName: generated.fileName,
      mimeType: generated.mimeType,
    );
    expect(
      outline.sections.map((section) => section.id),
      contains('pptx:shape:0:1'),
    );

    final rewritten = await service.rewrite(
      bytes: generated.bytes,
      fileName: generated.fileName,
      mimeType: generated.mimeType,
      selector: 'pptx:shape:0:1',
      replacementText: 'New slide body',
    );
    final comparison = await service.compare(
      oldBytes: generated.bytes,
      newBytes: rewritten.bytes,
      fileName: generated.fileName,
      mimeType: generated.mimeType,
    );

    expect(rewritten.replacementCount, 1);
    _expectPptxPackage(rewritten.bytes, slideCount: 2);
    expect(comparison.changed, isTrue);
    expect(comparison.insertedLineCount, 1);
    expect(comparison.deletedLineCount, 1);
    expect(comparison.changedLineCount, 2);
    expect(
      _zipText(rewritten.bytes, 'ppt/slides/slide1.xml'),
      contains('New slide body'),
    );
    expect(
      _zipText(rewritten.bytes, 'ppt/slides/slide1.xml'),
      isNot(contains('Old slide body')),
    );
  });

  test('rewrites PPTX shape text without dropping shape metadata', () async {
    final bytes = _minimalPptxBytes(
      slideXml:
          '''
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<p:sld xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main"
       xmlns:p="http://schemas.openxmlformats.org/presentationml/2006/main"
       xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">
  <p:cSld>
    <p:spTree>
      ${_pptxShape(id: 2, name: 'Keep Body', text: 'Old body', pPrAttributes: 'algn="ctr"', rPrAttributes: 'lang="en-US" b="1"', includeExtension: true)}
    </p:spTree>
  </p:cSld>
</p:sld>
''',
    );

    final rewritten = await service.rewrite(
      bytes: bytes,
      fileName: 'deck.pptx',
      selector: 'pptx:shape:0:0',
      replacementText: 'New body\nSecond line',
    );
    final slide = _zipXml(rewritten.bytes, 'ppt/slides/slide1.xml');
    final shape = _descendants(slide, 'sp').single;
    final txBody = _firstDescendant(shape, 'txBody')!;
    final paragraphs = _directChildren(txBody, 'p');

    expect(_attr(_firstDescendant(shape, 'cNvPr')!, 'name'), 'Keep Body');
    expect(_firstDescendant(shape, 'xfrm'), isNotNull);
    expect(_attr(_firstDescendant(txBody, 'bodyPr')!, 'wrap'), 'square');
    expect(_firstDescendant(txBody, 'defPPr'), isNotNull);
    expect(_firstDescendant(txBody, 'ext'), isNotNull);
    expect(paragraphs, hasLength(2));
    expect(_paragraphText(paragraphs[0]), 'New body');
    expect(_paragraphText(paragraphs[1]), 'Second line');
    for (final paragraph in paragraphs) {
      expect(_attr(_directChild(paragraph, 'pPr')!, 'algn'), 'ctr');
      expect(_attr(_firstDescendant(paragraph, 'rPr')!, 'b'), '1');
      expect(_attr(_directChild(paragraph, 'endParaRPr')!, 'lang'), 'en-US');
    }
  });

  test('rewrites PPTX slides while preserving shape metadata', () async {
    final bytes = _minimalPptxBytes(
      slideXml:
          '''
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<p:sld xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main"
       xmlns:p="http://schemas.openxmlformats.org/presentationml/2006/main"
       xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">
  <p:cSld>
    <p:spTree>
      ${_pptxShape(id: 2, name: 'Title Box', text: 'Old title', pPrAttributes: 'algn="ctr"', rPrAttributes: 'b="1"')}
      ${_pptxShape(id: 3, name: 'Body Box', text: 'Old body', pPrAttributes: 'lvl="0"', rPrAttributes: 'i="1"')}
    </p:spTree>
  </p:cSld>
</p:sld>
''',
    );

    final rewritten = await service.rewrite(
      bytes: bytes,
      fileName: 'deck.pptx',
      selector: 'pptx:slide:0',
      replacementText: 'New title\nNew body\nSecond body line',
    );
    final shapes = _descendants(
      _zipXml(rewritten.bytes, 'ppt/slides/slide1.xml'),
      'sp',
    ).toList(growable: false);

    expect(shapes, hasLength(2));
    expect(_attr(_firstDescendant(shapes[0], 'cNvPr')!, 'name'), 'Title Box');
    expect(
      _paragraphText(
        _directChildren(_firstDescendant(shapes[0], 'txBody')!, 'p').single,
      ),
      'New title',
    );
    expect(_attr(_firstDescendant(shapes[0], 'rPr')!, 'b'), '1');
    expect(_attr(_firstDescendant(shapes[1], 'cNvPr')!, 'name'), 'Body Box');
    final bodyParagraphs = _directChildren(
      _firstDescendant(shapes[1], 'txBody')!,
      'p',
    );
    expect(bodyParagraphs.map(_paragraphText), [
      'New body',
      'Second body line',
    ]);
    expect(_attr(_firstDescendant(shapes[1], 'rPr')!, 'i'), '1');
  });

  test('reports clear rewrite selector and malformed document errors', () async {
    final generated = await service.buildDocx(
      fileName: 'draft.docx',
      content: 'Body',
    );

    expect(
      () => service.rewrite(
        bytes: generated.bytes,
        fileName: generated.fileName,
        mimeType: generated.mimeType,
        selector: 'docx:shape:0',
        replacementText: 'New body',
      ),
      throwsA(
        isA<FormatException>().having(
          (error) => error.message,
          'message',
          contains('Use docx:p:<index> or docx:section:<index>.'),
        ),
      ),
    );
    expect(
      () => service.rewrite(
        bytes: _zipBytes({}),
        fileName: 'broken.docx',
        selector: 'docx:p:0',
        replacementText: 'New body',
      ),
      throwsA(
        isA<FormatException>().having(
          (error) => error.message,
          'message',
          contains(
            'Malformed DOCX document: missing required part word/document.xml.',
          ),
        ),
      ),
    );
  });

  test('reports sanitized malformed and unsupported document errors', () async {
    final malformedOutline = await service.outline(
      bytes: utf8.encode('not a zip package'),
      fileName: 'broken.docx',
      mimeType: agentDocumentDocxMimeType,
    );

    expect(malformedOutline.supported, isFalse);
    expect(malformedOutline.sections, isEmpty);
    expect(malformedOutline.error, startsWith('Malformed DOCX document:'));
    expect(malformedOutline.error, isNot(contains('not a zip package')));

    final unsupportedOutline = await service.outline(
      bytes: utf8.encode('plain text'),
      fileName: 'notes.txt',
    );
    expect(unsupportedOutline.format, AgentDocumentFormat.unsupported);
    expect(unsupportedOutline.supported, isFalse);
    expect(unsupportedOutline.error, 'Unsupported document format.');

    expect(
      () => service.rewrite(
        bytes: utf8.encode('plain text'),
        fileName: 'notes.txt',
        selector: 'text:0',
        replacementText: 'New text',
      ),
      throwsA(
        isA<FormatException>().having(
          (error) => error.message,
          'message',
          'Unsupported document format. Supported rewrite formats are DOCX, XLSX, and PPTX.',
        ),
      ),
    );
  });

  test('builds structurally identifiable PDF bytes', () async {
    final generated = await _syntheticPdf(service);
    final pdfText = latin1.decode(generated.bytes, allowInvalid: true);

    expect(generated.fileName, 'synthetic.pdf');
    expect(generated.mimeType, agentDocumentPdfMimeType);
    expect(generated.format, AgentDocumentFormat.pdf);
    expect(generated.bytes.length, greaterThan(100));
    expect(pdfText, startsWith('%PDF-'));
    expect(pdfText, anyOf(contains('trailer'), contains('/Type/XRef')));
    expect(pdfText, contains('startxref'));
    expect(pdfText.trimRight(), endsWith('%%EOF'));
  });

  test('reports PDF outline and rewrite fallbacks without editing', () async {
    final generated = await _syntheticPdf(service);

    final outline = await service.outline(
      bytes: generated.bytes,
      fileName: generated.fileName,
      mimeType: generated.mimeType,
    );

    expect(outline.format, AgentDocumentFormat.pdf);
    expect(outline.supported, isFalse);
    expect(outline.sections, isEmpty);
    expect(outline.error, agentDocumentPdfOutlineUnsupportedMessage);
    expect(
      agentDocumentPdfFallbackOptions.map((option) => option['code']),
      containsAll([
        'create_editable_text_artifact',
        'create_editable_docx_artifact',
        'create_annotation_pdf',
        'export_original_pdf',
      ]),
    );
    expect(
      agentDocumentPdfFallbackOptions
          .map((option) => option['edits_original_pdf'])
          .toSet(),
      {false},
    );
    expect(
      () => service.rewrite(
        bytes: generated.bytes,
        fileName: generated.fileName,
        mimeType: generated.mimeType,
        selector: 'pdf:page:1',
        replacementText: 'New text',
      ),
      throwsA(
        isA<FormatException>().having(
          (error) => error.message,
          'message',
          agentDocumentPdfRewriteUnsupportedMessage,
        ),
      ),
    );
  });
}

const _relationshipsContentType =
    'application/vnd.openxmlformats-package.relationships+xml';
const _xmlContentType = 'application/xml';
const _officeDocumentRelationship =
    'http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument';
const _worksheetRelationship =
    'http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet';
const _stylesRelationship =
    'http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles';
const _slideRelationship =
    'http://schemas.openxmlformats.org/officeDocument/2006/relationships/slide';
const _docxDocumentContentType =
    'application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml';
const _xlsxWorkbookContentType =
    'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml';
const _xlsxWorksheetContentType =
    'application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml';
const _xlsxStylesContentType =
    'application/vnd.openxmlformats-officedocument.spreadsheetml.styles+xml';
const _pptxPresentationContentType =
    'application/vnd.openxmlformats-officedocument.presentationml.presentation.main+xml';
const _pptxSlideContentType =
    'application/vnd.openxmlformats-officedocument.presentationml.slide+xml';
const _emptyRelsXml =
    '<?xml version="1.0" encoding="UTF-8" standalone="yes"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"/>';

Future<AgentGeneratedDocument> _syntheticDocx(AgentDocumentService service) {
  return service.buildDocx(fileName: 'synthetic', content: 'Title\nOld body');
}

Future<AgentGeneratedDocument> _syntheticXlsx(AgentDocumentService service) {
  return service.buildXlsx(
    fileName: 'synthetic',
    sheetName: 'Data',
    rows: const [
      ['Region', 'Amount'],
      ['West', '10'],
    ],
  );
}

Future<AgentGeneratedDocument> _syntheticPptx(AgentDocumentService service) {
  return service.buildPptx(
    fileName: 'synthetic',
    slides: const [
      AgentDocumentSlideSpec(title: 'Plan', body: 'Old slide body'),
      AgentDocumentSlideSpec(title: 'Risks', body: 'Mitigation owner'),
    ],
  );
}

Future<AgentGeneratedDocument> _syntheticPdf(AgentDocumentService service) {
  return service.buildPdf(
    fileName: 'synthetic',
    content: 'PDF title\nSynthetic PDF content',
  );
}

void _expectDocxPackage(List<int> bytes) {
  _expectZipEntries(bytes, const [
    '[Content_Types].xml',
    '_rels/.rels',
    'word/_rels/document.xml.rels',
    'word/document.xml',
  ]);
  _expectParsableXmlEntries(bytes, const [
    '[Content_Types].xml',
    '_rels/.rels',
    'word/_rels/document.xml.rels',
    'word/document.xml',
  ]);
  _expectDefaultContentType(bytes, 'rels', _relationshipsContentType);
  _expectDefaultContentType(bytes, 'xml', _xmlContentType);
  _expectContentTypeOverride(
    bytes,
    '/word/document.xml',
    _docxDocumentContentType,
  );
  _expectRelationshipTarget(
    bytes,
    '_rels/.rels',
    'rId1',
    'word/document.xml',
    type: _officeDocumentRelationship,
  );
  _expectRelationshipTargetsExist(bytes, '_rels/.rels', basePath: '');
}

void _expectXlsxPackage(List<int> bytes, {int sheetCount = 1}) {
  _expectZipEntries(bytes, [
    '[Content_Types].xml',
    '_rels/.rels',
    'xl/workbook.xml',
    'xl/_rels/workbook.xml.rels',
    'xl/styles.xml',
    for (var i = 1; i <= sheetCount; i++) 'xl/worksheets/sheet$i.xml',
  ]);
  _expectParsableXmlEntries(bytes, [
    '[Content_Types].xml',
    '_rels/.rels',
    'xl/workbook.xml',
    'xl/_rels/workbook.xml.rels',
    'xl/styles.xml',
    for (var i = 1; i <= sheetCount; i++) 'xl/worksheets/sheet$i.xml',
  ]);
  _expectDefaultContentType(bytes, 'rels', _relationshipsContentType);
  _expectDefaultContentType(bytes, 'xml', _xmlContentType);
  _expectContentTypeOverride(
    bytes,
    '/xl/workbook.xml',
    _xlsxWorkbookContentType,
  );
  _expectContentTypeOverride(bytes, '/xl/styles.xml', _xlsxStylesContentType);
  for (var i = 1; i <= sheetCount; i++) {
    _expectContentTypeOverride(
      bytes,
      '/xl/worksheets/sheet$i.xml',
      _xlsxWorksheetContentType,
    );
  }
  _expectRelationshipTarget(
    bytes,
    '_rels/.rels',
    'rId1',
    'xl/workbook.xml',
    type: _officeDocumentRelationship,
  );
  _expectRelationshipTarget(
    bytes,
    'xl/_rels/workbook.xml.rels',
    'rId1',
    'worksheets/sheet1.xml',
    type: _worksheetRelationship,
  );
  for (var i = 2; i <= sheetCount; i++) {
    _expectRelationshipTarget(
      bytes,
      'xl/_rels/workbook.xml.rels',
      'rId$i',
      'worksheets/sheet$i.xml',
      type: _worksheetRelationship,
    );
  }
  _expectRelationshipTarget(
    bytes,
    'xl/_rels/workbook.xml.rels',
    'rId${sheetCount + 1}',
    'styles.xml',
    type: _stylesRelationship,
  );
  _expectRelationshipTargetsExist(bytes, '_rels/.rels', basePath: '');
  _expectRelationshipTargetsExist(
    bytes,
    'xl/_rels/workbook.xml.rels',
    basePath: 'xl',
  );
}

void _expectPptxPackage(List<int> bytes, {required int slideCount}) {
  _expectZipEntries(bytes, [
    '[Content_Types].xml',
    '_rels/.rels',
    'ppt/presentation.xml',
    'ppt/_rels/presentation.xml.rels',
    for (var i = 1; i <= slideCount; i++) 'ppt/slides/slide$i.xml',
    for (var i = 1; i <= slideCount; i++) 'ppt/slides/_rels/slide$i.xml.rels',
  ]);
  _expectParsableXmlEntries(bytes, [
    '[Content_Types].xml',
    '_rels/.rels',
    'ppt/presentation.xml',
    'ppt/_rels/presentation.xml.rels',
    for (var i = 1; i <= slideCount; i++) 'ppt/slides/slide$i.xml',
    for (var i = 1; i <= slideCount; i++) 'ppt/slides/_rels/slide$i.xml.rels',
  ]);
  _expectDefaultContentType(bytes, 'rels', _relationshipsContentType);
  _expectDefaultContentType(bytes, 'xml', _xmlContentType);
  _expectContentTypeOverride(
    bytes,
    '/ppt/presentation.xml',
    _pptxPresentationContentType,
  );
  for (var i = 1; i <= slideCount; i++) {
    _expectContentTypeOverride(
      bytes,
      '/ppt/slides/slide$i.xml',
      _pptxSlideContentType,
    );
  }
  _expectRelationshipTarget(
    bytes,
    '_rels/.rels',
    'rId1',
    'ppt/presentation.xml',
    type: _officeDocumentRelationship,
  );
  for (var i = 1; i <= slideCount; i++) {
    _expectRelationshipTarget(
      bytes,
      'ppt/_rels/presentation.xml.rels',
      'rId$i',
      'slides/slide$i.xml',
      type: _slideRelationship,
    );
  }
  _expectRelationshipTargetsExist(bytes, '_rels/.rels', basePath: '');
  _expectRelationshipTargetsExist(
    bytes,
    'ppt/_rels/presentation.xml.rels',
    basePath: 'ppt',
  );
}

Archive _zipArchive(List<int> bytes) {
  return ZipDecoder().decodeBytes(bytes, verify: false);
}

void _expectZipEntries(List<int> bytes, Iterable<String> expectedNames) {
  final archive = _zipArchive(bytes);
  final names = archive.files
      .where((file) => file.isFile)
      .map((file) => file.name)
      .toList(growable: false);

  expect(names.toSet(), hasLength(names.length));
  expect(names, containsAll(expectedNames));
}

void _expectParsableXmlEntries(List<int> bytes, Iterable<String> entryNames) {
  for (final name in entryNames) {
    expect(() => _zipXml(bytes, name), returnsNormally, reason: name);
  }
}

void _expectDefaultContentType(
  List<int> bytes,
  String extension,
  String contentType,
) {
  final types = _zipXml(bytes, '[Content_Types].xml');
  final matches = _descendants(types, 'Default')
      .where((element) => _attr(element, 'Extension') == extension)
      .toList(growable: false);

  expect(matches, hasLength(1));
  expect(_attr(matches.single, 'ContentType'), contentType);
}

void _expectContentTypeOverride(
  List<int> bytes,
  String partName,
  String contentType,
) {
  final types = _zipXml(bytes, '[Content_Types].xml');
  final matches = _descendants(types, 'Override')
      .where((element) => _attr(element, 'PartName') == partName)
      .toList(growable: false);

  expect(matches, hasLength(1));
  expect(_attr(matches.single, 'ContentType'), contentType);
}

void _expectRelationshipTarget(
  List<int> bytes,
  String relsName,
  String id,
  String target, {
  String? type,
}) {
  final rels = _zipXml(bytes, relsName);
  final matches = _descendants(
    rels,
    'Relationship',
  ).where((element) => _attr(element, 'Id') == id).toList(growable: false);

  expect(matches, hasLength(1));
  expect(_attr(matches.single, 'Target'), target);
  if (type != null) {
    expect(_attr(matches.single, 'Type'), type);
  }
}

void _expectRelationshipTargetsExist(
  List<int> bytes,
  String relsName, {
  required String basePath,
}) {
  final archive = _zipArchive(bytes);
  final rels = _zipXml(bytes, relsName);
  for (final relationship in _descendants(rels, 'Relationship')) {
    if (_attr(relationship, 'TargetMode') == 'External') continue;
    final target = _attr(relationship, 'Target');
    expect(target, isNotNull, reason: '$relsName relationship target');
    final resolved = _resolveRelationshipTarget(basePath, target!);
    expect(
      archive.findFile(resolved),
      isNotNull,
      reason: '$relsName target $target should resolve to $resolved',
    );
  }
}

String _resolveRelationshipTarget(String basePath, String target) {
  if (target.startsWith('/')) {
    return _normalizePackagePath(target.substring(1));
  }
  final combined = basePath.isEmpty ? target : '$basePath/$target';
  return _normalizePackagePath(combined);
}

String _normalizePackagePath(String value) {
  final segments = <String>[];
  for (final segment in value.split('/')) {
    if (segment.isEmpty || segment == '.') continue;
    if (segment == '..') {
      if (segments.isNotEmpty) segments.removeLast();
      continue;
    }
    segments.add(segment);
  }
  return segments.join('/');
}

String _zipText(List<int> bytes, String name) {
  final archive = _zipArchive(bytes);
  final file = archive.findFile(name);
  expect(file, isNotNull);
  final content = file!.readBytes();
  expect(content, isNotNull);
  return utf8.decode(content!, allowMalformed: true);
}

List<int> _zipBytes(Map<String, String> files) {
  final archive = Archive();
  for (final entry in files.entries) {
    archive.addFile(ArchiveFile.string(entry.key, entry.value));
  }
  return ZipEncoder().encode(archive);
}

XmlDocument _zipXml(List<int> bytes, String name) {
  return XmlDocument.parse(_zipText(bytes, name));
}

Map<String, String> _paddedSheetParts({
  required int paddingBytes,
  int sheetCount = 1,
}) {
  final padding = ' ' * paddingBytes;
  return {
    'xl/workbook.xml':
        '''
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"
          xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">
  <sheets>
${[for (var i = 1; i <= sheetCount; i++) '    <sheet name="Sheet$i" sheetId="$i" r:id="rId$i"/>'].join('\n')}
  </sheets>
</workbook>
''',
    'xl/_rels/workbook.xml.rels':
        '''
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
${[for (var i = 1; i <= sheetCount; i++) '  <Relationship Id="rId$i" '
              'Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" '
              'Target="worksheets/sheet$i.xml"/>'].join('\n')}
</Relationships>
''',
    for (var i = 1; i <= sheetCount; i++)
      'xl/worksheets/sheet$i.xml':
          '''
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
  <!--$padding-->
  <dimension ref="A1:A1"/>
  <sheetData>
    <row r="1"><c r="A1" t="inlineStr"><is><t>Region</t></is></c></row>
  </sheetData>
</worksheet>
''',
  };
}

/// A workbook whose sheets carry highly compressible filler, so a package can
/// declare far less than it inflates to while staying well inside the package
/// byte cap.
List<int> _paddedSheetXlsxBytes({
  required int paddingBytes,
  int sheetCount = 1,
  bool stored = false,
}) {
  final parts = _paddedSheetParts(
    paddingBytes: paddingBytes,
    sheetCount: sheetCount,
  );
  if (!stored) return _zipBytes(parts);
  final archive = Archive();
  for (final entry in parts.entries) {
    archive.addFile(ArchiveFile.string(entry.key, entry.value));
  }
  return ZipEncoder().encode(archive, level: 0);
}

Future<void> _expectRejectedBeforeDecode(
  List<int> bytes,
  String message, {
  int maxExpandedBytes = 100 * 1024 * 1024,
}) async {
  var decoded = 0;
  var inflated = 0;
  final probed = AgentDocumentService(
    officeExpansionLimitBytes: maxExpandedBytes,
    onOfficeArchiveDecoded: () => decoded++,
    onOfficeBytesInflated: (count) => inflated += count,
  );
  final tables = await probed.readWorkbookTables(
    bytes: bytes,
    fileName: 'hostile.xlsx',
    maxRows: 10,
    maxColumns: 10,
    maxCellChars: 80,
  );

  expect(tables.supported, isFalse);
  expect(tables.error, startsWith(message));
  expect(decoded, 0);
  expect(inflated, 0);
}

List<int> _symbolicLinkXlsxBytes({int paddingBytes = 0}) {
  final parts = _paddedSheetParts(paddingBytes: 0)
    ..['xl/link.xml'] =
        'xl/worksheets/sheet1.xml${List.filled(paddingBytes, ' ').join()}';
  return _forgeSymbolicLink(_zipBytes(parts), 'xl/link.xml');
}

/// Rewrites the uncompressed size a ZIP declares for the named entries, in
/// both the central directory and the local header, while leaving the
/// compressed data untouched. That is the lie a hostile package tells: the
/// size a reader can check cheaply is not the size the entry inflates to.
List<int> _forgeDeclaredSizes(List<int> zipBytes, Map<String, int> sizes) {
  return _patchCentralDirectory(zipBytes, (
    view,
    entryOffset,
    localOffset,
    name,
  ) {
    final forged = sizes[name];
    if (forged == null) return;
    view.setUint32(entryOffset + 24, forged, Endian.little);
    view.setUint32(localOffset + 22, forged, Endian.little);
  });
}

/// Marks an entry as a unix symbolic link by rewriting the creator version and
/// external attributes its central directory record carries.
List<int> _forgeSymbolicLink(List<int> zipBytes, String name) {
  return _patchCentralDirectory(zipBytes, (view, entryOffset, _, entryName) {
    if (entryName != name) return;
    view.setUint16(entryOffset + 4, (3 << 8) | 20, Endian.little);
    view.setUint32(entryOffset + 38, 0xa1ff << 16, Endian.little);
  });
}

List<int> _patchCentralDirectory(
  List<int> zipBytes,
  void Function(ByteData view, int entryOffset, int localOffset, String name)
  patch,
) {
  final bytes = Uint8List.fromList(zipBytes);
  final view = ByteData.sublistView(bytes);
  var eocdOffset = bytes.length - 22;
  while (eocdOffset >= 0 &&
      view.getUint32(eocdOffset, Endian.little) != 0x06054b50) {
    eocdOffset--;
  }
  expect(eocdOffset, greaterThanOrEqualTo(0), reason: 'missing ZIP directory');

  final entryCount = view.getUint16(eocdOffset + 10, Endian.little);
  var entryOffset = view.getUint32(eocdOffset + 16, Endian.little);
  for (var i = 0; i < entryCount; i++) {
    expect(view.getUint32(entryOffset, Endian.little), 0x02014b50);
    final nameLength = view.getUint16(entryOffset + 28, Endian.little);
    final extraLength = view.getUint16(entryOffset + 30, Endian.little);
    final commentLength = view.getUint16(entryOffset + 32, Endian.little);
    final localOffset = view.getUint32(entryOffset + 42, Endian.little);
    final name = utf8.decode(
      bytes.sublist(entryOffset + 46, entryOffset + 46 + nameLength),
    );
    patch(view, entryOffset, localOffset, name);
    entryOffset += 46 + nameLength + extraLength + commentLength;
  }
  return bytes;
}

List<int> _multiSheetXlsxBytes() {
  return _zipBytes({
    'xl/workbook.xml': '''
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"
          xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">
  <sheets>
    <sheet name="Revenue" sheetId="1" r:id="rId1"/>
    <sheet name="Owners" sheetId="2" r:id="rId2"/>
  </sheets>
</workbook>
''',
    'xl/_rels/workbook.xml.rels': '''
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
  <Relationship Id="rId1"
                Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet"
                Target="worksheets/sheet1.xml"/>
  <Relationship Id="rId2"
                Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet"
                Target="/xl/worksheets/sheet2.xml"/>
</Relationships>
''',
    'xl/sharedStrings.xml': '''
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<sst xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
  <si><t>Region</t></si>
  <si><t>West</t></si>
  <si><t>East</t></si>
  <si><r><t>Cached </t></r><r><t>Total</t></r></si>
</sst>
''',
    'xl/worksheets/sheet1.xml': '''
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
  <dimension ref="A1:C3"/>
  <sheetData>
    <row r="1">
      <c r="A1" t="s"><v>0</v></c>
      <c r="B1" t="inlineStr"><is><t>Amount</t></is></c>
      <c r="C1" t="s"><v>3</v></c>
    </row>
    <row r="2">
      <c r="A2" t="s"><v>1</v></c>
      <c r="B2"><v>10</v></c>
      <c r="C2"><f>B2+5</f><v>15</v></c>
    </row>
    <row r="3">
      <c r="A3" t="s"><v>2</v></c>
      <c r="B3"><v>12</v></c>
      <c r="C3"><f>B3+6</f><v>18</v></c>
    </row>
  </sheetData>
</worksheet>
''',
    'xl/worksheets/sheet2.xml': '''
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
  <dimension ref="A1:B2"/>
  <sheetData>
    <row r="1">
      <c r="A1" t="inlineStr"><is><t>Owner</t></is></c>
      <c r="B1" t="inlineStr"><is><t>Status</t></is></c>
    </row>
    <row r="2">
      <c r="A2" t="inlineStr"><is><t>Mina</t></is></c>
      <c r="B2" t="str"><v>Open</v></c>
    </row>
  </sheetData>
</worksheet>
''',
  });
}

List<int> _metadataRichXlsxBytes() {
  return _zipBytes({
    'xl/workbook.xml': '''
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"
          xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">
  <sheets>
    <sheet name="Revenue" sheetId="1" r:id="rId1"/>
  </sheets>
</workbook>
''',
    'xl/_rels/workbook.xml.rels': '''
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
  <Relationship Id="rId1"
                Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet"
                Target="worksheets/sheet1.xml"/>
</Relationships>
''',
    'xl/worksheets/sheet1.xml': '''
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"
           xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">
  <dimension ref="A1:D2"/>
  <sheetData>
    <row r="1">
      <c r="A1" t="inlineStr"><is><t>Scenario</t></is></c>
      <c r="B1" t="inlineStr"><is><t>Base</t></is></c>
      <c r="C1" t="inlineStr"><is><t>Bonus</t></is></c>
      <c r="D1" t="inlineStr"><is><t>Total</t></is></c>
    </row>
    <row r="2">
      <c r="A2" t="inlineStr"><is><t>Plan</t></is></c>
      <c r="B2"><v>10</v></c>
      <c r="C2"><v>5</v></c>
      <c r="D2"><f>B2+C2</f><v>15</v></c>
    </row>
  </sheetData>
  <drawing r:id="rIdDrawing1"/>
  <tableParts count="1">
    <tablePart r:id="rIdTable1"/>
  </tableParts>
</worksheet>
''',
    'xl/worksheets/_rels/sheet1.xml.rels': '''
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
  <Relationship Id="rIdTable1"
                Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/table"
                Target="../tables/table1.xml"/>
  <Relationship Id="rIdDrawing1"
                Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/drawing"
                Target="../drawings/drawing1.xml"/>
</Relationships>
''',
    'xl/tables/table1.xml': '''
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<table xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"
       id="1"
       name="Table1"
       displayName="RevenueTable"
       ref="A1:D2"/>
''',
    'xl/drawings/drawing1.xml': '''
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<xdr:wsDr xmlns:xdr="http://schemas.openxmlformats.org/drawingml/2006/spreadsheetDrawing"
          xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main"/>
''',
    'xl/drawings/_rels/drawing1.xml.rels': '''
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
  <Relationship Id="rIdChart1"
                Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/chart"
                Target="../charts/chart1.xml"/>
</Relationships>
''',
    'xl/charts/chart1.xml': '<not-valid-chart-xml',
  });
}

List<int> _malformedOptionalMetadataXlsxBytes() {
  return _zipBytes({
    'xl/workbook.xml': '''
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"
          xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">
  <sheets>
    <sheet name="Optional" sheetId="1" r:id="rId1"/>
  </sheets>
</workbook>
''',
    'xl/_rels/workbook.xml.rels': '''
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
  <Relationship Id="rId1"
                Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet"
                Target="worksheets/sheet1.xml"/>
</Relationships>
''',
    'xl/worksheets/sheet1.xml': '''
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"
           xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">
  <dimension ref="A1:B2"/>
  <sheetData>
    <row r="1">
      <c r="A1" t="inlineStr"><is><t>Value</t></is></c>
      <c r="B1" t="inlineStr"><is><t>Next</t></is></c>
    </row>
    <row r="2">
      <c r="A2"><v>1</v></c>
      <c r="B2"><f>A2+1</f><v>2</v></c>
    </row>
  </sheetData>
  <drawing r:id="rIdDrawing1"/>
  <tableParts count="1">
    <tablePart r:id="rIdTable1"/>
  </tableParts>
</worksheet>
''',
    'xl/worksheets/_rels/sheet1.xml.rels': '''
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
  <Relationship Id="rIdTable1"
                Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/table"
                Target="../tables/table1.xml"/>
  <Relationship Id="rIdDrawing1"
                Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/drawing"
                Target="../drawings/drawing1.xml"/>
</Relationships>
''',
    'xl/tables/table1.xml': '<table name="PrivateBrokenTable"',
    'xl/drawings/drawing1.xml': '<drawing/>',
    'xl/drawings/_rels/drawing1.xml.rels': '<Relationships',
  });
}

List<int> _emptyWorkbookXlsxBytes() {
  return _zipBytes({
    'xl/workbook.xml': '''
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"
          xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">
  <sheets/>
</workbook>
''',
    'xl/_rels/workbook.xml.rels': _emptyRelsXml,
  });
}

List<int> _emptySheetXlsxBytes() {
  return _zipBytes({
    'xl/workbook.xml': '''
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"
          xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">
  <sheets>
    <sheet name="Blank" sheetId="1" r:id="rId1"/>
  </sheets>
</workbook>
''',
    'xl/_rels/workbook.xml.rels': '''
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
  <Relationship Id="rId1"
                Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet"
                Target="worksheets/sheet1.xml"/>
</Relationships>
''',
    'xl/worksheets/sheet1.xml': '''
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
  <dimension ref="A1"/>
  <sheetData/>
</worksheet>
''',
  });
}

List<int> _wideTallXlsxBytes() {
  final headerCells = [
    for (var column = 1; column <= 13; column++)
      '<c r="${_columnName(column)}1" t="inlineStr"><is><t>col-$column</t></is></c>',
  ].join();
  final rows = [
    for (var row = 2; row <= 8; row++)
      '<row r="$row">$headerCells'
          .replaceAll('1"', '$row"')
          .replaceAll(RegExp(r'col-[0-9]+'), 'row-$row'),
  ].join('</row>');
  return _zipBytes({
    'xl/workbook.xml': '''
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"
          xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">
  <sheets>
    <sheet name="Wide" sheetId="1" r:id="rId1"/>
  </sheets>
</workbook>
''',
    'xl/_rels/workbook.xml.rels': '''
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
  <Relationship Id="rId1"
                Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet"
                Target="worksheets/sheet1.xml"/>
</Relationships>
''',
    'xl/worksheets/sheet1.xml':
        '''
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
  <dimension ref="A1:M8"/>
  <sheetData>
    <row r="1">$headerCells</row>
    $rows</row>
  </sheetData>
</worksheet>
''',
  });
}

String _columnName(int oneBasedColumn) {
  var index = oneBasedColumn;
  final chars = <int>[];
  while (index > 0) {
    index -= 1;
    chars.insert(0, 65 + (index % 26));
    index ~/= 26;
  }
  return String.fromCharCodes(chars);
}

List<int> _minimalPptxBytes({required String slideXml}) {
  return _zipBytes({
    'ppt/presentation.xml': '''
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<p:presentation xmlns:p="http://schemas.openxmlformats.org/presentationml/2006/main"
                xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">
  <p:sldIdLst>
    <p:sldId id="256" r:id="rId1"/>
  </p:sldIdLst>
</p:presentation>
''',
    'ppt/_rels/presentation.xml.rels': '''
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
  <Relationship Id="rId1"
                Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/slide"
                Target="slides/slide1.xml"/>
</Relationships>
''',
    'ppt/slides/slide1.xml': slideXml,
  });
}

String _pptxShape({
  required int id,
  required String name,
  required String text,
  required String pPrAttributes,
  required String rPrAttributes,
  bool includeExtension = false,
}) {
  final extension = includeExtension
      ? '<a:extLst><a:ext uri="{keep}"/></a:extLst>'
      : '';
  return '''
<p:sp>
  <p:nvSpPr>
    <p:cNvPr id="$id" name="$name"/>
    <p:cNvSpPr txBox="1"/>
    <p:nvPr/>
  </p:nvSpPr>
  <p:spPr>
    <a:xfrm>
      <a:off x="${id * 1000}" y="${id * 2000}"/>
      <a:ext cx="1000000" cy="500000"/>
    </a:xfrm>
  </p:spPr>
  <p:txBody>
    <a:bodyPr wrap="square"><a:normAutofit/></a:bodyPr>
    <a:lstStyle><a:defPPr/></a:lstStyle>
    <a:p>
      <a:pPr $pPrAttributes/>
      <a:r><a:rPr $rPrAttributes/><a:t>$text</a:t></a:r>
      <a:endParaRPr lang="en-US"/>
    </a:p>
    $extension
  </p:txBody>
</p:sp>
''';
}

Iterable<XmlElement> _descendants(XmlNode node, String localName) {
  return node.descendants.whereType<XmlElement>().where(
    (element) => element.name.local == localName,
  );
}

XmlElement? _firstDescendant(XmlNode node, String localName) {
  for (final element in node.descendants.whereType<XmlElement>()) {
    if (element.name.local == localName) return element;
  }
  return null;
}

XmlElement? _directChild(XmlElement element, String localName) {
  for (final child in element.childElements) {
    if (child.name.local == localName) return child;
  }
  return null;
}

List<XmlElement> _directChildren(XmlElement element, String localName) {
  return element.childElements
      .where((child) => child.name.local == localName)
      .toList(growable: false);
}

String? _attr(XmlElement element, String localName) {
  for (final attr in element.attributes) {
    if (attr.name.local == localName || attr.name.qualified == localName) {
      return attr.value;
    }
  }
  return null;
}

String _paragraphText(XmlElement paragraph) {
  return _descendants(
    paragraph,
    't',
  ).map((element) => element.innerText).join();
}

String? _docxStyle(XmlElement paragraph) {
  final pPr = _directChild(paragraph, 'pPr');
  final pStyle = pPr == null ? null : _directChild(pPr, 'pStyle');
  return pStyle == null ? null : _attr(pStyle, 'val');
}
