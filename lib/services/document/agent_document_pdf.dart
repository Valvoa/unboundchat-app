// SPDX-License-Identifier: MIT
import 'dart:typed_data';

import '../agent/code/agent_code_sandbox.dart';
import '../agent/code/fixed_pdf_parser.dart';
import 'agent_document_service.dart';

/// Bytes-only text-layer reading, separate from PDF editing and paid OCR.
extension AgentDocumentPdfText on AgentDocumentService {
  Future<FixedPdfResult> readPdfText({
    required Uint8List bytes,
    Future<void>? cancellationSignal,
    void Function()? checkCurrent,
  }) {
    final backend = LimitedCodeSandbox(createCodeSandbox());
    return backend.readPdfText(
      FixedPdfRequest(
        bytes: bytes,
        cancellationSignal: cancellationSignal,
        checkCurrent: checkCurrent,
      ),
    );
  }
}
