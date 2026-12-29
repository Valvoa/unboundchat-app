// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import 'ui_block_base.dart';
import 'ui_block_registry.g.dart';

/// Versioned private drafts, bounded by their encoded UTF-8 size.
abstract final class UiBlockState {
  static const maxBytes = 32 * 1024;

  /// Stable across restarts and sensitive to every source byte.
  static String key(int ordinal, String source) =>
      '$ordinal:${sha256.convert(utf8.encode(source)).toString().substring(0, 16)}';

  /// Rejects corrupt or future formats rather than guessing at private data.
  static Map<String, dynamic> decode(String? text) {
    if (text == null || utf8.encode(text).length > maxBytes) return {};
    try {
      final value = jsonDecode(text);
      if (value is Map<String, dynamic> &&
          value['v'] == 1 &&
          value['blocks'] is Map<String, dynamic>) {
        return Map<String, dynamic>.of(value['blocks'] as Map<String, dynamic>);
      }
      return {};
    } on FormatException {
      AppLogger.instance.event(
        LogEvents.chatMessageMetadataParseDegraded,
        fields: {'phase': LogValue.token('ui_block_state')},
      );
      return {};
    }
  }

  /// Merges one block, evicting least recently edited entries first.
  static String? merge(String? text, String key, Map<String, dynamic>? state) {
    final blocks = decode(text)..remove(key);
    if (state != null && state.isNotEmpty) blocks[key] = state;
    while (blocks.isNotEmpty) {
      final encoded = jsonEncode({'v': 1, 'blocks': blocks});
      if (utf8.encode(encoded).length <= maxBytes) return encoded;
      blocks.remove(blocks.keys.first);
    }
    return null;
  }

  /// Accepts only fields owned by the current source and valid control values.
  static Map<String, dynamic> validate(UiBlock block, Object? saved) {
    if (saved is! Map) return {};
    final definition = uiBlockDefinitions
        .where((entry) => entry.accepts(block))
        .firstOrNull;
    return definition?.restoreState(block, saved) ?? {};
  }
}
