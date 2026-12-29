// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:go_router/go_router.dart';

import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import 'session_logger.dart';

/// Walks the live Flutter element tree and produces a filtered, JSON-friendly
/// snapshot for the agent harness.
///
/// The full element tree of a real app explodes into thousands of nodes;
/// agents drown in noise. This filter keeps only nodes that:
/// - have an explicit [Key] (used for stable targeting), OR
/// - present interactive [Semantics] (button, textField, link, ...), OR
/// - render visible non-empty [Text] (used for find-by-text).
///
/// Output is hard-capped at ~10 KB. When the cap is reached, branches with
/// no targeting affordance are dropped first.
class WidgetInspector {
  WidgetInspector({
    required this.repaintBoundaryKey,
    required this.sessionLogger,
  });

  /// GlobalKey attached to the root [RepaintBoundary] in `app.dart`. Used
  /// for full-app screenshots without needing platform channel access.
  final GlobalKey repaintBoundaryKey;

  /// Session logger that owns the per-session screenshots directory.
  final SessionLogger sessionLogger;

  static const int _maxBytes = 10 * 1024;

  /// Capture a structured snapshot. [withScreenshot] is offered as a flag so
  /// `app.observe` callers can opt out when a fast text-only observe is enough.
  ///
  /// [screenshotName], when set, is used as the session-relative path for
  /// the captured PNG (e.g. `screenshots/step_0012_pre.png`). Without it
  /// an auto-numbered path is allocated, matching v1 `app.observe` behavior.
  Future<Map<String, dynamic>> snapshot({
    bool withTree = true,
    bool withScreenshot = true,
    String? screenshotName,
  }) async {
    // Pump two frames before reading the tree. The first observation
    // after `app.start reset:true` arrives while provider invalidations
    // are still propagating; without this the tree comes back empty and
    // the agent has to retry. First pump materializes pending setState/
    // provider rebuilds, second pump catches widgets whose layout depends
    // on the first frame's data.
    WidgetsBinding.instance.scheduleFrame();
    await WidgetsBinding.instance.endOfFrame;
    await WidgetsBinding.instance.endOfFrame;

    final route = _currentRouteName();
    final tree = withTree ? _filteredTree() : const <Map<String, dynamic>>[];
    String? screenshotPath;
    if (withScreenshot) {
      screenshotPath = await _captureScreenshot(name: screenshotName);
    }
    return {
      'route': route,
      'tree': tree,
      'treeBytes': utf8.encode(jsonEncode(tree)).length,
      'screenshot': screenshotPath,
    };
  }

  // ───── Route ─────

  String? _currentRouteName() {
    final root = WidgetsBinding.instance.rootElement;
    if (root == null) return null;
    String? name;
    void findRoute(Element e) {
      if (e.widget is Navigator) {
        final router = GoRouter.maybeOf(e);
        if (router != null) {
          name = router.state.uri.toString();
          return;
        }
      }
      // Plain Navigator hosts still expose their current route below it.
      final route = ModalRoute.of(e);
      if (route != null && route.isCurrent) name = route.settings.name ?? name;
      e.visitChildElements(findRoute);
    }

    root.visitChildElements(findRoute);
    return name;
  }

  // ───── Tree ─────

  List<Map<String, dynamic>> _filteredTree() {
    final root = WidgetsBinding.instance.rootElement;
    if (root == null) return const [];
    final keyed = <Map<String, dynamic>>[];
    final semantic = <Map<String, dynamic>>[];
    final textOnly = <Map<String, dynamic>>[];

    void collect(Element e, int depth) {
      final entry = _elementToEntry(e, depth);
      if (entry != null) {
        if (entry['key'] != null) {
          keyed.add(entry);
        } else if (entry['semanticLabel'] != null) {
          semantic.add(entry);
        } else {
          textOnly.add(entry);
        }
      }
      e.visitChildElements((child) => collect(child, depth + 1));
    }

    root.visitChildElements((c) => collect(c, 0));

    final out = <Map<String, dynamic>>[];
    int bytesEstimate = 0;
    var capReached = false;

    void addEntry(Map<String, dynamic> entry) {
      if (capReached) return;
      final estimate = jsonEncode(entry).length + 2;
      if (bytesEstimate + estimate > _maxBytes) {
        capReached = true;
        out.add({'truncated': true});
        return;
      }
      bytesEstimate += estimate;
      out.add(entry);
    }

    for (final entry in [...keyed, ...semantic, ...textOnly]) {
      addEntry(entry);
      if (capReached) break;
    }
    return out;
  }

  /// Search the full live tree for a ValueKey, independent of snapshot caps.
  bool containsKey(String value) {
    final root = WidgetsBinding.instance.rootElement;
    if (root == null || value.isEmpty) return false;
    var found = false;
    void visit(Element e) {
      if (found) return;
      final key = e.widget.key;
      if (key is ValueKey && key.value == value) {
        found = true;
        return;
      }
      if (key != null && key.toString().contains(value)) {
        found = true;
        return;
      }
      e.visitChildElements(visit);
    }

    root.visitChildElements(visit);
    return found;
  }

  /// Search the full live tree for exact visible Text, independent of caps.
  bool containsText(String value) {
    final root = WidgetsBinding.instance.rootElement;
    if (root == null || value.isEmpty) return false;
    var found = false;
    void visit(Element e) {
      if (found) return;
      final widget = e.widget;
      if (widget is Text && widget.data == value) {
        found = true;
        return;
      }
      e.visitChildElements(visit);
    }

    root.visitChildElements(visit);
    return found;
  }

  Map<String, dynamic>? _elementToEntry(Element e, int depth) {
    final widget = e.widget;
    final key = widget.key;
    String? keyString;
    if (key is ValueKey) {
      keyString = key.value?.toString();
    } else if (key is GlobalKey) {
      keyString = key.toString();
    } else if (key != null) {
      keyString = key.toString();
    }

    String? text;
    if (widget is Text && (widget.data?.isNotEmpty ?? false)) {
      text = widget.data;
    }

    String? semanticLabel;
    bool isButton = false;
    bool isTextField = false;
    if (widget is Semantics) {
      final props = widget.properties;
      semanticLabel = props.label;
      isButton = props.button == true;
      isTextField = props.textField == true;
    }

    final hasAffordance =
        keyString != null || text != null || semanticLabel != null;
    if (!hasAffordance) return null;

    Map<String, double>? rect;
    final ro = e.renderObject;
    if (ro is RenderBox && ro.hasSize) {
      try {
        final pos = ro.localToGlobal(Offset.zero);
        rect = {
          'x': pos.dx,
          'y': pos.dy,
          'w': ro.size.width,
          'h': ro.size.height,
        };
      } catch (error, stackTrace) {
        AppLogger.instance.event(
          LogEvents.toolsWidgetGeometryTrace,
          error: error,
          stackTrace: stackTrace,
        );
        // Detached render objects can throw — skip rect rather than fail.
      }
    }

    return {
      'type': widget.runtimeType.toString(),
      'key': ?keyString,
      if (text != null) 'text': _truncate(text, 200),
      if (semanticLabel != null) 'semanticLabel': _truncate(semanticLabel, 200),
      if (isButton) 'button': true,
      if (isTextField) 'textField': true,
      'rect': ?rect,
      'depth': depth,
    };
  }

  // ───── Screenshot ─────

  Future<String?> _captureScreenshot({String? name}) async {
    final ctx = repaintBoundaryKey.currentContext;
    if (ctx == null) return null;
    final ro = ctx.findRenderObject();
    if (ro is! RenderRepaintBoundary) return null;
    try {
      // Avoid huge captures on high-DPI displays — clamp to logical 1.0x.
      final image = await ro.toImage(pixelRatio: 1.0);
      final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
      image.dispose();
      if (bytes == null) return null;
      final png = bytes.buffer.asUint8List(
        bytes.offsetInBytes,
        bytes.lengthInBytes,
      );
      return sessionLogger.saveScreenshot(Uint8List.fromList(png), name: name);
    } catch (e) {
      AppLogger.instance.event(
        LogEvents.toolsHarnessDegraded,
        fields: {'operation': LogValue.token('screenshot_capture')},
        error: e,
        localErrorDetail: true,
      );
      return null;
    }
  }

  String _truncate(String s, int max) =>
      s.length <= max ? s : '${s.substring(0, max)}…';
}
