// SPDX-License-Identifier: MIT
part of 'trusted_add_auto_adapter.dart';

typedef _Check = void Function(dynamic value);

void _same(Object? a, Object? b) {
  if (canonicalString(a) != canonicalString(b)) protocolFail('scope_mismatch');
}

void _bounded(Object? v, int max) {
  if (canonical(v).length > max) protocolFail('limit_exceeded');
}

_Check _hex(int size) => (v) {
  if (v is! String || v.length != size * 2) protocolFail('invalid_shape');
  requireHex(v, size);
};
_Check _integer([int min = 0, int max = 9007199254740991]) => (v) {
  requireInteger(v, min);
  if (v > max) protocolFail('invalid_shape');
};
_Check _literal(List<Object?> values) => (v) {
  if (!values.contains(v)) protocolFail('invalid_shape');
};
_Check _nullable(_Check check) => (v) {
  if (v != null) check(v);
};
_Check _array(_Check check, int min, int max) => (v) {
  if (v is! List || v.length < min || v.length > max) {
    protocolFail('invalid_shape');
  }
  for (final e in v) {
    check(e);
  }
};
_Check _object(Map<String, _Check> fields) => (value) {
  final v = protocolMap(value);
  exact(v, fields.keys.toList());
  for (final e in fields.entries) {
    e.value(v[e.key]);
  }
};
_Check _limit(_Check check, int max) => (v) {
  _bounded(v, max);
  check(v);
};
void _gateway(dynamic v) {
  if (v is! String || !RegExp(r'^gw-[A-Za-z0-9_-]{1,80}$').hasMatch(v)) {
    protocolFail('invalid_shape');
  }
}

void _locator(dynamic v) {
  if (v is! String ||
      !RegExp(r'^[ABCDEFGHJKLMNPQRSTUVWXYZ23456789]{2}$').hasMatch(v)) {
    protocolFail('invalid_shape');
  }
}

final _device = _object({
  'id': _hex(16),
  'key_id': _hex(16),
  'sign_key': _hex(32),
  'enc_key': _hex(32),
  'admin': _literal([true, false]),
});
void _joiner(dynamic v) {
  _device(v);
  if (v['admin'] != false) protocolFail('invalid_shape');
}

final _p = <String, _Check>{
  'extension': _literal(['trusted_add_auto_v1']),
  'revision': _literal([7]),
  'confirmation': _literal(['bearer_v1']),
  'capability': _literal(['trusted_add_auto_v1_r7']),
  'group_id': _hex(16),
};
_Check _body(String kind) =>
    (v) => TrustedAddAuto.checkBody(kind, protocolMap(v));
_Check _signed(String kind) =>
    _object({'body': _body(kind), 'signature': _hex(64)});
_Check _r6Signed(String kind) => _object({
  'body': (v) => TrustedAddCode.checkBody(kind, protocolMap(v)),
  'signature': _hex(64),
});
void _header6(dynamic v) => TrustedAddCode.recordAad(protocolMap(v));
final _header7 = _body('record-header');
_Check _record(_Check header) => _limit(
  _object({'header': header, 'nonce': _hex(12), 'ciphertext': _hex(16400)}),
  40960,
);
_Check _packet7({bool result = false}) => _limit(
  (v) =>
      TrustedAddAuto.checkPacket(protocolMap(v), result ? 'result' : 'request'),
  result ? 81920 : 10240,
);
final _packet6 = _object({
  'header': _object({
    'extension': _literal(['trusted_add_code_v1']),
    'revision': _literal([6]),
    'origin': (v) {
      if (v is! String || v.length > 2048 || !v.startsWith('https://')) {
        protocolFail('invalid_shape');
      }
      final u = Uri.tryParse(v);
      if (u == null ||
          !u.hasAuthority ||
          u.host.isEmpty ||
          u.origin != v ||
          u.userInfo.isNotEmpty ||
          u.hasQuery ||
          u.hasFragment) {
        protocolFail('invalid_shape');
      }
    },
    'ticket_id': _hex(16),
    'request_id': _hex(16),
  }),
  'enc': _hex(32),
  'ciphertext': _hex(4112),
});
void _ticketEntry(dynamic value) {
  final v = protocolMap(value);
  _object({
    'admission': _integer(1, 30),
    'revision': _literal([6, 7]),
    'packet_hash': _hex(32),
    'packet': v['revision'] == 6 ? _packet6 : _packet7(),
  })(v);
}

void _sortedDevices(dynamic v) {
  _array(_device, 1, 32)(v);
  for (var i = 1; i < v.length; i++) {
    if ((v[i]['id'] as String).compareTo(v[i - 1]['id']) <= 0) {
      protocolFail('invalid_shape');
    }
  }
}

_Check _slot(int revision) => _object({
  'revision': _literal([revision]),
  'ticket_id': _hex(16),
  'pair_id': _hex(16),
  'header': revision == 6 ? _header6 : _header7,
});
void _groupRoute(dynamic value) {
  final v = protocolMap(value);
  _bounded(v, 32768);
  _object({
    ..._p,
    'binding': _gateway,
    'issued': _integer(),
    'expires': _integer(),
    'request_hash': _hex(32),
    'requester': _device,
    'predecessor_epoch': _integer(1),
    'predecessor_hash': _hex(32),
    'survivors': _sortedDevices,
    'r6': _slot(6),
    'r7': _slot(7),
  })(v);
  TrustedAddAuto.lifetime(v, v['issued']);
  final requester = (v['survivors'] as List).where(
    (d) => d['id'] == v['requester']['id'],
  );
  _same(v['requester'], requester.length == 1 ? requester.single : null);
  if (v['requester']['admin'] != true) protocolFail('invalid_shape');
  for (final sibling in [v['r6'], v['r7']]) {
    _same(
      [sibling['header']['issued'], sibling['header']['expires']],
      [v['issued'], v['expires']],
    );
  }
  _same(
    [v['r6']['header']['origin'], v['r6']['header']['locator']],
    [v['r7']['header']['origin'], v['r7']['header']['locator']],
  );
  _same(v['r7']['header']['group_id'], v['group_id']);
  for (final key in ['ticket_id', 'pair_id']) {
    if (v['r6'][key] == v['r7'][key]) protocolFail('scope_mismatch');
  }
  for (final key in ['record_id', 'record_salt']) {
    if (v['r6']['header'][key] == v['r7']['header'][key]) {
      protocolFail('scope_mismatch');
    }
  }
}

final _context = _limit(
  _object({
    ..._p,
    'binding': _gateway,
    'selected_revision': _literal([6, 7]),
    'pair_id': _hex(16),
    'offer_hash': _hex(32),
    'packet_hash': _hex(32),
    'joiner': _joiner,
    'transcript_hash': _nullable(_hex(32)),
  }),
  4096,
);
void _planRoute(dynamic v) {
  _bounded(v, 16384);
  _object({
    ..._p,
    'binding': _gateway,
    'plan_id': _hex(16),
    'plan_start_hash': _hex(32),
    'pair_id': _hex(16),
    'offer_hash': _hex(32),
    'transcript_hash': _hex(32),
    'predecessor_epoch': _integer(1),
    'predecessor_hash': _hex(32),
    'survivors': _array(
      _object({'device': _device, 'proposal_key': _nullable(_hex(32))}),
      1,
      32,
    ),
  })(v);
  _sortedDevices((v['survivors'] as List).map((s) => s['device']).toList());
}

const _errorCodes = [
  'not_found',
  'unavailable',
  'invalid_shape',
  'invalid_encoding',
  'unsupported_version',
  'clock_skew',
  'pair_expired',
  'forbidden',
  'unauthenticated',
  'idempotency_conflict',
  'pair_used',
  'locator_capacity',
  'request_in_flight',
  'quota_exceeded',
  'limit_exceeded',
  'unknown_operation',
  'unsupported_operation',
  'temporarily_unavailable',
  'rate_limited',
  'invalid_envelope',
];
final _fetchFields = {
  'request': _signed('evidence-request'),
  'wait_ms': _integer(0, 25000),
};
void _evidenceCiphertext(dynamic v) {
  if (v is! String || !RegExp(r'^(?:[a-f0-9]{2})+$').hasMatch(v)) {
    protocolFail('invalid_shape');
  }
  final bucket = v.length ~/ 2 - 16;
  if (bucket < 1024 || bucket > 131072 || bucket & (bucket - 1) != 0) {
    protocolFail('invalid_shape');
  }
}

final _evidenceResult = _limit(
  _object({
    'type': _literal(['add_auto_evidence_result']),
    'request_id': _hex(16),
    'enc': _hex(32),
    'ciphertext': _evidenceCiphertext,
  }),
  270000,
);

void _bootstrapEnvelope(dynamic value) {
  final v = protocolMap(value);
  exact(v, ['header', 'wraps', 'ciphertext', 'signature']);
  _object({
    'v': _literal([1]),
    'mode': _literal(['e2e_v1']),
    'binding': _gateway,
    'epoch': _literal([1]),
    'sender': _hex(16),
    'seq': _literal([1]),
    'id': _hex(16),
    'time': _integer(),
    'notify_class': _literal(['silent']),
    'bucket': _integer(1024, 65536),
    'nonce': _hex(12),
    'recipients': _array(_object({'id': _hex(16), 'key_id': _hex(16)}), 1, 1),
  })(v['header']);
  final bucket = v['header']['bucket'] as int;
  if (bucket & (bucket - 1) != 0) protocolFail('invalid_shape');
  _array(_object({'id': _hex(16), 'enc': _hex(32), 'ct': _hex(48)}), 1, 1)(
    v['wraps'],
  );
  _same(v['wraps'][0]['id'], v['header']['recipients'][0]['id']);
  _hex(bucket + 16)(v['ciphertext']);
  _hex(64)(v['signature']);
  _bounded(v['header'], 8192);
}

final _frameFields = <String, Map<String, _Check>>{
  'add_auto_packet_probe': {
    'revision': _literal([7]),
  },
  'add_auto_packet_ready': {
    'revision': _literal([7]),
  },
  'add_auto_packet_terminal': {},
  'add_auto_packet_withdraw': {
    'packet': _packet7(),
    'signature': _hex(64),
    'wait_ms': _literal([0]),
  },
  'add_auto_packet_poll': {
    'group_id': _hex(16),
    'after': _integer(0, 30),
    'limit': _integer(1, 8),
  },
  'add_auto_packet_jobs': {
    'group_id': _hex(16),
    'after': _integer(0, 30),
    'next': _integer(0, 30),
    'more': _literal([true, false]),
    'jobs': _array(
      (value) {
        final v = protocolMap(value);
        _object({
          'admission': _integer(1, 30),
          'revision': _literal([6, 7]),
          'packet_hash': _hex(32),
          'header': (h) {
            if (v['revision'] == 7) {
              TrustedAddAuto.checkBody('hpke-header', protocolMap(h));
            } else {
              _packet6({
                'header': h,
                'enc': '00' * 32,
                'ciphertext': '00' * 4112,
              });
            }
          },
          'packet': _nullable(v['revision'] == 7 ? _packet7() : _packet6),
          'withdrawal': _nullable(_hex(64)),
        })(v);
      },
      0,
      8,
    ),
  },
  'add_auto_packet_terminal_store': {
    'group_id': _hex(16),
    'route_hash': _hex(32),
    'result': (v) => TrustedAddAutoPacketTerminal.check(protocolMap(v)),
  },
  'add_auto_packet_terminal_stored': {
    'group_id': _hex(16),
    'packet_hash': _hex(32),
  },
  'add_auto_terminal_probe': {
    'revision': _literal([7]),
    'disposition': _literal(['no_admissions']),
  },
  'add_auto_terminal_ready': {
    'revision': _literal([7]),
    'disposition': _literal(['no_admissions']),
  },
  'add_auto_terminal_fence': {'group_id': _hex(16), 'route_hash': _hex(32)},
  'add_auto_terminal_fenced': {
    'group_id': _hex(16),
    'route_hash': _hex(32),
    'through': _integer(0, 30),
    'inbox_hash': _hex(32),
  },
  'add_auto_group_terminal': {
    'group_id': _hex(16),
    'route_hash': _hex(32),
    'notice': (v) => TrustedAddAutoAdapter.checkTerminalNotice(protocolMap(v)),
  },
  'add_auto_group_terminal_stored': {
    'group_id': _hex(16),
    'route_hash': _hex(32),
    'notice_hash': _hex(32),
  },
  'add_auto_ticket_terminal_wait': {
    'packet': _packet7(),
    'wait_ms': _integer(0, 25000),
  },
  'add_auto_ticket_terminal': {
    'packet_hash': _hex(32),
    'header': _body('hpke-header'),
    'notice': (v) => TrustedAddAutoAdapter.checkTerminalNotice(protocolMap(v)),
  },

  'add_auto_group_register': {'route': _groupRoute},
  'add_auto_group_registered': {'group_id': _hex(16), 'route_hash': _hex(32)},
  'add_auto_group_put': {
    'group_id': _hex(16),
    'route_hash': _hex(32),
    'r6_record': _record(_header6),
    'r7_record': _record(_header7),
  },
  'add_auto_group_stored': {
    'group_id': _hex(16),
    'route_hash': _hex(32),
    'r6_record_hash': _hex(32),
    'r7_record_hash': _hex(32),
  },
  'add_auto_group_inspect': {'group_id': _hex(16), 'route_hash': _hex(32)},
  'add_auto_group_state': {
    'group_id': _hex(16),
    'route_hash': _hex(32),
    'state': _literal(['registered', 'published', 'closed']),
    'r6_record_hash': _nullable(_hex(32)),
    'r7_record_hash': _nullable(_hex(32)),
  },
  'add_auto_group_close': {
    'group_id': _hex(16),
    'route_hash': _hex(32),
    'completed': _literal([true, false]),
  },
  'add_auto_group_closed': {'group_id': _hex(16), 'route_hash': _hex(32)},
  'add_auto_context_register': {'context': _context},
  'add_auto_context_registered': {
    'group_id': _hex(16),
    'context_hash': _hex(32),
  },
  'add_auto_plan_register': {'route': _planRoute},
  'add_auto_plan_registered': {
    'group_id': _hex(16),
    'plan_id': _hex(16),
    'route_hash': _hex(32),
  },
  'add_auto_ticket_fence': {'group_id': _hex(16), 'route_hash': _hex(32)},
  'add_auto_ticket_fenced': {
    'group_id': _hex(16),
    'route_hash': _hex(32),
    'through': _integer(0, 30),
    'inbox_hash': _hex(32),
  },
  'add_auto_ticket_refusal': {
    'group_id': _hex(16),
    'packet_hash': _hex(32),
    'packet': _packet7(result: true),
  },
  'add_auto_ticket_refusal_stored': {
    'group_id': _hex(16),
    'packet_hash': _hex(32),
    'request_id': _hex(16),
  },
  'add_auto_ticket_wait': {'packet': _packet7(), 'wait_ms': _integer(0, 25000)},
  'add_auto_ticket_poll': {
    'group_id': _hex(16),
    'after': _integer(0, 30),
    'limit': _integer(1, 8),
  },
  'add_auto_ticket_packets': {
    'group_id': _hex(16),
    'after': _integer(0, 30),
    'next': _integer(0, 30),
    'more': _literal([true, false]),
    'packets': _array(_ticketEntry, 0, 8),
  },
  'add_auto_ticket_result': {
    'group_id': _hex(16),
    'packet_hash': _hex(32),
    'packet': _packet7(result: true),
  },
  'add_auto_ticket_result_stored': {
    'group_id': _hex(16),
    'packet_hash': _hex(32),
    'request_id': _hex(16),
  },
  for (final type in [
    'add_auto_work_subscribe',
    'add_auto_work_ready',
    'add_auto_work_available',
  ])
    type: {'request_id': _hex(16)},
  'add_auto_evidence_fetch': _fetchFields,
  'add_auto_member_fetch': _fetchFields,
  'add_auto_read_pending': {'request_id': _hex(16)},
  'add_auto_evidence_result': {
    'request_id': _hex(16),
    'enc': _hex(32),
    'ciphertext': _evidenceCiphertext,
  },
  'add_auto_read_poll': {
    'channel': _literal(['status', 'survivor_evidence']),
    'limit': _integer(1, 8),
  },
  'add_auto_read_requests': {
    'channel': _literal(['status', 'survivor_evidence']),
    'requests': _array(
      _object({
        'endpoint': _hex(16),
        'admission': _literal(['historical', 'member']),
        'request': _signed('evidence-request'),
      }),
      0,
      8,
    ),
  },
  'add_auto_read_result': {
    'group_id': _hex(16),
    'request_id': _hex(16),
    'response': _evidenceResult,
  },
  'add_auto_read_result_stored': {'group_id': _hex(16), 'request_id': _hex(16)},
  'add_auto_notice': {'group_id': _hex(16), 'envelope': _bootstrapEnvelope},
  'add_auto_notice_stored': {'group_id': _hex(16), 'id': _hex(16)},
  'add_auto_legacy_recover': {
    'group_id': _hex(16),
    'frame': (v) => _legacy(v, response: false),
  },
  'add_auto_legacy_recovered': {
    'group_id': _hex(16),
    'response': (v) => _legacy(v, response: true),
  },
};

final _submission = _object({
  'proof': (v) => TrustedAddAuto.checkProof(protocolMap(v)),
  'label': _signed('device-label'),
  'acceptance': _signed('auto-accept'),
});
final _authorization = _object({
  ..._p,
  'binding': _gateway,
  'offer_request': _signed('offer-request'),
  'offer': _signed('offer'),
  'proof': (v) => TrustedAddAuto.checkProof(protocolMap(v)),
  'label': _signed('device-label'),
  'acceptance': _signed('auto-accept'),
});
final _offerBundle = _object({
  'request': _signed('offer-request'),
  'r6_request': _r6Signed('offer-request'),
  'offer': _signed('offer'),
  'ticket': _body('ticket'),
  'r6_offer': _r6Signed('offer'),
  'r6_ticket': (v) {
    final ticket = protocolMap(v);
    exact(ticket, [
      'extension',
      'revision',
      'origin',
      'locator',
      'record_id',
      'record_salt',
      'issued',
      'expires',
      'ticket_id',
      'ticket_key',
      'bootstrap_enc',
    ]);
    final header = {...ticket}
      ..remove('ticket_id')
      ..remove('ticket_key')
      ..remove('bootstrap_enc');
    _header6(header);
    _hex(16)(ticket['ticket_id']);
    _hex(32)(ticket['ticket_key']);
    _hex(32)(ticket['bootstrap_enc']);
  },
  'route_hash': _hex(32),
});
final _bootstrapChecks = <String, _Check>{
  'chain_request': _object({
    ..._chainScope,
    'request_id': _hex(16),
    'device': _joiner,
    'after_epoch': _integer(0, 1023),
  }),
  'chain_result': _chainResult,
  'offer_bundle': _offerBundle,
  'group_ready': _signed('group-ready'),
  'hello': _body('hello'),
  'challenge': (v) =>
      TrustedAddAuto.checkProof(protocolMap(v), challenge: true),
  'accept': _submission,
  'authorization': _authorization,
  'status_changed': _object({..._p, 'binding': _gateway}),
  'plan_start': _signed('plan-start'),
  'plan_binding': _signed('plan-binding'),
  'evidence': _signed('evidence-result'),
  'cancel': _signed('cancel'),
};

final _chainScope = <String, _Check>{
  ..._p,
  'binding': _gateway,
  'pair_id': _hex(16),
  'offer_hash': _hex(32),
  'invitation_hash': _hex(32),
};
final _signedList = _limit(
  _object({
    'body': _object({
      'v': _literal([1]),
      'binding': _gateway,
      'epoch': _integer(1),
      'previous': _hex(32),
      'owner_key': _hex(32),
      'connector': _joiner,
      'devices': _sortedDevices,
    }),
    'signer': _literal(['owner']),
    'signature': _hex(64),
  }),
  32768,
);
void _chainResult(dynamic v) {
  _object({
    ..._chainScope,
    'request_id': _hex(16),
    'after_epoch': _integer(0, 1023),
    'lists': _array(_signedList, 0, 32),
    'more': _literal([true, false]),
    'error': _literal([
      null,
      'unavailable',
      'limit_exceeded',
      'quota_exceeded',
      'pair_expired',
    ]),
  })(v);
  if (v['error'] == null
      ? (v['lists'] as List).isEmpty
      : (v['lists'] as List).isNotEmpty || v['more'] == true) {
    protocolFail('invalid_shape');
  }
}

final _appChecks = <String, _Check>{
  'trusted_add_auto_offer': _body('group-create'),
  'trusted_add_auto_offer_result': _offerBundle,
  'trusted_add_auto_authorization_get': _object({..._p, 'binding': _gateway}),
  'trusted_add_auto_authorization_result': _object({
    'authorization': _nullable(_authorization),
  }),
  'trusted_add_auto_approve': _signed('auto-approve'),
  'trusted_add_auto_approve_result': _object({'approval_hash': _hex(32)}),
  'trusted_add_auto_cancel': _signed('cancel'),
  'trusted_add_auto_cancel_result': _object({'group_id': _hex(16)}),
  'trusted_add_auto_device_added': _object({
    'request': _signed('offer-request'),
    'event': _signed('device_added'),
    'label': _signed('device-label'),
    'metadata': _signed('device-metadata'),
    'receipt': _signed('commit-receipt'),
  }),
};
final _httpChecks = <String, _Check>{
  'availability': _object({
    'enabled': _literal([true]),
  }),
  'fetch': _limit(_object({'locator': _locator}), 128),
  'records': _object({
    'records': _limit(_array(_record(_header7), 1, 4), 163840),
  }),
  'ticket': _packet7(),
  'ticket_wait': _limit(
    _object({'packet': _packet7(), 'wait_ms': _integer(0, 25000)}),
    11264,
  ),
  'terminal_wait': _limit(
    _object({'packet': _packet7(), 'wait_ms': _integer(0, 25000)}),
    11264,
  ),
  'terminal_result': (v) =>
      TrustedAddAutoAdapter.checkTerminalResult(protocolMap(v)),
  'ticket_pending': _object({
    'pending': _literal([true]),
  }),
  'ticket_result': _object({'packet': _packet7(result: true)}),
  'error': _object({'error': _literal(_errorCodes)}),
};

// Optional membership_plan member; the ordinary plan schema is owned by App.
final _planStartMember = _signed('plan-start');
