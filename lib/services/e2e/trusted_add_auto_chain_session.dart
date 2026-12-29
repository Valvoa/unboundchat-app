// SPDX-License-Identifier: MIT
part of 'trusted_add_auto_session.dart';

/// Selected Pair traffic is a protected journal, independent of App admission.
extension TrustedAddAutoChainSession on TrustedAddAutoSession {
  Future<void> saveTicketContext(Map<String, dynamic> result, int generation) =>
      _trace(
        AddAutoOperation.chain,
        () => store.transaction((state) async {
          // A saved ticket response establishes read context only. Creation
          // rollback must not strand an admitted packet before outcome lookup.
          final op = _readContext(state, generation);
          final recovery = protocolMap(op['cancelRecovery'] ?? op);
          final rejected =
              op['fence'] != null || await _rejected(op, generation);
          await TrustedAddAuto.verifyTicketContext(
            result,
            protocolMap(recovery['ticket']),
            protocolMap(recovery['ticketRequest']),
            // Historical context grants only saved read/cancel rights. The
            // independent monotonic gate remains closed for all positive work.
            rejected || op['creationDisabled'] == true
                ? recovery['ticket']['issued'] as int
                : now(),
          );
          final old = op['result'];
          if (old != null && canonicalString(old) != canonicalString(result)) {
            protocolFail('idempotency_conflict');
          }
          _readContext(state, generation);
          if (op['groupTerminal'] != null) protocolFail('idempotency_conflict');
          op['packetDisposition'] = 'reserved';
          op['result'] = result;
          op['offer'] = result['body']['offer'];
          op['request'] = result['body']['offer_request'];
          final qr = op['offer']['body']['invitation']['body']['qr'];
          if (Uri.parse(qr['url']).replace(scheme: 'https').origin !=
              recovery['ticket']['origin']) {
            protocolFail('scope_mismatch');
          }
          op['pairId'] = qr['pair_id'];
          op['offerHash'] = await TrustedAddAuto.hash(op['offer']);
          final publicQr = protocolMap(jsonDecode(jsonEncode(qr)))
            ..remove('secret');
          op['publicQr'] = publicQr;
          op['chainPrefix'] ??= <Object?>[];
          if (rejected || op['creationDisabled'] == true) {
            await _recoveryCancel(op);
            if (rejected) _eraseBearer(op);
          }
        }),
      );

  Future<Map<String, dynamic>> _chainScope(Map<String, dynamic> op) async => {
    ...TrustedAddAuto.mode,
    'group_id': op['group'],
    'binding': op['request']['body']['binding'],
    'pair_id': op['pairId'],
    'offer_hash': op['offerHash'],
    'invitation_hash': await TrustedAddAuto.hash(
      op['offer']['body']['invitation'],
    ),
  };

  Future<Map<String, dynamic>> chainRequest(int generation) => _trace(
    AddAutoOperation.chain,
    () => store.transaction((state) async {
      final op = await _current(state, generation);
      if (owner || op['hello'] != null) protocolFail('pair_used');
      if (op['chainRequest'] != null) {
        return protocolMap(op['chainRequest']['frame']);
      }
      final prefix = op['chainPrefix'] as List;
      if (prefix.length >= op['offer']['body']['invitation']['body']['epoch']) {
        protocolFail('list_rollback');
      }
      final exchanges = op['chainExchanges'] as List? ?? [];
      if (exchanges.length >= 6) protocolFail('limit_exceeded');
      final id = hex(randomBytes(16));
      final body = {
        ...await _chainScope(op),
        'request_id': id,
        'device': op['device'],
        'after_epoch': prefix.length,
      };
      final frame = await _sealPair(op, 'chain_request', body, id: id);
      if (canonical(frame).length > 10000) protocolFail('limit_exceeded');
      // Keep the handshake reserve even when refused observations use slots.
      final bytes = exchanges.fold<int>(0, (n, e) => n + (e['bytes'] as int));
      if (bytes + canonical(frame).length + 150000 + 600000 > 1048576) {
        protocolFail('limit_exceeded');
      }
      await _current(state, generation);
      op['chainRequest'] = {'body': body, 'frame': frame};
      return frame;
    }),
  );

  /// Whole-page validation and prefix/ciphertext receipts commit together.
  /// The caller authenticates Pair before passing this plaintext boundary.
  Future<bool> chainPage(
    Map<String, dynamic> page,
    int generation, {
    Map<String, dynamic>? frame,
  }) => _trace(AddAutoOperation.chain, () async {
    final complete = await store.transaction((state) async {
      final op = await _current(state, generation);
      TrustedAddAutoAdapter.checkBootstrap({
        'kind': 'trusted_add_auto_v1',
        'revision': 7,
        'operation': 'chain_result',
        'body': page,
      });
      final exchanges = List<dynamic>.from(op['chainExchanges'] as List? ?? []);
      final digest = await TrustedAddAuto.hash(page);
      final repeats = exchanges.where(
        (e) => e['request']['request_id'] == page['request_id'],
      );
      if (repeats.isNotEmpty) {
        final old = repeats.single;
        if (old['hash'] != digest) protocolFail('idempotency_conflict');
        if (op['chainRequest'] != null && old['result']['error'] != null) {
          protocolFail('receipt_mismatch');
        }
        return op['chainComplete'] == true;
      }
      final saved = protocolMap(op['chainRequest']);
      final request = protocolMap(saved['body']);
      TrustedAddAutoSession.match(page, {
        ...await _chainScope(op),
        'request_id': request['request_id'],
        'after_epoch': request['after_epoch'],
      });
      final prefix = (op['chainPrefix'] as List).map(protocolMap).toList();
      if (request['after_epoch'] != prefix.length) {
        protocolFail('list_rollback');
      }
      if (frame != null && canonical(frame).length > 150000) {
        protocolFail('limit_exceeded');
      }
      final size =
          canonical(saved['frame']).length +
          (frame == null ? _responseSize(page, op) : canonical(frame).length);
      if (exchanges.length >= 6 ||
          exchanges.fold<int>(0, (n, e) => n + (e['bytes'] as int)) +
                  size +
                  600000 >
              1048576) {
        protocolFail('limit_exceeded');
      }
      if (page['error'] == null) {
        final next = [...prefix, ...(page['lists'] as List).map(protocolMap)];
        final invitation = protocolMap(op['offer']['body']['invitation']);
        final head = invitation['body']['epoch'] as int;
        if (next.length > head || page['more'] != (next.length < head)) {
          protocolFail('list_rollback');
        }
        Map<String, dynamic>? previous;
        final root = invitation['body']['owner_key'] as String;
        final qr = invitation['body']['qr'];
        for (final list in next) {
          await verifyDeviceList(list, root, previous);
          TrustedAddAutoSession.match(protocolMap(list['body']), {
            'binding': qr['binding'],
          });
          TrustedAddAutoSession.match(protocolMap(list['body']['connector']), {
            'id': qr['connector_id'],
            'sign_key': qr['connector_sign'],
          });
          previous = list;
        }
        if (next.length == head) {
          await TrustedAddAuto.verifyTicketResult(
            protocolMap(op['result']),
            protocolMap(op['ticket']),
            protocolMap(op['ticketRequest']),
            next,
            now(),
          );
        }
        await _current(state, generation);
        op['chainPrefix'] = next;
        op['chainComplete'] = next.length == head;
      }
      exchanges.add({
        'request': request,
        'hash': digest,
        'result': page,
        'bytes': size,
        'frame': ?frame,
      });
      op['chainExchanges'] = exchanges;
      op.remove('chainRequest');
      op['chainRefusal'] = page['error'];
      return op['chainComplete'] == true;
    });
    if (page['error'] != null) {
      final refusal = AddAutoTrace(AddAutoOperation.chain, side);
      refusal.failed(FormatException(page['error']));
    }
    // A failed prefix write cannot reach nonce generation. Rechecking all
    // local fences in ticketResult handles rejection between these writes.
    if (complete) {
      final op = (await store.readSnapshot())['addAuto'];
      await ticketResult(
        protocolMap(op['result']),
        (op['chainPrefix'] as List).map(protocolMap).toList(),
        generation,
      );
    }
    return complete;
  });

  int _responseSize(Map<String, dynamic> body, Map<String, dynamic> op) {
    final payload = {
      'kind': 'trusted_add_auto_v1',
      'revision': 7,
      'operation': 'chain_result',
      'body': body,
    };
    var bucket = 1024;
    while (bucket < canonical(payload).length + 4) {
      bucket *= 2;
    }
    if (bucket > 65536) protocolFail('limit_exceeded');
    final qr = op['offer']['body']['invitation']['body']['qr'];
    return canonical({
      'type': 'pair',
      'pair_id': op['pairId'],
      'envelope': {
        'header': {
          'v': 1,
          'mode': 'e2e_v1',
          'binding': qr['binding'],
          'epoch': 1,
          'sender': qr['connector_id'],
          'seq': 1,
          'id': '00' * 16,
          'time': 9007199254740991,
          'notify_class': 'silent',
          'bucket': bucket,
          'nonce': '00' * 12,
          'recipients': [
            {'id': op['device']['id'], 'key_id': op['device']['key_id']},
          ],
        },
        'wraps': [
          {'id': op['device']['id'], 'enc': '00' * 32, 'ct': '00' * 48},
        ],
        'ciphertext': '00' * (bucket + 16),
        'signature': '00' * 64,
      },
    }).length;
  }

  Future<Map<String, dynamic>> pairPacket(
    String operation,
    Map<String, dynamic> body,
    int generation,
  ) => _trace(
    operation == 'cancel' ? AddAutoOperation.cancel : AddAutoOperation.proof,
    () => store.transaction((state) async {
      final op = operation == 'cancel'
          ? protocolMap(state['addAuto'])
          : await _current(state, generation);
      if (!['hello', 'accept', 'cancel'].contains(operation)) {
        protocolFail('forbidden');
      }
      final packets = protocolMap(op['pairPackets'] ?? <String, dynamic>{});
      final old = packets[operation];
      if (old != null) {
        if (canonicalString(body) != canonicalString(old['body'])) {
          protocolFail('idempotency_conflict');
        }
        return protocolMap(old['frame']);
      }
      final frame = await _sealPair(op, operation, body);
      if (operation != 'cancel') await _current(state, generation);
      packets[operation] = {'body': body, 'frame': frame};
      op['pairPackets'] = packets;
      return frame;
    }),
  );

  Future<Map<String, dynamic>> _sealPair(
    Map<String, dynamic> op,
    String operation,
    Map<String, dynamic> body, {
    String? id,
  }) async {
    final offer = protocolMap(op['offer']);
    final qr = protocolMap(offer['body']['invitation']['body']['qr']);
    final device = protocolMap(op['device']);
    final payload = {
      'kind': 'trusted_add_auto_v1',
      'revision': 7,
      'operation': operation,
      'body': body,
    };
    TrustedAddAutoAdapter.checkBootstrap(payload);
    var bucket = 1024;
    while (bucket < canonical(payload).length + 4) {
      bucket *= 2;
    }
    if (bucket > 65536) protocolFail('limit_exceeded');
    final envelope = await buildEnvelope(
      {
        'v': 1,
        'mode': 'e2e_v1',
        'binding': qr['binding'],
        'epoch': 1,
        'sender': device['id'],
        'seq': 1,
        'id': id ?? hex(randomBytes(16)),
        'time': now(),
        'notify_class': 'silent',
        'bucket': bucket,
        'nonce': hex(randomBytes(12)),
        'recipients': [
          {'id': qr['connector_id'], 'key_id': qr['connector_key_id']},
        ],
      },
      payload,
      {
        'body': {
          'binding': qr['binding'],
          'epoch': 1,
          'connector': {
            'id': qr['connector_id'],
            'key_id': qr['connector_key_id'],
            'sign_key': qr['connector_sign'],
            'enc_key': qr['connector_enc'],
            'admin': false,
          },
          'devices': [device],
        },
      },
      signEndpoint,
    );
    final frame = {
      'type': 'pair',
      'pair_id': qr['pair_id'],
      'envelope': envelope,
    };
    if (canonical(frame).length > 150000) protocolFail('limit_exceeded');
    return frame;
  }
}
