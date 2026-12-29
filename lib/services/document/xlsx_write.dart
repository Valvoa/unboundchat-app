// SPDX-License-Identifier: MIT
part of 'agent_document_service.dart';

AgentDocumentRewriteResult _rewriteXlsx(
  List<int> bytes,
  _OfficeInflationBudget budget,
  String selector,
  String replacementText,
) {
  if (!selector.startsWith('xlsx:sheet:')) {
    throw const FormatException(
      'Unsupported XLSX selector. Use xlsx:sheet:<index>.',
    );
  }
  final sheetIndex = _parseSelectorInt(
    selector,
    'xlsx:sheet:',
    invalidMessage: 'Invalid XLSX sheet selector. Use xlsx:sheet:<index>.',
  );
  final rows = _parseDelimitedRows(replacementText);
  if (rows.isEmpty || rows.length > _maxGeneratedRows) {
    throw const FormatException('Replacement table is empty or too large.');
  }
  final archive = _decodeArchive(bytes, budget);
  final workbook = XmlDocument.parse(_requiredText(archive, 'xl/workbook.xml'));
  final rels = _workbookRelationshipTargets(archive);
  final sheets = _descendants(workbook, 'sheet').toList(growable: false);
  if (sheetIndex < 0 || sheetIndex >= sheets.length) {
    throw const FormatException('XLSX sheet selector not found.');
  }
  final relId = _relationshipId(sheets[sheetIndex]);
  final target = relId == null ? null : rels[relId];
  if (target == null) {
    throw const FormatException('XLSX sheet relationship not found.');
  }
  final sheet = XmlDocument.parse(_requiredText(archive, target));
  final worksheet = sheet.rootElement;
  final oldSheetData = _firstDescendant(worksheet, 'sheetData');
  final replacement = _xlsxSheetData(rows);
  if (oldSheetData == null) {
    worksheet.children.add(replacement);
  } else {
    _replaceElement(oldSheetData, replacement);
  }
  _replaceString(archive, target, sheet.toXmlString());
  return AgentDocumentRewriteResult(
    bytes: Uint8List.fromList(_encodeMaterializedArchive(archive)),
    format: AgentDocumentFormat.xlsx,
    mimeType: agentDocumentXlsxMimeType,
    rewrittenSelector: selector,
    replacementCount: rows.length,
  );
}

const _maxGeneratedRows = 5000;

const _maxGeneratedColumns = 80;

class _GeneratedXlsxSheet {
  const _GeneratedXlsxSheet({required this.name, required this.rows});

  final String name;
  final List<List<String>> rows;
}

List<_GeneratedXlsxSheet> _preparedXlsxSheets(List<AgentXlsxSheetSpec> sheets) {
  final used = <String>{};
  final prepared = <_GeneratedXlsxSheet>[];
  for (var i = 0; i < sheets.length; i++) {
    final rows = sheets[i].rows;
    if (rows.length > _maxGeneratedRows) {
      throw const FormatException('Too many spreadsheet rows.');
    }
    final baseName = _sanitizeXlsxSheetName(
      sheets[i].sheetName,
      fallbackIndex: i + 1,
    );
    prepared.add(
      _GeneratedXlsxSheet(
        name: _uniqueXlsxSheetName(baseName, used),
        rows: rows,
      ),
    );
  }
  return prepared;
}

String _sanitizeXlsxSheetName(String value, {required int fallbackIndex}) {
  var name = value
      .replaceAll(RegExp(r'[\[\]\*:/\\?]'), ' ')
      .replaceAll(RegExp(r'[\x00-\x1F\x7F]'), ' ')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
  while (name.startsWith("'")) {
    name = name.substring(1).trimLeft();
  }
  while (name.endsWith("'")) {
    name = name.substring(0, name.length - 1).trimRight();
  }
  if (name.isEmpty) name = 'Sheet$fallbackIndex';
  if (name.length > 31) {
    name = name.substring(0, 31).trimRight();
  }
  return name.isEmpty ? 'Sheet$fallbackIndex' : name;
}

String _uniqueXlsxSheetName(String baseName, Set<String> usedLowercaseNames) {
  var candidate = baseName;
  var suffixNumber = 2;
  while (!usedLowercaseNames.add(candidate.toLowerCase())) {
    final suffix = ' ($suffixNumber)';
    final maxBaseLength = 31 - suffix.length;
    var prefix = baseName.length > maxBaseLength
        ? baseName.substring(0, maxBaseLength).trimRight()
        : baseName;
    if (prefix.isEmpty) prefix = 'Sheet';
    candidate = '$prefix$suffix';
    suffixNumber += 1;
  }
  return candidate;
}

int _xlsxGeneratedColumnCount(List<List<String>> rows) {
  var columns = 0;
  for (final row in rows) {
    final rowColumns = row.length > _maxGeneratedColumns
        ? _maxGeneratedColumns
        : row.length;
    if (rowColumns > columns) columns = rowColumns;
  }
  return columns;
}

String _xlsxGeneratedDimension(List<List<String>> rows) {
  final columnCount = _xlsxGeneratedColumnCount(rows);
  if (rows.isEmpty || columnCount == 0) return 'A1';
  final end = _cellRef(rows.length - 1, columnCount - 1);
  return end == 'A1' ? 'A1' : 'A1:$end';
}

bool _xlsxHasHeaderRow(List<List<String>> rows) {
  return rows.isNotEmpty && _xlsxGeneratedColumnCount([rows.first]) > 0;
}

List<int> _xlsxColumnWidths(List<List<String>> rows) {
  final columnCount = _xlsxGeneratedColumnCount(rows);
  if (columnCount == 0) return const [];
  final widths = List<int>.filled(columnCount, 8);
  for (final row in rows) {
    for (
      var c = 0;
      c < row.length && c < widths.length && c < _maxGeneratedColumns;
      c++
    ) {
      final width = row[c].replaceAll(RegExp(r'\s+'), ' ').trim().length + 2;
      if (width > widths[c]) widths[c] = width > 40 ? 40 : width;
    }
  }
  return widths;
}

XmlElement _xlsxSheetData(List<List<String>> rows, {bool styleHeader = false}) {
  return _xmlElement(
    'sheetData',
    children: [
      for (var r = 0; r < rows.length; r++)
        _xmlElement(
          'row',
          attributes: [_xmlAttr('r', '${r + 1}')],
          children: [
            for (
              var c = 0;
              c < rows[r].length.clamp(0, _maxGeneratedColumns);
              c++
            )
              _xlsxInlineCell(
                _cellRef(r, c),
                rows[r][c],
                styleIndex: styleHeader && r == 0 ? 1 : null,
              ),
          ],
        ),
    ],
  );
}

XmlElement _xlsxInlineCell(String ref, String value, {int? styleIndex}) {
  return _xmlElement(
    'c',
    attributes: [
      _xmlAttr('r', ref),
      _xmlAttr('t', 'inlineStr'),
      if (styleIndex != null) _xmlAttr('s', '$styleIndex'),
    ],
    children: [
      _xmlElement(
        'is',
        children: [
          _xmlElement(
            't',
            attributes: [_xmlAttr('xml:space', 'preserve')],
            children: [XmlText(value)],
          ),
        ],
      ),
    ],
  );
}

String _cellRef(int rowIndex, int columnIndex) {
  var index = columnIndex + 1;
  final chars = <int>[];
  while (index > 0) {
    index -= 1;
    chars.insert(0, 65 + (index % 26));
    index ~/= 26;
  }
  return '${String.fromCharCodes(chars)}${rowIndex + 1}';
}

List<List<String>> _parseDelimitedRows(String text) {
  final rows = <List<String>>[];
  var row = <String>[];
  var cell = StringBuffer();
  var quoted = false;
  var recordStarted = false;
  var closedQuote = false;
  // Choose once, from the first record outside quoted cells. Tabs in quoted
  // values are literal content rather than a different table format.
  var delimiter = ',';
  var inQuote = false;
  for (var i = 0; i < text.length; i++) {
    final char = text[i];
    if (char == '"') inQuote = !inQuote;
    if (!inQuote && (char == '\n' || char == '\r')) break;
    if (!inQuote && char == '\t') delimiter = '\t';
  }
  void finishCell() {
    row.add(cell.toString());
    cell = StringBuffer();
    closedQuote = false;
    if (row.length > _maxGeneratedColumns) {
      throw const FormatException('Replacement table is empty or too large.');
    }
  }

  void finishRow() {
    finishCell();
    if (recordStarted) rows.add(row);
    recordStarted = false;
    row = <String>[];
    if (rows.length > _maxGeneratedRows) {
      throw const FormatException('Replacement table is empty or too large.');
    }
  }

  for (var i = 0; i < text.length; i++) {
    final char = text[i];
    if (quoted || (char != '\n' && char != '\r')) recordStarted = true;
    if (quoted) {
      if (char == '"') {
        if (i + 1 < text.length && text[i + 1] == '"') {
          cell.write('"');
          i++;
        } else {
          quoted = false;
          closedQuote = true;
        }
      } else {
        cell.write(char);
      }
    } else if (char == delimiter) {
      finishCell();
    } else if (char == '\n' || char == '\r') {
      finishRow();
      if (char == '\r' && i + 1 < text.length && text[i + 1] == '\n') i++;
    } else if (char == '"' && cell.isEmpty && !closedQuote) {
      quoted = true;
    } else if (closedQuote || char == '"') {
      throw const FormatException('Replacement table is empty or too large.');
    } else {
      cell.write(char);
    }
  }
  if (quoted) {
    throw const FormatException('Replacement table is empty or too large.');
  }
  if (recordStarted) finishRow();
  return rows;
}

String _xlsxWorkbookXml(List<_GeneratedXlsxSheet> sheets) {
  final document = XmlDocument([
    XmlProcessing('xml', 'version="1.0" encoding="UTF-8" standalone="yes"'),
    _xmlElement(
      'workbook',
      attributes: [
        _xmlAttr(
          'xmlns',
          'http://schemas.openxmlformats.org/spreadsheetml/2006/main',
        ),
        _xmlAttr(
          'xmlns:r',
          'http://schemas.openxmlformats.org/officeDocument/2006/relationships',
        ),
      ],
      children: [
        _xmlElement(
          'sheets',
          children: [
            for (var i = 0; i < sheets.length; i++)
              _xmlElement(
                'sheet',
                attributes: [
                  _xmlAttr('name', sheets[i].name),
                  _xmlAttr('sheetId', '${i + 1}'),
                  _xmlAttr('r:id', 'rId${i + 1}'),
                ],
              ),
          ],
        ),
      ],
    ),
  ]);
  return document.toXmlString();
}

String _xlsxSheetXml(List<List<String>> rows, {bool formatted = false}) {
  final hasHeader = formatted && _xlsxHasHeaderRow(rows);
  final columnWidths = formatted ? _xlsxColumnWidths(rows) : const <int>[];
  final dimension = formatted ? _xlsxGeneratedDimension(rows) : null;
  final document = XmlDocument([
    XmlProcessing('xml', 'version="1.0" encoding="UTF-8" standalone="yes"'),
    _xmlElement(
      'worksheet',
      attributes: [
        _xmlAttr(
          'xmlns',
          'http://schemas.openxmlformats.org/spreadsheetml/2006/main',
        ),
      ],
      children: [
        if (dimension != null)
          _xmlElement('dimension', attributes: [_xmlAttr('ref', dimension)]),
        if (hasHeader)
          _xmlElement(
            'sheetViews',
            children: [
              _xmlElement(
                'sheetView',
                attributes: [_xmlAttr('workbookViewId', '0')],
                children: [
                  _xmlElement(
                    'pane',
                    attributes: [
                      _xmlAttr('ySplit', '1'),
                      _xmlAttr('topLeftCell', 'A2'),
                      _xmlAttr('activePane', 'bottomLeft'),
                      _xmlAttr('state', 'frozen'),
                    ],
                  ),
                  _xmlElement(
                    'selection',
                    attributes: [_xmlAttr('pane', 'bottomLeft')],
                  ),
                ],
              ),
            ],
          ),
        if (columnWidths.isNotEmpty)
          _xmlElement(
            'cols',
            children: [
              for (var i = 0; i < columnWidths.length; i++)
                _xmlElement(
                  'col',
                  attributes: [
                    _xmlAttr('min', '${i + 1}'),
                    _xmlAttr('max', '${i + 1}'),
                    _xmlAttr('width', '${columnWidths[i]}'),
                    _xmlAttr('customWidth', '1'),
                  ],
                ),
            ],
          ),
        _xlsxSheetData(rows, styleHeader: hasHeader),
        if (hasHeader)
          _xmlElement('autoFilter', attributes: [_xmlAttr('ref', dimension!)]),
      ],
    ),
  ]);
  return document.toXmlString();
}

String _xlsxWorkbookRels(int sheetCount) {
  final relationships = _xmlElement(
    'Relationships',
    attributes: [
      _xmlAttr(
        'xmlns',
        'http://schemas.openxmlformats.org/package/2006/relationships',
      ),
    ],
    children: [
      for (var i = 0; i < sheetCount; i++)
        _xmlElement(
          'Relationship',
          attributes: [
            _xmlAttr('Id', 'rId${i + 1}'),
            _xmlAttr(
              'Type',
              'http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet',
            ),
            _xmlAttr('Target', 'worksheets/sheet${i + 1}.xml'),
          ],
        ),
      _xmlElement(
        'Relationship',
        attributes: [
          _xmlAttr('Id', 'rId${sheetCount + 1}'),
          _xmlAttr(
            'Type',
            'http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles',
          ),
          _xmlAttr('Target', 'styles.xml'),
        ],
      ),
    ],
  );
  return XmlDocument([
    XmlProcessing('xml', 'version="1.0" encoding="UTF-8" standalone="yes"'),
    relationships,
  ]).toXmlString();
}

String _xlsxContentTypes(List<_GeneratedXlsxSheet> sheets) {
  final types = _xmlElement(
    'Types',
    attributes: [
      _xmlAttr(
        'xmlns',
        'http://schemas.openxmlformats.org/package/2006/content-types',
      ),
    ],
    children: [
      _xmlElement(
        'Default',
        attributes: [
          _xmlAttr('Extension', 'rels'),
          _xmlAttr(
            'ContentType',
            'application/vnd.openxmlformats-package.relationships+xml',
          ),
        ],
      ),
      _xmlElement(
        'Default',
        attributes: [
          _xmlAttr('Extension', 'xml'),
          _xmlAttr('ContentType', 'application/xml'),
        ],
      ),
      _xmlElement(
        'Override',
        attributes: [
          _xmlAttr('PartName', '/xl/workbook.xml'),
          _xmlAttr(
            'ContentType',
            'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml',
          ),
        ],
      ),
      _xmlElement(
        'Override',
        attributes: [
          _xmlAttr('PartName', '/xl/styles.xml'),
          _xmlAttr(
            'ContentType',
            'application/vnd.openxmlformats-officedocument.spreadsheetml.styles+xml',
          ),
        ],
      ),
      for (var i = 0; i < sheets.length; i++)
        _xmlElement(
          'Override',
          attributes: [
            _xmlAttr('PartName', '/xl/worksheets/sheet${i + 1}.xml'),
            _xmlAttr(
              'ContentType',
              'application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml',
            ),
          ],
        ),
    ],
  );
  return XmlDocument([
    XmlProcessing('xml', 'version="1.0" encoding="UTF-8" standalone="yes"'),
    types,
  ]).toXmlString();
}

String _xlsxStylesXml() {
  final styleSheet = _xmlElement(
    'styleSheet',
    attributes: [
      _xmlAttr(
        'xmlns',
        'http://schemas.openxmlformats.org/spreadsheetml/2006/main',
      ),
    ],
    children: [
      _xmlElement(
        'fonts',
        attributes: [_xmlAttr('count', '2')],
        children: [
          _xmlElement(
            'font',
            children: [
              _xmlElement('sz', attributes: [_xmlAttr('val', '11')]),
              _xmlElement('color', attributes: [_xmlAttr('theme', '1')]),
              _xmlElement('name', attributes: [_xmlAttr('val', 'Calibri')]),
              _xmlElement('family', attributes: [_xmlAttr('val', '2')]),
            ],
          ),
          _xmlElement(
            'font',
            children: [
              _xmlElement('b'),
              _xmlElement('sz', attributes: [_xmlAttr('val', '11')]),
              _xmlElement('color', attributes: [_xmlAttr('theme', '1')]),
              _xmlElement('name', attributes: [_xmlAttr('val', 'Calibri')]),
              _xmlElement('family', attributes: [_xmlAttr('val', '2')]),
            ],
          ),
        ],
      ),
      _xmlElement(
        'fills',
        attributes: [_xmlAttr('count', '3')],
        children: [
          _xmlElement(
            'fill',
            children: [
              _xmlElement(
                'patternFill',
                attributes: [_xmlAttr('patternType', 'none')],
              ),
            ],
          ),
          _xmlElement(
            'fill',
            children: [
              _xmlElement(
                'patternFill',
                attributes: [_xmlAttr('patternType', 'gray125')],
              ),
            ],
          ),
          _xmlElement(
            'fill',
            children: [
              _xmlElement(
                'patternFill',
                attributes: [_xmlAttr('patternType', 'solid')],
                children: [
                  _xmlElement(
                    'fgColor',
                    attributes: [_xmlAttr('rgb', 'FFD9EAF7')],
                  ),
                  _xmlElement(
                    'bgColor',
                    attributes: [_xmlAttr('indexed', '64')],
                  ),
                ],
              ),
            ],
          ),
        ],
      ),
      _xmlElement(
        'borders',
        attributes: [_xmlAttr('count', '1')],
        children: [
          _xmlElement(
            'border',
            children: [
              _xmlElement('left'),
              _xmlElement('right'),
              _xmlElement('top'),
              _xmlElement('bottom'),
              _xmlElement('diagonal'),
            ],
          ),
        ],
      ),
      _xmlElement(
        'cellStyleXfs',
        attributes: [_xmlAttr('count', '1')],
        children: [
          _xmlElement(
            'xf',
            attributes: [
              _xmlAttr('numFmtId', '0'),
              _xmlAttr('fontId', '0'),
              _xmlAttr('fillId', '0'),
              _xmlAttr('borderId', '0'),
            ],
          ),
        ],
      ),
      _xmlElement(
        'cellXfs',
        attributes: [_xmlAttr('count', '2')],
        children: [
          _xmlElement(
            'xf',
            attributes: [
              _xmlAttr('numFmtId', '0'),
              _xmlAttr('fontId', '0'),
              _xmlAttr('fillId', '0'),
              _xmlAttr('borderId', '0'),
              _xmlAttr('xfId', '0'),
            ],
          ),
          _xmlElement(
            'xf',
            attributes: [
              _xmlAttr('numFmtId', '0'),
              _xmlAttr('fontId', '1'),
              _xmlAttr('fillId', '2'),
              _xmlAttr('borderId', '0'),
              _xmlAttr('xfId', '0'),
              _xmlAttr('applyFont', '1'),
              _xmlAttr('applyFill', '1'),
            ],
          ),
        ],
      ),
      _xmlElement(
        'cellStyles',
        attributes: [_xmlAttr('count', '1')],
        children: [
          _xmlElement(
            'cellStyle',
            attributes: [
              _xmlAttr('name', 'Normal'),
              _xmlAttr('xfId', '0'),
              _xmlAttr('builtinId', '0'),
            ],
          ),
        ],
      ),
      _xmlElement('dxfs', attributes: [_xmlAttr('count', '0')]),
      _xmlElement(
        'tableStyles',
        attributes: [
          _xmlAttr('count', '0'),
          _xmlAttr('defaultTableStyle', 'TableStyleMedium2'),
          _xmlAttr('defaultPivotStyle', 'PivotStyleLight16'),
        ],
      ),
    ],
  );
  return XmlDocument([
    XmlProcessing('xml', 'version="1.0" encoding="UTF-8" standalone="yes"'),
    styleSheet,
  ]).toXmlString();
}

const _xlsxRootRels =
    '<?xml version="1.0" encoding="UTF-8" standalone="yes"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/></Relationships>';
