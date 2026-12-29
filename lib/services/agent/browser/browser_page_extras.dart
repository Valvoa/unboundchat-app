import 'dart:typed_data';

import 'package:image/image.dart' as image;

import '../../../core/utils/sensitive_data_redactor.dart';
import '../../../features/agent/domain/agent_browser_snapshot.dart';
import 'agent_browser_session_service.dart';

/// A per-navigation ring for page console output, never app logs.
class BrowserConsoleBuffer {
  final List<Map<String, String>> _messages = [];
  final List<Map<String, String>> _errors = [];

  void add(String type, String text) {
    _messages.add({'type': type, 'text': redactBrowserConsoleText(text)});
    if (_messages.length > 100) _messages.removeAt(0);
  }

  void addError(String text) {
    _errors.add({
      'message': redactBrowserConsoleText(text),
      'source': 'exception',
    });
    if (_errors.length > 100) _errors.removeAt(0);
  }

  void clear() {
    _messages.clear();
    _errors.clear();
  }

  List<Map<String, String>> read({bool clear = false}) {
    final result = List<Map<String, String>>.of(_messages);
    if (clear) _messages.clear();
    return result;
  }

  List<Map<String, String>> readErrors({bool clear = false}) {
    final result = List<Map<String, String>>.of(_errors);
    if (clear) _errors.clear();
    return result;
  }
}

/// Removes obvious secrets and keeps one console item small.
String redactBrowserConsoleText(String text) {
  final redacted = SensitiveDataRedactor.redactBounded(text, maxChars: 1000);
  return redacted.replaceAll(RegExp(r'\b(?:\d[ -]?){13,19}\b'), '<redacted>');
}

/// Bounds page supplied image URLs before they reach the model.
List<Map<String, Object?>> parseBrowserImages(Object? raw) {
  if (raw is! List) return const [];
  final seen = <String>{};
  final images = <Map<String, Object?>>[];
  for (final item in raw) {
    if (images.length == 100) break;
    if (item is! Map) continue;
    final src = item['src'];
    if (src is! String || src.length > 2048) continue;
    final uri = Uri.tryParse(src);
    if (uri == null || !BrowserUrlPolicy.validate(src).allowed) {
      continue;
    }
    final publicSrc = _safeReadUrl(uri);
    if (!seen.add(publicSrc)) continue;
    final width = item['width'];
    final height = item['height'];
    images.add({
      'src': publicSrc,
      'alt': item['alt'] is String
          ? (item['alt'] as String).substring(
              0,
              (item['alt'] as String).length.clamp(0, 200),
            )
          : '',
      'width': width is num ? width.toInt().clamp(0, 100000) : 0,
      'height': height is num ? height.toInt().clamp(0, 100000) : 0,
      'visible': item['visible'] == true,
    });
  }
  return images;
}

/// One visible snapshot ref and its box in CSS viewport coordinates.
class BrowserAnnotationBox {
  const BrowserAnnotationBox(this.ref, this.x, this.y, this.width, this.height);

  final String ref;
  final double x;
  final double y;
  final double width;
  final double height;
}

/// The annotated image and the numbered refs shown on it.
class BrowserAnnotatedScreenshot {
  const BrowserAnnotatedScreenshot(this.image, this.refs);

  final BrowserImageBytes image;
  final List<String> refs;
}

/// Checks untrusted page boxes before drawing them on a screenshot.
List<BrowserAnnotationBox> parseBrowserAnnotationBoxes(Object? raw) {
  if (raw is! Map || raw['boxes'] is! List) return const [];
  final boxes = <BrowserAnnotationBox>[];
  final seen = <String>{};
  for (final item in raw['boxes'] as List) {
    if (boxes.length == 100) break;
    if (item is! Map) continue;
    final ref = item['ref'];
    final x = item['x'], y = item['y'], w = item['w'], h = item['h'];
    if (ref is! String ||
        !isBrowserOpaqueRef(ref) ||
        !seen.add(ref) ||
        x is! num ||
        y is! num ||
        w is! num ||
        h is! num ||
        !x.isFinite ||
        !y.isFinite ||
        !w.isFinite ||
        !h.isFinite ||
        w <= 0 ||
        h <= 0) {
      continue;
    }
    boxes.add(
      BrowserAnnotationBox(
        ref,
        x.toDouble(),
        y.toDouble(),
        w.toDouble(),
        h.toDouble(),
      ),
    );
  }
  return boxes;
}

/// Draws numbered boxes without changing the page or its ref map.
BrowserAnnotatedScreenshot annotateBrowserScreenshot(
  BrowserImageBytes shot,
  List<BrowserAnnotationBox> boxes,
) {
  final decoded = image.decodeImage(shot.bytes);
  if (decoded == null ||
      shot.viewport.width <= 0 ||
      shot.viewport.height <= 0) {
    throw const FormatException('Invalid browser screenshot');
  }
  final sx = decoded.width / shot.viewport.width;
  final sy = decoded.height / shot.viewport.height;
  final red = image.ColorRgb8(230, 44, 44);
  final white = image.ColorRgb8(255, 255, 255);
  final labels = <BrowserAnnotationBox>[];
  for (final box in boxes) {
    final x1 = (box.x * sx).round().clamp(0, decoded.width - 1);
    final y1 = (box.y * sy).round().clamp(0, decoded.height - 1);
    final x2 = ((box.x + box.width) * sx).round().clamp(0, decoded.width - 1);
    final y2 = ((box.y + box.height) * sy).round().clamp(0, decoded.height - 1);
    if (x2 <= x1 || y2 <= y1) continue;
    labels.add(box);
    image.drawRect(
      decoded,
      x1: x1,
      y1: y1,
      x2: x2,
      y2: y2,
      color: red,
      thickness: 3,
    );
    final label = '${labels.length}';
    final labelWidth = label.length * 10 + 8;
    image.fillRect(
      decoded,
      x1: x1,
      y1: y1,
      x2: (x1 + labelWidth).clamp(0, decoded.width - 1),
      y2: (y1 + 17).clamp(0, decoded.height - 1),
      color: red,
    );
    image.drawString(
      decoded,
      label,
      font: image.arial14,
      x: x1 + 4,
      y: y1 + 1,
      color: white,
    );
  }
  final bytes = Uint8List.fromList(image.encodeJpg(decoded, quality: 75));
  if (bytes.length > 8 * 1024 * 1024) {
    throw const FormatException('Annotated browser screenshot too large');
  }
  return BrowserAnnotatedScreenshot(
    BrowserImageBytes(
      bytes: bytes,
      mimeType: 'image/jpeg',
      viewport: shot.viewport,
    ),
    labels.map((box) => box.ref).toList(growable: false),
  );
}

/// Keeps read results small and excludes arbitrary page attributes and code.
Map<String, Object?> parseBrowserReadResult(
  Object? raw, {
  bool requireCode = true,
}) {
  // Existing read-only native fallbacks return text without a status envelope.
  // They still pass through the same field and size validation below.
  final legacyText =
      !requireCode &&
      raw is Map &&
      !raw.containsKey('code') &&
      raw['text'] is String;
  if (raw is! Map ||
      !const [
            'OK',
            'INVALID',
            'STALE_REF',
            'STALE_CONTINUATION',
          ].contains(raw['code']) &&
          !legacyText) {
    throw const FormatException('Invalid browser read result');
  }
  const attributes = {
    'href',
    'src',
    'alt',
    'title',
    'type',
    'placeholder',
    'role',
    'aria-label',
    'aria-controls',
    'aria-expanded',
    'aria-selected',
    'aria-checked',
    'aria-pressed',
    'aria-required',
    'aria-readonly',
    'aria-invalid',
    'min',
    'max',
    'step',
  };
  const keys = {
    'code',
    'doc',
    'rev',
    'text',
    'blocks',
    'context',
    'url',
    'truncated',
    'scanLimited',
    'incomplete',
    'pageChanged',
    'continuation',
    'matches',
    'count',
    'reason',
    'kind',
    'ref',
    'role',
    'name',
    'attributes',
    'headings',
    'row',
    'clipped',
    'scope',
    'offset',
    'options',
    'part',
    'more',
    'columns',
    'optionsCount',
    'label',
    'selected',
    'disabled',
  };
  var entries = 0, characters = 0;
  Object? visit(Object? value, {String? key, bool attribute = false}) {
    if (++entries > 30000) {
      throw const FormatException('Browser read too large');
    }
    if (value == null || value is bool) return value;
    if (value is num && value.isFinite && value.abs() <= 10000000) return value;
    if (value is String) {
      characters += value.length;
      if (characters > 500000 ||
          value.length > (key == 'text' ? 100000 : 2048)) {
        throw const FormatException('Browser read text too large');
      }
      if (key == 'ref' && !isBrowserOpaqueRef(value)) {
        throw const FormatException('Invalid browser read ref');
      }
      if (key == 'url' || attribute && (key == 'href' || key == 'src')) {
        final uri = Uri.tryParse(value);
        if (value.isEmpty) return '';
        if (uri == null || !BrowserUrlPolicy.validate(value).allowed) return '';
        return _safeReadUrl(uri);
      }
      return value;
    }
    if (value is List && value.length <= (key == 'matches' ? 100 : 3000)) {
      return value.map((item) => visit(item)).toList(growable: false);
    }
    if (value is Map && value.length <= 30) {
      final result = <String, Object?>{};
      for (final entry in value.entries) {
        if (entry.key is! String ||
            !(attribute ? attributes : keys).contains(entry.key)) {
          throw const FormatException('Invalid browser read field');
        }
        final childKey = entry.key as String;
        result[childKey] = visit(
          entry.value,
          key: childKey,
          attribute: attribute || childKey == 'attributes',
        );
      }
      return result;
    }
    throw const FormatException('Invalid browser read value');
  }

  return visit(raw) as Map<String, Object?>;
}

// Keep resource identity while removing common credentials at the Dart boundary.
String _safeReadUrl(Uri uri) {
  final parameters = {
    for (final entry in uri.queryParametersAll.entries)
      if (!RegExp(
        r'^(token|code|key|sig|signature|auth|session|sessionid|access_token|id_token|refresh_token|password|pass|otp|api_key|apikey)$',
        caseSensitive: false,
      ).hasMatch(entry.key))
        entry.key: entry.value,
  };
  return Uri(
    scheme: uri.scheme,
    host: uri.host,
    port: uri.hasPort ? uri.port : null,
    path: uri.path,
    queryParameters: parameters.isEmpty ? null : parameters,
  ).toString();
}
