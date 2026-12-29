// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:xml/xml.dart';

import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import 'diagram_render_service.dart';
import 'diagram_cache_service.dart';
import '../logging/log_fields.dart';
import '../../core/errors/exceptions.dart';

/// Post-processes raw Mermaid SVGs from mermaid.ink for
/// flutter_svg compatibility.
///
/// flutter_svg cannot handle:
/// - CSS `<style>` blocks with complex selectors
/// - `<foreignObject>` with embedded HTML
/// - External `@import` font references
///
/// This processor strips those and applies app-themed
/// colors as inline SVG attributes, producing a clean SVG
/// that renders correctly with flutter_svg.
class MermaidSvgProcessor {
  MermaidSvgProcessor._();

  /// Process raw mermaid.ink SVG for flutter_svg.
  ///
  /// Returns a clean SVG string with inline styles matching the app's color
  /// scheme. Throws [DiagramRenderException] when the input is not a valid SVG
  /// document so malformed source never reaches flutter_svg.
  static String process(
    String rawSvg, {
    required Color nodeFill,
    required Color nodeStroke,
    required Color textColor,
    required Color edgeColor,
    required Color bgColor,
  }) {
    try {
      final doc = DiagramCacheService.parseSvg(rawSvg);
      final root = doc.rootElement;
      if (root.name.local != 'svg') {
        throw const FormatException('Root element is not SVG');
      }

      // 1. Remove <style> blocks (CSS selectors
      //    unsupported by flutter_svg)
      _removeStyles(root);

      // 2. Clean root <svg> attributes
      _cleanRoot(root, textColor);

      // 3. Apply themed colors to SVG elements
      _applyNodeStyles(root, nodeFill, nodeStroke);
      _applyEdgeStyles(root, edgeColor);
      _applyMarkerStyles(root, edgeColor);
      _applyClusterStyles(root, bgColor, nodeStroke);
      _applyTextStyles(root, textColor);

      // 4. Convert <foreignObject> HTML to <text>
      _convertForeignObjects(root, textColor);

      return doc.toXmlString(pretty: false);
    } catch (error) {
      AppLogger.instance.event(
        LogEvents.uiDiagramProcessingDegraded,
        fields: {
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(
            AppErrorCode.diagramRenderProcessingFailure,
          ),
        },
      );
      throw DiagramRenderException(
        'Failed to process SVG document',
        type: DiagramRenderFailureType.processingFailure,
      );
    }
  }

  // ── Style removal ─────────────────────────────────

  static void _removeStyles(XmlElement root) {
    root
        .findAllElements('style')
        .toList()
        .forEach((e) => e.parent?.children.remove(e));
  }

  // ── Root cleanup ──────────────────────────────────

  static void _cleanRoot(XmlElement root, Color textColor) {
    // Set default fill for text elements
    root.setAttribute('fill', _hex(textColor));
    // Remove class (references removed CSS)
    root.removeAttribute('class');
    // Remove inline style (max-width etc.)
    root.removeAttribute('style');
    // Remove width="100%" — let flutter_svg use viewBox
    final w = root.getAttribute('width');
    if (w == '100%') {
      root.removeAttribute('width');
    }
  }

  // ── Node styling ──────────────────────────────────

  static void _applyNodeStyles(XmlElement root, Color fill, Color stroke) {
    final fillHex = _hex(fill);
    final strokeHex = _hex(stroke);

    for (final g in root.findAllElements('g')) {
      if (!_hasClass(g, 'node')) continue;

      for (final tag in const ['rect', 'circle', 'ellipse', 'polygon']) {
        for (final shape in g.findAllElements(tag)) {
          shape.setAttribute('fill', fillHex);
          shape.setAttribute('stroke', strokeHex);
        }
      }

      // Paths inside nodes (custom shapes like
      // stadiums, hexagons)
      for (final path in g.findAllElements('path')) {
        // Skip paths that are clearly edge-related
        if (_hasClass(path, 'path')) continue;
        path.setAttribute('fill', fillHex);
        path.setAttribute('stroke', strokeHex);
      }
    }
  }

  // ── Edge styling ──────────────────────────────────

  static void _applyEdgeStyles(XmlElement root, Color color) {
    final hex = _hex(color);

    for (final g in root.findAllElements('g')) {
      if (!_hasClass(g, 'edgePath') && !_hasClass(g, 'edgePaths')) {
        continue;
      }

      for (final path in g.findAllElements('path')) {
        path.setAttribute('stroke', hex);
        path.setAttribute('fill', 'none');
      }
    }
  }

  // ── Marker (arrowhead) styling ────────────────────

  static void _applyMarkerStyles(XmlElement root, Color color) {
    final hex = _hex(color);

    for (final marker in root.findAllElements('marker')) {
      for (final path in marker.findAllElements('path')) {
        path.setAttribute('fill', hex);
        path.setAttribute('stroke', hex);
      }
    }
  }

  // ── Cluster (subgraph) styling ────────────────────

  static void _applyClusterStyles(XmlElement root, Color fill, Color stroke) {
    final fillHex = _hex(fill);
    final strokeHex = _hex(stroke);

    for (final g in root.findAllElements('g')) {
      if (!_hasClass(g, 'cluster')) continue;

      for (final rect in g.findElements('rect')) {
        rect.setAttribute('fill', fillHex);
        rect.setAttribute('stroke', strokeHex);
        rect.setAttribute('opacity', '0.5');
      }
    }
  }

  // ── Text styling ──────────────────────────────────

  static void _applyTextStyles(XmlElement root, Color color) {
    final hex = _hex(color);

    for (final text in root.findAllElements('text')) {
      text.setAttribute('fill', hex);
    }
  }

  // ── foreignObject → text conversion ───────────────

  static void _convertForeignObjects(XmlElement root, Color textColor) {
    final hex = _hex(textColor);
    final foreignObjects = root.findAllElements('foreignObject').toList();

    for (final fo in foreignObjects) {
      final lines = _extractLines(fo);
      if (lines.isEmpty) {
        // Remove empty foreignObjects
        fo.parent?.children.remove(fo);
        continue;
      }

      final width = double.tryParse(fo.getAttribute('width') ?? '') ?? 100;
      final height = double.tryParse(fo.getAttribute('height') ?? '') ?? 20;
      final x = double.tryParse(fo.getAttribute('x') ?? '') ?? 0;
      final y = double.tryParse(fo.getAttribute('y') ?? '') ?? 0;
      final centerX = (x + width / 2).toStringAsFixed(1);
      // Keep the single-line baseline and center additional lines around it.
      const lineHeight = 14 * 1.2;
      final firstY = y + height * 0.7 - (lines.length - 1) * lineHeight / 2;
      final transform = fo.getAttribute('transform');

      final textEl = XmlElement(
        XmlName('text'),
        [
          XmlAttribute(XmlName('x'), centerX),
          XmlAttribute(XmlName('y'), firstY.toStringAsFixed(1)),
          if (transform != null) XmlAttribute(XmlName('transform'), transform),
          XmlAttribute(XmlName('text-anchor'), 'middle'),
          XmlAttribute(XmlName('dominant-baseline'), 'auto'),
          XmlAttribute(XmlName('fill'), hex),
          XmlAttribute(
            XmlName('font-family'),
            'trebuchet ms, verdana, arial, sans-serif',
          ),
          XmlAttribute(XmlName('font-size'), '14px'),
        ],
        [
          for (var i = 0; i < lines.length; i++)
            XmlElement(
              XmlName('tspan'),
              [
                XmlAttribute(XmlName('x'), centerX),
                // Absolute baselines also preserve empty lines in SVG renderers.
                XmlAttribute(
                  XmlName('y'),
                  (firstY + i * lineHeight).toStringAsFixed(1),
                ),
              ],
              [XmlText(lines[i])],
            ),
        ],
      );

      final parent = fo.parent;
      if (parent != null) {
        final index = parent.children.indexOf(fo);
        if (index >= 0) {
          parent.children[index] = textEl;
        }
      }
    }
  }

  // ── Helpers ───────────────────────────────────────

  static bool _hasClass(XmlElement element, String className) {
    final classes = element.getAttribute('class') ?? '';
    return classes.split(RegExp(r'\s+')).contains(className);
  }

  static List<String> _extractLines(XmlElement element) {
    final lines = <String>[];
    final buffer = StringBuffer();

    void finishLine({bool explicitBreak = false}) {
      final line = buffer.toString().trim();
      if (line.isNotEmpty || explicitBreak) lines.add(line);
      buffer.clear();
    }

    void visit(XmlNode node) {
      if (node is XmlText) {
        // HTML collapses source whitespace but preserves inline adjacency.
        buffer.write(node.value.replaceAll(RegExp(r'\s+'), ' '));
      } else if (node is XmlElement) {
        if (node.name.local == 'br') {
          finishLine(explicitBreak: true);
          return;
        }
        final isBlock = const {'div', 'p'}.contains(node.name.local);
        if (isBlock) finishLine();
        for (final child in node.children) {
          visit(child);
        }
        if (isBlock) finishLine();
      }
    }

    visit(element);
    finishLine();
    return lines;
  }

  static String _hex(Color color) {
    final r = (color.r * 255.0)
        .round()
        .clamp(0, 255)
        .toRadixString(16)
        .padLeft(2, '0');
    final g = (color.g * 255.0)
        .round()
        .clamp(0, 255)
        .toRadixString(16)
        .padLeft(2, '0');
    final b = (color.b * 255.0)
        .round()
        .clamp(0, 255)
        .toRadixString(16)
        .padLeft(2, '0');
    return '#$r$g$b';
  }
}
