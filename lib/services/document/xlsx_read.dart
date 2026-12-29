// SPDX-License-Identifier: MIT
part of 'agent_document_service.dart';

AgentWorkbookTableReadResult _officeReadWorkbookTables(
  Uint8List bytes,
  AgentDocumentFormat format,
  _OfficeInflationBudget budget,
  int maxRows,
  int maxColumns,
  int maxCellChars,
) {
  if (format != AgentDocumentFormat.xlsx) {
    return AgentWorkbookTableReadResult(
      format: format,
      supported: false,
      sheets: const [],
      truncated: false,
      error: 'Only XLSX workbooks are supported for workbook table profiling.',
    );
  }
  try {
    return _readXlsxWorkbookTables(
      bytes,
      budget: budget,
      maxRows: maxRows,
      maxColumns: maxColumns,
      maxCellChars: maxCellChars,
    );
  } on FormatException catch (error) {
    return AgentWorkbookTableReadResult(
      format: format,
      supported: false,
      sheets: const [],
      truncated: false,
      error: error.message.isEmpty
          ? 'Workbook could not be profiled.'
          : error.message,
    );
  } catch (_) {
    return AgentWorkbookTableReadResult(
      format: format,
      supported: false,
      sheets: const [],
      truncated: false,
      error: 'Workbook could not be profiled.',
    );
  }
}

AgentDocumentOutline _outlineXlsx(
  List<int> bytes,
  _OfficeInflationBudget budget,
) {
  final archive = _decodeOfficeArchive(bytes, 'XLSX', budget);
  final workbook = _parseOfficeXml(archive, 'xl/workbook.xml', 'XLSX');
  final rels = _workbookRelationshipTargets(archive);
  final sharedStrings = _xlsxSharedStrings(archive);
  final sections = <AgentDocumentSection>[];
  var sheetIndex = 0;
  for (final sheet in _descendants(workbook, 'sheet')) {
    final name = _attr(sheet, 'name') ?? 'Sheet ${sheetIndex + 1}';
    final relId = _relationshipId(sheet);
    final target = relId == null ? null : rels[relId];
    var inspection = _XlsxSheetInspection.empty(name);
    if (target != null && archive.findFile(target) != null) {
      final sheetDoc = _parseOfficeXml(archive, target, 'XLSX');
      inspection = _inspectXlsxSheet(
        archive: archive,
        sheet: sheetDoc,
        sheetName: name,
        sheetPath: target,
        sharedStrings: sharedStrings,
      );
    }
    sections.add(
      AgentDocumentSection(
        id: 'xlsx:sheet:$sheetIndex',
        kind: 'sheet',
        label: name,
        textPreview: _preview(inspection.previewText),
        index: sheetIndex,
        childCount: inspection.nonEmptyCellCount,
        metadata: inspection.toJson(),
      ),
    );
    sheetIndex += 1;
  }
  return AgentDocumentOutline(
    format: AgentDocumentFormat.xlsx,
    supported: true,
    sections: sections.take(_maxOutlineSections).toList(growable: false),
  );
}

const _maxXlsxHeaders = 12;
const _maxXlsxSampleRows = 5;
const _maxXlsxSampleColumns = 12;
const _maxXlsxSampleCellChars = 120;
const _maxXlsxFormulaSamples = 5;
const _maxXlsxFormulaPreviewChars = 120;
const _maxXlsxTables = 10;

class _XlsxCellValue {
  const _XlsxCellValue({
    required this.ref,
    required this.rowIndex,
    required this.columnIndex,
    required this.value,
  });

  final String ref;
  final int rowIndex;
  final int columnIndex;
  final String value;
}

class _XlsxCellPosition {
  const _XlsxCellPosition({required this.rowIndex, required this.columnIndex});

  final int rowIndex;
  final int columnIndex;
}

class _XlsxFormulaSample {
  const _XlsxFormulaSample({
    required this.cellRef,
    required this.formulaPreview,
  });

  final String cellRef;
  final String formulaPreview;

  Map<String, dynamic> toJson() => {
    'cell': cellRef,
    'formula_preview': formulaPreview,
  };
}

class _XlsxFormulaInspection {
  const _XlsxFormulaInspection({
    required this.formulaCount,
    required this.samples,
  });

  final int formulaCount;
  final List<_XlsxFormulaSample> samples;
}

class _XlsxTableMetadata {
  const _XlsxTableMetadata({
    required this.sheetName,
    required this.name,
    required this.range,
  });

  final String sheetName;
  final String name;
  final String range;

  Map<String, dynamic> toJson() => {
    'sheet_name': sheetName,
    if (name.isNotEmpty) 'name': name,
    if (range.isNotEmpty) 'range': range,
  };
}

class _XlsxSheetInspection {
  const _XlsxSheetInspection({
    required this.sheetName,
    required this.dimension,
    required this.nonEmptyCellCount,
    required this.headers,
    required this.sampleRows,
    required this.formulaCount,
    required this.formulaSamples,
    required this.tableCount,
    required this.tables,
    required this.chartCount,
    required this.truncated,
    required this.previewText,
  });

  factory _XlsxSheetInspection.empty(String sheetName) {
    return _XlsxSheetInspection(
      sheetName: sheetName,
      dimension: '',
      nonEmptyCellCount: 0,
      headers: const [],
      sampleRows: const [],
      formulaCount: 0,
      formulaSamples: const [],
      tableCount: 0,
      tables: const [],
      chartCount: 0,
      truncated: false,
      previewText: '',
    );
  }

  final String sheetName;
  final String dimension;
  final int nonEmptyCellCount;
  final List<String> headers;
  final List<List<String>> sampleRows;
  final int formulaCount;
  final List<_XlsxFormulaSample> formulaSamples;
  final int tableCount;
  final List<_XlsxTableMetadata> tables;
  final int chartCount;
  final bool truncated;
  final String previewText;

  Map<String, dynamic> toJson() => {
    'sheet_name': sheetName,
    'dimension': dimension,
    'non_empty_cell_count': nonEmptyCellCount,
    'headers': headers,
    'sample_rows': sampleRows,
    'formula_count': formulaCount,
    'formula_samples': formulaSamples
        .map((sample) => sample.toJson())
        .toList(growable: false),
    'table_count': tableCount,
    'tables': tables.map((table) => table.toJson()).toList(growable: false),
    'chart_count': chartCount,
    'truncated': truncated,
  };
}

Map<String, String> _workbookRelationshipTargets(Archive archive) {
  final rels = _parseOfficeXml(archive, 'xl/_rels/workbook.xml.rels', 'XLSX');
  final targets = <String, String>{};
  for (final relationship in _descendants(rels, 'Relationship')) {
    final id = _attr(relationship, 'Id');
    final target = _attr(relationship, 'Target');
    final targetMode = _attr(relationship, 'TargetMode');
    if (id == null || target == null) continue;
    if (targetMode == 'External') continue;
    targets[id] = _relationshipTargetPath('xl', target);
  }
  return targets;
}

List<String> _xlsxSharedStrings(Archive archive) {
  if (archive.findFile('xl/sharedStrings.xml') == null) return const [];
  final sharedStrings = _parseOfficeXml(
    archive,
    'xl/sharedStrings.xml',
    'XLSX',
  );
  return _descendants(
    sharedStrings,
    'si',
  ).map(_xlsxStringItemText).toList(growable: false);
}

String _xlsxStringItemText(XmlNode node) {
  return _descendants(node, 't').map((element) => element.innerText).join();
}

List<_XlsxCellValue> _xlsxCellValues(
  XmlDocument sheet,
  List<String> sharedStrings,
) => _iterateXlsxCellValues(sheet, sharedStrings).toList(growable: false);

// Comparisons consume cells lazily so the text budget stops shared-string
// expansion without first retaining every cell in a second table allocation.
Iterable<_XlsxCellValue> _iterateXlsxCellValues(
  XmlDocument sheet,
  List<String> sharedStrings,
) sync* {
  var emitted = false;
  var inferredRowIndex = 0;
  for (final row in _descendants(sheet, 'row')) {
    final rowIndex =
        (int.tryParse(_attr(row, 'r') ?? '') ?? inferredRowIndex + 1) - 1;
    var inferredColumnIndex = 0;
    for (final cell in _directChildElements(row, 'c')) {
      final ref = _attr(cell, 'r') ?? '';
      final position = _xlsxCellPosition(ref);
      final columnIndex = position?.columnIndex ?? inferredColumnIndex;
      final text = _xlsxCellText(cell, sharedStrings);
      if (text.trim().isNotEmpty) {
        emitted = true;
        yield _XlsxCellValue(
          ref: ref.isEmpty ? _cellRef(rowIndex, columnIndex) : ref,
          rowIndex: position?.rowIndex ?? rowIndex,
          columnIndex: columnIndex,
          value: text,
        );
      }
      inferredColumnIndex = columnIndex + 1;
    }
    inferredRowIndex = rowIndex + 1;
  }
  if (emitted) return;
  var fallbackColumnIndex = 0;
  for (final cell in _descendants(sheet, 'c')) {
    final ref = _attr(cell, 'r') ?? '';
    final position = _xlsxCellPosition(ref);
    final text = _xlsxCellText(cell, sharedStrings);
    if (text.trim().isNotEmpty) {
      yield _XlsxCellValue(
        ref: ref.isEmpty ? _cellRef(0, fallbackColumnIndex) : ref,
        rowIndex: position?.rowIndex ?? 0,
        columnIndex: position?.columnIndex ?? fallbackColumnIndex,
        value: text,
      );
    }
    fallbackColumnIndex += 1;
  }
}

String _xlsxCellText(XmlElement cell, List<String> sharedStrings) {
  final type = _attr(cell, 't');
  if (type == 'inlineStr') {
    return _xlsxStringItemText(_directChild(cell, 'is') ?? cell);
  }
  final rawValue = _firstDescendant(cell, 'v')?.innerText ?? '';
  if (type == 's') {
    final index = int.tryParse(rawValue.trim());
    if (index == null || index < 0 || index >= sharedStrings.length) {
      return '';
    }
    return sharedStrings[index];
  }
  if (rawValue.isNotEmpty) return rawValue;
  return _xlsxStringItemText(cell);
}

_XlsxSheetInspection _inspectXlsxSheet({
  required Archive archive,
  required XmlDocument sheet,
  required String sheetName,
  required String sheetPath,
  required List<String> sharedStrings,
}) {
  final values = _xlsxCellValues(sheet, sharedStrings);
  final rows = _xlsxRowsByIndex(values);
  var truncated = false;
  void markTruncated() {
    truncated = true;
  }

  final rowIndexes = rows.keys.toList(growable: false)..sort();
  final headers = rowIndexes.isEmpty
      ? const <String>[]
      : _boundedXlsxRow(
          rows[rowIndexes.first]!,
          maxColumns: _maxXlsxHeaders,
          onTruncated: markTruncated,
        );
  final sampleRows = <List<String>>[];
  for (final rowIndex in rowIndexes.skip(1).take(_maxXlsxSampleRows)) {
    sampleRows.add(
      _boundedXlsxRow(
        rows[rowIndex]!,
        maxColumns: _maxXlsxSampleColumns,
        onTruncated: markTruncated,
      ),
    );
  }
  if (rowIndexes.length > _maxXlsxSampleRows + 1) {
    truncated = true;
  }
  final formulas = _inspectXlsxFormulas(sheet, onTruncated: markTruncated);
  final tables = _xlsxTableMetadata(
    archive,
    sheet,
    sheetPath,
    sheetName,
    onTruncated: markTruncated,
  );
  final chartCount = _xlsxChartCount(archive, sheet, sheetPath);

  return _XlsxSheetInspection(
    sheetName: sheetName,
    dimension: _xlsxSheetDimension(sheet, values),
    nonEmptyCellCount: values.length,
    headers: headers,
    sampleRows: sampleRows,
    formulaCount: formulas.formulaCount,
    formulaSamples: formulas.samples,
    tableCount: tables.length,
    tables: tables,
    chartCount: chartCount,
    truncated: truncated,
    previewText: values.take(6).map((entry) => entry.value).join(' | '),
  );
}

AgentWorkbookTableReadResult _readXlsxWorkbookTables(
  List<int> bytes, {
  required _OfficeInflationBudget budget,
  required int maxRows,
  required int maxColumns,
  required int maxCellChars,
}) {
  final archive = _decodeOfficeArchive(bytes, 'XLSX', budget);
  final workbook = _parseOfficeXml(archive, 'xl/workbook.xml', 'XLSX');
  final rels = _workbookRelationshipTargets(archive);
  final sharedStrings = _xlsxSharedStrings(archive);
  final sheets = <AgentWorkbookSheetTable>[];
  var truncated = false;

  void markTruncated() {
    truncated = true;
  }

  var sheetIndex = 0;
  for (final sheet in _descendants(workbook, 'sheet')) {
    if (sheetIndex >= _maxOutlineSections) {
      truncated = true;
      break;
    }
    final name = _attr(sheet, 'name') ?? 'Sheet ${sheetIndex + 1}';
    final relId = _relationshipId(sheet);
    final target = relId == null ? null : rels[relId];
    if (target != null && archive.findFile(target) != null) {
      final sheetDoc = _parseOfficeXml(archive, target, 'XLSX');
      sheets.add(
        _xlsxWorkbookSheetTable(
          sheet: sheetDoc,
          sheetName: name,
          sharedStrings: sharedStrings,
          maxRows: maxRows,
          maxColumns: maxColumns,
          maxCellChars: maxCellChars,
          onTruncated: markTruncated,
        ),
      );
    } else {
      sheets.add(
        AgentWorkbookSheetTable(
          sheetName: name,
          dimension: '',
          rawHeaders: const [],
          rows: const [],
          nonEmptyCellCount: 0,
          truncated: false,
        ),
      );
    }
    sheetIndex += 1;
  }
  return AgentWorkbookTableReadResult(
    format: AgentDocumentFormat.xlsx,
    supported: true,
    sheets: sheets,
    truncated: truncated,
  );
}

AgentWorkbookSheetTable _xlsxWorkbookSheetTable({
  required XmlDocument sheet,
  required String sheetName,
  required List<String> sharedStrings,
  required int maxRows,
  required int maxColumns,
  required int maxCellChars,
  required void Function() onTruncated,
}) {
  var sheetTruncated = false;
  void markSheetTruncated() {
    sheetTruncated = true;
    onTruncated();
  }

  final values = _boundedXlsxCellValues(
    sheet,
    sharedStrings,
    maxRows: maxRows,
    maxColumns: maxColumns,
    maxCellChars: maxCellChars,
    onTruncated: markSheetTruncated,
  );
  final rows = _xlsxRowsByIndex(values);
  final rowIndexes = rows.keys.toList(growable: false)..sort();
  final rawHeaders = rowIndexes.isEmpty
      ? const <String>[]
      : _boundedXlsxProfileRow(
          rows[rowIndexes.first]!,
          maxColumns: maxColumns,
          maxCellChars: maxCellChars,
          onTruncated: markSheetTruncated,
        );
  final rawRows = <List<String>>[];
  for (final rowIndex in rowIndexes.skip(1)) {
    rawRows.add(
      _boundedXlsxProfileRow(
        rows[rowIndex]!,
        maxColumns: maxColumns,
        maxCellChars: maxCellChars,
        onTruncated: markSheetTruncated,
      ),
    );
  }
  return AgentWorkbookSheetTable(
    sheetName: sheetName,
    dimension: _xlsxSheetDimension(sheet, values),
    rawHeaders: rawHeaders,
    rows: rawRows,
    nonEmptyCellCount: values.length,
    truncated: sheetTruncated,
  );
}

_XlsxFormulaInspection _inspectXlsxFormulas(
  XmlDocument sheet, {
  required void Function() onTruncated,
}) {
  final samples = <_XlsxFormulaSample>[];
  final seenCells = Set<XmlElement>.identity();
  var formulaCount = 0;

  void inspectCell(XmlElement cell, int rowIndex, int columnIndex) {
    final formula = _directChild(cell, 'f');
    if (formula == null) return;
    formulaCount += 1;
    if (samples.length >= _maxXlsxFormulaSamples) {
      onTruncated();
      return;
    }
    final rawRef = _attr(cell, 'r')?.trim();
    final cellRef = rawRef == null || rawRef.isEmpty
        ? _cellRef(rowIndex, columnIndex)
        : rawRef;
    samples.add(
      _XlsxFormulaSample(
        cellRef: cellRef,
        formulaPreview: _boundedXlsxFormulaText(
          formula.innerText,
          onTruncated: onTruncated,
        ),
      ),
    );
  }

  var inferredRowIndex = 0;
  for (final row in _descendants(sheet, 'row')) {
    final rowIndex =
        (int.tryParse(_attr(row, 'r') ?? '') ?? inferredRowIndex + 1) - 1;
    var inferredColumnIndex = 0;
    for (final cell in _directChildElements(row, 'c')) {
      seenCells.add(cell);
      final ref = _attr(cell, 'r') ?? '';
      final position = _xlsxCellPosition(ref);
      final columnIndex = position?.columnIndex ?? inferredColumnIndex;
      inspectCell(cell, position?.rowIndex ?? rowIndex, columnIndex);
      inferredColumnIndex = columnIndex + 1;
    }
    inferredRowIndex = rowIndex + 1;
  }

  var fallbackColumnIndex = 0;
  for (final cell in _descendants(sheet, 'c')) {
    if (seenCells.contains(cell)) continue;
    final ref = _attr(cell, 'r') ?? '';
    final position = _xlsxCellPosition(ref);
    inspectCell(
      cell,
      position?.rowIndex ?? 0,
      position?.columnIndex ?? fallbackColumnIndex,
    );
    fallbackColumnIndex += 1;
  }

  return _XlsxFormulaInspection(formulaCount: formulaCount, samples: samples);
}

String _boundedXlsxFormulaText(
  String value, {
  required void Function() onTruncated,
}) {
  final collapsed = value.replaceAll(RegExp(r'\s+'), ' ').trim();
  if (collapsed.length <= _maxXlsxFormulaPreviewChars) return collapsed;
  onTruncated();
  return '${collapsed.substring(0, _maxXlsxFormulaPreviewChars - 3)}...';
}

List<_XlsxTableMetadata> _xlsxTableMetadata(
  Archive archive,
  XmlDocument sheet,
  String sheetPath,
  String sheetName, {
  required void Function() onTruncated,
}) {
  final rels = _optionalOfficeRelationships(
    archive,
    _relationshipsPartPath(sheetPath),
    _packagePartDirectory(sheetPath),
  );
  if (rels.isEmpty) return const [];

  final tablePartIds = <String>{};
  for (final tablePart in _descendants(sheet, 'tablePart')) {
    final id = _relationshipId(tablePart);
    if (id != null && id.isNotEmpty) tablePartIds.add(id);
  }

  final tableTargets = <String>[];
  for (final relationship in rels.values) {
    if (tablePartIds.contains(relationship.id) ||
        _isOfficeRelationshipType(relationship.type, 'table')) {
      tableTargets.add(relationship.target);
    }
  }
  if (tableTargets.isEmpty) return const [];

  final tables = <_XlsxTableMetadata>[];
  final seenTargets = <String>{};
  for (final target in tableTargets) {
    if (!seenTargets.add(target)) continue;
    final tableDoc = _parseOptionalOfficeXml(archive, target);
    final tableElement = tableDoc == null ? null : _xlsxTableElement(tableDoc);
    if (tableElement == null) continue;
    if (tables.length >= _maxXlsxTables) {
      onTruncated();
      break;
    }
    tables.add(
      _XlsxTableMetadata(
        sheetName: sheetName,
        name: _boundedOptionalXlsxMetadataText(
          _attr(tableElement, 'displayName') ?? _attr(tableElement, 'name'),
          onTruncated: onTruncated,
        ),
        range: _boundedOptionalXlsxMetadataText(
          _attr(tableElement, 'ref'),
          onTruncated: onTruncated,
        ),
      ),
    );
  }
  if (seenTargets.length < tableTargets.toSet().length) {
    onTruncated();
  }
  return tables;
}

XmlElement? _xlsxTableElement(XmlDocument tableDoc) {
  return tableDoc.rootElement.name.local == 'table'
      ? tableDoc.rootElement
      : _firstDescendant(tableDoc, 'table');
}

int _xlsxChartCount(Archive archive, XmlDocument sheet, String sheetPath) {
  final rels = _optionalOfficeRelationships(
    archive,
    _relationshipsPartPath(sheetPath),
    _packagePartDirectory(sheetPath),
  );
  if (rels.isEmpty) return 0;

  final drawingIds = <String>{};
  for (final drawing in _descendants(sheet, 'drawing')) {
    final id = _relationshipId(drawing);
    if (id != null && id.isNotEmpty) drawingIds.add(id);
  }

  final drawingTargets = <String>{};
  for (final relationship in rels.values) {
    if (drawingIds.contains(relationship.id) ||
        _isOfficeRelationshipType(relationship.type, 'drawing')) {
      if (archive.findFile(relationship.target) != null) {
        drawingTargets.add(relationship.target);
      }
    }
  }
  if (drawingTargets.isEmpty) return 0;

  final chartTargets = <String>{};
  for (final drawingTarget in drawingTargets) {
    final drawingRels = _optionalOfficeRelationships(
      archive,
      _relationshipsPartPath(drawingTarget),
      _packagePartDirectory(drawingTarget),
    );
    for (final relationship in drawingRels.values) {
      if (!_isOfficeRelationshipType(relationship.type, 'chart')) continue;
      if (archive.findFile(relationship.target) != null) {
        chartTargets.add(relationship.target);
      }
    }
  }
  return chartTargets.length;
}

String _boundedOptionalXlsxMetadataText(
  String? value, {
  required void Function() onTruncated,
}) {
  if (value == null) return '';
  final collapsed = value.replaceAll(RegExp(r'\s+'), ' ').trim();
  if (collapsed.length <= _maxXlsxSampleCellChars) return collapsed;
  onTruncated();
  return '${collapsed.substring(0, _maxXlsxSampleCellChars - 3)}...';
}

Map<int, List<_XlsxCellValue>> _xlsxRowsByIndex(List<_XlsxCellValue> values) {
  final rows = <int, List<_XlsxCellValue>>{};
  for (final value in values) {
    rows.putIfAbsent(value.rowIndex, () => <_XlsxCellValue>[]).add(value);
  }
  for (final cells in rows.values) {
    cells.sort((left, right) => left.columnIndex.compareTo(right.columnIndex));
  }
  return rows;
}

List<String> _boundedXlsxRow(
  List<_XlsxCellValue> cells, {
  required int maxColumns,
  required void Function() onTruncated,
}) {
  if (cells.isEmpty) return const [];
  final byColumn = <int, String>{};
  var maxSeenColumn = 0;
  for (final cell in cells) {
    if (cell.columnIndex > maxSeenColumn) maxSeenColumn = cell.columnIndex;
    if (cell.columnIndex >= maxColumns) {
      onTruncated();
      continue;
    }
    byColumn[cell.columnIndex] = _boundedXlsxCellText(
      cell.value,
      onTruncated: onTruncated,
    );
  }
  final maxReturnedColumn = maxSeenColumn < maxColumns - 1
      ? maxSeenColumn
      : maxColumns - 1;
  final row = [
    for (var column = 0; column <= maxReturnedColumn; column++)
      byColumn[column] ?? '',
  ];
  while (row.isNotEmpty && row.last.isEmpty) {
    row.removeLast();
  }
  return row;
}

List<_XlsxCellValue> _boundedXlsxCellValues(
  XmlDocument sheet,
  List<String> sharedStrings, {
  required int maxRows,
  required int maxColumns,
  required int maxCellChars,
  required void Function() onTruncated,
}) {
  final values = <_XlsxCellValue>[];
  var inferredRowIndex = 0;
  var returnedRows = 0;
  for (final row in _descendants(sheet, 'row')) {
    if (returnedRows >= maxRows) {
      onTruncated();
      break;
    }
    final rowIndex =
        (int.tryParse(_attr(row, 'r') ?? '') ?? inferredRowIndex + 1) - 1;
    var inferredColumnIndex = 0;
    var hasReturnedValue = false;
    for (final cell in _directChildElements(row, 'c')) {
      final ref = _attr(cell, 'r') ?? '';
      final position = _xlsxCellPosition(ref);
      final columnIndex = position?.columnIndex ?? inferredColumnIndex;
      if (columnIndex >= maxColumns) {
        onTruncated();
        inferredColumnIndex = columnIndex + 1;
        continue;
      }
      final text = _boundedXlsxProfileCellText(
        _xlsxCellText(cell, sharedStrings),
        maxCellChars: maxCellChars,
        onTruncated: onTruncated,
      );
      if (text.trim().isNotEmpty) {
        values.add(
          _XlsxCellValue(
            ref: ref.isEmpty ? _cellRef(rowIndex, columnIndex) : ref,
            rowIndex: position?.rowIndex ?? rowIndex,
            columnIndex: columnIndex,
            value: text,
          ),
        );
        hasReturnedValue = true;
      }
      inferredColumnIndex = columnIndex + 1;
    }
    if (hasReturnedValue) returnedRows += 1;
    inferredRowIndex = rowIndex + 1;
  }
  if (values.isNotEmpty) return values;

  var fallbackColumnIndex = 0;
  for (final cell in _descendants(sheet, 'c')) {
    if (fallbackColumnIndex >= maxColumns) {
      onTruncated();
      break;
    }
    final ref = _attr(cell, 'r') ?? '';
    final position = _xlsxCellPosition(ref);
    final text = _boundedXlsxProfileCellText(
      _xlsxCellText(cell, sharedStrings),
      maxCellChars: maxCellChars,
      onTruncated: onTruncated,
    );
    if (text.trim().isNotEmpty) {
      values.add(
        _XlsxCellValue(
          ref: ref.isEmpty ? _cellRef(0, fallbackColumnIndex) : ref,
          rowIndex: position?.rowIndex ?? 0,
          columnIndex: position?.columnIndex ?? fallbackColumnIndex,
          value: text,
        ),
      );
    }
    fallbackColumnIndex += 1;
  }
  return values;
}

List<String> _boundedXlsxProfileRow(
  List<_XlsxCellValue> cells, {
  required int maxColumns,
  required int maxCellChars,
  required void Function() onTruncated,
}) {
  if (cells.isEmpty) return const [];
  final byColumn = <int, String>{};
  var maxSeenColumn = 0;
  for (final cell in cells) {
    if (cell.columnIndex > maxSeenColumn) maxSeenColumn = cell.columnIndex;
    if (cell.columnIndex >= maxColumns) {
      onTruncated();
      continue;
    }
    byColumn[cell.columnIndex] = _boundedXlsxProfileCellText(
      cell.value,
      maxCellChars: maxCellChars,
      onTruncated: onTruncated,
    );
  }
  final maxReturnedColumn = maxSeenColumn < maxColumns - 1
      ? maxSeenColumn
      : maxColumns - 1;
  final row = [
    for (var column = 0; column <= maxReturnedColumn; column++)
      byColumn[column] ?? '',
  ];
  while (row.isNotEmpty && row.last.isEmpty) {
    row.removeLast();
  }
  return row;
}

String _boundedXlsxProfileCellText(
  String value, {
  required int maxCellChars,
  required void Function() onTruncated,
}) {
  final collapsed = value.replaceAll(RegExp(r'\s+'), ' ').trim();
  if (collapsed.length <= maxCellChars) return collapsed;
  onTruncated();
  return collapsed.substring(0, maxCellChars);
}

String _boundedXlsxCellText(
  String value, {
  required void Function() onTruncated,
}) {
  final collapsed = value.replaceAll(RegExp(r'\s+'), ' ').trim();
  if (collapsed.length <= _maxXlsxSampleCellChars) return collapsed;
  onTruncated();
  return '${collapsed.substring(0, _maxXlsxSampleCellChars - 3)}...';
}

String _xlsxSheetDimension(XmlDocument sheet, List<_XlsxCellValue> values) {
  final dimensionElement = _firstDescendant(sheet, 'dimension');
  final dimension = dimensionElement == null
      ? null
      : _attr(dimensionElement, 'ref')?.trim();
  if (dimension != null && dimension.isNotEmpty) return dimension;
  if (values.isEmpty) return '';
  var minRow = values.first.rowIndex;
  var maxRow = values.first.rowIndex;
  var minColumn = values.first.columnIndex;
  var maxColumn = values.first.columnIndex;
  for (final value in values.skip(1)) {
    if (value.rowIndex < minRow) minRow = value.rowIndex;
    if (value.rowIndex > maxRow) maxRow = value.rowIndex;
    if (value.columnIndex < minColumn) minColumn = value.columnIndex;
    if (value.columnIndex > maxColumn) maxColumn = value.columnIndex;
  }
  final start = _cellRef(minRow, minColumn);
  final end = _cellRef(maxRow, maxColumn);
  return start == end ? start : '$start:$end';
}

_XlsxCellPosition? _xlsxCellPosition(String ref) {
  final match = RegExp(r'^([A-Za-z]+)([0-9]+)$').firstMatch(ref);
  if (match == null) return null;
  final rowNumber = int.tryParse(match.group(2)!);
  if (rowNumber == null || rowNumber <= 0) return null;
  var columnIndex = 0;
  for (final codeUnit in match.group(1)!.toUpperCase().codeUnits) {
    if (codeUnit < 65 || codeUnit > 90) return null;
    columnIndex = columnIndex * 26 + (codeUnit - 64);
  }
  return _XlsxCellPosition(
    rowIndex: rowNumber - 1,
    columnIndex: columnIndex - 1,
  );
}

String _xlsxText(Archive archive) {
  final workbook = _parseOfficeXml(archive, 'xl/workbook.xml', 'XLSX');
  if (workbook.rootElement.name.local != 'workbook') {
    throw const FormatException('Document could not be inspected.');
  }
  final rels = _workbookRelationshipTargets(archive);
  final sharedStrings = _xlsxSharedStrings(archive);
  final buffer = _OfficeTextAccumulator();
  var sheetIndex = 0;
  for (final sheet in _descendants(workbook, 'sheet')) {
    final relId = _relationshipId(sheet);
    final target = relId == null ? null : rels[relId];
    if (target == null || archive.findFile(target) == null) {
      throw const FormatException('XLSX sheet relationship not found.');
    }
    final sheetDoc = XmlDocument.parse(_requiredText(archive, target));
    buffer.appendLine('Sheet ${sheetIndex + 1}');
    for (final value in _iterateXlsxCellValues(sheetDoc, sharedStrings)) {
      buffer.appendLine('${value.ref}: ${value.value}');
    }
    sheetIndex += 1;
  }
  return buffer.toString();
}
