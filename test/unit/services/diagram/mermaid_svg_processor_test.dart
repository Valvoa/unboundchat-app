// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xml/xml.dart';
import 'package:unboundchat/services/diagram/diagram_render_service.dart';
import 'package:unboundchat/services/diagram/mermaid_svg_processor.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';

XmlElement processLabel(String label) => XmlDocument.parse(
  MermaidSvgProcessor.process(
    label,
    nodeFill: Colors.white,
    nodeStroke: Colors.black,
    textColor: Colors.black,
    edgeColor: Colors.grey,
    bgColor: Colors.white,
  ),
).rootElement;

void main() {
  test('HTML labels retain multiline layout and positioning', () {
    final svg = processLabel('''<svg>
      <g transform="translate(100,200)">
        <foreignObject x="-20" y="10" width="80" height="40"
            transform="rotate(15)">
          <div xmlns="http://www.w3.org/1999/xhtml">
            <span>First<br/>Second</span>
          </div>
        </foreignObject>
      </g>
    </svg>''');
    final text = svg.findAllElements('text').single;
    final lines = text.findElements('tspan').toList();
    expect(lines.map((line) => line.innerText), ['First', 'Second']);
    expect(text.getAttribute('x'), '20.0');
    expect(text.getAttribute('y'), '29.6');
    expect(text.getAttribute('transform'), 'rotate(15)');
    expect(text.parentElement!.getAttribute('transform'), 'translate(100,200)');
    expect(lines.map((line) => line.getAttribute('x')), ['20.0', '20.0']);
    expect(lines.map((line) => line.getAttribute('y')), ['29.6', '46.4']);
    expect(svg.findAllElements('foreignObject'), isEmpty);
  });

  test('HTML block boundaries and blank lines survive inline formatting', () {
    final svg = processLabel('''<svg>
      <foreignObject width="100" height="100">
        <div><p>One <b>bold</b> word</p><p>Two<br/><br/>Three</p></div>
      </foreignObject>
    </svg>''');
    expect(svg.findAllElements('tspan').map((line) => line.innerText), [
      'One bold word',
      'Two',
      '',
      'Three',
    ]);
  });

  test('single line keeps inline adjacency and existing default position', () {
    final svg = processLabel('''<svg>
      <foreignObject width="100" height="20">
        <div><span>pre</span><b>fix</b> &amp; text</div>
      </foreignObject>
    </svg>''');
    final text = svg.findAllElements('text').single;
    expect(text.innerText, 'prefix & text');
    expect(text.getAttribute('x'), '50.0');
    expect(text.getAttribute('y'), '14.0');
    expect(text.getAttribute('fill'), '#000000');
  });

  test('empty HTML labels are removed', () {
    final svg = processLabel(
      '<svg><foreignObject><div>  </div></foreignObject></svg>',
    );
    expect(svg.findAllElements('foreignObject'), isEmpty);
    expect(svg.findAllElements('text'), isEmpty);
  });

  test('deep SVG is refused before DOM processing with diagnostics', () {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    expect(
      () => MermaidSvgProcessor.process(
        '<svg>${'<g>' * 100}${'</g>' * 100}</svg>',
        nodeFill: Colors.white,
        nodeStroke: Colors.black,
        textColor: Colors.black,
        edgeColor: Colors.grey,
        bgColor: Colors.white,
      ),
      throwsA(isA<DiagramRenderException>()),
    );
    expect(logs.join('\n'), contains(LogEvents.uiDiagramProcessingDegraded.id));
  });
  for (final input in {
    'events': '<svg>${'<g/>' * 20001}</svg>',
    'attributes': '<svg ${List.generate(129, (i) => 'a$i="x"').join(' ')}/>',
    'bytes': '<svg>${'x' * (1024 * 1024)}</svg>',
    'doctype': '<!DOCTYPE svg><svg/>',
  }.entries) {
    test('processor bounds ${input.key} with diagnostics', () {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      expect(
        () => MermaidSvgProcessor.process(
          input.value,
          nodeFill: Colors.white,
          nodeStroke: Colors.black,
          textColor: Colors.black,
          edgeColor: Colors.grey,
          bgColor: Colors.white,
        ),
        throwsA(isA<DiagramRenderException>()),
      );
      expect(
        logs.join('\n'),
        contains(LogEvents.uiDiagramProcessingDegraded.id),
      );
    });
  }

  test('malformed SVG throws a structured diagram failure', () {
    expect(
      () => MermaidSvgProcessor.process(
        '<svg><path></svg',
        nodeFill: Colors.white,
        nodeStroke: Colors.black,
        textColor: Colors.black,
        edgeColor: Colors.grey,
        bgColor: Colors.white,
      ),
      throwsA(isA<DiagramRenderException>()),
    );
  });

  test('processor exception is classified as a processing failure', () {
    expect(
      () => MermaidSvgProcessor.process(
        '<svg><path></svg',
        nodeFill: Colors.white,
        nodeStroke: Colors.black,
        textColor: Colors.black,
        edgeColor: Colors.grey,
        bgColor: Colors.white,
      ),
      throwsA(
        isA<DiagramRenderException>().having(
          (error) => error.type,
          'type',
          DiagramRenderFailureType.processingFailure,
        ),
      ),
    );
  });
}
