// SPDX-License-Identifier: MIT
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/logging/log_fields.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:path/path.dart' as path;
import 'package:intl/intl.dart' show Bidi;
import 'package:pdf/widgets.dart' as pw;
import 'package:xml/xml.dart';

import '../../core/errors/exceptions.dart';
import '../agent/agent_run_lifecycle.dart' show AgentRunCancelledException;
import 'office_package_preflight.dart';
import 'pdf_document_fonts.dart';

part 'agent_document_text.dart';
part 'docx.dart';
part 'office_package.dart';
part 'pptx.dart';
part 'xlsx_read.dart';
part 'xlsx_write.dart';

const agentDocumentDocxMimeType =
    'application/vnd.openxmlformats-officedocument.wordprocessingml.document';
const agentDocumentXlsxMimeType =
    'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet';
const agentDocumentPptxMimeType =
    'application/vnd.openxmlformats-officedocument.presentationml.presentation';
const agentDocumentPdfMimeType = 'application/pdf';

const agentDocumentPdfOutlineUnsupportedMessage =
    'PDF text extraction and section outlining are not supported locally.';
const agentDocumentPdfRewriteUnsupportedMessage =
    'PDF direct editing is not supported. Use the PDF fallback options to '
    'create an editable artifact, create a new annotated PDF artifact, or '
    'export the original PDF.';

const agentDocumentPdfFallbackOptions = <Map<String, Object>>[
  {
    'code': 'create_editable_text_artifact',
    'capability': 'agent_workspace_write_text_artifact',
    'description':
        'Create a new editable text artifact from text the user provides or '
        'approves.',
    'edits_original_pdf': false,
  },
  {
    'code': 'create_editable_docx_artifact',
    'capability': 'agent_workspace_write_docx_artifact',
    'description':
        'Create a new editable DOCX artifact from text the user provides or '
        'approves.',
    'edits_original_pdf': false,
  },
  {
    'code': 'create_annotation_pdf',
    'capability': 'agent_workspace_write_pdf_artifact',
    'description':
        'Create a new app-owned PDF containing requested annotations or '
        'replacement text. The original PDF is not modified.',
    'edits_original_pdf': false,
  },
  {
    'code': 'export_original_pdf',
    'capability': 'artifact_export',
    'description': 'Export the original PDF bytes without editing them.',
    'edits_original_pdf': false,
  },
];

enum AgentDocumentFormat { docx, xlsx, pptx, pdf, unsupported }

/// Describes one addressable section in an agent-readable document outline.
class AgentDocumentSection {
  const AgentDocumentSection({
    required this.id,
    required this.kind,
    required this.label,
    this.textPreview,
    this.index,
    this.childCount,
    this.metadata = const <String, dynamic>{},
  });

  final String id;
  final String kind;
  final String label;
  final String? textPreview;
  final int? index;
  final int? childCount;
  final Map<String, dynamic> metadata;

  Map<String, dynamic> toJson() {
    final json = <String, dynamic>{
      'id': id,
      'kind': kind,
      'label': label,
      if (textPreview != null) 'text_preview': textPreview,
      if (index != null) 'index': index,
      if (childCount != null) 'child_count': childCount,
    };
    for (final entry in metadata.entries) {
      json.putIfAbsent(entry.key, () => entry.value);
    }
    return json;
  }
}

/// Contains a document's supported format, sections, and safe parse error.
class AgentDocumentOutline {
  const AgentDocumentOutline({
    required this.format,
    required this.supported,
    required this.sections,
    this.error,
  });

  final AgentDocumentFormat format;
  final bool supported;
  final List<AgentDocumentSection> sections;
  final String? error;

  Map<String, dynamic> toJson() => {
    'format': format.name,
    'supported': supported,
    'section_count': sections.length,
    'sections': sections.map((section) => section.toJson()).toList(),
    if (error != null) 'error': error,
  };
}

/// Returns rewritten document bytes and the selector and count that changed.
class AgentDocumentRewriteResult {
  const AgentDocumentRewriteResult({
    required this.bytes,
    required this.format,
    required this.mimeType,
    required this.rewrittenSelector,
    required this.replacementCount,
  });

  final Uint8List bytes;
  final AgentDocumentFormat format;
  final String mimeType;
  final String rewrittenSelector;
  final int replacementCount;
}

/// Summarizes bounded line-level differences between two document versions.
class AgentDocumentCompareResult {
  const AgentDocumentCompareResult({
    required this.format,
    required this.oldCharCount,
    required this.newCharCount,
    required this.insertedLineCount,
    required this.deletedLineCount,
    required this.changedLineCount,
    required this.changed,
    required this.excerpts,
  });

  final AgentDocumentFormat format;
  final int oldCharCount;
  final int newCharCount;
  final int insertedLineCount;
  final int deletedLineCount;
  final int changedLineCount;
  final bool changed;
  final List<String> excerpts;

  Map<String, dynamic> toJson() => {
    'format': format.name,
    'old_char_count': oldCharCount,
    'new_char_count': newCharCount,
    'inserted_line_count': insertedLineCount,
    'deleted_line_count': deletedLineCount,
    'changed_line_count': changedLineCount,
    'changed': changed,
    'excerpts': excerpts,
  };
}

/// Packages generated document bytes with their safe filename and format metadata.
class AgentGeneratedDocument {
  const AgentGeneratedDocument({
    required this.bytes,
    required this.fileName,
    required this.mimeType,
    required this.format,
  });

  final Uint8List bytes;
  final String fileName;
  final String mimeType;
  final AgentDocumentFormat format;
}

/// Supplies the title and body for one generated presentation slide.
class AgentDocumentSlideSpec {
  const AgentDocumentSlideSpec({required this.title, required this.body});

  final String title;
  final String body;
}

/// Supplies a worksheet name and rows for generated XLSX output.
class AgentXlsxSheetSpec {
  const AgentXlsxSheetSpec({required this.sheetName, required this.rows});

  final String sheetName;
  final List<List<String>> rows;
}

/// Returns bounded workbook sheet tables or an unsupported/read error.
class AgentWorkbookTableReadResult {
  const AgentWorkbookTableReadResult({
    required this.format,
    required this.supported,
    required this.sheets,
    required this.truncated,
    this.error,
  });

  final AgentDocumentFormat format;
  final bool supported;
  final List<AgentWorkbookSheetTable> sheets;
  final bool truncated;
  final String? error;
}

/// Holds bounded tabular content and counts read from one workbook sheet.
class AgentWorkbookSheetTable {
  const AgentWorkbookSheetTable({
    required this.sheetName,
    required this.dimension,
    required this.rawHeaders,
    required this.rows,
    required this.nonEmptyCellCount,
    required this.truncated,
  });

  final String sheetName;
  final String dimension;
  final List<String> rawHeaders;
  final List<List<String>> rows;
  final int nonEmptyCellCount;
  final bool truncated;
}

/// Runs a large Office operation; tests can observe dispatch without spawning.
typedef OfficeWorkRunner = Future<R> Function<R>(R Function() work);

Future<void> _officeWorkerMain<R>(
  (SendPort, R Function(), SendPort?, Duration?) request,
) async {
  final (reply, work, probe, delay) = request;
  try {
    probe?.send('started');
    if (delay != null) {
      await Future<void>.delayed(delay);
      probe?.send('finished');
    }
    Isolate.exit(reply, <Object?>[0, work()]);
    // log-hygiene: ignore reported to caller via reply port
  } catch (error, stack) {
    Isolate.exit(reply, <Object?>[1, error, stack]);
  }
}

Future<R> _runCancellableOfficeWork<R>(
  R Function() work, {
  Future<void>? cancellationSignal,
  SendPort? probe,
  Duration? testDelay,
  void Function()? onExited,
}) async {
  final replies = ReceivePort();
  final result = Completer<R>();
  final exited = Completer<void>();
  Isolate? worker;
  var cancelled = false;
  var finished = false;

  final messages = replies.listen((message) {
    if (message == null) {
      onExited?.call();
      exited.complete();
      if (!result.isCompleted) {
        result.completeError(
          cancelled
              ? const AgentRunCancelledException()
              : StateError('Office worker exited without a result.'),
        );
      }
    } else if (!result.isCompleted && !cancelled) {
      if (message is List && message.length == 2 && message.first == 0) {
        result.complete(message[1] as R);
      } else if (message is List && message.length == 3 && message.first == 1) {
        result.completeError(message[1] as Object, message[2] as StackTrace);
      } else if (message is List && message.length == 2) {
        result.completeError(RemoteError('${message[0]}', '${message[1]}'));
      }
    }
  });

  void cancel() {
    if (finished || cancelled) return;
    cancelled = true;
    worker?.kill(priority: Isolate.immediate);
  }

  // The run signal is a one-shot future, so its callback needs no listener
  // removal. A late signal cannot touch a completed worker.
  if (cancellationSignal != null) {
    unawaited(
      cancellationSignal.then<void>(
        (_) => cancel(),
        onError: (Object error, StackTrace _) {
          AppLogger.instance.event(
            error is TimeoutException
                ? LogEvents.agentDocumentWorkerTimedOut
                : LogEvents.agentDocumentWorkerDegraded,
            fields: asyncFailureFields(
              error,
              source: 'agent_document_service',
              operation: 'run_cancellable_office_work',
              category: 'agent',
            ),
          );
          return cancel();
        },
      ),
    );
  }

  try {
    if (cancelled) throw const AgentRunCancelledException();
    worker =
        await Isolate.spawn<(SendPort, R Function(), SendPort?, Duration?)>(
          _officeWorkerMain<R>,
          (replies.sendPort, work, probe, testDelay),
          onExit: replies.sendPort,
          onError: replies.sendPort,
        );
    if (cancelled) worker.kill(priority: Isolate.immediate);
    final value = await result.future;
    if (cancelled) {
      await exited.future;
      throw const AgentRunCancelledException();
    }
    return value;
  } on AgentRunCancelledException {
    if (worker != null) await exited.future;
    rethrow;
  } finally {
    // Result delivery and the original worker exit are separately observed.
    // Retain its reply port until the actual onExit event has joined.
    if (worker != null) await exited.future;
    finished = true;
    await messages.cancel();
    replies.close();
  }
}

/// Inspects, compares, rewrites, and generates supported document formats locally.
class AgentDocumentService {
  const AgentDocumentService({
    @visibleForTesting
    int officeExpansionLimitBytes = _maxOfficeArchiveDecompressedBytes,
    @visibleForTesting void Function(int byteCount)? onOfficeBytesInflated,
    @visibleForTesting void Function()? onOfficeArchiveDecoded,
    @visibleForTesting this.pdfFonts,
    @visibleForTesting this.officeWorkRunner,
    @visibleForTesting this.officeWorkerProbePort,
    @visibleForTesting this.officeWorkerTestDelay,
    @visibleForTesting this.onOfficeWorkerExited,
  }) : _officeExpansionLimitBytes = officeExpansionLimitBytes,
       _onOfficeBytesInflated = onOfficeBytesInflated,
       _onOfficeArchiveDecoded = onOfficeArchiveDecoded;

  /// Cap on the bytes one Office package may actually inflate to. Tests lower
  /// it so the inflation guards can run without producing a hundred megabytes.
  final int _officeExpansionLimitBytes;

  /// Notified with every chunk the bounded inflater produces, so tests can
  /// assert a lying package is stopped before its payload materialises.
  final void Function(int byteCount)? _onOfficeBytesInflated;

  // Proves hostile packages are rejected before the decoder can inflate them.
  final void Function()? _onOfficeArchiveDecoded;
  static final _archiveDecodeObservers = Expando<void Function()>();

  final PdfDocumentFonts? pdfFonts;

  /// Optional dispatch probe for Office worker tests.
  final OfficeWorkRunner? officeWorkRunner;
  final SendPort? officeWorkerProbePort;
  final Duration? officeWorkerTestDelay;
  final void Function()? onOfficeWorkerExited;

  Future<R> _runOfficeWork<R>(
    R Function() work, {
    Future<void>? cancellationSignal,
  }) {
    // Compressed length cannot bound inflation or XML parsing cost. Always
    // dispatch production reads; only test probes retain their calling isolate.
    if (_onOfficeBytesInflated != null || _onOfficeArchiveDecoded != null) {
      return Future<R>.sync(work);
    }
    if (officeWorkRunner != null) return officeWorkRunner!.call(work);
    return _runCancellableOfficeWork(
      work,
      cancellationSignal: cancellationSignal,
      probe: officeWorkerProbePort,
      testDelay: officeWorkerTestDelay,
      onExited: onOfficeWorkerExited,
    );
  }

  AgentDocumentFormat formatFor({required String fileName, String? mimeType}) {
    final normalizedMime = mimeType?.trim().toLowerCase();
    if (normalizedMime == agentDocumentDocxMimeType) {
      return AgentDocumentFormat.docx;
    }
    if (normalizedMime == agentDocumentXlsxMimeType) {
      return AgentDocumentFormat.xlsx;
    }
    if (normalizedMime == agentDocumentPptxMimeType) {
      return AgentDocumentFormat.pptx;
    }
    if (normalizedMime == agentDocumentPdfMimeType) {
      return AgentDocumentFormat.pdf;
    }
    final ext = path.extension(fileName).replaceFirst('.', '').toLowerCase();
    return switch (ext) {
      'docx' => AgentDocumentFormat.docx,
      'xlsx' => AgentDocumentFormat.xlsx,
      'pptx' => AgentDocumentFormat.pptx,
      'pdf' => AgentDocumentFormat.pdf,
      _ => AgentDocumentFormat.unsupported,
    };
  }

  Future<AgentDocumentOutline> outline({
    required List<int> bytes,
    required String fileName,
    String? mimeType,
    Future<void>? cancellationSignal,
  }) {
    final format = formatFor(fileName: fileName, mimeType: mimeType);
    final limit = _officeExpansionLimitBytes;
    final onInflated = _onOfficeBytesInflated;
    final onDecoded = _onOfficeArchiveDecoded;
    final input = bytes is Uint8List ? bytes : Uint8List.fromList(bytes);
    return _runOfficeWork(
      () => _officeOutline(
        input,
        format,
        _newOfficeBudget(limit, onInflated, onDecoded),
      ),
      cancellationSignal: cancellationSignal,
    );
  }

  Future<AgentDocumentRewriteResult> rewrite({
    required List<int> bytes,
    required String fileName,
    required String selector,
    required String replacementText,
    String? mimeType,
    Future<void>? cancellationSignal,
  }) {
    final format = formatFor(fileName: fileName, mimeType: mimeType);
    final limit = _officeExpansionLimitBytes;
    final onInflated = _onOfficeBytesInflated;
    final onDecoded = _onOfficeArchiveDecoded;
    final input = bytes is Uint8List ? bytes : Uint8List.fromList(bytes);
    return _runOfficeWork(
      () => _officeRewrite(
        input,
        format,
        _newOfficeBudget(limit, onInflated, onDecoded),
        selector,
        replacementText,
      ),
      cancellationSignal: cancellationSignal,
    ).catchError((Object error, StackTrace stack) {
      if (error is AgentRunCancelledException) {
        Error.throwWithStackTrace(error, stack);
      }
      _reportDocumentFailure(error, 'rewrite');
      Error.throwWithStackTrace(error, stack);
    });
  }

  Future<AgentDocumentCompareResult> compare({
    required List<int> oldBytes,
    required List<int> newBytes,
    required String fileName,
    String? mimeType,
    int maxExcerpts = 40,
    Future<void>? cancellationSignal,
  }) {
    final format = formatFor(fileName: fileName, mimeType: mimeType);
    final limit = _officeExpansionLimitBytes;
    final onInflated = _onOfficeBytesInflated;
    final onDecoded = _onOfficeArchiveDecoded;
    final oldInput = oldBytes is Uint8List
        ? oldBytes
        : Uint8List.fromList(oldBytes);
    final newInput = newBytes is Uint8List
        ? newBytes
        : Uint8List.fromList(newBytes);
    return _runOfficeWork(
      () => _officeCompare(
        oldInput,
        newInput,
        format,
        maxExcerpts,
        limit,
        onInflated,
        onDecoded,
      ),
      cancellationSignal: cancellationSignal,
    ).catchError((Object error, StackTrace stack) {
      if (error is AgentRunCancelledException) {
        Error.throwWithStackTrace(error, stack);
      }
      _reportDocumentFailure(error, 'compare');
      Error.throwWithStackTrace(error, stack);
    });
  }

  Future<AgentWorkbookTableReadResult> readWorkbookTables({
    required List<int> bytes,
    required String fileName,
    String? mimeType,
    int maxRows = _maxGeneratedRows,
    int maxColumns = _maxGeneratedColumns,
    int maxCellChars = 2000,
    Future<void>? cancellationSignal,
  }) {
    final format = formatFor(fileName: fileName, mimeType: mimeType);
    final limit = _officeExpansionLimitBytes;
    final onInflated = _onOfficeBytesInflated;
    final onDecoded = _onOfficeArchiveDecoded;
    final input = bytes is Uint8List ? bytes : Uint8List.fromList(bytes);
    return _runOfficeWork(
      () => _officeReadWorkbookTables(
        input,
        format,
        _newOfficeBudget(limit, onInflated, onDecoded),
        maxRows,
        maxColumns,
        maxCellChars,
      ),
      cancellationSignal: cancellationSignal,
    );
  }

  /// Reads complete slide text in presentation order using bounded Office work.
  /// Malformed packages fail rather than appearing to contain no text.
  Future<String> readPresentationText({
    required List<int> bytes,
    required String fileName,
    Future<void>? cancellationSignal,
  }) {
    if (formatFor(fileName: fileName) != AgentDocumentFormat.pptx) {
      throw const FormatException('Only PPTX presentations are supported.');
    }
    final input = bytes is Uint8List ? bytes : Uint8List.fromList(bytes);
    final limit = _officeExpansionLimitBytes;
    final onInflated = _onOfficeBytesInflated;
    final onDecoded = _onOfficeArchiveDecoded;
    return _runOfficeWork(
      () => _pptxText(
        _decodeArchive(input, _newOfficeBudget(limit, onInflated, onDecoded)),
      ),
      cancellationSignal: cancellationSignal,
    );
  }

  Future<AgentGeneratedDocument> buildDocx({
    required String fileName,
    required String content,
  }) async {
    final archive = Archive();
    _addString(archive, '[Content_Types].xml', _docxContentTypes);
    _addString(archive, '_rels/.rels', _docxRootRels);
    _addString(archive, 'word/_rels/document.xml.rels', _emptyRelationships);
    _addString(archive, 'word/document.xml', _docxDocumentXml(content));
    return AgentGeneratedDocument(
      bytes: Uint8List.fromList(_encodeArchive(archive)),
      fileName: _withExtension(fileName, '.docx'),
      mimeType: agentDocumentDocxMimeType,
      format: AgentDocumentFormat.docx,
    );
  }

  Future<AgentGeneratedDocument> buildXlsx({
    required String fileName,
    required List<List<String>> rows,
    String sheetName = 'Sheet1',
  }) async {
    return buildXlsxWorkbook(
      fileName: fileName,
      sheets: [AgentXlsxSheetSpec(sheetName: sheetName, rows: rows)],
    );
  }

  Future<AgentGeneratedDocument> buildXlsxWorkbook({
    required String fileName,
    required List<AgentXlsxSheetSpec> sheets,
  }) async {
    if (sheets.isEmpty) {
      throw const FormatException('Spreadsheet sheets are required.');
    }
    if (sheets.length > _maxOutlineSections) {
      throw const FormatException('Too many spreadsheet sheets.');
    }
    final safeSheets = _preparedXlsxSheets(sheets);
    final archive = Archive();
    _addString(archive, '[Content_Types].xml', _xlsxContentTypes(safeSheets));
    _addString(archive, '_rels/.rels', _xlsxRootRels);
    _addString(archive, 'xl/workbook.xml', _xlsxWorkbookXml(safeSheets));
    _addString(
      archive,
      'xl/_rels/workbook.xml.rels',
      _xlsxWorkbookRels(safeSheets.length),
    );
    _addString(archive, 'xl/styles.xml', _xlsxStylesXml());
    for (var i = 0; i < safeSheets.length; i++) {
      _addString(
        archive,
        'xl/worksheets/sheet${i + 1}.xml',
        _xlsxSheetXml(safeSheets[i].rows, formatted: true),
      );
    }
    return AgentGeneratedDocument(
      bytes: Uint8List.fromList(_encodeArchive(archive)),
      fileName: _withExtension(fileName, '.xlsx'),
      mimeType: agentDocumentXlsxMimeType,
      format: AgentDocumentFormat.xlsx,
    );
  }

  Future<AgentGeneratedDocument> buildPptx({
    required String fileName,
    required List<AgentDocumentSlideSpec> slides,
  }) async {
    final safeSlides = slides.isEmpty
        ? const [AgentDocumentSlideSpec(title: 'Untitled', body: '')]
        : slides.take(_maxGeneratedSlides).toList(growable: false);
    final archive = Archive();
    _addString(archive, '[Content_Types].xml', _pptxContentTypes(safeSlides));
    _addString(archive, '_rels/.rels', _pptxRootRels);
    _addString(
      archive,
      'ppt/presentation.xml',
      _pptxPresentationXml(safeSlides),
    );
    _addString(
      archive,
      'ppt/_rels/presentation.xml.rels',
      _pptxPresentationRels(safeSlides),
    );
    for (var i = 0; i < safeSlides.length; i++) {
      _addString(
        archive,
        'ppt/slides/slide${i + 1}.xml',
        _pptxSlideXml(safeSlides[i]),
      );
      _addString(
        archive,
        'ppt/slides/_rels/slide${i + 1}.xml.rels',
        _emptyRelationships,
      );
    }
    return AgentGeneratedDocument(
      bytes: Uint8List.fromList(_encodeArchive(archive)),
      fileName: _withExtension(fileName, '.pptx'),
      mimeType: agentDocumentPptxMimeType,
      format: AgentDocumentFormat.pptx,
    );
  }

  Future<AgentGeneratedDocument> buildPdf({
    required String fileName,
    required String content,
  }) async {
    try {
      final paragraphs = _paragraphLines(content);
      if (content.length > _maxReplacementChars || paragraphs.length > 300) {
        throw const FormatException('Document content is too large.');
      }
      final theme = await (pdfFonts ?? PdfDocumentFonts.bundled).loadTheme();
      final document = pw.Document(theme: theme);
      document.addPage(
        pw.MultiPage(
          maxPages: 1000,
          build: (_) => [
            for (final paragraph in paragraphs) ...[
              pw.Text(
                paragraph,
                overflow: pw.TextOverflow.span,
                textDirection: pdfParagraphDirection(paragraph),
                style: PdfDocumentFonts.paragraphStyle(theme, paragraph),
              ),
              pw.SizedBox(height: 8),
            ],
          ],
        ),
      );
      return AgentGeneratedDocument(
        bytes: Uint8List.fromList(await document.save()),
        fileName: _withExtension(fileName, '.pdf'),
        mimeType: agentDocumentPdfMimeType,
        format: AgentDocumentFormat.pdf,
      );
    } on pw.TooManyPagesException catch (error) {
      _reportDocumentFailure(error, 'build_pdf');
      throw const FormatException('Document content is too large.');
    } catch (error) {
      _reportDocumentFailure(
        error,
        error is PdfFontAssetLoadException ? 'pdf_font_load' : 'build_pdf',
      );
      rethrow;
    }
  }
}

@visibleForTesting
pw.TextDirection pdfParagraphDirection(String paragraph) =>
    Bidi.startsWithRtl(paragraph) ? pw.TextDirection.rtl : pw.TextDirection.ltr;

void _reportDocumentFailure(Object error, String operation) {
  AppLogger.instance.event(
    error is TimeoutException
        ? LogEvents.agentDocumentWorkerTimedOut
        : LogEvents.agentDocumentWorkerDegraded,
    fields: asyncFailureFields(
      error,
      source: 'agent_document_service',
      operation: operation,
      category: 'agent',
    ),
  );
}

_OfficeInflationBudget _newOfficeBudget(
  int limit,
  void Function(int)? onInflated,
  void Function()? onDecoded,
) {
  final budget = _OfficeInflationBudget(limit, onInflated);
  AgentDocumentService._archiveDecodeObservers[budget] = onDecoded;
  return budget;
}

AgentDocumentOutline _officeOutline(
  Uint8List bytes,
  AgentDocumentFormat format,
  _OfficeInflationBudget budget,
) {
  try {
    return switch (format) {
      AgentDocumentFormat.docx => _outlineDocx(bytes, budget),
      AgentDocumentFormat.xlsx => _outlineXlsx(bytes, budget),
      AgentDocumentFormat.pptx => _outlinePptx(bytes, budget),
      AgentDocumentFormat.pdf => AgentDocumentOutline(
        format: format,
        supported: false,
        sections: const [],
        error: agentDocumentPdfOutlineUnsupportedMessage,
      ),
      AgentDocumentFormat.unsupported => const AgentDocumentOutline(
        format: AgentDocumentFormat.unsupported,
        supported: false,
        sections: [],
        error: 'Unsupported document format.',
      ),
    };
  } on FormatException catch (error) {
    return AgentDocumentOutline(
      format: format,
      supported: false,
      sections: const [],
      error: error.message.isEmpty
          ? 'Document could not be inspected.'
          : error.message,
    );
  } catch (_) {
    return AgentDocumentOutline(
      format: format,
      supported: false,
      sections: const [],
      error: 'Document could not be inspected.',
    );
  }
}

AgentDocumentRewriteResult _officeRewrite(
  Uint8List bytes,
  AgentDocumentFormat format,
  _OfficeInflationBudget budget,
  String selector,
  String replacementText,
) {
  if (replacementText.length > _maxReplacementChars) {
    throw const FormatException('Replacement text is too large.');
  }
  return switch (format) {
    AgentDocumentFormat.docx => _rewriteDocx(
      bytes,
      budget,
      selector,
      replacementText,
    ),
    AgentDocumentFormat.xlsx => _rewriteXlsx(
      bytes,
      budget,
      selector,
      replacementText,
    ),
    AgentDocumentFormat.pptx => _rewritePptx(
      bytes,
      budget,
      selector,
      replacementText,
    ),
    AgentDocumentFormat.pdf => throw const FormatException(
      agentDocumentPdfRewriteUnsupportedMessage,
    ),
    AgentDocumentFormat.unsupported => throw const FormatException(
      'Unsupported document format. Supported rewrite formats are DOCX, XLSX, and PPTX.',
    ),
  };
}

AgentDocumentCompareResult _officeCompare(
  Uint8List oldBytes,
  Uint8List newBytes,
  AgentDocumentFormat format,
  int maxExcerpts,
  int limit,
  void Function(int)? onInflated,
  void Function()? onDecoded,
) {
  final oldText = _plainTextForCompare(
    oldBytes,
    format,
    _newOfficeBudget(limit, onInflated, onDecoded),
  );
  final newText = _plainTextForCompare(
    newBytes,
    format,
    _newOfficeBudget(limit, onInflated, onDecoded),
  );
  final oldLines = _normalizedLines(oldText);
  final newLines = _normalizedLines(newText);
  final (deleted, inserted) = _sequenceChanges(oldLines, newLines);
  final excerptLimit = maxExcerpts.clamp(0, 80);
  final excerpts = <String>[];
  // Reserve space for both directions, including an odd final slot.
  final deletedLimit = inserted.isEmpty
      ? excerptLimit
      : (excerptLimit + 1) ~/ 2;
  for (final line in deleted.take(deletedLimit)) {
    excerpts.add('- $line');
  }
  for (final line in inserted.take(excerptLimit - excerpts.length)) {
    excerpts.add('+ $line');
  }
  return AgentDocumentCompareResult(
    format: format,
    oldCharCount: oldText.length,
    newCharCount: newText.length,
    insertedLineCount: inserted.length,
    deletedLineCount: deleted.length,
    changedLineCount: inserted.length + deleted.length,
    changed: oldText != newText,
    excerpts: excerpts,
  );
}

String _plainTextForCompare(
  List<int> bytes,
  AgentDocumentFormat format,
  _OfficeInflationBudget budget,
) {
  if (format == AgentDocumentFormat.pdf ||
      format == AgentDocumentFormat.unsupported) {
    throw const FormatException('Unsupported document format.');
  }
  final archive = _decodeOfficeArchive(
    bytes,
    format.name.toUpperCase(),
    budget,
  );
  try {
    return switch (format) {
      AgentDocumentFormat.docx => _docxText(archive),
      AgentDocumentFormat.xlsx => _xlsxText(archive),
      AgentDocumentFormat.pptx => _pptxCompareText(archive),
      AgentDocumentFormat.pdf || AgentDocumentFormat.unsupported =>
        throw const FormatException('Unsupported document format.'),
    };
  } on _OfficeTextLimitException {
    throw _officeExpansionRejection;
  } on _OfficePackageLimitException {
    rethrow;
  } on FormatException {
    throw const FormatException('Document could not be inspected.');
  } on XmlException {
    throw const FormatException('Document could not be inspected.');
  }
}

const _maxOutlineSections = 120;
const _maxReplacementChars = 500000;

String _preview(String value, {int maxChars = 180}) {
  final collapsed = value.replaceAll(RegExp(r'\s+'), ' ').trim();
  if (collapsed.length <= maxChars) return collapsed;
  return '${collapsed.substring(0, maxChars - 3)}...';
}

List<String> _paragraphLines(String value) {
  final lines = value
      .replaceAll('\r\n', '\n')
      .replaceAll('\r', '\n')
      .split('\n')
      .map((line) => line.trimRight())
      .where((line) => line.trim().isNotEmpty)
      .toList(growable: false);
  return lines.isEmpty ? const [''] : lines;
}

List<String> _normalizedLines(String value) {
  var separators = 0;
  for (var i = 0; i < value.length; i++) {
    if (value.codeUnitAt(i) == 10 || value.codeUnitAt(i) == 13) {
      if (++separators > 100000) throw _officeExpansionRejection;
    }
  }
  return value
      .replaceAll('\r\n', '\n')
      .replaceAll('\r', '\n')
      .split('\n')
      .map((line) => line.trim())
      .where((line) => line.isNotEmpty)
      .toList(growable: false);
}

// At most two million LCS cells (~8 MiB), plus bounded input line arrays.
// Common ends are stripped first so large unchanged revisions stay cheap.
(List<String>, List<String>) _sequenceChanges(
  List<String> oldLines,
  List<String> newLines,
) {
  var start = 0;
  while (start < oldLines.length &&
      start < newLines.length &&
      oldLines[start] == newLines[start]) {
    start++;
  }
  var oldEnd = oldLines.length;
  var newEnd = newLines.length;
  while (oldEnd > start &&
      newEnd > start &&
      oldLines[oldEnd - 1] == newLines[newEnd - 1]) {
    oldEnd--;
    newEnd--;
  }
  final m = oldEnd - start;
  final n = newEnd - start;
  if (m == 0) return (<String>[], newLines.sublist(start, newEnd));
  if (n == 0) return (oldLines.sublist(start, oldEnd), <String>[]);
  final width = n + 1;
  final cells = (m + 1) * width;
  if (cells > 2000000) throw _officeExpansionRejection;
  // Compare integer identities inside the quadratic loop; long shared prefixes
  // in distinct line strings must not multiply the text budget by cell count.
  final identities = <String, int>{};
  int identity(String line) =>
      identities.putIfAbsent(line, () => identities.length);
  final oldIds = [for (var i = start; i < oldEnd; i++) identity(oldLines[i])];
  final newIds = [for (var j = start; j < newEnd; j++) identity(newLines[j])];
  final lcs = Uint32List(cells);
  for (var i = m - 1; i >= 0; i--) {
    for (var j = n - 1; j >= 0; j--) {
      final down = lcs[(i + 1) * width + j];
      final right = lcs[i * width + j + 1];
      lcs[i * width + j] = oldIds[i] == newIds[j]
          ? 1 + lcs[(i + 1) * width + j + 1]
          : (down > right ? down : right);
    }
  }
  final deleted = <String>[];
  final inserted = <String>[];
  var i = 0, j = 0;
  while (i < m || j < n) {
    if (i < m && j < n && oldIds[i] == newIds[j]) {
      i++;
      j++;
    } else if (i < m &&
        (j == n || lcs[(i + 1) * width + j] >= lcs[i * width + j + 1])) {
      deleted.add(oldLines[start + i++]);
    } else {
      inserted.add(newLines[start + j++]);
    }
  }
  return (deleted, inserted);
}

int _parseSelectorInt(
  String selector,
  String prefix, {
  String? invalidMessage,
}) {
  final parsed = int.tryParse(selector.substring(prefix.length).trim());
  if (parsed == null || parsed < 0) {
    if (invalidMessage != null) {
      throw FormatException(invalidMessage);
    }
    return -1;
  }
  return parsed;
}

String _withExtension(String fileName, String extension) {
  final trimmed = fileName.trim().isEmpty ? 'artifact' : fileName.trim();
  return path.extension(trimmed).toLowerCase() == extension
      ? trimmed
      : '$trimmed$extension';
}

void _replaceElement(XmlElement existing, XmlElement replacement) {
  final parent = existing.parentElement;
  if (parent == null) throw const FormatException('XML element has no parent.');
  final index = parent.children.indexWhere((node) => identical(node, existing));
  if (index < 0) throw const FormatException('XML element not found.');
  parent.children[index] = replacement;
}

void _replaceDirectChildElementsWhere(
  XmlElement parent,
  bool Function(XmlElement element) test,
  List<XmlElement> replacement,
) {
  final indexes = <int>[];
  for (var i = 0; i < parent.children.length; i++) {
    final node = parent.children[i];
    if (node is XmlElement && test(node)) {
      indexes.add(i);
    }
  }
  if (indexes.isEmpty) {
    parent.children.addAll(replacement);
    return;
  }
  for (final index in indexes.reversed) {
    parent.children.removeAt(index);
  }
  parent.children.insertAll(indexes.first, replacement);
}

Map<String, _OfficeRelationship> _optionalOfficeRelationships(
  Archive archive,
  String relsPath,
  String basePath,
) {
  final rels = _parseOptionalOfficeXml(archive, relsPath);
  if (rels == null) return const {};
  final relationships = <String, _OfficeRelationship>{};
  for (final relationship in _descendants(rels, 'Relationship')) {
    final id = _attr(relationship, 'Id');
    final target = _attr(relationship, 'Target');
    final targetMode = _attr(relationship, 'TargetMode');
    if (id == null || target == null) continue;
    if (targetMode == 'External') continue;
    relationships[id] = _OfficeRelationship(
      id: id,
      type: _attr(relationship, 'Type') ?? '',
      target: _relationshipTargetPath(basePath, target),
    );
  }
  return relationships;
}

XmlDocument? _parseOptionalOfficeXml(Archive archive, String name) {
  if (archive.findFile(name) == null) return null;
  try {
    return XmlDocument.parse(_requiredText(archive, name));
  } catch (_) {
    return null;
  }
}

String _relationshipTargetPath(String basePath, String target) {
  if (target.startsWith('/')) {
    return path.posix.normalize(target.substring(1));
  }
  return path.posix.normalize(path.posix.join(basePath, target));
}

String _relationshipsPartPath(String partPath) {
  final directory = _packagePartDirectory(partPath);
  final fileName = path.posix.basename(partPath);
  return path.posix.normalize(
    path.posix.join(directory, '_rels', '$fileName.rels'),
  );
}

String _packagePartDirectory(String partPath) {
  final directory = path.posix.dirname(partPath);
  return directory == '.' ? '' : directory;
}

bool _isOfficeRelationshipType(String type, String kind) {
  final normalizedType = type.trim().toLowerCase();
  return normalizedType.endsWith('/${kind.toLowerCase()}');
}

const _emptyRelationships =
    '<?xml version="1.0" encoding="UTF-8" standalone="yes"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"/>';
