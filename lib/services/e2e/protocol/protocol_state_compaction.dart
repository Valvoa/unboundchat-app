// SPDX-License-Identifier: MIT
import 'protocol.dart';

/// Only authenticated, durably committed per-recipient ACKs permit eviction.
/// Relay Stored/fetch cursors never enter this calculation. Allocation survives
/// an empty outbox; the latest exact ACK remains verifiable after wire eviction.
bool compactProtocolState(Map<String, dynamic> state) {
  var changed = false;
  if (state['outbox'] case final List rows) {
    // Reply correlation outlives transport delivery. Migrate only fingerprints,
    // never ciphertext; terminal application consumption removes new entries.
    if (!state.containsKey('pendingRequests')) {
      state['pendingRequests'] = <String, dynamic>{
        for (final row in rows)
          if (row['requestId'] != null && row['requestHash'] != null)
            row['requestId'] as String: {
              'requestHash': row['requestHash'],
              'epoch': state['list']['body']['epoch'],
            },
      };
      changed = true;
    }
    final acked = Map<String, int>.from(state['acked'] as Map? ?? {});
    final receipts = Map<String, dynamic>.from(
      state['ackReceipts'] as Map? ?? {},
    );
    var through = state['sendThrough'] as int? ?? 0;
    final retained = <dynamic>[];
    for (final row in rows) {
      final seq = row['seq'] as int;
      if (seq > through) through = seq;
      final recipients = row['recipients'] as List;
      for (final recipient in recipients) {
        if (acked[recipient] == seq) {
          receipts[recipient as String] = {
            'through': seq,
            'envelope_id': row['id'],
            'envelope_hash': row['hash'],
          };
        }
      }
      if (recipients.isEmpty ||
          recipients.any((id) => (acked[id] ?? 0) < seq)) {
        retained.add(row);
      }
    }
    if (state['sendThrough'] != through || retained.length != rows.length) {
      changed = true;
    }
    state['sendThrough'] = through;
    state['outbox'] = retained;
    state['sentIds'] = [for (final row in retained) row['id']];
    state['ackReceipts'] = receipts;
  }
  if (state['streams'] case final Map streams) {
    for (final sender in streams.keys) {
      final stream = protocolMap(streams[sender]);
      if (stream.containsKey('ids')) {
        streams[sender] = ReplayState.fromJson(stream).toJson();
        changed = true;
      }
    }
  }
  return changed;
}
