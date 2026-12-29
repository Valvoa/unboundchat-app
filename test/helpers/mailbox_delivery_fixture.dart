// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';

/// Recipient delivery state for doubles backed by retained connector outboxes.
/// Fetching alone retains copies; only a bounded, monotonic Erase releases them.
final class MailboxDeliveryFixture {
  final erasedThrough = <String, int>{};
  final _fetchedThrough = <String, int>{};

  String _stream(Map<String, dynamic> frame) =>
      '${frame['epoch']}:${frame['sender']}';

  Map<String, dynamic> batch(
    Map<String, dynamic> fetch,
    Map<String, dynamic> batch,
  ) {
    final stream = _stream(fetch);
    final envelopes = (batch['envelopes'] as List)
        .map(protocolMap)
        .where(
          (e) => (e['header']['seq'] as int) > (erasedThrough[stream] ?? 0),
        )
        .toList();
    for (final envelope in envelopes) {
      final seq = envelope['header']['seq'] as int;
      if (seq > (_fetchedThrough[stream] ?? 0)) {
        _fetchedThrough[stream] = seq;
      }
    }
    return {...batch, 'envelopes': envelopes};
  }

  Map<String, dynamic> erase(Map<String, dynamic> frame) {
    exact(frame, ['type', 'epoch', 'sender', 'through']);
    final stream = _stream(frame);
    final through = frame['through'] as int;
    expect(through, greaterThanOrEqualTo(erasedThrough[stream] ?? 0));
    expect(through, lessThanOrEqualTo(_fetchedThrough[stream] ?? 0));
    erasedThrough[stream] = through;
    return {'type': 'erased'};
  }
}
