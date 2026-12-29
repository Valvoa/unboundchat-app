// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:unboundchat/services/e2e/protocol/protocol.dart';

/// Synthetic legacy state with the entry counts and total bytes of a long-used install.
/// No production packet, identity key or private content is used.
String overgrownProtocolStateFixture(
  Map<String, dynamic> original, {
  int bytes = 8388568,
}) {
  final state = protocolMap(jsonDecode(jsonEncode(original)));
  final connector = state['list']['body']['connector']['id'] as String;
  String id(int i) => i.toRadixString(16).padLeft(32, '0');
  final rows = [
    for (var i = 1; i <= 1338; i++)
      {
        'seq': i,
        'id': id(i),
        'hash': 'cd' * 32,
        'recipients': [connector],
        'wire': 'ab' * 2700,
      },
  ];
  state['outbox'] = rows;
  state['sentIds'] = [for (var i = 1; i <= 1338; i++) id(i)];
  state['acked'] = {connector: 1338};
  state.remove('sendThrough');
  state.remove('ackReceipts');
  state.remove('pendingRequests');
  final replay = ReplayState(epoch: 1);
  for (var i = 1; i <= 2723; i++) {
    replay.accept(1, i, id(i), 'cd' * 32);
  }
  state['streams'] = {connector: replay.toJson(compact: false)};
  final missing = bytes - utf8.encode(jsonEncode(state)).length;
  if (missing < 0) throw StateError('Fixture exceeds requested size');
  for (var i = 0; i < rows.length; i++) {
    final padding =
        missing ~/ rows.length + (i < missing % rows.length ? 1 : 0);
    rows[i]['wire'] = '${rows[i]['wire']}${'a' * padding}';
  }
  return jsonEncode(state);
}
