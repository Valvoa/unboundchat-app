// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import '../../core/errors/exceptions.dart';
import '../../features/e2e/application/protocol_pairing_actions.dart';
import '../e2e/manual_pairing_clock.dart';
import '../e2e/protocol/protocol.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import 'hermes_e2e_mailbox.dart';

/// Seals each bootstrap packet and verifies connector replies before the
/// pairing session checks the transcript and the user's two confirmations.
final class HermesE2ePairingExchange implements PairingExchange {
  HermesE2ePairingExchange({
    required this.mailbox,
    required this.wire,
    this.reconnect,
    this.memberConnection,
    this.admitMember,
    this.onExpiry,
    int Function()? now,
    Duration Function()? elapsed,
    this.retryDelay = const Duration(seconds: 1),
  }) : now = now ?? (() => DateTime.now().millisecondsSinceEpoch),
       _elapsed = elapsed;
  HermesMailboxSession mailbox;
  final Future<HermesMailboxSession> Function()? reconnect, memberConnection;
  final Future<void> Function()? admitMember;
  final Future<void> Function()? onExpiry;
  final int Function() now;
  final Duration Function()? _elapsed;
  ManualPairingClock? _clock;
  final Duration retryDelay;
  Map<String, dynamic>? _lastFrame, _result, _receivedResult;
  bool _closed = false;
  Timer? _expiry;
  String? _pairId;
  final _seen = <String>{};
  final PairingWire wire;
  @override
  final chain = <Map<String, dynamic>>[];

  Future<void> _send(String operation, Map<String, dynamic> body) async {
    final time = now();
    // Retain the first packet's live window through confirmation and reconnects.
    // Signed packet timestamps and freshness still use the wall clock.
    _clock ??= ManualPairingClock(wallNow: () => time, elapsed: _elapsed);
    final frame = protocolMap(
      parseCanonical(await wire.seal(operation, body, time)),
    );
    _lastFrame = frame;
    mailbox.send(frame);
  }

  Future<Map<String, dynamic>> _next(String operation) async {
    final reply = await wire.open(canonical(await mailbox.next()));
    if (reply['operation'] != operation) {
      protocolFail('invalid_shape');
    }
    return protocolMap(reply['body']);
  }

  /// No hello is released until the complete, pinned chain has been checked.
  Future<void> prepareTrustedAdd(Map<String, dynamic> invite) async {
    await parseTrustedAddInvitation(canonical(invite), now());
    final hash = hex(await sha256(canonical(invite)));
    chain.clear();
    var epoch = 0;
    while (epoch < invite['body']['epoch']) {
      await _send('chain_request', {
        'device': (await wire.store.readSnapshot())['pair']['device'],
        'invitation_hash': hash,
        'after_epoch': epoch,
      });
      final page = await _next('chain_result');
      final lists = await verifyTrustedAddPage(invite, epoch, page);
      chain.addAll(lists);
      epoch += lists.length;
    }
    await verifyTrustedAddChain(invite, chain);
    await wire.store.transaction((state) async {
      final pair = protocolMap(state['pair']);
      pair['trustedChain'] = chain;
      pair['trustedHead'] = {
        'epoch': invite['body']['epoch'],
        'hash': invite['body']['list_hash'],
      };
    });
  }

  @override
  Future<Map<String, dynamic>> challenge(Map<String, dynamic> hello) async {
    await _send('hello', hello);
    return _next('challenge');
  }

  @override
  Future<void> proof(Map<String, dynamic> proof) => _send('proof', proof);

  @override
  Future<Map<String, dynamic>> confirm(
    Map<String, dynamic> confirmation,
    Future<Map<String, dynamic>> Function(Map<String, dynamic>) signCandidate,
  ) async {
    if (_result != null) return _result!;
    if (_receivedResult != null) return _completeMemberAdmission();
    final clock = _clock ??= ManualPairingClock(
      wallNow: now,
      elapsed: _elapsed,
    );
    final state = await wire.store.readSnapshot();
    final expires = state['pair']['qr']['expires'] as int;
    _pairId = state['pair']['id'] as String;
    _expiry?.cancel();
    _expiry = Timer(
      Duration(milliseconds: (expires - clock.now()).clamp(0, 600000)),
      () async {
        try {
          await onExpiry?.call();
        } on Object catch (error) {
          AppLogger.instance.event(
            LogEvents.apiHermesReconciliationDegraded,
            fields: pairingReconciliationFailureFields(
              error,
              binding: wire.store.binding,
              invitationId: _pairId,
              reason: LogValue.token(e2eFailureReason(error)),
            ),
          );
        }
      },
    );
    var sendConfirmation = true;
    while (!_closed) {
      try {
        if (clock.now() >= expires) {
          await onExpiry?.call();
          final recovered = await _reconcile();
          if (recovered != null) return _result = recovered;
          throw PairingWaitUnknown();
        }
        if (sendConfirmation) {
          await _send('confirm', confirmation);
          sendConfirmation = false;
        }
        final frame = await mailbox.next();
        final reply = await wire.open(canonical(frame));
        final id = frame['envelope']['header']['id'] as String;
        final duplicate = !_seen.add(id);
        if (_seen.length > 16) protocolFail('limit_exceeded');
        if (duplicate ||
            reply['operation'] == 'challenge' ||
            reply['operation'] == 'chain_result') {
          trustedAddEvent(
            'reconciliation_pending_ignored',
            binding: wire.store.binding,
            invitationId: _pairId,
          );
          continue;
        }
        if (reply['operation'] == 'candidate') {
          final list = await signCandidate(protocolMap(reply['body']));
          await _send('commit', list);
          continue;
        }
        if (reply['operation'] != 'result') protocolFail('invalid_shape');
        _receivedResult = protocolMap(reply['body']);
        return _completeMemberAdmission();
      } on Object catch (error) {
        if (_closed) rethrow;
        if (error is! TimeoutException &&
            error is! SocketException &&
            error is! WebSocketException &&
            !(error is FormatException && error.message == 'pair_expired')) {
          rethrow;
        }
        if (error is PairingWaitUnknown) rethrow;
        trustedAddEvent(
          'wait_reconnect',
          error: error,
          binding: wire.store.binding,
          invitationId: _pairId,
        );
        await mailbox.close();
        if (clock.now() >= expires) await onExpiry?.call();
        final recovered = await _reconcile();
        if (recovered != null) return _result = recovered;
        if (clock.now() >= expires || reconnect == null) {
          await onExpiry?.call();
          final finalReceipt = await _reconcile();
          if (finalReceipt != null) return _result = finalReceipt;
          throw PairingWaitUnknown();
        }
        // Keep retrying connection failures within the original offer window.
        while (!_closed && clock.now() < expires) {
          await Future<void>.delayed(retryDelay);
          if (_closed || clock.now() >= expires) break;
          try {
            final next = await reconnect!();
            if (_closed) {
              await next.close();
              throw const AsyncOperationCancelledException('owner_closed');
            }
            mailbox = next;
            if (clock.now() < expires && _lastFrame != null) {
              mailbox.send(_lastFrame!);
            }
            break;
          } on Object catch (connectError) {
            trustedAddEvent(
              'wait_reconnect',
              error: connectError,
              binding: wire.store.binding,
              invitationId: _pairId,
            );
            if (_closed) rethrow;
          }
        }
      }
    }
    throw const AsyncOperationCancelledException('owner_closed');
  }

  Future<Map<String, dynamic>> _completeMemberAdmission() async {
    try {
      await admitMember?.call();
      if (_closed) {
        throw const AsyncOperationCancelledException('owner_closed');
      }
      return _result = _receivedResult!;
    } on Object catch (error) {
      AppLogger.instance.event(
        LogEvents.apiHermesReconciliationDegraded,
        fields: pairingReconciliationFailureFields(
          error,
          binding: wire.store.binding,
          invitationId: _pairId,
          reason: LogValue.token(e2eFailureReason(error)),
        ),
      );
      rethrow;
    }
  }

  /// Member admission and the signed chain reconcile an uncertain commit.
  Future<Map<String, dynamic>?> _reconcile() async {
    if (memberConnection == null) return null;
    HermesMailboxSession? member;
    try {
      member = await memberConnection!();
      if (_closed) return null;
      member.send({'type': 'lists', 'after_epoch': chain.length, 'limit': 1});
      final frame = await member.next();
      exact(frame, ['type', 'lists', 'more']);
      final lists = frame['lists'];
      if (frame['type'] != 'list_batch' ||
          lists is! List ||
          lists.length != 1 ||
          frame['more'] is! bool) {
        protocolFail('invalid_shape');
      }
      // PairingSession owns signature, predecessor and exact endpoint checks.
      trustedAddEvent('reconciliation_received', binding: wire.store.binding);
      return protocolMap(lists.single);
    } on Object catch (error) {
      AppLogger.instance.event(
        LogEvents.apiHermesReconciliationDegraded,
        fields: pairingReconciliationFailureFields(
          error,
          binding: wire.store.binding,
          invitationId: _pairId,
          reason: LogValue.token(e2eFailureReason(error)),
        ),
      );
      return null;
    } finally {
      await member?.close();
    }
  }

  @override
  Future<void> close() async {
    _closed = true;
    _expiry?.cancel();
    await mailbox.close();
  }
}

/// A stopped pairing wait needs reconciliation before claiming an outcome.
final class PairingWaitUnknown extends TimeoutException with LoggableError {
  PairingWaitUnknown() : super('pairing_outcome_unknown');
  @override
  String get errorCode => AppErrorCode.e2ePairingOutcomeUnknown;
}
