// SPDX-License-Identifier: MIT
import 'dart:convert';

import '../../../../core/errors/exceptions.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';

import 'types/table/table.dart';
import 'ui_block_base.dart';
import 'ui_block_invalid.dart';
import 'ui_block_limits.dart';
import 'ui_block_registry.g.dart';
import 'ui_block_validation.dart' as v;
import 'ui_table_preview.dart';

/// Validates one payload from the registered native catalog. Rejections preserve the complete original source.
UiBlock parseUiBlock(String source, {String? impliedType}) {
  if (_sourceTooLarge(source)) {
    return UiBlockInvalid(
      reason: UiBlockInvalidReason.tooLarge,
      source: source,
      tablePreview: _oversizedTablePreview(source, impliedType: impliedType),
    );
  }
  String? title;
  Map<String, dynamic>? object;
  try {
    final decoded = jsonDecode(
      source,
      reviver: (key, value) {
        // Null object members mean absent. Keep array slots (notably empty
        // table cells), and let each type still enforce its required fields.
        if (value is Map<String, dynamic>) {
          // An alias fills only a missing wire type, never an invalid one.
          if (key == null && impliedType != null) {
            value.putIfAbsent('type', () => impliedType);
          }
          value.removeWhere((key, value) => value == null);
        }
        return value;
      },
    );
    if (decoded is! Map<String, dynamic>) {
      throw UiBlockInvalidReason.notAnObject;
    }
    object = decoded;
    final rawTitle = decoded['title'];
    if (rawTitle is String) title = v.trim(rawTitle, 200);
    return _parse(decoded);
    // log-hygiene: ignore malformed JSON is returned as UiBlockInvalid for the renderer's visible raw-source fallback
  } on FormatException {
    return UiBlockInvalid(
      reason: UiBlockInvalidReason.malformedJson,
      source: source,
    );
  } on UiBlockInvalidReason catch (reason) {
    final type = object?['type'];
    final knownType = uiBlockDefinitions.any((entry) => entry.type == type);
    final tabs = object?['tabs'];
    final lengths = type == 'tabs' && tabs is List
        ? tabs
              .whereType<Map>()
              .map((tab) => tab['content'])
              .whereType<String>()
              .map((text) => text.trim().runes.length)
        : const Iterable<int>.empty();
    final maxLength = lengths.fold<int>(
      0,
      (max, length) => length > max ? length : max,
    );
    AppLogger.instance.event(
      LogEvents.chatBlockValidationDegraded,
      fields: {
        'blockType': LogValue.token(knownType ? type as String : 'unknown'),
        'reason': LogValue.name(reason),
        if (type == 'tabs' && maxLength > 800) ...{
          'actualCount': LogValue.count(maxLength),
          'limit': LogValue.count(800),
        },
        'errorCode': LogValue.errorCode(AppErrorCode.chatPreviewInvalid),
        'errorRuntimeType': LogValue.errorType(const FormatException()),
      },
    );
    return UiBlockInvalid(
      reason: reason,
      source: source,
      title: title,
      tablePreview: reason == UiBlockInvalidReason.tooMany
          ? _tablePreview(object)
          : null,
    );
  }
}

// Count UTF-8 bytes without allocating a second copy on the UI isolate.
bool _sourceTooLarge(String source) {
  const limit = UiBlockLimits.maxSourceBytes;
  var bytes = source.length;
  if (bytes > limit) return true;
  if (bytes * 3 <= limit) return false;
  for (var i = 0; i < source.length; i++) {
    final unit = source.codeUnitAt(i);
    if (unit <= 0x7f) continue;
    bytes += unit <= 0x7ff ? 1 : 2;
    if (unit >= 0xd800 && unit <= 0xdbff && i + 1 < source.length) {
      final next = source.codeUnitAt(i + 1);
      if (next >= 0xdc00 && next <= 0xdfff) i++;
    }
    if (bytes > limit) return true;
  }
  return false;
}

UiTableBlock? _oversizedTablePreview(String source, {String? impliedType}) {
  try {
    return _tablePreview(readUiTablePrefix(source, impliedType: impliedType));
    // log-hygiene: ignore corrupt preview keeps the existing visible unavailable/source fallback
  } on FormatException {
    return null;
  }
}

UiTableBlock? _tablePreview(Map<String, dynamic>? map) {
  if (map == null || map['type'] != 'table' || map['rows'] is! List) {
    return null;
  }
  try {
    return _parse({
          ...map,
          'rows': (map['rows'] as List)
              .take(UiBlockLimits.previewRows)
              .toList(),
        })
        as UiTableBlock;
    // log-hygiene: ignore invalid preview keeps the existing visible unavailable/source fallback
  } on UiBlockInvalidReason {
    return null;
  }
}

UiBlock _parse(Map<String, dynamic> map) {
  if (map.containsKey('v')) {
    if (map['v'] is! int) throw UiBlockInvalidReason.wrongType;
    // Wire version stays 1. Capability v2 extends the type catalog, not JSON.
    if (map['v'] != 1) throw UiBlockInvalidReason.unsupportedVersion;
  }
  final type = v.text(map, 'type', truncate: false);
  final definition = uiBlockDefinitions
      .where((entry) => entry.type == type)
      .firstOrNull;
  if (definition == null) {
    // Keep the v1 rejection order even for a future type with malformed metadata.
    v.optionalText(map, 'title');
    throw UiBlockInvalidReason.unknownType;
  }
  return definition.parse(map);
}
