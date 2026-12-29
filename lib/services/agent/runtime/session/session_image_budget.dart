// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../../../../features/agent/domain/runtime/session_message.dart';
import '../../../../services/api/openrouter/openrouter_client.dart';
import '../../../../services/file/attachment_capabilities.dart';

/// Selects recent distinct bytes once, even when tools saved new file copies.
class SessionImageBudget {
  final _resolved = <String, ImageAttachment>{};
  final _omitted = <SessionImagePart>{};
  final _keys = <SessionImagePart, String>{};
  final _attached = <String>{};

  /// Resolves only visible rows and retains the last four distinct images.
  Future<void> prepare(
    List<SessionMessage> rows,
    Future<ImageAttachment?> Function(SessionImagePart) resolve,
  ) async {
    for (final row in rows.reversed) {
      for (final part in row.content.reversed.whereType<SessionImagePart>()) {
        if (_keys.containsKey(part)) continue;
        if (_resolved.length == AttachmentCapabilities.maxImagesPerMessage) {
          _omitted.add(part);
          continue;
        }
        final image = await resolve(part);
        if (image == null) continue;
        final key = sha256.convert(base64Decode(image.base64Data)).toString();
        _keys[part] = key;
        // Copies with the same bytes share one retained payload. Keep searching
        // until four distinct, available sources have passed resolver checks.
        _resolved.putIfAbsent(key, () => image);
      }
    }
  }

  /// Retained bytes only; omitted and unavailable sources have no payload.
  ImageAttachment? image(SessionImagePart part) => _resolved[_keys[part]];

  /// A small model note replaces stale or duplicate image bytes.
  String? omission(SessionImagePart part) {
    if (_omitted.contains(part)) {
      return '[Older image omitted: ${part.file.path.display}; '
          'use vision_analyze to load it again.]';
    }
    final key = _keys[part];
    if (key == null) return null;
    if (!_attached.add(key)) {
      return '[Image already visible in this request: ${part.file.path.display}]';
    }
    return null;
  }
}
