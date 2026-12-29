// SPDX-License-Identifier: MIT
part of 'agent_run_repository.dart';

String? sanitizeAgentSourceUrl(String? rawUrl) {
  if (rawUrl == null) return null;
  final trimmed = rawUrl.trim();
  if (trimmed.isEmpty || trimmed.length > 2048 || _hasControlChars(trimmed)) {
    return null;
  }
  final uri = Uri.tryParse(trimmed);
  if (uri == null || !uri.hasScheme) return null;
  final scheme = uri.scheme.toLowerCase();
  if (scheme != 'http' && scheme != 'https') return null;
  if (uri.host.isEmpty) return null;
  if (uri.userInfo.isNotEmpty || _isBlockedSourceHost(uri.host)) return null;
  final safe = Uri(
    scheme: scheme,
    host: uri.host,
    port: _explicitPort(uri),
    path: uri.path,
  );
  return safe.toString();
}

String? _boundedSourceText(String? value, int maxChars) {
  final normalized = _normalizeSafeText(value);
  if (normalized == null) return null;
  return normalized.length > maxChars
      ? normalized.substring(0, maxChars)
      : normalized;
}

Map<String, dynamic>? _safeSourceMetadata(Map<String, dynamic>? metadata) {
  if (metadata == null || metadata.isEmpty) return null;
  const allowed = {
    'contentCharCount',
    'contentType',
    'durationMs',
    'fetchedAt',
    'resultCount',
    'source',
    'statusCode',
  };
  final safe = <String, dynamic>{};
  for (final entry in metadata.entries) {
    if (!allowed.contains(entry.key)) continue;
    final value = entry.value;
    if (value == null || value is num || value is bool) {
      safe[entry.key] = value;
    } else if (value is String) {
      safe[entry.key] = _boundedSourceText(value, 80);
    }
  }
  return safe.isEmpty ? null : safe;
}

String? _normalizeSafeText(String? value) {
  if (value == null) return null;
  final buffer = StringBuffer();
  var pendingSpace = false;
  for (var i = 0; i < value.length; i++) {
    final code = value.codeUnitAt(i);
    if (code < 0x20 || code == 0x7F) {
      if (!pendingSpace) {
        buffer.write(' ');
        pendingSpace = true;
      }
      continue;
    }
    if (code == 0x20 || code == 0x09) {
      if (!pendingSpace) {
        buffer.write(' ');
        pendingSpace = true;
      }
      continue;
    }
    buffer.writeCharCode(code);
    pendingSpace = false;
  }
  final text = buffer.toString().trim();
  return text.isEmpty ? null : text;
}

bool _hasControlChars(String value) {
  for (var i = 0; i < value.length; i++) {
    final code = value.codeUnitAt(i);
    if (code < 0x20 || code == 0x7F) return true;
  }
  return false;
}

int? _explicitPort(Uri uri) {
  if (!uri.hasPort) return null;
  final defaultPort = uri.scheme.toLowerCase() == 'https' ? 443 : 80;
  return uri.port == defaultPort ? null : uri.port;
}

bool _isBlockedSourceHost(String host) {
  final normalized = host.toLowerCase();
  if (normalized == 'localhost' ||
      normalized.endsWith('.localhost') ||
      normalized == '0' ||
      normalized == '::' ||
      normalized == '::1') {
    return true;
  }
  final address = InternetAddress.tryParse(normalized);
  if (address == null) return false;
  if (address.type == InternetAddressType.IPv4) {
    final parts = normalized.split('.');
    if (parts.length != 4) return true;
    final octets = parts.map(int.tryParse).toList(growable: false);
    if (octets.any((part) => part == null)) return true;
    final first = octets[0]!;
    final second = octets[1]!;
    return first == 0 ||
        first == 10 ||
        first == 127 ||
        (first == 100 && second >= 64 && second <= 127) ||
        (first == 169 && second == 254) ||
        (first == 172 && second >= 16 && second <= 31) ||
        (first == 192 && second == 168) ||
        first >= 224;
  }
  final compact = normalized.replaceAll('[', '').replaceAll(']', '');
  return compact == '::1' ||
      compact == '::' ||
      compact.startsWith('fc') ||
      compact.startsWith('fd') ||
      compact.startsWith('fe80');
}
