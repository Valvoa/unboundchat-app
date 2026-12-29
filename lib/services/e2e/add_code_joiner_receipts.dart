// SPDX-License-Identifier: MIT
part of 'add_code_joiner.dart';

/// The sole post-bootstrap reader feeds the same receipt verifier as catch-up.
extension _AddCodeJoinerReceipts on AddCodeJoiner {
  void _listenForStatus() {
    final mailbox = _mailbox;
    if (!automatic ||
        mailbox == null ||
        _wire == null ||
        identical(_noticeMailbox, mailbox)) {
      return;
    }
    _noticeMailbox = mailbox;
    // Chain/challenge reads have finished before this reader starts. All later
    // bootstrap traffic is one-way; HTTP catch-up remains independent.
    _noticeReader = () async {
      try {
        while (!_closed && identical(_mailbox, mailbox)) {
          final status = await _next('join_status', notices: true);
          if (_closed || !identical(_mailbox, mailbox)) return;
          exact(status, [
            'request_id',
            'offer_hash',
            'transcript_hash',
            'state',
            'missing_survivors',
            'approval',
            'plan_binding',
            'list',
            'receipt',
            'terminal',
          ]);
          requireHex(status['request_id'], 16);
          requireHex(status['offer_hash'], 32);
          if (status['transcript_hash'] != null) {
            requireHex(status['transcript_hash'], 32);
          }
          requireInteger(status['missing_survivors']);
          _pushedStatus = status;
          addCodeEvent(
            AddCodeOperation.receipt,
            'evidence_received',
            side: 'joiner',
          );
          _refresh?.notice();
        }
        // log-hygiene: ignore addCodeEvent emits the typed error and stable code at this boundary.
      } on Object catch (error) {
        _socketStatusKnown = false;
        // The independent signed read remains the recovery path. Closing this
        // socket cannot turn a missing receipt into a negative outcome.
        addCodeEvent(
          AddCodeOperation.receipt,
          'reader_unavailable',
          error: error,
          side: 'joiner',
        );
        await mailbox.close();
        if (identical(_mailbox, mailbox)) {
          _mailbox = null;
          if (_bootstrapLive) {
            // A lost receiver is a reconnect/catch-up wake, not evidence of a
            // negative result. Existing read admission and timers still apply.
            // Repeated receiver losses carry no peer transition. Catch up
            // immediately, but preserve the reads reserved for real delivery
            // hints and local confirmation.
            _refresh?.notice();
          }
        }
      } finally {
        if (identical(_noticeMailbox, mailbox)) _noticeMailbox = null;
      }
    }();
  }

  Future<void> _applyStatus(
    Map<String, dynamic> pending,
    Map<String, dynamic> qr,
    Map<String, dynamic> status, {
    bool superseded = false,
  }) async {
    final op = (await _store!.readSnapshot())['addCode'];
    if (status['offer_hash'] != await TrustedAddCode.hash(pending['offer'])) {
      protocolFail('scope_mismatch');
    }
    if (!_comparisonAcknowledged &&
        const {
          'joiner_confirmed',
          'approved',
          'staging',
          'committed',
        }.contains(status['state'])) {
      // This authenticated observation acknowledges delivery only. Local
      // consent and the complete winning receipt still gate installation.
      _comparisonAcknowledged = true;
      addCodeEvent(
        AddCodeOperation.comparison,
        'comparison_acknowledged',
        side: 'joiner',
      );
    }
    if (status['terminal'] != null) {
      await verifyAddCodeTerminal(
        _store!,
        protocolMap(pending['offer']),
        protocolMap(status['terminal']),
      );
      _show(
        _rejected ? AddCodePhase.rejected : AddCodePhase.unavailable,
        terminal: true,
      );
      await _finish(pending);
      await _keys!.retire();
      return;
    }
    if (status['receipt'] == null) {
      if (status['state'] == 'joining' && !_comparisonAcknowledged) {
        await _replayBootstrap(pending, qr);
      }
      // The immutable queued reply can predate a delivery received while it
      // was pending. Drain that hint with a fresh observation immediately.
      if (superseded) {
        addCodeEvent(
          AddCodeOperation.reconcile,
          'status_superseded',
          side: 'joiner',
        );
        _arm();
        _refresh?.notice();
      }
      return;
    }
    final rejected = _rejected || op['fence'] != null;
    await _session!.acceptCommitted(
      status,
      rejected ? (op['generation'] as int) - 1 : op['generation'],
      historicalRejected: rejected,
    );
    if (rejected) {
      _show(AddCodePhase.rejected);
      await _finish(pending);
      return;
    }
    await _install(pending, qr);
  }
}
