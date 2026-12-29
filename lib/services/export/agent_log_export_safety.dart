// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../../core/utils/sensitive_data_redactor.dart';
import '../../features/agent/domain/agent_external_action_draft.dart';
import 'agent_log_export_reconstruct.dart';

/// Cleans private diagnostic content before it enters any ZIP member.
class AgentLogSafety {
  /// Full content still obeys the private trace's 64 KiB text ceiling.
  const AgentLogSafety({required this.fullContent});

  /// Whether to retain larger text selections.
  final bool fullContent;

  /// Byte ceiling per argument/result, including nested JSON values.
  int get contentLimit => fullContent ? 64 * 1024 : 2 * 1024;

  static final _secretKey = RegExp(
    r'authorization|cookie|password|passwd|passphrase|secret|credential|'
    r'bearer|apikey|accesstoken|refreshtoken|authtoken|sessiontoken|'
    r'privatekey|clientkey|^token$|^headers$|^key$|^auth$|^username$|^pass$|^pwd$',
    caseSensitive: false,
  );
  static final _header = RegExp(
    r'''((?:authorization|proxy-authorization|set-cookie|cookie|x-api-key)["']?\s*[:=])[^\r\n]+''',
    caseSensitive: false,
  );
  static final _secretText = RegExp(
    r'''((?:authorization|proxy-authorization|set-cookie|cookie|api[_-]?key|access[_-]?token|refresh[_-]?token|password|secret|credentials?|key|sig(?:nature)?)["']?\s*[=:]\s*)(?:"[^"\r\n]*"|'[^'\r\n]*'|[^\r\n,;}&]+)''',
    caseSensitive: false,
  );
  static final _binaryText = RegExp(
    r'data:(?:image/|audio/|application/pdf)[^\s"\x27]*|'
    r'(?:iVBORw0KGgo|JVBERi0|R0lGOD|/9j/|UklGR|SUQz)[A-Za-z0-9+/=]+|'
    r'(?<![A-Za-z0-9+/])[A-Za-z0-9+/]{256,}={0,2}',
    caseSensitive: false,
  );
  static final _binaryKey = RegExp(
    r'^(bytes|base64|b64_json|binary|inline_?data|data_?url|'
    r'(?:image|audio|pdf)(?:_?bytes|_?base64|_?data)?)$',
    caseSensitive: false,
  );

  /// Hashes that would let a reader test a guess of the hidden recipients.
  static const _emailMatchKeys = {
    agentEmailMatchWhoSubjectKey,
    agentEmailMatchWhoTextKey,
    agentEmailMatchSubjectTextKey,
  };
  static const _identifierKeys = {
    'runId',
    'parentRunId',
    'childRunId',
    'sessionId',
    'conversationId',
    'callId',
    'parentCallId',
    'generationId',
  };

  /// Redacts maps recursively, including JSON encoded inside strings.
  Object? clean(Object? value, {String key = ''}) {
    final safe = _clean(value, key: key);
    if (!const {
      'arguments',
      'result',
      'content',
      'reasoning',
      'metadata',
      'savedStep',
      'display',
      'query',
    }.contains(key)) {
      return safe;
    }
    final encoded = safe is String ? safe : jsonEncode(safe);
    return utf8.encode(encoded).length <= contentLimit
        ? safe
        : bound(encoded, contentLimit);
  }

  Object? _clean(Object? value, {String key = ''}) {
    if (_emailMatchKeys.contains(key) ||
        _secretKey.hasMatch(key.replaceAll(RegExp(r'[^a-zA-Z0-9]'), ''))) {
      return '[REDACTED]';
    }
    if (_binaryKey.hasMatch(key) || value is List<int>) {
      return '[binary omitted]';
    }
    if (value is Map) {
      final media = RegExp(
        r'^(image|audio|application/pdf)',
        caseSensitive: false,
      );
      final type = [
        value['type'],
        value['mimeType'],
        value['mime'],
        value['mime_type'],
        value['contentType'],
        value['content_type'],
        value['media_type'],
      ].whereType<String>().where(media.hasMatch).firstOrNull;
      return {
        for (final entry in value.entries)
          text(entry.key.toString()):
              type != null &&
                  const {
                    'data',
                    'body',
                    'buffer',
                    'content',
                    'result',
                    'payload',
                    'raw',
                  }.contains(entry.key)
              ? '[binary omitted]'
              : clean(entry.value, key: entry.key.toString()),
      };
    }
    if (value is List) return value.map((item) => clean(item)).toList();
    if (value is String) {
      // These are links, not free text. Keep canonical UUIDs stable while the
      // shared logging redactor continues to scrub UUIDs in private content.
      if (_identifierKeys.contains(key) &&
          RegExp(
            r'^[0-9a-fA-F]{8}-(?:[0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}$',
          ).hasMatch(value)) {
        return value;
      }
      final trimmed = value.trimLeft();
      if (_identifierKeys.contains(key) &&
          !trimmed.startsWith('{') &&
          !trimmed.startsWith('[')) {
        final safe = text(value);
        // A shared redaction marker would merge distinct calls. A stable
        // opaque digest keeps their links without exporting the sensitive ID.
        return safe == value
            ? value
            : 'redacted-id:${sha256.convert(utf8.encode(value))}';
      }
      if (trimmed.startsWith('{') || trimmed.startsWith('[')) {
        final decoded = decodeAgentLogJson(value);
        return decoded is String
            ? text(decoded)
            : text(jsonEncode(clean(decoded, key: key)));
      }
      return text(value);
    }
    return value;
  }

  /// Strips credentials before applying a UTF-8 byte limit.
  String text(String value, {int? limit}) {
    final noBinary = value
        .replaceAll(_binaryText, '[binary omitted]')
        .replaceAllMapped(
          RegExp(r'([a-z][a-z0-9+.-]*://)[^\s/@?#]+@', caseSensitive: false),
          (match) => '${match[1]}[REDACTED]@',
        );
    final noHeaders = noBinary.replaceAllMapped(
      _header,
      (match) => '${match[1]} [REDACTED]',
    );
    final stripped = noHeaders.replaceAllMapped(
      _secretText,
      (match) => '${match[1]}[REDACTED]',
    );
    final redacted = SensitiveDataRedactor.redact(stripped);
    return bound(redacted, limit ?? contentLimit);
  }

  /// Limits the complete argument or result, rather than each JSON leaf.
  Object? content(Object? value) {
    return clean(value, key: 'content');
  }

  /// Keeps UTF-8 intact and makes every truncation visible.
  static String bound(String text, int bytes) {
    final encoded = utf8.encode(text);
    if (encoded.length <= bytes) return text;
    const marker = '\n[truncated at export content limit]';
    var retained = bytes - utf8.encode(marker).length;
    if (retained < 0) retained = 0;
    while (retained > 0 && (encoded[retained] & 0xc0) == 0x80) {
      retained--;
    }
    return '${utf8.decode(encoded.sublist(0, retained))}$marker';
  }
}
