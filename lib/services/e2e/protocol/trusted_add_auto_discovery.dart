// SPDX-License-Identifier: MIT
import '../../../core/errors/exceptions.dart';

import 'protocol.dart';
import 'trusted_add_auto.dart';
import 'trusted_add_auto_adapter.dart';
import 'trusted_add_code.dart';

/// A discovery observation never grants membership or comparison consent.
final class AddAutoDiscovery {
  const AddAutoDiscovery(this.kind, this.code, {this.ticket});
  final String kind;
  final String? code;
  final Map<String, dynamic>? ticket;
  bool get permitsLegacy => kind == 'empty' || kind == 'unsupported';

  /// The caller rereads protected selection at serialized fallback admission.
  ({String action, String? code}) action(int? selected, int now, int deadline) {
    if (![null, 6, 7].contains(selected)) protocolFail('invalid_shape');
    requireInteger(now);
    requireInteger(deadline);
    if (selected != null) {
      return (
        action: selected == 7 ? 'resume_r7' : 'resume_r6',
        code: 'upgrade_required',
      );
    }
    if (now >= deadline) return (action: 'fail', code: 'pair_expired');
    return (
      action: permitsLegacy
          ? 'may_discover_r6'
          : ['available', 'ticket'].contains(kind)
          ? 'continue_r7'
          : kind == 'conflict'
          ? 'fail'
          : 'retry_r7',
      code: code,
    );
  }
}

/// Exact, route-specific §2.2 classification. Callers own bounded canonical
/// decoding, durable selection, retry policy and content-free diagnostics.
abstract final class TrustedAddAutoDiscovery {
  /// Historical selection pins survive bearer erasure and fresh entry pages.
  static bool selected(Map<String, dynamic> state, String codeHash) =>
      state['r7Joining'] != null ||
      (state['r7RejectedJoins'] as List? ?? []).any(
        (entry) => entry['codeHash'] == codeHash,
      );

  static const _statuses = <String, List<int>>{
    'not_found': [404],
    'unavailable': [404],
    'invalid_shape': [400],
    'invalid_encoding': [400],
    'unsupported_version': [400],
    'clock_skew': [400],
    'pair_expired': [400],
    'forbidden': [403],
    'unauthenticated': [401],
    'idempotency_conflict': [409],
    'pair_used': [409],
    'locator_capacity': [409],
    'request_in_flight': [409],
    'quota_exceeded': [429],
    'limit_exceeded': [400, 413],
    'unknown_operation': [400],
    'unsupported_operation': [400],
    'temporarily_unavailable': [503],
    'rate_limited': [429],
    'invalid_envelope': [400],
  };

  static AddAutoDiscovery response(
    String stage,
    int status,
    Map<String, dynamic> body,
  ) {
    if (!['availability', 'fetch'].contains(stage)) {
      return const AddAutoDiscovery('malformed', 'invalid_shape');
    }
    try {
      TrustedAddAutoAdapter.checkHttpBody(
        status == 200
            ? stage == 'fetch'
                  ? 'records'
                  : 'availability'
            : 'error',
        body,
      );
      // log-hygiene: ignore The relay add_auto.discover boundary reports this closed malformed observation.
    } on FormatException catch (error) {
      // Pure validation propagates a closed observation to the relay's
      // add_auto.discover diagnostic boundary, never exception prose.
      return AddAutoDiscovery(
        'malformed',
        error.message == 'limit_exceeded' ? 'limit_exceeded' : 'invalid_shape',
      );
    }
    if (status == 200) {
      return AddAutoDiscovery(stage == 'fetch' ? 'records' : 'available', null);
    }
    final code = body['error'] as String;
    if (!(_statuses[code]?.contains(status) ?? false)) {
      return const AddAutoDiscovery('malformed', 'invalid_shape');
    }
    if ([
      'not_found',
      'unknown_operation',
      'unsupported_operation',
    ].contains(code)) {
      return AddAutoDiscovery('unsupported', code);
    }
    if (stage == 'fetch' && code == 'unavailable') {
      return const AddAutoDiscovery('empty', 'unavailable');
    }
    return AddAutoDiscovery('refused', code);
  }

  static Future<AddAutoDiscovery> observe(
    String stage,
    int status,
    Map<String, dynamic> body,
    String input,
    String origin,
    int now,
  ) async {
    final parsed = await TrustedAddCode.parse(input);
    final result = response(stage, status, body);
    if (result.kind != 'records') return result;
    final ids = <String>{};
    final tickets = <Map<String, dynamic>>[];
    for (final raw in body['records']) {
      final record = protocolMap(raw);
      if (!ids.add(record['header']['record_id'])) {
        return const AddAutoDiscovery('malformed', 'invalid_shape');
      }
      if (record['header']['locator'] != parsed['locator']) continue;
      try {
        tickets.add(
          await TrustedAddAuto.openRecord(input, record, origin, now),
        );
        // log-hygiene: ignore The relay add_auto.discover boundary reports the aggregate invalid_records outcome.
      } on Object {
        // The relay reports the aggregate invalid_records observation. An
        // unrelated authenticated-shape collision cannot hide a usable ticket.
        continue;
      }
    }
    if (tickets.length > 1) {
      return const AddAutoDiscovery('conflict', 'protocol_conflict');
    }
    if (tickets.isEmpty) {
      return const AddAutoDiscovery('invalid_records', 'unavailable');
    }
    return AddAutoDiscovery('ticket', null, ticket: tickets.single);
  }
}

/// Only an exact pre-context discovery response may request legacy discovery.
/// This local signal is never accepted from ticket/status/evidence operations.
final class AddAutoDiscoveryFallback with LoggableError implements Exception {
  const AddAutoDiscoveryFallback(this.code);
  final String code;

  @override
  String get errorCode => switch (code) {
    'unavailable' => AppErrorCode.addAutoUnavailable,
    'not_found' => AppErrorCode.addAutoNotFound,
    'unknown_operation' => AppErrorCode.addAutoUnknownOperation,
    'unsupported_operation' => AppErrorCode.addAutoUnsupportedOperation,
    _ => AppErrorCode.addAutoInvalidShape,
  };
}
