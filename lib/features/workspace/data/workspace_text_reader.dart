// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import '../../../core/errors/exceptions.dart';
import '../../../services/document/agent_document_service.dart';
import '../../../services/document/agent_document_pdf.dart';
import '../../../services/agent/code/fixed_pdf_parser.dart';
import '../../../services/agent/agent_run_lifecycle.dart';
import '../../../services/file/docx_text_extractor.dart';
import '../../../services/logging/app_logger.dart';
import '../../../services/logging/log_events.dart';
import '../../../services/logging/log_fields.dart';
import '../domain/workspace_file_store.dart';

/// One bounded extraction of one immutable workspace revision.
class WorkspaceTextSnapshot {
  const WorkspaceTextSnapshot(
    this.text, {
    this.extractionNote,
    this.derivation = WorkspaceTextDerivation.actualBytes,
  });
  final String text;
  final String? extractionNote;
  final WorkspaceTextDerivation derivation;

  /// Pages the selected text without changing its source or decoding rules.
  WorkspaceTextPage page(
    WorkspaceEntry entry, {
    int offset = 1,
    int limit = 500,
  }) {
    final selected = <String>[];
    var count = 0;
    for (final line in lines) {
      count++;
      if (count >= offset && selected.length < limit) selected.add(line);
    }
    final end = selected.isEmpty ? offset - 1 : offset + selected.length - 1;
    return WorkspaceTextPage(
      entry: entry,
      text: selected.join('\n'),
      startLine: offset,
      endLine: end,
      totalLines: count,
      truncated: end < count,
      extractionNote: extractionNote,
    );
  }

  /// Walks the source once without retaining a separate list of every line.
  Iterable<String> get lines sync* {
    var start = 0;
    while (true) {
      final end = text.indexOf('\n', start);
      if (end < 0) {
        yield text.substring(start);
        return;
      }
      yield text.substring(start, end);
      start = end + 1;
    }
  }
}

/// Extracts readable text from workspace files and supported documents.
class WorkspaceTextReader {
  const WorkspaceTextReader({
    AgentDocumentService documents = const AgentDocumentService(),
    AgentPdfTextBackend? pdfBackend,
  }) : _documents = documents,
       _pdfBackend = pdfBackend;
  final AgentDocumentService _documents;
  final AgentPdfTextBackend? _pdfBackend;
  static const maxSourceBytes = 25 * 1024 * 1024;

  Future<WorkspaceTextPage> read(
    WorkspaceEntry entry,
    String localPath, {
    int offset = 1,
    int limit = 500,
    String? cachedText,
    void Function()? checkCurrent,
    Future<void>? cancellationSignal,
  }) async {
    if (offset < 1 || limit < 1 || limit > 2000) {
      throw const WorkspaceException(AppErrorCode.workspacePathInvalid);
    }
    final snapshot = await load(
      entry,
      localPath,
      cachedText: cachedText,
      checkCurrent: checkCurrent,
      cancellationSignal: cancellationSignal,
    );
    return snapshot.page(entry, offset: offset, limit: limit);
  }

  /// Reads/extracts once, checking actual input bytes and caller authority.
  Future<WorkspaceTextSnapshot> load(
    WorkspaceEntry entry,
    String localPath, {
    String? cachedText,
    void Function()? checkCurrent,
    Future<void>? cancellationSignal,
  }) async {
    checkCurrent?.call();
    if (cachedText != null) {
      if (cachedText.length > maxSourceBytes) {
        throw const WorkspaceException(AppErrorCode.workspaceTooLarge);
      }
      return WorkspaceTextSnapshot(
        cachedText,
        derivation: WorkspaceTextDerivation.legacyStoredPreview,
      );
    }
    final ext = p.extension(entry.path.name).toLowerCase();
    if (ext == '.pdf') {
      throw const WorkspaceException(AppErrorCode.workspaceBinaryFile);
    }
    final builder = BytesBuilder(copy: false);
    checkCurrent?.call();
    await for (final chunk in File(localPath).openRead(0, maxSourceBytes + 1)) {
      checkCurrent?.call();
      if (chunk.length > maxSourceBytes - builder.length) {
        throw const WorkspaceException(AppErrorCode.workspaceTooLarge);
      }
      builder.add(chunk);
    }
    checkCurrent?.call();
    final bytes = builder.takeBytes();
    return loadBytes(
      entry,
      bytes,
      checkCurrent: checkCurrent,
      cancellationSignal: cancellationSignal,
    );
  }

  /// Extracts only actual captured bytes; this entry point has no cache input.
  Future<WorkspaceTextSnapshot> loadBytes(
    WorkspaceEntry entry,
    Uint8List bytes, {
    void Function()? checkCurrent,
    Future<void>? cancellationSignal,
  }) async {
    checkCurrent?.call();
    if (bytes.length > maxSourceBytes) {
      throw const WorkspaceException(AppErrorCode.workspaceTooLarge);
    }
    final ext = p.extension(entry.path.name).toLowerCase();
    if (ext == '.pdf') {
      final result = _pdfBackend == null
          ? await _documents.readPdfText(
              bytes: bytes,
              checkCurrent: checkCurrent,
              cancellationSignal: cancellationSignal,
            )
          : await _pdfBackend.readPdfText(
              FixedPdfRequest(
                bytes: bytes,
                checkCurrent: checkCurrent,
                cancellationSignal: cancellationSignal,
              ),
            );
      checkCurrent?.call();
      switch (result.category) {
        case FixedPdfCategory.complete:
        case FixedPdfCategory.empty:
          _checkExtractedText(result.text);
          return WorkspaceTextSnapshot(
            result.text,
            extractionNote: result.category == FixedPdfCategory.empty
                ? 'PDF has no text layer.'
                : null,
          );
        case FixedPdfCategory.tooLarge:
          throw const WorkspaceException(AppErrorCode.workspaceTooLarge);
        case FixedPdfCategory.canceled:
          throw const AgentRunCancelledException();
        case FixedPdfCategory.timeout:
          throw TimeoutException('Workspace PDF extraction timed out.');
        default:
          throw const WorkspaceException(AppErrorCode.workspaceBinaryFile);
      }
    }
    if (ext == '.pptx') {
      final result = await _documents.readOfficeText(
        bytes: bytes,
        format: AgentDocumentFormat.pptx,
        cancellationSignal: cancellationSignal,
        checkCurrent: checkCurrent,
      );
      checkCurrent?.call();
      switch (result.category) {
        case AgentOfficeTextCategory.complete:
        case AgentOfficeTextCategory.empty:
          _checkExtractedText(result.text);
          return WorkspaceTextSnapshot(result.text);
        case AgentOfficeTextCategory.tooLarge:
          throw const WorkspaceException(AppErrorCode.workspaceTooLarge);
        case AgentOfficeTextCategory.canceled:
          throw const AgentRunCancelledException();
        case AgentOfficeTextCategory.timeout:
          throw TimeoutException('Workspace Office extraction timed out.');
        default:
          throw const WorkspaceException(AppErrorCode.workspaceBinaryFile);
      }
    }
    if (ext == '.xlsx') {
      final result = await _documents.readWorkbookTables(
        bytes: bytes,
        fileName: entry.path.name,
        cancellationSignal: cancellationSignal,
      );
      checkCurrent?.call();
      if (!result.supported) {
        throw const WorkspaceException(AppErrorCode.workspaceBinaryFile);
      }
      final text = result.sheets
          .map(
            (sheet) => [
              '# ${sheet.sheetName}',
              sheet.rawHeaders.join('\t'),
              ...sheet.rows.map((row) => row.join('\t')),
            ].join('\n'),
          )
          .join('\n');
      if (text.length > maxSourceBytes) {
        throw const WorkspaceException(AppErrorCode.workspaceTooLarge);
      }
      return WorkspaceTextSnapshot(
        text,
        extractionNote: result.truncated
            ? 'Workbook extraction truncated.'
            : null,
      );
    }
    if (ext == '.docx') {
      final result = await DocxTextExtractor.extractBytes(bytes);
      checkCurrent?.call();
      if (result is! DocxTextExtractionSuccess) {
        throw const WorkspaceException(AppErrorCode.workspaceBinaryFile);
      }
      if (result.text.length > maxSourceBytes) {
        throw const WorkspaceException(AppErrorCode.workspaceTooLarge);
      }
      return WorkspaceTextSnapshot(result.text);
    }
    if (bytes.contains(0)) {
      throw const WorkspaceException(AppErrorCode.workspaceBinaryFile);
    }
    try {
      return WorkspaceTextSnapshot(utf8.decode(bytes));
    } on FormatException {
      throw const WorkspaceException(AppErrorCode.workspaceBinaryFile);
    }
  }

  /// Preserves replacement decoding only for explicitly observed legacy bytes.
  /// Generic and authenticated snapshots keep their strict UTF-8 contract.
  Future<WorkspaceTextSnapshot> loadObservedBytes(
    WorkspaceEntry entry,
    Uint8List bytes, {
    void Function()? checkCurrent,
  }) async {
    // The same plain-text formats shipped by StoredFileTextExtractor. Neither
    // a binary extension nor cached text can authorize replacement decoding.
    const extensions = {
      '.txt',
      '.md',
      '.csv',
      '.json',
      '.xml',
      '.yaml',
      '.yml',
      '.toml',
      '.ini',
      '.html',
      '.htm',
      '.css',
      '.js',
      '.ts',
      '.dart',
      '.py',
      '.sql',
      '.log',
      '.cfg',
      '.conf',
      '.properties',
      '.env',
      '.graphql',
      '.gql',
      '.proto',
    };
    try {
      return await loadBytes(entry, bytes, checkCurrent: checkCurrent);
    } on WorkspaceException catch (error) {
      final extension = p.extension(entry.path.name).toLowerCase();
      final document = const {
        '.pdf',
        '.pptx',
        '.xlsx',
        '.docx',
      }.contains(extension);
      final textFormat =
          extensions.contains(extension) ||
          (entry.mimeType?.startsWith('text/') ?? false);
      if (error.errorCode != AppErrorCode.workspaceBinaryFile ||
          document ||
          !textFormat ||
          bytes.contains(0)) {
        rethrow;
      }
      checkCurrent?.call();
      AppLogger.instance.event(
        LogEvents.storageFileValidationBlocked,
        fields: {'reason': LogValue.token('legacy_utf8_replacement')},
      );
      // The strict pass already enforced source bytes. This is a deliberate
      // observed decoding, not a cache fallback or private authentication.
      final text = utf8.decode(bytes, allowMalformed: true);
      _checkExtractedText(text);
      checkCurrent?.call();
      return WorkspaceTextSnapshot(text);
    }
  }

  void _checkExtractedText(String text) {
    if (text.length > maxSourceBytes) {
      throw const WorkspaceException(AppErrorCode.workspaceTooLarge);
    }
    var encoded = 0;
    for (final scalar in text.runes) {
      encoded += scalar <= 0x7f
          ? 1
          : scalar <= 0x7ff
          ? 2
          : scalar <= 0xffff
          ? 3
          : 4;
      if (encoded > 3 * maxSourceBytes) {
        throw const WorkspaceException(AppErrorCode.workspaceTooLarge);
      }
    }
  }
}
