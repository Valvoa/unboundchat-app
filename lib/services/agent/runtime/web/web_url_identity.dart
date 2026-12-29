// SPDX-License-Identifier: MIT
import 'dart:convert';

/// Compares server URL identities before private URL parts are removed.
/// Fragments select a location within a page and are never sent to the server.
/// Uri normalizes escapes, Unicode paths and default HTTP(S) ports.
bool sameWebUrl(String left, String right) {
  Uri? normalize(String value) {
    final uri = Uri.tryParse(value);
    if (uri == null) return null;
    return uri.removeFragment().replace(
      scheme: uri.scheme.toLowerCase(),
      host: 'comparison.invalid',
      path: uri.path.isEmpty ? '/' : uri.path,
    );
  }

  final first = Uri.tryParse(left), second = Uri.tryParse(right);
  return first != null &&
      second != null &&
      _hostIdentity(first.host) == _hostIdentity(second.host) &&
      normalize(left) == normalize(right);
}

String _hostIdentity(String host) {
  // Uri escapes Unicode hosts; browsers usually return their ASCII IDN form.
  final bytes = <int>[];
  for (var i = 0; i < host.length; i++) {
    if (host[i] == '%' && i + 2 < host.length) {
      final byte = int.tryParse(host.substring(i + 1, i + 3), radix: 16);
      if (byte != null) {
        bytes.add(byte);
        i += 2;
        continue;
      }
    }
    bytes.add(host.codeUnitAt(i));
  }
  return utf8
      .decode(bytes, allowMalformed: true)
      .toLowerCase()
      .split('.')
      .map((label) {
        return label.startsWith('xn--')
            ? _decodePunycode(label.substring(4)) ?? label
            : label;
      })
      .join('.');
}

// RFC 3492 decoding only: this never changes a fetch destination or DNS policy.
// Invalid or oversized labels retain their original identity instead of throwing.
String? _decodePunycode(String label) {
  if (label.isEmpty || label.length > 63) return null;
  final output = <int>[];
  var position = 0, value = 0, codePoint = 128, bias = 72;
  final delimiter = label.lastIndexOf('-');
  if (delimiter >= 0) {
    output.addAll(label.substring(0, delimiter).codeUnits);
    position = delimiter + 1;
  }
  while (position < label.length) {
    final previous = value;
    var weight = 1;
    for (var k = 36; ; k += 36) {
      if (position >= label.length) return null;
      final unit = label.codeUnitAt(position++);
      final digit = unit >= 97 && unit <= 122
          ? unit - 97
          : unit >= 48 && unit <= 57
          ? unit - 22
          : -1;
      if (digit < 0 || weight > 0x7fffffff ~/ 36) return null;
      value += digit * weight;
      if (value > 0x7fffffff) return null;
      final threshold = k <= bias ? 1 : (k >= bias + 26 ? 26 : k - bias);
      if (digit < threshold) break;
      weight *= 36 - threshold;
    }
    final count = output.length + 1;
    var delta = (value - previous) ~/ (previous == 0 ? 700 : 2);
    delta += delta ~/ count;
    var adapted = 0;
    while (delta > 455) {
      delta ~/= 35;
      adapted += 36;
    }
    bias = adapted + (36 * delta) ~/ (delta + 38);
    codePoint += value ~/ count;
    if (codePoint > 0x10ffff || (codePoint >= 0xd800 && codePoint <= 0xdfff)) {
      return null;
    }
    value %= count;
    output.insert(value, codePoint);
    value++;
  }
  return String.fromCharCodes(output).toLowerCase();
}
