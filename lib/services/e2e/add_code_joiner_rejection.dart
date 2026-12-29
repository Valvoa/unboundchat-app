// SPDX-License-Identifier: MIT
part of 'add_code_joiner.dart';

extension _AddCodeJoinerRejectionRecovery on AddCodeJoiner {
  bool _bootstrapUnavailable(Map<String, dynamic> saved) {
    // Verified terminal evidence needs only local finalization. Expired routing
    // must not strand provisional keys after interrupted cleanup.
    if (saved['abortTerminal'] == true) return false;
    final expires =
        saved['offer']?['body']?['invitation']?['body']?['qr']?['expires'] ??
        saved['ticket']?['expires'];
    return saved['bootstrapRetired'] == true ||
        saved['rejection'] != null &&
            expires is int &&
            now() >= expires + (saved['offer'] == null ? 0 : 600000);
  }

  Future<void> _retireBootstrap(
    Map<String, dynamic> saved, {
    int? archiveIndex,
  }) async {
    if (saved['bootstrapRetired'] != true) {
      await local.transaction((s) async {
        final record = archiveIndex == null
            ? s['joining']
            : s['rejectedJoins'][archiveIndex];
        record['bootstrapRetired'] = true;
        record.remove('statusRequest');
      });
      addCodeEvent(
        AddCodeOperation.reconcile,
        'bootstrap_retired',
        side: 'joiner',
        error: TimeoutException('add_code_bootstrap_unknown'),
      );
    }
    // Expired routing says nothing about a commit which may already have won.
    // Keep the rejection fence, authority and unresolved survivor evidence.
    if (archiveIndex == null) {
      _bootstrapRetired = true;
      _refresh?.close();
      _refresh = null;
    }
  }

  /// The joining fence predates any binding session. Reconcile in provisional
  /// storage so refusal cannot touch an installed or replacement binding.
  Future<void> _reconcileRejectedTicket(
    Map<String, dynamic> pending, {
    int? archiveIndex,
  }) async {
    Future<T> update<T>(Future<T> Function(Map<String, dynamic>) action) =>
        local.transaction(
          (s) async => action(
            protocolMap(
              archiveIndex == null
                  ? s['joining']
                  : s['rejectedJoins'][archiveIndex],
            ),
          ),
        );
    if (pending['abortTerminal'] == true) {
      await _finishRejectedTicket(pending, archiveIndex: archiveIndex);
      return;
    }
    if (_bootstrapUnavailable(pending)) {
      await _retireBootstrap(pending, archiveIndex: archiveIndex);
      return;
    }
    _arm();
    _refresh?.expectTicket();
    await update((saved) async {
      saved['abortOnly'] = true;
    });
    final admitted = await update(
      (saved) async => takeAddCodeStatusRead(saved, 'joiner'),
    );
    if (!admitted) return;
    final offer = protocolMap(pending['offer']);
    final qr = protocolMap(offer['body']['invitation']['body']['qr']);
    final keys = keysFor(pending['keyBinding']);
    final state = storeFor(pending['keyBinding']);
    final wire = AddCodeWire(
      store: state,
      keys: keys,
      offer: offer,
      device: protocolMap(pending['device']),
    );
    final body = <String, dynamic>{
      'extension': 'trusted_add_code_v1',
      'revision': 6,
      'pair_id': qr['pair_id'],
      'offer_hash': await TrustedAddCode.hash(offer),
      'transcript_hash': null,
      'reason': pending['rejection'] == 'sas_mismatch'
          ? 'sas_mismatch'
          : 'user_cancelled',
    };
    addCodeEvent(
      AddCodeOperation.rejection,
      'started',
      side: 'joiner',
      waitingFor: 'rejected_ticket',
    );
    final signed = <String, dynamic>{
      'body': body,
      'signature': hex(
        (await keys.sign(TrustedAddCode.signaturePayload('abort', body))).bytes,
      ),
    };
    final frame = await wire.seal('abort', signed, qr['issued']);
    try {
      final mailbox = await connect(qr, keys);
      try {
        mailbox.send(frame);
        addCodeEvent(
          AddCodeOperation.rejection,
          'abort_queued',
          side: 'joiner',
          waitingFor: 'rejected_ticket',
        );
      } finally {
        await mailbox.close();
      }
      // log-hygiene: ignore addCodeEvent owns abort delivery diagnostics.
    } on Object catch (error) {
      // A previous abort may have closed the Pair route before its reply was
      // observed. Its independently authenticated HTTP status must still run.
      addCodeEvent(
        AddCodeOperation.rejection,
        'unavailable',
        error: error,
        side: 'joiner',
        waitingFor: 'rejected_ticket',
      );
    }
    var request = pending['statusRequest'] as Map<String, dynamic>?;
    if (request == null) {
      final query = <String, dynamic>{
        'extension': 'trusted_add_code_v1',
        'revision': 6,
        'binding': qr['binding'],
        'pair_id': qr['pair_id'],
        'offer_hash': await TrustedAddCode.hash(offer),
        'transcript_hash': null,
        'device_id': pending['device']['id'],
        'request_id': hex(randomBytes(16)),
      };
      request = {
        'body': query,
        'signature': hex(
          (await keys.sign(
            TrustedAddCode.signaturePayload('join-status', query),
          )).bytes,
        ),
      };
      await update((saved) async {
        saved['statusRequest'] = request;
      });
    }
    final status = await AddCodeStatusWire.open(
      {'type': 'add_code_join_status', 'request': request},
      await relay.status(qr['binding'], request),
      recipient: await keys.recipient(),
      connectorSign: qr['connector_sign'],
    );
    if (status == null) {
      _arm();
      _refresh?.retryQueued();
      return;
    }
    await update((saved) async {
      saved.remove('statusRequest');
    });
    _refresh?.queuedReadComplete();
    if (status['terminal'] == null) {
      // A snapshot can predate the abort. Only signed terminal evidence settles
      // remote refusal; pending, HTTP absence and expiry never do.
      _arm();
      _refresh?.expectTicket();
      return;
    }
    await verifyAddCodeTerminal(state, offer, protocolMap(status['terminal']));
    // Persist verified resolution before retiring signing keys. Interrupted
    // cleanup can finish without trying to authenticate with retired authority.
    await update((saved) async {
      saved['abortTerminal'] = true;
    });
    await _finishRejectedTicket(pending, archiveIndex: archiveIndex);
  }

  Future<void> _finishRejectedTicket(
    Map<String, dynamic> pending, {
    int? archiveIndex,
  }) async {
    final ticket = pending['ticket'] as Map<String, dynamic>?;
    if (ticket != null) {
      AddCodeDeadline.recover(
        await TrustedAddCode.hash(ticket),
        ticket['expires'],
        now,
      ).complete();
    }
    final keys = keysFor(pending['keyBinding']);
    final state = storeFor(pending['keyBinding']);
    if ((await keys.store.readRecord()).state != ProtocolRecordState.retired) {
      await keys.retire();
    }
    if ((await state.readRecord()).state != ProtocolRecordState.retired) {
      await state.retire();
    }
    if (archiveIndex != null) {
      await _finishArchive(archiveIndex);
    } else {
      await AddCodeBudget(store: local, now: now).finish(
        AddCodeSubmission(
          id: pending['submission'],
          locator: pending['locator'],
        ),
        AddCodeSubmissionOutcome.cancelled,
      );
      await local.transaction((s) async {
        final saved = s['joining'];
        saved['terminal'] = true;
        saved['binding'] = pending['keyBinding'];
        for (final field in ['ticket', 'packet', 'offer', 'statusRequest']) {
          saved.remove(field);
        }
      });
      _deadline?.complete();
      _show(AddCodePhase.rejected, terminal: true);
    }
    _refresh?.ticketComplete();
    addCodeEvent(
      AddCodeOperation.rejection,
      'rejected_ticket_ok',
      side: 'joiner',
    );
  }

  Future<void> _reconcileArchived() async {
    _historyPending = false;
    final archived =
        (await local.readRecord()).snapshot?['rejectedJoins'] as List? ?? [];
    for (var index = 0; index < archived.length; index++) {
      final saved = protocolMap(archived[index]);
      if (saved['terminal'] == true) continue;
      try {
        // Verified history outlives provisional keys and routing. Finish this
        // local-only cleanup before considering transport expiry or signing.
        final archivedOffer = saved['offer'] as Map<String, dynamic>?;
        if (archivedOffer != null && saved['stateBinding'] != null) {
          final hash = await TrustedAddCode.hash(archivedOffer);
          final state = storeFor(saved['stateBinding']);
          final op =
              (await state.readRecord()).snapshot?['addCodeHistory']?[hash];
          if (op?['terminal'] != null) {
            if (op?['result'] != null) protocolFail('revision_conflict');
            await _finishTerminalArchive(index, saved, state, hash);
            continue;
          }
        }
        if (_bootstrapUnavailable(saved)) {
          await _retireBootstrap(saved, archiveIndex: index);
          continue;
        }
        _historyPending = true;
        if (saved['abortTerminal'] == true) {
          await _finishRejectedTicket(saved, archiveIndex: index);
          continue;
        }
        var offer = saved['offer'] as Map<String, dynamic>?;
        if (offer == null ||
            saved['stateBinding'] == null ||
            saved['abortOnly'] == true) {
          if (now() >= saved['ticket']['expires']) continue;
          offer = await _ticketOffer(saved, archiveIndex: index);
          if (offer == null) continue;
          saved['offer'] = offer;
          await _reconcileRejectedTicket(saved, archiveIndex: index);
          continue;
        }
        final qr = protocolMap(offer['body']['invitation']['body']['qr']);
        final hash = await TrustedAddCode.hash(offer);
        final state = storeFor(saved['stateBinding'] ?? qr['binding']);
        final snapshot = await state.readSnapshot();
        final op = snapshot['addCodeHistory']?[hash];
        final keys = keysFor(saved['keyBinding']);
        var request = saved['statusRequest'] as Map<String, dynamic>?;
        if (request == null) {
          final body = <String, dynamic>{
            'extension': 'trusted_add_code_v1',
            'revision': 6,
            'binding': qr['binding'],
            'pair_id': qr['pair_id'],
            'offer_hash': hash,
            'transcript_hash': op?['transcript'] == null
                ? null
                : await TrustedAddCode.hash(op['transcript']),
            'device_id': saved['device']['id'],
            'request_id': hex(randomBytes(16)),
          };
          request = {
            'body': body,
            'signature': hex(
              (await keys.sign(
                TrustedAddCode.signaturePayload('join-status', body),
              )).bytes,
            ),
          };
          await local.transaction((s) async {
            s['rejectedJoins'][index]['statusRequest'] = request;
          });
        }
        final admitted = await local.transaction(
          (s) async => takeAddCodeStatusRead(
            protocolMap(s['rejectedJoins'][index]),
            'joiner',
          ),
        );
        if (!admitted) continue;
        final status = await AddCodeStatusWire.open(
          {'type': 'add_code_join_status', 'request': request},
          await relay.status(qr['binding'], request),
          recipient: await keys.recipient(),
          connectorSign: qr['connector_sign'],
        );
        if (status == null) continue;
        await local.transaction((s) async {
          s['rejectedJoins'][index].remove('statusRequest');
        });
        if (status['terminal'] != null) {
          await verifyAddCodeTerminal(
            state,
            offer,
            protocolMap(status['terminal']),
            archivedOfferHash: hash,
          );
          await _finishTerminalArchive(index, saved, state, hash);
          continue;
        } else if (status['receipt'] != null) {
          await AddCodeSession(
            store: state,
            sign: keys.sign,
            owner: false,
            rejectionJournal: journalFor(qr['binding']),
            now: now,
          ).acceptCommitted(
            status,
            (op['generation'] as int) - 1,
            historicalRejected: true,
            archivedOfferHash: hash,
          );
        } else {
          continue;
        }
        await state.transaction((s) async {
          s['addCodeHistory'][hash].remove('offer');
        });
        await _finishArchive(index);
        addCodeEvent(AddCodeOperation.reconcile, 'rejected_history_ok');
        // log-hygiene: ignore addCodeEvent owns historical rejection reconciliation failures.
      } on Object catch (error) {
        addCodeEvent(
          AddCodeOperation.reconcile,
          'rejected_history_unavailable',
          error: error,
        );
      }
    }
  }

  Future<void> _finishTerminalArchive(
    int index,
    Map<String, dynamic> saved,
    SecureProtocolStore state,
    String hash,
  ) async {
    final keys = keysFor(saved['keyBinding']);
    if ((await keys.store.readRecord()).state != ProtocolRecordState.retired) {
      await keys.retire();
    }
    await state.transaction((s) async {
      s['addCodeHistory'][hash].remove('offer');
    });
    await _finishArchive(index);
    addCodeEvent(AddCodeOperation.reconcile, 'rejected_history_ok');
  }

  Future<void> _finishArchive(int index) => local.transaction((s) async {
    final saved = s['rejectedJoins'][index];
    saved['terminal'] = true;
    for (final field in ['ticket', 'packet', 'offer', 'statusRequest']) {
      saved.remove(field);
    }
  });
}
