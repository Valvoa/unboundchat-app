// SPDX-License-Identifier: MIT
part of 'trusted_add_auto_session.dart';

/// Losing a witness removes positive rights, not saved winner/read rights.
extension TrustedAddAutoRecoverySession on TrustedAddAutoSession {
  Future<void> reconcileOnly({
    AddAutoFailure reason = AddAutoFailure.pairExpired,
  }) async {
    store.disableAddAutoCreation();
    await traceAddAuto(
      AddAutoOperation.negotiate,
      side,
      () => store.transaction((state) async {
        final op = protocolMap(state['addAuto']);
        op['creationDisabled'] = true;
        // The App request ID is journaled before dispatch. Without it there
        // can be no connector reservation, even if the creation write ACK died.
        final unexposed =
            owner &&
            op['bundle'] == null &&
            op['appIds']?['trusted_add_auto_offer'] == null &&
            op['notices']?['offer_bundle'] == null &&
            op['putAttempted'] != true;
        if (unexposed) {
          op['state'] = 'noncommitted';
          op['localDisposition'] = 'unexposed';
          _eraseBearer(op);
          return;
        }
        await _recoveryCancel(op);
        if (!owner && op['request'] == null && op['terminalAnchor'] != null) {
          op['terminalErasurePending'] = true;
          _eraseBearer(op);
        }
      }),
      phase: AddAutoPhase.recovery,
      degradedOutcome: reason,
    );
  }

  /// The protected exact-ticket context has no purpose beyond read retention.
  /// Erasure here cannot claim any remote outcome or restore local authority.
  Future<void> expireTicketRecovery() => _trace(
    AddAutoOperation.cleanup,
    () => store.transaction((s) async {
      final op = protocolMap(s['addAuto']);
      if (now() < (op['expires'] as int) + 600000) protocolFail('forbidden');
      op.remove('cancelRecovery');
    }),
  );

  Future<void> _recoveryCancel(Map<String, dynamic> op) async {
    final r = owner
        ? op['creation']['request']['body']
        : op['request']?['body'];
    if (r == null) return;
    final proof = owner
        ? (op['authorization']?['proof'])
        : (op['submission']?['proof']);
    op['cancel'] ??= await _endpointSigned('cancel', {
      ...TrustedAddAuto.mode,
      'group_id': op['group'],
      'binding': r['binding'],
      'pair_id': owner && proof == null ? null : op['pairId'],
      'transcript_hash': proof == null
          ? null
          : await TrustedAddAuto.hash(proof['transcript']),
      'requester': owner ? r['requester'] : op['device']['id'],
      'request_id': hex(randomBytes(16)),
      'reason': 'user_cancelled',
    });
    if (!owner && op['offer'] != null) {
      op['cancelPacket'] ??= await _sealPair(
        op,
        'cancel',
        protocolMap(op['cancel']),
      );
    }
  }
}
