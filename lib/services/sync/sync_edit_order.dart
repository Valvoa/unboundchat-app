// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'package:crypto/crypto.dart';

/// Shared runtime-v2 conflict policy: edit time, deletion, stable fingerprint.
/// Server upload time is only a fallback for payloads without an edit time.
bool syncLocalEditWins({
  required Map<String, Object?> local,
  required bool localDeleted,
  required Map<String, Object?> remote,
  required bool remoteDeleted,
  Object? remoteUpdatedAt,
}) {
  DateTime? date(Object? value) =>
      value is String ? DateTime.tryParse(value)?.toUtc() : null;
  final mine = date(local['updated_at']);
  final theirs = date(remote['updated_at']) ?? date(remoteUpdatedAt);
  if (mine != null && theirs != null) {
    final order = mine.compareTo(theirs);
    if (order != 0) return order > 0;
  } else if (mine != null || theirs != null) {
    return mine != null;
  }
  if (localDeleted != remoteDeleted) return localDeleted;
  String fingerprint(Map<String, Object?> payload, bool deleted) {
    final keys = payload.keys.toList()..sort();
    return sha256
        .convert(
          utf8.encode(
            jsonEncode([
              deleted,
              for (final key in keys) [key, payload[key]],
            ]),
          ),
        )
        .toString();
  }

  return fingerprint(
        local,
        localDeleted,
      ).compareTo(fingerprint(remote, remoteDeleted)) >=
      0;
}
