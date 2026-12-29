// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:async';

import '../../../core/privacy/ai_transfer_operation.dart';
import '../../../core/errors/exceptions.dart';
import '../../api/openrouter_service.dart';
import '../../cost/generation_cost_recorder.dart';
import '../../privacy/ai_transfer_client_admission.dart';

enum AgentOcrSourceKind { image, pdf }

enum AgentUiCoordinateStatus { available, partial, unavailable }

const agentOcrDefaultTableFidelity = 'ocr_table_candidate';
const agentOcrDefaultTableLimitation =
    'extracted from OCR; verify cells against the source image';
const agentOcrDefaultChartFidelity = 'estimated_from_image';
const agentOcrDefaultChartLimitation =
    'estimated from image; values are approximate and may be incomplete';
const agentUiAnnotationDefaultLimitation =
    'coordinates are approximate and may be unavailable';

/// Supplies bounded image or PDF bytes and metadata to an OCR engine.
class AgentOcrSource {
  const AgentOcrSource({
    required this.bytes,
    required this.mimeType,
    required this.fileName,
    required this.kind,
  });

  final List<int> bytes;
  final String mimeType;
  final String fileName;
  final AgentOcrSourceKind kind;
}

/// Holds a best-effort table extracted by OCR with fidelity limitations.
class AgentOcrTableCandidate {
  const AgentOcrTableCandidate({
    this.title,
    this.headers = const [],
    this.rows = const [],
    this.confidence,
    this.fidelity = agentOcrDefaultTableFidelity,
    this.limitations = const [agentOcrDefaultTableLimitation],
  });

  final String? title;
  final List<String> headers;
  final List<List<String>> rows;
  final double? confidence;
  final String fidelity;
  final List<String> limitations;

  Map<String, dynamic> toJson() => {
    if (title != null && title!.isNotEmpty) 'title': title,
    'headers': headers,
    'rows': rows,
    'confidence': confidence,
    'fidelity': fidelity,
    'limitations': limitations,
  };
}

/// Holds an approximate chart interpretation and its fidelity limitations.
class AgentOcrChartCandidate {
  const AgentOcrChartCandidate({
    this.title,
    this.chartType,
    this.xAxis,
    this.yAxis,
    this.series = const [],
    this.approxValues = const [],
    this.confidence,
    this.fidelity = agentOcrDefaultChartFidelity,
    this.limitations = const [agentOcrDefaultChartLimitation],
  });

  final String? title;
  final String? chartType;
  final String? xAxis;
  final String? yAxis;
  final List<String> series;
  final List<Map<String, dynamic>> approxValues;
  final double? confidence;
  final String fidelity;
  final List<String> limitations;

  Map<String, dynamic> toJson() => {
    if (title != null && title!.isNotEmpty) 'title': title,
    if (chartType != null && chartType!.isNotEmpty) 'chart_type': chartType,
    if (xAxis != null && xAxis!.isNotEmpty) 'x_axis': xAxis,
    if (yAxis != null && yAxis!.isNotEmpty) 'y_axis': yAxis,
    'series': series,
    'approx_values': approxValues,
    'confidence': confidence,
    'fidelity': fidelity,
    'limitations': limitations,
  };
}

/// Identifies approximate normalized bounds for a detected UI item.
class AgentUiBounds {
  const AgentUiBounds({
    required this.x,
    required this.y,
    required this.width,
    required this.height,
  });

  final double x;
  final double y;
  final double width;
  final double height;

  Map<String, dynamic> toJson() => {
    'x': x,
    'y': y,
    'width': width,
    'height': height,
  };
}

/// Describes a UI element detected in a screenshot with optional bounds.
class AgentUiElementCandidate {
  const AgentUiElementCandidate({
    required this.id,
    this.type,
    this.label,
    this.description,
    this.bounds,
    this.confidence,
  });

  final String id;
  final String? type;
  final String? label;
  final String? description;
  final AgentUiBounds? bounds;
  final double? confidence;

  Map<String, dynamic> toJson() => {
    'id': id,
    if (type != null && type!.isNotEmpty) 'type': type,
    if (label != null && label!.isNotEmpty) 'label': label,
    if (description != null && description!.isNotEmpty)
      'description': description,
    if (bounds != null) 'bounds': bounds!.toJson(),
    if (confidence != null) 'confidence': confidence,
  };
}

/// Describes a likely screenshot UI issue with optional location and confidence.
class AgentUiIssueCandidate {
  const AgentUiIssueCandidate({
    required this.id,
    this.severity,
    this.summary,
    this.elementId,
    this.recommendation,
    this.bounds,
    this.confidence,
  });

  final String id;
  final String? severity;
  final String? summary;
  final String? elementId;
  final String? recommendation;
  final AgentUiBounds? bounds;
  final double? confidence;

  Map<String, dynamic> toJson() => {
    'id': id,
    if (severity != null && severity!.isNotEmpty) 'severity': severity,
    if (summary != null && summary!.isNotEmpty) 'summary': summary,
    if (elementId != null && elementId!.isNotEmpty) 'element_id': elementId,
    if (recommendation != null && recommendation!.isNotEmpty)
      'recommendation': recommendation,
    if (bounds != null) 'bounds': bounds!.toJson(),
    if (confidence != null) 'confidence': confidence,
  };
}

/// Returns bounded OCR text, table and chart candidates, and truncation state.
class AgentOcrResult {
  const AgentOcrResult({
    required this.text,
    required this.tables,
    this.charts = const [],
    required this.totalTextChars,
    required this.truncated,
  });

  final String text;
  final List<AgentOcrTableCandidate> tables;
  final List<AgentOcrChartCandidate> charts;
  final int totalTextChars;
  final bool truncated;
}

/// Returns bounded UI elements, likely issues, and coordinate availability.
class AgentUiAnnotationResult {
  const AgentUiAnnotationResult({
    required this.elements,
    required this.issues,
    this.limitations = const [agentUiAnnotationDefaultLimitation],
    required this.coordinateStatus,
    required this.truncated,
  });

  final List<AgentUiElementCandidate> elements;
  final List<AgentUiIssueCandidate> issues;
  final List<String> limitations;
  final AgentUiCoordinateStatus coordinateStatus;
  final bool truncated;

  int get coordinateCount {
    return elements.where((element) => element.bounds != null).length +
        issues.where((issue) => issue.bounds != null).length;
  }
}

/// Defines model-backed extraction of bounded text and structures from files.
abstract class AgentOcrEngine {
  Future<AgentOcrResult> extractText({
    required String modelId,
    required AgentOcrSource source,
    AiTransferOperation? transferOperation,
    required int maxTextChars,
    required int maxTables,
    required int maxTableRows,
    required int maxCharts,
    required int maxChartSeries,
    required int maxChartPoints,
    bool zdrEnabled = false,
    bool supportsZdr = false,
    bool Function()? requestIsCurrent,
    String? purpose,
  });
}

/// Defines model-backed inspection of UI screenshots.
abstract class AgentUiAnnotationEngine {
  Future<AgentUiAnnotationResult> annotateUiScreenshot({
    required String modelId,
    required AgentOcrSource source,
    AiTransferOperation? transferOperation,
    required int maxElements,
    required int maxIssues,
    bool zdrEnabled = false,
    bool supportsZdr = false,
    bool Function()? requestIsCurrent,
    String? purpose,
  });
}

/// Bounded reasons chosen at the OCR failure branch, safe for diagnostics.
enum AgentOcrFailureReason {
  parseFailed('parse_failed'),
  stateInvalid('tool_state_invalid'),
  permissionDenied('permission_denied'),
  unsupportedFormat('unsupported_format');

  const AgentOcrFailureReason(this.code);
  final String code;
}

/// Reports a safe OCR extraction failure to the capability layer.
class AgentOcrException with LoggableError implements Exception {
  const AgentOcrException(this.message, {required this.reason});

  /// Safe reason chosen by the failing branch.
  final AgentOcrFailureReason reason;

  final String message;

  @override
  String get errorCode => reason.code;

  @override
  String toString() => message;
}

/// Reports a safe UI screenshot annotation failure to the capability layer.
class AgentUiAnnotationException with LoggableError implements Exception {
  const AgentUiAnnotationException(this.message, {required this.reason});

  /// Safe reason chosen by the failing branch.
  final AgentOcrFailureReason reason;

  final String message;

  @override
  String get errorCode => reason.code;

  @override
  String toString() => message;
}

/// Uses the selected OpenRouter model for OCR and screenshot annotation.
class OpenRouterAgentOcrEngine
    implements AgentOcrEngine, AgentUiAnnotationEngine {
  const OpenRouterAgentOcrEngine(
    this.openRouterService, {
    this.costRecorder,
    this.serviceResolver,
  });

  final OpenRouterService? openRouterService;
  final FutureOr<OpenRouterService?> Function()? serviceResolver;
  final GenerationCostRecorder? costRecorder;

  /// Streams one OCR request, under a saved budget hold when paid.
  Future<void> _streamPaid({
    required OpenRouterService service,
    required String modelId,
    required List<ChatMessage> messages,
    required AiTransferConsentOperation? transferOperation,
    required bool zdrEnabled,
    required bool supportsZdr,
    required bool Function()? requestIsCurrent,
    required StringBuffer buffer,
  }) async {
    Future<void> request(PaidGenerationAttempt? attempt) async {
      void checkPrivacy() =>
          _requirePrivacy(service, zdrEnabled, supportsZdr, requestIsCurrent);
      if (attempt == null) {
        checkPrivacy();
      } else {
        attempt.checkBeforeDispatch(checkPrivacy);
      }
      final stream = service.streamMessage(
        transferPurpose: AiTransferPurpose.ocr,
        transferOperation: transferOperation,
        modelId: modelId,
        messages: messages,
        zdrEnabled: zdrEnabled,
        requestIsCurrent: requestIsCurrent,
      );
      await for (final chunk in stream) {
        if (chunk.content != null) buffer.write(chunk.content);
        attempt?.capture(chunk.generationId, chunk.usage);
      }
    }

    final recorder = costRecorder;
    if (recorder == null) return request(null);
    await recorder.runPaid<void>(
      modelId: modelId,
      service: service,
      free: service.isFreeTier,
      request: request,
    );
  }

  void _requirePrivacy(
    OpenRouterService service,
    bool zdrEnabled,
    bool supportsZdr,
    bool Function()? current,
  ) {
    if (current != null && !current()) {
      throw const AiTransferAdmissionException(
        AiTransferAdmissionFailure.contextChanged,
      );
    }
    if (zdrEnabled && (!supportsZdr || service.isFreeTier)) {
      throw const AiTransferAdmissionException(
        AiTransferAdmissionFailure.retentionUnavailable,
      );
    }
  }

  AiTransferConsentOperation? _requireParentOperation(
    OpenRouterService service,
    AiTransferOperation? operation,
  ) {
    final admission = service.consentAdmission;
    if (admission == null) return null;
    if (operation is! AiTransferConsentOperation ||
        !admission.service.isOperationCurrent(operation)) {
      throw const AgentOcrException(
        'OCR parent transfer authority unavailable.',
        reason: AgentOcrFailureReason.permissionDenied,
      );
    }
    return operation;
  }

  @override
  Future<AgentOcrResult> extractText({
    required String modelId,
    required AgentOcrSource source,
    AiTransferOperation? transferOperation,
    required int maxTextChars,
    required int maxTables,
    required int maxTableRows,
    required int maxCharts,
    required int maxChartSeries,
    required int maxChartPoints,
    String? purpose,
    bool zdrEnabled = false,
    bool supportsZdr = false,
    bool Function()? requestIsCurrent,
  }) async {
    final service = serviceResolver == null
        ? openRouterService
        : await serviceResolver!();
    if (service == null) {
      throw const AgentOcrException(
        'OCR model service unavailable.',
        reason: AgentOcrFailureReason.stateInvalid,
      );
    }

    _requirePrivacy(service, zdrEnabled, supportsZdr, requestIsCurrent);
    final admittedOperation = _requireParentOperation(
      service,
      transferOperation,
    );
    final content = _ocrPrompt(
      source: source,
      maxTextChars: maxTextChars,
      maxTables: maxTables,
      maxTableRows: maxTableRows,
      maxCharts: maxCharts,
      maxChartSeries: maxChartSeries,
      maxChartPoints: maxChartPoints,
      purpose: purpose,
    );
    final base64Data = base64Encode(source.bytes);
    final messages = [
      const ChatMessage(
        role: 'system',
        content:
            'You extract OCR text and table candidates from user-provided '
            'images or PDFs. Return only valid JSON.',
      ),
      ChatMessage(
        role: 'user',
        content: content,
        images: source.kind == AgentOcrSourceKind.image
            ? [
                ImageAttachment(
                  base64Data: base64Data,
                  mimeType: source.mimeType,
                ),
              ]
            : const [],
        files: source.kind == AgentOcrSourceKind.pdf
            ? [
                FileAttachment(
                  base64Data: base64Data,
                  mimeType: source.mimeType,
                  fileName: source.fileName,
                ),
              ]
            : const [],
      ),
    ];

    final buffer = StringBuffer();
    await _streamPaid(
      service: service,
      modelId: modelId,
      messages: messages,
      transferOperation: admittedOperation,
      zdrEnabled: zdrEnabled,
      supportsZdr: supportsZdr,
      requestIsCurrent: requestIsCurrent,
      buffer: buffer,
    );

    return _parseOcrJson(
      buffer.toString(),
      maxTextChars: maxTextChars,
      maxTables: maxTables,
      maxTableRows: maxTableRows,
      maxCharts: maxCharts,
      maxChartSeries: maxChartSeries,
      maxChartPoints: maxChartPoints,
    );
  }

  @override
  Future<AgentUiAnnotationResult> annotateUiScreenshot({
    required String modelId,
    required AgentOcrSource source,
    AiTransferOperation? transferOperation,
    required int maxElements,
    required int maxIssues,
    String? purpose,
    bool zdrEnabled = false,
    bool supportsZdr = false,
    bool Function()? requestIsCurrent,
  }) async {
    final service = serviceResolver == null
        ? openRouterService
        : await serviceResolver!();
    if (service == null) {
      throw const AgentUiAnnotationException(
        'UI annotation model service unavailable.',
        reason: AgentOcrFailureReason.stateInvalid,
      );
    }
    if (source.kind != AgentOcrSourceKind.image) {
      throw const AgentUiAnnotationException(
        'UI annotation supports image screenshots only.',
        reason: AgentOcrFailureReason.unsupportedFormat,
      );
    }

    _requirePrivacy(service, zdrEnabled, supportsZdr, requestIsCurrent);
    final admittedOperation = _requireParentOperation(
      service,
      transferOperation,
    );
    final content = _uiAnnotationPrompt(
      maxElements: maxElements,
      maxIssues: maxIssues,
      purpose: purpose,
    );
    final messages = [
      const ChatMessage(
        role: 'system',
        content:
            'You inspect UI screenshots for visible elements and likely UI '
            'or UX defects. Return only valid JSON.',
      ),
      ChatMessage(
        role: 'user',
        content: content,
        images: [
          ImageAttachment(
            base64Data: base64Encode(source.bytes),
            mimeType: source.mimeType,
          ),
        ],
      ),
    ];

    final buffer = StringBuffer();
    await _streamPaid(
      service: service,
      modelId: modelId,
      messages: messages,
      transferOperation: admittedOperation,
      zdrEnabled: zdrEnabled,
      supportsZdr: supportsZdr,
      requestIsCurrent: requestIsCurrent,
      buffer: buffer,
    );

    return _parseUiAnnotationJson(
      buffer.toString(),
      maxElements: maxElements,
      maxIssues: maxIssues,
    );
  }

  String _ocrPrompt({
    required AgentOcrSource source,
    required int maxTextChars,
    required int maxTables,
    required int maxTableRows,
    required int maxCharts,
    required int maxChartSeries,
    required int maxChartPoints,
    required String? purpose,
  }) {
    final sourceLabel = source.kind == AgentOcrSourceKind.pdf ? 'PDF' : 'image';
    final buffer = StringBuffer()
      ..writeln('Extract OCR text from the attached $sourceLabel.')
      ..writeln('Return only a JSON object with this shape:')
      ..writeln(
        '{"text":"OCR text","tables":[{"title":"optional",'
        '"headers":["column"],"rows":[["cell"]],'
        '"confidence":0.7,"fidelity":"ocr_table_candidate",'
        '"limitations":["verify against source image"]}],'
        '"charts":[{"title":"optional","chart_type":"bar",'
        '"x_axis":"optional","y_axis":"optional",'
        '"series":["Series A"],'
        '"approx_values":[{"x":"Jan","series":"Series A","value":12}],'
        '"confidence":0.6,"fidelity":"estimated_from_image",'
        '"limitations":["estimated from image; values are approximate"]}]}',
      )
      ..writeln('Do not include Markdown fences or commentary.')
      ..writeln('Do not infer text that is not visible.')
      ..writeln(
        'Chart values must be approximate, not exact, unless labels are visible.',
      )
      ..writeln('Include explicit limitations for tables and charts.')
      ..writeln('Limit text to at most $maxTextChars characters.')
      ..writeln('Return at most $maxTables table candidates.')
      ..writeln('Return at most $maxTableRows rows per table.')
      ..writeln('Return at most $maxCharts chart candidates.')
      ..writeln('Return at most $maxChartSeries series names per chart.')
      ..writeln('Return at most $maxChartPoints approximate values per chart.');
    final trimmedPurpose = purpose?.trim();
    if (trimmedPurpose != null && trimmedPurpose.isNotEmpty) {
      buffer.writeln('User purpose: $trimmedPurpose');
    }
    return buffer.toString();
  }

  String _uiAnnotationPrompt({
    required int maxElements,
    required int maxIssues,
    required String? purpose,
  }) {
    final buffer = StringBuffer()
      ..writeln('Analyze the attached UI screenshot for visible UI elements.')
      ..writeln('Return only a JSON object with this shape:')
      ..writeln(
        '{"elements":[{"id":"e1","type":"button","label":"short visible '
        'label or generic identifier","description":"short role/location",'
        '"bounds":{"x":0.1,"y":0.2,"width":0.3,"height":0.1},'
        '"confidence":0.8}],'
        '"issues":[{"id":"i1","severity":"medium","summary":"short issue",'
        '"element_id":"e1","recommendation":"short fix",'
        '"bounds":{"x":0.1,"y":0.2,"width":0.3,"height":0.1},'
        '"confidence":0.7}],'
        '"limitations":["coordinates are approximate"]}',
      )
      ..writeln('Do not include Markdown fences or commentary.')
      ..writeln('Do not transcribe the whole screen.')
      ..writeln(
        'Avoid personal data; use generic labels for content that appears '
        'personal or account-specific.',
      )
      ..writeln('Do not infer hidden UI or off-screen content.')
      ..writeln(
        'Coordinates are normalized 0..1 from the top-left corner and must '
        'use x, y, width, and height.',
      )
      ..writeln(
        'Include bounds only when you can estimate them. Missing coordinates '
        'are acceptable.',
      )
      ..writeln('Return at most $maxElements UI elements.')
      ..writeln('Return at most $maxIssues likely issues.');
    final trimmedPurpose = purpose?.trim();
    if (trimmedPurpose != null && trimmedPurpose.isNotEmpty) {
      buffer.writeln('User purpose: $trimmedPurpose');
    }
    return buffer.toString();
  }

  AgentOcrResult _parseOcrJson(
    String raw, {
    required int maxTextChars,
    required int maxTables,
    required int maxTableRows,
    required int maxCharts,
    required int maxChartSeries,
    required int maxChartPoints,
  }) {
    final decoded = _decodeFirstJsonObject(raw);
    if (decoded == null) {
      throw const AgentOcrException(
        'OCR model returned invalid structured output.',
        reason: AgentOcrFailureReason.parseFailed,
      );
    }
    final rawText = decoded['text']?.toString() ?? '';
    final clippedText = _clip(rawText, maxTextChars);
    final tableParse = _tablesFromJson(
      decoded['tables'],
      maxTables: maxTables,
      maxTableRows: maxTableRows,
    );
    final chartParse = _chartsFromJson(
      decoded['charts'],
      maxCharts: maxCharts,
      maxChartSeries: maxChartSeries,
      maxChartPoints: maxChartPoints,
    );
    return AgentOcrResult(
      text: clippedText.value,
      tables: tableParse.tables,
      charts: chartParse.charts,
      totalTextChars: rawText.length,
      truncated:
          clippedText.truncated || tableParse.truncated || chartParse.truncated,
    );
  }

  AgentUiAnnotationResult _parseUiAnnotationJson(
    String raw, {
    required int maxElements,
    required int maxIssues,
  }) {
    final decoded = _decodeFirstJsonObject(raw);
    if (decoded == null) {
      throw const AgentUiAnnotationException(
        'UI annotation model returned invalid structured output.',
        reason: AgentOcrFailureReason.parseFailed,
      );
    }
    final elementParse = _uiElementsFromJson(
      decoded['elements'],
      maxElements: maxElements,
    );
    final issueParse = _uiIssuesFromJson(
      decoded['issues'],
      maxIssues: maxIssues,
    );
    final coordinateStatus = _coordinateStatusFor(
      elements: elementParse.elements,
      issues: issueParse.issues,
    );
    return AgentUiAnnotationResult(
      elements: elementParse.elements,
      issues: issueParse.issues,
      limitations: _limitationsList(
        decoded['limitations'],
        fallback: agentUiAnnotationDefaultLimitation,
      ),
      coordinateStatus: coordinateStatus,
      truncated: elementParse.truncated || issueParse.truncated,
    );
  }

  Map<String, dynamic>? _decodeFirstJsonObject(String raw) {
    final text = _stripFence(raw.trim());
    final start = text.indexOf('{');
    if (start < 0) return null;
    var depth = 0;
    var inString = false;
    var escaped = false;
    for (var i = start; i < text.length; i++) {
      final char = text.codeUnitAt(i);
      if (inString) {
        if (escaped) {
          escaped = false;
        } else if (char == 0x5C) {
          escaped = true;
        } else if (char == 0x22) {
          inString = false;
        }
        continue;
      }
      if (char == 0x22) {
        inString = true;
      } else if (char == 0x7B) {
        depth += 1;
      } else if (char == 0x7D) {
        depth -= 1;
        if (depth == 0) {
          final candidate = text.substring(start, i + 1);
          try {
            final decoded = jsonDecode(candidate);
            if (decoded is Map<String, dynamic>) return decoded;
            if (decoded is Map) {
              return decoded.map((key, value) {
                return MapEntry(key.toString(), value);
              });
            }
          } on FormatException {
            return null;
          }
        }
      }
    }
    return null;
  }

  String _stripFence(String value) {
    if (!value.startsWith('```')) return value;
    final firstNewline = value.indexOf('\n');
    if (firstNewline < 0) return value;
    var body = value.substring(firstNewline + 1).trim();
    if (body.endsWith('```')) {
      body = body.substring(0, body.length - 3).trim();
    }
    return body;
  }

  _TableParseResult _tablesFromJson(
    Object? raw, {
    required int maxTables,
    required int maxTableRows,
  }) {
    if (raw is! List || maxTables <= 0) {
      return _TableParseResult(
        tables: const [],
        truncated: raw is List && raw.isNotEmpty && maxTables <= 0,
      );
    }
    final tables = <AgentOcrTableCandidate>[];
    var truncated = raw.length > maxTables;
    for (final item in raw.take(maxTables)) {
      final table = _tableFromJson(item, maxTableRows: maxTableRows);
      if (table.table != null) tables.add(table.table!);
      truncated = truncated || table.truncated;
    }
    return _TableParseResult(tables: tables, truncated: truncated);
  }

  _SingleTableParseResult _tableFromJson(
    Object? raw, {
    required int maxTableRows,
  }) {
    Object? headersRaw;
    Object? rowsRaw;
    String? title;
    if (raw is Map) {
      title = _safeCell(raw['title']?.toString());
      headersRaw = raw['headers'];
      rowsRaw = raw['rows'];
    } else {
      rowsRaw = raw;
    }
    final headers = _stringList(headersRaw, limit: 40);
    final rows = <List<String>>[];
    var truncated = headers.truncated;
    if (rowsRaw is List) {
      truncated = truncated || rowsRaw.length > maxTableRows;
      for (final row in rowsRaw.take(maxTableRows)) {
        final cells = _stringList(row, limit: 40);
        truncated = truncated || cells.truncated;
        if (cells.values.any((cell) => cell.isNotEmpty)) rows.add(cells.values);
      }
    }
    if (headers.values.isEmpty && rows.isEmpty) {
      return _SingleTableParseResult(table: null, truncated: truncated);
    }
    return _SingleTableParseResult(
      table: AgentOcrTableCandidate(
        title: title == null || title.isEmpty ? null : title,
        headers: headers.values,
        rows: rows,
        confidence: raw is Map ? _confidence(raw['confidence']) : null,
        fidelity: raw is Map
            ? _safeShortText(raw['fidelity']?.toString()) ??
                  agentOcrDefaultTableFidelity
            : agentOcrDefaultTableFidelity,
        limitations: raw is Map
            ? _limitationsList(
                raw['limitations'],
                fallback: agentOcrDefaultTableLimitation,
              )
            : const [agentOcrDefaultTableLimitation],
      ),
      truncated: truncated,
    );
  }

  _ChartParseResult _chartsFromJson(
    Object? raw, {
    required int maxCharts,
    required int maxChartSeries,
    required int maxChartPoints,
  }) {
    if (raw is! List || maxCharts <= 0) {
      return _ChartParseResult(
        charts: const [],
        truncated: raw is List && raw.isNotEmpty && maxCharts <= 0,
      );
    }
    final charts = <AgentOcrChartCandidate>[];
    var truncated = raw.length > maxCharts;
    for (final item in raw.take(maxCharts)) {
      final chart = _chartFromJson(
        item,
        maxChartSeries: maxChartSeries,
        maxChartPoints: maxChartPoints,
      );
      if (chart.chart != null) charts.add(chart.chart!);
      truncated = truncated || chart.truncated;
    }
    return _ChartParseResult(charts: charts, truncated: truncated);
  }

  _SingleChartParseResult _chartFromJson(
    Object? raw, {
    required int maxChartSeries,
    required int maxChartPoints,
  }) {
    if (raw is! Map) {
      return const _SingleChartParseResult(chart: null, truncated: false);
    }
    final series = _chartSeries(raw['series'], limit: maxChartSeries);
    final values = _approxValues(raw['approx_values'], limit: maxChartPoints);
    if (series.values.isEmpty &&
        values.values.isEmpty &&
        _safeCell(raw['title']?.toString())?.isEmpty != false) {
      return const _SingleChartParseResult(chart: null, truncated: false);
    }
    return _SingleChartParseResult(
      chart: AgentOcrChartCandidate(
        title: _nonEmpty(_safeCell(raw['title']?.toString())),
        chartType: _nonEmpty(_safeShortText(raw['chart_type']?.toString())),
        xAxis: _nonEmpty(_safeCell(raw['x_axis']?.toString())),
        yAxis: _nonEmpty(_safeCell(raw['y_axis']?.toString())),
        series: series.values,
        approxValues: values.values,
        confidence: _confidence(raw['confidence']),
        fidelity:
            _safeShortText(raw['fidelity']?.toString()) ??
            agentOcrDefaultChartFidelity,
        limitations: _limitationsList(
          raw['limitations'],
          fallback: agentOcrDefaultChartLimitation,
        ),
      ),
      truncated: series.truncated || values.truncated,
    );
  }

  _UiElementParseResult _uiElementsFromJson(
    Object? raw, {
    required int maxElements,
  }) {
    if (raw is! List || maxElements <= 0) {
      return _UiElementParseResult(
        elements: const [],
        truncated: raw is List && raw.isNotEmpty && maxElements <= 0,
      );
    }
    final elements = <AgentUiElementCandidate>[];
    var truncated = raw.length > maxElements;
    var index = 0;
    for (final item in raw.take(maxElements)) {
      index += 1;
      final element = _uiElementFromJson(item, fallbackIndex: index);
      if (element != null) elements.add(element);
    }
    return _UiElementParseResult(elements: elements, truncated: truncated);
  }

  AgentUiElementCandidate? _uiElementFromJson(
    Object? raw, {
    required int fallbackIndex,
  }) {
    if (raw is! Map) return null;
    final id =
        _safeUiId(raw['id']?.toString()) ??
        _safeUiId(raw['element_id']?.toString()) ??
        'e$fallbackIndex';
    final type = _safeUiToken(raw['type']?.toString());
    final label = _nonEmpty(
      _safeShortText(
        raw['label']?.toString() ??
            raw['name']?.toString() ??
            raw['text']?.toString(),
      ),
    );
    final description = _nonEmpty(
      _safeShortText(raw['description']?.toString() ?? raw['role']?.toString()),
    );
    final bounds = _uiBoundsFromJson(
      raw['bounds'] ?? raw['box'] ?? raw['coordinates'],
    );
    if (type == null &&
        label == null &&
        description == null &&
        bounds == null) {
      return null;
    }
    return AgentUiElementCandidate(
      id: id,
      type: type,
      label: label,
      description: description,
      bounds: bounds,
      confidence: _confidence(raw['confidence']),
    );
  }

  _UiIssueParseResult _uiIssuesFromJson(Object? raw, {required int maxIssues}) {
    if (raw is! List || maxIssues <= 0) {
      return _UiIssueParseResult(
        issues: const [],
        truncated: raw is List && raw.isNotEmpty && maxIssues <= 0,
      );
    }
    final issues = <AgentUiIssueCandidate>[];
    var truncated = raw.length > maxIssues;
    var index = 0;
    for (final item in raw.take(maxIssues)) {
      index += 1;
      final issue = _uiIssueFromJson(item, fallbackIndex: index);
      if (issue != null) issues.add(issue);
    }
    return _UiIssueParseResult(issues: issues, truncated: truncated);
  }

  AgentUiIssueCandidate? _uiIssueFromJson(
    Object? raw, {
    required int fallbackIndex,
  }) {
    if (raw is! Map) return null;
    final id = _safeUiId(raw['id']?.toString()) ?? 'i$fallbackIndex';
    final severity = _safeUiSeverity(raw['severity']?.toString());
    final summary = _nonEmpty(
      _safeShortText(
        raw['summary']?.toString() ??
            raw['issue']?.toString() ??
            raw['description']?.toString(),
      ),
    );
    final elementId = _safeUiId(
      raw['element_id']?.toString() ?? raw['elementId']?.toString(),
    );
    final recommendation = _nonEmpty(
      _safeShortText(
        raw['recommendation']?.toString() ?? raw['fix']?.toString(),
      ),
    );
    final bounds = _uiBoundsFromJson(
      raw['bounds'] ?? raw['box'] ?? raw['coordinates'],
    );
    if (severity == null &&
        summary == null &&
        recommendation == null &&
        bounds == null) {
      return null;
    }
    return AgentUiIssueCandidate(
      id: id,
      severity: severity,
      summary: summary,
      elementId: elementId,
      recommendation: recommendation,
      bounds: bounds,
      confidence: _confidence(raw['confidence']),
    );
  }

  AgentUiBounds? _uiBoundsFromJson(Object? raw) {
    Object? rawX;
    Object? rawY;
    Object? rawWidth;
    Object? rawHeight;
    if (raw is Map) {
      rawX = raw['x'] ?? raw['left'];
      rawY = raw['y'] ?? raw['top'];
      rawWidth = raw['width'] ?? raw['w'];
      rawHeight = raw['height'] ?? raw['h'];
      if ((rawWidth == null || rawHeight == null) &&
          raw['right'] != null &&
          raw['bottom'] != null) {
        final x = _normalizedCoordinate(rawX);
        final y = _normalizedCoordinate(rawY);
        final right = _normalizedCoordinate(raw['right']);
        final bottom = _normalizedCoordinate(raw['bottom']);
        if (x == null || y == null || right == null || bottom == null) {
          return null;
        }
        rawWidth = right - x;
        rawHeight = bottom - y;
        rawX = x;
        rawY = y;
      }
    } else if (raw is List && raw.length >= 4) {
      rawX = raw[0];
      rawY = raw[1];
      rawWidth = raw[2];
      rawHeight = raw[3];
    } else {
      return null;
    }

    final x = _normalizedCoordinate(rawX);
    final y = _normalizedCoordinate(rawY);
    final width = _normalizedCoordinate(rawWidth);
    final height = _normalizedCoordinate(rawHeight);
    if (x == null || y == null || width == null || height == null) {
      return null;
    }
    if (width <= 0 || height <= 0) return null;
    if (x + width > 1 || y + height > 1) return null;
    return AgentUiBounds(x: x, y: y, width: width, height: height);
  }

  double? _normalizedCoordinate(Object? raw) {
    final parsed = raw is num
        ? raw.toDouble()
        : double.tryParse(raw?.toString().replaceAll('%', '').trim() ?? '');
    if (parsed == null || parsed.isNaN || parsed.isInfinite) return null;
    final normalized = parsed > 1 && parsed <= 100 ? parsed / 100 : parsed;
    if (normalized < 0 || normalized > 1) return null;
    return normalized;
  }

  AgentUiCoordinateStatus _coordinateStatusFor({
    required List<AgentUiElementCandidate> elements,
    required List<AgentUiIssueCandidate> issues,
  }) {
    final candidateCount = elements.length + issues.length;
    if (candidateCount == 0) return AgentUiCoordinateStatus.unavailable;
    final coordinateCount =
        elements.where((element) => element.bounds != null).length +
        issues.where((issue) => issue.bounds != null).length;
    if (coordinateCount == 0) return AgentUiCoordinateStatus.unavailable;
    if (coordinateCount == candidateCount) {
      return AgentUiCoordinateStatus.available;
    }
    return AgentUiCoordinateStatus.partial;
  }

  String? _safeUiId(String? value) {
    final safe = _safeShortText(value);
    if (safe == null || safe.isEmpty || safe.length > 40) return null;
    if (!RegExp(r'^[A-Za-z0-9_.:-]+$').hasMatch(safe)) return null;
    return safe;
  }

  String? _safeUiToken(String? value) {
    final safe = _safeShortText(
      value,
    )?.toLowerCase().replaceAll(RegExp(r'\s+'), '_');
    if (safe == null || safe.isEmpty || safe.length > 40) return null;
    if (!RegExp(r'^[a-z0-9_.:-]+$').hasMatch(safe)) return null;
    return safe;
  }

  String? _safeUiSeverity(String? value) {
    final token = _safeUiToken(value);
    return switch (token) {
      'low' || 'medium' || 'high' || 'critical' => token,
      _ => null,
    };
  }

  _StringListParseResult _stringList(Object? raw, {required int limit}) {
    if (raw is! List) {
      return const _StringListParseResult(values: [], truncated: false);
    }
    var truncated = raw.length > limit;
    final values = <String>[];
    for (final value in raw.take(limit)) {
      final cell = _clipCell(value?.toString() ?? '');
      values.add(cell.value);
      truncated = truncated || cell.truncated;
    }
    return _StringListParseResult(values: values, truncated: truncated);
  }

  _StringListParseResult _chartSeries(Object? raw, {required int limit}) {
    if (raw is! List || limit <= 0) {
      return _StringListParseResult(
        values: const [],
        truncated: raw is List && raw.isNotEmpty && limit <= 0,
      );
    }
    final values = <String>[];
    var truncated = raw.length > limit;
    for (final item in raw.take(limit)) {
      String? value;
      if (item is Map) {
        value =
            item['name']?.toString() ??
            item['label']?.toString() ??
            item['series']?.toString();
      } else {
        value = item?.toString();
      }
      final safe = _safeCell(value);
      if (safe != null && safe.isNotEmpty) values.add(safe);
    }
    return _StringListParseResult(values: values, truncated: truncated);
  }

  _ApproxValuesParseResult _approxValues(Object? raw, {required int limit}) {
    if (raw is! List || limit <= 0) {
      return _ApproxValuesParseResult(
        values: const [],
        truncated: raw is List && raw.isNotEmpty && limit <= 0,
      );
    }
    final values = <Map<String, dynamic>>[];
    var truncated = raw.length > limit;
    for (final item in raw.take(limit)) {
      final parsed = _approxValue(item);
      if (parsed.isNotEmpty) values.add(parsed);
    }
    return _ApproxValuesParseResult(values: values, truncated: truncated);
  }

  Map<String, dynamic> _approxValue(Object? raw) {
    if (raw is! Map) return const {};
    final value = <String, dynamic>{};
    for (final entry in raw.entries.take(16)) {
      final key = _safeJsonKey(entry.key?.toString());
      if (key == null) continue;
      final safeValue = _safeJsonValue(entry.value, depth: 0);
      if (safeValue != null) value[key] = safeValue;
    }
    return value;
  }

  Object? _safeJsonValue(Object? raw, {required int depth}) {
    if (raw == null || raw is num || raw is bool) return raw;
    if (raw is String) return _safeCell(raw);
    if (raw is List && depth < 2) {
      return raw
          .take(12)
          .map((value) => _safeJsonValue(value, depth: depth + 1))
          .where((value) => value != null)
          .toList(growable: false);
    }
    if (raw is Map && depth < 1) {
      final value = <String, dynamic>{};
      for (final entry in raw.entries.take(12)) {
        final key = _safeJsonKey(entry.key?.toString());
        if (key == null) continue;
        final safeValue = _safeJsonValue(entry.value, depth: depth + 1);
        if (safeValue != null) value[key] = safeValue;
      }
      return value;
    }
    return _safeCell(raw.toString());
  }

  String? _safeJsonKey(String? value) {
    final safe = _safeShortText(value);
    if (safe == null || safe.isEmpty) return null;
    return safe.replaceAll(RegExp(r'\s+'), '_').toLowerCase();
  }

  double? _confidence(Object? raw) {
    if (raw == null) return null;
    final value = raw is num
        ? raw.toDouble()
        : double.tryParse(raw.toString().replaceAll('%', '').trim());
    if (value == null) return null;
    final normalized = value > 1 && value <= 100 ? value / 100 : value;
    if (normalized.isNaN || normalized.isInfinite) return null;
    return normalized.clamp(0, 1).toDouble();
  }

  List<String> _limitationsList(Object? raw, {required String fallback}) {
    final values = <String>[];
    if (raw is List) {
      for (final item in raw.take(8)) {
        final safe = _safeCell(item?.toString());
        if (safe != null && safe.isNotEmpty) values.add(safe);
      }
    } else if (raw is String) {
      final safe = _safeCell(raw);
      if (safe != null && safe.isNotEmpty) values.add(safe);
    }
    return values.isEmpty ? [fallback] : values;
  }

  String? _safeShortText(String? value) {
    final safe = _safeCell(value);
    if (safe == null || safe.isEmpty) return safe;
    const maxChars = 160;
    return safe.length <= maxChars ? safe : safe.substring(0, maxChars);
  }

  String? _nonEmpty(String? value) {
    if (value == null || value.isEmpty) return null;
    return value;
  }

  String? _safeCell(String? value) =>
      value == null ? null : _clipCell(value).value;

  _ClipResult _clipCell(String value) {
    final cleaned = value
        .replaceAll(RegExp(r'[\x00-\x08\x0B\x0C\x0E-\x1F]'), '')
        .trim();
    return _clip(cleaned, 1000);
  }

  _ClipResult _clip(String value, int maxChars) {
    if (value.length <= maxChars) return _ClipResult(value, false);
    return _ClipResult(value.substring(0, maxChars), true);
  }
}

class _ClipResult {
  const _ClipResult(this.value, this.truncated);

  final String value;
  final bool truncated;
}

class _TableParseResult {
  const _TableParseResult({required this.tables, required this.truncated});

  final List<AgentOcrTableCandidate> tables;
  final bool truncated;
}

class _SingleTableParseResult {
  const _SingleTableParseResult({required this.table, required this.truncated});

  final AgentOcrTableCandidate? table;
  final bool truncated;
}

class _ChartParseResult {
  const _ChartParseResult({required this.charts, required this.truncated});

  final List<AgentOcrChartCandidate> charts;
  final bool truncated;
}

class _SingleChartParseResult {
  const _SingleChartParseResult({required this.chart, required this.truncated});

  final AgentOcrChartCandidate? chart;
  final bool truncated;
}

class _UiElementParseResult {
  const _UiElementParseResult({
    required this.elements,
    required this.truncated,
  });

  final List<AgentUiElementCandidate> elements;
  final bool truncated;
}

class _UiIssueParseResult {
  const _UiIssueParseResult({required this.issues, required this.truncated});

  final List<AgentUiIssueCandidate> issues;
  final bool truncated;
}

class _StringListParseResult {
  const _StringListParseResult({required this.values, required this.truncated});

  final List<String> values;
  final bool truncated;
}

class _ApproxValuesParseResult {
  const _ApproxValuesParseResult({
    required this.values,
    required this.truncated,
  });

  final List<Map<String, dynamic>> values;
  final bool truncated;
}
