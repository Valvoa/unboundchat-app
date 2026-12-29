// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:crypto/crypto.dart' as hashes;
import '../e2e/protocol/protocol.dart';
import 'hermes_e2e_gateway.dart' show HermesE2eRemoteRefusal;

/// Separate extension admission; the frozen v3 event schema stays unchanged.
void validateHistoryImportRequest(Map<String, dynamic> b) {
  switch (b['command']) {
    case 'list':
      exact(b, ['command', 'after', 'limit']);
      _text(b['after'], 200);
      _integer(b['limit'], 1, 20);
    case 'begin':
      exact(b, ['command', 'job', 'session']);
      requireHex(b['job'], 16);
      _text(b['session'], 200, nonempty: true);
    case 'page':
      exact(b, ['command', 'job', 'cursor']);
      requireHex(b['job'], 16);
      validateHistoryImportCursor(protocolMap(b['cursor']));
    case 'cancel':
    case 'resume':
      exact(b, ['command', 'job']);
      requireHex(b['job'], 16);
    default:
      protocolFail('invalid_shape');
  }
}

/// Checks the independent historical row/fragment cursor.
void validateHistoryImportCursor(Map<String, dynamic> c) {
  exact(c, ['after', 'offset']);
  requireInteger(c['after']);
  requireInteger(c['offset']);
}

/// Rejects unknown fields and over-budget historical replies before storage.
void validateHistoryImportResult(Map<String, dynamic> b) {
  if (canonical(b).length > 49152) {
    protocolFail('limit_exceeded');
  }
  if (b['command'] == 'list') {
    exact(b, ['command', 'sessions', 'next']);
    final sessions = b['sessions'];
    if (sessions is! List || sessions.length > 20) {
      protocolFail('invalid_shape');
    }
    for (final s in sessions) {
      _session(protocolMap(s));
    }
    if (b['next'] != null) {
      _text(b['next'], 200, nonempty: true);
    }
    return;
  }
  final page = b['command'] == 'page';
  if (!['begin', 'cancel', 'resume', 'page'].contains(b['command'])) {
    protocolFail('invalid_shape');
  }
  exact(b, [
    'command',
    'job',
    'state',
    'session',
    'cursor',
    if (page) ...['next', 'events'],
  ]);
  requireHex(b['job'], 16);
  if (!['active', 'cancelled', 'complete'].contains(b['state'])) {
    protocolFail('invalid_shape');
  }
  _session(protocolMap(b['session']));
  validateHistoryImportCursor(protocolMap(b['cursor']));
  if (!page) {
    return;
  }
  validateHistoryImportCursor(protocolMap(b['next']));
  final events = b['events'];
  if (events is! List || events.length > 16) {
    protocolFail('invalid_shape');
  }
  for (final e in events) {
    exact(e, [
      'id',
      'message',
      'role',
      'text',
      'at',
      'offset',
      'final',
      'unavailableMedia',
    ]);
    requireHex(e['id'], 32);
    requireHex(e['message'], 32);
    _text(e['role'], 32, nonempty: true);
    if (e['text'] is! String || (e['text'] as String).runes.length > 6000) {
      protocolFail('invalid_shape');
    }
    _integer(e['at'], 0, 8640000000000000);
    requireInteger(e['offset']);
    _integer(e['unavailableMedia'], 0, 10000);
    if (e['final'] is! bool) {
      protocolFail('invalid_shape');
    }
  }
}

void _session(Map<String, dynamic> s) {
  exact(s, [
    'session',
    'conversation',
    'importedFrom',
    'title',
    'startedAt',
    'endedAt',
    'messageCount',
    'readOnly',
  ]);
  _text(s['session'], 200, nonempty: true);
  if (s['conversation'] is! String ||
      !RegExp(r'^hi-[a-f0-9]{64}$').hasMatch(s['conversation'] as String)) {
    protocolFail('invalid_shape');
  }
  if (s['importedFrom'] is! String ||
      !RegExp(r'^[a-zA-Z0-9_-]{1,64}$').hasMatch(s['importedFrom'] as String)) {
    protocolFail('invalid_shape');
  }
  if (s['title'] != null) {
    _text(s['title'], 255);
  }
  _integer(s['startedAt'], 0, 8640000000000000);
  if (s['endedAt'] != null) {
    _integer(s['endedAt'], 0, 8640000000000000);
  }
  requireInteger(s['messageCount']);
  if (s['readOnly'] != true) {
    protocolFail('invalid_shape');
  }
}

void _text(dynamic v, int max, {bool nonempty = false}) {
  if (v is! String ||
      v.length > max ||
      nonempty && v.isEmpty ||
      RegExp(r'[\x00-\x1f\x7f]').hasMatch(v)) {
    protocolFail('invalid_shape');
  }
}

void _integer(dynamic n, int min, int max) {
  requireInteger(n, min);
  if ((n as int) > max) {
    protocolFail('invalid_shape');
  }
}

/// Pins the last committed page so a changed retry cannot be silently ignored.
String historyImportFingerprint(Map<String, dynamic> result) =>
    hashes.sha256.convert(canonical(result)).toString();

/// Stored only with local historical text, never in diagnostics.
String historyImportTextHash(String text) =>
    hashes.sha256.convert(utf8.encode(text)).toString();

/// Content-free command names for import diagnostics.
enum HistoryImportOperation { list, begin, page, cancel, resume, invalid }

/// Unknown input is represented by a fixed enum value, never logged verbatim.
HistoryImportOperation historyImportOperation(Map<String, dynamic> body) =>
    HistoryImportOperation.values
        .where((op) => op.name == body['command'])
        .firstOrNull ??
    HistoryImportOperation.invalid;

/// Safe failure categories; exception messages and imported content stay private.
enum HistoryImportFault {
  invalidPayload,
  deleted,
  identity,
  cursor,
  page,
  fragmentGap,
  fragmentConflict,
  finishedText,
  finishedLength,
  finishedIntegrity,
  message,
  checkpoint,
  job,
  storage,
  transport,
}

/// Maps only known local sentinels; an unknown error never supplies log text.
HistoryImportFault historyImportFault(Object error) {
  if (error is HermesE2eRemoteRefusal) return HistoryImportFault.transport;
  if (error is FormatException) return HistoryImportFault.invalidPayload;
  if (error is StateError) {
    return switch (error.message) {
      'history_deleted' => HistoryImportFault.deleted,
      'history_identity_conflict' => HistoryImportFault.identity,
      'history_cursor_conflict' => HistoryImportFault.cursor,
      'history_page_conflict' => HistoryImportFault.page,
      'history_fragment_gap' => HistoryImportFault.fragmentGap,
      'history_fragment_conflict' => HistoryImportFault.fragmentConflict,
      'history_finished_text' => HistoryImportFault.finishedText,
      'history_finished_length' => HistoryImportFault.finishedLength,
      'history_finished_integrity' => HistoryImportFault.finishedIntegrity,
      'history_message_conflict' => HistoryImportFault.message,
      'history_checkpoint_missing' => HistoryImportFault.checkpoint,
      'history_job_conflict' => HistoryImportFault.job,
      _ => HistoryImportFault.storage,
    };
  }
  return HistoryImportFault.transport;
}

/// Bounded connector causes that can appear in an exported app log.
enum HistoryImportRemoteFault {
  peersUpgrade,
  schema,
  source,
  inventoryLimit,
  chain,
  messageLimit,
  sourceChanged,
  job,
  cursor,
  session,
  jobLimit,
  cancelled,
  conflict,
  shape,
  capacity,
  unsupported,
  unknown,
}

/// Accepts only known wire codes; arbitrary connector strings are never logged.
HistoryImportRemoteFault historyImportRemoteFault(dynamic code) =>
    switch (code) {
      'history_peers_upgrade_required' => HistoryImportRemoteFault.peersUpgrade,
      'history_schema_unsupported' => HistoryImportRemoteFault.schema,
      'history_source_unavailable' ||
      'history_source_invalid' ||
      'history_profile_invalid' => HistoryImportRemoteFault.source,
      'history_inventory_limit' => HistoryImportRemoteFault.inventoryLimit,
      'history_chain_invalid' => HistoryImportRemoteFault.chain,
      'history_message_limit' => HistoryImportRemoteFault.messageLimit,
      'history_source_changed' => HistoryImportRemoteFault.sourceChanged,
      'history_job_unavailable' => HistoryImportRemoteFault.job,
      'history_cursor_invalid' => HistoryImportRemoteFault.cursor,
      'history_session_unavailable' => HistoryImportRemoteFault.session,
      'history_job_limit' => HistoryImportRemoteFault.jobLimit,
      'history_import_cancelled' => HistoryImportRemoteFault.cancelled,
      'idempotency_conflict' => HistoryImportRemoteFault.conflict,
      'invalid_shape' => HistoryImportRemoteFault.shape,
      'storage_overflow' ||
      'limit_exceeded' => HistoryImportRemoteFault.capacity,
      'unsupported_operation' => HistoryImportRemoteFault.unsupported,
      _ => HistoryImportRemoteFault.unknown,
    };
