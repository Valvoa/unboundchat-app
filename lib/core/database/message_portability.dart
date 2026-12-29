// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:drift/drift.dart';

import '../../services/logging/app_logger.dart';
import '../../services/logging/log_events.dart';
import 'database.dart';

const _hermesTransferBindingKey = 'hermesTransferBinding';
const _messageAuthorityPageSize = 128;

/// Removes original device-only authority from a portable message copy.
///
/// No-marker, malformed and non-object metadata stays byte-for-byte unchanged.
/// A marker-bearing object loses every top-level occurrence of the reserved
/// member, including escaped key spellings. Other members retain their original
/// JSON value text, numeric precision, duplicate keys and nested fields.
String? portableMessageRequestMetadata(String? encoded) {
  if (encoded == null || encoded.isEmpty) return encoded;
  final Object? decoded;
  try {
    decoded = jsonDecode(encoded);
  } on FormatException {
    // Preserve legacy bytes without logging their contents or decoder error.
    AppLogger.instance.event(LogEvents.storagePortableMetadataDecodeDegraded);
    return encoded;
  }
  if (decoded is! Map<String, dynamic> ||
      !decoded.containsKey(_hermesTransferBindingKey)) {
    return encoded;
  }

  // The standard decoder validates the complete document first. This bounded
  // token walk only identifies its top-level member spans; re-encoding unknown
  // values would discard duplicate fields or round otherwise valid numbers.
  var cursor = _skipWhitespace(encoded, 0) + 1;
  final portable = StringBuffer('{');
  var retained = false;
  while (true) {
    cursor = _skipWhitespace(encoded, cursor);
    if (encoded.codeUnitAt(cursor) == 0x7d) break;
    final memberStart = cursor;
    final keyEnd = _stringEnd(encoded, cursor);
    final key = jsonDecode(encoded.substring(cursor, keyEnd));
    cursor = _skipWhitespace(encoded, keyEnd) + 1; // validated colon
    final memberEnd = _valueEnd(encoded, cursor);
    if (key != _hermesTransferBindingKey) {
      if (retained) portable.write(',');
      portable.write(encoded.substring(memberStart, memberEnd));
      retained = true;
    }
    cursor = _skipWhitespace(encoded, memberEnd);
    if (encoded.codeUnitAt(cursor) == 0x7d) break;
    cursor++; // validated member separator
  }
  return (portable..write('}')).toString();
}

int _skipWhitespace(String text, int cursor) {
  while (cursor < text.length) {
    final unit = text.codeUnitAt(cursor);
    if (unit != 0x20 && unit != 0x09 && unit != 0x0a && unit != 0x0d) break;
    cursor++;
  }
  return cursor;
}

int _stringEnd(String text, int cursor) {
  cursor++; // opening quote of an already validated JSON string
  while (true) {
    final unit = text.codeUnitAt(cursor++);
    if (unit == 0x22) return cursor;
    if (unit == 0x5c) cursor++; // skip the escaped character
  }
}

int _valueEnd(String text, int cursor) {
  var depth = 0;
  while (true) {
    final unit = text.codeUnitAt(cursor);
    if (unit == 0x22) {
      cursor = _stringEnd(text, cursor);
      continue;
    }
    if (depth == 0 && (unit == 0x2c || unit == 0x7d)) return cursor;
    if (unit == 0x7b || unit == 0x5b) depth++;
    if (unit == 0x7d || unit == 0x5d) depth--;
    cursor++;
  }
}

/// Scrubs only an owned detached portable, restore or adoption candidate.
///
/// The caller owns the transaction and must never pass the live source DB or a
/// local rollback/recovery snapshot. At most 128 IDs and one metadata value are
/// retained per page; each row is visited once and only changed rows are written.
/// Legacy schemas without request metadata remain supported. Content, history,
/// message IDs, sync IDs and unrelated metadata are unchanged.
Future<void> stripDeviceLocalMessageAuthority(
  AppDatabase candidate, {
  void Function()? requireCurrent,
}) async {
  requireCurrent?.call();
  // Cleanup debt describes this installation, never a portable file owner.
  if (await candidate.tableExists('local_file_cleanup_intents')) {
    await candidate.customStatement('DELETE FROM local_file_cleanup_intents');
  }
  if (await candidate.columnExists('messages', 'request_metadata')) {
    await _stripMessageRequestAuthority(
      candidate,
      requireCurrent: requireCurrent,
    );
  }
  if (await candidate.columnExists(
    'hermes_message_media',
    'original_transfer_authority',
  )) {
    await _stripReceiptAuthority(candidate, requireCurrent: requireCurrent);
  }
  requireCurrent?.call();
}

Future<void> _stripMessageRequestAuthority(
  AppDatabase candidate, {
  void Function()? requireCurrent,
}) async {
  int? afterId;
  while (true) {
    requireCurrent?.call();
    final ids = await candidate
        .customSelect(
          'SELECT id FROM messages ${afterId == null ? '' : 'WHERE id > ?'} '
          'ORDER BY id LIMIT $_messageAuthorityPageSize',
          variables: [if (afterId != null) Variable<int>(afterId)],
        )
        .get();
    if (ids.isEmpty) return;
    for (final row in ids) {
      requireCurrent?.call();
      final id = row.read<int>('id');
      final metadata = await candidate
          .customSelect(
            'SELECT request_metadata FROM messages WHERE id = ?',
            variables: [Variable<int>(id)],
          )
          .getSingle();
      final original = metadata.data['request_metadata'];
      if (original is String) {
        final portable = portableMessageRequestMetadata(original);
        if (portable == null) {
          throw StateError('Portable message metadata unavailable');
        }
        requireCurrent?.call();
        if (portable != original) {
          final changed = await candidate.customUpdate(
            'UPDATE messages SET request_metadata = ? '
            'WHERE id = ? AND request_metadata = ?',
            variables: [
              Variable<String>(portable),
              Variable<int>(id),
              Variable<String>(original),
            ],
            updates: {candidate.messages},
          );
          if (changed != 1) {
            throw StateError('Portable message candidate changed');
          }
        }
      }
      afterId = id;
    }
  }
}

// The entire reviewed receipt column is device authority, unlike arbitrary
// message metadata. Clear it only in a detached portable candidate, including
// malformed old values; preserve every receipt identity, retry and disposition.
Future<void> _stripReceiptAuthority(
  AppDatabase candidate, {
  void Function()? requireCurrent,
}) async {
  int? afterId;
  while (true) {
    requireCurrent?.call();
    final ids = await candidate
        .customSelect(
          'SELECT id FROM hermes_message_media WHERE original_transfer_authority IS NOT NULL '
          '${afterId == null ? '' : 'AND id > ?'} ORDER BY id LIMIT $_messageAuthorityPageSize',
          variables: [if (afterId != null) Variable<int>(afterId)],
        )
        .get();
    if (ids.isEmpty) return;
    for (final row in ids) {
      requireCurrent?.call();
      final id = row.read<int>('id');
      final changed = await candidate.customUpdate(
        'UPDATE hermes_message_media SET original_transfer_authority = NULL '
        'WHERE id = ? AND original_transfer_authority IS NOT NULL',
        variables: [Variable<int>(id)],
        updates: {candidate.hermesMessageMedia},
      );
      if (changed != 1) throw StateError('Portable receipt candidate changed');
      afterId = id;
    }
  }
}
