// SPDX-License-Identifier: MIT
import 'protocol.dart';
import 'trusted_add_auto.dart';
import 'trusted_add_code.dart';
import 'trusted_add_auto_packet_terminal.dart';

part 'trusted_add_auto_adapter_shapes.dart';
part 'trusted_add_auto_adapter_legacy.dart';

/// Closed r7 adapter schemas and saved public-identity authorization.
///
/// No I/O, mode selection or runtime capability is granted here. Transport
/// boundaries own diagnostics. Snapshots must come from admitted durable state;
/// no caller-supplied key may be passed as the current member identity.
abstract final class TrustedAddAutoAdapter {
  static const connectorRequests = [
    'add_auto_packet_probe',
    'add_auto_packet_poll',
    'add_auto_packet_terminal_store',
    'add_auto_terminal_probe',
    'add_auto_terminal_fence',
    'add_auto_group_terminal',
    'add_auto_group_register',
    'add_auto_group_inspect',
    'add_auto_group_close',
    'add_auto_context_register',
    'add_auto_plan_register',
    'add_auto_ticket_fence',
    'add_auto_ticket_refusal',
    'add_auto_ticket_poll',
    'add_auto_ticket_result',
    'add_auto_read_poll',
    'add_auto_read_result',
    'add_auto_notice',
    'add_auto_legacy_recover',
  ];
  static const connectorResponses = [
    'add_auto_packet_ready',
    'add_auto_packet_jobs',
    'add_auto_packet_terminal_stored',
    'add_auto_terminal_ready',
    'add_auto_terminal_fenced',
    'add_auto_group_terminal_stored',
    'add_auto_group_registered',
    'add_auto_group_state',
    'add_auto_group_closed',
    'add_auto_context_registered',
    'add_auto_plan_registered',
    'add_auto_ticket_fenced',
    'add_auto_ticket_refusal_stored',
    'add_auto_ticket_packets',
    'add_auto_ticket_result_stored',
    'add_auto_read_requests',
    'add_auto_read_result_stored',
    'add_auto_notice_stored',
    'add_auto_legacy_recovered',
  ];

  static void checkFrame(Map<String, dynamic> v) {
    _bounded(v, 280000);
    final type = v['type'];
    if (type == 'add_auto_packet_terminal') {
      TrustedAddAutoPacketTerminal.check(v);
      return;
    }
    if (type == 'add_auto_recovery_subscribe' ||
        type == 'add_auto_recovery_ready') {
      TrustedAddAuto.checkRelayNegotiation({
        ...v,
        'type': type == 'add_auto_recovery_ready'
            ? 'add_auto_ready'
            : 'add_auto_subscribe',
      }, ready: type == 'add_auto_recovery_ready');
      return;
    }
    if (type == 'add_auto_subscribe' || type == 'add_auto_ready') {
      TrustedAddAuto.checkRelayNegotiation(v, ready: type == 'add_auto_ready');
      return;
    }
    if (type == 'error') {
      _object({
        'type': _literal(['error']),
        'code': _literal(_errorCodes),
      })(v);
      return;
    }
    if (type == 'add_auto_rpc' || type == 'add_auto_rpc_result') {
      final request = type == 'add_auto_rpc';
      final key = request ? 'frame' : 'response';
      exact(v, ['type', 'request_id', key]);
      _hex(16)(v['request_id']);
      final inner = protocolMap(v[key]);
      final allowed = request
          ? connectorRequests
          : [...connectorResponses, 'error'];
      if (!allowed.contains(inner['type'])) protocolFail('unknown_operation');
      checkFrame(inner);
      return;
    }
    final fields = _frameFields[type];
    if (fields == null) protocolFail('unknown_operation');
    _object({
      'type': _literal([type]),
      ...fields,
    })(v);
    final limit = switch (type) {
      'add_auto_packet_probe' ||
      'add_auto_packet_ready' ||
      'add_auto_terminal_probe' ||
      'add_auto_terminal_ready' => 128,
      'add_auto_packet_poll' || 'add_auto_packet_terminal_stored' => 512,
      'add_auto_packet_jobs' => 90000,
      'add_auto_packet_terminal_store' => 4608,
      'add_auto_packet_withdraw' => 11264,
      'add_auto_group_terminal' || 'add_auto_ticket_terminal' => 4096,
      'add_auto_ticket_terminal_wait' => 11264,
      'add_auto_group_terminal_stored' ||
      'add_auto_terminal_fence' ||
      'add_auto_terminal_fenced' ||
      'add_auto_ticket_fence' ||
      'add_auto_ticket_fenced' ||
      'add_auto_ticket_refusal_stored' => 512,
      'add_auto_ticket_refusal' => 81920,
      'add_auto_group_register' => 32768,
      'add_auto_group_put' => 85000,
      'add_auto_ticket_packets' => 90000,
      'add_auto_notice' => 150000,
      'add_auto_evidence_fetch' || 'add_auto_member_fetch' => 2048,
      'add_auto_read_requests' => 20000,
      _ => 280000,
    };
    _bounded(v, limit);
    if (type == 'add_auto_group_terminal') {
      _same(v['group_id'], v['notice']['body']['group_id']);
    }
    if (type == 'add_auto_ticket_terminal') checkTerminalResult(v);
    if (type == 'add_auto_group_put') {
      _same(v['group_id'], v['r7_record']['header']['group_id']);
    }
    if (type == 'add_auto_group_state') {
      final absent = v['r6_record_hash'] == null;
      if (absent != (v['r7_record_hash'] == null) ||
          v['state'] == 'registered' && !absent ||
          v['state'] == 'published' && absent) {
        protocolFail('invalid_shape');
      }
    }
    if (type == 'add_auto_read_result') {
      _same(v['request_id'], v['response']['request_id']);
    }
    if (type == 'add_auto_ticket_result' || type == 'add_auto_ticket_refusal') {
      _same(v['group_id'], v['packet']['header']['group_id']);
    }
    if (type == 'add_auto_ticket_packets') {
      var cursor = v['after'] as int;
      final hashes = <String>{};
      for (final raw in v['packets']) {
        final entry = protocolMap(raw);
        if (entry['admission'] <= cursor || !hashes.add(entry['packet_hash'])) {
          protocolFail('scope_mismatch');
        }
        if (entry['revision'] == 7) {
          _same(v['group_id'], entry['packet']['header']['group_id']);
        }
        cursor = entry['admission'];
      }
      if (v['next'] != cursor || v['more'] && hashes.isEmpty) {
        protocolFail('scope_mismatch');
      }
    }
    if (type == 'add_auto_read_requests') {
      for (final job in v['requests']) {
        final b = job['request']['body'];
        _same(job['endpoint'], b['device_id']);
        _same(
          v['channel'],
          b['recipient'] == 'reserved' || b['plan_id'] == null
              ? 'status'
              : 'survivor_evidence',
        );
      }
    }
  }

  static Map<String, dynamic> decodeFrame(List<int> bytes) {
    if (bytes.length > 280000) protocolFail('limit_exceeded');
    final v = protocolMap(parseCanonical(bytes));
    checkFrame(v);
    return v;
  }

  /// Adapter-only refusal; frozen successful ticket bodies stay unchanged.
  static void checkTicketRefusal(Map<String, dynamic> value) {
    _bounded(value, 2048);
    _object({
      'body': _object({
        ..._p,
        'request_id': _hex(16),
        'ticket_hash': _hex(32),
        'packet_hash': _hex(32),
        'device': _joiner,
        'state': _literal(['refused']),
        'reason': _literal(['pair_used']),
      }),
      'auth': _hex(32),
    })(value);
  }

  static void checkTerminalNotice(Map<String, dynamic> notice) {
    _bounded(notice, 2048);
    _object({
      'body': _object({
        ..._p,
        'origin': (v) => TrustedAddAuto.checkBody('hpke-header', {
          ...TrustedAddAuto.mode,
          'group_id': '00' * 16,
          'origin': v,
          'ticket_id': '00' * 16,
          'request_id': '00' * 16,
        }),
        'ticket_id': _hex(16),
        'ticket_hash': _hex(32),
        'issued': _integer(),
        'expires': _integer(),
        'disposition': _literal(['no_admissions']),
        'state': _literal(['cancelled', 'expired']),
        'reason': _literal(['user_cancelled', 'pair_expired']),
      }),
      'verification_key': _hex(32),
      'signature': _hex(64),
    })(notice);
    final b = protocolMap(notice['body']);
    TrustedAddAuto.lifetime(b, b['issued']);
    if ((b['state'] == 'cancelled') != (b['reason'] == 'user_cancelled')) {
      protocolFail('invalid_shape');
    }
  }

  static void checkTerminalResult(Map<String, dynamic> result) {
    if (result['type'] == 'add_auto_packet_terminal') {
      TrustedAddAutoPacketTerminal.check(result);
      return;
    }
    _bounded(result, 4096);
    _object({
      'type': _literal(['add_auto_ticket_terminal']),
      'packet_hash': _hex(32),
      'header': _body('hpke-header'),
      'notice': (v) => checkTerminalNotice(protocolMap(v)),
    })(result);
    for (final key in ['group_id', 'origin', 'ticket_id']) {
      _same(result['header'][key], result['notice']['body'][key]);
    }
  }

  static void checkGroupRoute(Map<String, dynamic> route) => _groupRoute(route);
  static void checkContext(Map<String, dynamic> context) => _context(context);
  static void checkPlanRoute(Map<String, dynamic> plan) => _planRoute(plan);

  static void correlateSnapshots(
    Map<String, dynamic> route,
    Map<String, dynamic>? context,
    Map<String, dynamic>? plan,
  ) {
    checkGroupRoute(route);
    if (context != null) {
      checkContext(context);
      for (final key in ['group_id', 'binding']) {
        _same(context[key], route[key]);
      }
      final sibling = context['selected_revision'] == 6 ? 'r6' : 'r7';
      _same(context['pair_id'], route[sibling]['pair_id']);
      if ((route['survivors'] as List).any(
        (d) => d['id'] == context['joiner']['id'],
      )) {
        protocolFail('scope_mismatch');
      }
    }
    if (plan != null) {
      checkPlanRoute(plan);
      if (context == null || context['selected_revision'] != 7) {
        protocolFail('scope_mismatch');
      }
      for (final key in [
        'group_id',
        'binding',
        'pair_id',
        'offer_hash',
        'transcript_hash',
      ]) {
        _same(plan[key], context[key]);
      }
      for (final key in ['predecessor_epoch', 'predecessor_hash']) {
        _same(plan[key], route[key]);
      }
      _same(
        (plan['survivors'] as List).map((s) => s['device']).toList(),
        route['survivors'],
      );
    }
  }

  /// Only the already accepted TH/proposal slots may advance null→fixed.
  static void checkSnapshotReplay(
    String kind,
    Map<String, dynamic> saved,
    Map<String, dynamic> next,
  ) {
    if (kind != 'context' && kind != 'plan') protocolFail('invalid_shape');
    final check = kind == 'context' ? checkContext : checkPlanRoute;
    check(saved);
    check(next);
    Map<String, dynamic> strip(Map<String, dynamic> v) => kind == 'context'
        ? {...v, 'transcript_hash': null}
        : {
            ...v,
            'survivors': [
              for (final s in v['survivors'])
                {...protocolMap(s), 'proposal_key': null},
            ],
          };
    if (canonicalString(strip(saved)) != canonicalString(strip(next))) {
      protocolFail('idempotency_conflict');
    }
    final before = kind == 'context'
        ? [saved['transcript_hash']]
        : (saved['survivors'] as List).map((s) => s['proposal_key']).toList();
    final after = kind == 'context'
        ? [next['transcript_hash']]
        : (next['survivors'] as List).map((s) => s['proposal_key']).toList();
    for (var i = 0; i < before.length; i++) {
      if (before[i] != null && before[i] != after[i]) {
        protocolFail('idempotency_conflict');
      }
    }
  }

  static void checkTicketPage(
    Map<String, dynamic> poll,
    Map<String, dynamic> page,
  ) {
    checkFrame(poll);
    checkFrame(page);
    _same(
      [poll['type'], page['type']],
      ['add_auto_ticket_poll', 'add_auto_ticket_packets'],
    );
    _same([page['group_id'], page['after']], [poll['group_id'], poll['after']]);
    final count = (page['packets'] as List).length;
    if (count > poll['limit'] || page['more'] && count != poll['limit']) {
      protocolFail('scope_mismatch');
    }
  }

  static void checkRpcReply(
    Map<String, dynamic> reply,
    String requestId,
    String expectedType,
    Map<String, dynamic> correlations,
  ) {
    checkFrame(reply);
    if (reply['type'] != 'add_auto_rpc_result' ||
        reply['request_id'] != requestId ||
        reply['response']['type'] != expectedType) {
      protocolFail('receipt_mismatch');
    }
    final response = protocolMap(reply['response']);
    for (final e in correlations.entries) {
      if (!response.containsKey(e.key) ||
          canonicalString(response[e.key]) != canonicalString(e.value)) {
        protocolFail('receipt_mismatch');
      }
    }
  }

  static void checkBootstrap(Map<String, dynamic> value) {
    exact(value, ['kind', 'revision', 'operation', 'body']);
    if (value['kind'] != 'trusted_add_auto_v1' || value['revision'] != 7) {
      protocolFail('unsupported_version');
    }
    final check = _bootstrapChecks[value['operation']];
    if (check == null) protocolFail('unknown_operation');
    _bounded(value['body'], switch (value['operation']) {
      'evidence' => 66000,
      'chain_result' => 49152,
      'chain_request' => 2048,
      _ => 32768,
    });
    check(value['body']);
  }

  /// Shape of membership_plan.add_auto_start; absence belongs to ordinary App.
  static void checkPlanStartMember(Object? start) {
    _bounded(start, 32768);
    _planStartMember(start);
  }

  static void checkAppBody(String operation, Map<String, dynamic> body) {
    final check = _appChecks[operation];
    if (check == null) protocolFail('unknown_operation');
    _bounded(body, 32768);
    check(body);
  }

  static void checkHttpBody(String kind, Map<String, dynamic> body) {
    final check = _httpChecks[kind];
    if (check == null) protocolFail('unknown_operation');
    check(body);
  }

  static Future<Map<String, String>> verifyPut(
    Map<String, dynamic> route,
    Map<String, dynamic> put,
  ) async {
    checkGroupRoute(route);
    checkFrame(put);
    _same(put['type'], 'add_auto_group_put');
    _same(put['group_id'], route['group_id']);
    _same(put['route_hash'], await TrustedAddAuto.hash(route));
    _same(put['r6_record']['header'], route['r6']['header']);
    _same(put['r7_record']['header'], route['r7']['header']);
    return {
      'r6_record_hash': await TrustedAddAuto.hash(put['r6_record']),
      'r7_record_hash': await TrustedAddAuto.hash(put['r7_record']),
    };
  }

  /// Returns only a saved participation key or an admitted current member key.
  static Future<String> authorizeEvidence(
    Map<String, dynamic> route,
    Map<String, dynamic>? context,
    Map<String, dynamic>? plan,
    Map<String, dynamic> request,
    int now, {
    Map<String, dynamic>? current,
  }) async {
    correlateSnapshots(route, context, plan);
    _signed('evidence-request')(request);
    requireInteger(now);
    final b = protocolMap(request['body']);
    for (final key in [
      'group_id',
      'binding',
      'predecessor_epoch',
      'predecessor_hash',
    ]) {
      if (b[key] != route[key]) protocolFail('unavailable');
    }
    late Map<String, dynamic> who;
    late String enc;
    if (b['recipient'] == 'reserved') {
      if (context == null ||
          context['selected_revision'] != 7 ||
          b['device_id'] != context['joiner']['id'] ||
          b['pair_id'] != context['pair_id'] ||
          b['transcript_hash'] != null &&
              b['transcript_hash'] != context['transcript_hash'] ||
          b['plan_id'] != null &&
              (plan == null ||
                  b['plan_id'] != plan['plan_id'] ||
                  b['plan_start_hash'] != plan['plan_start_hash']) ||
          current == null && now >= (route['expires'] as int) + 600000) {
        protocolFail('unavailable');
      }
      who = protocolMap(context['joiner']);
      enc = who['enc_key'];
    } else if (b['plan_id'] == null) {
      if (b['recipient'] != 'predecessor' ||
          b['device_id'] != route['requester']['id'] ||
          b['pair_id'] != null && b['pair_id'] != context?['pair_id'] ||
          b['transcript_hash'] != null &&
              b['transcript_hash'] != context?['transcript_hash']) {
        protocolFail('unavailable');
      }
      who = protocolMap(route['requester']);
      enc = who['enc_key'];
    } else {
      if (context == null ||
          context['selected_revision'] != 7 ||
          plan == null ||
          b['plan_id'] != plan['plan_id'] ||
          b['plan_start_hash'] != plan['plan_start_hash'] ||
          b['pair_id'] != plan['pair_id'] ||
          b['transcript_hash'] != plan['transcript_hash']) {
        protocolFail('unavailable');
      }
      final matches = (plan['survivors'] as List).where(
        (s) => s['device']['id'] == b['device_id'],
      );
      if (matches.length != 1) protocolFail('unavailable');
      final saved = protocolMap(matches.single);
      if (b['recipient'] == 'proposal' && saved['proposal_key'] == null) {
        protocolFail('unavailable');
      }
      who = protocolMap(saved['device']);
      enc = b['recipient'] == 'proposal'
          ? saved['proposal_key']
          : who['enc_key'];
    }
    try {
      await TrustedAddAuto.verifyMessage(
        'evidence-request',
        request,
        who['sign_key'],
      );
    } on FormatException {
      // The owning read boundary reports this generic refusal without key detail.
      throw const FormatException('unavailable');
    }
    if (current != null) {
      _device(current);
      if (current['id'] != b['device_id'] ||
          current['sign_key'] != who['sign_key']) {
        protocolFail('unavailable');
      }
      enc = current['enc_key'];
    }
    return enc;
  }
}
