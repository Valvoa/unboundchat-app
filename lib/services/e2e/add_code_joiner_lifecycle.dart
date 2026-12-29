// SPDX-License-Identifier: MIT
part of 'add_code_joiner.dart';

/// Finalizes installed joins and retires local state before a replacement code.
extension _AddCodeJoinerLifecycle on AddCodeJoiner {
  Future<void> _install(
    Map<String, dynamic> pending,
    Map<String, dynamic> qr,
  ) async {
    await _session!.recoverRejection();
    final op = (await _store!.readSnapshot())['addCode'];
    if (_rejected || op['fence'] != null || op['state'] != 'paired') {
      protocolFail('pair_used');
    }
    await install(_store!, _keys!, qr['url']);
    _show(AddCodePhase.added);
    await _finish(pending);
  }

  Future<void> _finish(Map<String, dynamic> pending) async {
    _deadline?.complete();
    _refresh?.close();
    await _delivery?.cancel();
    _refresh = null;
    _refreshPair = null;
    _statusRequestId = null;
    _statusHints = _observedStatusHints = _statusAttemptHints =
        _statusRequestHints = 0;
    await AddCodeBudget(store: local, now: now).finish(
      AddCodeSubmission(id: pending['submission'], locator: pending['locator']),
      _rejected
          ? AddCodeSubmissionOutcome.cancelled
          : AddCodeSubmissionOutcome.completed,
    );
    final fence = (await _store!.readSnapshot())['addCode']?['fence'];
    await local.transaction((s) async {
      s['joining']['terminal'] = true;
      s['joining']['binding'] = _store!.binding;
      if (_rejected) s['joining']['rejection'] = fence ?? 'user_cancelled';
      s['joining'].remove('ticket');
      s['joining'].remove('packet');
      s['joining'].remove('offer');
    });
    await _store!.transaction((s) async {
      s['addCode']?.remove('offer');
      s.remove('addCodePackets');
    });
    if (!_rejected && view.phase == AddCodePhase.added) {
      await _keys!.store.retire();
    }
    final provisional = storeFor(pending['keyBinding']);
    if ((await provisional.readRecord()).state == ProtocolRecordState.active) {
      await provisional.retire();
    }
    await _mailbox?.close();
    await _noticeReader;
    _mailbox = null;
  }

  Future<void> _replaceCode() async {
    await AddCodeBudget(store: local, now: now).recoverOrphan();
    final pending = await _pending();
    if (pending != null) {
      if (pending['terminal'] != true && !_bootstrapUnavailable(pending)) {
        await reject(mismatch: false);
      }
      await AddCodeBudget(store: local, now: now).finish(
        AddCodeSubmission(
          id: pending['submission'],
          locator: pending['locator'],
        ),
        AddCodeSubmissionOutcome.cancelled,
      );
      await _save('archiving', true);
      final previousStore =
          _store ??
          (pending['offer'] != null
              ? storeFor(
                  pending['offer']['body']['invitation']['body']['qr']['binding'],
                )
              : pending['binding'] == null
              ? null
              : storeFor(pending['binding']));
      if (previousStore != null) {
        if ((await previousStore.readRecord()).state ==
            ProtocolRecordState.retired) {
          addCodeEvent(AddCodeOperation.reconcile, 'removed_join_retired');
        } else {
          await previousStore.transaction((s) async {
            if (s['mode'] != null || s['addCode'] == null) return;
            final history = protocolMap(
              s['addCodeHistory'] ?? <String, dynamic>{},
            );
            history[s['addCode']['offerHash'] as String] = s['addCode'];
            s['addCodeHistory'] = history;
            s.remove('addCode');
            s.remove('addCodePackets');
          });
        }
      }
      await local.transaction((s) async {
        final archived = List<dynamic>.from(s['rejectedJoins'] as List? ?? []);
        if (archived.length >= 1024) protocolFail('limit_exceeded');
        archived.add(s['joining']);
        s['rejectedJoins'] = archived;
        s.remove('joining');
      });
    }
    await _mailbox?.close();
    _mailbox = null;
    _refresh?.close();
    await _delivery?.cancel();
    _refresh = null;
    _refreshPair = null;
    _store = null;
    _statusRequestId = null;
    _statusHints = _observedStatusHints = _statusAttemptHints =
        _statusRequestHints = 0;
    _keys = null;
    _session = null;
    _comparisonAcknowledged = false;
    _wire = null;
    _deadline = null;
    _stageStarted = _sessionStarted = null;
    _rejected = false;
    _rejectionDurable = false;
    _bootstrapRetired = false;
    view = const AddCodeView(AddCodePhase.entering);
    _show(AddCodePhase.entering);
    _arm();
  }
}
