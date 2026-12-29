// SPDX-License-Identifier: MIT
part of 'agent_document_service.dart';

AgentDocumentOutline _outlineDocx(
  List<int> bytes,
  _OfficeInflationBudget budget,
) {
  final archive = _decodeOfficeArchive(bytes, 'DOCX', budget);
  final document = _parseOfficeXml(archive, 'word/document.xml', 'DOCX');
  final body = _firstDescendant(document, 'body');
  if (body == null) {
    throw const FormatException(
      'Malformed DOCX document: word/document.xml has no body.',
    );
  }
  final paragraphs = _docxParagraphs(body);
  final sections = <AgentDocumentSection>[];
  final headings = _docxHeadings(paragraphs);
  final headingIndexes = {
    for (var h = 0; h < headings.length; h++) headings[h].paragraphIndex: h,
  };
  for (var i = 0; i < paragraphs.length; i++) {
    final text = _paragraphText(paragraphs[i]).trim();
    if (text.isEmpty) continue;
    final headingLevel = _docxHeadingLevel(paragraphs[i]);
    if (headingLevel != null) {
      final headingIndex = headingIndexes[i]!;
      sections.add(
        AgentDocumentSection(
          id: 'docx:section:$headingIndex',
          kind: 'heading_section',
          label: text,
          textPreview: _preview(text),
          index: headingIndex,
          childCount: _docxSectionEnd(paragraphs, i, headingLevel) - i - 1,
        ),
      );
    } else if (sections.length < _maxParagraphSections) {
      sections.add(
        AgentDocumentSection(
          id: 'docx:p:$i',
          kind: 'paragraph',
          label: 'Paragraph ${i + 1}',
          textPreview: _preview(text),
          index: i,
        ),
      );
    }
  }
  return AgentDocumentOutline(
    format: AgentDocumentFormat.docx,
    supported: true,
    sections: sections.take(_maxOutlineSections).toList(growable: false),
  );
}

AgentDocumentRewriteResult _rewriteDocx(
  List<int> bytes,
  _OfficeInflationBudget budget,
  String selector,
  String replacementText,
) {
  final archive = _decodeOfficeArchive(bytes, 'DOCX', budget);
  final document = _parseOfficeXml(archive, 'word/document.xml', 'DOCX');
  final body = _firstDescendant(document, 'body');
  if (body == null) {
    throw const FormatException(
      'Malformed DOCX document: word/document.xml has no body.',
    );
  }
  final paragraphs = _docxParagraphs(body);
  if (selector.startsWith('docx:p:')) {
    final index = _parseSelectorInt(
      selector,
      'docx:p:',
      invalidMessage: 'Invalid DOCX paragraph selector. Use docx:p:<index>.',
    );
    if (index < 0 || index >= paragraphs.length) {
      throw const FormatException('DOCX paragraph selector not found.');
    }
    final replacement = _docxReplacementParagraphs(
      replacementText,
      templates: [paragraphs[index]],
    );
    _replaceBodyElements(
      body,
      paragraphs[index],
      paragraphs[index],
      replacement,
    );
    _replaceString(archive, 'word/document.xml', document.toXmlString());
    return AgentDocumentRewriteResult(
      bytes: Uint8List.fromList(_encodeMaterializedArchive(archive)),
      format: AgentDocumentFormat.docx,
      mimeType: agentDocumentDocxMimeType,
      rewrittenSelector: selector,
      replacementCount: replacement.length,
    );
  }
  if (selector.startsWith('docx:section:')) {
    final headingSelector = _parseSelectorInt(
      selector,
      'docx:section:',
      invalidMessage:
          'Invalid DOCX section selector. Use docx:section:<index>.',
    );
    final headings = _docxHeadings(paragraphs);
    if (headingSelector < 0 || headingSelector >= headings.length) {
      throw const FormatException('DOCX section selector not found.');
    }
    final heading = headings[headingSelector];
    final start = heading.paragraphIndex + 1;
    final end = _docxSectionEnd(
      paragraphs,
      heading.paragraphIndex,
      heading.level,
    );
    final templates = start < end
        ? paragraphs.sublist(start, end)
        : [paragraphs[heading.paragraphIndex]];
    final replacement = _docxReplacementParagraphs(
      replacementText,
      templates: templates,
    );
    if (start < end) {
      _replaceBodyElements(
        body,
        paragraphs[start],
        paragraphs[end - 1],
        replacement,
      );
    } else {
      _insertBodyElementsAfter(
        body,
        paragraphs[heading.paragraphIndex],
        replacement,
      );
    }
    _replaceString(archive, 'word/document.xml', document.toXmlString());
    return AgentDocumentRewriteResult(
      bytes: Uint8List.fromList(_encodeMaterializedArchive(archive)),
      format: AgentDocumentFormat.docx,
      mimeType: agentDocumentDocxMimeType,
      rewrittenSelector: selector,
      replacementCount: replacement.length,
    );
  }
  throw const FormatException(
    'Unsupported DOCX selector. Use docx:p:<index> or docx:section:<index>.',
  );
}

const _maxParagraphSections = 80;

List<_DocxHeading> _docxHeadings(List<XmlElement> paragraphs) => [
  for (var i = 0; i < paragraphs.length; i++)
    if (_docxHeadingLevel(paragraphs[i]) case final int level)
      if (_paragraphText(paragraphs[i]).trim().isNotEmpty)
        _DocxHeading(paragraphIndex: i, level: level),
];

class _DocxHeading {
  const _DocxHeading({required this.paragraphIndex, required this.level});

  final int paragraphIndex;
  final int level;
}

void _replaceBodyElements(
  XmlElement body,
  XmlElement first,
  XmlElement last,
  List<XmlElement> replacement,
) {
  final start = body.children.indexWhere((node) => identical(node, first));
  final end = body.children.indexWhere((node) => identical(node, last));
  if (start < 0 || end < start) {
    throw const FormatException('DOCX body range not found.');
  }
  body.children.replaceRange(start, end + 1, replacement);
}

void _insertBodyElementsAfter(
  XmlElement body,
  XmlElement anchor,
  List<XmlElement> replacement,
) {
  final index = body.children.indexWhere((node) => identical(node, anchor));
  if (index < 0) throw const FormatException('DOCX body anchor not found.');
  body.children.insertAll(index + 1, replacement);
}

List<XmlElement> _docxParagraphs(XmlElement body) {
  return body.childElements
      .where((element) => element.name.local == 'p')
      .toList(growable: false);
}

String _paragraphText(XmlElement paragraph) {
  return _descendants(
    paragraph,
    't',
  ).map((element) => element.innerText).join();
}

int? _docxHeadingLevel(XmlElement paragraph) {
  final pPr = _directChild(paragraph, 'pPr');
  final pStyle = pPr == null ? null : _directChild(pPr, 'pStyle');
  final style = pStyle == null ? null : _attr(pStyle, 'val');
  if (style != null) {
    final match = RegExp(
      r'heading\s*([1-9])',
      caseSensitive: false,
    ).firstMatch(style);
    if (match != null) return int.tryParse(match.group(1) ?? '');
    final compact = RegExp(r'Heading([1-9])').firstMatch(style);
    if (compact != null) return int.tryParse(compact.group(1) ?? '');
  }
  final outline = pPr == null ? null : _firstDescendant(pPr, 'outlineLvl');
  final raw = outline == null ? null : _attr(outline, 'val');
  final parsed = int.tryParse(raw ?? '');
  return parsed == null ? null : parsed + 1;
}

int _docxSectionEnd(
  List<XmlElement> paragraphs,
  int headingParagraphIndex,
  int headingLevel,
) {
  for (var i = headingParagraphIndex + 1; i < paragraphs.length; i++) {
    final level = _docxHeadingLevel(paragraphs[i]);
    if (level != null && level <= headingLevel) return i;
  }
  return paragraphs.length;
}

List<XmlElement> _docxReplacementParagraphs(
  String replacementText, {
  required List<XmlElement> templates,
}) {
  final lines = _paragraphLines(replacementText);
  return [
    for (var i = 0; i < lines.length; i++)
      _docxReplacementParagraph(
        lines[i],
        templates[i < templates.length ? i : templates.length - 1],
      ),
  ];
}

XmlElement _docxReplacementParagraph(String line, XmlElement template) {
  final paragraph = template.copy();
  final textElements = _descendants(paragraph, 't').toList(growable: false);
  if (textElements.isNotEmpty) {
    _replaceTextElementValues(textElements, line, preserveXmlSpace: true);
    return paragraph;
  }
  final run = _firstDescendant(paragraph, 'r');
  final rPr = run == null ? null : _directChild(run, 'rPr');
  final newRun = _xmlElement(
    'w:r',
    children: [
      if (rPr != null) rPr.copy(),
      _xmlElement(
        'w:t',
        attributes: [_xmlAttr('xml:space', 'preserve')],
        children: [XmlText(line)],
      ),
    ],
  );
  final pPr = _directChild(paragraph, 'pPr');
  final insertIndex = pPr == null
      ? 0
      : paragraph.children.indexWhere((node) => identical(node, pPr)) + 1;
  paragraph.children.insert(insertIndex, newRun);
  return paragraph;
}

String _docxText(Archive archive) {
  final doc = _parseOfficeXml(archive, 'word/document.xml', 'DOCX');
  final body = _firstDescendant(doc, 'body');
  if (doc.rootElement.name.local != 'document' || body == null) {
    throw const FormatException(
      'Malformed DOCX document: word/document.xml has no body.',
    );
  }
  final buffer = StringBuffer();
  var length = 0;
  for (final paragraph in _docxParagraphs(body)) {
    final text = _paragraphText(paragraph);
    if (text.trim().isEmpty) continue;
    final separator = buffer.isEmpty ? 0 : 1;
    length += text.length + separator;
    if (length > agentOfficeTextUtf16Units) throw _officeExpansionRejection;
    if (separator != 0) buffer.writeln();
    buffer.write(text);
  }
  return buffer.toString();
}

String _docxDocumentXml(String content) {
  final paragraphs = _paragraphLines(content);
  final body = _xmlElement(
    'w:body',
    children: [
      for (final paragraph in paragraphs)
        _xmlElement(
          'w:p',
          children: [
            _xmlElement(
              'w:r',
              children: [
                _xmlElement(
                  'w:t',
                  attributes: [_xmlAttr('xml:space', 'preserve')],
                  children: [XmlText(paragraph)],
                ),
              ],
            ),
          ],
        ),
      _xmlElement(
        'w:sectPr',
        children: [
          _xmlElement(
            'w:pgSz',
            attributes: [_xmlAttr('w:w', '12240'), _xmlAttr('w:h', '15840')],
          ),
          _xmlElement(
            'w:pgMar',
            attributes: [
              _xmlAttr('w:top', '1440'),
              _xmlAttr('w:right', '1440'),
              _xmlAttr('w:bottom', '1440'),
              _xmlAttr('w:left', '1440'),
            ],
          ),
        ],
      ),
    ],
  );
  final document = XmlDocument([
    XmlProcessing('xml', 'version="1.0" encoding="UTF-8" standalone="yes"'),
    _xmlElement(
      'w:document',
      attributes: [
        _xmlAttr(
          'xmlns:w',
          'http://schemas.openxmlformats.org/wordprocessingml/2006/main',
        ),
      ],
      children: [body],
    ),
  ]);
  return document.toXmlString();
}

const _docxContentTypes =
    '<?xml version="1.0" encoding="UTF-8" standalone="yes"?><Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"><Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/><Default Extension="xml" ContentType="application/xml"/><Override PartName="/word/document.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"/></Types>';

const _docxRootRels =
    '<?xml version="1.0" encoding="UTF-8" standalone="yes"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="word/document.xml"/></Relationships>';
