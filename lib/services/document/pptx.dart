// SPDX-License-Identifier: MIT
part of 'agent_document_service.dart';

AgentDocumentOutline _outlinePptx(
  List<int> bytes,
  _OfficeInflationBudget budget,
) {
  final archive = _decodeOfficeArchive(bytes, 'PPTX', budget);
  final slideTargets = _presentationSlideTargets(archive);
  final sections = <AgentDocumentSection>[];
  for (var slideIndex = 0; slideIndex < slideTargets.length; slideIndex++) {
    final target = slideTargets[slideIndex];
    final slide = _parseOfficeXml(archive, target, 'PPTX');
    final shapes = _pptxTextShapes(slide);
    sections.add(
      AgentDocumentSection(
        id: 'pptx:slide:$slideIndex',
        kind: 'slide',
        label: 'Slide ${slideIndex + 1}',
        textPreview: _preview(
          shapes.map(_shapeText).where((value) => value.isNotEmpty).join(' / '),
        ),
        index: slideIndex,
        childCount: shapes.length,
      ),
    );
    for (var shapeIndex = 0; shapeIndex < shapes.length; shapeIndex++) {
      final text = _shapeText(shapes[shapeIndex]).trim();
      if (text.isEmpty) continue;
      sections.add(
        AgentDocumentSection(
          id: 'pptx:shape:$slideIndex:$shapeIndex',
          kind: 'shape',
          label: 'Slide ${slideIndex + 1} shape ${shapeIndex + 1}',
          textPreview: _preview(text),
          index: shapeIndex,
        ),
      );
    }
  }
  return AgentDocumentOutline(
    format: AgentDocumentFormat.pptx,
    supported: true,
    sections: sections.take(_maxOutlineSections).toList(growable: false),
  );
}

AgentDocumentRewriteResult _rewritePptx(
  List<int> bytes,
  _OfficeInflationBudget budget,
  String selector,
  String replacementText,
) {
  final archive = _decodeOfficeArchive(bytes, 'PPTX', budget);
  final slideTargets = _presentationSlideTargets(archive);
  if (selector.startsWith('pptx:slide:')) {
    final slideIndex = _parseSelectorInt(
      selector,
      'pptx:slide:',
      invalidMessage: 'Invalid PPTX slide selector. Use pptx:slide:<index>.',
    );
    if (slideIndex < 0 || slideIndex >= slideTargets.length) {
      throw const FormatException('PPTX slide selector not found.');
    }
    final target = slideTargets[slideIndex];
    final slide = _parseOfficeXml(archive, target, 'PPTX');
    final shapes = _pptxTextShapes(slide);
    if (shapes.isEmpty) {
      throw const FormatException('PPTX slide has no editable text shapes.');
    }
    final lines = _paragraphLines(replacementText);
    var cursor = 0;
    var replacementCount = 0;
    for (var i = 0; i < shapes.length; i++) {
      final txBody = _firstDescendant(shapes[i], 'txBody');
      if (txBody == null) continue;
      final paragraphCount = _directChildElements(txBody, 'p').length;
      final take = _pptxSlideLineCountForShape(
        remainingLines: lines.length - cursor,
        remainingShapes: shapes.length - i - 1,
        oldParagraphCount: paragraphCount,
        isLastShape: i == shapes.length - 1,
      );
      final shapeLines = take == 0
          ? const ['']
          : lines.sublist(cursor, cursor + take);
      _replacePptxTextBodyParagraphs(txBody, shapeLines);
      cursor += take;
      replacementCount += take;
    }
    _replaceString(archive, target, slide.toXmlString());
    return AgentDocumentRewriteResult(
      bytes: Uint8List.fromList(_encodeMaterializedArchive(archive)),
      format: AgentDocumentFormat.pptx,
      mimeType: agentDocumentPptxMimeType,
      rewrittenSelector: selector,
      replacementCount: replacementCount,
    );
  }
  if (!selector.startsWith('pptx:shape:')) {
    throw const FormatException(
      'Unsupported PPTX selector. Use pptx:slide:<index> or pptx:shape:<slide>:<shape>.',
    );
  }
  final parts = selector.split(':');
  if (parts.length != 4) {
    throw const FormatException(
      'Invalid PPTX shape selector. Use pptx:shape:<slide>:<shape>.',
    );
  }
  final slideIndex = int.tryParse(parts[2]) ?? -1;
  final shapeIndex = int.tryParse(parts[3]) ?? -1;
  if (slideIndex < 0 || shapeIndex < 0) {
    throw const FormatException(
      'Invalid PPTX shape selector. Use pptx:shape:<slide>:<shape>.',
    );
  }
  if (slideIndex < 0 || slideIndex >= slideTargets.length) {
    throw const FormatException('PPTX slide selector not found.');
  }
  final target = slideTargets[slideIndex];
  final slide = _parseOfficeXml(archive, target, 'PPTX');
  final shapes = _pptxTextShapes(slide);
  if (shapeIndex < 0 || shapeIndex >= shapes.length) {
    throw const FormatException('PPTX shape selector not found.');
  }
  final txBody = _firstDescendant(shapes[shapeIndex], 'txBody');
  if (txBody == null) {
    throw const FormatException('PPTX text body not found.');
  }
  final replacementCount = _replacePptxTextBodyParagraphs(
    txBody,
    _paragraphLines(replacementText),
  );
  _replaceString(archive, target, slide.toXmlString());
  return AgentDocumentRewriteResult(
    bytes: Uint8List.fromList(_encodeMaterializedArchive(archive)),
    format: AgentDocumentFormat.pptx,
    mimeType: agentDocumentPptxMimeType,
    rewrittenSelector: selector,
    replacementCount: replacementCount,
  );
}

const _maxGeneratedSlides = 80;

List<String> _presentationSlideTargets(Archive archive) {
  final presentation = _parseOfficeXml(archive, 'ppt/presentation.xml', 'PPTX');
  if (presentation.rootElement.name.local != 'presentation') {
    throw const FormatException('Document could not be inspected.');
  }
  final rels = _parseOfficeXml(
    archive,
    'ppt/_rels/presentation.xml.rels',
    'PPTX',
  );
  final relTargets = <String, String>{};
  for (final relationship in _descendants(rels, 'Relationship')) {
    final id = _attr(relationship, 'Id');
    final target = _attr(relationship, 'Target');
    if (id != null && target != null) {
      relTargets[id] = target.startsWith('/')
          ? target.substring(1)
          : path.posix.normalize(path.posix.join('ppt', target));
    }
  }
  final targets = <String>[];
  for (final slideId in _descendants(presentation, 'sldId')) {
    final relId = _relationshipId(slideId);
    final target = relId == null ? null : relTargets[relId];
    if (target == null) {
      throw const FormatException('Document could not be inspected.');
    }
    targets.add(target);
  }
  return targets;
}

List<XmlElement> _pptxTextShapes(XmlDocument slide) {
  return _descendants(slide, 'sp')
      .where((shape) => _firstDescendant(shape, 'txBody') != null)
      .toList(growable: false);
}

String _shapeText(XmlElement shape) {
  final paragraphs = <String>[];
  for (final paragraph in _descendants(shape, 'p')) {
    final text = StringBuffer();
    for (final element in paragraph.descendants.whereType<XmlElement>()) {
      if (element.name.local == 't') text.write(element.innerText);
      if (element.name.local == 'br') text.writeln();
    }
    paragraphs.add(text.toString());
  }
  return paragraphs.join('\n');
}

List<XmlElement> _pptxParagraphs(
  String replacementText, {
  XmlElement? template,
}) {
  final lines = _paragraphLines(replacementText);
  if (template == null) {
    return _pptxPlainParagraphs(lines);
  }
  return _pptxReplacementParagraphs(lines, templates: [template]);
}

List<XmlElement> _pptxPlainParagraphs(List<String> lines) {
  return [
    for (final line in lines)
      _xmlElement(
        'a:p',
        children: [
          _xmlElement(
            'a:r',
            children: [
              _xmlElement('a:t', children: [XmlText(line)]),
            ],
          ),
        ],
      ),
  ];
}

List<XmlElement> _pptxReplacementParagraphs(
  List<String> lines, {
  required List<XmlElement> templates,
}) {
  if (templates.isEmpty) return _pptxPlainParagraphs(lines);
  return [
    for (var i = 0; i < lines.length; i++)
      _pptxReplacementParagraph(
        lines[i],
        templates[i < templates.length ? i : templates.length - 1],
      ),
  ];
}

XmlElement _pptxReplacementParagraph(String line, XmlElement template) {
  final paragraph = template.copy();
  final textElements = _descendants(paragraph, 't').toList(growable: false);
  if (textElements.isNotEmpty) {
    _replaceTextElementValues(textElements, line);
    return paragraph;
  }
  final run = _firstDescendant(paragraph, 'r');
  final rPr = run == null ? null : _directChild(run, 'rPr');
  final newRun = _xmlElement(
    'a:r',
    children: [
      if (rPr != null) rPr.copy(),
      _xmlElement('a:t', children: [XmlText(line)]),
    ],
  );
  final endParaRPr = _directChild(paragraph, 'endParaRPr');
  if (endParaRPr != null) {
    final index = paragraph.children.indexWhere(
      (node) => identical(node, endParaRPr),
    );
    paragraph.children.insert(index, newRun);
    return paragraph;
  }
  final pPr = _directChild(paragraph, 'pPr');
  final insertIndex = pPr == null
      ? paragraph.children.length
      : paragraph.children.indexWhere((node) => identical(node, pPr)) + 1;
  paragraph.children.insert(insertIndex, newRun);
  return paragraph;
}

int _replacePptxTextBodyParagraphs(XmlElement txBody, List<String> lines) {
  final oldParagraphs = _directChildElements(txBody, 'p');
  final replacement = _pptxReplacementParagraphs(
    lines,
    templates: oldParagraphs,
  );
  _replaceDirectChildElementsWhere(
    txBody,
    (element) => element.name.local == 'p',
    replacement,
  );
  return replacement.length;
}

int _pptxSlideLineCountForShape({
  required int remainingLines,
  required int remainingShapes,
  required int oldParagraphCount,
  required bool isLastShape,
}) {
  if (isLastShape) return remainingLines < 0 ? 0 : remainingLines;
  if (remainingLines <= 0) return 0;
  final target = oldParagraphCount <= 0 ? 1 : oldParagraphCount;
  final maxWithoutStarvingLater = remainingLines - remainingShapes;
  if (maxWithoutStarvingLater <= 0) return 1;
  return target < maxWithoutStarvingLater ? target : maxWithoutStarvingLater;
}

String _pptxCompareText(Archive archive) {
  final output = _OfficeTextAccumulator();
  _pptxText(archive, appendLine: output.appendLine);
  return output.toString();
}

String _pptxText(Archive archive, {void Function(String)? appendLine}) {
  final targets = _presentationSlideTargets(archive);
  final buffer = StringBuffer();
  void writeLine(String line) {
    if (appendLine == null) {
      buffer.writeln(line);
    } else {
      appendLine(line);
    }
  }

  for (var i = 0; i < targets.length; i++) {
    final slide = XmlDocument.parse(_requiredText(archive, targets[i]));
    writeLine('Slide ${i + 1}');
    // Paragraph document order includes text boxes, grouped shapes and tables.
    for (final shape in _descendants(slide, 'txBody')) {
      final text = _shapeText(shape).trim();
      if (text.isNotEmpty) {
        writeLine(text);
      }
    }
  }
  return buffer.toString();
}

String _pptxPresentationXml(List<AgentDocumentSlideSpec> slides) {
  final document = XmlDocument([
    XmlProcessing('xml', 'version="1.0" encoding="UTF-8" standalone="yes"'),
    _xmlElement(
      'p:presentation',
      attributes: [
        _xmlAttr(
          'xmlns:p',
          'http://schemas.openxmlformats.org/presentationml/2006/main',
        ),
        _xmlAttr(
          'xmlns:r',
          'http://schemas.openxmlformats.org/officeDocument/2006/relationships',
        ),
      ],
      children: [
        _xmlElement(
          'p:sldIdLst',
          children: [
            for (var i = 0; i < slides.length; i++)
              _xmlElement(
                'p:sldId',
                attributes: [
                  _xmlAttr('id', '${256 + i}'),
                  _xmlAttr('r:id', 'rId${i + 1}'),
                ],
              ),
          ],
        ),
        _xmlElement(
          'p:sldSz',
          attributes: [
            _xmlAttr('cx', '9144000'),
            _xmlAttr('cy', '5143500'),
            _xmlAttr('type', 'screen16x9'),
          ],
        ),
        _xmlElement(
          'p:notesSz',
          attributes: [_xmlAttr('cx', '6858000'), _xmlAttr('cy', '9144000')],
        ),
      ],
    ),
  ]);
  return document.toXmlString();
}

String _pptxSlideXml(AgentDocumentSlideSpec slide) {
  final document = XmlDocument([
    XmlProcessing('xml', 'version="1.0" encoding="UTF-8" standalone="yes"'),
    _xmlElement(
      'p:sld',
      attributes: [
        _xmlAttr(
          'xmlns:a',
          'http://schemas.openxmlformats.org/drawingml/2006/main',
        ),
        _xmlAttr(
          'xmlns:p',
          'http://schemas.openxmlformats.org/presentationml/2006/main',
        ),
        _xmlAttr(
          'xmlns:r',
          'http://schemas.openxmlformats.org/officeDocument/2006/relationships',
        ),
      ],
      children: [
        _xmlElement(
          'p:cSld',
          children: [
            _xmlElement(
              'p:spTree',
              children: [
                _xmlElement(
                  'p:nvGrpSpPr',
                  children: [
                    _xmlElement(
                      'p:cNvPr',
                      attributes: [_xmlAttr('id', '1'), _xmlAttr('name', '')],
                    ),
                    _xmlElement('p:cNvGrpSpPr'),
                    _xmlElement('p:nvPr'),
                  ],
                ),
                _xmlElement(
                  'p:grpSpPr',
                  children: [
                    _xmlElement(
                      'a:xfrm',
                      children: [
                        _xmlElement(
                          'a:off',
                          attributes: [_xmlAttr('x', '0'), _xmlAttr('y', '0')],
                        ),
                        _xmlElement(
                          'a:ext',
                          attributes: [
                            _xmlAttr('cx', '0'),
                            _xmlAttr('cy', '0'),
                          ],
                        ),
                        _xmlElement(
                          'a:chOff',
                          attributes: [_xmlAttr('x', '0'), _xmlAttr('y', '0')],
                        ),
                        _xmlElement(
                          'a:chExt',
                          attributes: [
                            _xmlAttr('cx', '0'),
                            _xmlAttr('cy', '0'),
                          ],
                        ),
                      ],
                    ),
                  ],
                ),
                _pptxTextShape(
                  id: 2,
                  name: 'Title',
                  x: 685800,
                  y: 457200,
                  cx: 7772400,
                  cy: 900000,
                  text: slide.title,
                ),
                _pptxTextShape(
                  id: 3,
                  name: 'Body',
                  x: 685800,
                  y: 1500000,
                  cx: 7772400,
                  cy: 3000000,
                  text: slide.body,
                ),
              ],
            ),
          ],
        ),
      ],
    ),
  ]);
  return document.toXmlString();
}

XmlElement _pptxTextShape({
  required int id,
  required String name,
  required int x,
  required int y,
  required int cx,
  required int cy,
  required String text,
}) {
  return _xmlElement(
    'p:sp',
    children: [
      _xmlElement(
        'p:nvSpPr',
        children: [
          _xmlElement(
            'p:cNvPr',
            attributes: [_xmlAttr('id', '$id'), _xmlAttr('name', name)],
          ),
          _xmlElement('p:cNvSpPr', attributes: [_xmlAttr('txBox', '1')]),
          _xmlElement('p:nvPr'),
        ],
      ),
      _xmlElement(
        'p:spPr',
        children: [
          _xmlElement(
            'a:xfrm',
            children: [
              _xmlElement(
                'a:off',
                attributes: [_xmlAttr('x', '$x'), _xmlAttr('y', '$y')],
              ),
              _xmlElement(
                'a:ext',
                attributes: [_xmlAttr('cx', '$cx'), _xmlAttr('cy', '$cy')],
              ),
            ],
          ),
          _xmlElement(
            'a:prstGeom',
            attributes: [_xmlAttr('prst', 'rect')],
            children: [_xmlElement('a:avLst')],
          ),
        ],
      ),
      _xmlElement(
        'p:txBody',
        children: [
          _xmlElement('a:bodyPr', attributes: [_xmlAttr('wrap', 'square')]),
          _xmlElement('a:lstStyle'),
          ..._pptxParagraphs(text),
        ],
      ),
    ],
  );
}

String _pptxPresentationRels(List<AgentDocumentSlideSpec> slides) {
  final relationships = _xmlElement(
    'Relationships',
    attributes: [
      _xmlAttr(
        'xmlns',
        'http://schemas.openxmlformats.org/package/2006/relationships',
      ),
    ],
    children: [
      for (var i = 0; i < slides.length; i++)
        _xmlElement(
          'Relationship',
          attributes: [
            _xmlAttr('Id', 'rId${i + 1}'),
            _xmlAttr(
              'Type',
              'http://schemas.openxmlformats.org/officeDocument/2006/relationships/slide',
            ),
            _xmlAttr('Target', 'slides/slide${i + 1}.xml'),
          ],
        ),
    ],
  );
  return XmlDocument([
    XmlProcessing('xml', 'version="1.0" encoding="UTF-8" standalone="yes"'),
    relationships,
  ]).toXmlString();
}

String _pptxContentTypes(List<AgentDocumentSlideSpec> slides) {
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
          _xmlAttr('PartName', '/ppt/presentation.xml'),
          _xmlAttr(
            'ContentType',
            'application/vnd.openxmlformats-officedocument.presentationml.presentation.main+xml',
          ),
        ],
      ),
      for (var i = 0; i < slides.length; i++)
        _xmlElement(
          'Override',
          attributes: [
            _xmlAttr('PartName', '/ppt/slides/slide${i + 1}.xml'),
            _xmlAttr(
              'ContentType',
              'application/vnd.openxmlformats-officedocument.presentationml.slide+xml',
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

const _pptxRootRels =
    '<?xml version="1.0" encoding="UTF-8" standalone="yes"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="ppt/presentation.xml"/></Relationships>';
