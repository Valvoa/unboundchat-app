// SPDX-License-Identifier: MIT
part of 'trusted_add_auto_joiner.dart';

/// Reserved Pair routing keeps one reader independently of signed HTTP reads.
extension _TrustedAddAutoJoinerPair on TrustedAddAutoJoiner {
  Map<String, dynamic> _connector(Map<String, dynamic> op) {
    final q = op['publicQr'];
    return {
      'id': q['connector_id'],
      'key_id': q['connector_key_id'],
      'sign_key': q['connector_sign'],
      'enc_key': q['connector_enc'],
      'admin': false,
    };
  }

  void _send(HermesMailboxSession socket, Map<String, dynamic> frame) {
    final id = frame['envelope']['header']['id'] as String;
    if (_sentOnSocket.contains(id)) return;
    socket.send(frame);
    _sentOnSocket.add(id);
  }

  Future<HermesMailboxSession> _connect(Map<String, dynamic> op) async {
    if (_socket == null) {
      _sentOnSocket.clear();
      _socket = await connect(protocolMap(op['publicQr']), _keys!);
    }
    return _socket!;
  }

  Future<Map<String, dynamic>> _next(
    String operation,
    Map<String, dynamic> op,
  ) async {
    try {
      for (var i = 0; i < 16; i++) {
        final frame = await _socket!.next();
        if (frame['type'] == 'error') protocolFail('delivery_unknown');
        final payload = await _open(frame, op);
        if (payload['operation'] == operation) {
          return {...payload, 'frame': frame};
        }
        if (frame['type'] == 'add_auto_notice') {
          await _notice(payload);
          continue;
        }
        // An exact earlier page/challenge can replay after reconnect. Its
        // saved verifier either deduplicates it or refuses changed bytes.
        if (payload['operation'] == 'chain_result') {
          await _session!.chainPage(
            protocolMap(payload['body']),
            op['generation'],
            frame: frame,
          );
        } else if (payload['operation'] != 'challenge') {
          protocolFail('invalid_shape');
        }
      }
      return protocolFail('limit_exceeded');
    } on Object {
      // _run owns the content-free operation outcome. Retire before another
      // refresh can own this reader or consume an unknown late response.
      await _socket?.close();
      _socket = null;
      rethrow;
    }
  }

  Future<Map<String, dynamic>> _open(
    Map<String, dynamic> frame,
    Map<String, dynamic> op,
  ) async => openTrustedAddAuto(
    frame,
    connector: _connector(op),
    device: protocolMap(op['device']),
    recipient: await _keys!.recipient(),
    binding: op['publicQr']['binding'],
    group: op['group'],
    pair: op['pairId'],
  );

  Future<void> _listen(
    HermesMailboxSession socket,
    Map<String, dynamic> op,
  ) async {
    final trace = AddAutoTrace(AddAutoOperation.notice, AddAutoSide.joiner);
    try {
      while (!_closed && identical(_socket, socket)) {
        final frame = await socket.next();
        final payload = await _open(frame, op);
        if (frame['type'] == 'add_auto_notice') {
          await _notice(payload);
        } else if (payload['operation'] != 'challenge' &&
            payload['operation'] != 'chain_result') {
          protocolFail('invalid_shape');
        }
      }
      trace.finish();
      // log-hygiene: ignore AddAutoTrace.failed emits the registered operation outcome, typed error and stable content-free code.
    } on Object catch (error) {
      trace.failed(error);
      await socket.close();
      if (identical(_socket, socket)) _socket = null;
      _refresh?.notice();
    }
  }

  Future<void> _notice(Map<String, dynamic> payload) async {
    if (payload['operation'] == 'plan_start') {
      final op = await _op();
      if (!_rejected && op['creationDisabled'] != true) {
        await _session!.planStart(
          protocolMap(payload['body']),
          op['generation'],
        );
      }
    }
    await _store!.transaction((s) async {
      final notices = protocolMap(
        s['addAuto']['notices'] ?? <String, dynamic>{},
      );
      notices[payload['operation']] = payload;
      s['addAuto']['notices'] = notices;
    });
    _refresh?.notice();
  }
}
