// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import '../../logging/app_logger.dart';
import '../../logging/log_events.dart';
import '../../logging/log_fields.dart';
import '../../../core/errors/exceptions.dart';
import '../../../core/utils/log_ref.dart';
import 'protocol.dart';
import 'mailbox_auth.dart';

/// A versioned private invitation. The embedded frozen QR stays byte-compatible.
Future<Map<String, dynamic>> parseTrustedAddInvitation(
  List<int> bytes,
  int now,
) async {
  final invite = protocolMap(parseCanonical(bytes, maxBytes: 12288));
  exact(invite, ['body', 'signature']);
  final b = protocolMap(invite['body']);
  exact(b, ['extension', 'qr', 'owner_key', 'admin', 'epoch', 'list_hash']);
  if (b['extension'] != 'trusted_add_v1') protocolFail('unsupported_version');
  final qr = parsePairingQr(canonical(b['qr']), now);
  requireHex(b['owner_key'], 32);
  requireHex(b['list_hash'], 32);
  requireHex(invite['signature'], 64);
  requireInteger(b['epoch'], 1);
  if (b['epoch'] > 1024) protocolFail('limit_exceeded');
  if (b['admin'] is! bool) protocolFail('invalid_shape');
  if (!await verifySignature(qr['connector_sign'] as String, [
    ...utf8.encode('UnboundChat/trusted_add_v1/invitation\x00'),
    ...canonical(b),
  ], invite['signature'] as String)) {
    protocolFail('invalid_signature');
  }
  return invite;
}

/// Check every owner signature and rotation, then match the invitation's head.
Future<void> verifyTrustedAddChain(
  Map<String, dynamic> invite,
  List<Map<String, dynamic>> chain,
) async {
  final b = protocolMap(invite['body']), qr = protocolMap(b['qr']);
  if (chain.length != b['epoch']) protocolFail('list_rollback');
  Map<String, dynamic>? previous;
  for (final list in chain) {
    await verifyDeviceList(list, b['owner_key'] as String, previous);
    final body = protocolMap(list['body']);
    if (body['binding'] != qr['binding'] ||
        body['connector']['id'] != qr['connector_id'] ||
        body['connector']['sign_key'] != qr['connector_sign']) {
      protocolFail('untrusted_signer');
    }
    previous = list;
  }
  if (previous == null ||
      hex(await sha256(canonical(previous))) != b['list_hash'] ||
      previous['body']['connector']['key_id'] != qr['connector_key_id'] ||
      previous['body']['connector']['enc_key'] != qr['connector_enc']) {
    protocolFail('list_rollback');
  }
}

/// Page correlation is checked before the full owner-signed chain is accepted.
Future<List<Map<String, dynamic>>> verifyTrustedAddPage(
  Map<String, dynamic> invite,
  int after,
  Map<String, dynamic> page,
) async {
  exact(page, ['invitation_hash', 'after_epoch', 'lists', 'more']);
  if (canonical(page).length > 49152) protocolFail('limit_exceeded');
  final lists = page['lists'];
  requireInteger(after);
  if (page['invitation_hash'] != hex(await sha256(canonical(invite))) ||
      page['after_epoch'] != after ||
      lists is! List ||
      lists.isEmpty ||
      lists.length > 32 ||
      after + lists.length > invite['body']['epoch'] ||
      page['more'] != (after + lists.length < invite['body']['epoch'])) {
    protocolFail('list_rollback');
  }
  final result = lists.map(protocolMap).toList();
  for (var index = 0; index < result.length; index++) {
    if (protocolMap(result[index]['body'])['epoch'] != after + index + 1) {
      protocolFail('list_rollback');
    }
  }
  return result;
}

/// Erases bearer material while keeping lifetime invitation/replay receipts.
/// Startup abandons even unexpired displays: a dead process cannot own consent.
Future<void> sweepTrustedAddSecrets(
  SecureProtocolStore store, {
  bool startup = false,
  bool committed = false,
  int? now,
}) async {
  final time = now ?? DateTime.now().millisecondsSinceEpoch;
  String? changed, erasedPair;
  await store.transaction((s) async {
    final pending = s['deviceAdd'];
    if (pending == null) return;
    final qr = pending['invitation']?['body']?['qr'] ?? pending['qr'];
    final expires = qr?['expires'] ?? pending['expires'];
    if (!startup && !committed && (expires == null || time < expires)) return;
    final pairId = qr?['pair_id'] ?? pending['pairId'];
    final state = committed
        ? 'paired'
        : expires != null && time >= expires
        ? 'expired'
        : 'cancel_pending';
    if (pending['state'] == 'cancelled' || pending['state'] == 'paired') return;
    pending['headHash'] ??= pending['invitation']?['body']?['list_hash'];
    pending['epoch'] ??= pending['invitation']?['body']?['epoch'];
    pending.remove('qr');
    pending.remove('invitation');
    pending['pairId'] = pairId;
    pending['expires'] = expires;
    pending['state'] = state;
    for (final receipt in s['offeredPairs'] as List? ?? []) {
      if (receipt['id'] == pairId) receipt['state'] = state;
    }
    changed = state;
    erasedPair = pairId as String?;
    if (committed || state == 'expired') s.remove('deviceAdd');
  });
  if (changed != null) {
    trustedAddEvent(changed!, invitationId: erasedPair, binding: store.binding);
  }
}

/// Content-free support trail shared by lifecycle and feature controllers.
void trustedAddEvent(
  String state, {
  Object? error,
  Duration? elapsed,
  String? invitationId,
  String? binding,
  String? routing,
}) {
  AppLogger.instance.event(
    state.startsWith('authority_')
        ? LogEvents.apiHermesAuthorityBlocked
        : state == 'wait_reconnect'
        ? LogEvents.apiHermesWaitDegraded
        : state.startsWith('reconciliation_')
        ? (error == null && state != 'reconciliation_unknown'
              ? LogEvents.apiHermesReconciliationObserved
              : LogEvents.apiHermesReconciliationDegraded)
        : error == null
        ? LogEvents.apiHermesPathObserved
        : error is TimeoutException
        ? LogEvents.apiHermesConnectTimedOut
        : LogEvents.apiHermesConnectDegraded,
    fields: {
      'operation': LogValue.token('trusted_add'),
      'stage': LogValue.token('trusted_add'),
      'state': LogValue.token(state),
      if (routing != null) 'routing': LogValue.token(routing),
      if (invitationId != null)
        'invitationId': LogValue.ref(LogRef.opaque(invitationId)),
      'gateway': LogValue.ref(LogRef.gateway(binding)),
      if (elapsed != null) 'elapsedMs': LogValue.elapsed(elapsed),
      if (error is LoggableError) ...error.fields,
      if (error != null) 'errorRuntimeType': LogValue.errorType(error),
      if (error != null)
        'reason': LogValue.token(_trustedAddErrorReason(error)),
      if (state == 'authority_denied' ||
          state == 'authority_busy' ||
          state == 'wait_reconnect' ||
          state == 'reconciliation_unknown')
        'errorCode': LogValue.errorCode(switch (state) {
          'authority_denied' => AppErrorCode.e2eOwnerAuthorityRequired,
          'authority_busy' => AppErrorCode.e2eAuthorityBusy,
          'wait_reconnect' => AppErrorCode.e2ePairingWaitReconnect,
          _ => AppErrorCode.e2ePairingOutcomeUnknown,
        })
      else if (error != null)
        'errorCode': LogValue.errorCode(
          error is LoggableError
              ? error.errorCode
              : AppErrorCode.remoteOperationOutcomeUnknownUnclassified,
        ),
    },
  );
}

// Only local protocol codes may enter diagnostics. Exception messages can
// contain private platform data, so all other text is discarded.
String _trustedAddErrorReason(Object error) {
  if (error is LoggableError &&
      error.errorCode == AppErrorCode.hermesConnectorRefused) {
    return 'remote_rejected';
  }
  if (error is TimeoutException) return 'timeout';
  if (error is FormatException) {
    return switch (error.message) {
      'revision_conflict' => 'revision_conflict',
      'forbidden' => 'forbidden',
      'pair_used' => 'pair_used',
      'pair_expired' => 'pair_expired',
      'clock_skew' => 'clock_skew',
      'invalid_signature' => 'invalid_signature',
      'recovery_blocked' => 'recovery_blocked',
      'work_busy' => 'work_busy',
      _ => 'invalid_protocol',
    };
  }
  return 'local_unavailable';
}

/// Offer action IDs are cancellation-only handles, never key-rotation plans.
/// Keep recognizing completed offers so delayed cancel receipts stay harmless.
bool isTrustedAddCancellationHandle(
  Map<String, dynamic> state,
  Map<String, dynamic> plan,
) {
  final id = plan['plan_id'];
  if (id == null || id != plan['clientActionId']) return false;
  return state['deviceAdd']?['actionId'] == id ||
      (state['offeredPairs'] as List? ?? []).any((r) => r['actionId'] == id);
}

/// Only fixed local codes leave a protocol boundary; never exception content.
String e2eFailureReason(Object error) =>
    error is LoggableError &&
        error.errorCode == AppErrorCode.hermesConnectorRefused
    ? 'remote_rejected'
    : error is MailboxAuthException
    ? error.reason
    : error is FormatException
    ? switch (error.message) {
        'blob_transport_refused' => 'blob_transport_refused',
        'downgrade_refused' => 'downgrade_refused',
        'history_job_unavailable' => 'history_job_unavailable',
        'history_reply_mismatch' => 'history_reply_mismatch',
        'history_request_limit' => 'history_request_limit',
        'idempotency_conflict' => 'idempotency_conflict',
        'invalid_mailbox_url' => 'invalid_mailbox_url',
        'limit_exceeded' => 'limit_exceeded',
        'e2e_state_full' => 'e2e_state_full',
        'media_incomplete' => 'media_incomplete',
        'pair_expired' => 'pair_expired',
        'clock_skew' => 'clock_skew',
        'pair_used' => 'pair_used',
        'prompt_outdated' => 'prompt_outdated',
        'recipient_mismatch' => 'recipient_mismatch',
        'replay_rejected' => 'replay_rejected',
        'rotation_required' => 'rotation_required',
        'scope_mismatch' => 'scope_mismatch',
        'sequence_exhausted' => 'sequence_exhausted',
        'stream_busy' => 'stream_busy',
        'stream_closed' => 'stream_closed',
        'stream_expired' => 'stream_expired',
        'unsupported_operation' => 'unsupported_operation',
        'unsupported_version' => 'unsupported_version',
        'wrong_direction' => 'wrong_direction',
        'wrong_phone' => 'wrong_phone',
        'wrong_stream' => 'wrong_stream',
        'invalid_shape' => 'invalid_shape',
        'invalid_encoding' => 'invalid_encoding',
        'untrusted_signer' => 'untrusted_signer',
        'invalid_signature' => 'invalid_signature',
        'invalid_key' => 'invalid_key',
        'recovery_blocked' => 'recovery_blocked',
        'sequence_gap' => 'sequence_gap',
        'stale_epoch' => 'stale_epoch',
        'list_rollback' => 'list_rollback',
        'mailbox_unavailable' => 'mailbox_unavailable',
        'revision_conflict' => 'revision_conflict',
        'forbidden' => 'forbidden',
        'unauthenticated' => 'unauthenticated',
        'work_busy' => 'work_busy',
        _ => 'invalid_protocol',
      }
    : error is TimeoutException
    ? 'timeout_unknown'
    : mailboxUpgradeRefused(error)
    ? 'relay_refused'
    : 'local_unavailable';

/// Shared content-free diagnostics for a failed encrypted connection step.
void e2eConnectDegraded(String stage, Object error, String? binding) {
  AppLogger.instance.event(
    error is TimeoutException
        ? LogEvents.apiHermesConnectTimedOut
        : LogEvents.apiHermesConnectDegraded,
    fields: {
      'stage': LogValue.token(stage),
      'gateway': LogValue.ref(LogRef.gateway(binding)),
      'errorRuntimeType': LogValue.errorType(error),
      'errorCode': LogValue.errorCode(
        error is LoggableError ? error.errorCode : AppErrorCode.asyncReadFailed,
      ),
      'reason': LogValue.token(e2eFailureReason(error)),
      ...mailboxUpgradeFields(error),
      if (error is LoggableError) ...error.fields,
      if (error is MailboxAuthException && error.relayCode != null)
        'relayCode': LogValue.token(error.relayCode!),
      if (error is MailboxAuthException && error.closeCode != null)
        'closeCode': LogValue.count(error.closeCode!),
      if (error is MailboxAuthException && error.clockSkewMs != null)
        'clockSkewMs': LogValue.number(error.clockSkewMs!),
    },
  );
}
