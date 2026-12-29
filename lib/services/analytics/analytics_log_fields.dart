// SPDX-License-Identifier: MIT
import 'dart:convert';

import '../logging/log_fields.dart';

final RegExp _fieldKeyPattern = RegExp(r'^[a-z][A-Za-z0-9]{0,31}$');
final RegExp _fieldStringPattern = RegExp(r'^[A-Za-z0-9_.+-]{1,80}$');

/// The one field allowed to exceed the 80-character value ceiling.
///
/// `trail` carries a bounded ring of recent event ids and their deltas, which
/// is ~400 characters for twenty entries. The server grants the same
/// exception for the same key (20260802140000_telemetry_trail_field.sql); if
/// this client-side validator did not match it, every trail would be dropped
/// here — taking the whole row with it — and the server allowance would never
/// be exercised.
const String _longFieldKey = 'trail';
final RegExp _longFieldStringPattern = RegExp(r'^[A-Za-z0-9_.+-]{1,1024}$');

bool analyticsLogFieldsValid(Map<String, dynamic> fields, {String? event}) {
  final snapshot = event == 'settings.snapshot.observed';
  if (snapshot && !isSettingsSnapshotFields(fields)) return false;
  if (fields.length > (snapshot ? settingsSnapshotKeys.length : 16)) {
    return false;
  }
  if (event == 'chat.turn.first_token' &&
      (!fields.keys
              .where((key) => key != 'trail')
              .every(
                (key) =>
                    fields[key] is String &&
                    isFirstTokenField(key, fields[key] as String),
              ) ||
          !{
            'route',
            'provider',
            'firstTokenMs',
            'promptTokens',
            'toolCalls',
          }.every(fields.containsKey))) {
    return false;
  }
  for (final entry in fields.entries) {
    if (!_fieldKeyPattern.hasMatch(entry.key) ||
        entry.key == 'event' ||
        entry.key == 'errorType') {
      return false;
    }
    final value = entry.value;
    if (value is String) {
      if (event == 'chat.turn.first_token' &&
          isFirstTokenField(entry.key, value)) {
        continue;
      }
      final pattern = entry.key == _longFieldKey
          ? _longFieldStringPattern
          : entry.key == 'model'
          ? RegExp(r'^[~A-Za-z0-9][A-Za-z0-9_./:+~-]{0,159}$')
          : _fieldStringPattern;
      if (!pattern.hasMatch(value)) return false;
    } else if (value is num) {
      if (!value.isFinite) return false;
    } else if (value is! bool) {
      return false;
    }
  }
  return _sqlJsonObjectByteLength(fields) <= 2048;
}

int _sqlJsonObjectByteLength(Map<String, dynamic> fields) {
  if (fields.isEmpty) return 2;
  var length = 2;
  var first = true;
  for (final entry in fields.entries) {
    if (!first) length += 2; // PostgreSQL JSONB text uses `, `.
    first = false;
    length += utf8.encode(jsonEncode(entry.key)).length;
    length += 2; // PostgreSQL JSONB text uses `: `.
    length += utf8.encode(jsonEncode(entry.value)).length;
  }
  return length;
}
