// SPDX-License-Identifier: MIT
part of 'trusted_add_auto_adapter.dart';

// Closed recovery envelopes preserve frozen r6 frames. They are connector-only;
// app recovery never uses this registry to dispatch raw legacy commands.
void _legacy(dynamic value, {required bool response}) {
  final v = protocolMap(value);
  if (response && v['type'] == 'error') {
    TrustedAddAutoAdapter.checkFrame(v);
    return;
  }
  final fields = (response ? _legacyResponses : _legacyRequests)[v['type']];
  if (fields == null) protocolFail('unknown_operation');
  _bounded(v, 160000);
  _object({
    'type': _literal([v['type']]),
    ...fields,
  })(v);
  if (v['type'] == 'add_code_read_result') {
    _same(v['request_id'], v['response']['request_id']);
  }
  if (v['type'] == 'add_code_plan_register') {
    _sortedDevices(
      (v['route']['survivors'] as List).map((s) => s['device']).toList(),
    );
  }
}

final _legacyReadResult = _object({
  'type': _literal(['add_code_status_result', 'add_terminal_result']),
  'request_id': _hex(16),
  'enc': _hex(32),
  'ciphertext': _hex(65552),
});
void _legacyReadJob(dynamic v) {
  final request = switch (v['kind']) {
    'terminal' => _object({
      'type': _literal(['add_terminal_fetch']),
      'request': _r6Signed('survivor-evidence-request'),
    }),
    'join_status' => _object({
      'type': _literal(['add_code_join_status']),
      'request': _r6Signed('join-status'),
    }),
    _ => _object({
      'type': _literal(['add_code_status_fetch']),
      'pair_id': _hex(16),
      'offer_hash': _hex(32),
      'request_id': _hex(16),
    }),
  };
  _object({
    'kind': _literal(['a_status', 'join_status', 'member_status', 'terminal']),
    'endpoint': _hex(16),
    'request': request,
  })(v);
  if (['terminal', 'join_status'].contains(v['kind'])) {
    _same(v['endpoint'], v['request']['request']['body']['device_id']);
  }
}

final _legacyRequests = <String, Map<String, _Check>>{
  'add_code_status_register': {
    'route': _object({
      'pair_id': _hex(16),
      'offer_hash': _hex(32),
      'issued': _integer(),
      'expires': _integer(),
      'requester': _device,
      'joiner': _joiner,
      'transcript_hash': _nullable(_hex(32)),
    }),
  },
  'add_code_plan_register': {
    'route': _object({
      'plan_id': _hex(16),
      'pair_id': _hex(16),
      'offer_hash': _hex(32),
      'plan_binding_hash': _hex(32),
      'predecessor_epoch': _integer(1),
      'predecessor_hash': _hex(32),
      'survivors': _array(
        _object({'device': _device, 'proposal_key': _nullable(_hex(32))}),
        1,
        32,
      ),
    }),
  },
  'add_code_ticket_result': {
    'packet_hash': _hex(32),
    'packet': (v) {
      _packet6({...protocolMap(v), 'ciphertext': '00' * 4112});
      _hex(32784)(v['ciphertext']);
    },
  },
  'add_code_read_poll': {'limit': _integer(1, 8)},
  'add_code_read_result': {
    'request_id': _hex(16),
    'response': _legacyReadResult,
  },
  'add_code_notice': {'pair_id': _hex(16), 'envelope': _bootstrapEnvelope},
};
final _legacyResponses = <String, Map<String, _Check>>{
  'add_code_status_registered': {'pair_id': _hex(16)},
  'add_code_plan_registered': {'plan_id': _hex(16)},
  'add_code_ticket_result_stored': {'ticket_id': _hex(16)},
  'add_code_read_requests': {'requests': _array(_legacyReadJob, 0, 8)},
  'add_code_read_result_stored': {'request_id': _hex(16)},
  'add_code_notice_stored': {'pair_id': _hex(16), 'id': _hex(16)},
};
